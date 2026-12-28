//! DERP v2 client. One receiver and one serialized sender per connection.
//! Packet contents here are still WireGuard or discovery protocol records.
const std = @import("std");
const Client = @import("shared").HttpClient;
const upgrade = @import("upgrade.zig");
const noise = @import("../noise.zig");
const Key = noise.Key;
const Derp = @This();
const Box = std.crypto.nacl.Box;
const Str = []const u8;
const Frame = struct { kind: u8, data: Str };
pub const Packet = struct { from: Key, data: Str };
pub const Event = union(enum) {
    packet: Packet,
    ping: [8]u8,
    pong: [8]u8,
    gone: Key,
    keepalive,
};

client: *Client,
tcp: *Client.Connection,

fn receive(self: *Derp, buf: []u8) !Frame {
    const r = self.tcp.input();
    const typ = try r.takeByte();
    const len = try r.takeInt(u32, .big);
    if (len > buf.len) return error.DerpOversize;
    try r.readSliceAll(buf[0..len]);
    return .{ .kind = typ, .data = buf[0..len] };
}

fn write(self: *Derp, kind: u8, prefix: Str, data: Str) !void {
    const w = self.tcp.output();
    try w.writeByte(kind);
    try w.writeInt(u32, @intCast(prefix.len + data.len), .big);
    try w.writeAll(prefix);
    try w.writeAll(data);
    try self.tcp.flush();
}

pub fn connect(client: *Client, base: Str, secret: Key, preferred: bool) !Derp {
    var self = Derp{ .client = client, .tcp = try upgrade.open(client, base, null) };
    errdefer self.close();
    var buf: [4096]u8 = undefined;
    const hello = try self.receive(&buf);
    if (hello.kind != 1 or hello.data.len < 40 or !std.mem.eql(u8, hello.data[0..8], "DERP\xf0\x9f\x94\x91"))
        return error.InvalidDerpHello;
    const server = hello.data[8..40].*;
    const info = "{\"version\":2,\"CanAckPings\":true}";
    var sealed: [24 + 16 + info.len]u8 = undefined;
    try client.io.randomSecure(sealed[0..24]);
    try Box.seal(sealed[24..], info, sealed[0..24].*, server, secret);
    try self.write(2, &noise.X.recoverPublicKey(secret), &sealed);
    const frame = try self.receive(&buf);
    if (frame.kind != 3 or frame.data.len < 40) return error.InvalidDerpInfo;
    var clear: [4096]u8 = undefined;
    const plain = clear[0 .. frame.data.len - 40];
    try Box.open(plain, frame.data[24..], frame.data[0..24].*, server, secret);
    const reply = try std.json.parseFromSlice(struct { version: u32 = 0, Version: u32 = 0 }, client.allocator, plain, .{ .ignore_unknown_fields = true });
    defer reply.deinit();
    if (@max(reply.value.version, reply.value.Version) < 2) return error.DerpVersion;
    if (preferred) try self.write(7, "", "\x01");
    return self;
}

pub fn close(self: *Derp) void {
    self.tcp.close(self.client);
}

pub fn send(self: *Derp, dest: Key, packet: Str) !void {
    if (packet.len > 65536) return error.DerpOversize;
    try self.write(4, &dest, packet);
}

pub fn pong(self: *Derp, bytes: [8]u8) !void {
    try self.write(0x13, "", &bytes);
}

pub fn ping(self: *Derp, bytes: [8]u8) !void {
    try self.write(0x12, "", &bytes);
}

pub fn next(self: *Derp, buffer: []u8) !Event {
    const f = try self.receive(buffer);
    return switch (f.kind) {
        5 => if (f.data.len >= 32) .{ .packet = .{ .from = f.data[0..32].*, .data = f.data[32..] } } else error.BadDerpPacket,
        8 => if (f.data.len >= 32) .{ .gone = f.data[0..32].* } else error.BadDerpPacket,
        0x12 => if (f.data.len == 8) .{ .ping = f.data[0..8].* } else error.BadDerpPing,
        0x13 => if (f.data.len == 8) .{ .pong = f.data[0..8].* } else error.BadDerpPing,
        0x15 => error.DerpRestarting,
        else => .keepalive,
    };
}
