//! RFC 9113 connection state over an already authenticated h2 socket, or
//! explicit h2c prior knowledge. The frame/HPACK codecs perform no I/O.
const std = @import("std");
const h2 = @import("h2");
const Client = @import("../http_client.zig");
const Session = @import("session.zig");
const Stream = @import("stream.zig");
const Http2 = @This();
const frame = h2.frame;
const hpack = h2.hpack;
const minimum_frame = frame.Header.max_frame_size_min;
const receive_frame_limit = 64 << 10;
const shared_frame_limit = 40 << 10;
const stream_window = 1 << 20;
const connection_window = 16 << 20;
const windows = @import("builtin").os.tag == .windows;
const linux = @import("builtin").os.tag == .linux;
// On Windows send credit back after at least 32 KiB.
// Waiting for half the connection window can leave a large duplex
// transfer idle for a TCP acknowledgement. Keep the full initial credit.
const connection_refill = if (windows) 32 << 10 else connection_window / 2;
const max_window: i64 = 0x7fff_ffff;
const table_size = 4096;

tcp: *Client.Connection,
allocator: std.mem.Allocator,
large_input: []u8 = &.{},
large_output: []u8 = &.{},
send_frame_limit: u32 = minimum_frame,
next_id: u32 = 1,
settings_seen: bool = false,
extended_connect: bool = false,
// RFC 9113 section 6.5.3. Only the reader advances the acknowledged
// count. A large frame can already be on the wire while we send an update.
settings_sent: u8 = 1,
settings_acked: u8 = 0,
dirty: bool = false,
outbox: ?*Outbox = null,
written_since_input: usize = 0,
wide_send: bool = false,
limit: u32 = 1,
upload_turn: enum { unrestricted, filling, awaiting } = .unrestricted,
initial_window: i64 = 65535,
send_window: i64 = 65535,
recv_window: u32 = connection_window,
list_max: u32 = Stream.limit,
table_min: u32 = table_size,
table_new: u32 = table_size,
tx_table: hpack.Encoder.Storage(table_size) = .{},
rx_table: hpack.DynamicTable.Storage(table_size) = .{},
encoder: hpack.Encoder = undefined,
decoder: hpack.Decoder = undefined,
assembler: frame.BlockAssembler = undefined,
block: [Stream.limit]u8 = undefined,
fields: Stream.Fields = .{},
scratch: [Stream.limit]u8 = undefined,

pub fn open(client: *Client, tcp: *Client.Connection) !*Http2 {
    if (windows) @import("tcp_windows.zig").bulkWindows(tcp.stream, 2 << 20, 0);
    const h = try client.allocator.create(Http2);
    errdefer client.allocator.destroy(h);
    h.* = .{ .tcp = tcp, .allocator = client.allocator };
    h.encoder = h.tx_table.encoder(.dynamic);
    h.decoder = .init(h.rx_table.table(), Stream.limit);
    h.assembler = .init(&h.block, frame.BlockAssembler.frames_max_default);
    try tcp.output().writeAll("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n");
    // Disable push, advertise bounded stream/header storage, and open a
    // connection window big enough for simultaneous large responses.
    try h.write(.settings, 0, 0, "\x00\x02\x00\x00\x00\x00" ++
        "\x00\x04" ++ be32(stream_window) ++ "\x00\x05" ++ be32(receive_frame_limit) ++ "\x00\x06" ++ be32(Stream.limit));
    try h.increment(0, connection_window - 65535);
    // The first request flushes the preface, SETTINGS and HEADERS together.
    return h;
}

pub fn close(self: *Http2, client: *Client) void {
    if (self.outbox) |q| self.allocator.destroy(q);
    self.tcp.close(client);
    self.allocator.free(self.large_input);
    self.allocator.free(self.large_output);
    client.allocator.destroy(self);
}

fn be32(n: u32) [4]u8 {
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, n, .big);
    return out;
}

// Keep the session responsive when flow control grants more upload
// credit than the socket can accept. A cancellation can drop the caller's
// request immediately. The writer holds only owned bytes. Linux can detect
// congestion below TLS. Other paths stage whole frames before encryption.
const Outbox = struct {
    const threshold = 256 << 10;
    const batch = 128 << 10;
    // A nonblocking flush may move all pending records into the queue
    // as it writes the last frame. Also leave room for control frames.
    const bulk_tx = if (linux) Client.Tls.min_buffer_len * 8 else 0;
    buffers: [2][batch + bulk_tx + 2 * receive_frame_limit]u8 = undefined,
    index: u1 = 0,
    pending: std.Io.Writer = undefined,
    session: *Session,
    active: bool = false,
    more: bool = false,

    fn start(self: *Outbox) void {
        self.active = true;
        self.pending = .fixed(&self.buffers[self.index]);
    }
};

fn staging(self: *Http2) ?*Outbox {
    const q = self.outbox orelse return null;
    return if (q.active) q else null;
}

fn startUpload(self: *Http2, s: *Session) !void {
    if (self.outbox == null) {
        try s.ensureWriter();
        const q = try self.allocator.create(Outbox);
        q.* = .{ .session = s };
        self.outbox = q;
    }
    self.outbox.?.start();
}

fn queueWireBytes(self: *Http2) bool {
    return linux and self.tcp.proxy_tls == null;
}

pub fn queuedOutput(self: *Http2) bool {
    return self.staging() != null;
}

pub fn queueOutput(self: *Http2, s: *Session) !*std.Io.Writer {
    if (!self.queuedOutput()) try self.startUpload(s);
    return &self.outbox.?.pending;
}

fn full(self: *Http2) bool {
    const q = self.staging() orelse return false;
    if (q.pending.end < Outbox.batch) return false;
    q.more = true;
    return true;
}

fn sendBytes(self: *Http2, bytes: []const u8) !void {
    if (self.queueWireBytes()) {
        var writer = self.tcp.stream.writer(self.tcp.out.io, &.{});
        return writer.interface.writeAll(bytes);
    }
    try self.tcp.output().writeAll(bytes);
    try self.tcp.flush();
}

// Called under the session mutex by its single writer. Swapping buffers
// keeps the on-wire order of HEADERS, DATA, flow control and cancellation.
// Only the socket operation runs outside the lock.
pub fn drainUpload(self: *Http2, s: *Session) !void {
    const q = self.staging() orelse return;
    const bytes = q.pending.buffered();
    if (bytes.len > 0) {
        q.index +%= 1;
        q.start();
        s.mutex.unlock(s.client.io);
        const sent = self.sendBytes(bytes);
        s.mutex.lockUncancelable(s.client.io);
        try sent;
        if (s.failure != null) return;
    }
    if (q.more) {
        q.more = false;
        try self.drive(s);
    }
    if (q.pending.end == 0) {
        q.active = false;
    } else s.submitted.set(s.client.io);
}

fn output(self: *Http2) *std.Io.Writer {
    if (!self.queueWireBytes()) {
        if (self.staging()) |q| return &q.pending;
    }
    return self.tcp.output();
}

fn write(self: *Http2, kind: frame.Type, id: u31, flags: u8, data: []const u8) !void {
    const header: frame.Header = .{ .length = @intCast(data.len), .frame_type = kind, .stream_identifier = id, .flags = flags };
    const w = self.output();
    _ = try header.render(try w.writableSlice(frame.Header.octets));
    try w.writeAll(data);
    self.dirty = true;
}

fn increment(self: *Http2, id: u31, amount: u32) !void {
    try self.write(.window_update, id, 0, &be32(amount));
}

fn flush(self: *Http2) !void {
    if (!self.dirty) return;
    // A nonblocking flush itself can switch to the queue.
    if (self.queueWireBytes() or !self.queuedOutput()) try self.tcp.flush();
    if (self.staging()) |q| q.session.submitted.set(q.session.client.io);
    self.dirty = false;
}

fn sendHeaders(self: *Http2, s: *Session, st: *Stream) !void {
    const fields = self.fields.build(st.uri, st.req) catch |err| return st.fail(err);
    if (self.fields.size > self.list_max) return st.fail(error.HttpHeadersOversize);
    if (self.next_id > max_window) return s.goAway(self.next_id);
    var pos: usize = 0;
    // RFC 7541 §4.2 requires both the smallest intervening capacity and
    // the final one to be signaled at the start of the next field block.
    if (self.table_min < self.encoder.table.capacity)
        pos += try self.encoder.encodeSizeUpdate(self.scratch[pos..], self.table_min);
    if (self.table_new != self.encoder.table.capacity)
        pos += try self.encoder.encodeSizeUpdate(self.scratch[pos..], self.table_new);
    self.table_min = self.table_new;
    const encoded = self.encoder.encode(self.scratch[pos..], fields);
    if (encoded.fields != fields.len) return error.HttpHeadersOversize;
    const id: u31 = @intCast(self.next_id);
    self.next_id += 2;
    st.id = id;
    st.send_window = self.initial_window;
    st.recv_window = stream_window;
    st.send_fin = st.outbound == null and st.req.body.len == 0;
    try self.write(.headers, id, if (st.send_fin) 5 else 4, self.scratch[0 .. pos + encoded.written]);
}

fn sendBody(self: *Http2, s: *Session, st: *Stream) !void {
    // Keep the normal OS buffer for small writes. A large duplex
    // transfer can otherwise block between successive TLS records.
    const body = st.body();
    // A streaming source reports EOF separately. END_STREAM on an
    // empty DATA frame consumes no stream or connection window.
    if (body.len == 0) {
        if (st.endsBody()) {
            if (self.full()) return;
            try self.write(.data, @intCast(st.id.?), 1, "");
            st.send_fin = true;
            st.completeWrite();
        }
        return;
    }
    if (!self.wide_send and body.len >= receive_frame_limit) {
        if (windows) @import("tcp_windows.zig").bulkWindows(self.tcp.stream, 0, 2 << 20);
        if (linux and self.queueWireBytes() and self.tcp.secure != null) {
            // Batch several TLS records per sendmsg without changing the
            // reader's buffers or reserving memory for idle connections.
            if (self.allocator.alloc(u8, Outbox.bulk_tx)) |buf| {
                self.large_output = buf;
                self.tcp.growOutput(buf);
            } else |_| {}
        }
        self.wide_send = true;
    }
    if (windows and body.len > Outbox.threshold) try self.shareFrames();
    // A large upload can fill a socket before its first response.
    // Stage it in writer-sized batches, keeping the lock available for
    // the reader. Smaller nonblocking transfers can go straight to TCP.
    const limit: usize = if (!self.queueWireBytes())
        Outbox.threshold
    else if (body.len > Outbox.threshold and s.streams.first == s.streams.last)
        Outbox.batch
    else
        stream_window;
    while (st.sent < body.len and self.send_window > 0 and st.send_window > 0) {
        if (self.full()) return;
        const remaining = body[st.sent..];
        if ((remaining.len > limit or self.written_since_input >= limit) and self.staging() == null)
            try self.startUpload(s);
        const n = @min(remaining.len, self.send_frame_limit, @as(usize, @intCast(@min(self.send_window, st.send_window))));
        st.send_fin = n == remaining.len and st.endsBody();
        try self.write(.data, @intCast(st.id.?), @intFromBool(st.send_fin), remaining[0..n]);
        self.written_since_input += n;
        st.sent += n;
        st.req.advance();
        self.send_window -= @intCast(n);
        st.send_window -= @intCast(n);
    }
    st.completeWrite();
}

// Bound a burst of asynchronous uploads so responses can make
// progress while more calls arrive. The session writer ends this turn
// on new work or a short timeout even if the peer hasn't replied.
fn bufferedUpload(st: *const Stream) bool {
    return !st.isTunnel() and st.req.buffersResponse() and st.req.body.len != 0;
}

pub fn drive(self: *Http2, s: *Session) !void {
    const limited = linux and self.upload_turn != .unrestricted;
    var uploads: usize = 0;
    var used: u32 = 0;
    var it = s.streams.first;
    while (it) |node| : (it = node.next) {
        const st = Stream.fromNode(node);
        if (st.id == null or !st.canSend()) continue;
        if (limited and bufferedUpload(st)) uploads += 1;
        used += 1;
        if (!st.send_fin) try self.sendBody(s, st);
    }
    it = s.streams.first;
    while (it != null and used < self.limit) : (it = it.?.next) {
        const st = Stream.fromNode(it.?);
        if (st.id != null or st.done()) continue;
        if (self.full()) break;
        if (st.isTunnel()) {
            if (!self.settings_seen) continue;
            if (!self.extended_connect) {
                st.fail(error.ExtendedConnectUnsupported);
                continue;
            }
        }
        if (limited and bufferedUpload(st)) {
            if (uploads >= 16) {
                self.upload_turn = .awaiting;
                break;
            }
            uploads += 1;
        }
        try self.sendHeaders(s, st);
        if (st.done()) continue;
        used += 1;
        if (!st.send_fin) try self.sendBody(s, st);
        // Let the peer start work on the first upload while we encode
        // the rest. Keep the usual coalescing for header-only requests.
        if ((windows or (linux and st.req.body.len >= minimum_frame)) and
            used == 1 and st.req.body.len != 0 and it.?.next != null)
            try self.flush();
    }
    if (windows and used >= 16) try self.shareFrames();
    s.waiting = false;
    while (it) |node| : (it = node.next) {
        const pending = Stream.fromNode(node);
        if (pending.id == null and !pending.done()) {
            s.waiting = true;
            break;
        }
    }
    try self.flush();
}

// Smaller frames let a busy connection return receive credit sooner
// and keep a large body from delaying other streams' HEADERS. Advertise
// the change once and tolerate the previous size until the SETTINGS ACK.
fn shareFrames(self: *Http2) !void {
    if (self.settings_sent != 1) return;
    try self.write(.settings, 0, 0, "\x00\x05" ++ be32(shared_frame_limit));
    self.settings_sent += 1;
}

pub fn release(self: *Http2, st: *Stream) !void {
    if (!st.ended or !st.send_fin)
        try self.write(.rst_stream, @intCast(st.id.?), 0, &be32(@backingInt(frame.ErrorCode.cancel)));
}

fn settings(self: *Http2, s: *Session, values: frame.payload.Settings) !void {
    if (!self.settings_seen) self.limit = std.math.maxInt(u32);
    self.settings_seen = true;
    var entries = values.iterate();
    while (entries.next()) |setting| {
        const v = setting.value;
        switch (setting.identifier) {
            // Some servers explicitly confirm that push is disabled.
            .enable_push => if (v != 0) return error.Http2ProtocolError,
            @fromBackingInt(@intCast(0x08)) => { // RFC 8441, SETTINGS_ENABLE_CONNECT_PROTOCOL
                if (v > 1 or (self.extended_connect and v == 0)) return error.Http2ProtocolError;
                self.extended_connect = v == 1;
            },
            .header_table_size => {
                self.table_new = @min(v, table_size);
                self.table_min = @min(self.table_min, self.table_new);
            },
            .max_concurrent_streams => self.limit = v,
            .max_header_list_size => self.list_max = v,
            .initial_window_size => {
                if (v > max_window) return error.FlowControlError;
                var it = s.streams.first;
                while (it) |node| : (it = node.next) {
                    const st = Stream.fromNode(node);
                    if (st.id == null or !st.canSend()) continue;
                    st.send_window += v - self.initial_window;
                    if (st.send_window > max_window) return error.FlowControlError;
                }
                self.initial_window = v;
            },
            .max_frame_size => {
                if (v < minimum_frame or v > frame.Header.max_frame_size_max) return error.Http2ProtocolError;
                self.send_frame_limit = @min(v, receive_frame_limit);
            },
            _ => {},
        }
    }
    try self.write(.settings, 0, 1, "");
    try self.drive(s);
}

fn headers(self: *Http2, s: *Session, block: frame.BlockAssembler.Block) !void {
    const id = block.stream_identifier;
    if (id & 1 == 0 or id >= self.next_id or block.frame_type == .push_promise) return error.Http2ProtocolError;
    const st = s.find(id);
    const trailer = if (st) |stream| stream.result.status != 0 else false;
    var fields = self.decoder.iterate(&self.scratch, block.fragment);
    try Stream.headers(st, .http2, &fields);
    if (st) |stream| {
        if (trailer and !block.end_stream) stream.fail(error.InvalidResponse);
        if (block.end_stream) stream.finish();
    }
}

fn receiveData(self: *Http2, s: *Session, header: frame.Header, data: []const u8) !void {
    // The flow-controlled length includes padding and the pad length byte.
    const id = header.stream_identifier;
    const len = header.length;
    if (len > self.recv_window) return error.FlowControlError;
    self.recv_window -= len;
    if (connection_window - self.recv_window >= connection_refill) {
        try self.increment(0, connection_window - self.recv_window);
        self.recv_window = connection_window;
    }
    const st = s.find(id) orelse return;
    if (st.done()) return;
    if (len > st.recv_window) return st.fail(error.FlowControlError);
    st.recv_window -= len;
    st.append(data);
    if (header.has(.end_stream)) {
        st.finish();
    } else if (!st.done() and !st.paused and st.recv_window < stream_window / 2) {
        if (st.shouldPause()) {
            st.paused = true;
            return;
        }
        try self.refill(st);
    }
}

fn refill(self: *Http2, st: *Stream) !void {
    try self.increment(@intCast(st.id.?), stream_window - st.recv_window);
    st.recv_window = stream_window;
}

pub fn resumeStream(self: *Http2, _: *Session, st: *Stream) !void {
    try self.refill(st);
    try self.flush();
}

// While waiting for a buffered response to a large upload, return
// bounded stream credit as the peer grants more send credit. This gives
// both TCP directions traffic during a long sequence of WINDOW_UPDATEs.
// The peer can increase its window independently of consumption. Cap
// the boost to one window and never apply it to a paused consumer.
fn extraCredit(sent: usize, outstanding: i64, current: u32) u32 {
    const pending: usize = @intCast(@max(0, outstanding));
    const target: u32 = @intCast(@min(sent -| pending, stream_window));
    const delta = target -| (current -| stream_window);
    return if (delta >= 128 << 10) delta else 0;
}

fn process(self: *Http2, s: *Session, header: frame.Header, bytes: []const u8) !void {
    if (!self.settings_seen and (header.frame_type != .settings or header.has(.ack))) return error.Http2ProtocolError;
    const id = header.stream_identifier;
    const payload = try frame.payload.parse(header, bytes);
    switch (try self.assembler.accept(header, &payload)) {
        .block => |block| return self.headers(s, block),
        .fragment => return,
        .passthrough => {},
    }
    if (id > 0 and (id & 1 == 0 or id >= self.next_id)) switch (payload) {
        .priority, .unknown => {},
        else => return error.Http2ProtocolError,
    };
    switch (payload) {
        .data => |p| try self.receiveData(s, header, p.data),
        .settings => |values| {
            if (header.has(.ack)) {
                if (self.settings_acked == self.settings_sent) return error.Http2ProtocolError;
                self.settings_acked += 1;
            } else try self.settings(s, values);
        },
        .ping => |p| if (!header.has(.ack)) try self.write(.ping, 0, 1, p.opaque_data),
        .goaway => |p| s.goAway(@as(u64, p.last_stream_identifier) + 1),
        .rst_stream => |p| {
            if (s.find(id)) |st| {
                s.clearIndex(st);
                st.id = null;
                st.fail(if (p.error_code == .refused_stream) error.StreamRefused else error.StreamReset);
            }
        },
        .window_update => |p| {
            // drive() exhausts all available send credit. Only a window
            // crossing back above zero can unblock a writer. A peer may
            // send several updates per DATA frame during a large upload.
            if (id == 0) {
                const blocked = self.send_window == 0;
                self.send_window += p.increment;
                if (self.send_window > max_window) return error.FlowControlError;
                if (blocked) try self.drive(s);
            } else if (s.find(id)) |st| {
                const blocked = st.send_window <= 0;
                st.send_window += p.increment;
                if (st.send_window > max_window) return st.fail(error.FlowControlError);
                if (windows and st.send_fin and st.sent >= 128 << 10 and st.result.status == 0 and
                    !st.isTunnel() and !st.done() and st.req.buffersResponse())
                {
                    const credit = extraCredit(st.sent, self.initial_window - st.send_window, st.recv_window);
                    if (credit != 0) {
                        try self.increment(id, credit);
                        st.recv_window += credit;
                    }
                }
                if (blocked and st.send_window > 0 and self.send_window > 0 and
                    st.canSend() and !st.send_fin) try self.drive(s);
            }
        },
        .priority, .unknown => {},
        else => return error.Http2ProtocolError,
    }
    try self.flush();
}

const Packet = struct { header: frame.Header, data: []const u8 };

pub fn canHandoff(self: *Http2) bool {
    // Nested TLS has an additional input buffer and no short-read adapter.
    return self.tcp.proxy_tls == null;
}

pub fn buffered(self: *Http2) bool {
    return self.tcp.in.interface.bufferedLen() != 0 or self.tcp.input().bufferedLen() != 0;
}

fn readFrame(self: *Http2) !Packet {
    const r = self.tcp.input();
    // Do not consume a partial frame. If a short read expires, the next
    // task can start here again, including for split HEADERS or DATA.
    const header = try frame.Header.parse(try r.peek(frame.Header.octets));
    try header.validate(if (self.settings_acked >= 2) shared_frame_limit else receive_frame_limit);
    const need = frame.Header.octets + header.length;
    // A TLS reader may decrypt a whole record to finish the frame. Grow
    // only after seeing a valid large frame and preserve any prefetched
    // bytes, including the header and a partially received payload.
    const extra: usize = if (self.tcp.secure != null or self.tcp.proxy_tls != null) Client.Tls.min_buffer_len else 0;
    if (r.buffer.len < need + extra) {
        std.debug.assert(self.large_input.len == 0);
        self.large_input = try self.allocator.alloc(u8, frame.Header.octets + receive_frame_limit + extra);
        const unread = r.buffered();
        @memcpy(self.large_input[0..unread.len], unread);
        r.buffer = self.large_input;
        r.seek = 0;
        r.end = unread.len;
    }
    const frame_bytes = try r.take(need);
    return .{ .header = header, .data = frame_bytes[frame.Header.octets..] };
}

pub fn receive(self: *Http2, deadline: ?std.Io.Timestamp) !?Packet {
    if (@import("builtin").os.tag != .linux or deadline == null) return try self.readFrame();
    const burst = &self.tcp.burst;
    burst.until = deadline;
    defer {
        burst.until = null;
        burst.interrupted = null;
    }
    return self.readFrame() catch |err| {
        const reason = burst.interrupted orelse return err;
        return switch (reason) {
            error.Canceled => return error.Canceled,
            error.ConcurrencyUnavailable, error.Timeout => null,
        };
    };
}

pub fn processInput(self: *Http2, s: *Session, packet: Packet) !void {
    defer s.deliverHeads();
    self.written_since_input = 0;
    try self.process(s, packet.header, packet.data);
    if (s.waiting) {
        try self.drive(s);
        if (linux and !s.waiting and self.upload_turn == .awaiting) s.submitted.set(s.client.io);
    }
}

test "duplex upload credit stays bounded when the peer adjusts its window" {
    const expect = std.testing.expect;
    const step = 128 << 10;
    const sent = 4 * stream_window;
    try expect(extraCredit(sent, sent + 1, stream_window) == 0);
    try expect(extraCredit(sent, sent - step + 1, stream_window) == 0);
    try expect(extraCredit(sent, sent - step, stream_window) == step);
    try expect(extraCredit(sent, sent - step, stream_window + step) == 0);
    try expect(extraCredit(sent, -max_window, stream_window + step) == stream_window - step);
    try expect(extraCredit(sent, 0, 2 * stream_window) == 0);
}
