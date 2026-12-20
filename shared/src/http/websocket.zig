//! RFC 6455 with HTTP/1.1 Upgrade or RFC 8441 / 9220 extended CONNECT.
//! One receiver at a time,
//! concurrent writers allowed. Join async operations before destroy().
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const Client = @import("../http_client.zig");
const WebSocket = @This();
pub const Frame = @import("ws_frame.zig");
const Session = @import("session.zig");
const Tunnel = @import("tunnel.zig");
const Transport = union(enum) { tcp: *Client.Connection, tunnel: *Tunnel };
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub const Options = struct {
    url: Str,
    /// Explicit http2/http3 require extended CONNECT. Auto negotiates h2 on
    /// TLS and can fall back to Upgrade before sending a CONNECT request.
    protocol: Client.Protocol = .http1,
    headers: []const std.http.Header = &.{},
    proxy_url: Str = "",
    address: ?Io.net.IpAddress = null,
    timeout_ms: ?u32 = 15_000,
};

pub const View = struct { is_binary: bool, data: Str };

pub const Message = struct {
    is_binary: bool,
    data: []u8,

    pub fn deinit(self: Message, a: Allocator) void {
        a.free(self.data);
    }
};

client: *Client,
transport: Transport,
protocol: Str = "",
send_mutex: Io.Mutex = .init,
bulk: bool = false,
bulk_write: ?[]u8 = null,
closed: std.atomic.Value(bool) = .init(false),
close_sent: bool = false,
readable: Io.Event = .unset,
pending: ?Io.Future(anyerror!Message) = null,
peer_code: std.atomic.Value(u16) = .init(1006),
masks: std.Random.DefaultCsprng,

pub fn connect(client: *Client, options: Options) anyerror!*WebSocket {
    const ms = options.timeout_ms orelse return open(client, options, null);
    if (ms == 0) return error.Timeout;
    const io = client.io;
    var done: Io.Event = .unset;
    var op = try io.concurrent(open, .{ client, options, &done });
    done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(ms) } }) catch |err| {
        if (op.cancel(io)) |ws| ws.destroy() else |_| {}
        return err;
    };
    return op.await(io);
}

pub fn connectAsync(client: *Client, options: Options) !Io.Future(anyerror!*WebSocket) {
    return client.io.concurrent(connect, .{ client, options });
}

fn open(client: *Client, options: Options, done: ?*Io.Event) anyerror!*WebSocket {
    defer if (done) |event| event.set(client.io);
    const uri = try Client.parseEndpoint(options.url, true);
    try Client.checkHeaders(options.headers);
    var protocols: Str = "";
    for (options.headers) |h| {
        if (!std.ascii.startsWithIgnoreCase(h.name, "sec-websocket-")) continue;
        if (!std.ascii.eqlIgnoreCase(h.name, "sec-websocket-protocol")) return error.InvalidHeader;
        var values = std.mem.splitScalar(u8, h.value, ',');
        while (values.next()) |v| if (!token(std.mem.trim(u8, v, " \t"))) return error.InvalidHeader;
        protocols = h.value;
    }
    var host: [Io.net.HostName.max_len]u8 = undefined;
    var route = try Client.Route.init(uri, &host, options.address, options.proxy_url);
    const proxy = try Client.checkedProxy(route, options.protocol);
    var secret: [std.Random.DefaultCsprng.secret_seed_length + 16]u8 = undefined;
    try client.io.randomSecure(&secret);
    const ws = try client.allocator.create(WebSocket);
    errdefer client.allocator.destroy(ws);
    ws.* = .{ .client = client, .transport = undefined, .masks = .init(secret[16..].*) };
    if (options.protocol != .http1 and (route.tls or options.protocol != .auto)) {
        switch (try Session.acquire(client, route, proxy, options.protocol, 1)) {
            .http1 => |tcp| return ws.upgrade(tcp, options, uri, protocols, secret[0..16]),
            .session => |s| {
                const tunnel = Tunnel.open(s, uri, route.tls, options.headers) catch |err| blk: {
                    s.release();
                    if (err != error.ExtendedConnectUnsupported or options.protocol != .auto) return err;
                    break :blk null;
                };
                if (tunnel) |t| {
                    errdefer t.destroy();
                    const selected = try validateHeaders(t.st.result.headers, null, protocols);
                    ws.transport = .{ .tunnel = t };
                    ws.protocol = try client.allocator.dupe(u8, selected);
                    return ws;
                }
            },
        }
    }
    route.websocket = true;
    return ws.upgrade(try client.connect(route, proxy, .http1), options, uri, protocols, secret[0..16]);
}

pub fn httpVersion(self: *const WebSocket) Client.Protocol {
    return switch (self.transport) {
        .tcp => .http1,
        .tunnel => |t| t.st.result.protocol,
    };
}

fn upgrade(ws: *WebSocket, tcp: *Client.Connection, options: Options, uri: std.Uri, protocols: Str, nonce: *const [16]u8) !*WebSocket {
    errdefer tcp.close(ws.client);
    var key: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key, nonce);
    const w = tcp.output();
    try w.print("GET {f} HTTP/1.1\r\nHost: {f}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n", .{
        uri.fmt(.{ .path = true, .query = true }), uri.fmt(.{ .authority = true }), &key,
    });
    for (options.headers) |header| try w.print("{s}: {s}\r\n", .{ header.name, header.value });
    try w.writeAll("\r\n");
    try tcp.flush();

    var r = tcp.reader();
    const raw = try r.receiveHead();
    const selected = try validate(raw, &key, protocols);
    ws.transport = .{ .tcp = tcp };
    ws.protocol = try ws.client.allocator.dupe(u8, selected);
    return ws;
}

fn token(value: Str) bool {
    if (value.len == 0) return false;
    for (value) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_" ++ "\x60" ++ "|~", c) == null) return false;
    return true;
}

fn contains(list: Str, needle: Str, insensitive: bool) bool {
    var items = std.mem.splitScalar(u8, list, ',');
    while (items.next()) |v| {
        const name = std.mem.trim(u8, v, " \t");
        if (if (insensitive) std.ascii.eqlIgnoreCase(name, needle) else std.mem.eql(u8, name, needle)) return true;
    }
    return false;
}

/// RFC 6455 handshake value for an HTTP/1.1 Upgrade.
pub fn acceptKey(key: Str) [28]u8 {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update(guid);
    var encoded: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&encoded, &sha.finalResult());
    return encoded;
}

fn validate(raw: Str, key: Str, protocols: Str) !Str {
    if (!std.mem.startsWith(u8, raw, "HTTP/1.1 101 ")) return error.WsHandshakeRejected;
    return validateHeaders(raw, &acceptKey(key), protocols);
}

fn validateHeaders(raw: Str, expected: ?Str, protocols: Str) !Str {
    const head = Client.Head.parse(raw) catch return error.WsHandshakeRejected;
    var accepted = false;
    var upgraded = false;
    var connection = false;
    var protocol: Str = "";
    var it = head.iterateHeaders();
    while (it.next()) |header| {
        const name = header.name;
        const value = std.mem.trim(u8, header.value, " \t");
        if (std.ascii.eqlIgnoreCase(name, "connection")) {
            connection = connection or contains(value, "upgrade", true);
        } else if (std.ascii.eqlIgnoreCase(name, "upgrade")) {
            upgraded = upgraded or contains(value, "websocket", true);
        } else if (std.ascii.eqlIgnoreCase(name, "sec-websocket-accept")) {
            if (expected == null or accepted or !std.mem.eql(u8, value, expected.?)) return error.WsHandshakeRejected;
            accepted = true;
        } else if (std.ascii.eqlIgnoreCase(name, "sec-websocket-protocol")) {
            if (protocol.len != 0 or !token(value) or !contains(protocols, value, false)) return error.WsHandshakeRejected;
            protocol = value;
        } else if (std.ascii.eqlIgnoreCase(name, "sec-websocket-extensions")) return error.WsHandshakeRejected;
    }
    if (expected != null and (!accepted or !upgraded or !connection)) return error.WsHandshakeRejected;
    return protocol;
}

pub fn signalClose(self: *WebSocket) void {
    if (self.closed.swap(true, .acq_rel)) return;
    switch (self.transport) {
        .tcp => |c| c.stream.shutdown(self.client.io, .both) catch {},
        .tunnel => |t| t.interrupt(),
    }
}

pub fn destroy(self: *WebSocket) void {
    self.signalClose();
    if (self.pending) |*op| {
        if (op.cancel(self.client.io)) |msg| msg.deinit(self.client.allocator) else |_| {}
    }
    const a = self.client.allocator;
    switch (self.transport) {
        .tcp => |c| c.close(self.client),
        .tunnel => |t| t.destroy(),
    }
    if (self.bulk_write) |buf| a.free(buf);
    a.free(self.protocol);
    a.destroy(self);
}

pub fn closeCode(self: *const WebSocket) u16 {
    return self.peer_code.load(.acquire);
}

fn validCode(code: u16) bool {
    return switch (code) {
        1000...1003, 1007...1014, 3000...4999 => true,
        else => false,
    };
}

pub fn sendText(self: *WebSocket, data: Str) !void {
    if (!std.unicode.utf8ValidateSlice(data)) return error.InvalidUtf8;
    return self.send(1, data);
}

pub fn sendBinary(self: *WebSocket, data: Str) !void {
    return self.send(2, data);
}

pub fn sendPing(self: *WebSocket, data: Str) !void {
    if (data.len > 125) return error.MessageTooLarge;
    return self.send(9, data);
}

pub fn sendClose(self: *WebSocket, code: u16, reason: Str) !void {
    if (!validCode(code)) return error.InvalidCloseCode;
    if (reason.len > 123) return error.MessageTooLarge;
    if (!std.unicode.utf8ValidateSlice(reason)) return error.InvalidUtf8;
    var bytes: [125]u8 = undefined;
    std.mem.writeInt(u16, bytes[0..2], code, .big);
    @memcpy(bytes[2..][0..reason.len], reason);
    return self.send(8, bytes[0 .. 2 + reason.len]);
}

// Called only with send_mutex held. Leave the system defaults alone for
// normal chat, control messages and small batches.
fn prepareBurst(self: *WebSocket, bytes: usize) void {
    if (windows and !self.bulk and bytes >= 128 * 1024) {
        if (self.transport != .tcp) return;
        const tcp = self.transport.tcp;
        self.bulk = true;
        @import("tcp_windows.zig").bulkWindows(tcp.stream, 4 << 20, 4 << 20);
        // Size both writer buffers for two TLS records after the first
        // large transfer. Never relocate a reader or a nested proxy writer.
        if (tcp.secure == null or tcp.proxy_tls != null) return;
        const clear = tcp.output();
        const wire = &tcp.out.interface;
        if (clear.end != 0 or wire.end != 0) return;
        const plaintext = 2 * std.crypto.tls.max_ciphertext_inner_record_len;
        const buf = self.client.allocator.alloc(u8, plaintext + 2 * Client.Tls.min_buffer_len) catch return;
        self.bulk_write = buf;
        clear.buffer = buf[0..plaintext];
        wire.buffer = buf[plaintext..];
    }
}

/// One writer lock and one final flush. Each message is still an independent
/// RFC 6455 frame, with a new random mask. Validate before sending any data.
pub fn sendBatch(self: *WebSocket, messages: []const View) !void {
    if (messages.len == 0) return;
    var bytes: usize = 0;
    for (messages) |msg| {
        if (!msg.is_binary and !std.unicode.utf8ValidateSlice(msg.data)) return error.InvalidUtf8;
        if (windows) bytes +|= msg.data.len;
    }
    const io = self.client.io;
    try self.send_mutex.lock(io);
    defer self.send_mutex.unlock(io);
    if (self.closed.load(.acquire) or self.close_sent) return error.ConnectionClosed;
    errdefer self.signalClose();
    self.prepareBurst(bytes);
    for (messages) |msg| try self.writeFrame(if (msg.is_binary) 2 else 1, msg.data);
    try self.flush();
}

pub fn sendAsync(self: *WebSocket, msg: View) !Io.Future(anyerror!void) {
    return self.client.io.concurrent(sendData, .{ self, msg });
}

fn sendData(self: *WebSocket, msg: View) anyerror!void {
    return if (msg.is_binary) self.sendBinary(msg.data) else self.sendText(msg.data);
}

fn send(self: *WebSocket, opcode: u8, data: Str) !void {
    const io = self.client.io;
    try self.send_mutex.lock(io);
    defer self.send_mutex.unlock(io);
    if (self.closed.load(.acquire)) return error.ConnectionClosed;
    if (self.close_sent) return if (opcode == 8) {} else error.ConnectionClosed;
    if (opcode == 8) self.close_sent = true;
    errdefer self.signalClose();
    self.prepareBurst(data.len);
    try self.writeFrame(opcode, data);
    try self.flush();
}

fn flush(self: *WebSocket) !void {
    switch (self.transport) {
        .tcp => |c| try c.flush(),
        .tunnel => |t| try t.flush(self.close_sent),
    }
}

fn writeFrame(self: *WebSocket, opcode: u8, data: Str) !void {
    const w = switch (self.transport) {
        .tcp => |c| c.output(),
        .tunnel => |t| &t.output,
    };
    const len = data.len;
    var key: [4]u8 = undefined;
    self.masks.fill(&key);
    const size = Frame.headerSize(len, true);
    if (len < 126) {
        const frame = try w.writableSlice(size + len);
        Frame.putHeader(frame, opcode, len, key);
        Frame.mask(frame[size..], data, key);
        return;
    }
    Frame.putHeader(try w.writableSlice(size), opcode, len, key);
    var rest = data;
    while (rest.len != 0) {
        const available = try w.writableSliceGreedy(@min(rest.len, 4));
        const n = if (rest.len <= available.len) rest.len else available.len & ~@as(usize, 3);
        Frame.mask(available[0..n], rest[0..n], key);
        w.advance(n);
        rest = rest[n..];
    }
}

fn control(self: *WebSocket, opcode: u8, body: Str) !void {
    switch (opcode) {
        8 => {
            if (body.len == 1) return error.WsProtocolError;
            const code = if (body.len == 0) @as(u16, 1005) else std.mem.readInt(u16, body[0..2], .big);
            if (body.len != 0 and !validCode(code)) return error.WsProtocolError;
            if (body.len > 2 and !std.unicode.utf8ValidateSlice(body[2..])) return error.InvalidUtf8;
            self.peer_code.store(code, .release);
            self.send(8, body) catch {};
            return error.ConnectionClosed;
        },
        9 => try self.send(10, body),
        10 => {},
        else => return error.WsProtocolError,
    }
}

pub fn recvAsync(self: *WebSocket, a: Allocator, max: usize) !Io.Future(anyerror!Message) {
    return self.client.io.concurrent(recvAlloc, .{ self, a, max });
}

fn readPending(self: *WebSocket, max: usize) anyerror!Message {
    defer self.readable.set(self.client.io);
    return self.receive(self.client.allocator, max, null);
}

/// Bound the wait for a complete data message, including partial frames
/// and interleaved control traffic. A timeout preserves the in-flight read
/// in client-owned storage. Only one reader may use this socket at a time.
pub fn recvTimeout(self: *WebSocket, a: Allocator, max: usize, timeout_ms: u32) anyerror!Message {
    const io = self.client.io;
    if (self.pending == null) {
        if (self.closed.load(.acquire)) return error.ConnectionClosed;
        self.readable.reset();
        self.pending = try io.concurrent(readPending, .{ self, max });
    }
    try self.readable.waitTimeout(io, .{
        .duration = .{ .clock = .awake, .raw = .fromMilliseconds(timeout_ms) },
    });
    return self.finishPending(a, max, null);
}

fn finishPending(self: *WebSocket, a: Allocator, max: usize, dst: ?[]u8) anyerror!Message {
    const io = self.client.io;
    try self.readable.wait(io);
    const result = self.pending.?.await(io);
    self.pending = null;
    const msg = try result;
    const owner = self.client.allocator;
    if (msg.data.len > max) {
        msg.deinit(owner);
        return error.MessageTooLarge;
    }
    if (dst == null and a.ptr == owner.ptr and a.vtable == owner.vtable) return msg;
    defer msg.deinit(owner);
    const bytes = if (dst) |buffer| blk: {
        @memcpy(buffer[0..msg.data.len], msg.data);
        break :blk buffer[0..msg.data.len];
    } else try a.dupe(u8, msg.data);
    return .{ .is_binary = msg.is_binary, .data = bytes };
}

pub fn recvAlloc(self: *WebSocket, a: Allocator, max: usize) anyerror!Message {
    if (self.pending != null) return self.finishPending(a, max, null);
    return self.receive(a, max, null);
}

/// Read directly into caller memory. The result borrows the provided buffer.
pub fn recvInto(self: *WebSocket, buffer: []u8) anyerror!View {
    const a = self.client.allocator;
    const msg = if (self.pending != null)
        try self.finishPending(a, buffer.len, buffer)
    else
        try self.receive(a, buffer.len, buffer);
    return .{ .is_binary = msg.is_binary, .data = msg.data };
}

fn receive(self: *WebSocket, a: Allocator, max: usize, dst: ?[]u8) anyerror!Message {
    return self.readMessage(a, max, dst) catch |err| {
        if (self.closed.load(.acquire)) return error.ConnectionClosed;
        const code: u16 = switch (err) {
            error.WsProtocolError => 1002,
            error.InvalidUtf8 => 1007,
            error.MessageTooLarge => 1009,
            else => 0,
        };
        if (code != 0) self.sendClose(code, "") catch {};
        self.signalClose();
        return switch (err) {
            error.EndOfStream, error.ReadFailed => error.ConnectionClosed,
            else => err,
        };
    };
}

fn readMessage(self: *WebSocket, a: Allocator, max: usize, dst: ?[]u8) !Message {
    if (self.closed.load(.acquire)) return error.ConnectionClosed;
    const r = switch (self.transport) {
        .tcp => |c| c.input(),
        .tunnel => |t| &t.input,
    };
    var kind: u8 = 0;
    var out: std.ArrayList(u8) = if (dst) |buffer| .initBuffer(buffer) else .empty;
    errdefer if (dst == null) out.deinit(a);
    while (true) {
        const header = try Frame.readHeader(r, .server);
        const opcode: u8 = @backingInt(header.opcode);
        const fin = header.fin;
        const n = header.len;
        if (opcode >= 8) {
            try self.control(opcode, try r.take(@intCast(n)));
            continue;
        }
        if ((opcode == 0) != (kind != 0)) return error.WsProtocolError;
        if (opcode != 0) kind = opcode;
        if (n > max - out.items.len) return error.MessageTooLarge;
        const total = out.items.len + @as(usize, @intCast(n));
        if (dst == null) {
            if (fin) try out.ensureTotalCapacityPrecise(a, total) else try out.ensureTotalCapacity(a, total);
        }
        try r.readSliceAll(out.addManyAsSliceAssumeCapacity(@intCast(n)));
        if (!fin) continue;
        if (kind == 1 and !std.unicode.utf8ValidateSlice(out.items)) return error.InvalidUtf8;
        return .{ .is_binary = kind == 2, .data = if (dst != null) out.items else try out.toOwnedSlice(a) };
    }
}

test "the HTTP upgrade requires a matching accept, connection and subprotocol" {
    const prefix = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: WebSocket\r\nConnection: keep-alive, Upgrade\r\n";
    const accept = "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n";
    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    const chosen = "Sec-WebSocket-Protocol: chat\r\n\r\n";
    try std.testing.expectEqualStrings("chat", try validate(prefix ++ accept ++ chosen, key, "chat, v2"));
    try std.testing.expectError(error.WsHandshakeRejected, validate(prefix ++ accept ++ chosen, key, "other"));
    try std.testing.expectError(error.WsHandshakeRejected, validate(prefix ++ accept ++ accept ++ "\r\n", key, ""));
    try std.testing.expectError(error.WsHandshakeRejected, validate(prefix ++ "\r\n", key, ""));
    try std.testing.expectError(error.WsHandshakeRejected, validate("HTTP/1.1 101 Switching Protocols\r\n" ++ accept ++ "\r\n", key, ""));
}
