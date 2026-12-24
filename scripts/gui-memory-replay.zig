//! Local test peer for a GUI launched with the directory printed by
//! scripts/gui-memory.py fixture live, live-files, live-reply, live-images or live-mixed.
//! Uses the normal transport and frame encoder. No daemon, user profile,
//! runtime or network service is needed.
const std = @import("std");
const shared = @import("shared");
const Conn = shared.transport.Conn;
const Allocator = std.mem.Allocator;
const heap = std.heap.c_allocator;
const first_seq = 10;
const updates = 8192;
const pong =
    \\{"Backend":"kephal","ActiveRuns":1,"Clients":2,"BuildID":"replay"}
;

fn same(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn auxiliary(method: []const u8, files: []const u8) []const u8 {
    if (same(method, "ping")) return pong;
    if (same(method, "files")) return files;
    if (same(method, "changes") or same(method, "thread.markers")) return "[]";
    return "{}";
}

fn toolRow(a: Allocator, batch: u32) ![]const u8 {
    const line = "test case 000000 was completed successfully with all tests passing: ok\n";
    const tail = try a.alloc(u8, 128 * 1024);
    var i: usize = 0;
    while (i < tail.len) : (i += line.len) {
        const n = @min(tail.len - i, line.len);
        @memcpy(tail[i..][0..n], line[0..n]);
        if (n >= 16) _ = try std.fmt.bufPrint(tail[i + 10 ..][0..6], "{d:0>6}", .{batch + first_seq + i / line.len});
    }
    const title = try std.fmt.allocPrint(a, "Shell test batch {d}", .{batch});
    return std.json.Stringify.valueAlloc(a, .{.{
        .ID = "command",
        .Seq = 3,
        .Kind = "tool",
        .RunID = "run",
        .Runtime = "codex",
        .Title = title,
        .Status = "running",
        .Text = "zig build test",
        .OutputTail = @as([]const u8, tail),
    }}, .{});
}

fn replyRow(a: Allocator, text: []const u8, batch: u32) ![]const u8 {
    var end: usize = @intCast(@as(u64, text.len) * batch / updates);
    while (end < text.len and text[end] & 0xc0 == 0x80) end += 1;
    return std.json.Stringify.valueAlloc(a, .{.{
        .ID = "update",
        .Seq = 4,
        .Kind = "assistant",
        .RunID = "run",
        .Runtime = "codex",
        .Status = "running",
        .Text = text[0..end],
    }}, .{});
}

const Replay = struct {
    io: std.Io,
    dir: []const u8,
    timeline: []const u8,
    files: []const u8,
    reply: ?[]const u8,
    projects: []const u8,
    runs: []const u8,
    progress: []const u8,
    clients: std.atomic.Value(u32) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    seq: std.atomic.Value(u32) = .init(first_seq),
    sent: std.atomic.Value(u32) = .init(0),

    fn poll(self: *Replay, a: Allocator) ![]const u8 {
        // Backpressure keeps the workload independent of how fast each GUI
        // repaints. There is at most one outstanding event for the GUI.
        const seq = self.seq.load(.acquire);
        const end = seq == first_seq + updates;
        if (end or seq > self.sent.load(.acquire)) {
            try self.io.sleep(.fromMilliseconds(if (end) 1000 else 10), .awake);
            return "[]";
        }
        try self.io.sleep(.fromMilliseconds(if (seq == first_seq) 3600 else 8), .awake);
        if (self.seq.cmpxchgStrong(seq, seq + 1, .acq_rel, .acquire) != null) return "[]";
        return std.fmt.allocPrint(a,
            \\[{{"seq":{d},"kind":"EntryUpdated","thread_id":"t","run_id":"run"}}]
        , .{seq + 1});
    }

    fn snapshot(self: *Replay, a: Allocator, seq: u32, params: []const u8) ![]const u8 {
        const delta = seq > first_seq and std.mem.indexOf(u8, params, "\"ThreadID\":\"t\"") != null;
        var enc: shared.frame.RawSegmentsEncoder = .{};
        try enc.begin(a, seq, 0);
        if (!delta) {
            try enc.addSegment(a, .{ .domain = .projects, .rev = 1, .bytes = self.projects });
            try enc.addSegment(a, .{ .domain = .threads, .rev = 1, .bytes = if (self.reply != null)
                \\[{"ID":"t","ProjectID":"p","Runtime":"codex","Title":"模拟回复 · Local streaming replay"}]
            else
                \\[{"ID":"t","ProjectID":"p","Runtime":"codex","Title":"模拟回放 · Local tool replay"}]
            });
            try enc.addSegment(a, .{ .domain = .runs, .rev = 1, .bytes = self.runs });
            try enc.addSegment(a, .{ .domain = .approvals, .rev = 1, .bytes = "[]" });
            try enc.addSegment(a, .{ .domain = .tasks, .rev = 1, .bytes = "[]" });
        }
        try enc.addSegment(a, .{
            .domain = .timeline,
            .flags = .{ .delta = delta },
            .rev = seq,
            .bytes = if (!delta)
                self.timeline
            else if (self.reply) |text|
                try replyRow(a, text, seq - first_seq)
            else
                try toolRow(a, seq - first_seq),
        });
        return enc.finish();
    }

    fn serve(self: *Replay, incoming: Conn) void {
        defer _ = self.clients.fetchSub(1, .acq_rel);
        var conn = incoming;
        defer conn.close(heap);
        const sniff = conn.sniffPrefix() catch return;
        if (sniff.version == .v1) {
            const bytes = conn.readV1BodyWithPrefix(heap, &sniff.first4) catch return;
            const req = shared.protocol.parse(shared.protocol.V1Request, heap, bytes) catch return;
            defer req.deinit();
            const res: shared.protocol.V1Response = .{ .request_id = req.value.request_id, .result = .{ .bytes = auxiliary(req.value.method, self.files) } };
            const json = std.json.Stringify.valueAlloc(heap, res, .{}) catch return;
            defer heap.free(json);
            conn.writeV1Frame(heap, json) catch return;
            return;
        }
        var prefix: ?[4]u8 = sniff.first4;
        while (true) {
            const msg = conn.readV2FrameWithPrefix(heap, prefix) catch return;
            prefix = null;
            const req = shared.frame.V2Request.decode(msg.body) catch return;
            var arena = std.heap.ArenaAllocator.init(heap);
            defer arena.deinit();
            const a = arena.allocator();
            const snap = same(req.method, "snapshot");
            const seq = self.seq.load(.acquire);
            const body = if (snap)
                self.snapshot(a, seq, req.params) catch return
            else if (same(req.method, "events"))
                self.poll(a) catch return
            else
                auxiliary(req.method, self.files);
            conn.writeV2Frame(heap, .{
                .kind = .res_ok,
                .codec = if (snap) .raw_segments else .json,
                .stream_id = msg.header.stream_id,
                .body_len = 0,
            }, body) catch return;
            if (snap and self.sent.fetchMax(seq, .acq_rel) < seq) {
                const count = seq - first_seq;
                if (count % 64 == 0) {
                    var buf: [32]u8 = undefined;
                    const line = std.fmt.bufPrint(&buf, "{d}\n", .{count}) catch unreachable;
                    std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.progress, .data = line }) catch |err| {
                        std.debug.print("Cannot write replay progress ({s})\n", .{@errorName(err)});
                        return;
                    };
                    if (count % 1024 == 0) std.debug.print("Sent {d}/{d} {s} updates\n", .{ count, updates, if (self.reply == null) "tool" else "reply" });
                }
            }
        }
    }

    fn listen(self: *Replay, listener: *shared.transport.Listener) void {
        while (true) {
            var peer = listener.accept() catch |err| {
                std.debug.print("Replay listener stopped ({s})\n", .{@errorName(err)});
                self.stopping.store(true, .release);
                return;
            };
            if (self.stopping.load(.acquire)) {
                peer.close(heap);
                return;
            }
            _ = self.clients.fetchAdd(1, .acq_rel);
            const worker = std.Thread.spawn(shared.worker_thread, serve, .{ self, peer }) catch {
                _ = self.clients.fetchSub(1, .acq_rel);
                peer.close(heap);
                continue;
            };
            worker.detach();
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 2 or !std.fs.path.isAbsolute(args[1]) or
        !std.mem.startsWith(u8, std.fs.path.basename(args[1]), "kephal-memory-")) return error.ExpectedLiveFixtureDirectory;
    const dir = args[1];
    const path = try std.fs.path.join(a, &.{ dir, "memory-replay.json" });
    const files = try std.fs.path.join(a, &.{ dir, "memory-files.json" });
    const reply = try std.fs.path.join(a, &.{ dir, "memory-reply.txt" });
    const progress = try std.fs.path.join(a, &.{ dir, "memory-progress.txt" });
    var replay: Replay = .{
        .io = init.io,
        .dir = dir,
        .progress = progress,
        .timeline = try std.Io.Dir.cwd().readFileAlloc(init.io, path, a, .limited(4 << 20)),
        .reply = std.Io.Dir.cwd().readFileAlloc(init.io, reply, a, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        },
        .files = std.Io.Dir.cwd().readFileAlloc(init.io, files, a, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => "[]",
            else => return err,
        },
        .runs = try std.json.Stringify.valueAlloc(a, .{.{
            .ID = "run",
            .ThreadID = "t",
            .ProjectID = "p",
            .Runtime = "codex",
            .State = "running",
            .StartedAt = try shared.time.rfc3339Alloc(a, std.Io.Clock.real.now(init.io).toSeconds()),
            .Epoch = 1,
        }}, .{}),
        .projects = try std.json.Stringify.valueAlloc(a, .{.{ .ID = "p", .Name = "模拟测试 · Memory lab", .Path = dir }}, .{}),
    };
    var listener = try shared.transport.Listener.bind(heap, dir);
    defer listener.close();
    // Use a new fixture each time and never replace an existing file.
    const marker = try std.Io.Dir.cwd().createFile(init.io, progress, .{ .exclusive = true });
    marker.close(init.io);
    const server = try std.Thread.spawn(shared.worker_thread, Replay.listen, .{ &replay, &listener });
    std.debug.print("Ready for kephal-gui --data-dir \"{s}\"\n", .{dir});
    // A user can close the test window early. Allow ordinary reconnects
    // before waking the accept thread to release its pipe or Unix socket.
    while (!replay.stopping.load(.acquire)) {
        init.io.sleep(.fromSeconds(1), .awake) catch continue;
        if (replay.sent.load(.acquire) == 0 or replay.clients.load(.acquire) != 0) continue;
        init.io.sleep(.fromSeconds(1), .awake) catch continue;
        if (replay.clients.load(.acquire) != 0) continue;
        replay.stopping.store(true, .release);
        var wake = shared.transport.Conn.dial(heap, dir) catch {
            replay.stopping.store(false, .release);
            continue;
        };
        wake.close(heap);
        break;
    }
    server.join();
    while (replay.clients.load(.acquire) != 0) init.io.sleep(.fromMilliseconds(10), .awake) catch {};
    if (replay.sent.load(.acquire) != first_seq + updates) return error.ReplayIncomplete;
}
