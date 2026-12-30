//! Replay the synthetic bench-history snapshots without a window, a user
//! database or a running daemon. A server thread replays captured v2 frames
//! through a private local pipe/socket. This measures framed IPC without SHM.
const std = @import("std");
const app = @import("app");
const shared = @import("shared");
const transport = shared.transport;
const a = std.heap.c_allocator;
const Kind = enum { summaries, full, increment, unchanged };
const Frames = [std.meta.tags(Kind).len][]const u8;
const samples = 41;

fn serve(conn: *transport.Conn, frames: Frames) void {
    defer conn.close(a);
    while (true) {
        const msg = conn.readV2Frame(a) catch return;
        const request = shared.frame.V2Request.decode(msg.body) catch return;
        const kind = std.meta.stringToEnum(Kind, request.method) orelse return;
        conn.writeV2Frame(a, .{
            .kind = .res_ok,
            .codec = .raw_segments,
            .stream_id = msg.header.stream_id,
            .body_len = 0,
        }, frames[@backingInt(kind)]) catch return;
    }
}

fn nanos(io: std.Io) i64 {
    return @intCast(std.Io.Clock.awake.now(io).toNanoseconds());
}

const Times = struct {
    ipc: i64,
    decode: i64,
    merge: i64,
    total: i64,

    fn report(label: []const u8, data: *const [samples]Times, len: usize) void {
        std.debug.print("{s} bytes={d} n={d}\n", .{ label, len, samples });
        inline for (.{ "ipc", "decode", "merge", "total" }) |name| {
            var values: [samples]i64 = undefined;
            for (data, &values) |sample, *v| v.* = @field(sample, name);
            const first = values[0];
            std.mem.sort(i64, &values, {}, std.sort.asc(i64));
            std.debug.print("  {s} first={d} ns median={d} ns p95={d} ns\n", .{
                name, first, values[samples / 2], values[(samples * 95 + 99) / 100 - 1],
            });
        }
    }
};

fn replay(io: std.Io, client: *transport.V2Client, store: *app.AppStore, decoder: std.mem.Allocator, kind: Kind) !Times {
    const start = nanos(io);
    const reply = try client.call(@tagName(kind), "", "{}", 30000);
    const received = nanos(io);
    const delta = blk: {
        defer reply.deinit(a);
        if (reply.is_error or reply.codec != .raw_segments) return error.UnexpectedCodec;
        break :blk try app.worker.decodeRawSegments(decoder, reply.body);
    };
    const ready = nanos(io);
    try store.applySnapshotV2(delta, "t");
    const merged = nanos(io);
    if (!store.snapshot_is_v2 or !store.has_older or store.timeline.len == 0)
        return error.SnapshotNotApplied;
    const last = store.timeline[store.timeline.len - 1];
    if (kind == .increment or kind == .unchanged) {
        if (!std.mem.eql(u8, last.ID, "stream-new") or !std.mem.eql(u8, last.Text, "incremental\nreply"))
            return error.IncorrectIncrement;
    } else if (store.timeline.len != 240 or last.Seq != 38400) return error.IncorrectPage;
    return .{ .ipc = received - start, .decode = ready - received, .merge = merged - ready, .total = merged - start };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    shared.timeline_json.enableAcceleration(io);
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedSyntheticSnapshotDirectory;
    var dir = try std.Io.Dir.cwd().openDir(io, args[1], .{});
    defer dir.close(io);
    var frames: Frames = undefined;
    inline for (comptime std.meta.tags(Kind)) |kind| {
        frames[@backingInt(kind)] = try dir.readFileAlloc(io, @tagName(kind) ++ ".bin", arena, .limited(8 << 20));
    }
    // Use a distinct transport endpoint even when two runs read the same files.
    const endpoint = try std.fmt.allocPrint(arena, "kephal-snapshot-bench-{d}", .{nanos(io)});
    var listener = try transport.Listener.bind(a, endpoint);
    defer listener.close();
    var client = try transport.V2Client.connect(a, endpoint);
    const thread = blk: {
        errdefer client.close();
        break :blk try std.Thread.spawn(.{}, acceptOne, .{ &listener, frames });
    };
    defer thread.join();
    defer client.close();

    var pages = app.worker.DecodePages.init(a);
    defer pages.deinit();
    const decoder = pages.allocator();
    var first: [samples]Times = undefined;
    var repeat: [samples]Times = undefined;
    var increment: [samples]Times = undefined;
    var unchanged: [samples]Times = undefined;
    var full: [samples]Times = undefined;
    for (0..samples) |i| {
        var store = try app.AppStore.init(a, "");
        defer store.deinit();
        try store.select("p", "t");
        first[i] = try replay(io, &client, &store, decoder, .summaries);
        repeat[i] = try replay(io, &client, &store, decoder, .summaries);
        const revs = store.known_revs;
        const projects = store.snapshot.?.value.Projects.?;
        increment[i] = try replay(io, &client, &store, decoder, .increment);
        const rows = store.timeline;
        unchanged[i] = try replay(io, &client, &store, decoder, .unchanged);
        if (store.timeline.ptr != rows.ptr or store.timeline.len != rows.len)
            return error.UnchangedTimelineReplaced;
        if (!std.mem.eql(u64, &revs, &store.known_revs) or store.snapshot.?.value.Projects.?.ptr != projects.ptr)
            return error.UnchangedDomainReplaced;
        var other = try app.AppStore.init(a, "");
        defer other.deinit();
        try other.select("p", "t");
        full[i] = try replay(io, &client, &other, decoder, .full);
    }
    Times.report("fresh summaries", &first, frames[0].len);
    Times.report("repeat summaries", &repeat, frames[0].len);
    Times.report("incremental", &increment, frames[2].len);
    Times.report("unchanged", &unchanged, frames[3].len);
    Times.report("fresh full", &full, frames[1].len);
}

fn acceptOne(listener: *transport.Listener, frames: Frames) void {
    var conn = listener.accept() catch return;
    serve(&conn, frames);
}
