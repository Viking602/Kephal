//! One bounded HTTP/2 request over a TS2021 connection. A long-lived map
//! poll owns its connection. Endpoint changes and re-auth use separate ones.
const std = @import("std");
const shared = @import("shared");
const Client = shared.HttpClient;
const h2 = shared.http2_codec;
const frame = h2.frame;
const hpack = h2.hpack;
const noise = @import("../noise.zig");
const records = @import("records.zig");
const upgrade = @import("../transport/upgrade.zig");
const Channel = @This();
const Str = []const u8;
const limit = 64 << 10;
pub const version: u16 = 115;
pub const default_origin = "https://controlplane.tailscale.com";

client: *Client,
tcp: *Client.Connection,
session: records.Session,
input: [16384]u8 = undefined,
block: [limit]u8 = undefined,
scratch: [limit]u8 = undefined,
rx: hpack.DynamicTable.Storage(4096) = .{},
decoder: hpack.Decoder = undefined,
assembler: frame.BlockAssembler = undefined,
first: bool = true,
headers: bool = false,
done: bool = false,
remaining: Str = "",
consumed: u32 = 0,

pub fn serverKey(client: *Client, origin: Str) !noise.Key {
    _ = try upgrade.validateOrigin(origin);
    var buf: [600]u8 = undefined;
    const key_url = try std.fmt.bufPrint(&buf, "{s}/key?v={d}", .{ origin, version });
    const res = try client.fetch(client.allocator, .{
        .url = key_url,
        .timeout_ms = 12_000,
        .max_body_bytes = 8192,
        .protocol = .http1,
    });
    defer res.deinit(client.allocator);
    if (res.status != 200) return error.NoControlKey;
    const key = try std.json.parseFromSlice(struct { publicKey: Str }, client.allocator, res.body, .{ .ignore_unknown_fields = true });
    defer key.deinit();
    return parseKey(key.value.publicKey, "mkey:");
}

pub fn parseKey(text: Str, comptime prefix: Str) !noise.Key {
    if (text.len != prefix.len + 64 or !std.mem.startsWith(u8, text, prefix)) return error.BadPublicKey;
    var key: noise.Key = undefined;
    _ = try std.fmt.hexToBytes(&key, text[prefix.len..]);
    if (std.mem.allEqual(u8, &key, 0)) return error.BadPublicKey;
    return key;
}

pub fn post(client: *Client, origin: Str, machine: noise.Key, server: noise.Key, node: Str, path: Str, body: Str) !*Channel {
    if (body.len > 16384) return error.RequestTooLarge;
    const uri = try upgrade.validateOrigin(origin);
    var hs = try records.Handshake.start(client.io, version, machine, server);
    defer std.crypto.secureZero(u8, std.mem.asBytes(&hs));
    const tcp = try upgrade.open(client, origin, &hs.initial);
    errdefer tcp.close(client);
    var reply: [51]u8 = undefined;
    try tcp.input().readSliceAll(reply[0..3]);
    if (!std.mem.eql(u8, reply[0..3], &.{ 2, 0, 48 })) return error.BadControlReply;
    try tcp.input().readSliceAll(reply[3..]);
    const self = try client.allocator.create(Channel);
    errdefer client.allocator.destroy(self);
    self.* = .{ .client = client, .tcp = tcp, .session = try hs.finish(machine, &reply) };
    errdefer self.session.deinit();
    self.decoder = .init(self.rx.table(), limit);
    self.assembler = .init(&self.block, frame.BlockAssembler.frames_max_default);
    try self.session.write(tcp.output(), "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n");
    try self.send(.settings, 0, 0, "\x00\x02\x00\x00\x00\x00");
    var host: [520]u8 = undefined;
    var size: [20]u8 = undefined;
    const fields = [_]hpack.Field{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":authority", .value = try std.fmt.bufPrint(&host, "{f}", .{uri.fmt(.{ .authority = true })}) },
        .{ .name = ":path", .value = path },
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "content-length", .value = try std.fmt.bufPrint(&size, "{d}", .{body.len}) },
        .{ .name = "ts-lb", .value = node, .never_indexed = true },
    };
    var table: hpack.Encoder.Storage(4096) = .{};
    var encoder = table.encoder(.dynamic);
    const enc = encoder.encode(&self.scratch, &fields);
    if (enc.fields != fields.len) return error.BadHeaders;
    try self.send(.headers, 1, 4, self.scratch[0..enc.written]);
    try self.send(.data, 1, 1, body);
    try tcp.flush();
    return self;
}

pub fn close(self: *Channel) void {
    const client = self.client;
    self.session.deinit();
    self.tcp.close(client);
    client.allocator.destroy(self);
}

fn send(self: *Channel, kind: frame.Type, id: u31, flags: u8, data: Str) !void {
    var buf: [9]u8 = undefined;
    const header = frame.Header{ .length = @intCast(data.len), .frame_type = kind, .stream_identifier = id, .flags = flags };
    _ = try header.render(&buf);
    try self.session.write(self.tcp.output(), &buf);
    try self.session.write(self.tcp.output(), data);
}

fn receive(self: *Channel) !void {
    const r = self.tcp.input();
    var buf: [9]u8 = undefined;
    try self.session.read(r, &buf);
    if (self.first) {
        self.first = false;
        // Control can send a JSON EarlyNoise message before the h2 preface.
        if (std.mem.eql(u8, buf[0..5], "\xff\xff\xffTS")) {
            const len = std.mem.readInt(u32, buf[5..], .big);
            if (len > self.scratch.len) return error.BadEarlyPayload;
            try self.session.read(r, self.scratch[0..len]);
            try self.session.read(r, &buf);
        }
        if (buf[3] != 4 or buf[4] != 0) return error.ExpectedSettings;
    }
    const head = try frame.Header.parse(&buf);
    if (head.length > self.input.len or head.stream_identifier > 1) return error.BadControlFrame;
    const bytes = self.input[0..head.length];
    try self.session.read(r, bytes);
    const content = try frame.payload.parse(head, bytes);
    switch (try self.assembler.accept(head, &content)) {
        .fragment => return,
        .block => |b| {
            if (b.stream_identifier != 1 or b.frame_type == .push_promise) return error.BadHeaders;
            var fields = self.decoder.iterate(&self.scratch, b.fragment);
            var ok = false;
            while (try fields.next()) |f| {
                if (std.mem.eql(u8, f.name, ":status")) {
                    if (std.mem.eql(u8, f.value, "429")) return error.RateLimited;
                    if (!std.mem.eql(u8, f.value, "200") or ok or self.headers) return error.ControlRejected;
                    ok = true;
                }
            }
            if ((!self.headers and !ok) or (self.headers and !b.end_stream)) return error.BadHeaders;
            self.headers = true;
            self.done = b.end_stream;
            return;
        },
        .passthrough => {},
    }
    switch (content) {
        .data => |data| {
            if (!self.headers or head.stream_identifier != 1) return error.BadControlFrame;
            self.remaining = data.data;
            self.done = head.has(.end_stream);
            self.consumed += head.length;
            if (self.consumed >= 16384 and !self.done) {
                var amount: [4]u8 = undefined;
                std.mem.writeInt(u32, &amount, self.consumed, .big);
                try self.send(.window_update, 0, 0, &amount);
                try self.send(.window_update, 1, 0, &amount);
                self.consumed = 0;
                try self.tcp.flush();
            }
        },
        .settings => if (!head.has(.ack)) {
            try self.send(.settings, 0, 1, "");
            try self.tcp.flush();
        },
        .ping => |p| if (!head.has(.ack)) {
            try self.send(.ping, 0, 1, p.opaque_data);
            try self.tcp.flush();
        },
        .goaway, .rst_stream => return error.ControlDisconnected,
        .priority, .window_update, .unknown => {},
        else => return error.BadControlFrame,
    }
}

pub fn readAll(self: *Channel, a: std.mem.Allocator, max: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    while (!self.done) {
        try self.receive();
        if (self.remaining.len > max - out.items.len) return error.ResponseTooLarge;
        try out.appendSlice(a, self.remaining);
        self.remaining = "";
    }
    return out.toOwnedSlice(a);
}

fn read(self: *Channel, dest: []u8) !void {
    var out = dest;
    while (out.len > 0) {
        if (self.remaining.len == 0) {
            if (self.done) return error.EndOfStream;
            try self.receive();
        }
        const n = @min(out.len, self.remaining.len);
        @memcpy(out[0..n], self.remaining[0..n]);
        self.remaining = self.remaining[n..];
        out = out[n..];
    }
}

/// Map polls are little-endian length-prefixed JSON messages. We do not
/// advertise response compression so this has no dependency on C zstd.
pub fn nextMap(self: *Channel, a: std.mem.Allocator) ![]u8 {
    var prefix: [4]u8 = undefined;
    try self.read(&prefix);
    const len = std.mem.readInt(u32, &prefix, .little);
    if (len < 2 or len > 16 << 20) return error.InvalidMapSize;
    const data = try a.alloc(u8, len);
    errdefer a.free(data);
    try self.read(data);
    return data;
}
