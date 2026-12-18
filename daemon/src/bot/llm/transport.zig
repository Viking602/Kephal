//! Single-use Bot POSTs. The caller owns the arena and validates the status
//! before handing any bytes to a model or OAuth decoder.
const std = @import("std");
const proxy = @import("../../net/proxy.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Client = std.http.Client;
const Header = std.http.Header;
const Host = Io.net.HostName;
const Cancel = std.atomic.Value(bool);
const max_body = 8 << 20;
const Stream = @import("decoder.zig").Stream;

pub const Reply = struct { status: u16, body: Str, sse: bool };

pub fn checkHeaders(headers: []const Header) !void {
    if (headers.len > 128) return error.InvalidHeader;
    for (headers, 0..) |h, i| {
        if (h.name.len == 0) return error.InvalidHeader;
        for (h.name) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", ch) == null)
                return error.InvalidHeader;
        }
        for (h.value) |ch| if ((ch < 32 and ch != '\t') or ch == 127) return error.InvalidHeader;
        for ([_]Str{ "Host", "Content-Length", "Connection", "Transfer-Encoding", "Accept-Encoding", "Proxy-Authorization", "Proxy-Connection", "Expect", "Upgrade", "Trailer", "TE" }) |name|
            if (std.ascii.eqlIgnoreCase(h.name, name)) return error.InvalidHeader;
        for (headers[0..i]) |prev| if (std.ascii.eqlIgnoreCase(h.name, prev.name)) return error.InvalidHeader;
    }
}

fn readBody(ar: Allocator, reader: *std.http.Reader, head: Client.Response.Head, stream: ?*Stream) !Reply {
    const status = @backingInt(head.status);
    if (status >= 300 and status < 400) return error.RedirectNotAllowed;
    if (status < 200 or status >= 600) return error.InvalidStatus;
    if (head.content_encoding != .identity) return error.UnsupportedEncoding;
    if (head.transfer_encoding != .none and head.content_length != null) return error.InvalidResponse;
    if (status == 204) return .{ .status = status, .body = "", .sse = false };
    if ((head.content_length orelse 0) > max_body) return error.StreamTooLong;
    const mime = std.mem.trim(u8, std.mem.sliceTo(head.content_type orelse "", ';'), " \t");
    const sse = std.ascii.eqlIgnoreCase(mime, "text/event-stream");
    var buf: [4096]u8 = undefined;
    const in = reader.bodyReader(&buf, head.transfer_encoding, head.content_length);
    if (status == 200 and sse and stream != null) {
        var total: usize = 0;
        while (true) {
            if (in.bufferedLen() == 0) in.fillMore() catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            const data = in.buffered();
            total += data.len;
            if (total > max_body) return error.StreamTooLong;
            try stream.?.feed(data);
            in.tossBuffered();
        }
        if (head.content_length) |len| if (total != len) return error.TruncatedResponse;
        return .{ .status = status, .body = "", .sse = true };
    }
    const body = try in.allocRemaining(ar, .limited(max_body));
    if (head.content_length) |len| if (body.len != len) return error.TruncatedResponse;
    return .{ .status = status, .body = body, .sse = sse };
}

fn httpProxy(ar: Allocator, url: Str) !Client.Proxy {
    const uri = try std.Uri.parse(url);
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.UnsupportedProxy;
    var buf: [Host.max_len]u8 = undefined;
    const host = try Host.fromUri(uri, &buf);
    const auth = if (uri.user) |user| blk: {
        const pair = try std.fmt.allocPrint(ar, "{s}:{s}", .{
            try user.toRawMaybeAlloc(ar),
            if (uri.password) |password| try password.toRawMaybeAlloc(ar) else "",
        });
        break :blk try std.fmt.allocPrint(ar, "Basic {b64}", .{pair});
    } else null;
    return .{
        .host = .{ .bytes = try ar.dupe(u8, host.bytes) },
        .port = uri.port orelse 80,
        .authorization = auth,
        .protocol = .plain,
        .supports_connect = false,
    };
}

/// Zig 0.17's proxy connection uses the proxy protocol. Explicitly authenticate
/// the origin with TLS after CONNECT, before writing any provider headers.
fn postTunnel(ar: Allocator, client: *Client, via: Client.Proxy, uri: std.Uri, host: Host, headers: []const Header, body: Str, decoder: ?*Stream) !Reply {
    const Tls = std.crypto.tls.Client;
    const io = client.io;
    const stream = try via.host.connect(io, via.port, .{ .mode = .stream });
    defer stream.close(io);
    var rx: [Tls.min_buffer_len]u8 = undefined;
    var tx: [Tls.min_buffer_len]u8 = undefined;
    var sock_in = stream.reader(io, &rx);
    var sock_out = stream.writer(io, &tx);
    const tunnel = &sock_out.interface;
    const port = uri.port orelse 443;
    try tunnel.print("CONNECT {s}:{d} HTTP/1.1\r\nHost: {s}:{d}\r\n", .{ host.bytes, port, host.bytes, port });
    if (via.authorization) |auth| try tunnel.print("Proxy-Authorization: {s}\r\n", .{auth});
    try tunnel.writeAll("\r\n");
    try tunnel.flush();
    var reader: std.http.Reader = .{ .in = &sock_in.interface, .interface = undefined, .state = .ready, .side = .response, .max_head_len = 8192 };
    const connected = try Client.Response.Head.parse(try reader.receiveHead());
    if (connected.status != .ok) return error.ProxyConnectFailed;

    const now = Io.Clock.real.now(io);
    try client.ca_bundle.rescan(client.allocator, io, now);
    var entropy: [Tls.Options.entropy_len]u8 = undefined;
    io.random(&entropy);
    var tls_in: [Tls.min_buffer_len + 8192]u8 = undefined;
    var tls_out: [1024]u8 = undefined;
    var tls = try Tls.init(&sock_in.interface, tunnel, .{
        .host = .{ .explicit = host.bytes },
        .ca = .{ .bundle = .{ .gpa = client.allocator, .io = io, .lock = &client.ca_bundle_lock, .bundle = &client.ca_bundle } },
        .read_buffer = &tls_in,
        .write_buffer = &tls_out,
        .entropy = &entropy,
        .realtime_now = now,
    });
    const w = &tls.writer;
    try w.print("POST {f} HTTP/1.1\r\nHost: {f}\r\nConnection: close\r\nAccept-Encoding: identity\r\nContent-Length: {d}\r\n", .{
        uri.fmt(.{ .path = true, .query = true }), uri.fmt(.{ .authority = true }), body.len,
    });
    for (headers) |h| try w.print("{s}: {s}\r\n", .{ h.name, h.value });
    try w.writeAll("\r\n");
    try w.writeAll(body);
    try w.flush();
    try tunnel.flush();
    reader.in = &tls.reader;
    reader.state = .ready;
    const head = try Client.Response.Head.parse(try reader.receiveHead());
    return readBody(ar, &reader, head, decoder);
}

fn request(ar: Allocator, io: Io, uri: std.Uri, headers: []const Header, body: Str, via: Str, stream: ?*Stream) anyerror!Reply {
    var client: Client = .{ .allocator = std.heap.page_allocator, .io = io };
    defer client.deinit();
    var route: Client.Proxy = undefined;
    if (via.len > 0) {
        route = try httpProxy(ar, via);
        var buf: [Host.max_len]u8 = undefined;
        const host = try Host.fromUri(uri, &buf);
        if (std.mem.eql(u8, uri.scheme, "https")) return postTunnel(ar, &client, route, uri, host, headers, body, stream);
        if (host.eql(route.host) and (uri.port orelse 80) == route.port) return error.ProxyMisconfigured;
        client.http_proxy = &route;
    }
    var req = try client.request(.POST, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{ .accept_encoding = .{ .override = "identity" }, .user_agent = .omit },
        .extra_headers = headers,
    });
    defer req.deinit();
    req.transfer_encoding = .{ .content_length = body.len };
    var bw = try req.sendBodyUnflushed(&.{});
    try bw.writer.writeAll(body);
    try bw.end();
    try req.connection.?.flush();
    const response = try req.receiveHead(&.{});
    return readBody(ar, &req.reader, response.head, stream);
}

fn deadline(io: Io, cancel: ?*const Cancel, end: Io.Timestamp) anyerror {
    while (true) {
        if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
        const left = Io.Clock.awake.now(io).durationTo(end);
        if (left.nanoseconds <= 0) return error.Timeout;
        io.sleep(if (cancel != null and left.toMilliseconds() > 100) .fromMilliseconds(100) else left, .awake) catch |e| return e;
    }
}

pub fn post(ar: Allocator, url: Str, headers: []const Header, body: Str, cancel: ?*const Cancel, timeout_ms: u32) !Reply {
    return postStream(ar, url, headers, body, cancel, timeout_ms, null);
}

pub fn postStream(ar: Allocator, url: Str, headers: []const Header, body: Str, cancel: ?*const Cancel, timeout_ms: u32, stream: ?*Stream) !Reply {
    if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
    if (timeout_ms == 0) return error.Timeout;
    for (url) |ch| if (ch <= 32 or ch == 127) return error.InvalidUrl;
    const uri = try std.Uri.parse(url);
    const tls = std.mem.eql(u8, uri.scheme, "https");
    if ((!tls and !std.mem.eql(u8, uri.scheme, "http")) or uri.user != null or uri.password != null or uri.fragment != null) return error.InvalidUrl;
    try checkHeaders(headers);
    var host_buf: [Host.max_len]u8 = undefined;
    const host = try Host.fromUri(uri, &host_buf);
    const via = if (try proxy.currentAlloc(ar)) |cfg| try cfg.proxyForHost(host.bytes, tls) else "";
    const io = if (@import("builtin").is_test) std.testing.io else @import("../../workspace/workspace.zig").sharedProcIo();
    const Result = union(enum) { reply: anyerror!Reply, stop: anyerror };
    var results: [2]Result = undefined;
    var select = Io.Select(Result).init(io, &results);
    defer select.cancelDiscard();
    const end = Io.Clock.awake.now(io).addDuration(.fromMilliseconds(timeout_ms));
    try select.concurrent(.stop, deadline, .{ io, cancel, end });
    try select.concurrent(.reply, request, .{ ar, io, uri, headers, body, via, stream });
    const result = try select.await();
    if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
    if (Io.Clock.awake.now(io).compare(.gte, end)) return error.Timeout;
    return switch (result) {
        .reply => |reply| reply,
        .stop => |err| err,
    };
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
    const result = if (via_proxy)
        request(ar, testing.io, try std.Uri.parse(target), &hdr, "{}", url, null)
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
    try testing.expectError(error.UnsupportedProxy, httpProxy(ar, "socks5://127.0.0.1:1080"));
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
