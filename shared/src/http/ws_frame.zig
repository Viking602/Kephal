//! RFC 6455 frame codec shared by the streaming client and relay.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Frame = @This();

pub const Opcode = enum(u4) {
    cont = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
};

pub const Header = struct {
    opcode: Opcode,
    fin: bool,
    len: u64,
    key: ?[4]u8,
};

opcode: Opcode,
payload: []u8,
consumed: usize,
fin: bool = true,

pub fn deinit(self: Frame, a: Allocator) void {
    a.free(self.payload);
}

pub inline fn headerSize(n: usize, masked: bool) usize {
    const base: usize = if (masked) 6 else 2;
    return if (n < 126) base else if (n <= 65535) base + 2 else base + 8;
}

/// Encode one complete, final frame header. Callers validate control frames
/// and reserve headerSize(bytes, key != null) bytes before writing.
pub inline fn putHeader(out: []u8, opcode: u8, bytes: usize, key: ?[4]u8) void {
    const bit: u8 = if (key != null) 0x80 else 0;
    out[0] = 0x80 | opcode;
    const pos: usize = if (bytes < 126) blk: {
        out[1] = bit | @as(u8, @intCast(bytes));
        break :blk 2;
    } else if (bytes <= 65535) blk: {
        out[1] = bit | 126;
        std.mem.writeInt(u16, out[2..4], @intCast(bytes), .big);
        break :blk 4;
    } else blk: {
        out[1] = bit | 127;
        std.mem.writeInt(u64, out[2..10], bytes, .big);
        break :blk 10;
    };
    if (key) |k| out[pos..][0..4].* = k;
}

pub const Source = enum { server, client, buffer };

inline fn field(r: *std.Io.Reader, comptime source: Source, comptime n: usize) !*[n]u8 {
    // The fixed buffer may be smaller than the requested field.
    if (source == .buffer and r.bufferedLen() < n) return error.TruncatedFrame;
    return r.takeArray(n);
}

/// Frames from the client must be masked and replies must be unmasked.
/// Only the standalone buffer decoder accepts either direction.
/// The reader's buffer must fit the largest individual field (8 bytes).
pub inline fn readHeader(r: *std.Io.Reader, comptime source: Source) !Header {
    const h = (try field(r, source, 2)).*;
    const masked = h[1] & 0x80 != 0;
    if (h[0] & 0x70 != 0 or (source != .buffer and masked != (source == .client))) return error.WsProtocolError;
    const fin = h[0] & 0x80 != 0;
    const opcode = std.enums.fromInt(Opcode, @as(u4, @truncate(h[0]))) orelse return if (source == .buffer) error.InvalidOpcode else error.WsProtocolError;
    var size: u64 = h[1] & 0x7f;
    if (size == 126) {
        size = std.mem.readInt(u16, try field(r, source, 2), .big);
        if (size < 126) return error.WsProtocolError;
    } else if (size == 127) {
        size = std.mem.readInt(u64, try field(r, source, 8), .big);
        if (size <= 65535 or size >> 63 != 0) return error.WsProtocolError;
    }
    if (@backingInt(opcode) >= 8 and (!fin or size > 125)) return error.WsProtocolError;
    return .{ .opcode = opcode, .fin = fin, .len = size, .key = if (masked) (try field(r, source, 4)).* else null };
}

pub fn encodeAlloc(a: Allocator, opcode: Opcode, payload: Str, key: ?[4]u8) ![]u8 {
    if (@backingInt(opcode) >= 8 and payload.len > 125) return error.WsProtocolError;
    const pos = headerSize(payload.len, key != null);
    const out = try a.alloc(u8, try std.math.add(usize, pos, payload.len));
    putHeader(out, @backingInt(opcode), payload.len, key);
    if (key) |k| mask(out[pos..], payload, k) else @memcpy(out[pos..], payload);
    return out;
}

pub fn decodeAlloc(a: Allocator, buf: Str) !Frame {
    var reader = std.Io.Reader.fixed(buf);
    const header = try readHeader(&reader, .buffer);
    const rest = buf[reader.seek..];
    if (header.len > rest.len) return error.TruncatedFrame;
    const data = rest[0..@intCast(header.len)];
    const out = try a.alloc(u8, data.len);
    if (header.key) |k| mask(out, data, k) else @memcpy(out, data);
    return .{ .opcode = header.opcode, .payload = out, .consumed = reader.seek + data.len, .fin = header.fin };
}

// XOR directly into the writer's output buffer. The key repeats every four
// octets, so full blocks can be masked without allocating a message copy.
pub fn mask(dest: []u8, data: Str, key: [4]u8) void {
    const words: @Vector(4, u32) = @splat(@as(u32, @bitCast(key)));
    const vector: @Vector(16, u8) = @bitCast(words);
    var i: usize = 0;
    while (data.len - i >= 16) : (i += 16) {
        const chunk: @Vector(16, u8) = data[i..][0..16].*;
        dest[i..][0..16].* = chunk ^ vector;
    }
    while (i < data.len) : (i += 1) dest[i] = data[i] ^ key[i % 4];
}

test "masked and unmasked frames share length boundaries and consume just one frame" {
    const a = std.testing.allocator;
    const payload = try a.alloc(u8, 65536);
    defer a.free(payload);
    for (payload, 0..) |*b, i| b.* = @truncate(i);
    for ([_]?[4]u8{ null, .{ 0x37, 0xfa, 0x21, 0x3d } }) |key| {
        for ([_]usize{ 0, 1, 125, 126, 65535, 65536 }) |n| {
            const frame = try encodeAlloc(a, .binary, payload[0..n], key);
            defer a.free(frame);
            try std.testing.expectEqual(n + headerSize(n, key != null), frame.len);
            for (0..headerSize(n, key != null)) |i| try std.testing.expectError(error.TruncatedFrame, decodeAlloc(a, frame[0..i]));
            try std.testing.expectError(error.TruncatedFrame, decodeAlloc(a, frame[0 .. frame.len - 1]));
            const decoded = try decodeAlloc(a, frame);
            defer decoded.deinit(a);
            try std.testing.expect(decoded.opcode == .binary and decoded.fin and decoded.consumed == frame.len);
            try std.testing.expectEqualSlices(u8, payload[0..n], decoded.payload);
        }
    }
    const pair = "\x01\x01x\x80\x01y";
    const first = try decodeAlloc(a, pair);
    defer first.deinit(a);
    const last = try decodeAlloc(a, pair[first.consumed..]);
    defer last.deinit(a);
    try std.testing.expect(!first.fin and first.opcode == .text and last.fin and last.opcode == .cont);
}

test "mask direction is enforced before waiting for payload" {
    var client = std.Io.Reader.fixed("\x81\x00");
    try std.testing.expectError(error.WsProtocolError, readHeader(&client, .client));
    var server = std.Io.Reader.fixed("\x81\x80");
    try std.testing.expectError(error.WsProtocolError, readHeader(&server, .server));
}

test "reject invalid WebSocket lengths before narrowing or allocating" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.TruncatedFrame, decodeAlloc(a, "\x82\x7f\x7f\xff\xff\xff\xff\xff\xff\xff"));
    try std.testing.expectError(error.WsProtocolError, decodeAlloc(a, "\x82\x7f\xff\xff\xff\xff\xff\xff\xff\xff"));
    try std.testing.expectError(error.WsProtocolError, decodeAlloc(a, "\x82\x7e\x00\x01x"));
    try std.testing.expectError(error.WsProtocolError, decodeAlloc(a, "\x09\x00"));
    try std.testing.expectError(error.WsProtocolError, decodeAlloc(a, "\x8a\x7e\x00\x7e"));
    try std.testing.expectError(error.InvalidOpcode, decodeAlloc(a, "\x84\x00"));
    try std.testing.expectError(error.WsProtocolError, encodeAlloc(a, .ping, &@as([126]u8, @splat('x')), null));
}
