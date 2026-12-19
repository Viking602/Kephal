const std = @import("std");
const shared = @import("shared");
const p = @import("protocol.zig");
const Allocator = std.mem.Allocator;

pub const max_frame = 256 << 20;

pub fn payloadSize(header: *const [4]u8) !usize {
    const size = std.mem.readInt(u32, header, .big);
    if (size == 0 or size > max_frame) return error.InvalidFrameSize;
    return size;
}

pub fn frame(a: Allocator, payload: []const u8) ![]u8 {
    if (payload.len == 0 or payload.len > max_frame) return error.InvalidFrameSize;
    const bytes = try a.alloc(u8, payload.len + 4);
    std.mem.writeInt(u32, bytes[0..4], @intCast(payload.len), .big);
    @memcpy(bytes[4..], payload);
    return bytes;
}

pub const Raw = struct {
    bytes: []const u8,

    pub fn jsonParse(a: Allocator, scanner: *std.json.Scanner, _: std.json.ParseOptions) !Raw {
        _ = try scanner.peekNextTokenType();
        const start = scanner.cursor;
        try scanner.skipValue();
        return .{ .bytes = try a.dupe(u8, scanner.input[start..scanner.cursor]) };
    }

    pub fn jsonStringify(raw: Raw, output: *std.json.Stringify) !void {
        try output.beginWriteRaw();
        try output.writer.writeAll(raw.bytes);
        output.endWriteRaw();
    }
};

pub const Request = struct {
    version: u8 = 1,
    request_id: []const u8,
    command_id: []const u8,
    method: []const u8,
    params: Raw,
    timeout_ms: u32,
};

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
    const parsed = try p.parse(Response, a, json);
    errdefer parsed.deinit();
    if (parsed.value.version != 1) return error.ProtocolVersion;
    if (!std.mem.eql(u8, parsed.value.request_id, id)) return error.RequestIdMismatch;
    return .{ .response = parsed };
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
