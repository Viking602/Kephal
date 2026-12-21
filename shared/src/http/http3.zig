//! RFC 9114 client endpoint over QUIC v1. A single UDP reader and a sleeping
//! loss/ACK timer serve all requests. QPACK advertises zero dynamic capacity.
const std = @import("std");
const h3 = @import("h3");
const Client = @import("../http_client.zig");
const Session = @import("session.zig");
const Stream = @import("stream.zig");
const Transport = @import("quic.zig");
const Http3 = @This();
const Io = std.Io;
const linux = @import("builtin").os.tag == .linux;
const Wire = h3.Http3(.{ .requests_max = Transport.max_streams, .unidirectional_max = 8, .max_field_section_size = Stream.limit });
pub const writeData = Wire.writeData;
const cancelled = @backingInt(h3.quic.error_code.Application.request_cancelled);

route: Client.Route,
host: [Io.net.HostName.max_len]u8 = undefined,
transport: Transport = undefined,
wire: Wire = .init(.client),
fields: Stream.Fields = .{},
scratch: [Stream.limit + 32]u8 = undefined,
opened: usize = 0,
new_flight: bool = false,
last_bulk_reply: bool = false,
priority: ReplyWindows = .{},
large_send: Bulk = .{},
large_receive: Bulk = .{},
read_budget_ns: u64 = 0,
wait_left_ns: u64 = 0,
waits_left: u8 = 0,
timer: ?Io.Future(void) = null,
changed: Io.Condition = .init,
wake: ?u64 = null,

/// An optional window for long transfers. One owner per direction, not
/// per stream slot. HTTP completion does not release a window, since a
/// stream can still have data awaiting ACKs or retransmission.
const Bulk = struct {
    bytes: []u8 = &.{},
    owner: u64 = 0,

    fn acquire(b: *Bulk, conn: *Transport.Connection, a: std.mem.Allocator, id: u64, size: usize) ?[]u8 {
        if (b.bytes.len == 0) {
            b.bytes = a.alloc(u8, size) catch return null;
        } else if (conn.findStream(b.owner) != null) return null;
        b.owner = id;
        return b.bytes;
    }
};

pub fn open(client: *Client, route: Client.Route) !*Http3 {
    const h = try client.allocator.create(Http3);
    errdefer client.allocator.destroy(h);
    h.* = .{ .route = route };
    @memcpy(h.host[0..route.host.bytes.len], route.host.bytes);
    h.route.host.bytes = h.host[0..route.host.bytes.len];
    h.route.proxy_url = "";
    try h.transport.connect(client, route, .http3);
    errdefer h.transport.close(client);
    // The first three client unidirectional stream IDs, RFC 9000 §2.1.
    try h.control(2, try h.wire.writeControl(&h.scratch));
    try h.control(6, try h3.stream.write(&h.scratch, .qpack_encoder));
    try h.control(10, try h3.stream.write(&h.scratch, .qpack_decoder));
    return h;
}

fn control(self: *Http3, id: u64, n: usize) !void {
    if (try self.transport.conn.write(id, self.scratch[0..n], false) != n) return error.Http3ControlBlocked;
}

pub fn startTimer(self: *Http3, s: *Session) !void {
    self.timer = try s.client.io.concurrent(runTimer, .{ self, s });
}

pub fn close(self: *Http3, client: *Client) void {
    if (self.timer) |*timer| timer.cancel(client.io);
    self.transport.close(client);
    client.allocator.free(self.large_receive.bytes);
    client.allocator.free(self.large_send.bytes);
    client.allocator.destroy(self);
}

fn nextWake(self: *Http3) ?u64 {
    const timer = self.transport.nextTimeout();
    const until = self.priority.until orelse return timer;
    return @min(until, timer orelse until);
}

fn runTimer(self: *Http3, s: *Session) void {
    const io = s.client.io;
    s.mutex.lockUncancelable(io);
    defer s.mutex.unlock(io);
    while (s.failure == null) {
        self.wake = self.nextWake();
        const timeout: Io.Timeout = if (self.wake) |ns| .{ .deadline = .{
            .clock = .awake,
            .raw = self.transport.origin.addDuration(.{ .nanoseconds = ns }),
        } } else .none;
        self.changed.waitTimeout(io, &s.mutex, timeout) catch |err| switch (err) {
            error.Canceled => return,
            error.Timeout => {
                // Recheck after taking the lock. An incoming packet can
                // move the timeout forward while the timer is waking up.
                const now = self.transport.time();
                const next = self.nextWake() orelse continue;
                if (next > now) continue;
                if (self.transport.nextTimeout()) |transport_due| {
                    if (transport_due <= now) self.transport.onTimeout(now);
                }
                self.process(s) catch |failure| return s.stop(failure);
            },
        };
    }
}

// QPACK has no dynamic entries on this connection. Consecutive identical
// fields can share their encoding during one drive, while the session lock
// protects both the borrowed request and scratch. Never cache payload bytes.
const HeaderBlock = struct {
    prior: ?*const Client.Request = null,
    len: usize = 0,

    fn matches(self: HeaderBlock, req: *const Client.Request) bool {
        const prev = self.prior orelse return false;
        if (prev.method != req.method or prev.body.len != req.body.len or
            (prev.upload == null) != (req.upload == null) or
            prev.headers.len != req.headers.len or !std.mem.eql(u8, prev.url, req.url)) return false;
        for (prev.headers, req.headers) |a, b| {
            if (!std.mem.eql(u8, a.name, b.name) or !std.mem.eql(u8, a.value, b.value)) return false;
        }
        return true;
    }
};

fn encode(self: *Http3, st: *Stream, block: *HeaderBlock) !void {
    const fields = self.fields.build(st.uri, st.req) catch |err| {
        st.fail(err);
        return;
    };
    if (self.wire.settings()) |peer| if (self.fields.size > peer.max_field_section_size) {
        st.fail(error.HttpHeadersOversize);
        return;
    };
    var n = try self.wire.writeHeaders(&self.scratch, fields);
    const no_body = st.req.body.len == 0;
    if (!no_body) n += try Wire.writeData(self.scratch[n..], st.req.body.len);
    block.* = .{ .prior = &st.req, .len = n };
}

fn begin(self: *Http3, st: *Stream, block: *HeaderBlock) !bool {
    const id = try self.transport.nextStream(.http3, .bidirectional) orelse return false;
    if (!block.matches(&st.req)) {
        try self.encode(st, block);
        if (st.done()) return true;
    }
    const no_body = st.outbound == null and st.req.body.len == 0;
    const n = block.len;
    const written = self.transport.conn.write(id, self.scratch[0..n], no_body) catch |err| switch (err) {
        error.TooManyStreams => return false,
        else => return err,
    };
    // Earlier requests may still be awaiting a packet ACK. They have all
    // completed locally, so this is the earliest possible response gap.
    if (self.opened == 0) {
        self.new_flight = true;
        self.priority = .{};
    }
    st.id = id;
    self.opened += 1;
    if (written < n) {
        // Only a flow-control stall needs an owned copy of the header tail.
        st.prefix = st.a.dupe(u8, self.scratch[written..n]) catch |err| {
            st.fail(err);
            return true;
        };
    } else st.send_fin = no_body;
    return true;
}

fn sendRemaining(self: *Http3, st: *Stream) !void {
    const conn = self.transport.conn;
    const id = st.id.?;
    if (st.prefix_offset < st.prefix.len) {
        st.prefix_offset += try conn.write(id, st.prefix[st.prefix_offset..], st.req.body.len == 0 and st.outbound == null);
        if (st.prefix_offset < st.prefix.len) return;
    }
    if (st.outbound) |out| {
        if (out.prefix.len != 0) {
            const n = try conn.write(id, out.prefix, false);
            out.prefix = out.prefix[n..];
            if (out.prefix.len != 0) return;
        }
    }
    const body = st.body();
    const fin = st.endsBody();
    if (st.sent < body.len or (fin and body.len == 0 and st.outbound != null)) {
        const n = try conn.write(id, body[st.sent..], fin);
        st.sent += n;
        if (n != 0) st.req.advance();
    }
    st.send_fin = fin and st.sent == body.len;
    st.completeWrite();
}

/// When many small requests leave together, give their response headers a
/// chance to arrive before the first bodies can occupy the receive window.
/// Never wait for an unresponsive sibling. The existing timer releases the
/// limit even if the peer exhausts all its initial credit and goes silent.
const ReplyWindows = struct {
    const group = 12;
    const grace_ns = 160 * std.time.ns_per_us;
    shared: bool = false,
    heads: u8 = 0,
    until: ?u64 = null,

    fn received(self: *ReplyWindows, now: u64) void {
        if (self.heads == 0) self.until = now + grace_ns;
        self.heads +|= 1;
        if (self.heads >= group) self.until = null;
    }

    fn hold(self: *ReplyWindows, now: u64, open_count: usize) bool {
        const until = self.until orelse return false;
        if (open_count > group and now < until) return true;
        self.until = null;
        return false;
    }
};

fn shortPath(self: *const Http3) bool {
    const recovery = &self.transport.conn.recovery;
    return recovery.has_rtt_sample and recovery.smoothed_rtt <= Transport.short_rtt;
}

// Count the stream list once per drive under its lock. The pool owns
// Session.refs separately.
fn shareInitialWindow(s: *Session) bool {
    var it = s.streams.first;
    for (0..ReplyWindows.group) |_| it = (it orelse return false).next;
    return it != null;
}

pub fn driveUntil(self: *Http3, s: *Session, end: Io.Timestamp) !void {
    self.transport.write_until = end;
    defer self.transport.write_until = null;
    try self.drive(s);
}

pub fn drive(self: *Http3, s: *Session) !void {
    const conn = self.transport.conn;
    if (conn.isClosed() or conn.state == .draining or conn.state == .closing) return error.ConnectionClosed;
    var it = s.streams.first;
    var capacity = true;
    var block: HeaderBlock = .{};
    const nearby = linux and self.shortPath();
    var share: ?bool = null;
    while (it) |node| : (it = node.next) {
        const st = Stream.fromNode(node);
        if (!st.canSend() or st.send_fin) continue;
        if (st.id == null) {
            if (!capacity) continue;
            if (st.isTunnel()) {
                const peer = self.wire.settings() orelse continue;
                if (!peer.enable_connect_protocol) {
                    st.fail(error.ExtendedConnectUnsupported);
                    continue;
                }
            }
            capacity = try self.begin(st, &block);
            if (st.id) |id| {
                if (st.req.body.len > 64 << 10) {
                    // A full-duplex peer may begin a large reply immediately.
                    // Grant the larger window in the same flight as the body.
                    if (st.req.bodyLimit() > Transport.Connection.stream_receive_octets) self.expand(s, st);
                    if (self.large_send.acquire(conn, s.client.allocator, id, 512 << 10)) |bytes|
                        conn.findStream(id).?.extendSend(bytes);
                }
            }
            if (linux and capacity and st.id != null) {
                if (share == null) share = nearby and shareInitialWindow(s);
                if (share.?) self.priority.shared = true;
                // Avoid an extra round trip on a long path or single
                // stream. Small replies in a local group typically fit
                // in the initial grant without any MAX_STREAM_DATA.
                const eager = !nearby or s.streams.first == s.streams.last or
                    (!share.? and (self.last_bulk_reply or st.req.body.len > 8 << 10));
                if (eager or st.isTunnel() or !st.req.buffersResponse())
                    conn.findStream(st.id.?).?.expand_receive = true;
            }
            // For a large batch of short, head-only requests, let
            // the peer start on the first half while encoding the rest.
            if (nearby and st.send_fin and !self.last_bulk_reply and
                self.opened == Transport.max_streams / 2 and node.next != null)
                try self.transport.flushPending(.http3);
            if (!capacity or st.done() or st.send_fin) continue;
        }
        const first_body = st.sent == 0;
        try self.sendRemaining(st);
        // Let the peer consume the first uploads while later streams
        // are still being queued, just as for header-only requests.
        if (linux and first_body and st.sent != 0 and self.opened == 2 and node.next != null)
            try self.transport.flushPending(.http3);
    }
    if (linux) {
        conn.receive_ahead = if (nearby and self.priority.shared) self.transport.offload.receive_ahead else null;
        conn.hold_initial_expansion = self.priority.until != null and
            self.priority.hold(self.transport.time(), self.opened);
    }
    s.waiting = !capacity;
    try self.transport.flushPending(.http3);
    if (self.nextWake()) |next| {
        if (self.wake == null or next < self.wake.?) {
            self.wake = next;
            self.changed.signal(s.client.io);
        }
    }
}

pub fn forget(self: *Http3, id: u64) void {
    self.opened -= 1;
    self.wire.release(id);
}

pub fn release(self: *Http3, st: *Stream) !void {
    const id = st.id.?;
    self.forget(id);
    if (st.ended and st.send_fin) return;
    const conn = self.transport.conn;
    if (conn.findStream(id) == null) return;
    if (!st.ended) try conn.stopSending(id, cancelled);
    if (!st.send_fin) try conn.resetStream(id, cancelled);
}

fn onEvent(self: *Http3, s: *Session, request: ?*Stream, event: h3.http3.Event) !void {
    switch (event) {
        .headers => |head| {
            var fields = try h3.qpack.field_line.iterate(head.section, &self.scratch, Stream.limit);
            const first = linux and self.priority.shared and self.priority.heads < ReplyWindows.group and
                request != null and request.?.result.status == 0;
            try Stream.headers(request, .http3, &fields);
            if (request) |st| if ((st.expected orelse 0) > Transport.Connection.stream_receive_octets and !st.done()) {
                self.expand(s, st);
            };
            if (first and request.?.result.status != 0) self.priority.received(self.transport.time());
        },
        .data => |data| if (request) |st| {
            const threshold = 64 << 10;
            const before = st.received;
            st.append(data.payload);
            if (st.expected == null and before <= threshold and st.received > threshold and !st.done())
                self.expand(s, st);
        },
        .finished => if (request) |st| {
            if (linux and !st.isTunnel() and st.req.buffersResponse() and st.err == null)
                self.last_bulk_reply = st.received >= 16 << 10;
            st.finish();
        },
        .goaway => |id| s.goAway(id),
        .settings => {},
    }
}

fn expand(self: *Http3, s: *Session, st: *const Stream) void {
    // Streaming consumers and CONNECT tunnels rely on a bounded amount
    // of data arriving after they stop issuing receive credit.
    if (st.isTunnel() or !st.req.buffersResponse()) return;
    const id = st.id.?;
    const conn = self.transport.conn;
    const stream = conn.findStream(id) orelse return;
    if (self.large_receive.acquire(conn, s.client.allocator, id, 512 << 10)) |bytes| {
        stream.received.extend(bytes);
        stream.expand_receive = true;
    }
}

fn readable(self: *Http3, s: *Session, id: u64) !void {
    const conn = self.transport.conn;
    // Never resurrect state for a locally cancelled stream. Consume any
    // in-flight bytes so that it cannot stall connection-level flow control.
    const request = if (id & 3 == 0) s.find(id) else null;
    const discard = id & 3 == 0 and (request == null or request.?.done());
    if (request) |st| {
        if (!discard and st.shouldPause()) {
            st.paused = true;
            return;
        }
    }
    while (true) {
        const stream = conn.findStream(id) orelse return;
        if (stream.receive_state == .reset or stream.receive_state == .data_read) return;
        // We already have the stream. Avoid a second lookup for every
        // payload. For an empty FIN, readableFin also delivers the end to
        // the transport. No consume call would do that for an empty slice.
        const bytes = stream.readable();
        // Where only the completed response is observable, amortize frame
        // parsing and buffer copies. Always consume before the peer can
        // exhaust its remaining half-window. Deliver headers, FINs, small
        // limits and streaming callbacks without waiting for another packet.
        if (request) |st| {
            const gro = linux and self.transport.offload.receive_enabled;
            const block: usize = if (gro) 16 << 10 else Transport.Connection.stream_receive_octets / 2;
            const limit = st.expected orelse if (gro) st.req.bodyLimit() else 0;
            if (!discard and !st.isTunnel() and st.result.status != 0 and
                (st.req.receiver == null or (linux and st.result.status == 200 and st.req.buffersResponse())) and
                !st.no_body and !st.trailers and stream.received.final_size == null and
                bytes.len < block and bytes.len < limit -| st.received)
            {
                if (bytes.len != 0) st.req.advance();
                return;
            }
        }
        const fin = if (bytes.len == 0)
            conn.readableFin(id)
        else if (stream.received.final_size) |size|
            size == stream.consumed + bytes.len
        else
            false;
        if (bytes.len == 0 and !fin) return;
        if (discard) {
            if (bytes.len != 0) try conn.consume(id, bytes.len);
            return;
        }
        var events: [16]h3.http3.Event = undefined;
        const input = try self.wire.receive(id, bytes, fin, &events);
        for (events[0..input.events]) |event| try self.onEvent(s, request, event);
        if (input.consumed == 0) return;
        try conn.consume(id, input.consumed);
        if (input.consumed == bytes.len) return;
    }
}

pub fn resumeStream(self: *Http3, s: *Session, st: *Stream) !void {
    // QUIC may have delivered a FIN or data while credit was withheld.
    // Process it now, even if no further UDP datagram arrives.
    try self.readable(s, st.id.?);
    try self.process(s);
}

pub fn process(self: *Http3, s: *Session) !void {
    defer s.deliverHeads();
    try self.drainEvents(s);
    try self.drive(s);
}

fn drainEvents(self: *Http3, s: *Session) !void {
    const conn = self.transport.conn;
    self.transport.consumeTickets();
    while (conn.poll()) |event| switch (event) {
        .stream_readable => |id| try self.readable(s, id),
        .stream_reset => |reset| {
            if (reset.stream & 3 == 3 and self.wire.tracks(reset.stream)) return error.ClosedCriticalStream;
            if (s.find(reset.stream)) |st| st.fail(error.StreamReset);
        },
        .stream_stopped => |stopped| {
            if (stopped.stream & 3 == 2) return error.ClosedCriticalStream;
            if (s.find(stopped.stream)) |st| {
                if (st.isTunnel() and !st.send_fin) st.fail(error.StreamReset);
                st.send_fin = true;
                st.completeWrite();
            }
        },
        .closed => return error.ConnectionClosed,
        .overflowed => return error.QuicEventOverflow,
        else => {},
    };
}

pub fn canHandoff(self: *Http3) bool {
    return self.transport.offload.receive_enabled;
}

pub fn buffered(self: *Http3) bool {
    return self.transport.offload.pending.len != 0;
}

// Reserve the longer wait for a single short response. Large transfers
// and streams sharing the socket provide more natural wakeups. The last
// response is a hint only and never changes the request's deadline.
fn burstLimit(configured: u8, streams: usize, upload: usize, bulk: bool) u64 {
    if (streams == 0 or upload > 64 << 10) return 0;
    if (streams > 1 and !bulk and upload <= 8 << 10) return 0;
    const us: u8 = if (upload != 0 or streams > 1) 16 else if (bulk) 8 else 120;
    return @as(u64, @min(configured, us)) * std.time.ns_per_us;
}

/// Only the current receive owner touches this budget. An early pure ACK
/// must not consume the whole burst. Bound the aggregate active wait, even
/// if each datagram arrives just before its deadline. A single outstanding
/// request can use a remaining portion after the head for the first bytes
/// of a buffered body, within 750 us of the previous inbound packet.
pub fn prepareRead(self: *Http3, s: *Session) void {
    const first = s.streams.first orelse {
        self.read_budget_ns = 0;
        return;
    };
    const st = Stream.fromNode(first);
    const budget = burstLimit(s.client.options.burst_wait_us, self.opened, st.req.body.len, self.last_bulk_reply);
    const start = self.new_flight;
    if (start) {
        self.new_flight = false;
        self.waits_left = if (self.priority.shared) Transport.max_streams else 5;
        self.wait_left_ns = if (self.priority.shared) 2 * budget else budget;
    }
    self.read_budget_ns = 0;
    // Park first and spend the budget after a pure ACK.
    if (start or budget == 0 or self.wait_left_ns == 0 or self.waits_left == 0 or !self.canHandoff() or self.buffered()) return;
    const enough = if (self.priority.shared) self.priority.heads >= ReplyWindows.group else st.result.status != 0;
    const allowance = if (!enough) budget else if (!self.priority.shared and self.opened == 1 and
        st.req.body.len == 0 and st.req.upload == null and st.req.buffersResponse() and
        !st.no_body and !st.isTunnel() and st.received < 16 << 10)
        @min(budget, 64 * std.time.ns_per_us)
    else {
        self.wait_left_ns = 0;
        return;
    };
    const last = self.transport.last_input orelse return;
    if (self.transport.time() -| last > 750 * std.time.ns_per_us) {
        self.wait_left_ns = 0;
        return;
    }
    self.waits_left -= 1;
    self.read_budget_ns = @min(self.wait_left_ns, allowance);
}

pub fn receive(self: *Http3, deadline: ?Io.Timestamp) !?[]u8 {
    if (linux) {
        if (self.read_budget_ns != 0) {
            const io = self.transport.io;
            const began = Io.Clock.awake.now(io);
            defer self.wait_left_ns -|= @intCast(began.untilNow(io, .awake).nanoseconds);
            var stop = began.addDuration(.{ .nanoseconds = self.read_budget_ns });
            if (deadline) |end| if (end.nanoseconds < stop.nanoseconds) {
                stop = end;
            };
            if (try self.transport.pollBurst(stop)) |packet| return packet;
        }
        if (deadline) |end| return self.transport.receiveBriefly(end);
    }
    return try self.transport.receive();
}

pub fn processInput(self: *Http3, s: *Session, first: []u8) !void {
    defer s.deliverHeads();
    try self.transport.processBurst(first, drainEvents, .{ self, s });
    if (linux and s.sendQueued()) return;
    try self.drive(s);
}

test "active receive wait is bounded by configuration and workload" {
    const expect = std.testing.expectEqual;
    const us = std.time.ns_per_us;
    try expect(0, burstLimit(0, 1, 0, false));
    try expect(0, burstLimit(120, 0, 0, false));
    try expect(0, burstLimit(120, 2, 65537, false));
    try expect(7 * us, burstLimit(7, 1, 0, false));
    try expect(120 * us, burstLimit(120, 1, 0, false));
    try expect(120 * us, burstLimit(255, 1, 0, false));
    try expect(0, burstLimit(120, 2, 0, false));
    try expect(0, burstLimit(120, 32, 8 << 10, false));
    try expect(16 * us, burstLimit(120, 32, 8193, false));
    try expect(16 * us, burstLimit(120, 2, 0, true));
    try expect(16 * us, burstLimit(120, 1, 65536, false));
    try expect(8 * us, burstLimit(120, 1, 0, true));
}

test "initial window sharing ends on response headers, timeout or cancellation" {
    const expect = std.testing.expect;
    const start = 100;
    const end = start + ReplyWindows.grace_ns;
    var windows: ReplyWindows = .{ .shared = true };
    try expect(!windows.hold(start, 32));
    windows.received(start);
    try expect(windows.hold(end - 1, 32));
    windows.received(end - 1);
    try expect(!windows.hold(end, 32));
    try expect(windows.until == null);

    windows = .{ .shared = true };
    for (0..ReplyWindows.group) |i| windows.received(start + i);
    try expect(!windows.hold(start + ReplyWindows.group, 32));
    windows.received(end);
    try expect(windows.until == null);

    windows = .{ .shared = true };
    windows.received(start);
    try expect(!windows.hold(start, ReplyWindows.group));
    try expect(windows.until == null);
}
