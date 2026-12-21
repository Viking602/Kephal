//! A thread-safe byte pipe: one side writes chunks, the other reads them in order.
//! It carries HTTP bodies between the relay reader thread and the worker threads.
const std = @import("std");
const Allocator = std.mem.Allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub const Pipe = struct {
    a: Allocator,
    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    chunks: std.ArrayList([]u8) = .empty,
    head: usize = 0,
    closed: bool = false,
    err_msg: ?[]u8 = null,

    pub fn init(a: Allocator) Pipe {
        return .{ .a = a };
    }

    pub fn deinit(self: *Pipe) void {
        for (self.chunks.items[self.head..]) |c| self.a.free(c);
        self.chunks.deinit(self.a);
        if (self.err_msg) |m| self.a.free(m);
    }

    /// Appends a copy of data. Writes after close are dropped.
    pub fn write(self: *Pipe, data: []const u8) !void {
        if (data.len == 0) return;
        const copy = try self.a.dupe(u8, data);
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        if (self.closed) {
            self.a.free(copy);
            return;
        }
        self.chunks.append(self.a, copy) catch |e| {
            self.a.free(copy);
            return e;
        };
        self.cv.broadcast(io());
    }

    /// Ends the stream; the reader gets the buffered chunks, then EOF.
    pub fn close(self: *Pipe) void {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        self.closed = true;
        self.cv.broadcast(io());
    }

    /// Ends the stream with an error; the reader gets the buffered chunks, then the error.
    pub fn closeWithError(self: *Pipe, msg: []const u8) void {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        if (self.closed) return;
        self.closed = true;
        self.err_msg = self.a.dupe(u8, msg) catch null;
        self.cv.broadcast(io());
    }

    pub const Read = union(enum) {
        /// Owned by the caller (allocated with the pipe allocator).
        data: []u8,
        eof,
        failed: []const u8,
        timeout,
    };

    fn takeLocked(self: *Pipe) ?Read {
        if (self.head < self.chunks.items.len) {
            const c = self.chunks.items[self.head];
            self.head += 1;
            if (self.head == self.chunks.items.len) {
                self.chunks.clearRetainingCapacity();
                self.head = 0;
            }
            return .{ .data = c };
        }
        if (self.closed) {
            if (self.err_msg) |m| return .{ .failed = m };
            return .eof;
        }
        return null;
    }

    /// A blocked HTTP upload must wake on transport cancellation even
    /// when no further mux frames arrive.
    pub fn readCancelable(self: *Pipe, reader_io: std.Io) std.Io.Cancelable!Read {
        try self.mu.lock(reader_io);
        defer self.mu.unlock(reader_io);
        while (true) {
            if (self.takeLocked()) |result| return result;
            try self.cv.wait(reader_io, &self.mu);
        }
    }

    /// Waits for the next chunk. timeout_ms 0 waits without limit.
    pub fn read(self: *Pipe, timeout_ms: u64) Read {
        const start = std.Io.Clock.awake.now(io()).toMilliseconds();
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        while (true) {
            if (self.takeLocked()) |result| return result;
            if (timeout_ms > 0 and std.Io.Clock.awake.now(io()).toMilliseconds() - start >= @as(i64, @intCast(timeout_ms))) return .timeout;
            self.cv.waitTimeout(io(), &self.mu, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch {};
        }
    }
};

test "pipe: upload blocked waiting for its producer can be cancelled" {
    const t = std.testing;
    var p = Pipe.init(t.allocator);
    defer p.deinit();
    var reader = try t.io.concurrent(Pipe.readCancelable, .{ &p, t.io });
    try t.expectError(error.Canceled, reader.cancel(t.io));
    try p.write("after cancellation");
    const pending = try p.readCancelable(t.io);
    defer t.allocator.free(pending.data);
    try t.expectEqualStrings("after cancellation", pending.data);
}

test "pipe: chunks in order, then EOF or the error" {
    const a = std.testing.allocator;
    var p = Pipe.init(a);
    defer p.deinit();
    try p.write("ab");
    try p.write("");
    try p.write("cd");
    p.close();
    try p.write("late");
    const r1 = p.read(0);
    defer a.free(r1.data);
    try std.testing.expectEqualStrings("ab", r1.data);
    const r2 = p.read(0);
    defer a.free(r2.data);
    try std.testing.expectEqualStrings("cd", r2.data);
    try std.testing.expect(p.read(0) == .eof);

    var q = Pipe.init(a);
    defer q.deinit();
    try std.testing.expect(q.read(50) == .timeout);
    q.closeWithError("peer disconnected");
    try std.testing.expectEqualStrings("peer disconnected", q.read(0).failed);
}
