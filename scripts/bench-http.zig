//! Staged by bench-http.py with the baseline and candidate in a single binary.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Client = @import("shared").HttpClient;
const transport = @import("bot/llm/transport.zig");
const baseline = @import("bot/llm/baseline.zig");
const Stream = @import("bot/llm/decoder.zig").Stream;
const before = @import("before.zig");
const after = @import("after.zig");
const platform = @import("net/http.zig");
const allocator = std.heap.smp_allocator;
const json = "{\"result\":\"ok\"}";
const events = "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n" ++
    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
const Scenario = enum { bot_post, bot_sse, opencode, platform_post, async_post };
const states = [_]bool{ false, true };
const samples = if (https) 128 else 256;
const rounds = 7;

const https = @hasDecl(baseline, "fixture_ca");
var system_roots = true;

/// Reproduce the std.http.Client root-store load for HTTPS and add the same
/// ephemeral test CA to both clients, without changing the machine trust store.
pub fn benchmarkTrust(bundle: *std.crypto.Certificate.Bundle, a: std.mem.Allocator, io: Io) !Io.Timestamp {
    const now = Io.Clock.real.now(io);
    if (system_roots) try bundle.rescan(a, io, now);
    const offset: u32 = @intCast(bundle.bytes.items.len);
    try bundle.bytes.appendSlice(a, @embedFile("fixture.der"));
    try bundle.parseCert(a, offset, now.toSeconds());
    return now;
}

const Server = struct {
    io: Io,
    listener: Io.net.Server,
    accepted: std.atomic.Value(u32) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),

    fn run(self: *Server) !void {
        var workers: Io.Group = .init;
        defer workers.cancel(self.io);
        while (true) {
            const socket = try self.listener.accept(self.io);
            if (self.stopping.load(.acquire)) {
                socket.close(self.io);
                return;
            }
            _ = self.accepted.fetchAdd(1, .monotonic);
            try workers.concurrent(self.io, serve, .{ self.io, socket });
        }
    }

    fn serve(io: Io, socket: Io.net.Stream) Io.Cancelable!void {
        defer socket.close(io);
        var rx: [8192]u8 = undefined;
        var tx: [2048]u8 = undefined;
        var input = socket.reader(io, &rx);
        var output = socket.writer(io, &tx);
        var http = std.http.Server.init(&input.interface, &output.interface);
        while (true) {
            var request = http.receiveHead() catch return;
            const sse = std.mem.eql(u8, request.head.target, "/sse");
            const keep = request.head.keep_alive;
            const body = request.readerExpectContinue(&.{}) catch return;
            const n = body.discardRemaining() catch return;
            if (n != 2) return;
            const w = &output.interface;
            w.writeAll("HTTP/1.1 200 OK\r\n") catch return;
            if (!keep) w.writeAll("Connection: close\r\n") catch return;
            if (sse) {
                w.writeAll("Content-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n") catch return;
                for ([_]Str{ events[0..19], events[19..] }) |chunk|
                    w.print("{x}\r\n{s}\r\n", .{ chunk.len, chunk }) catch return;
                w.writeAll("0\r\n\r\n") catch return;
            } else {
                w.print("Content-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ json.len, json }) catch return;
            }
            w.flush() catch return;
            if (!keep) return;
        }
    }
};

const Batch = struct {
    client: *Client,
    url: Str,
    port: u16,
    scenario: Scenario,
    candidate: bool,
    start_gate: Io.Event = .unset,
    times: [samples]u64 = undefined,

    fn one(b: *Batch) !void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const io = b.client.io;
        switch (b.scenario) {
            .bot_post, .bot_sse => {
                var stream = Stream.init(a, .completions, false, null);
                defer stream.deinit();
                var cancel: std.atomic.Value(bool) = .init(false);
                const headers: []const std.http.Header = &.{.{ .name = "Content-Type", .value = "application/json" }};
                if (b.candidate) {
                    if (https) {
                        try b.client.ca_lock.lock(io);
                        defer b.client.ca_lock.unlock(io);
                        if (!b.client.ca_ready) {
                            _ = try benchmarkTrust(&b.client.ca_bundle, b.client.allocator, io);
                            b.client.ca_ready = true;
                        }
                    }
                    const r = try transport.postStream(b.client, a, b.url, headers, "{}", &cancel, 3000, &stream);
                    try check(r.status, r.body, r.sse, &stream);
                } else {
                    const r = try baseline.postStream(a, b.url, headers, "{}", &cancel, 3000, &stream);
                    try check(r.status, r.body, r.sse, &stream);
                }
            },
            .opencode => {
                const basic = "YmVuY2g6YmVuY2g=";
                if (b.candidate) {
                    const r = try after.opencodeHttpReq(a, b.client, b.port, .POST, "/json", basic, "{}");
                    try check(r.status, r.body, false, null);
                } else {
                    const r = try before.opencodeHttpReq(a, io, b.port, "POST", "/json", basic, "{}");
                    try check(r.status, r.body, false, null);
                }
            },
            .platform_post, .async_post => {
                if (b.candidate) {
                    const opts: Client.Request = .{ .method = .POST, .body = "{}", .url = b.url, .timeout_ms = 3000 };
                    const r = if (b.scenario == .async_post) blk: {
                        var future = try b.client.start(a, opts);
                        break :blk try future.await(io);
                    } else try b.client.fetch(a, opts);
                    try check(r.status, r.body, false, null);
                } else {
                    const opts: platform.RequestOptions = .{ .method = "POST", .url = b.url, .body = "{}", .direct = true, .timeout_ms = 3000 };
                    const r = if (b.scenario == .async_post) blk: {
                        var future = try io.concurrent(platform.fetch, .{ a, opts });
                        break :blk try future.await(io);
                    } else try platform.fetch(a, opts);
                    try check(r.status, r.body, false, null);
                }
            },
        }
    }

    fn check(status: u16, body: Str, sse: bool, stream: ?*Stream) !void {
        if (status != 200) return error.BadStatus;
        if (sse) {
            if (!std.mem.eql(u8, (try stream.?.finish()).text, "hi")) return error.BadStream;
        } else if (!std.mem.eql(u8, body, json)) return error.BadBody;
    }

    fn worker(b: *Batch, times: []u64) anyerror!void {
        const io = b.client.io;
        try b.start_gate.wait(io);
        for (times) |*time| {
            const begin = Io.Clock.awake.now(io);
            try b.one();
            time.* = @intCast(begin.untilNow(io, .awake).nanoseconds);
        }
    }

    fn measure(b: *Batch, server: ?*Server, width: usize, round: usize) !void {
        const io = b.client.io;
        const n = samples / width;
        var jobs: [8]Io.Future(anyerror!void) = undefined;
        var launched: usize = 0;
        defer for (jobs[0..launched]) |*job| job.cancel(io) catch {};
        for (jobs[0..width], 0..) |*job, i| {
            job.* = try io.concurrent(worker, .{ b, b.times[i * n ..][0..n] });
            launched += 1;
        }
        const first = if (server) |s| s.accepted.load(.monotonic) else 0;
        const start = Io.Clock.awake.now(io);
        b.start_gate.set(io);
        for (jobs[0..width]) |*job| try job.await(io);
        const elapsed = start.untilNow(io, .awake).nanoseconds;
        const sockets = if (server) |s| s.accepted.load(.monotonic) - first else 0;
        std.mem.sort(u64, &b.times, {}, std.sort.asc(u64));
        std.debug.print("sample,{s},{d},{s},{d},{d},{d},{d},{d}\n", .{
            @tagName(b.scenario), width,                                  if (b.candidate) "new" else "old",               round,
            b.times[samples / 2], b.times[(samples * 95 + 99) / 100 - 1], @divTrunc(samples * std.time.ns_per_s, elapsed), sockets,
        });
    }
};

fn measureHttps(init: std.process.Init, io: Io) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const width = try std.fmt.parseInt(usize, args[2], 10);
    if (width != 1 and width != 8) return error.InvalidWidth;
    const round = try std.fmt.parseInt(usize, args[4], 10);
    system_roots = std.mem.eql(u8, args[5], "system");
    var client = Client.init(allocator, io, .{});
    defer client.deinit();
    var batch = Batch{
        .client = &client,
        .url = args[1],
        .port = 0,
        .scenario = .bot_post,
        .candidate = std.mem.eql(u8, args[3], "new"),
    };
    try batch.measure(null, width, round);
}

pub fn main(init: std.process.Init) !void {
    const io = @import("workspace/workspace.zig").sharedProcIo();
    if (https) return measureHttps(init, io);
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    for (0..rounds + 1) |round| {
        for (std.enums.values(Scenario)) |scenario| {
            for ([_]usize{ 1, 8 }) |width| {
                // Fresh port for every pair. The platform pool cannot reuse
                // sockets from earlier rounds across these measurements.
                var server: Server = .{ .io = io, .listener = try addr.listen(io, .{}) };
                defer server.listener.deinit(io);
                const endpoint = server.listener.socket.address;
                var accept = try io.concurrent(Server.run, .{&server});
                defer {
                    server.stopping.store(true, .release);
                    if (endpoint.connect(io, .{ .mode = .stream })) |wake| wake.close(io) else |_| {}
                    accept.await(io) catch {};
                }
                var buf: [128]u8 = undefined;
                const url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/{s}", .{ endpoint.getPort(), if (scenario == .bot_sse) "sse" else "json" });
                for (states) |odd| {
                    var client = Client.init(allocator, io, .{});
                    defer client.deinit();
                    var batch: Batch = .{
                        .client = &client,
                        .port = endpoint.getPort(),
                        .url = url,
                        .scenario = scenario,
                        .candidate = odd != (round % 2 == 1),
                    };
                    try batch.measure(&server, width, round);
                }
            }
        }
    }
}
