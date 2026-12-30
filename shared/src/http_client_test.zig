const std = @import("std");
const Client = @import("http_client.zig");
const t = std.testing;
const Io = std.Io;
const a = t.allocator;
const Str = []const u8;

// Zig binds sockets with Windows AFD control codes. Wine uses private AFD
// codes and returns BAD_DEVICE_TYPE before a loopback test can start.
fn requireNativeAfd() !void {
    if (@import("builtin").os.tag != .windows) return;
    const win = struct {
        extern "kernel32" fn GetModuleHandleW([*:0]const u16) callconv(.winapi) ?*anyopaque;
        extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*anyopaque;
    };
    const ntdll = win.GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("ntdll.dll")) orelse return error.MissingNtDll;
    if (win.GetProcAddress(ntdll, "wine_get_version") != null) return error.SkipZigTest;
}

fn listen() !Io.net.Server {
    try requireNativeAfd();
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    return addr.listen(t.io, .{});
}

fn url(server: *Io.net.Server) ![]u8 {
    return std.fmt.allocPrint(a, "http://127.0.0.1:{d}/test?q=1", .{server.socket.address.getPort()});
}

/// Intentionally accept exactly once. Opening another connection will cause
/// the next timed request to fail instead of accidentally passing a pool test.
fn serve(server: *Io.net.Server, responses: []const Str) !void {
    const s = try server.accept(t.io);
    defer s.close(t.io);
    var rx: [4096]u8 = undefined;
    var tx: [4096]u8 = undefined;
    var in = s.reader(t.io, &rx);
    var out = s.writer(t.io, &tx);
    var http = std.http.Server.init(&in.interface, &out.interface);
    for (responses) |reply| {
        var req = try http.receiveHead();
        try t.expectEqualStrings("/test?q=1", req.head.target);
        if (req.head.method.requestHasBody()) {
            const reader = try req.readerExpectContinue(&.{});
            try t.expectEqual(2, try reader.discardRemaining());
        } else {
            http.reader.state = .ready;
        }
        try out.interface.writeAll(reply);
        try out.interface.flush();
    }
}

const ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";

test "pull reader drains chunked data before reuse and chunked upload borrows one chunk at a time" {
    var server = try listen();
    defer server.deinit(t.io);
    var peer = try t.io.concurrent(serve, .{ &server, &.{
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Type: text/event-stream\r\n\r\n3\r\ndat\r\n5\r\na:x\n\n\r\n0\r\n\r\n",
        ok,
    } });
    defer _ = peer.cancel(t.io) catch {};
    var client = Client.init(a, t.io, .{ .max_in_flight = 1 });
    defer client.deinit();
    const path = try url(&server);
    defer a.free(path);
    {
        var d = try client.openDownload(.{ .url = path });
        defer d.deinit();
        try t.expectEqualStrings("text/event-stream", d.head.content_type.?);
        try t.expectError(error.ClientBusy, client.openDownload(.{ .url = path }));
        var buf: [32]u8 = undefined;
        const body = try d.bodyReader(&buf).allocRemaining(a, .limited(64));
        defer a.free(body);
        try t.expectEqualStrings("data:x\n\n", body);
    }
    const Source = struct {
        calls: u8 = 0,
        data: [1]u8 = undefined,
        fn next(ctx: *anyopaque, _: Io) !?Str {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.calls += 1;
            switch (s.calls) {
                1 => s.data[0] = 'a',
                2 => return "",
                3 => s.data[0] = 'b',
                else => return null,
            }
            return &s.data;
        }
    };
    var source: Source = .{};
    var req: Client.Request = .{ .url = path, .method = .POST, .upload = .{ .ctx = &source, .next = Source.next }, .timeout_ms = 2000 };
    // Auto selection uses chunked framing on this cleartext connection.
    req.body = "also buffered";
    try t.expectError(error.InvalidUpload, client.fetch(a, req));
    req.body = "";
    try t.expectEqual(0, source.calls);
    const r = try client.fetch(a, req);
    defer r.deinit(a);
    try t.expectEqualStrings("ok", r.body);
    try t.expectEqual(4, source.calls);
    try t.expectEqual(1, client.stats().opened);
    try t.expectEqual(1, client.stats().reused);
    try peer.await(t.io);
}

test "abandoned pull response and failed or cancelled uploads are never pooled or replayed" {
    var server = try listen();
    defer server.deinit(t.io);
    var peer = try t.io.concurrent(serve, .{ &server, &.{ok} });
    defer _ = peer.cancel(t.io) catch {};
    var client = Client.init(a, t.io, .{});
    defer client.deinit();
    const path = try url(&server);
    defer a.free(path);
    var d = try client.openDownload(.{ .url = path });
    d.deinit();
    try peer.await(t.io);
    try t.expectEqual(0, client.stats().idle);
    const Source = struct {
        entered: Io.Event = .unset,
        blocked: Io.Event = .unset,
        calls: usize = 0,
        fn next(ctx: *anyopaque, io: Io) !?Str {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.calls += 1;
            if (s.calls == 1) return error.InputFailed;
            s.entered.set(io);
            try s.blocked.wait(io);
            return null;
        }
    };
    var source: Source = .{};
    const req: Client.Request = .{ .protocol = .http1, .method = .POST, .url = path, .upload = .{ .ctx = &source, .next = Source.next }, .timeout_ms = 2000 };
    try t.expectError(error.InputFailed, client.fetch(a, req));
    try t.expectEqual(1, source.calls);
    var op = try client.start(a, req);
    defer if (op.pending != null) {
        _ = op.cancel(t.io) catch {};
    };
    try source.entered.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(1500) } });
    try t.expectError(error.Canceled, op.cancel(t.io));
    try t.expectEqual(2, source.calls);
    try t.expectEqual(0, client.stats().active);
    try t.expectEqual(0, client.stats().idle);
}

test "caller-owned response storage enforces both capacity and policy" {
    for ([_]Str{
        ok,
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\no\r\n1\r\nk\r\n0\r\n\r\n",
    }) |wire| {
        var server = try listen();
        defer server.deinit(t.io);
        var peer = try t.io.concurrent(serve, .{ &server, &.{ wire, wire } });
        defer _ = peer.cancel(t.io) catch {};
        var client = Client.init(a, t.io, .{});
        defer client.deinit();
        const path = try url(&server);
        defer a.free(path);
        var buf: [3]u8 = @splat(0xff);
        var req: Client.Request = .{ .url = path, .timeout_ms = 3000, .response_buffer = buf[0..2], .capture_headers = true };
        const response = try client.fetch(a, req);
        defer response.deinit(a);
        try t.expect(response.body.ptr == &buf and response.borrowed_body);
        try t.expectEqualStrings("ok", response.body);
        try t.expect(response.headers.len > 0);
        buf = @splat(0xff);
        req.response_buffer = buf[0..1];
        var op = try client.start(a, req);
        try t.expectError(error.StreamTooLong, op.await(t.io));
        try t.expectEqual(0xff, buf[1]);
        try t.expectEqual(0xff, buf[2]);
        try t.expectEqual(0, client.stats().idle);
        try peer.await(t.io);
    }
}

test "one socket serves five asynchronous POSTs" {
    var server = try listen();
    defer server.deinit(t.io);
    const path = try url(&server);
    defer a.free(path);
    var client = Client.init(a, t.io, .{});
    defer client.deinit();
    const replies: [5]Str = @splat(ok);
    var peer = try t.io.concurrent(serve, .{ &server, &replies });
    defer peer.cancel(t.io) catch {};
    for (0..replies.len) |_| {
        var pending = try client.start(a, .{ .url = path, .method = .POST, .body = "{}", .timeout_ms = 2000 });
        const reply = try pending.await(t.io);
        defer reply.deinit(a);
        try t.expectEqualStrings("ok", reply.body);
    }
    try peer.await(t.io);
    try t.expectEqual(1, client.stats().opened);
    try t.expectEqual(4, client.stats().reused);
}

test "reused task preserves a late result and drops cancellation before the next job" {
    var server = try listen();
    defer server.deinit(t.io);
    const path = try url(&server);
    defer a.free(path);
    for ([_]usize{ 1, 0 }) |cap| {
        var client = Client.init(a, t.io, .{ .max_in_flight = 1, .max_idle_workers = cap });
        defer client.deinit();
        const req: Client.Request = .{ .url = path, .timeout_ms = 3000 };
        var first = try client.start(a, req);
        defer _ = first.cancel(t.io) catch {};
        try serve(&server, &.{"HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\none"});
        try first.pending.?.done.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
        try t.expectEqual(cap, client.spare_count);
        const cached = client.spare;
        var blocked = try client.start(a, req);
        defer _ = blocked.cancel(t.io) catch {};
        const socket = try server.accept(t.io);
        defer socket.close(t.io);
        if (cached) |w| try t.expect(w == blocked.pending.?.worker);
        try t.expectError(error.Canceled, blocked.cancel(t.io));
        try t.expectEqual(0, client.spare_count);
        // The earlier job is complete. Even a late cancel returns its body.
        const one = try first.cancel(t.io);
        defer one.deinit(a);
        try t.expectEqualStrings("one", one.body);
        var last = try client.start(a, req);
        defer _ = last.cancel(t.io) catch {};
        try serve(&server, &.{ok});
        const reply = try last.await(t.io);
        defer reply.deinit(a);
        try t.expectEqualStrings("ok", reply.body);
        try t.expectEqual(cap, client.spare_count);
    }
}

test "Windows cancelling a backpressured write leaves a pending read on the same socket intact" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const Duplex = struct {
        fn upload(tcp: *Client.Connection) !void {
            const block: [64 * 1024]u8 = @splat(0x5a);
            for (0..2048) |_| try tcp.output().writeAll(&block);
            try tcp.flush();
        }
        fn readByte(tcp: *Client.Connection) !u8 {
            return tcp.input().takeByte();
        }
    };
    var server = try listen();
    defer server.deinit(t.io);
    var client = Client.init(a, t.io, .{});
    defer client.deinit();
    const tcp = try client.connect(.{
        .host = .{ .bytes = "127.0.0.1" },
        .port = server.socket.address.getPort(),
        .tls = false,
        .proxy_url = "",
        .address = server.socket.address,
    }, null, .http1);
    defer tcp.close(&client);
    const peer = try server.accept(t.io);
    defer peer.close(t.io);
    var pending = try t.io.concurrent(Duplex.readByte, .{tcp});
    defer _ = pending.cancel(t.io) catch {};
    var upload = try t.io.concurrent(Duplex.upload, .{tcp});
    defer upload.cancel(t.io) catch {};

    // Leave both directions pending beyond the short completion wait.
    var bytes: [32]u8 = undefined;
    var reader = peer.reader(t.io, &bytes);
    try t.expectEqual(0x5a, try reader.interface.takeByte());
    try t.io.sleep(.fromMilliseconds(40), .awake);
    try t.expectError(error.WriteFailed, upload.cancel(t.io));
    try t.expect(tcp.out.err.? == error.Canceled);
    var writer = peer.writer(t.io, &bytes);
    try writer.interface.writeByte(0x61);
    try writer.interface.flush();
    try t.expectEqual(0x61, try pending.await(t.io));
}

test "stalled response does not block another request, cancellation releases admission" {
    var server = try listen();
    defer server.deinit(t.io);
    const path = try url(&server);
    defer a.free(path);
    var client = Client.init(a, t.io, .{ .max_in_flight = 2 });
    defer client.deinit();
    var slow = try client.start(a, .{ .url = path });
    defer _ = slow.cancel(t.io) catch {};
    const blocked = try server.accept(t.io);
    defer blocked.close(t.io);
    var other = try client.start(a, .{ .url = path, .timeout_ms = 2000 });
    defer _ = other.cancel(t.io) catch {};
    try t.expectError(error.ClientBusy, client.start(a, .{ .url = path }));
    try serve(&server, &.{ok});
    const res = try other.await(t.io);
    defer res.deinit(a);
    try t.expectEqualStrings("ok", res.body);
    try t.expectEqual(1, client.stats().active);
    try t.expectError(error.Canceled, slow.cancel(t.io));
    try t.expectEqual(0, client.stats().active);
    try t.expectEqual(1, client.stats().idle);
}

test "completion queue reports fast siblings first, refills slots and cancels by tag" {
    var server = try listen();
    defer server.deinit(t.io);
    const path = try url(&server);
    defer a.free(path);
    var c = Client.init(a, t.io, .{ .max_in_flight = 2 });
    defer c.deinit();
    var q = c.completions();
    defer q.deinit();
    try t.expect(try q.next() == null);
    try q.submit(a, .{ .url = path }, 31);
    const blocked = try server.accept(t.io);
    defer blocked.close(t.io);
    var waiting = try t.io.concurrent(Client.CompletionQueue.next, .{&q});
    try t.expectError(error.Canceled, waiting.cancel(t.io));
    try q.submit(a, .{ .url = path, .timeout_ms = 3000 }, 17);
    try serve(&server, &.{"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 2\r\n\r\nok"});
    try t.expectError(error.ClientBusy, q.submit(a, .{ .url = path }, 11));
    const fast = (try q.next()).?;
    const res = try fast.response;
    defer res.deinit(a);
    try t.expectEqual(17, fast.tag);
    try t.expectEqualStrings("ok", res.body);
    try t.expect(!q.cancel(17));
    try q.submit(a, .{ .url = path, .timeout_ms = 50 }, 19);
    const timeout = (try q.next()).?;
    try t.expectEqual(19, timeout.tag);
    try t.expectError(error.Timeout, timeout.response);
    try t.expect(q.cancel(31));
    try t.expect(!q.cancel(31));
    const stopped = (try q.next()).?;
    try t.expectEqual(31, stopped.tag);
    try t.expectError(error.Canceled, stopped.response);
    try t.expect(try q.next() == null);
    try t.expectEqual(0, c.stats().active);
}

test "completion queue drains uncollected responses and stalled work" {
    var server = try listen();
    defer server.deinit(t.io);
    const path = try url(&server);
    defer a.free(path);
    var c = Client.init(a, t.io, .{ .max_in_flight = 2 });
    defer c.deinit();
    {
        var q = c.completions();
        defer q.deinit();
        try q.submit(a, .{ .url = path, .capture_headers = true }, 1);
        try serve(&server, &.{ok});
        const start = Io.Clock.awake.now(t.io);
        while (c.stats().active != 0) {
            if (start.untilNow(t.io, .awake).toMilliseconds() > 3000) return error.DeadlineMissed;
            try t.io.sleep(.fromMilliseconds(1), .awake);
        }
        try q.submit(a, .{ .url = path, .timeout_ms = 5000 }, 2);
    }
    try t.expectEqual(0, c.stats().active);
    var q = c.completions();
    defer q.deinit();
    for (0..100) |tag| {
        try q.submit(a, .{ .url = path, .method = .CONNECT, .timeout_ms = 2000 }, tag);
        const failure = (try q.next()).?;
        try t.expectEqual(tag, failure.tag);
        try t.expectError(error.InvalidMethod, failure.response);
    }
    try t.expect(try q.next() == null);
}

test "a reused connection retries only empty GET responses and never replays POST" {
    const End = enum { eof, reset, partial, interim };
    const Peer = struct {
        fn run(server: *Io.net.Server, method: std.http.Method, end: End) !void {
            switch (end) {
                .reset => {
                    // Read only the first byte of the second request.
                    // Closing with unread bytes makes TCP send a reset.
                    const stream = try server.accept(t.io);
                    defer stream.close(t.io);
                    if (@import("builtin").os.tag == .linux or @import("builtin").os.tag == .macos) {
                        const reset = std.posix.linger{ .onoff = 1, .linger = 0 };
                        try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.LINGER, std.mem.asBytes(&reset));
                    }
                    var rx: [4096]u8 = undefined;
                    var in = stream.reader(t.io, &rx);
                    var tx: [256]u8 = undefined;
                    var out = stream.writer(t.io, &tx);
                    var http = std.http.Server.init(&in.interface, &out.interface);
                    _ = try http.receiveHead();
                    try out.interface.writeAll(ok);
                    try out.interface.flush();
                    var first: [1]u8 = undefined;
                    var slices = [_][]u8{&first};
                    try t.expectEqual(1, try stream.read(t.io, &slices));
                },
                .eof => try serve(server, &.{ ok, "" }),
                .partial => try serve(server, &.{ ok, "HTTP/1.1 20" }),
                .interim => try serve(server, &.{ ok, "HTTP/1.1 103 Early Hints\r\n\r\n" }),
            }
            if (method == .GET and (end == .eof or end == .reset)) try serve(server, &.{ok});
        }
    };
    for ([_]End{ .eof, .reset, .partial, .interim }) |end| {
        for ([_]std.http.Method{ .GET, .POST }) |method| {
            var server = try listen();
            defer server.deinit(t.io);
            const path = try url(&server);
            defer a.free(path);
            var client = Client.init(a, t.io, .{});
            defer client.deinit();
            var peer = try t.io.concurrent(Peer.run, .{ &server, method, end });
            defer peer.cancel(t.io) catch {};
            const first = try client.fetch(a, .{ .url = path, .timeout_ms = 2000 });
            defer first.deinit(a);
            const next = client.fetch(a, .{
                .url = path,
                .method = method,
                .body = if (method == .POST) "ab" else "",
                .timeout_ms = 2000,
            });
            if (end == .partial or end == .interim) {
                try t.expectError(error.HttpRequestTruncated, next);
            } else if (method == .GET) {
                const reply = try next;
                defer reply.deinit(a);
                try t.expectEqualStrings("ok", reply.body);
            } else try t.expectError(if (end == .reset) error.ReadFailed else error.HttpConnectionClosing, next);
            try peer.await(t.io);
            const stats = client.stats();
            try t.expectEqual(1, stats.reused);
            try t.expectEqual(0, stats.retry_write);
            try t.expectEqual(@as(u64, @intFromBool(method == .GET and end == .eof)), stats.retry_eof);
            try t.expectEqual(@as(u64, @intFromBool(method == .GET and end == .reset)), stats.retry_reset);
            try t.expectEqual(1 + stats.retry_eof + stats.retry_reset, stats.opened);
        }
    }
}

test "stream before the next request, preserve final head and honor close tokens" {
    const Result = struct {
        chunks: std.ArrayList(u8) = .empty,
        fn onHead(_: *anyopaque, h: Client.Head) !Client.BodyMode {
            try t.expectEqualStrings("text/event-stream", h.content_type.?);
            return .stream;
        }
        fn onData(ctx: *anyopaque, data: Str) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.chunks.appendSlice(a, data);
        }
    };
    var result: Result = .{};
    defer result.chunks.deinit(a);
    var server = try listen();
    defer server.deinit(t.io);
    const path = try url(&server);
    defer a.free(path);
    var client = Client.init(a, t.io, .{});
    defer client.deinit();
    const replies = [_]Str{
        "HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n4\r\ndata\r\n6\r\n: {}\n\n\r\n0\r\n\r\n",
        "HTTP/1.1 204 No Content\r\nConnection: keep-alive, close\r\n\r\n",
    };
    var peer = try t.io.concurrent(serve, .{ &server, &replies });
    defer peer.cancel(t.io) catch {};
    const first = try client.fetch(a, .{
        .url = path,
        .capture_headers = true,
        .receiver = .{ .ctx = &result, .on_head = Result.onHead, .on_chunk = Result.onData },
        .timeout_ms = 2000,
    });
    defer first.deinit(a);
    try t.expectEqualStrings("data: {}\n\n", result.chunks.items);
    try t.expectEqual(0, first.body.len);
    try t.expect(std.mem.startsWith(u8, first.headers, "HTTP/1.1 200"));
    const next = try client.fetch(a, .{ .url = path, .timeout_ms = 2000 });
    defer next.deinit(a);
    try peer.await(t.io);
    try t.expectEqual(204, next.status);
    try t.expectEqual(1, client.stats().peer_close);
    try t.expectEqual(1, client.stats().reused);
    try t.expectEqual(0, client.stats().idle);
}

test "ambiguous, truncated, rejected and oversized responses never reenter the pool" {
    var client = Client.init(a, t.io, .{});
    defer client.deinit();
    const Case = struct { wire: Str, failure: anyerror };
    for ([_]Case{
        .{ .wire = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n", .failure = error.InvalidResponse },
        .{ .wire = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nx", .failure = error.TruncatedResponse },
        .{ .wire = "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc", .failure = error.StreamTooLong },
        .{ .wire = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n", .failure = error.StreamTooLong },
        .{ .wire = "HTTP/1.1 101 Upgrade\r\n\r\n", .failure = error.InvalidStatus },
    }) |case| {
        var server = try listen();
        defer server.deinit(t.io);
        const path = try url(&server);
        defer a.free(path);
        const replies = [_]Str{case.wire};
        var peer = try t.io.concurrent(serve, .{ &server, &replies });
        defer peer.cancel(t.io) catch {};
        try t.expectError(case.failure, client.fetch(a, .{ .url = path, .timeout_ms = 2000, .max_body_bytes = 2, .capture_headers = true }));
        try peer.await(t.io);
        try t.expectEqual(0, client.stats().idle);
    }
}

test "validated IP and hostname are both part of the connection key" {
    var server = try listen();
    defer server.deinit(t.io);
    const addr = server.socket.address;
    const path = try std.fmt.allocPrint(a, "http://example.invalid:{d}/test?q=1", .{addr.getPort()});
    defer a.free(path);
    var client = Client.init(a, t.io, .{});
    defer client.deinit();
    const replies = [_]Str{ ok, ok };
    var peer = try t.io.concurrent(serve, .{ &server, &replies });
    defer peer.cancel(t.io) catch {};
    for (0..2) |_| {
        const res = try client.fetch(a, .{ .url = path, .timeout_ms = 2000, .address = addr });
        res.deinit(a);
    }
    try peer.await(t.io);
    try t.expectEqual(1, client.stats().reused);
    try t.expectError(error.InvalidRoute, client.fetch(a, .{ .url = path, .address = addr, .proxy_url = "http://proxy.invalid/" }));
    try t.expectError(error.InvalidRoute, client.fetch(a, .{ .url = path, .address = try Io.net.IpAddress.parse("127.0.0.1", 0) }));
    const other = try url(&server);
    defer a.free(other);
    var next = try t.io.concurrent(serve, .{ &server, &.{ok} });
    defer next.cancel(t.io) catch {};
    const res = try client.fetch(a, .{ .url = other, .address = addr, .timeout_ms = 2000 });
    res.deinit(a);
    try next.await(t.io);
    try t.expectEqual(2, client.stats().opened);
}

test "deadline interrupts a stalled server and invalid inputs fail before dialing" {
    var server = try listen();
    defer server.deinit(t.io);
    const path = try url(&server);
    defer a.free(path);
    var client = Client.init(a, t.io, .{});
    defer client.deinit();
    try t.expectError(error.InvalidUrl, client.fetch(a, .{ .url = "http://u:p@127.0.0.1" }));
    try t.expectError(error.InvalidHeader, client.fetch(a, .{ .url = path, .headers = &.{.{ .name = "X", .value = "\n" }} }));
    try t.expectEqual(0, client.stats().opened);
    var req = try client.start(a, .{ .url = path, .timeout_ms = 75 });
    try t.expectError(error.Timeout, req.await(t.io));
    try t.expectEqual(0, client.stats().idle);
    try t.expectEqual(0, client.stats().active);
}

test "async deadlines and flags release slots even before the futures are joined" {
    var server = try listen();
    defer server.deinit(t.io);
    const path = try url(&server);
    defer a.free(path);
    var client = Client.init(a, t.io, .{ .max_in_flight = 3 });
    defer client.deinit();
    var flag = std.atomic.Value(bool).init(false);
    var long = try client.start(a, .{ .url = path, .timeout_ms = 5000 });
    defer _ = long.cancel(t.io) catch {};
    var short = try client.start(a, .{ .url = path, .timeout_ms = 50 });
    defer _ = short.cancel(t.io) catch {};
    var flagged = try client.start(a, .{ .url = path, .cancel = &flag });
    defer _ = flagged.cancel(t.io) catch {};
    flag.store(true, .release);
    const start = Io.Clock.awake.now(t.io);
    while (client.stats().active > 1) {
        if (start.untilNow(t.io, .awake).toMilliseconds() > 2000) return error.DeadlineMissed;
        try t.io.sleep(.fromMilliseconds(10), .awake);
    }
    try t.expectEqual(1, client.stats().active);
    try t.expectError(error.Timeout, short.await(t.io));
    try t.expectError(error.Canceled, flagged.await(t.io));
    try t.expectError(error.Canceled, long.cancel(t.io));
    try t.expectEqual(0, client.stats().active);
}

test "idle cap and expiry discard old sockets before POST" {
    var server = try listen();
    defer server.deinit(t.io);
    const path = try url(&server);
    defer a.free(path);
    var client = Client.init(a, t.io, .{ .max_idle = 1, .idle_ms = 10 });
    defer client.deinit();
    for (0..2) |_| {
        var first = try client.start(a, .{ .url = path, .method = .POST, .body = "{}", .timeout_ms = 2000 });
        defer _ = first.cancel(t.io) catch {};
        var second = try client.start(a, .{ .url = path, .method = .POST, .body = "{}", .timeout_ms = 2000 });
        defer _ = second.cancel(t.io) catch {};
        var peer = try t.io.concurrent(serve, .{ &server, &.{ok} });
        defer peer.cancel(t.io) catch {};
        try serve(&server, &.{ok});
        try peer.await(t.io);
        (try first.await(t.io)).deinit(a);
        (try second.await(t.io)).deinit(a);
        try t.expectEqual(1, client.stats().idle);
        try t.io.sleep(.fromMilliseconds(25), .awake);
    }
    try t.expectEqual(4, client.stats().opened);
    try t.expectEqual(0, client.stats().reused);
}

test "closing the connection delimits a body without content length" {
    var server = try listen();
    defer server.deinit(t.io);
    const path = try url(&server);
    defer a.free(path);
    var client = Client.init(a, t.io, .{});
    defer client.deinit();
    var peer = try t.io.concurrent(serve, .{ &server, &.{"HTTP/1.1 200 OK\r\n\r\nbody"} });
    defer peer.cancel(t.io) catch {};
    const r = try client.fetch(a, .{ .url = path, .timeout_ms = 2000 });
    defer r.deinit(a);
    try peer.await(t.io);
    try t.expectEqualStrings("body", r.body);
    try t.expectEqual(0, client.stats().idle);
}

test "idle deadline follows body progress without extending the total deadline" {
    const Peer = struct {
        fn run(server: *Io.net.Server) !void {
            const stream = try server.accept(t.io);
            defer stream.close(t.io);
            var rx: [1024]u8 = undefined;
            var tx: [1024]u8 = undefined;
            var input = stream.reader(t.io, &rx);
            var output = stream.writer(t.io, &tx);
            var http = std.http.Server.init(&input.interface, &output.interface);
            _ = try http.receiveHead();
            try output.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 8\r\nConnection: close\r\n\r\n");
            for ("abcdefgh") |b| {
                try output.interface.writeByte(b);
                try output.interface.flush();
                try t.io.sleep(.fromMilliseconds(45), .awake);
            }
        }
    };
    var server = try listen();
    defer server.deinit(t.io);
    const path = try url(&server);
    defer a.free(path);
    var client = Client.init(a, t.io, .{});
    defer client.deinit();
    for ([_]bool{ false, true }) |background| {
        var peer = try t.io.concurrent(Peer.run, .{&server});
        defer peer.cancel(t.io) catch {};
        const req: Client.Request = .{ .url = path, .idle_timeout_ms = 200, .timeout_ms = 2000 };
        const reply = if (background) blk: {
            var op = try client.start(a, req);
            break :blk try op.await(t.io);
        } else try client.fetch(a, req);
        defer reply.deinit(a);
        try t.expectEqualStrings("abcdefgh", reply.body);
        try peer.await(t.io);
    }
    var peer = try t.io.concurrent(Peer.run, .{&server});
    defer peer.cancel(t.io) catch {};
    try t.expectError(error.Timeout, client.fetch(a, .{ .url = path, .timeout_ms = 170, .idle_timeout_ms = 250 }));
    try t.expectEqual(0, client.stats().active);
}

test "a deadline or flag interrupts a reused socket during headers or body" {
    const Peer = struct {
        fn stall(server: *Io.net.Server, flag: ?*std.atomic.Value(bool)) !void {
            const stream = try server.accept(t.io);
            defer stream.close(t.io);
            var rx: [1024]u8 = undefined;
            var tx: [1024]u8 = undefined;
            var input = stream.reader(t.io, &rx);
            var output = stream.writer(t.io, &tx);
            var http = std.http.Server.init(&input.interface, &output.interface);
            _ = try http.receiveHead();
            try output.interface.writeAll(ok);
            try output.interface.flush();
            http.reader.state = .ready;
            _ = try http.receiveHead();
            if (flag) |cancel| {
                try output.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\na");
                try output.interface.flush();
                cancel.store(true, .release);
            }
            // A failed interrupt will cause a normal close and fail the test.
            try t.io.sleep(.fromSeconds(2), .awake);
        }
    };
    var server = try listen();
    defer server.deinit(t.io);
    const path = try url(&server);
    defer a.free(path);
    var client = Client.init(a, t.io, .{});
    defer client.deinit();
    var flag = std.atomic.Value(bool).init(false);
    for ([_]?*std.atomic.Value(bool){ null, &flag }) |cancel| {
        var peer = try t.io.concurrent(Peer.stall, .{ &server, cancel });
        defer peer.cancel(t.io) catch {};
        const warm = try client.fetch(a, .{ .url = path, .timeout_ms = 2000 });
        defer warm.deinit(a);
        try t.expectEqual(1, client.stats().idle);
        const req: Client.Request = .{ .url = path, .timeout_ms = if (cancel == null) 150 else 1500, .cancel = cancel };
        try t.expectError(if (cancel == null) error.Timeout else error.Canceled, client.fetch(a, req));
        try t.expectEqual(0, client.stats().idle);
        try t.expectEqual(0, client.stats().active);
    }
    try t.expectEqual(2, client.stats().reused);
}

test "batch bounds and mixed-protocol cancellation release every slot" {
    var client = Client.init(a, t.io, .{ .max_in_flight = 2 });
    defer client.deinit();
    try client.fetchBatch(a, &.{}, &.{});
    var server = try listen();
    defer server.deinit(t.io);
    const path = try url(&server);
    defer a.free(path);
    const req: Client.Request = .{ .url = path };
    var responses: [3]Client.Response = undefined;
    try t.expectError(error.InvalidBatchSize, client.fetchBatch(a, &.{req}, &responses));
    try t.expectError(error.ClientBusy, client.fetchBatch(a, &.{ req, req, req }, &responses));
    const requests = [_]Client.Request{ req, .{ .url = path, .protocol = .http1 } };
    // Cancel as the workers enter their first read. A single round can
    // miss the race between task cancellation and a blocking recvmsg.
    for (0..32) |_| {
        var batch = try client.startBatch(a, &requests, responses[0..2]);
        const first = try server.accept(t.io);
        defer first.close(t.io);
        const second = try server.accept(t.io);
        defer second.close(t.io);
        try t.expectError(error.Canceled, batch.cancel(t.io));
        try t.expectEqual(0, client.stats().active);
        try t.expectEqual(0, client.stats().idle);
    }
}

test "receivers can stop after a split prefix and still obtain the response head" {
    const Collector = struct {
        prefix: std.ArrayList(u8) = .empty,
        fn head(_: *anyopaque, _: Client.Head) !Client.BodyMode {
            return .stream;
        }
        fn chunk(ctx: *anyopaque, bytes: Str) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try Client.appendPrefix(a, &self.prefix, 3, bytes, null);
        }
    };
    var result: Collector = .{};
    defer result.prefix.deinit(a);
    var client = Client.init(a, t.io, .{});
    defer client.deinit();
    var server = try listen();
    defer server.deinit(t.io);
    const path = try url(&server);
    defer a.free(path);
    const replies = [_]Str{"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nX-Marker: test\r\n\r\n2\r\nab\r\n4\r\ncdef\r\n0\r\n\r\n"};
    var peer = try t.io.concurrent(serve, .{ &server, &replies });
    defer peer.cancel(t.io) catch {};
    const reply = try client.fetch(a, .{
        .url = path,
        .capture_headers = true,
        .timeout_ms = 2000,
        .receiver = .{ .ctx = &result, .on_head = Collector.head, .on_chunk = Collector.chunk },
    });
    defer reply.deinit(a);
    try peer.await(t.io);
    try t.expectEqualStrings("abc", result.prefix.items);
    try t.expect(std.mem.indexOf(u8, reply.headers, "X-Marker: test") != null);
    try t.expectEqual(0, reply.body.len);
    try t.expectEqual(0, client.stats().idle);
}

test "Windows QUIC cancels idle UDP reads with and without a deadline and reuses the socket" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const Udp = @import("http/udp_windows.zig");
    const Reader = struct {
        fn read(udp: Udp, ready: *Io.Event, timeout_ns: ?u64) !void {
            var bytes: [32]u8 = undefined;
            ready.set(t.io);
            _ = try udp.receive(t.io, &bytes, timeout_ns);
            return error.UnexpectedPacket;
        }
    };
    const ip = try Io.net.IpAddress.parse("127.0.0.1", 0);
    try requireNativeAfd();
    const peer = try ip.bind(t.io, .{ .mode = .dgram, .protocol = .udp });
    defer peer.close(t.io);
    const udp = try Udp.open(peer.address);
    defer udp.close(t.io);
    var bytes: [32]u8 = undefined;
    try udp.send(t.io, &peer.address, "hello");
    const hello = try peer.receive(t.io, &bytes);
    try t.expectEqualStrings("hello", hello.data);
    for ([_]?u64{ null, 5 * std.time.ns_per_s }) |deadline| {
        var ready: Io.Event = .unset;
        var pending = try t.io.concurrent(Reader.read, .{ udp, &ready, deadline });
        defer pending.cancel(t.io) catch {};
        ready.waitUncancelable(t.io);
        try t.io.sleep(.fromMilliseconds(30), .awake);
        try t.expectError(error.Canceled, pending.cancel(t.io));
        try t.expectError(error.Timeout, udp.receive(t.io, &bytes, 25 * std.time.ns_per_ms));
        try peer.send(t.io, &hello.from, "next");
        try t.expectEqualStrings("next", try udp.receive(t.io, &bytes, 2 * std.time.ns_per_s));
    }
}

test "Keep-Alive timeout and max headers cap idle connection lifetime before POST" {
    var server = try listen();
    defer server.deinit(t.io);
    const path = try url(&server);
    defer a.free(path);

    // timeout=1 and max=1 must never pool the socket (too short / last request on socket).
    {
        var client = Client.init(a, t.io, .{ .max_idle = 2, .idle_ms = 30_000 });
        defer client.deinit();
        for ([_]Str{
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\nKeep-Alive: timeout=1\r\n\r\nok",
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\nKeep-Alive: timeout=60, max=1\r\n\r\nok",
        }) |reply| {
            var peer = try t.io.concurrent(serve, .{ &server, &.{reply} });
            defer peer.cancel(t.io) catch {};
            const r = try client.fetch(a, .{ .url = path, .method = .POST, .body = "{}", .timeout_ms = 2000 });
            defer r.deinit(a);
            try peer.await(t.io);
            try t.expectEqual(0, client.stats().idle);
        }
        try t.expectEqual(2, client.stats().opened);
        try t.expectEqual(0, client.stats().reused);
    }

    // timeout=2 caps the pooled socket to 1s (< client idle_ms=30s) so a POST after 1.1s dials fresh.
    {
        var client = Client.init(a, t.io, .{ .max_idle = 2, .idle_ms = 30_000 });
        defer client.deinit();
        const ka2 = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\nKeep-Alive: timeout=2\r\n\r\nok";
        var peer1 = try t.io.concurrent(serve, .{ &server, &.{ka2} });
        defer peer1.cancel(t.io) catch {};
        const r1 = try client.fetch(a, .{ .url = path, .method = .POST, .body = "{}", .timeout_ms = 2000 });
        defer r1.deinit(a);
        try peer1.await(t.io);
        try t.expectEqual(1, client.stats().idle);

        try t.io.sleep(.fromMilliseconds(1100), .awake);
        var peer2 = try t.io.concurrent(serve, .{ &server, &.{ka2} });
        defer peer2.cancel(t.io) catch {};
        const r2 = try client.fetch(a, .{ .url = path, .method = .POST, .body = "{}", .timeout_ms = 2000 });
        defer r2.deinit(a);
        try peer2.await(t.io);
        try t.expectEqual(2, client.stats().opened);
        try t.expectEqual(0, client.stats().reused);
        try t.expectEqual(1, client.stats().idle_expired);
    }
}
