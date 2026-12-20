//! Direct QUIC v1 with an application-selected ALPN. One owner drives the
//! connection. Queue work on many streams, flush once and drain poll() after
//! each step(). The owner may run a step asynchronously and join it before
//! touching the connection again. There is no background thread per stream.
const std = @import("std");
const Client = @import("../http_client.zig");
const Transport = @import("quic.zig");
const Io = std.Io;
const Quic = @This();

pub const Options = struct {
    host: []const u8,
    port: u16,
    /// A single nonempty protocol identifier, at most 255 bytes.
    alpn: []const u8,
    /// Pin an IP address without changing the authenticated peer name.
    address: ?Io.net.IpAddress = null,
    /// Time from opening the socket. DNS and trust store loading precede it.
    handshake_ms: u32 = 15_000,
};
pub const Direction = Transport.Direction;
pub const Event = Transport.Connection.Event;
pub const Read = struct { len: usize, fin: bool };

client: *Client,
transport: Transport = undefined,

pub fn connect(client: *Client, opts: Options) anyerror!*Quic {
    if (opts.handshake_ms == 0) return error.Timeout;
    if (opts.port == 0 or opts.host.len == 0 or opts.alpn.len == 0 or opts.alpn.len > 255) return error.InvalidRoute;
    if (opts.address) |pin| if (pin.getPort() != opts.port) return error.InvalidRoute;
    const host: Io.net.HostName = if (Io.net.IpAddress.parse(opts.host, opts.port)) |_|
        .{ .bytes = opts.host }
    else |_|
        try .init(opts.host);
    const self = try client.allocator.create(Quic);
    errdefer client.allocator.destroy(self);
    self.* = .{ .client = client };
    try self.transport.connect(client, .{
        .host = host,
        .port = opts.port,
        .tls = true,
        .address = opts.address,
        .proxy_url = "",
    }, .{ .streams = .{ .alpn = opts.alpn, .handshake_ms = opts.handshake_ms } });
    errdefer self.transport.closeWithCode(client, 0);
    try self.flush();
    client.mutex.lockUncancelable(client.io);
    client.counts.opened +%= 1;
    client.mutex.unlock(client.io);
    return self;
}

pub fn connectAsync(client: *Client, opts: Options) !Io.Future(anyerror!*Quic) {
    return client.io.concurrent(connect, .{ client, opts });
}

/// Close with an application code and free the connection. Join any step
/// first, including a canceled step.
pub fn destroy(self: *Quic, code: u62) void {
    const client = self.client;
    self.transport.closeWithCode(client, code);
    client.allocator.destroy(self);
}

fn checkOpen(self: *Quic) !void {
    const c = self.transport.conn;
    if (c.isClosed() or c.state == .closing or c.state == .draining) return error.ConnectionClosed;
}

pub fn openStream(self: *Quic, direction: Direction) !u64 {
    try self.checkOpen();
    const id = try self.transport.nextStream(.streams, direction) orelse return error.TooManyStreams;
    _ = try self.transport.conn.write(id, "", false);
    return id;
}

/// Queues as many bytes as the current stream, connection and local
/// windows allow. FIN is queued only if all the supplied bytes fit. When
/// blocked, step and process incoming streams before trying the remainder.
pub fn write(self: *Quic, id: u64, bytes: []const u8, fin: bool) !usize {
    try self.checkOpen();
    if (self.writable(id) == null) return error.StreamClosed;
    return self.transport.conn.write(id, bytes, fin);
}

pub fn writable(self: *Quic, id: u64) ?u64 {
    if (id > std.math.maxInt(u62)) return null;
    return self.transport.conn.writable(id);
}

/// A zero count without FIN means no contiguous data is available yet.
/// After stream_readable, drain the stream until FIN or a zero count.
pub fn read(self: *Quic, id: u64, dst: []u8) !Read {
    if (dst.len == 0) return error.EmptyBuffer;
    const c = self.transport.conn;
    if (id > std.math.maxInt(u62)) return error.StreamClosed;
    const stream = c.findStream(id) orelse return error.StreamClosed;
    if (id & 3 == 2 or stream.receive_state == .data_read) return error.StreamClosed;
    if (stream.receive_state == .reset) return error.StreamReset;
    const data = stream.readable();
    const n = @min(data.len, dst.len);
    const fin = n == data.len and c.readableFin(id);
    if (n != 0) @memcpy(dst[0..n], data[0..n]);
    // A standalone FIN also needs a sweep. This reader returns a copy,
    // so no stream-table slice can outlive the call to consume.
    if (n != 0 or fin) try c.consume(id, n);
    return .{ .len = n, .fin = fin };
}

pub fn reset(self: *Quic, id: u64, code: u62) !void {
    try self.checkOpen();
    if (id > std.math.maxInt(u62) or self.transport.conn.findStream(id) == null) return error.StreamClosed;
    try self.transport.conn.resetStream(id, code);
}

pub fn stopSending(self: *Quic, id: u64, code: u62) !void {
    try self.checkOpen();
    if (id > std.math.maxInt(u62) or self.transport.conn.findStream(id) == null) return error.StreamClosed;
    try self.transport.conn.stopSending(id, code);
}

pub fn flush(self: *Quic) !void {
    try self.transport.flush();
}

pub fn poll(self: *Quic) ?Event {
    return self.transport.conn.poll();
}

/// Submit pending data, service recovery timers, then process incoming
/// traffic. Returns false on the caller's timeout. A zero timeout never
/// waits for a datagram. Drain poll() before calling step again.
pub fn step(self: *Quic, timeout_ms: u32) anyerror!bool {
    const t = &self.transport;
    const c = t.conn;
    const end = t.time() + @as(u64, timeout_ms) * std.time.ns_per_ms;
    try t.flushPending(.streams);
    while (true) {
        try t.io.checkCancel();
        if (c.events_count != 0) return true;
        try self.checkOpen();
        const now = t.time();
        const timer = t.nextTimeout() orelse std.math.maxInt(u64);
        if (timer <= now) {
            t.onTimeout(now);
            try self.flush();
            return true;
        }
        const limit = @min(timer, end);
        const bytes = try self.receiveReady(now, limit) orelse blk: {
            const after = t.time();
            if (after >= limit) {
                if (limit == timer) continue;
                return false;
            }
            break :blk t.receiveUntil(limit - after) catch |err| switch (err) {
                error.Timeout => continue,
                else => return err,
            };
        };
        if (bytes.len == 0) continue;
        try t.processBurst(bytes, null, .{});
        try t.flushPending(.streams);
        return true;
    }
}

/// Upper bound for active polling per read within a burst. Waiting after
/// an idle period always uses the normal interruptible socket path.
pub fn burstWaitUs(self: *const Quic) u8 {
    const us = self.client.options.burst_wait_us;
    return switch (@import("builtin").os.tag) {
        .windows => @min(us, 55),
        .linux => us,
        else => 0,
    };
}

fn receiveReady(self: *Quic, now: u64, deadline: u64) !?[]u8 {
    const t = &self.transport;
    const budget = self.burstWaitUs();
    if (budget == 0 or deadline <= now or
        t.conn.streams.count == 0 or t.last_input == null or
        now -| t.last_input.? > 750 * std.time.ns_per_us)
        return t.nextPacket();
    const stop = @min(deadline, now + @as(u64, budget) * std.time.ns_per_us);
    return t.pollBurst(t.origin.addDuration(.{ .nanoseconds = stop }));
}

pub fn stepAsync(self: *Quic, timeout_ms: u32) !Io.Future(anyerror!bool) {
    return self.client.io.concurrent(step, .{ self, timeout_ms });
}

test "QUIC rejects invalid destinations and ALPN before opening a socket" {
    const t = std.testing;
    var client = Client.init(t.allocator, t.io, .{});
    defer client.deinit();
    var opts: Options = .{ .host = "example.invalid", .port = 8443, .alpn = "" };
    try t.expectError(error.InvalidRoute, connect(&client, opts));
    opts.alpn = &@as([256]u8, @splat('a'));
    try t.expectError(error.InvalidRoute, connect(&client, opts));
    opts.alpn = "echo";
    opts.address = try Io.net.IpAddress.parse("127.0.0.1", 443);
    try t.expectError(error.InvalidRoute, connect(&client, opts));
    opts.handshake_ms = 0;
    try t.expectError(error.Timeout, connect(&client, opts));
    try t.expectEqual(@as(usize, 0), client.stats().opened);
}
