//! Bot response policy. The daemon owns the model connection pool, and the
//! caller owns the reply arena and any streaming decoder.
const std = @import("std");
const proxy = @import("../../net/proxy.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Client = @import("shared").HttpClient;
const Header = std.http.Header;
const Host = Io.net.HostName;
const Cancel = std.atomic.Value(bool);
const max_body = 8 << 20;
const Stream = @import("decoder.zig").Stream;

pub const Reply = struct { status: u16, body: Str, sse: bool };

pub const checkHeaders = Client.checkHeaders;

const Receiver = struct {
    stream: ?*Stream,
    sse: bool = false,

    fn onHead(ctx: *anyopaque, head: Client.Head) !Client.BodyMode {
        const self: *Receiver = @ptrCast(@alignCast(ctx));
        const status = @backingInt(head.status);
        if (status >= 300 and status < 400) return error.RedirectNotAllowed;
        self.sse = Client.isEventStream(head);
        return if (status == 200 and self.sse and self.stream != null) .stream else .buffer;
    }

    fn onChunk(ctx: *anyopaque, data: Str) !void {
        const self: *Receiver = @ptrCast(@alignCast(ctx));
        try self.stream.?.feed(data);
    }
};

fn request(client: *Client, ar: Allocator, opts: Client.Request, stream: ?*Stream) !Reply {
    var receiver: Receiver = .{ .stream = stream };
    var req = opts;
    req.method = .POST;
    req.max_body_bytes = max_body;
    req.receiver = .{
        .nonblocking = stream == null or stream.?.observer == null,
        .ctx = &receiver,
        .on_head = Receiver.onHead,
        .on_chunk = if (stream != null) Receiver.onChunk else null,
    };
    const res = try client.fetch(ar, req);
    return .{ .status = res.status, .body = res.body, .sse = receiver.sse };
}

/// OAuth refresh callbacks run independently of the Bot engine.
pub fn post(ar: Allocator, url: Str, headers: []const Header, body: Str, cancel: ?*const Cancel, timeout_ms: u32) !Reply {
    var lease = @import("../../net/http.zig").ClientLease.acquire();
    defer lease.deinit();
    return postStream(lease.client(), ar, url, headers, body, cancel, timeout_ms, null);
}

pub fn postStream(client: *Client, ar: Allocator, url: Str, headers: []const Header, body: Str, cancel: ?*const Cancel, timeout_ms: u32, stream: ?*Stream) !Reply {
    if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
    if (timeout_ms == 0) return error.Timeout;
    const uri = try Client.parseUrl(url);
    var host_buf: [Host.max_len]u8 = undefined;
    const host = try Host.fromUri(uri, &host_buf);
    const via = try proxy.requestUrlAlloc(ar, host.bytes, std.ascii.eqlIgnoreCase(uri.scheme, "https"), .direct);
    return request(client, ar, .{
        .url = url,
        .headers = headers,
        .body = body,
        .proxy_url = via,
        .cancel = cancel,
        .timeout_ms = timeout_ms,
    }, stream);
}

const testing = std.testing;

fn serve(listener: *Io.net.Server, expected_target: Str, response: Str) !void {
    const stream = try listener.accept(testing.io);
    defer stream.close(testing.io);
    var in_buf: [4096]u8 = undefined;
    var out_buf: [1024]u8 = undefined;
    var in = stream.reader(testing.io, &in_buf);
    var out = stream.writer(testing.io, &out_buf);
    var http = std.http.Server.init(&in.interface, &out.interface);
    var req = try http.receiveHead();
    try testing.expectEqualStrings(expected_target, req.head.target);
    if (req.head.method == .CONNECT) {
        var it = req.iterateHeaders();
        while (it.next()) |h| try testing.expect(!std.ascii.eqlIgnoreCase(h.name, "authorization"));
    } else {
        try testing.expectEqual(std.http.Method.POST, req.head.method);
        const reader = try req.readerExpectContinue(&.{});
        try testing.expectEqual(2, try reader.discardRemaining());
    }
    try out.interface.writeAll(response);
    try out.interface.flush();
}

fn local(ar: Allocator, via_proxy: bool, target: Str, response: Str) !Reply {
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(testing.io, .{});
    defer listener.deinit(testing.io);
    const url = try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()});
    const connect = std.mem.startsWith(u8, target, "https://");
    const expected = if (!via_proxy) "/" else if (connect) "provider.invalid:443" else target;
    var server = try testing.io.concurrent(serve, .{ &listener, expected, response });
    defer server.cancel(testing.io) catch {};
    const hdr = [_]Header{.{ .name = "Authorization", .value = "Bearer test-fixture" }};
    var client = Client.init(testing.allocator, testing.io, .{});
    defer client.deinit();
    const result = if (via_proxy)
        request(&client, ar, .{ .url = target, .headers = &hdr, .body = "{}", .proxy_url = url, .timeout_ms = 3000 }, null)
    else
        post(ar, url, &hdr, "{}", null, 3000);
    try server.await(testing.io);
    return result;
}

test "Bot transport accepts chunked SSE and retains OAuth error JSON but rejects redirects and truncation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const stream = try local(ar, false, "", "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nTransfer-Encoding: chunked\r\n\r\n4\r\ndata\r\n6\r\n: {}\n\n\r\n0\r\n\r\n");
    try testing.expect(stream.sse);
    try testing.expectEqualStrings("data: {}\n\n", stream.body);
    const rejected = try local(ar, false, "", "HTTP/1.1 401 Unauthorized\r\nContent-Length: 2\r\n\r\n{}");
    try testing.expectEqual(401, rejected.status);
    try testing.expectEqualStrings("{}", rejected.body);
    try testing.expectError(error.RedirectNotAllowed, local(ar, false, "", "HTTP/1.1 307 Temporary Redirect\r\nLocation: /other\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectError(error.TruncatedResponse, local(ar, false, "", "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n{}"));
    try testing.expectError(error.StreamTooLong, local(ar, false, "", "HTTP/1.1 200 OK\r\nContent-Length: 8388609\r\n\r\n"));
}

test "Bot proxy uses HTTP absolute-form and never sends origin credentials on CONNECT" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const reply = try local(ar, true, "http://provider.invalid/json", "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}");
    try testing.expectEqualStrings("{}", reply.body);
    try testing.expectError(error.ProxyConnectFailed, local(ar, true, "https://provider.invalid/json", "HTTP/1.1 407 Proxy Authentication Required\r\n\r\n"));
    var client = Client.init(testing.allocator, testing.io, .{});
    defer client.deinit();
    try testing.expectError(error.UnsupportedProxy, client.fetch(ar, .{ .url = "https://provider.invalid/", .proxy_url = "socks4://127.0.0.1:1080" }));
}

fn triggerCancel(flag: *Cancel) !void {
    try testing.io.sleep(.fromMilliseconds(35), .awake);
    flag.store(true, .release);
}

test "Bot deadline and cancellation interrupt a stalled HTTP read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(testing.io, .{});
    defer listener.deinit(testing.io);
    const url = try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()});
    try testing.expectError(error.Timeout, post(ar, url, &.{}, "{}", null, 75));
    var flag: Cancel = .init(false);
    var stop = try testing.io.concurrent(triggerCancel, .{&flag});
    defer stop.cancel(testing.io) catch {};
    const start = Io.Clock.awake.now(testing.io);
    try testing.expectError(error.Canceled, post(ar, url, &.{}, "{}", &flag, 5000));
    try testing.expect(start.untilNow(testing.io, .awake).toMilliseconds() < 3000);
}

test "Bot transport rejects unsafe headers and credential-bearing URLs before connecting" {
    try testing.expectError(error.InvalidHeader, checkHeaders(&.{.{ .name = "Proxy-Authorization", .value = "x" }}));
    try testing.expectError(error.InvalidHeader, checkHeaders(&.{.{ .name = "x-custom", .value = "ok\r\nbad" }}));
    try testing.expectError(error.InvalidHeader, checkHeaders(&.{.{ .name = "x:value", .value = "no" }}));
    try testing.expectError(error.InvalidUrl, post(testing.allocator, "http://test@127.0.0.1", &.{}, "{}", null, 100));
}
