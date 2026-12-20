//! Mid-turn steering inbox for live DimAgent turns.
//!
//! Go dimTurn.handleSteer submits a steering message with
//! session.submit mode "steer" on the turn's own RPC connection. In Zig the
//! connection belongs to the turn thread, so the actor pushes the text here
//! and the turn loop submits it on its next poll (at most 250 ms later).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Inbox = struct {
    a: Allocator,
    mu: std.Io.Mutex = .init,
    items: std.ArrayList([]u8) = .empty,
    closed: bool = false,

    fn io() std.Io {
        return std.Io.Threaded.global_single_threaded.io();
    }

    /// Queues one steering text. Returns false when the turn no longer
    /// accepts steering; the caller then queues a normal follow-up run.
    pub fn push(self: *Inbox, text: []const u8) bool {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        if (self.closed) return false;
        const owned = self.a.dupe(u8, text) catch return false;
        self.items.append(self.a, owned) catch {
            self.a.free(owned);
            return false;
        };
        return true;
    }

    /// Moves all queued texts to out (the caller owns them). With close set,
    /// later pushes fail.
    pub fn drain(self: *Inbox, out: *std.ArrayList([]u8), close: bool) void {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        if (close) self.closed = true;
        out.appendSlice(self.a, self.items.items) catch {
            for (self.items.items) |t| self.a.free(t);
        };
        self.items.clearRetainingCapacity();
    }

    pub fn hasPending(self: *Inbox) bool {
        self.mu.lockUncancelable(io());
        defer self.mu.unlock(io());
        return self.items.items.len > 0;
    }

    pub fn deinit(self: *Inbox) void {
        for (self.items.items) |t| self.a.free(t);
        self.items.deinit(self.a);
    }
};

test "dim steer inbox closes and drains" {
    const a = std.testing.allocator;
    var box: Inbox = .{ .a = a };
    defer box.deinit();
    try std.testing.expect(box.push("one"));
    var out: std.ArrayList([]u8) = .empty;
    defer {
        for (out.items) |t| a.free(t);
        out.deinit(a);
    }
    box.drain(&out, true);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expect(!box.push("late"));
}
