const std = @import("std");
const shared = @import("shared");
const p = @import("protocol.zig");
const Allocator = std.mem.Allocator;

pub const max_frame = shared.frame.max_frame;
pub const payloadSize = shared.frame.decodeV1Length;
pub const Raw = shared.protocol.V1Raw;
pub const Request = shared.protocol.V1Request;

pub fn frame(a: Allocator, payload: []const u8) ![]u8 {
    const header = try shared.frame.encodeV1Length(payload.len);
    return std.mem.concat(a, u8, &.{ &header, payload });
}

pub const RpcError = struct {
    code: []const u8,
    /// Error name, for example "GhCommandFailed". Code compares it.
    message: []const u8,
    /// Optional short text for the user (for example the gh stderr line). An older
    /// daemon does not send it.
    detail: []const u8 = "",

    /// Text of the user notice: "message: detail", or the message alone when the
    /// daemon sent no detail. The text is cut to `buf` at a UTF-8 boundary.
    pub fn noticeText(e: RpcError, buf: []u8) []const u8 {
        const detail = std.mem.trim(u8, e.detail, " \t\r\n");
        if (detail.len == 0) return e.message;
        var n: usize = 0;
        for ([_][]const u8{ e.message, if (e.message.len > 0) ": " else "", detail }) |part| {
            const k = @min(part.len, buf.len - n);
            @memcpy(buf[n..][0..k], part[0..k]);
            n += k;
        }
        while (n > 0 and !std.unicode.utf8ValidateSlice(buf[0..n])) n -= 1;
        return buf[0..n];
    }
};
pub const Response = struct {
    version: u32,
    request_id: []const u8,
    result: Raw = .{ .bytes = "null" },
    @"error": ?RpcError = null,
};

pub const CallResult = struct {
    peer_pid: ?u32 = null,
    codec: shared.frame.Codec = .json,
    response: std.json.Parsed(Response),

    pub fn deinit(self: CallResult) void {
        self.response.deinit();
    }

    pub fn decode(self: CallResult, comptime T: type, a: Allocator) !std.json.Parsed(T) {
        if (self.response.value.@"error" != null) return error.RemoteError;
        if (self.codec != .json) return error.InvalidCodec;
        return p.parse(T, a, self.response.value.result.bytes);
    }
};

pub fn decodeResponse(a: Allocator, json: []const u8, id: []const u8) !CallResult {
    const parsed = try shared.timeline_json.parse(Response, a, json, p.parse_options);
    errdefer parsed.deinit();
    if (parsed.value.version != 1) return error.ProtocolVersion;
    if (!std.mem.eql(u8, parsed.value.request_id, id)) return error.RequestIdMismatch;
    return .{ .response = parsed };
}

test "v1 responses preserve raw JSON and own the last valid result" {
    const t = std.testing;
    const payload =
        \\[ { "s" : "\uD83D\uDE80", "nested" : [true, 1.020e+3, "a\"b"] } ]
    ;
    var bytes = ("{\"result\":false,\"version\":1,\"request_id\":\"r\",\"result\": \n" ++ payload ++ "\t}").*;
    var pages = shared.timeline_json.Pages.init(t.allocator);
    defer pages.deinit();
    const result = try decodeResponse(pages.allocator(), &bytes, "r");
    defer result.deinit();
    @memset(&bytes, 0);
    try t.expectEqualStrings("r", result.response.value.request_id);
    try t.expectEqualStrings(payload, result.response.value.result.bytes);
    try t.expectError(error.SyntaxError, decodeResponse(pages.allocator(),
        \\{"request_id":"r","version":1,"result":null,"result":[{"bad":"\q"}]}
    , "r"));
    try t.expectEqualStrings(payload, result.response.value.result.bytes);
}

/// Construct a CallResult directly from an IPC v2 response frame (`res_ok` or `res_err`)
/// without outer JSON envelope parsing or scanning. Owns a copy of `body` inside
/// the returned `Parsed(Response)` arena so `deinit()` behaves identically to v1.
pub fn fromV2(
    a: Allocator,
    codec: shared.frame.Codec,
    is_error: bool,
    body: []const u8,
    peer_pid: ?u32,
) !CallResult {
    const arena = try a.create(std.heap.ArenaAllocator);
    errdefer a.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const aa = arena.allocator();

    var resp: Response = .{
        .version = 2,
        .request_id = "",
    };
    if (is_error) {
        const verr = try shared.frame.V2Error.decode(body);
        resp.@"error" = .{
            .code = try aa.dupe(u8, verr.code),
            .message = try aa.dupe(u8, verr.message),
            .detail = if (verr.detail.len > 0) try aa.dupe(u8, verr.detail) else "",
        };
    } else {
        resp.result = .{ .bytes = try aa.dupe(u8, body) };
    }
    return .{
        .peer_pid = peer_pid,
        .codec = codec,
        .response = .{
            .arena = arena,
            .value = resp,
        },
    };
}
