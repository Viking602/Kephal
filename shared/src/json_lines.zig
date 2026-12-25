//! Bounded positional reads of a stable JSONL file. Each visitor owns an
//! ordered, disjoint byte range. Combine their results in visitor order.
//! A visitor can use timeline_json.parseLeaky with the supplied row arena.
const std = @import("std");
const Allocator = std.mem.Allocator;
const File = std.Io.File;

pub const Options = struct {
    buffer_bytes: usize = 512 << 10,
    max_line_bytes: usize = 16 << 20,

    fn validate(opts: Options) !void {
        if (opts.buffer_bytes == 0 or opts.max_line_bytes == 0 or opts.max_line_bytes == std.math.maxInt(usize))
            return error.InvalidOptions;
    }
};

fn deliver(visitor: anytype, arena: *std.heap.ArenaAllocator, opts: Options, bytes: []const u8, offset: u64) !void {
    if (bytes.len > opts.max_line_bytes) return error.LineTooLong;
    const line = std.mem.trim(u8, bytes, " \r\t");
    if (line.len == 0) return;
    defer _ = arena.reset(.{ .retain_with_limit = opts.buffer_bytes });
    try visitor.onLine(arena.allocator(), line, offset);
}

/// Incremental JSONL framing for a growing file, pipe or agent stream.
/// Complete records are borrowed from the incoming bytes. Only the unfinished
/// line crosses feed calls. Call finish only at true EOF, not on a short read.
/// After a visitor or framing error, discard the stream.
pub const Stream = struct {
    arena: std.heap.ArenaAllocator,
    options: Options,
    pending: std.ArrayList(u8) = .empty,
    offset: u64 = 0,
    closed: bool = false,

    pub fn init(a: Allocator, options: Options) !Stream {
        try options.validate();
        return .{ .arena = .init(a), .options = options };
    }

    pub fn deinit(self: *Stream) void {
        self.pending.deinit(self.arena.child_allocator);
        self.arena.deinit();
    }

    fn extend(self: *Stream, bytes: []const u8) !void {
        if (bytes.len > self.options.max_line_bytes - self.pending.items.len) return error.LineTooLong;
        try self.pending.appendSlice(self.arena.child_allocator, bytes);
    }

    fn flush(self: *Stream, visitor: anytype) !void {
        try deliver(visitor, &self.arena, self.options, self.pending.items, self.offset - self.pending.items.len);
        if (self.pending.capacity > self.options.buffer_bytes)
            self.pending.clearAndFree(self.arena.child_allocator)
        else
            self.pending.clearRetainingCapacity();
    }

    pub fn feed(self: *Stream, bytes: []const u8, visitor: anytype) !void {
        if (self.closed) return error.StreamClosed;
        errdefer self.closed = true;
        if (bytes.len > std.math.maxInt(u64) - self.offset) return error.StreamTooLong;
        var rest = bytes;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |end| {
            if (self.pending.items.len == 0) {
                try deliver(visitor, &self.arena, self.options, rest[0..end], self.offset);
                self.offset += end;
            } else {
                try self.extend(rest[0..end]);
                self.offset += end;
                try self.flush(visitor);
            }
            self.offset += 1;
            rest = rest[end + 1 ..];
        }
        if (rest.len > 0) try self.extend(rest);
        self.offset += rest.len;
    }

    pub fn finish(self: *Stream, visitor: anytype) !void {
        if (self.closed) return error.StreamClosed;
        self.closed = true;
        if (self.pending.items.len > 0) try self.flush(visitor);
    }
};

fn boundary(io: std.Io, file: File, size: u64, offset: u64, limit: usize) !u64 {
    if (offset == 0 or offset >= size) return @min(size, offset);
    var pos = offset - 1;
    var buf: [8192]u8 = undefined;
    while (pos < size) {
        const len: usize = @intCast(@min(buf.len, size - pos));
        if (try file.readPositionalAll(io, buf[0..len], pos) != len) return error.FileChanged;
        if (std.mem.indexOfScalar(u8, buf[0..len], '\n')) |i| return pos + i + 1;
        pos += len;
        if (pos - offset > limit) return error.LineTooLong;
    }
    return size;
}

/// Pass one visitor for serial streaming. With several visitors the allocator
/// and I/O implementation must be thread safe. A visitor's onLine method may
/// borrow both the bytes and arena only until it returns. Empty lines are
/// ignored. A trailing newline is optional. Reject short reads and overlong
/// records without accumulating a partial file in memory.
pub fn visit(a: Allocator, io: std.Io, file: File, options: Options, visitors: anytype) !void {
    if (visitors.len == 0) return error.InvalidOptions;
    try options.validate();
    const size = try file.length(io);
    if (size == 0) return;
    const Lane = struct {
        allocator: Allocator,
        io: std.Io,
        file: File,
        opts: Options,
        start: u64,
        end: u64,
        visitor: *@TypeOf(visitors[0]),
        failure: ?anyerror = null,
        thread: ?std.Thread = null,

        fn run(lane: *@This()) void {
            lane.read() catch |err| {
                lane.failure = err;
            };
        }

        fn consume(lane: *@This(), arena: *std.heap.ArenaAllocator, bytes: []const u8, offset: u64) !void {
            try deliver(lane.visitor, arena, lane.opts, bytes, offset);
        }

        fn read(lane: *@This()) !void {
            if (lane.start == lane.end) return;
            const alloc = lane.allocator;
            const cap = lane.opts.max_line_bytes + 1;
            var buf = try alloc.alloc(u8, @intCast(@min(cap, lane.opts.buffer_bytes, lane.end - lane.start)));
            defer alloc.free(buf);
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            var pos = lane.start;
            var keep: usize = 0;
            while (pos < lane.end) {
                if (keep == buf.len) {
                    if (buf.len >= cap) return error.LineTooLong;
                    buf = try alloc.realloc(buf, @min(cap, buf.len *| 2));
                }
                const n: usize = @intCast(@min(lane.end - pos, buf.len - keep));
                if (try lane.file.readPositionalAll(lane.io, buf[keep..][0..n], pos) != n) return error.FileChanged;
                const base = pos - keep;
                pos += n;
                const used = keep + n;
                var first: usize = 0;
                var scan = keep;
                while (std.mem.indexOfScalarPos(u8, buf[0..used], scan, '\n')) |eol| {
                    try lane.consume(&arena, buf[first..eol], base + first);
                    first = eol + 1;
                    scan = first;
                }
                keep = used - first;
                if (pos == lane.end) {
                    if (keep != 0) try lane.consume(&arena, buf[first..used], base + first);
                } else if (first > 0) std.mem.copyForwards(u8, buf[0..keep], buf[first..used]);
            }
        }
    };
    const lanes = try a.alloc(Lane, visitors.len);
    defer a.free(lanes);
    var start: u64 = 0;
    for (lanes, 0..) |*lane, i| {
        const offset: u64 = @intCast(@as(u128, size) * (i + 1) / lanes.len);
        const end = if (offset <= start) start else try boundary(io, file, size, offset, options.max_line_bytes);
        lane.* = .{
            .allocator = a,
            .io = io,
            .file = file,
            .opts = options,
            .start = start,
            .end = end,
            .visitor = &visitors[i],
        };
        start = end;
    }
    for (lanes[1..]) |*lane| {
        if (lane.start == lane.end) continue;
        if (@import("builtin").single_threaded) {
            lane.run();
            continue;
        }
        lane.thread = std.Thread.spawn(@import("mod.zig").worker_thread, Lane.run, .{lane}) catch {
            lane.run();
            continue;
        };
    }
    lanes[0].run();
    for (lanes) |*lane| if (lane.thread) |thread| thread.join();
    for (lanes) |*lane| if (lane.failure) |err| return err;
    if (try file.length(io) != size) return error.FileChanged;
}

test "live JSONL handles every UTF-8 and escape boundary, releases large fragments and defers EOF" {
    const t = std.testing;
    const first = "{\"Text\":\"中\\n🚀\"}\r\n\n";
    const last = "{\"Text\":\"ok\"}";
    const Visitor = struct {
        count: usize = 0,
        pub fn onLine(self: *@This(), a: Allocator, line: []const u8, offset: u64) !void {
            const row = try @import("timeline_json.zig").parseLeaky(struct { Text: []const u8 }, a, line, .{});
            try t.expectEqual(@as(u64, if (self.count == 0) 0 else first.len), offset);
            try t.expectEqualStrings(if (self.count == 0) "中\n🚀" else "ok", row.Text);
            self.count += 1;
        }
    };
    for (0..first.len + last.len + 1) |cut| {
        const input = first ++ last;
        var stream = try Stream.init(t.allocator, .{ .buffer_bytes = 4 });
        defer stream.deinit();
        var visitor: Visitor = .{};
        try stream.feed(input[0..cut], &visitor);
        try stream.feed("", &visitor);
        try stream.feed(input[cut..], &visitor);
        try t.expectEqual(1, visitor.count);
        try stream.finish(&visitor);
        try t.expectEqual(2, visitor.count);
        try t.expectEqual(input.len, stream.offset);
        try t.expectEqual(0, stream.pending.capacity);
        try t.expectError(error.StreamClosed, stream.feed(last, &visitor));
    }
    var bounded = try Stream.init(t.allocator, .{ .max_line_bytes = 10 });
    defer bounded.deinit();
    var visitor: Visitor = .{};
    try bounded.feed("1234567890", &visitor);
    try t.expectError(error.LineTooLong, bounded.feed("a\n", &visitor));
    try t.expectError(error.StreamClosed, bounded.finish(&visitor));
}

test "positional JSONL reader partitions only at newlines, grows one line, and propagates failures" {
    const t = std.testing;
    const Visitor = struct {
        values: [4]u8 = @splat(0),
        count: usize = 0,
        fail: bool = false,
        pub fn onLine(v: *@This(), a: Allocator, line: []const u8, _: u64) !void {
            const row = try @import("timeline_json.zig").parseLeaky(struct { Seq: u8 }, a, line, .{ .ignore_unknown_fields = true });
            if (v.fail and row.Seq == 3) return error.VisitorFailed;
            v.values[v.count] = row.Seq;
            v.count += 1;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const data = " {\"Seq\":1}\r\n\n{\"Seq\":2,\"Text\":\"0123456789\\n🚀00000000000000000\"}\n\t\n{\"Seq\":3}\n{\"Seq\":4}";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "test.jsonl", .data = data });
    const file = try tmp.dir.openFile(t.io, "test.jsonl", .{});
    defer file.close(t.io);
    var visitors: [8]Visitor = undefined;
    for (1..visitors.len + 1) |n| {
        visitors = @splat(.{});
        try visit(t.allocator, t.io, file, .{ .buffer_bytes = 6 }, visitors[0..n]);
        var next: usize = 1;
        for (visitors) |v| for (v.values[0..v.count]) |seq| {
            try t.expectEqual(next, seq);
            next += 1;
        };
        try t.expectEqual(5, next);
    }
    visitors = @splat(.{});
    try t.expectError(error.LineTooLong, visit(t.allocator, t.io, file, .{ .buffer_bytes = 10, .max_line_bytes = 12 }, &visitors));
    visitors = @splat(.{ .fail = true });
    try t.expectError(error.VisitorFailed, visit(t.allocator, t.io, file, .{}, &visitors));
}
