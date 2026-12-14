//! Outer relay binary frames and the inner E2EE multiplexer of Go `internal/relay` (protocol.go, mux.go).
//!
//! Outer frame (relay <-> host agent socket): `[kind:u8][idLen:u8][id][payload]`.
//! Inner mux frame (inside one E2EE record): `[type:u8][headerLen:u32 BE][header JSON][payload]`.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Agent -> relay: HTTP response body chunk.
pub const bin_h_chunk: u8 = 1;
/// Relay -> agent: HTTP request body chunk.
pub const bin_h_body: u8 = 2;
/// Both ways: binary WebSocket message of a peer socket.
pub const bin_w_bin: u8 = 3;
/// Both ways: UTF-8 text WebSocket message of a peer socket.
pub const bin_w_text: u8 = 4;

/// Path of the E2EE WebSocket under `/c/<routingToken>`.
pub const e2ee_ws_path = "/__kephal_e2ee__";

pub const http_req_head: u8 = 1;
pub const http_req_body: u8 = 2;
pub const http_req_end: u8 = 3;
pub const http_res_head: u8 = 4;
pub const http_res_body: u8 = 5;
pub const http_res_end: u8 = 6;
pub const http_err: u8 = 7;
pub const http_cancel: u8 = 8;
pub const ws_open: u8 = 10;
pub const ws_opened: u8 = 11;
pub const ws_data: u8 = 12;
pub const ws_close: u8 = 13;
pub const ws_err: u8 = 14;
pub const msg: u8 = 20;
pub const stream_open: u8 = 30;
pub const stream_opened: u8 = 31;
pub const stream_data: u8 = 32;
pub const stream_end: u8 = 33;
pub const stream_err: u8 = 34;
pub const ping: u8 = 40;
pub const pong: u8 = 41;

/// Encodes an outer binary relay frame (Go `EncodeBinary`).
pub fn encodeBinaryAlloc(a: Allocator, kind: u8, id: []const u8, payload: []const u8) ![]u8 {
    if (id.len > 255) return error.FrameIdTooLong;
    const out = try a.alloc(u8, 2 + id.len + payload.len);
    out[0] = kind;
    out[1] = @intCast(id.len);
    @memcpy(out[2..][0..id.len], id);
    @memcpy(out[2 + id.len ..], payload);
    return out;
}

pub const BinaryFrame = struct {
    kind: u8,
    id: []const u8,
    payload: []const u8,
};

/// Decodes an outer binary relay frame (Go `DecodeBinary`). The slices point into raw.
pub fn decodeBinary(raw: []const u8) ?BinaryFrame {
    if (raw.len < 2) return null;
    const id_len: usize = raw[1];
    if (raw.len < 2 + id_len) return null;
    return .{ .kind = raw[0], .id = raw[2..][0..id_len], .payload = raw[2 + id_len ..] };
}

/// Encodes a mux frame from a header that is already JSON (Go `EncodeMuxFrame`).
pub fn encodeFrameAlloc(a: Allocator, typ: u8, header_json: []const u8, payload: []const u8) ![]u8 {
    const hdr: []const u8 = if (header_json.len == 0) "{}" else header_json;
    const out = try a.alloc(u8, 5 + hdr.len + payload.len);
    out[0] = typ;
    std.mem.writeInt(u32, out[1..5], @intCast(hdr.len), .big);
    @memcpy(out[5..][0..hdr.len], hdr);
    @memcpy(out[5 + hdr.len ..], payload);
    return out;
}

/// Encodes a mux frame whose header is any value std.json can write.
pub fn encodeAlloc(a: Allocator, typ: u8, header: anytype, payload: []const u8) ![]u8 {
    const hdr = try std.json.Stringify.valueAlloc(a, header, .{});
    defer a.free(hdr);
    return encodeFrameAlloc(a, typ, hdr, payload);
}

/// A decoded mux frame. header is a parsed JSON object; payload points into the record buffer.
pub const Frame = struct {
    typ: u8,
    parsed: std.json.Parsed(std.json.Value),
    payload: []const u8,

    pub fn deinit(self: *Frame) void {
        self.parsed.deinit();
    }

    pub fn header(self: *const Frame) std.json.ObjectMap {
        return self.parsed.value.object;
    }

    pub fn str(self: *const Frame, key: []const u8) []const u8 {
        return headerString(self.header(), key);
    }
};

/// Decodes a mux frame (Go `DecodeMuxFrame`). A null or non-object header becomes {}.
pub fn decodeFrame(a: Allocator, raw: []const u8) !Frame {
    if (raw.len < 5) return error.MuxFrameTooShort;
    const hdr_len = std.mem.readInt(u32, raw[1..5], .big);
    if (5 + @as(u64, hdr_len) > raw.len) return error.MuxHeaderExceedsBuffer;
    const hdr = raw[5..][0..hdr_len];
    var parsed = try std.json.parseFromSlice(std.json.Value, a, hdr, .{});
    errdefer parsed.deinit();
    if (parsed.value != .object) parsed.value = .{ .object = .{} };
    return .{ .typ = raw[0], .parsed = parsed, .payload = raw[5 + hdr_len ..] };
}

/// Go `headerString`: the string value of key, or "".
pub fn headerString(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

/// Go `headerBool`.
pub fn headerBool(obj: std.json.ObjectMap, key: []const u8) bool {
    const v = obj.get(key) orelse return false;
    return v == .bool and v.bool;
}

/// Go `headerInt`: integer or float value, else def.
pub fn headerInt(obj: std.json.ObjectMap, key: []const u8, def: i64) i64 {
    const v = obj.get(key) orelse return def;
    return switch (v) {
        .integer => |n| n,
        .float => |f| if (std.math.isFinite(f) and @abs(f) < 9.0e18) @intFromFloat(f) else def,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch def,
        else => def,
    };
}

/// Go `headerStringMap`: only string values are kept.
pub fn headerStringMap(obj: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const v = obj.get(key) orelse return null;
    return if (v == .object) v.object else null;
}

/// Lower-cases ASCII in place and returns the slice.
pub fn lowerInPlace(s: []u8) []u8 {
    for (s) |*c| c.* = std.ascii.toLower(c.*);
    return s;
}

test "outer binary frame and mux frame round trips" {
    const a = std.testing.allocator;
    const bin = try encodeBinaryAlloc(a, bin_w_bin, "w12", "payload");
    defer a.free(bin);
    try std.testing.expectEqualSlices(u8, &.{ 3, 3, 'w', '1', '2', 'p' }, bin[0..6]);
    const d = decodeBinary(bin).?;
    try std.testing.expectEqual(bin_w_bin, d.kind);
    try std.testing.expectEqualStrings("w12", d.id);
    try std.testing.expectEqualStrings("payload", d.payload);
    try std.testing.expect(decodeBinary(&.{1}) == null);
    try std.testing.expect(decodeBinary(&.{ 1, 5, 'a' }) == null);
    const long_id: [256]u8 = @splat('x');
    try std.testing.expectError(error.FrameIdTooLong, encodeBinaryAlloc(a, 1, &long_id, ""));

    const raw = try encodeAlloc(a, http_req_head, .{ .id = "h1", .method = "POST", .hasBody = true, .status = 201.0 }, "body");
    defer a.free(raw);
    try std.testing.expectEqual(http_req_head, raw[0]);
    var f = try decodeFrame(a, raw);
    defer f.deinit();
    try std.testing.expectEqual(http_req_head, f.typ);
    try std.testing.expectEqualStrings("h1", f.str("id"));
    try std.testing.expectEqualStrings("POST", f.str("method"));
    try std.testing.expect(headerBool(f.header(), "hasBody"));
    try std.testing.expectEqual(@as(i64, 201), headerInt(f.header(), "status", 200));
    try std.testing.expectEqual(@as(i64, 7), headerInt(f.header(), "missing", 7));
    try std.testing.expectEqualStrings("body", f.payload);

    // An empty header is written as {} and a null header reads as an empty object.
    const empty = try encodeFrameAlloc(a, ping, "", "");
    defer a.free(empty);
    try std.testing.expectEqualSlices(u8, &.{ 40, 0, 0, 0, 2, '{', '}' }, empty);
    const null_hdr = [_]u8{ 41, 0, 0, 0, 4, 'n', 'u', 'l', 'l' };
    var nf = try decodeFrame(a, &null_hdr);
    defer nf.deinit();
    try std.testing.expectEqual(@as(usize, 0), nf.header().count());
    try std.testing.expectError(error.MuxFrameTooShort, decodeFrame(a, &.{ 1, 0 }));
    try std.testing.expectError(error.MuxHeaderExceedsBuffer, decodeFrame(a, &.{ 1, 0, 0, 0, 9, '{' }));
}
