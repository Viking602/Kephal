//! Run through http-test.py with independent loopback peers and a temporary CA.
const std = @import("std");
const Client = @import("shared").HttpClient;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const expect = std.testing.expect;

const Peer = struct {
    client: *Client,
    a: Allocator,
    protocol: Client.Protocol,
    port: u16,
    tls: bool,

    fn request(self: Peer, buf: []u8, path: Str) !Client.Request {
        const url = try std.fmt.bufPrint(buf, "{s}://http-test.invalid:{d}{s}", .{ if (self.tls) "https" else "http", self.port, path });
        return .{
            .url = url,
            .address = try Io.net.IpAddress.parse("127.0.0.1", self.port),
            .protocol = self.protocol,
            .timeout_ms = 6000,
            .headers = &.{.{ .name = "X-Case", .value = "test" }},
        };
    }

    fn get(self: Peer, path: Str) !Client.Response {
        var buf: [256]u8 = undefined;
        return self.client.fetch(self.a, try self.request(&buf, path));
    }
};

pub fn trust(client: *Client) !void {
    try client.ca_bundle.addCertsFromFilePath(client.allocator, client.io, Io.Clock.real.now(client.io), Io.Dir.cwd(), "ca.pem");
    client.ca_ready = true;
}

fn negative(io: Io, a: Allocator, peer: Peer, wrong_host: bool) !void {
    var other = Client.init(a, io, .{});
    defer other.deinit();
    if (wrong_host) try trust(&other) else other.ca_ready = true;
    var buf: [256]u8 = undefined;
    var req = try peer.request(&buf, "/echo");
    var name: [256]u8 = undefined;
    if (wrong_host) req.url = try std.fmt.bufPrint(&name, "https://unrelated.invalid:{d}/echo", .{peer.port});
    if (other.fetch(a, req)) |reply| {
        reply.deinit(a);
        return error.AcceptedInvalidCertificate;
    } else |err| {
        std.debug.print("  rejected {s} with {s}\n", .{ if (wrong_host) "host mismatch" else "unknown CA", @errorName(err) });
        if (wrong_host) try expect(err == error.CertificateHostMismatch) else try expect(err == error.TlsCertificateNotVerified or err == error.CertificateIssuerNotFound);
    }
}

fn ipOrigins(peer: Peer) !void {
    var other = Client.init(peer.a, peer.client.io, .{});
    defer other.deinit();
    try trust(&other);
    var buf: [256]u8 = undefined;
    var req = try peer.request(&buf, "/echo");
    // All origins connect to the pinned IPv4 listener, including the IPv6 identity.
    for ([_]Str{ "127.0.0.1", "[::1]" }) |origin| {
        req.url = try std.fmt.bufPrint(&buf, "https://{s}:{d}/ip", .{ origin, peer.port });
        const response = try other.fetch(peer.a, req);
        defer response.deinit(peer.a);
        try expect(response.status == 200 and std.mem.eql(u8, response.body, "ok"));
    }
    req.url = try std.fmt.bufPrint(&buf, "https://127.0.0.2:{d}/echo", .{peer.port});
    try std.testing.expectError(error.CertificateHostMismatch, other.fetch(peer.a, req));
}

const Sink = struct {
    io: Io,
    started: Io.Event = .unset,
    unblock: Io.Event = .unset,
    seen: usize = 0,
    largest: usize = 0,
    fn head(ctx: *anyopaque, h: Client.Head) !Client.BodyMode {
        const sink: *Sink = @ptrCast(@alignCast(ctx));
        try expect(h.status == .ok);
        sink.started.set(sink.io);
        try sink.unblock.wait(sink.io);
        return .stream;
    }
    fn chunk(ctx: *anyopaque, bytes: Str) !void {
        const sink: *Sink = @ptrCast(@alignCast(ctx));
        for (bytes) |b| try expect(b == 'x');
        sink.seen += bytes.len;
        sink.largest = @max(sink.largest, bytes.len);
    }
};

fn recoverStreams(p: Peer) !void {
    var url: [256]u8 = undefined;
    var base = try p.request(&url, "/echo?q=1");
    base.method = .POST;
    base.timeout_ms = null;
    var requests: [16]Client.Request = undefined;
    var replies: [requests.len]Client.Response = undefined;
    const bodies = try p.a.alloc(u8, 128 * 1024);
    defer p.a.free(bodies);
    for (bodies, 0..) |*b, i| b.* = @truncate(i + (i >> 8));
    for (&requests, 0..) |*r, i| {
        r.* = base;
        // Many short streams followed by a large upload. A dropped datagram
        // must never skip an early request or corrupt a later stream.
        r.body = if (i + 1 == requests.len) bodies else bodies[i..][0..(10 + i)];
    }
    try p.client.fetchBatch(p.a, &requests, &replies);
    defer for (replies) |reply| reply.deinit(p.a);
    for (requests, replies) |req, reply| {
        try expect(reply.protocol == .http3 and reply.status == 200 and std.mem.eql(u8, req.body, reply.body));
    }
    try expect(p.client.stats().opened == 1);
}

// The server responds to HEADERS, then drops data packets from this
// upload. The application can immediately overwrite its request slice.
// The next stream retrieves the bytes delivered by loss recovery.
const Source = struct {
    gate: Io.Event = .unset,
    entered: Io.Event = .unset,
    mode: enum { slow, fail, empty, single },
    step: usize = 0,
    buffer: []u8,

    io: ?Io = null,

    fn allowUpload(ctx: *anyopaque, head: Client.Head) !Client.BodyMode {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        try expect(head.status == .ok);
        self.gate.set(self.io.?);
        return .buffer;
    }

    fn next(ctx: *anyopaque, io: Io) !?Str {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.step += 1;
        if (self.mode == .empty or (self.mode == .single and self.step > 2)) return null;
        switch (self.step) {
            1 => return "",
            2 => @memset(self.buffer, 'a'),
            3 => {
                if (self.mode == .fail) return error.SourceFailed;
                self.entered.set(io);
                try self.gate.wait(io);
                @memset(self.buffer, 'b');
            },
            else => return null,
        }
        return self.buffer;
    }
};

fn streamingUpload(p: Peer, expected: Client.Protocol) !void {
    const io = p.client.io;
    const bytes = try p.a.alloc(u8, 90 * 1024 + 7);
    defer p.a.free(bytes);
    var buf: [256]u8 = undefined;
    var req = try p.request(&buf, "/upload");
    req.method = .POST;
    var src: Source = .{ .mode = .slow, .buffer = bytes };
    req.upload = .{ .ctx = &src, .next = Source.next };
    var op = try p.client.start(p.a, req);
    defer if (op.pending != null) {
        if (op.cancel(io)) |r| r.deinit(p.a) else |_| {}
    };
    try src.entered.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } });
    const sibling = try p.get("/echo");
    defer sibling.deinit(p.a);
    try expect(sibling.protocol == expected and std.mem.eql(u8, sibling.body, "ok"));
    src.gate.set(io);
    const response = try op.await(io);
    defer response.deinit(p.a);
    try expect(response.protocol == expected and response.body.len == 2 * bytes.len and src.step == 4);
    try expect(std.mem.allEqual(u8, response.body[0..bytes.len], 'a'));
    try expect(std.mem.allEqual(u8, response.body[bytes.len..], 'b'));

    // The second chunk depends on the final response head. The peer
    // withholds the response body until it sees the end of the upload.
    src = .{ .mode = .slow, .buffer = bytes, .io = io };
    req.url = (try p.request(&buf, "/continue-upload")).url;
    req.receiver = .{ .ctx = &src, .on_head = Source.allowUpload };
    const duplex = try p.client.fetch(p.a, req);
    defer duplex.deinit(p.a);
    try expect(std.mem.eql(u8, duplex.body, "ok") and src.step == 4);

    req.url = (try p.request(&buf, "/upload")).url;
    req.receiver = null;
    src = .{ .mode = .empty, .buffer = bytes };
    const empty = try p.client.fetch(p.a, req);
    defer empty.deinit(p.a);
    try expect(empty.body.len == 0 and src.step == 1);

    src = .{ .mode = .fail, .buffer = bytes };
    try std.testing.expectError(error.SourceFailed, p.client.fetch(p.a, req));

    // Accepting the first nonempty chunk is enough to produce a reply.
    // A blocked producer must be joined before the caller reuses src.
    src = .{ .mode = .slow, .buffer = bytes };
    req.url = (try p.request(&buf, "/partial-upload")).url;
    const early = try p.client.fetch(p.a, req);
    defer early.deinit(p.a);
    try expect(std.mem.eql(u8, early.body, "accepted") and src.step <= 3);

    req.url = (try p.request(&buf, "/upload")).url;
    src = .{ .mode = .slow, .buffer = bytes };
    op = try p.client.start(p.a, req);
    try src.entered.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } });
    try std.testing.expectError(error.Canceled, op.cancel(io));

    src = .{ .mode = .slow, .buffer = bytes };
    req.timeout_ms = 160;
    try std.testing.expectError(error.Timeout, p.client.fetch(p.a, req));
    src = .{ .mode = .slow, .buffer = bytes };
    req.timeout_ms = 6000;
    req.idle_timeout_ms = 200;
    try std.testing.expectError(error.Timeout, p.client.fetch(p.a, req));
    if (expected == .http2) {
        // A single borrowed chunk spans many slow WINDOW_UPDATEs.
        // Progress must extend the idle timer, never the total deadline.
        const large = try p.a.alloc(u8, 1 << 20);
        defer p.a.free(large);
        req.url = (try p.request(&buf, "/paced-upload")).url;
        src = .{ .mode = .single, .buffer = large };
        const paced = try p.client.fetch(p.a, req);
        defer paced.deinit(p.a);
        try expect(std.mem.eql(u8, paced.body, "ok") and src.step == 3);
        src = .{ .mode = .single, .buffer = large };
        req.timeout_ms = 260;
        try std.testing.expectError(error.Timeout, p.client.fetch(p.a, req));
    }
    const after = try p.get("/echo");
    defer after.deinit(p.a);
    try expect(std.mem.eql(u8, after.body, "ok") and p.client.stats().opened == 1);
}

fn earlyReply(p: Peer) !void {
    var url: [256]u8 = undefined;
    var req = try p.request(&url, "/early");
    req.method = .POST;
    const bytes = try p.a.alloc(u8, 40 << 10);
    defer p.a.free(bytes);
    for (bytes, 0..) |*b, i| b.* = @truncate(i ^ (i >> 8));
    req.body = bytes;
    var op = try p.client.start(p.a, req);
    const early = try op.await(p.client.io);
    defer early.deinit(p.a);
    @memset(bytes, 0);
    try expect(early.status == 200 and std.mem.eql(u8, early.body, "accepted"));
    const received = try p.get("/verify-early");
    defer received.deinit(p.a);
    try expect(received.status == 200 and received.body.len == bytes.len);
    for (received.body, 0..) |b, i| try expect(b == @as(u8, @truncate(i ^ (i >> 8))));
    try expect(p.client.stats().opened == 1);
}

fn replyWindows(p: Peer) !void {
    var url: [256]u8 = undefined;
    var req = try p.request(&url, "/window");
    req.timeout_ms = null;
    const requests: [20]Client.Request = @splat(req);
    var replies: [requests.len]Client.Response = undefined;
    try p.client.fetchBatch(p.a, &requests, &replies);
    defer for (replies) |reply| reply.deinit(p.a);
    for (replies) |reply| {
        try expect(reply.protocol == .http3 and reply.status == 200);
        try expect(reply.body.len == 65536 and std.mem.allEqual(u8, reply.body, 'w'));
    }
    try expect(p.client.stats().opened == 1);
}

fn concurrent(p: Peer, expected: Client.Protocol, comptime width: usize, body: Str) !void {
    var urls: [width][256]u8 = undefined;
    var ops: [urls.len]Client.Future = undefined;
    var count: usize = 0;
    defer for (ops[0..count]) |*op| {
        if (op.pending != null) if (op.cancel(p.client.io)) |r| r.deinit(p.a) else |_| {};
    };
    // The server releases this barrier in reverse order only when it has
    // observed twelve distinct streams on the same connection.
    for (&ops, &urls, 0..) |*op, *url, i| {
        var path: [32]u8 = undefined;
        var req = try p.request(url, try std.fmt.bufPrint(&path, "/barrier/{d}/{d}", .{ urls.len, i }));
        if (body.len != 0) {
            req.method = .POST;
            req.body = body;
        }
        op.* = try p.client.start(p.a, req);
        count += 1;
    }
    for (&ops, 0..) |*op, i| {
        const r = try op.await(p.client.io);
        defer r.deinit(p.a);
        try expect(r.status == 200 and r.protocol == expected and try std.fmt.parseInt(usize, r.body, 10) == i);
    }
    try expect(p.client.stats().opened == 1);
}

/// Exercise two awaiters sharing a warm connection while a complete frame
/// spans several reads. Some requests have a timer and others can lend the
/// reader to the waiting thread. Neither path may steal a sibling's reply.
fn sharedReads(p: Peer, protocol: Client.Protocol) !void {
    const io = p.client.io;
    const opened = p.client.stats().opened;
    const split = if (protocol == .http3) "/separate-fin" else "/split-frame";
    var a: [256]u8 = undefined;
    var b: [256]u8 = undefined;
    var first = try p.request(&a, split);
    var second = try p.request(&b, "/echo?q=1");
    second.method = .POST;
    second.body = "other stream";
    first.timeout_ms = null;
    for (0..8) |round| {
        second.timeout_ms = if (round % 2 == 0) null else 6000;
        var one = try p.client.start(p.a, first);
        defer if (one.pending != null) {
            if (one.cancel(io)) |r| r.deinit(p.a) else |_| {}
        };
        var two = try p.client.start(p.a, second);
        defer if (two.pending != null) {
            if (two.cancel(io)) |r| r.deinit(p.a) else |_| {}
        };
        var other = try io.concurrent(Client.Future.await, .{ &two, io });
        const result = one.await(io);
        const sibling = other.await(io);
        defer if (sibling) |r| r.deinit(p.a) else |_| {};
        const primary = try result;
        defer primary.deinit(p.a);
        const reply = try sibling;
        try expect(primary.protocol == protocol and primary.status == 200 and std.mem.eql(u8, primary.body, "ok"));
        try expect(reply.protocol == protocol and reply.status == 200 and std.mem.eql(u8, reply.body, second.body));
    }
    try expect(p.client.stats().opened == opened and p.client.stats().active == 0);
}

const CallbackProbe = struct {
    seen: usize = 0,
    heads: usize = 0,
    mode: Client.BodyMode = .stream,

    fn head(ctx: *anyopaque, value: Client.Head) !Client.BodyMode {
        const probe: *CallbackProbe = @ptrCast(@alignCast(ctx));
        try expect(value.status == .ok);
        probe.heads += 1;
        return probe.mode;
    }

    fn body(ctx: *anyopaque, data: Str) !void {
        const probe: *CallbackProbe = @ptrCast(@alignCast(ctx));
        for (data) |byte| try expect(byte == 'x');
        probe.seen += data.len;
    }
};

const AsyncHead = struct {
    action: enum { buffer, skip, reject, missing, hold },
    io: Io,
    calls: usize = 0,
    entered: Io.Event = .unset,
    release: Io.Event = .unset,

    fn head(ctx: *anyopaque, h: Client.Head) !Client.BodyMode {
        const self: *AsyncHead = @ptrCast(@alignCast(ctx));
        try expect(h.status == .ok);
        self.calls += 1;
        switch (self.action) {
            .buffer => {
                self.entered.set(self.io);
                return .buffer;
            },
            .skip => return .skip,
            .reject => return error.TestRejected,
            .missing => return .stream,
            .hold => {
                // Deliberately suspend at the boundary to force a race.
                self.entered.set(self.io);
                try self.release.waitTimeout(self.io, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });
                return .buffer;
            },
        }
    }

    fn receiver(self: *AsyncHead) Client.Receiver {
        return .{ .ctx = self, .on_head = head, .nonblocking = true };
    }
};

fn standaloneSubmit(p: Peer) !void {
    const io = p.client.io;
    // No Future.await, timeout watcher or synchronous request can help.
    // The response head must arrive on the background task alone.
    var url: [256]u8 = undefined;
    var req = try p.request(&url, "/echo");
    req.timeout_ms = null;
    var probe: AsyncHead = .{ .io = io, .action = .buffer };
    req.receiver = probe.receiver();
    var op = try p.client.start(p.a, req);
    defer if (op.pending != null) {
        if (op.cancel(io)) |r| r.deinit(p.a) else |_| {}
    };
    try probe.entered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });
    const reply = try op.await(io);
    defer reply.deinit(p.a);
    try expect(probe.calls == 1 and std.mem.eql(u8, reply.body, "ok"));
    try expect(p.client.stats().opened == 1);
}

fn asyncHeads(p: Peer) !void {
    const opened = p.client.stats().opened;
    const io = p.client.io;
    var probes = [_]AsyncHead{
        .{ .io = io, .action = .reject },
        .{ .io = io, .action = .skip },
        .{ .io = io, .action = .missing },
        .{ .io = io, .action = .buffer },
    };
    var urls: [probes.len][256]u8 = undefined;
    var jobs: [probes.len]Client.Future = undefined;
    var count: usize = 0;
    defer for (jobs[0..count]) |*job| {
        if (job.pending != null) if (job.cancel(io)) |r| r.deinit(p.a) else |_| {};
    };
    for (&probes, &urls, &jobs, 0..) |*probe, *url, *job, i| {
        var path: [32]u8 = undefined;
        var req = try p.request(url, try std.fmt.bufPrint(&path, "/barrier/{d}/{d}", .{ probes.len, i }));
        req.receiver = probe.receiver();
        job.* = try p.client.start(p.a, req);
        count += 1;
    }
    try std.testing.expectError(error.TestRejected, jobs[0].await(io));
    const skipped = try jobs[1].await(io);
    defer skipped.deinit(p.a);
    try expect(skipped.status == 200 and skipped.body.len == 0);
    try std.testing.expectError(error.MissingReceiver, jobs[2].await(io));
    const accepted = try jobs[3].await(io);
    defer accepted.deinit(p.a);
    try expect(std.mem.eql(u8, accepted.body, "3"));
    for (&probes) |*probe| try expect(probe.calls == 1);

    var probe: AsyncHead = .{ .io = io, .action = .hold };
    var flag: std.atomic.Value(bool) = .init(false);
    var buf: [256]u8 = undefined;
    var req = try p.request(&buf, "/echo");
    req.receiver = probe.receiver();
    req.cancel = &flag;
    var op = try p.client.start(p.a, req);
    defer if (op.pending != null) {
        if (op.cancel(io)) |r| r.deinit(p.a) else |_| {}
    };
    defer probe.release.set(io);
    try probe.entered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(4), .clock = .awake } });
    flag.store(true, .release);
    try io.sleep(.fromMilliseconds(120), .awake);
    probe.release.set(io);
    try std.testing.expectError(error.Canceled, op.await(io));
    try expect(probe.calls == 1);
    const after = try p.get("/echo");
    defer after.deinit(p.a);
    try expect(std.mem.eql(u8, after.body, "ok"));
    try expect(p.client.stats().opened == opened and p.client.stats().active == 0);
}

fn raiseCancel(io: Io, flag: *std.atomic.Value(bool)) !void {
    try io.sleep(.fromMilliseconds(50), .awake);
    flag.store(true, .release);
}

fn transfers(p: Peer, expected: Client.Protocol) !void {
    const io = p.client.io;
    var buf: [256]u8 = undefined;
    var req = try p.request(&buf, "/echo?q=1");
    req.method = .POST;
    // Wrap the large QUIC send ring twice and require multiple window
    // grants, then repeat with the caller's own destination buffer.
    const data = try p.a.alloc(u8, (1 << 20) + 131_117);
    defer p.a.free(data);
    var random = std.Random.DefaultPrng.init(892);
    random.random().bytes(data);
    if (expected == .http1) {
        // Grow the TLS buffers on the following MiB upload, retaining the connection.
        req.body = data[0 .. 256 << 10];
        const before = try p.client.fetch(p.a, req);
        defer before.deinit(p.a);
        try expect(before.protocol == .http1 and std.mem.eql(u8, before.body, req.body));
    }
    if (expected == .http2) {
        var path: [256]u8 = undefined;
        var frame = try p.request(&path, "/frame-limits");
        frame.timeout_ms = null;
        frame.method = .POST;
        frame.body = data[0..65536];
        const split = try p.client.fetch(p.a, frame);
        defer split.deinit(p.a);
        try expect(split.protocol == .http2 and std.mem.eql(u8, frame.body, split.body));
    }
    req.body = data;
    req.capture_headers = true;
    const echo = try p.client.fetch(p.a, req);
    defer echo.deinit(p.a);
    try expect(echo.protocol == expected and echo.status == 200);
    try expect(std.mem.eql(u8, data, echo.body));
    try expect(std.mem.indexOf(u8, echo.headers, "x-confirmed: yes\r\n") != null);

    // Mirror the daemon's local header callback on a warm connection.
    // Exercise both sides of the inline write bound, including a response
    // whose HEADERS and last DATA/FIN arrive at different times.
    {
        const before = p.client.stats().opened;
        var local: CallbackProbe = .{ .mode = .buffer };
        var timed = req;
        timed.receiver = .{ .nonblocking = true, .ctx = &local, .on_head = CallbackProbe.head };
        for ([_]usize{ 11, 16 << 10, (16 << 10) + 1, 64 << 10, (64 << 10) + 1 }) |len| {
            timed.body = data[0..len];
            const got = try p.client.fetch(p.a, timed);
            defer got.deinit(p.a);
            try expect(got.protocol == expected and std.mem.eql(u8, got.body, timed.body));
            try expect(std.mem.indexOf(u8, got.headers, "x-confirmed: yes\r\n") != null);
        }
        var split_url: [256]u8 = undefined;
        var split = try p.request(&split_url, if (expected == .http3) "/separate-fin" else "/split-frame");
        split.receiver = timed.receiver;
        const got = try p.client.fetch(p.a, split);
        defer got.deinit(p.a);
        try expect(std.mem.eql(u8, got.body, "ok") and got.headers.len == 0);
        try expect(local.heads == 6 and p.client.stats().opened == before);
    }

    const destination = try p.a.alloc(u8, data.len + 1);
    defer p.a.free(destination);
    @memset(destination, 0xcd);
    req.response_buffer = destination[0..data.len];
    var buffered = try p.client.start(p.a, req);
    const direct = try buffered.await(io);
    defer direct.deinit(p.a);
    try expect(direct.borrowed_body and direct.body.ptr == destination.ptr and std.mem.eql(u8, direct.body, data));
    try expect(destination[data.len] == 0xcd);
    if (expected == .http1) {
        for ([_]usize{ 256 << 10, 1 << 20, 65 << 10, 64 << 10 }) |n| {
            req.body = data[0..n];
            req.response_buffer = destination[0..n];
            const reply = try p.client.fetch(p.a, req);
            defer reply.deinit(p.a);
            try expect(reply.borrowed_body and std.mem.eql(u8, reply.body, req.body));
        }
        const small = try p.get("/echo");
        defer small.deinit(p.a);
        try expect(std.mem.eql(u8, small.body, "ok"));
        try expect(p.client.stats().opened == 1);
        return;
    }
    req = try p.request(&buf, "/echo");
    req.response_buffer = destination[0..1];
    try std.testing.expectError(error.StreamTooLong, p.client.fetch(p.a, req));
    req.response_buffer = destination;
    req.max_body_bytes = 1;
    try std.testing.expectError(error.StreamTooLong, p.client.fetch(p.a, req));

    var sink: Sink = .{ .io = io };
    req = try p.request(&buf, "/large");
    req.receiver = .{ .ctx = &sink, .on_head = Sink.head, .on_chunk = Sink.chunk };
    var slow = try p.client.start(p.a, req);
    defer if (slow.pending != null) {
        if (slow.cancel(io)) |r| r.deinit(p.a) else |_| {}
    };
    defer sink.unblock.set(io);
    try sink.started.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(4), .clock = .awake } });
    // Give the peer time to exhaust the stalled stream’s receive credit.
    try io.sleep(.fromMilliseconds(80), .awake);
    const fast = try p.get("/echo");
    defer fast.deinit(p.a);
    try expect(std.mem.eql(u8, fast.body, "ok"));
    sink.unblock.set(io);
    const streamed = try slow.await(io);
    defer streamed.deinit(p.a);
    try expect(streamed.body.len == 0 and sink.seen == 1_100_000);
    const bound: usize = if (expected == .http3) (256 + 80) << 10 else 1 << 20;
    try expect(sink.largest <= bound);
    std.debug.print("  stalled stream, largest callback {d} bytes\n", .{sink.largest});

    // More than two complete turns through the fixed QUIC stream table.
    // Each final STREAM frame has no payload, after all DATA was consumed.
    {
        const before = p.client.stats().opened;
        const h3 = expected == .http3;
        // Alternate direct receives and queued requests, including a
        // delayed FIN which can arrive after switching back to the reader.
        for (0..if (h3) @as(usize, 96) else 8) |n| {
            var split = try p.request(&buf, if (h3) "/separate-fin" else "/split-frame");
            if (n % 4 != 0) split.timeout_ms = null;
            const r = try p.client.fetch(p.a, split);
            defer r.deinit(p.a);
            try expect(std.mem.eql(u8, r.body, "ok"));
        }
        var silent_req = try p.request(&buf, "/stall");
        silent_req.timeout_ms = null;
        for (0..8) |n| {
            var pending = try io.concurrent(Client.fetch, .{ p.client, p.a, silent_req });
            errdefer if (pending.cancel(io)) |reply| reply.deinit(p.a) else |_| {};
            try io.sleep(.fromMicroseconds(@intCast(300 * n + 1)), .awake);
            const immediate = try p.get("/echo");
            defer immediate.deinit(p.a);
            try expect(std.mem.eql(u8, immediate.body, "ok"));
            try std.testing.expectError(error.Canceled, pending.cancel(io));
        }
        try expect(p.client.stats().opened == before);
    }
    var stalled = try p.client.start(p.a, try p.request(&buf, "/stall"));
    defer if (stalled.pending != null) {
        if (stalled.cancel(io)) |r| r.deinit(p.a) else |_| {}
    };
    const other = try p.get("/echo");
    defer other.deinit(p.a);
    try expect(std.mem.eql(u8, other.body, "ok"));
    try std.testing.expectError(error.Canceled, stalled.cancel(io));

    req = try p.request(&buf, "/stall");
    req.idle_timeout_ms = 90;
    try std.testing.expectError(error.Timeout, p.client.fetch(p.a, req));
    var silent = try p.client.start(p.a, req);
    try std.testing.expectError(error.Timeout, silent.await(io));

    // Timed synchronous calls on a warm connection share the writer.
    // Explicit cancellation and an expired total deadline must retire the
    // affected stream and leave the origin available for the next callback.
    req.idle_timeout_ms = 0;
    req.timeout_ms = 80;
    try std.testing.expectError(error.Timeout, p.client.fetch(p.a, req));
    var flag: std.atomic.Value(bool) = .init(false);
    var raising = try io.concurrent(raiseCancel, .{ io, &flag });
    defer raising.cancel(io) catch {};
    req.timeout_ms = 2500;
    req.cancel = &flag;
    try std.testing.expectError(error.Canceled, p.client.fetch(p.a, req));

    req = try p.request(&buf, "/large");
    var probe: CallbackProbe = .{};
    req.receiver = .{ .nonblocking = true, .ctx = &probe, .on_head = CallbackProbe.head, .on_chunk = CallbackProbe.body };
    const streamed_direct = try p.client.fetch(p.a, req);
    defer streamed_direct.deinit(p.a);
    try expect(streamed_direct.status == 200 and streamed_direct.body.len == 0 and probe.seen == 1_100_000 and probe.heads == 1);

    req = try p.request(&buf, "/echo");
    req.max_body_bytes = 1;
    try std.testing.expectError(error.StreamTooLong, p.client.fetch(p.a, req));
    req.max_body_bytes = 1024;
    req.method = .HEAD;
    const no_body = try p.client.fetch(p.a, req);
    defer no_body.deinit(p.a);
    try expect(no_body.status == 200 and no_body.body.len == 0);

    // More requests than the number of in-memory QUIC stream slots.
    for (0..70) |_| {
        const res = try p.get("/echo");
        defer res.deinit(p.a);
        try expect(std.mem.eql(u8, res.body, "ok"));
    }
    const stats = p.client.stats();
    try expect(stats.opened == 1 and stats.active == 0 and stats.idle == 1);
}

fn batches(p: Peer, protocol: Client.Protocol) !void {
    var urls: [20][256]u8 = undefined;
    var requests: [urls.len]Client.Request = undefined;
    var replies: [urls.len]Client.Response = undefined;
    for (&urls, &requests, 0..) |*url, *req, i| {
        var path: [40]u8 = undefined;
        req.* = try p.request(url, try std.fmt.bufPrint(&path, "/barrier/{d}/{d}", .{ urls.len, i }));
        req.timeout_ms = null;
        req.protocol = protocol;
    }
    var group = try p.client.startBatch(p.a, &requests, &replies);
    try group.await(p.client.io);
    for (replies, 0..) |reply, i| {
        defer reply.deinit(p.a);
        try expect(try std.fmt.parseInt(usize, reply.body, 10) == i);
    }
    var buf: [256]u8 = undefined;
    if (protocol == .http2) {
        const cap = try p.get("/current-limit");
        defer cap.deinit(p.a);
        const wanted: usize = if (@import("builtin").os.tag == .windows) 40 << 10 else 64 << 10;
        try expect(try std.fmt.parseInt(usize, cap.body, 10) == wanted);
    }
    var normal = try p.request(&buf, "/echo");
    normal.timeout_ms = null;
    normal.protocol = protocol;
    @memset(&requests, normal);
    // Hand reception back to the reader in the middle of a group. The
    // first stream can finish before a frame split across two peer writes.
    const opened = p.client.stats().opened;
    var split: [256]u8 = undefined;
    var delayed = try p.request(&split, if (protocol == .http3) "/separate-fin" else "/split-frame");
    delayed.protocol = protocol;
    delayed.timeout_ms = null;
    for (0..8) |round| {
        requests[requests.len - 1] = if (round % 3 == 2) delayed else normal;
        try p.client.fetchBatch(p.a, &requests, &replies);
        defer for (replies) |reply| reply.deinit(p.a);
        for (replies) |reply| {
            try expect(reply.protocol == protocol and std.mem.eql(u8, reply.body, "ok"));
        }
    }
    try expect(p.client.stats().opened == opened);
    requests[5].max_body_bytes = 1;
    try std.testing.expectError(error.StreamTooLong, p.client.fetchBatch(p.a, &requests, &replies));
    var stalled: [256]u8 = undefined;
    requests[5] = try p.request(&stalled, "/stall");
    requests[5].timeout_ms = null;
    requests[5].protocol = protocol;
    var op = try p.client.startBatch(p.a, &requests, &replies);
    try p.client.io.sleep(.fromMilliseconds(30), .awake);
    try std.testing.expectError(error.Canceled, op.cancel(p.client.io));
    requests[5].timeout_ms = 5000;
    var timed = try p.client.startBatch(p.a, &requests, &replies);
    try p.client.io.sleep(.fromMilliseconds(30), .awake);
    try std.testing.expectError(error.Canceled, timed.cancel(p.client.io));
    const result = try p.client.fetch(p.a, normal);
    defer result.deinit(p.a);
    try expect(result.status == 200 and std.mem.eql(u8, result.body, "ok"));
    try expect(p.client.stats().opened == 1 and p.client.stats().active == 0);
}

fn checkQueuedEcho(p: Peer, q: *Client.CompletionQueue, protocol: Client.Protocol, seen: []bool) !void {
    const item = (try q.next()) orelse return error.MissingResponse;
    const reply = try item.response;
    defer reply.deinit(p.a);
    try expect(item.tag < seen.len and !seen[item.tag]);
    seen[item.tag] = true;
    try expect(reply.protocol == protocol and std.mem.eql(u8, reply.body, "ok"));
}

fn rollingEcho(p: Peer, protocol: Client.Protocol) !void {
    var q = p.client.completions();
    defer q.deinit();
    var echo: [256]u8 = undefined;
    const quick = try p.request(&echo, "/echo");
    var submitted: usize = 0;
    var seen: [384]bool = @splat(false);
    for (0..seen.len) |_| {
        while (submitted < seen.len and q.count < 24) : (submitted += 1)
            try q.submit(p.a, quick, submitted);
        try checkQueuedEcho(p, &q, protocol, &seen);
    }
    try expect(try q.next() == null);
    try expect(p.client.stats().opened == 1);
}

fn queueHandoff(p: Peer, protocol: Client.Protocol) !void {
    const io = p.client.io;
    const Waiter = struct {
        fn wait(q: *Client.CompletionQueue, started: *Io.Event) !void {
            started.set(q.client.io);
            const item = try q.next() orelse return error.MissingResponse;
            if (item.response) |reply| reply.deinit(q.client.allocator) else |err| return err;
            return error.UnexpectedResponse;
        }
    };
    var q = p.client.completions();
    defer q.deinit();
    var url: [256]u8 = undefined;
    const silent = try p.request(&url, "/stall");
    try q.submit(p.client.allocator, silent, 701);
    // Cancel the wait itself while a stream is silent. An independent
    // caller arriving during the wait must still make progress.
    {
        var started: Io.Event = .unset;
        var job = try io.concurrent(Waiter.wait, .{ &q, &started });
        defer job.cancel(io) catch {};
        try started.wait(io);
        try io.sleep(.fromMilliseconds(5), .awake);
        const sibling = try p.get("/echo");
        defer sibling.deinit(p.a);
        try expect(std.mem.eql(u8, sibling.body, "ok"));
        try std.testing.expectError(error.Canceled, job.cancel(io));
    }
    try expect(q.count == 1 and q.cancel(701));
    const canceled = (try q.next()).?;
    try expect(canceled.tag == 701);
    try std.testing.expectError(error.Canceled, canceled.response);
    // After a completion the consumer can stop polling. The reader must
    // resume on its own and complete every remaining response.
    var echo: [256]u8 = undefined;
    const quick = try p.request(&echo, "/echo");
    var seen: [16]bool = @splat(false);
    for (0..seen.len) |i| try q.submit(p.a, quick, i);
    try checkQueuedEcho(p, &q, protocol, &seen);
    const start = Io.Clock.awake.now(io);
    while (p.client.stats().active != 0) {
        if (start.untilNow(io, .awake).toMilliseconds() > 3000) return error.ReaderStalled;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    while (q.count != 0) try checkQueuedEcho(p, &q, protocol, &seen);
    try expect(p.client.stats().opened == 1);
}

fn saturation(p: Peer, protocol: Client.Protocol) !void {
    const io = p.client.io;
    var url: [256]u8 = undefined;
    var stalled = try p.client.start(p.a, try p.request(&url, "/stall"));
    defer if (stalled.pending != null) {
        if (stalled.cancel(io)) |r| r.deinit(p.a) else |_| {}
    };
    // A response that never ends must not exhaust stream slots permanently.
    for (0..84) |_| {
        const r = try p.get("/echo");
        defer r.deinit(p.a);
        try expect(r.protocol == protocol and std.mem.eql(u8, r.body, "ok"));
    }
    // Keep one older stream outstanding while recycling queue slots in
    // completion order. The active window spans several QUIC ID rotations.
    try rollingEcho(p, protocol);
    try std.testing.expectError(error.Canceled, stalled.cancel(io));
    try rollingEcho(p, protocol);
    try queueHandoff(p, protocol);
    var normal = try p.request(&url, "/echo");
    normal.timeout_ms = null;
    normal.protocol = protocol;
    const batch: [80]Client.Request = @splat(normal);
    var results: [batch.len]Client.Response = undefined;
    try p.client.fetchBatch(p.a, &batch, &results);
    defer for (results) |r| r.deinit(p.a);
    for (results) |r| try expect(r.protocol == protocol and std.mem.eql(u8, r.body, "ok"));
    try expect(p.client.stats().active == 0);
}

fn webSockets(client: *Client, mode: Str, port: u16) !void {
    const io = client.io;
    const a = client.allocator;
    for ([_]Str{ "/fragment?case=1", "/stall", "/limit", "/invalid", "/partial", "/burst" }, 0..) |path, i| {
        var buf: [256]u8 = undefined;
        const url = try std.fmt.bufPrint(&buf, "{s}://http-test.invalid:{d}{s}", .{ mode, port, path });
        const options: Client.WebSocket.Options = .{
            .url = url,
            .address = try Io.net.IpAddress.parse("127.0.0.1", port),
            .headers = &.{
                .{ .name = "Sec-WebSocket-Protocol", .value = "chat, other" },
                .{ .name = "X-Case", .value = "hello" },
            },
        };
        var dial = try Client.WebSocket.connectAsync(client, options);
        const ws = try dial.await(io);
        defer ws.destroy();
        try expect(std.mem.eql(u8, ws.protocol, "chat"));
        switch (i) {
            0 => {
                try ws.sendPing("client");
                try ws.sendText("hello 指令");
                const text = try ws.recvTimeout(a, 128, 2000);
                defer text.deinit(a);
                try expect(!text.is_binary and std.mem.eql(u8, text.data, "分片"));
                for ([_]usize{ 0, 125, 126, 65535, 65536, 131119 }) |n| {
                    const bytes = try a.alloc(u8, n);
                    defer a.free(bytes);
                    io.random(bytes);
                    try ws.sendBinary(bytes);
                    const echo = try ws.recvAlloc(a, n);
                    defer echo.deinit(a);
                    try expect(echo.is_binary and std.mem.eql(u8, echo.data, bytes));
                }
                try std.testing.expectError(error.ConnectionClosed, ws.recvAlloc(a, 128));
                try expect(ws.closeCode() == 4001);
            },
            1 => {
                try std.testing.expectError(error.Timeout, ws.recvTimeout(a, 128, 35));
                try ws.sendPing("still here");
                var reader = try ws.recvAsync(a, 128);
                try io.sleep(.fromMilliseconds(25), .awake);
                ws.signalClose();
                try std.testing.expectError(error.ConnectionClosed, reader.await(io));
            },
            2 => try std.testing.expectError(error.MessageTooLarge, ws.recvAlloc(a, 5)),
            3 => try std.testing.expectError(error.WsProtocolError, ws.recvAlloc(a, 128)),
            4 => {
                // A frame header and a single payload byte arrive early.
                // Timeout covers the rest of the frame, and the next call
                // joins it without losing the earlier bytes.
                try std.testing.expectError(error.Timeout, ws.recvTimeout(a, 128, 30));
                try std.testing.expectError(error.Timeout, ws.recvTimeout(a, 128, 30));
                var buf2: [6]u8 = undefined;
                const msg = try ws.recvInto(&buf2);
                try expect(msg.is_binary and std.mem.eql(u8, msg.data, "abcdef"));
            },
            5 => {
                var send = try ws.sendAsync(.{ .data = "hello", .is_binary = false });
                try send.await(io);
                const parts = [_]Client.WebSocket.View{
                    .{ .data = "one", .is_binary = false },
                    .{ .data = "two", .is_binary = true },
                    .{ .data = "", .is_binary = true },
                };
                try ws.sendBatch(&parts);
                var storage: [5]u8 = undefined;
                const greeting = try ws.recvInto(&storage);
                try expect(!greeting.is_binary and std.mem.eql(u8, greeting.data, "hello"));
                for (parts) |part| {
                    const msg = try ws.recvInto(&storage);
                    try expect(msg.is_binary == part.is_binary and std.mem.eql(u8, msg.data, part.data));
                }
                // Exercise a large batch, then reuse the same writers for a
                // small message. Misaligned lengths cross TLS record boundaries.
                const body = try a.alloc(u8, 65537);
                defer a.free(body);
                for (body, 0..) |*byte, j| byte.* = @truncate(j);
                const dst = try a.alloc(u8, body.len + 1);
                defer a.free(dst);
                const large: [4]Client.WebSocket.View = @splat(.{ .data = body, .is_binary = true });
                try ws.sendBatch(&large);
                for (large) |_| {
                    const msg = try ws.recvInto(dst);
                    try expect(msg.is_binary and std.mem.eql(u8, msg.data, body));
                }
                try ws.sendText("after");
                const after = try ws.recvInto(&storage);
                try expect(!after.is_binary and std.mem.eql(u8, after.data, "after"));
            },
            else => unreachable,
        }
    }
    std.debug.print("{s} passed. Fragmentation, ping/pong, binary, close, limit, malformed frame, cancellation\n", .{mode});
}

fn proxies(client: *Client, mode: Str, port: u16) !bool {
    const ws = std.mem.eql(u8, mode, "wssproxy");
    const https = std.mem.eql(u8, mode, "secureproxy");
    const plain = std.mem.eql(u8, mode, "socks5");
    const scheme: Str = if (https) "https" else if (plain) "socks5" else if (ws or std.mem.eql(u8, mode, "socks5h")) "socks5h" else if (std.mem.eql(u8, mode, "connect")) "http" else return false;
    var buf: [256]u8 = undefined;
    const proxy = try std.fmt.bufPrint(&buf, "{s}://user:p%40ss@{s}:{d}", .{ scheme, if (https) "localhost" else "127.0.0.1", port });
    const a = client.allocator;
    if (ws) {
        const socket = try client.webSocket(.{
            .proxy_url = proxy,
            .url = "wss://http-test.invalid/",
            .headers = &.{.{ .name = "Sec-WebSocket-Protocol", .value = "chat" }},
        });
        defer socket.destroy();
        try socket.sendText("connected");
        const msg = try socket.recvTimeout(a, 256, 4000);
        defer msg.deinit(a);
        try expect(std.mem.eql(u8, msg.data, "connected"));
        try socket.sendClose(1000, "done");
    } else {
        for (0..3) |_| {
            const bytes: [25_600]u8 = @splat(0x5c);
            const payload: Str = if (plain) "" else &bytes;
            const reply = try client.fetch(a, .{
                .method = if (plain) .GET else .POST,
                .url = if (plain) "http://127.0.0.1/path" else "https://http-test.invalid:443/echo?q=1",
                .proxy_url = proxy,
                .body = payload,
                .timeout_ms = 4000,
                .headers = &.{.{ .name = "X-Case", .value = "test" }},
            });
            defer reply.deinit(a);
            try expect(reply.status == 200 and std.mem.eql(u8, reply.body, if (plain) "ok" else payload));
        }
        try expect(client.stats().opened == 1);
    }
    std.debug.print("{s} passed. Authenticated proxy, connection count {d}\n", .{ mode, client.stats().opened });
    return true;
}

fn extendedSockets(client: *Client, mode: Str, port: u16) !void {
    const io = client.io;
    const a = client.allocator;
    const clear = std.mem.eql(u8, mode, "ws-h2c");
    const h3 = std.mem.eql(u8, mode, "ws-h3");
    const fallback = std.mem.eql(u8, mode, "ws-fallback");
    const version: Client.Protocol = if (h3) .http3 else .http2;
    const p: Peer = .{ .client = client, .a = a, .protocol = version, .port = port, .tls = !clear };
    var buf: [256]u8 = undefined;
    const target = try std.fmt.bufPrint(&buf, "{s}://http-test.invalid:{d}", .{ if (clear) "ws" else "wss", port });
    var url: [256]u8 = undefined;
    var opts: Client.WebSocket.Options = .{
        .url = try std.fmt.bufPrint(&url, "{s}/chat?x=1", .{target}),
        .protocol = version,
        .headers = &.{
            .{ .name = "Sec-WebSocket-Protocol", .value = "echo, chat" },
            .{ .name = "X-Case", .value = "tunnel" },
        },
        .timeout_ms = 3000,
        .address = try Io.net.IpAddress.parse("127.0.0.1", port),
    };
    var small: [128]u8 = undefined;
    if (fallback) {
        try std.testing.expectError(error.ExtendedConnectUnsupported, client.webSocket(opts));
        opts.protocol = .auto;
        opts.headers = &.{};
        const ws = try client.webSocket(opts);
        defer ws.destroy();
        try expect(ws.httpVersion() == .http1);
        try expect(std.mem.eql(u8, (try ws.recvInto(&small)).data, "fallback"));
        std.debug.print("{s} passed. Strict refusal and automatic HTTP/1.1 fallback\n", .{mode});
        return;
    }
    var start = try Client.WebSocket.connectAsync(client, opts);
    const first = try start.await(io);
    defer first.destroy();
    try expect(first.httpVersion() == version and std.mem.eql(u8, first.protocol, "chat"));
    if (!clear and !h3) opts.protocol = .auto;
    {
        const second = try client.webSocket(opts);
        defer second.destroy();
        try expect(second.httpVersion() == version);
        try std.testing.expectError(error.Timeout, second.recvTimeout(a, 256, 20));
        try first.sendText("first");
        try expect(std.mem.eql(u8, (try first.recvInto(&small)).data, "first"));
        try expect(std.mem.eql(u8, (try first.recvInto(&small)).data, "pong received"));
        try second.sendText("second");
        try expect(std.mem.eql(u8, (try second.recvInto(&small)).data, "second"));
        try expect(std.mem.eql(u8, (try second.recvInto(&small)).data, "pong received"));
        var pending = try second.recvAsync(a, 128);
        second.signalClose();
        try std.testing.expectError(error.ConnectionClosed, pending.await(io));
    }
    for ([_]Str{ "/unrequested", "/reject" }) |path| {
        opts.url = try std.fmt.bufPrint(&url, "{s}{s}", .{ target, path });
        try std.testing.expectError(error.WsHandshakeRejected, client.webSocket(opts));
    }
    {
        opts.url = try std.fmt.bufPrint(&url, "{s}/close", .{target});
        const closing = try client.webSocket(opts);
        defer closing.destroy();
        try std.testing.expectError(error.ConnectionClosed, closing.recvInto(&small));
        try expect(closing.closeCode() == 4002);
    }
    {
        opts.url = try std.fmt.bufPrint(&url, "{s}/reset", .{target});
        const reset = try client.webSocket(opts);
        defer reset.destroy();
        try reset.sendText("reset");
        try std.testing.expectError(error.ConnectionClosed, reset.recvInto(&small));
    }
    const messages = [_]Client.WebSocket.View{
        .{ .data = "one", .is_binary = true },
        .{ .data = "", .is_binary = true },
        .{ .data = "three", .is_binary = true },
    };
    try first.sendBatch(&messages);
    for (messages) |msg| {
        const got = try first.recvInto(&small);
        try expect(got.is_binary and std.mem.eql(u8, got.data, msg.data));
    }
    const size = (1200 << 10) + 13;
    const payload = try a.alloc(u8, size);
    defer a.free(payload);
    for (payload, 0..) |*v, i| v.* = @truncate(i);
    if (!h3) {
        opts.url = try std.fmt.bufPrint(&url, "{s}/stall-writes", .{target});
        const stalled = try client.webSocket(opts);
        defer stalled.destroy();
        var blocked = try stalled.sendAsync(.{ .data = payload, .is_binary = true });
        {
            errdefer {
                stalled.signalClose();
                blocked.await(io) catch {};
            }
            try io.sleep(.fromMilliseconds(25), .awake);
            const ok = try p.get("/active");
            defer ok.deinit(a);
            try expect(std.mem.eql(u8, ok.body, "ok"));
        }
        stalled.signalClose();
        if (blocked.await(io)) |_| return error.ExpectedBlockedSend else |err| try expect(err == error.ConnectionClosed or err == error.WriteFailed);
    }
    var write = try first.sendAsync(.{ .data = payload, .is_binary = true });
    try write.await(io);
    // Delay consumption long enough to hit per-stream flow control.
    try io.sleep(.fromMilliseconds(25), .awake);
    const reply = try p.get("/ok");
    defer reply.deinit(a);
    try expect(reply.protocol == version and std.mem.eql(u8, reply.body, "ok"));
    const echoed = try first.recvAlloc(a, size);
    defer echoed.deinit(a);
    try expect(echoed.is_binary and std.mem.eql(u8, echoed.data, payload));
    try first.sendClose(1000, "done");
    try std.testing.expectError(error.ConnectionClosed, first.recvInto(&small));
    try expect(first.closeCode() == 1000);
    const final = try p.get("/after");
    defer final.deinit(a);
    try expect(std.mem.eql(u8, final.body, "ok") and client.stats().opened == 1);
    std.debug.print("{s} passed. Extended CONNECT, flow control, ping, close, cancellation and HTTP over one connection\n", .{mode});
}

fn quicEcho(io: Io, conn: *Client.Quic, stream: u64, expected_id: u64, message: Str) !void {
    try expect(try conn.write(stream, message, true) == message.len);
    var recv: [128]u8 = undefined;
    const since = Io.Clock.awake.now(io);
    var offset: usize = 0;
    echo: while (since.untilNow(io, .awake).toMilliseconds() < 3000) {
        _ = try conn.step(100);
        while (conn.poll()) |event| switch (event) {
            .stream_readable => |id| {
                if (id != expected_id) continue;
                const data = try conn.read(id, recv[offset..]);
                offset += data.len;
                if (data.fin) break :echo;
            },
            .closed, .overflowed => return error.UnexpectedClose,
            else => {},
        };
    } else return error.Timeout;
    try expect(std.mem.eql(u8, recv[0..offset], message));
}

fn rawQuic(client: *Client, port: u16) !void {
    const io = client.io;
    var opts: Client.Quic.Options = .{
        .host = "http-test.invalid",
        .address = try Io.net.IpAddress.parse("127.0.0.1", port),
        .port = port,
        .alpn = "echo-test",
        .handshake_ms = 3000,
    };
    var opening = try Client.Quic.connectAsync(client, opts);
    const conn = try opening.await(io);
    defer conn.destroy(0);
    const large = try client.allocator.alloc(u8, 288 * 1024 + 7);
    defer client.allocator.free(large);
    for (large, 0..) |*b, i| b.* = @truncate(i *% 37 +% (i >> 8));
    const first = try conn.openStream(.bidirectional);
    const second = try conn.openStream(.bidirectional);
    const reset_by_peer = try conn.openStream(.bidirectional);
    const uni = try conn.openStream(.unidirectional);
    try expect(first == 0 and second == 4 and reset_by_peer == 8 and uni == 2);
    try expect(conn.writable(first).? > 0);
    var sent = try conn.write(first, large, true);
    try expect(sent < large.len);
    try expect(try conn.write(second, "two", true) == 3);
    try expect(try conn.write(uni, "one-way", true) == 7);
    var recv: [32]u8 = undefined;
    try std.testing.expectError(error.StreamClosed, conn.read(uni, &recv));
    try std.testing.expectError(error.StreamState, conn.stopSending(uni, 1));
    try expect(try conn.write(reset_by_peer, "reset", true) == 5);
    try std.testing.expectError(error.StreamClosed, conn.write(second, "again", true));
    try std.testing.expectError(error.StreamClosed, conn.write(1024, "invalid", false));
    try conn.flush();

    const expected = [_]Str{ large, "server", "", "one-way", "two", "", "", "" };
    var counts: [expected.len]usize = @splat(0);
    var done: [expected.len]bool = @splat(false);
    var reset = false;
    const start = Io.Clock.awake.now(io);
    var async_step = true;
    while (!done[0] or !done[1] or !done[3] or !done[4] or !done[7] or !reset) {
        if (start.untilNow(io, .awake).toMilliseconds() > 6000) return error.Timeout;
        while (conn.poll()) |event| switch (event) {
            .stream_readable => |id| {
                try expect(id < expected.len);
                if (done[id]) continue;
                var bytes: [997]u8 = undefined;
                while (true) {
                    const r = try conn.read(id, &bytes);
                    const offset = counts[id];
                    try expect(offset + r.len <= expected[id].len);
                    try expect(std.mem.eql(u8, expected[id][offset..][0..r.len], bytes[0..r.len]));
                    counts[id] += r.len;
                    if (r.fin) {
                        try expect(counts[id] == expected[id].len);
                        done[id] = true;
                        if (id == 1) try expect(try conn.write(id, "client", true) == 6);
                        break;
                    }
                    if (r.len == 0) break;
                }
            },
            .stream_reset => |r| {
                try expect(r.stream == 8 and r.code == 17);
                reset = true;
            },
            .closed, .overflowed => return error.UnexpectedClose,
            else => {},
        };
        if (sent < large.len) sent += try conn.write(first, large[sent..], true);
        if (async_step) {
            var progress = try conn.stepAsync(100);
            _ = try progress.await(io);
            async_step = false;
        } else _ = try conn.step(30);
    }

    const canceled = try conn.openStream(.bidirectional);
    try expect(try conn.write(canceled, "partial", false) == 7);
    try conn.stopSending(canceled, 18);
    try conn.reset(canceled, 19);
    try conn.flush();
    // A nonblocking poll and a canceled future leave the socket owned by
    // this caller. Allow an actual incoming packet to win the cancellation.
    _ = try conn.step(0);
    var waiting = try conn.stepAsync(5000);
    _ = waiting.cancel(io) catch |err| switch (err) {
        error.Canceled => false,
        else => return err,
    };
    const resumed = try conn.openStream(.bidirectional);
    try expect(resumed == 16);
    try quicEcho(io, conn, resumed, resumed, "same-connection");

    // Keep both directions open across multiple turns of the fixed table.
    // A fresh peer-initiated return stream also consumes real stream credit.
    const held_bidi = try conn.openStream(.bidirectional);
    const held_uni = try conn.openStream(.unidirectional);
    var reply_id: u64 = 11;
    for (0..96) |i| {
        const payload = [_]u8{@intCast(i)};
        const bi = try conn.openStream(.bidirectional);
        try quicEcho(io, conn, bi, bi, &payload);
        const one_way = try conn.openStream(.unidirectional);
        try quicEcho(io, conn, one_way, reply_id, &payload);
        reply_id += 4;
    }
    try quicEcho(io, conn, held_bidi, held_bidi, "last");
    try quicEcho(io, conn, held_uni, reply_id, "end");

    opts.alpn = "unrelated";
    if (client.quic(opts)) |other| {
        other.destroy(0);
        return error.UnexpectedAlpn;
    } else |err| if (err == error.Timeout) return err;
    std.debug.print("QUIC stream exchange passed. Echoed {d} bytes over one connection\n", .{sent});
}

fn blockedUpload(p: Peer, cancel: bool) !void {
    const io = p.client.io;
    const data = try p.a.alloc(u8, 16 << 20);
    var owned = true;
    defer if (owned) p.a.free(data);
    @memset(data, 'u');
    const setup = try p.get("/hold-reads");
    defer setup.deinit(p.a);
    try expect(std.mem.eql(u8, setup.body, "ready"));
    const count = p.client.stats().opened;
    var one: [256]u8 = undefined;
    var two: [256]u8 = undefined;
    var request = try p.request(&one, "/blocked-upload");
    request.body = data;
    request.method = .POST;
    request.timeout_ms = if (cancel) null else 150;
    const begin = Io.Clock.awake.now(io);
    var slow = try p.client.start(p.a, request);
    errdefer if (slow.pending != null) {
        if (slow.cancel(io)) |r| r.deinit(p.a) else |_| {}
    };
    var sibling = try p.client.start(p.a, try p.request(&two, "/echo"));
    defer if (sibling.pending != null) {
        if (sibling.cancel(io)) |r| r.deinit(p.a) else |_| {}
    };
    if (cancel) {
        try io.sleep(.fromMilliseconds(80), .awake);
        try std.testing.expectError(error.Canceled, slow.cancel(io));
    } else try std.testing.expectError(error.Timeout, slow.await(io));
    const ms = begin.untilNow(io, .awake).toMilliseconds();
    // The writer can still be blocked. Joining the future must have
    // released the caller's body without waiting for the socket.
    p.a.free(data);
    owned = false;
    std.debug.print("  upload {s} after {d} ms with a blocked socket\n", .{ if (cancel) "canceled" else "expired", ms });
    const ok = try sibling.await(io);
    defer ok.deinit(p.a);
    try expect(std.mem.eql(u8, ok.body, "ok") and p.client.stats().opened == count);
    try expect(ms < 600);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const mode = args[1];
    const port = try std.fmt.parseInt(u16, args[2], 10);
    const a = init.gpa;
    const io = init.io;
    var client = Client.init(a, io, .{ .max_in_flight = 128 });
    defer client.deinit();
    try trust(&client);
    if (std.mem.eql(u8, mode, "quic")) return rawQuic(&client, port);
    if (std.mem.startsWith(u8, mode, "ws-")) return extendedSockets(&client, mode, port);
    if (try proxies(&client, mode, port)) return;
    if (std.mem.eql(u8, mode, "ws") or std.mem.eql(u8, mode, "wss")) return webSockets(&client, mode, port);
    const clear = std.mem.eql(u8, mode, "h2c");
    const fallback = std.mem.eql(u8, mode, "http1");
    const loss = std.mem.eql(u8, mode, "loss") or std.mem.eql(u8, mode, "mtu");
    const delayed = std.mem.eql(u8, mode, "delayed");
    const h3 = std.mem.eql(u8, mode, "http3") or loss or delayed;
    const expected: Client.Protocol = if (h3) .http3 else if (fallback) .http1 else .http2;
    const peer: Peer = .{ .client = &client, .a = a, .port = port, .protocol = if (clear or h3) expected else .auto, .tls = !clear };
    if (fallback or loss or delayed) {
        const res = try peer.get("/echo");
        defer res.deinit(a);
        try expect(res.protocol == expected and std.mem.eql(u8, res.body, "ok"));
        if (loss) try recoverStreams(peer);
        if (std.mem.eql(u8, mode, "loss")) try earlyReply(peer);
        if (delayed) try replyWindows(peer);
        if (fallback) {
            try transfers(peer, expected);
            var forced = peer;
            forced.protocol = .http2;
            try std.testing.expectError(error.TlsIllegalParameter, forced.get("/echo"));
        }
    } else {
        try concurrent(peer, expected, 12, "");
        try sharedReads(peer, expected);
        try standaloneSubmit(peer);
        if (h3) {
            var unbatched = Client.init(a, io, .{ .coalesce_us = 0 });
            defer unbatched.deinit();
            try trust(&unbatched);
            var other = peer;
            other.client = &unbatched;
            const warm = try other.get("/echo");
            defer warm.deinit(a);
            try standaloneSubmit(other);
            try concurrent(other, expected, 8, "");
        }
        try asyncHeads(peer);
        try transfers(peer, expected);
        // Verify the initial response frame limit in transfers before
        // a large upload advertises the smaller steady-state size.
        try streamingUpload(peer, expected);
        // The peer withholds all replies until the last upload ends.
        // Fair scheduling must never require a sibling's reply to advance.
        const upload: [4096]u8 = @splat('u');
        if (h3) try concurrent(peer, expected, 24, &upload) else try concurrent(peer, expected, 32, &upload);
        try batches(peer, expected);
        if (h3) try replyWindows(peer);
        try saturation(peer, expected);
        if (clear or std.mem.eql(u8, mode, "http2")) {
            try blockedUpload(peer, false);
            try blockedUpload(peer, true);
        }
        if (peer.tls) {
            try negative(io, a, peer, false);
            try negative(io, a, peer, true);
        }
    }
    if (peer.tls and !loss and !delayed) try ipOrigins(peer);
    std.debug.print("{s} passed. Connections {d}, reused {d}\n", .{ mode, client.stats().opened, client.stats().reused });
}
