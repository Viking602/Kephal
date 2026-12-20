//! Benchmark-only libcurl ABI. The production build never imports this file.
//! See bench-protocols.py. Both clients use pinned loopback DNS, a private
//! root, one warm connection and the same number of simultaneous requests.
const std = @import("std");
const Client = @import("shared").HttpClient;
const Io = std.Io;
const Str = []const u8;
const a = std.heap.c_allocator;
const max = 32;
const QuicBench = @import("bench-quic.zig");
const Protocol = enum { http1, http2, http3, ws, wss, quic };
const Socket = if (@import("builtin").os.tag == .windows) usize else c_int;

const Handle = opaque {};
const Multi = opaque {};
const List = opaque {};
const Info = extern struct { msg: c_int, handle: *Handle, data: extern union { ptr: ?*anyopaque, result: c_int } };
const Wait = extern struct { fd: Socket, events: c_short, revents: c_short = 0 };
const Frame = extern struct { age: c_int, flags: c_int, offset: i64, remaining: i64, len: usize };
extern "c" fn curl_global_init(c_long) c_int;
extern "c" fn curl_global_cleanup() void;
extern "c" fn curl_easy_init() ?*Handle;
extern "c" fn curl_easy_cleanup(*Handle) void;
extern "c" fn curl_easy_setopt(*Handle, c_int, ...) c_int;
extern "c" fn curl_easy_getinfo(*Handle, c_int, ...) c_int;
extern "c" fn curl_easy_perform(*Handle) c_int;
extern "c" fn curl_easy_strerror(c_int) [*:0]const u8;
extern "c" fn curl_slist_append(?*List, [*:0]const u8) ?*List;
extern "c" fn curl_slist_free_all(?*List) void;
extern "c" fn curl_multi_init() ?*Multi;
extern "c" fn curl_multi_setopt(*Multi, c_int, ...) c_int;
extern "c" fn curl_multi_add_handle(*Multi, *Handle) c_int;
extern "c" fn curl_multi_remove_handle(*Multi, *Handle) c_int;
extern "c" fn curl_multi_perform(*Multi, *c_int) c_int;
extern "c" fn curl_multi_poll(*Multi, ?*Wait, c_uint, c_int, ?*c_int) c_int;
extern "c" fn curl_multi_info_read(*Multi, *c_int) ?*Info;
extern "c" fn curl_multi_cleanup(*Multi) c_int;
extern "c" fn curl_ws_send(*Handle, [*]const u8, usize, *usize, i64, c_uint) c_int;
extern "c" fn curl_ws_recv(*Handle, [*]u8, usize, *usize, *?*const Frame) c_int;

fn check(code: c_int) !void {
    if (code == 0) return;
    std.debug.print("libcurl {d} {s}\n", .{ code, curl_easy_strerror(code) });
    return error.CurlFailed;
}

// Share one full byte comparison across all peers. Calling memcmp here
// lowers to a byte loop in Zig compiler_rt on some ReleaseFast targets.
noinline fn payloadEqual(actual: Str, expected: Str) bool {
    if (actual.len != expected.len) return false;
    const V = @Vector(32, u8);
    var diff: V = @splat(0);
    var offset: usize = 0;
    while (actual.len - offset >= 32) : (offset += 32) {
        const left: V = actual[offset..][0..32].*;
        const right: V = expected[offset..][0..32].*;
        diff |= left ^ right;
    }
    return @reduce(.Or, diff) == 0 and std.mem.eql(u8, actual[offset..], expected[offset..]);
}

fn checkPayloadComparison() !void {
    const reference: [97]u8 = @splat(0x71);
    var input = reference;
    if (!payloadEqual(&input, &reference) or payloadEqual(&input, reference[1..]))
        return error.InvalidComparison;
    // Exercise all vector lanes, the last partial vector and unaligned input.
    for (1..reference.len) |i| {
        input[i] ^= 1;
        if (payloadEqual(&input, &reference) or payloadEqual(input[1..], reference[1..]))
            return error.InvalidComparison;
        input[i] ^= 1;
    }
}

const Sample = struct {
    io: Io,
    // Final HTTP headers, a complete WebSocket message, or a QUIC stream FIN.
    arrival: Io.Timestamp = .zero,
    started: Io.Timestamp = .zero,
    body: []u8,
    len: usize = 0,
    fn acceptHead(_: *anyopaque, head: Client.Head) !Client.BodyMode {
        if (head.status != .ok) return error.UnexpectedStatus;
        return .buffer;
    }

    fn onBody(ptr: [*]u8, size: usize, count: usize, ctx: *Sample) callconv(.c) usize {
        const n = size * count;
        if (n > ctx.body.len - ctx.len) return 0;
        @memcpy(ctx.body[ctx.len..][0..n], ptr[0..n]);
        ctx.len += n;
        return n;
    }
    fn onHeader(ptr: [*]u8, size: usize, count: usize, ctx: *Sample) callconv(.c) usize {
        const n = size * count;
        if (std.mem.eql(u8, ptr[0..n], "\r\n")) ctx.arrival = Io.Clock.awake.now(ctx.io);
        return n;
    }
};

const Native = struct {
    multi: *Multi,
    resolve: *List,
    headers: *List,
    handles: [max]*Handle = undefined,
    count: usize = 0,
    connections: usize = 0,
    fd: Socket = undefined,

    fn init(b: *Bench, url: [:0]const u8, port: u16) !Native {
        var buf: [128]u8 = undefined;
        const host = try std.mem.printSentinel(&buf, "http-test.invalid:{d}:127.0.0.1", .{port}, 0);
        var n = Native{
            .multi = curl_multi_init() orelse return error.OutOfMemory,
            .resolve = curl_slist_append(null, host) orelse return error.OutOfMemory,
            .headers = curl_slist_append(null, "Accept-Encoding: identity") orelse return error.OutOfMemory,
        };
        errdefer n.deinit();
        try check(curl_multi_setopt(n.multi, 3, @as(c_long, 2))); // multiplex
        try check(curl_multi_setopt(n.multi, 7, @as(c_long, 1))); // max connections per origin
        for (0..if (b.webSocket()) @as(usize, 1) else b.width) |i| {
            const h = curl_easy_init() orelse return error.OutOfMemory;
            n.handles[i] = h;
            n.count += 1;
            try check(curl_easy_setopt(h, 10002, url.ptr)); // URL
            try check(curl_easy_setopt(h, 10004, @as([*:0]const u8, ""))); // bypass environment proxies
            try check(curl_easy_setopt(h, 10065, @as([*:0]const u8, "ca.pem")));
            try check(curl_easy_setopt(h, 10203, n.resolve));
            try check(curl_easy_setopt(h, 10023, n.headers));
            if (b.webSocket()) {
                try check(curl_easy_setopt(h, 141, @as(c_long, 2))); // CONNECT_ONLY, upgraded WebSocket
                try check(curl_easy_perform(h));
                try check(curl_easy_getinfo(h, 0x500000 + 44, &n.fd)); // ACTIVESOCKET
                n.connections = 1;
                continue;
            }
            try check(curl_easy_setopt(h, 84, @as(c_long, if (b.protocol == .http1) 2 else if (b.protocol == .http2) 5 else 31))); // strict HTTP/1.1, h2 or h3
            try check(curl_easy_setopt(h, 237, @as(c_long, 1))); // PIPEWAIT
            if (b.requests[i].timeout_ms) |ms|
                try check(curl_easy_setopt(h, 155, @as(c_long, @intCast(ms)))); // TIMEOUT_MS
            if (b.requests[i].method == .POST) {
                try check(curl_easy_setopt(h, 60, @as(c_long, @intCast(b.expected.len)))); // POSTFIELDSIZE
                try check(curl_easy_setopt(h, 10015, b.expected.ptr)); // POSTFIELDS, borrowed
            }
            try check(curl_easy_setopt(h, 10001, &b.samples[i]));
            try check(curl_easy_setopt(h, 20011, &Sample.onBody));
            try check(curl_easy_setopt(h, 10029, &b.samples[i]));
            try check(curl_easy_setopt(h, 20079, &Sample.onHeader));
        }
        return n;
    }

    fn deinit(n: *Native) void {
        _ = curl_multi_cleanup(n.multi);
        for (n.handles[0..n.count]) |h| curl_easy_cleanup(h);
        curl_slist_free_all(n.resolve);
        curl_slist_free_all(n.headers);
    }

    fn poll(n: *Native, events: c_short) !void {
        var wait: Wait = .{ .fd = n.fd, .events = events };
        var ready: c_int = 0;
        try check(curl_multi_poll(n.multi, &wait, 1, 4000, &ready));
        if (ready < 1) return error.Timeout;
    }

    fn socket(n: *Native, expected: Str, samples: []Sample) !void {
        for (samples) |_| try n.sendMessage(expected);
        for (samples) |*sample| {
            try n.readMessage(expected, samples[0].body);
            sample.arrival = Io.Clock.awake.now(sample.io);
        }
    }

    fn sendMessage(n: *Native, expected: Str) !void {
        const h = n.handles[0];
        var remaining = expected;
        while (remaining.len != 0) {
            var sent: usize = 0;
            const rc = curl_ws_send(h, remaining.ptr, remaining.len, &sent, 0, 2);
            if (rc == 81) {
                try n.poll(4);
                continue;
            }
            try check(rc);
            if (sent > remaining.len) return error.InvalidResponse;
            if (sent == 0) try n.poll(4);
            remaining = remaining[sent..];
        }
    }

    fn readMessage(n: *Native, expected: Str, bytes: []u8) !void {
        const h = n.handles[0];
        var offset: usize = 0;
        var meta: ?*const Frame = null;
        while (true) {
            var received: usize = 0;
            const rc = curl_ws_recv(h, bytes[offset..].ptr, bytes.len - offset, &received, &meta);
            if (rc == 81) {
                try n.poll(1);
                continue;
            }
            try check(rc);
            offset += received;
            if (meta == null) return error.InvalidResponse;
            if (meta.?.remaining == 0) break;
            if (offset == bytes.len) return error.InvalidResponse;
        }
        if (meta.?.flags & 2 == 0 or !payloadEqual(bytes[0..offset], expected)) return error.InvalidResponse;
    }

    fn complete(n: *Native, b: *Bench, msg: *Info) !void {
        try check(msg.data.result);
        const h = msg.handle;
        var status: c_long = 0;
        var version: c_long = 0;
        var connected: c_long = 0;
        try check(curl_easy_getinfo(h, 0x200000 + 2, &status));
        try check(curl_easy_getinfo(h, 0x200000 + 46, &version));
        try check(curl_easy_getinfo(h, 0x200000 + 26, &connected));
        n.connections += @intCast(connected);
        if (status != 200 or version != @as(c_long, if (b.protocol == .http1) 2 else if (b.protocol == .http2) 3 else 30)) return error.ProtocolMismatch;
        try check(curl_multi_remove_handle(n.multi, h));
    }

    fn http(n: *Native, b: *Bench) !void {
        for (n.handles[0..b.width], 0..) |h, i| {
            b.samples[i].len = 0;
            try check(curl_multi_add_handle(n.multi, h));
        }
        var running: c_int = 0;
        while (true) {
            try check(curl_multi_perform(n.multi, &running));
            if (running == 0) break;
            try check(curl_multi_poll(n.multi, null, 0, 1000, null));
        }
        var remaining: c_int = 0;
        var completed: usize = 0;
        while (curl_multi_info_read(n.multi, &remaining)) |msg| {
            if (msg.msg != 1) continue;
            try n.complete(b, msg);
            completed += 1;
        }
        if (completed != b.width) return error.MissingResponse;
        for (b.samples[0..b.width]) |*sample| {
            if (!payloadEqual(sample.body[0..sample.len], b.expected)) return error.InvalidResponse;
        }
    }
};

const Bench = struct {
    io: Io,
    client: *Client,
    protocol: Protocol,
    width: usize,
    size: Str,
    dispatch: Str,
    expected: Str,
    samples: [max]Sample = undefined,
    requests: [max]Client.Request = undefined,
    ws: ?*Client.WebSocket = null,
    native: Native = undefined,
    quic: ?QuicBench = null,
    arrivals: []u64,
    batches: []u64,

    fn webSocket(b: *Bench) bool {
        return b.protocol == .ws or b.protocol == .wss;
    }

    fn verify(b: *Bench, reply: Client.Response) !void {
        defer reply.deinit(a);
        if (reply.status != 200 or reply.protocol != b.requests[0].protocol) return error.ProtocolMismatch;
        if (!payloadEqual(reply.body, b.expected)) return error.InvalidResponse;
    }

    // A rolling window refills each completed slot immediately. The two
    // clients share timestamps, verification and the same submission policy.
    // Here batches holds individual send-to-verification times.
    fn window(b: *Bench, comptime zig: bool) !void {
        var q = b.client.completions();
        defer q.deinit();
        const native = &b.native;
        var submitted: usize = 0;
        for (0..b.width) |slot| {
            try b.submitSlot(zig, &q, slot);
            submitted += 1;
        }
        var finished: usize = 0;
        while (finished < b.arrivals.len) {
            if (zig) {
                const item = try q.next() orelse return error.MissingResponse;
                try b.verify(try item.response);
                try b.recordSlot(item.tag, finished);
                finished += 1;
                if (submitted < b.arrivals.len) {
                    try b.submitSlot(true, &q, item.tag);
                    submitted += 1;
                }
            } else {
                var running: c_int = 0;
                try check(curl_multi_perform(native.multi, &running));
                var added = false;
                var remaining: c_int = 0;
                while (curl_multi_info_read(native.multi, &remaining)) |msg| {
                    if (msg.msg != 1) continue;
                    const h = msg.handle;
                    try native.complete(b, msg);
                    const slot = std.mem.indexOfScalar(*Handle, native.handles[0..b.width], h) orelse return error.InvalidResponse;
                    const sample = &b.samples[slot];
                    if (!payloadEqual(sample.body[0..sample.len], b.expected)) return error.InvalidResponse;
                    try b.recordSlot(slot, finished);
                    finished += 1;
                    if (submitted < b.arrivals.len) {
                        try b.submitSlot(false, &q, slot);
                        submitted += 1;
                        added = true;
                    }
                }
                if (added or finished == b.arrivals.len) continue;
                if (running == 0) return error.MissingResponse;
                try check(curl_multi_poll(native.multi, null, 0, 1000, null));
            }
        }
    }

    fn submitSlot(b: *Bench, comptime zig: bool, q: *Client.CompletionQueue, slot: usize) !void {
        const sample = &b.samples[slot];
        sample.len = 0;
        sample.arrival = .zero;
        sample.started = Io.Clock.awake.now(b.io);
        if (zig) {
            try q.submit(a, b.requests[slot], slot);
        } else {
            try check(curl_multi_add_handle(b.native.multi, b.native.handles[slot]));
        }
    }

    fn recordSlot(b: *Bench, slot: usize, finished: usize) !void {
        const end = Io.Clock.awake.now(b.io);
        const sample = &b.samples[slot];
        if (!sample.arrival.compare(.gte, sample.started) or !sample.arrival.compare(.lte, end)) return error.InvalidArrivalTime;
        b.arrivals[finished] = @intCast(sample.started.durationTo(sample.arrival).nanoseconds);
        b.batches[finished] = @intCast(sample.started.durationTo(end).nanoseconds);
    }

    fn candidate(b: *Bench) !void {
        if (b.ws) |ws| {
            if (b.width == 1) {
                try ws.sendBinary(b.expected);
            } else {
                var messages: [max]Client.WebSocket.View = undefined;
                @memset(messages[0..b.width], .{ .is_binary = true, .data = b.expected });
                try ws.sendBatch(messages[0..b.width]);
            }
            for (b.samples[0..b.width]) |*sample| {
                const msg = try ws.recvInto(b.samples[0].body);
                if (!msg.is_binary or !payloadEqual(msg.data, b.expected)) return error.InvalidResponse;
                sample.arrival = Io.Clock.awake.now(sample.io);
            }
            return;
        }
        if (b.width == 1) return b.verify(try b.client.fetch(a, b.requests[0]));
        if (std.mem.eql(u8, b.dispatch, "batch")) {
            var replies: [max]Client.Response = undefined;
            try b.client.fetchBatch(a, b.requests[0..b.width], replies[0..b.width]);
            for (replies[0..b.width]) |r| try b.verify(r);
            return;
        }
        var ops: [max]Client.Future = undefined;
        var started: usize = 0;
        defer for (ops[0..started]) |*op| {
            if (op.pending != null) if (op.cancel(b.io)) |r| r.deinit(a) else |_| {};
        };
        for (b.requests[0..b.width]) |req| {
            ops[started] = try b.client.start(a, req);
            started += 1;
        }
        for (ops[0..started]) |*op| try b.verify(try op.await(b.io));
    }

    fn percentile(times: []const u64, comptime p: u64) u64 {
        return times[(times.len * p + 99) / 100 - 1];
    }

    // On short Windows runs the process CPU timer can return zero. The
    // cycle counter covers all process threads and has much finer resolution.
    fn cycles() !u64 {
        if (@import("builtin").os.tag != .windows) return 0;
        const Win = struct {
            extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
            extern "kernel32" fn QueryProcessCycleTime(*anyopaque, *u64) callconv(.winapi) i32;
        };
        var count: u64 = undefined;
        if (Win.QueryProcessCycleTime(Win.GetCurrentProcess(), &count) == 0) return error.CycleCountFailed;
        return count;
    }

    fn measure(b: *Bench, zig: bool, round: usize) !void {
        const echo = b.webSocket() or b.quic != null;
        const initial_cycles = try cycles();
        const cpu_start = Io.Clock.cpu_process.now(b.io);
        const start = Io.Clock.awake.now(b.io);
        if (std.mem.eql(u8, b.dispatch, "window")) {
            if (zig) try b.window(true) else try b.window(false);
        } else for (b.batches, 0..) |*latency, batch| {
            for (b.samples[0..b.width]) |*sample| sample.arrival = .zero;
            const begin = Io.Clock.awake.now(b.io);
            if (b.quic) |*q| {
                try q.echo(zig, b.expected, b.samples[0..b.width], payloadEqual);
                if (batch + 1 == b.batches.len) try q.settle(zig);
            } else if (zig) try b.candidate() else if (b.webSocket()) try b.native.socket(b.expected, b.samples[0..b.width]) else try b.native.http(b);
            const end = Io.Clock.awake.now(b.io);
            latency.* = @intCast(begin.durationTo(end).nanoseconds);
            for (b.samples[0..b.width], 0..) |*sample, i| {
                if (!sample.arrival.compare(.gte, begin) or !sample.arrival.compare(.lte, end)) return error.InvalidArrivalTime;
                b.arrivals[batch * b.width + i] = @intCast(begin.durationTo(sample.arrival).nanoseconds);
            }
        }
        const elapsed = start.untilNow(b.io, .awake).nanoseconds;
        const cpu_ns = cpu_start.untilNow(b.io, .cpu_process).nanoseconds;
        const cpu_cycles = try cycles() - initial_cycles;
        const connections = if (zig) b.client.stats().opened else if (b.quic != null) 1 else b.native.connections;
        if (connections != 1) {
            std.debug.print("zig={} round={d} opened {d} connections\n", .{ zig, round, connections });
            if (zig) std.debug.print("connection stats {any}\n", .{b.client.stats()});
            return error.ConnectionCount;
        }
        std.mem.sort(u64, b.arrivals, {}, std.sort.asc(u64));
        std.mem.sort(u64, b.batches, {}, std.sort.asc(u64));
        const dispatch = if (echo) "echo" else if (b.requests[0].method == .POST) "post" else if (std.mem.eql(u8, b.dispatch, "window")) "window" else if (b.width == 1) "fetch" else b.dispatch;
        std.debug.print("sample,{s},{s},{d},{s},{s},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d}\n", .{
            @tagName(b.protocol),                                   b.size,                     b.width,                   dispatch,                          if (zig) "zig" else if (b.quic != null) "openssl" else "curl", round,
            @divTrunc(b.arrivals.len * std.time.ns_per_s, elapsed), percentile(b.batches, 50),  percentile(b.batches, 95), percentile(b.arrivals, 50),        percentile(b.arrivals, 95),                                    connections,
            percentile(b.batches, 99),                              percentile(b.arrivals, 99), b.arrivals.len,            @divTrunc(cpu_ns, b.arrivals.len), @divTrunc(cpu_cycles, b.arrivals.len),
        });
    }
};

pub fn main(init: std.process.Init) !void {
    try checkPayloadComparison();
    try check(curl_global_init(3));
    defer curl_global_cleanup();
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 5 and std.mem.eql(u8, args[1], "serve"))
        return QuicBench.serve(init, try std.fmt.parseInt(u16, args[2], 10), args[3], args[4]);
    if (args.len < 8) return error.InvalidArguments;
    const proto = std.meta.stringToEnum(Protocol, args[1]) orelse return error.InvalidProtocol;
    const port = try std.fmt.parseInt(u16, args[2], 10);
    const width = try std.fmt.parseInt(usize, args[3], 10);
    const size = args[4];
    const samples = try std.fmt.parseInt(usize, args[5], 10);
    const rounds = try std.fmt.parseInt(usize, args[6], 10);
    const dispatch = args[7];
    const timeout_ms = if (args.len > 8) try std.fmt.parseInt(u31, args[8], 10) else 0;
    if (width < 1 or width > max or samples == 0 or samples % width != 0) return error.InvalidWidth;
    const post = std.mem.eql(u8, dispatch, "post");
    const rolling = std.mem.eql(u8, dispatch, "window");
    if (rolling and proto != .http2 and proto != .http3) return error.InvalidDispatch;
    const len: usize = if (std.mem.eql(u8, size, "small"))
        2
    else if (std.mem.eql(u8, size, "4k"))
        4 << 10
    else if (std.mem.eql(u8, size, "64k"))
        64 << 10
    else if (post and std.mem.eql(u8, size, "256k"))
        256 << 10
    else if (post and std.mem.eql(u8, size, "1m"))
        1 << 20
    else
        return error.InvalidPayload;
    const expected = try a.alloc(u8, len);
    defer a.free(expected);
    if (post) {
        // A repeated byte cannot catch reordered chunks or a bad wrap.
        // Use printable ASCII so the Caddy response template is lossless.
        var random = std.Random.DefaultPrng.init(437);
        random.random().bytes(expected);
        for (expected) |*byte| byte.* = '0' + (byte.* & 0x3f);
    } else if (len == 2) {
        @memcpy(expected, "ok");
    } else {
        @memset(expected, 'x');
    }
    const scheme = switch (proto) {
        .ws => "ws",
        .wss => "wss",
        else => "https",
    };
    var buf: [256]u8 = undefined;
    if (post and (proto == .ws or proto == .wss or proto == .quic)) return error.InvalidDispatch;
    const url = try std.mem.printSentinel(&buf, "{s}://http-test.invalid:{d}/{s}", .{ scheme, port, if (post) "post" else size }, 0);
    const address = try Io.net.IpAddress.parse("127.0.0.1", port);
    var client = Client.init(a, io, .{});
    defer client.deinit();
    try client.ca_bundle.addCertsFromFilePath(a, io, Io.Clock.real.now(io), Io.Dir.cwd(), "ca.pem");
    client.ca_ready = true;
    var b: Bench = .{
        .io = io,
        .client = &client,
        .protocol = proto,
        .width = width,
        .size = size,
        .dispatch = dispatch,
        .expected = expected,
        .arrivals = try a.alloc(u64, samples),
        .batches = try a.alloc(u64, if (rolling) samples else samples / width),
    };
    defer a.free(b.arrivals);
    defer a.free(b.batches);
    const body_size = @max(4096, expected.len + @as(usize, @intFromBool(proto == .quic)));
    const native_buf = try a.alloc(u8, width * body_size);
    defer a.free(native_buf);
    for (b.requests[0..width], b.samples[0..width], 0..) |*req, *sample, i| {
        sample.* = .{ .io = io, .body = native_buf[i * body_size ..][0..body_size] };
        req.* = .{
            .url = url,
            .protocol = switch (proto) {
                .http1 => .http1,
                .http2 => .http2,
                .http3 => .http3,
                .ws, .wss, .quic => .auto,
            },
            .address = address,
            .headers = &.{.{ .name = "accept", .value = "*/*" }},
            // GET uses the same preallocated per-slot buffers on both sides.
            .response_buffer = sample.body,
            .timeout_ms = if (timeout_ms != 0) timeout_ms else null,
            .headers_at = &sample.arrival,
        };
        if (post) {
            // Include the local header callback and owned body used by the
            // daemon. Caddy must read the whole upload before it can reply.
            req.method = .POST;
            req.body = expected;
            req.headers = &.{
                .{ .name = "accept", .value = "*/*" },
                .{ .name = "content-type", .value = "application/x-www-form-urlencoded" },
            };
            req.response_buffer = null;
            req.receiver = .{ .nonblocking = true, .ctx = sample, .on_head = Sample.acceptHead };
        }
    }
    if (b.webSocket()) b.ws = try client.webSocket(.{ .url = url, .address = address });
    defer if (b.ws) |ws| {
        ws.sendClose(1000, "") catch {};
        ws.destroy();
    };
    if (proto == .quic) {
        if (args.len < 11) return error.MissingOpenSSL;
        b.quic = try QuicBench.init(&client, address, args[9], args[10]);
    } else b.native = try Native.init(&b, url, port);
    defer if (b.quic) |*q| q.deinit() else b.native.deinit();
    for (0..rounds + 1) |round| {
        try b.measure(round % 2 == 0, round);
        try b.measure(round % 2 == 1, round);
    }
}
