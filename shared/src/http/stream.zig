//! One logical HTTP/2 or HTTP/3 request. Only the session lock protects wire
//! state. User code runs on the waiting task, never on the connection reader.
const std = @import("std");
const h2 = @import("h2");
const h3 = @import("h3");
const Client = @import("../http_client.zig");
const Stream = @This();
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Field = h2.hpack.Field;
pub const limit = 16 << 10;

// RFC 7541 and RFC 9204 use the same fields. Keep backing bytes in one
// fixed scratch space and ask the encoder to leave user secrets unindexed.
pub const Fields = struct {
    scratch: [limit]u8 = undefined,
    items: [134]Field = undefined,
    count: usize = 0,
    size: usize = 0,

    fn add(self: *Fields, name: Str, value: Str, private: bool) !void {
        self.size += name.len + value.len + 32;
        if (self.size > limit or self.count == self.items.len) return error.HttpHeadersOversize;
        self.items[self.count] = .{ .name = name, .value = value, .never_indexed = private };
        self.count += 1;
    }

    pub fn build(self: *Fields, uri: std.Uri, req: Client.Request) ![]const Field {
        self.count = 0;
        self.size = 0;
        var w: Io.Writer = .fixed(&self.scratch);
        try self.add(":method", @tagName(req.method), false);
        try self.add(":scheme", if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) "https" else "http", false);
        w.print("{f}", .{uri.fmt(.{ .authority = true })}) catch return error.HttpHeadersOversize;
        try self.add(":authority", w.buffered(), false);
        const before = w.end;
        w.print("{f}", .{uri.fmt(.{ .path = true, .query = true })}) catch return error.HttpHeadersOversize;
        try self.add(":path", w.buffered()[before..], uri.query != null);
        // Only a WebSocket tunnel may reach the multiplexed drivers with CONNECT.
        if (req.method == .CONNECT) {
            try self.add(":protocol", "websocket", false);
            try self.add("sec-websocket-version", "13", false);
        } else try self.add("accept-encoding", "identity", false);
        if (req.upload == null and req.method != .CONNECT and (req.method.requestHasBody() or req.body.len != 0)) {
            const at = w.end;
            w.print("{d}", .{req.body.len}) catch return error.HttpHeadersOversize;
            try self.add("content-length", w.buffered()[at..], false);
        }
        for (req.headers) |header| {
            const name = w.writableSlice(header.name.len) catch return error.HttpHeadersOversize;
            std.ascii.lowerString(name, header.name);
            if (std.mem.eql(u8, name, "keep-alive") or std.mem.eql(u8, name, "http2-settings")) return error.InvalidHeader;
            const index = std.mem.eql(u8, name, "accept") or std.mem.eql(u8, name, "content-type") or std.mem.eql(u8, name, "user-agent");
            try self.add(name, std.mem.trim(u8, header.value, " \t"), !index);
        }
        return self.items[0..self.count];
    }
};

node: std.DoublyLinkedList.Node = .{},
stage: enum { queued, active, detached } = .queued,
terminal: ?*const fn (*Stream) void = null,
// Nonblocking header callbacks run at a frame boundary, outside the lock.
// A pending callback holds the stream alive even if FIN arrives with HEADERS.
head_node: std.DoublyLinkedList.Node = .{},
head_state: enum { idle, queued, running } = .idle,
/// Buffered, individually awaited responses can be handed off during a read burst.
detach: ?*@import("session.zig") = null,
group: ?*Group = null,
outbound: ?*@import("outbound.zig") = null,
io: Io,
a: Allocator,
buffer_allocator: Allocator,
req: Client.Request,
uri: std.Uri,
result: Client.Response,
ready: Io.Event = .unset,
id: ?u64 = null,
sent: usize = 0,
prefix: []u8 = &.{},
prefix_offset: usize = 0,
send_window: i64 = 0,
recv_window: u32 = 0,
send_fin: bool = false,
received: u64 = 0,
expected: ?u64 = null,
interim: u8 = 0,
no_body: bool = false,
trailers: bool = false,
ended: bool = false,
err: ?anyerror = null,
head_delivered: bool = false,
paused: bool = false,
mode: Client.BodyMode = .buffer,
data: std.ArrayList(u8) = .empty,

pub fn init(io: Io, a: Allocator, transport: Allocator, uri: std.Uri, req: Client.Request, protocol: Client.Protocol) Stream {
    // During callbacks the request arena can be in use while the reader is receiving DATA.
    return .{ .io = io, .a = a, .buffer_allocator = if (req.receiver == null) a else transport, .uri = uri, .req = req, .result = .{ .status = 0, .protocol = protocol } };
}

pub fn fromNode(node: *std.DoublyLinkedList.Node) *Stream {
    return @alignCast(@fieldParentPtr("node", node));
}

pub fn deinit(self: *Stream) void {
    self.result.deinit(self.a);
    self.data.deinit(self.buffer_allocator);
    self.a.free(self.prefix);
}

pub fn fail(self: *Stream, err: anyerror) void {
    if (self.err != null or (self.ended and !self.isTunnel())) return;
    self.err = err;
    self.signal();
}

/// A peer can send END_STREAM with its Close frame. Our Close reply is
/// still allowed on the other half of that stream.
pub fn canSend(self: *const Stream) bool {
    return self.err == null and (!self.ended or self.isTunnel());
}

pub fn isTunnel(self: *const Stream) bool {
    return self.req.method == .CONNECT;
}

pub fn body(self: *const Stream) Str {
    return if (self.outbound) |out| out.bytes else self.req.body;
}

pub fn endsBody(self: *const Stream) bool {
    return if (self.outbound) |out| out.ending else true;
}

pub fn completeWrite(self: *Stream) void {
    if (self.outbound) |out| {
        if (self.send_fin or (self.sent != 0 and self.sent == out.bytes.len)) out.ready.set(self.io);
    }
}

pub fn done(self: *Stream) bool {
    return self.ended or self.err != null;
}

/// Feed the complete iterator before returning an HTTP error. HPACK's dynamic
/// table is shared even with reset streams. Compression errors are fatal.
pub fn headers(self: ?*Stream, comptime protocol: Client.Protocol, fields: anytype) !void {
    const st = self orelse {
        while (try fields.next()) |_| {}
        return;
    };
    if (st.done()) {
        while (try fields.next()) |_| {}
        return;
    }
    const trailer = st.result.status != 0;
    var validator = if (protocol == .http2)
        h2.fields.MessageValidator.init(.{ .kind = if (trailer) .trailer else .response, .rules = .strict })
    else
        h3.fields.MessageValidator.init(.{ .kind = if (trailer) .trailer else .response });
    // Head.parse and existing Receiver consumers expect an HTTP/1-shaped
    // header view. The wire protocol is reported separately in Response.
    const capture = !trailer and (st.req.receiver != null or st.req.capture_headers);
    var scratch: [limit]u8 = undefined;
    var raw: Io.Writer = .fixed(&scratch);
    var status: u16 = 0;
    var encoding_ok = true;
    while (try fields.next()) |f| {
        if (st.err != null) continue;
        validator.field(&f) catch {
            st.fail(error.InvalidHeader);
            continue;
        };
        if (std.mem.eql(u8, f.name, ":status")) {
            status = std.fmt.parseInt(u16, f.value, 10) catch 0;
            if (capture) raw.print("HTTP/1.1 {s} \r\n", .{f.value}) catch st.fail(error.HttpHeadersOversize);
        } else {
            if (std.mem.eql(u8, f.name, "content-encoding") and !std.ascii.eqlIgnoreCase(f.value, "identity")) encoding_ok = false;
            if (capture) raw.print("{s}: {s}\r\n", .{ f.name, f.value }) catch st.fail(error.HttpHeadersOversize);
        }
    }
    if (st.err != null) return;
    validator.finish() catch return st.fail(error.InvalidHeader);
    if (trailer) {
        if (st.isTunnel()) return st.fail(error.InvalidResponse);
        if (st.trailers or validator.contentLength() != null) return st.fail(error.InvalidResponse);
        st.trailers = true;
        return;
    }
    if (status == 101 or status < 100 or status >= 600) return st.fail(error.InvalidStatus);
    if (status < 200) {
        st.interim += 1;
        if (st.interim > 8) return st.fail(error.InvalidResponse);
        return;
    }
    if (st.isTunnel()) {
        if (status >= 300 or validator.contentLength() != null) return st.fail(error.WsHandshakeRejected);
    } else st.no_body = st.req.method == .HEAD or status == 204 or status == 304;
    if (!st.no_body and !encoding_ok) return st.fail(error.UnsupportedEncoding);
    if (!st.no_body) {
        st.expected = validator.contentLength();
        if ((st.expected orelse 0) > st.req.bodyLimit()) return st.fail(error.StreamTooLong);
    }
    if (capture) {
        raw.writeAll("\r\n") catch return st.fail(error.HttpHeadersOversize);
        st.result.headers = st.a.dupe(u8, raw.buffered()) catch |err| return st.fail(err);
    }
    st.result.status = status;
    if (st.req.headers_at) |at| at.* = Io.Clock.awake.now(st.io);
    st.req.advance();
    if (st.terminal != null and st.req.receiver != null) {
        std.debug.assert(st.req.buffersResponse() and st.head_state == .idle);
        st.head_state = .queued;
        st.detach.?.heads.append(&st.head_node);
    } else if (st.req.receiver != null or st.isTunnel()) st.ready.set(st.io);
}

pub fn append(self: *Stream, chunk: Str) void {
    if (self.done()) return;
    if (self.result.status == 0 or self.trailers or (self.no_body and chunk.len != 0)) return self.fail(error.InvalidResponse);
    if (chunk.len > self.req.bodyLimit() - self.received) return self.fail(error.StreamTooLong);
    self.received += chunk.len;
    if (self.expected) |len| if (self.received > len) return self.fail(error.InvalidResponse);
    if (chunk.len == 0) return;
    self.req.advance();
    if (self.req.response_buffer) |out| {
        const end: usize = @intCast(self.received);
        @memcpy(out[end - chunk.len .. end], chunk);
        return;
    }
    // A declared size alone should not reserve a large allocation. Once
    // 64 KiB have actually arrived, avoid repeated reallocations when a
    // known-length body grows. Streaming receivers keep their own limits.
    const first = 64 << 10;
    const growing = self.received > first and self.received - chunk.len <= first;
    if ((self.data.capacity == 0 or growing) and self.req.buffersResponse()) {
        const cap: u64 = if (growing) 1 << 20 else first;
        const n = @max(chunk.len, @min(self.expected orelse 0, cap));
        self.data.ensureTotalCapacityPrecise(self.buffer_allocator, @intCast(n)) catch |err| return self.fail(err);
    }
    self.data.appendSlice(self.buffer_allocator, chunk) catch |err| return self.fail(err);
    if (self.isTunnel() or (self.req.receiver != null and self.mode != .buffer)) self.ready.set(self.io);
}

/// Stop extending this stream's flow-control window while a callback is
/// busy. A whole frame or the remaining advertised credit may still arrive.
pub fn shouldPause(self: *const Stream) bool {
    return (self.isTunnel() or (self.req.receiver != null and (!self.head_delivered or self.mode == .stream))) and
        self.data.items.len >= 256 << 10;
}

pub fn finish(self: *Stream) void {
    if (self.done()) return;
    if (self.result.status == 0) return self.fail(error.InvalidResponse);
    if (self.expected) |len| if (self.received != len) return self.fail(error.TruncatedResponse);
    self.ended = true;
    self.signal();
}

pub const Group = struct {
    remaining: usize,
    ready: Io.Event = .unset,
    failure: ?anyerror = null,
};

pub fn signal(self: *Stream) void {
    if (self.head_state != .idle) return;
    if (self.ended and self.stage == .active) {
        if (self.detach) |session| session.detachFinished(self);
    }
    if (self.outbound) |out| out.ready.set(self.io);
    if (self.group) |g| {
        g.remaining -= 1;
        if (self.err != null and g.failure == null) g.failure = self.err;
        if (g.remaining == 0 or g.failure != null) g.ready.set(self.io);
    } else if (self.terminal) |complete| complete(self) else self.ready.set(self.io);
}

pub fn deliverHead(self: *Stream) !Client.BodyMode {
    const sink = self.req.receiver.?;
    const head = try Client.Head.parse(self.result.headers);
    return sink.on_head(sink.ctx, head);
}

/// Wait for the next result or callback. The reader may continue decoding
/// other streams during a slow callback, including one that submits a request.
pub fn wait(self: *Stream, session: *@import("session.zig"), end: ?Io.Timestamp) anyerror!Client.Response {
    const mutex = &session.mutex;
    var parts: std.ArrayList(u8) = .empty;
    defer parts.deinit(self.buffer_allocator);
    while (true) {
        try Client.waitFor(self.io, &self.ready, self.req, end);
        mutex.lockUncancelable(self.io);
        defer mutex.unlock(self.io);
        self.ready.reset();
        if (self.err) |err| return err;
        if (self.req.receiver) |sink| {
            if (!self.head_delivered) {
                mutex.unlock(self.io);
                const mode = self.deliverHead();
                mutex.lockUncancelable(self.io);
                self.mode = try mode;
                self.head_delivered = true;
                if (self.mode == .buffer and self.paused) session.resumeStream(self);
                if (self.err) |err| return err;
                if (self.mode == .stream and sink.on_chunk == null) return error.MissingReceiver;
            }
            if (self.mode == .stream and self.data.items.len != 0) {
                std.mem.swap(std.ArrayList(u8), &parts, &self.data);
                mutex.unlock(self.io);
                const res = sink.on_chunk.?(sink.ctx, parts.items);
                parts.clearRetainingCapacity();
                mutex.lockUncancelable(self.io);
                res catch |err| {
                    if (err != error.PrefixComplete) return err;
                    self.mode = .skip;
                    return self.take();
                };
                if (self.paused and !self.shouldPause()) session.resumeStream(self);
                if (self.err) |err| return err;
                if (self.data.items.len != 0) continue;
            }
        }
        if (!self.ended and self.mode != .skip) continue;
        return self.take();
    }
}

pub fn take(self: *Stream) !Client.Response {
    if (self.err) |err| return err;
    std.debug.assert(self.ended or self.mode == .skip);
    if (self.req.response_buffer) |out| {
        self.result.body = out[0..@intCast(self.received)];
        self.result.borrowed_body = true;
    } else if (self.mode == .buffer) {
        self.result.body = if (self.a.ptr == self.buffer_allocator.ptr and self.a.vtable == self.buffer_allocator.vtable)
            try self.data.toOwnedSlice(self.a)
        else
            try self.a.dupe(u8, self.data.items);
    }
    if (!self.req.capture_headers) {
        self.a.free(self.result.headers);
        self.result.headers = &.{};
    }
    const result = self.result;
    self.result = .{ .status = 0 };
    return result;
}
