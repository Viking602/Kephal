//! Terminal routing is on the PTY hot path. No actor or database lock is
//! needed for keystrokes. Each pane group belongs to one directory lease.
//! Re-entering A selects its existing group but never revives A's old token.
const std = @import("std");
const fs = @import("../agenticfs/path.zig");
const Str = []const u8;
const A = std.mem.Allocator;
const Routes = @This();
const prefix = "__afs_";
const Route = struct {
    token: [64]u8,
    terminal: [prefix.len + 32]u8,
    pending: bool,
};

mu: std.Io.Mutex = .init,
map: std.AutoHashMapUnmanaged([64]u8, Route) = .empty,

pub fn deinit(routes: *Routes, a: A) void {
    routes.map.deinit(a);
}

pub fn forget(routes: *Routes, thread: Str) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    routes.mu.lockUncancelable(io);
    defer routes.mu.unlock(io);
    _ = routes.map.remove(fs.hash(thread));
}

pub fn terminalId(thread: Str, workspace: Str, cwd: Str, epoch: u64) [prefix.len + 32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for ([_]Str{ thread, workspace, cwd }) |part| {
        h.update(part);
        h.update(&.{0});
    }
    var raw: [8]u8 = undefined;
    std.mem.writeInt(u64, &raw, epoch, .little);
    h.update(&raw);
    const digest = std.fmt.bytesToHex(h.finalResult(), .lower);
    return prefix.* ++ digest[0..32].*;
}

pub fn publish(routes: *Routes, a: A, thread: Str, token: Str, terminal: Str) !void {
    if (thread.len == 0 or token.len != 64 or terminal.len != prefix.len + 32 or !std.mem.startsWith(u8, terminal, prefix)) return error.InvalidWorkspaceBinding;
    const io = std.Io.Threaded.global_single_threaded.io();
    routes.mu.lockUncancelable(io);
    defer routes.mu.unlock(io);
    try routes.map.put(a, fs.hash(thread), .{ .token = token[0..64].*, .terminal = terminal[0 .. prefix.len + 32].*, .pending = false });
}

pub fn current(routes: *Routes, thread: Str, token: Str) bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    routes.mu.lockUncancelable(io);
    defer routes.mu.unlock(io);
    if (std.mem.startsWith(u8, thread, prefix)) return false;
    const route = routes.map.get(fs.hash(thread)) orelse return token.len == 0;
    return !route.pending and fs.eq(&route.token, token);
}

pub fn fence(routes: *Routes, a: A, thread: Str, token: Str) !void {
    if (thread.len == 0 or std.mem.startsWith(u8, thread, prefix)) return error.InvalidWorkspaceBinding;
    const io = std.Io.Threaded.global_single_threaded.io();
    routes.mu.lockUncancelable(io);
    defer routes.mu.unlock(io);
    const key = fs.hash(thread);
    if (routes.map.getPtr(key)) |r| {
        if (r.pending or !fs.eq(&r.token, token)) return error.StaleWorkspaceBinding;
        r.pending = true;
    } else {
        if (token.len != 0) return error.StaleWorkspaceBinding;
        try routes.map.put(a, key, .{ .pending = true, .token = @splat(0), .terminal = @splat(0) });
    }
}

pub fn cancelFence(routes: *Routes, thread: Str) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    routes.mu.lockUncancelable(io);
    defer routes.mu.unlock(io);
    const key = fs.hash(thread);
    if (routes.map.getPtr(key)) |r| {
        if (!r.pending) return;
        if (r.token[0] == 0) {
            _ = routes.map.remove(key);
        } else r.pending = false;
    }
}

pub fn resolve(routes: *Routes, thread: Str, token: Str, buf: *[64]u8) !Str {
    if (std.mem.startsWith(u8, thread, prefix)) return error.StaleWorkspaceBinding;
    const io = std.Io.Threaded.global_single_threaded.io();
    routes.mu.lockUncancelable(io);
    defer routes.mu.unlock(io);
    const route = routes.map.get(fs.hash(thread)) orelse {
        if (token.len != 0) return error.StaleWorkspaceBinding;
        return if (thread.len == 0) "__global__" else thread;
    };
    if (route.pending or !fs.eq(&route.token, token)) return error.StaleWorkspaceBinding;
    @memcpy(buf[0..route.terminal.len], &route.terminal);
    return buf[0..route.terminal.len];
}

test "agenticFS terminal routes preserve split groups and reject stale A-B-A input and direct terminal ids" {
    var routes: Routes = .{};
    defer routes.deinit(std.testing.allocator);
    const a = terminalId("t", "a", "/a", 1);
    const b = terminalId("t", "b", "/b", 1);
    const v1 = fs.hash("a1");
    const v2 = fs.hash("b2");
    const v3 = fs.hash("a3");
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("t", try routes.resolve("t", "", &buf));
    try routes.fence(std.testing.allocator, "t", "");
    try std.testing.expectError(error.StaleWorkspaceBinding, routes.resolve("t", "", &buf));
    try routes.publish(std.testing.allocator, "t", &v1, &a);
    try std.testing.expectEqualStrings(&a, try routes.resolve("t", &v1, &buf));
    try routes.publish(std.testing.allocator, "t", &v2, &b);
    try std.testing.expectError(error.StaleWorkspaceBinding, routes.resolve("t", &v1, &buf));
    try routes.publish(std.testing.allocator, "t", &v3, &a);
    try std.testing.expectEqualStrings(&a, try routes.resolve("t", &v3, &buf));
    try std.testing.expectError(error.StaleWorkspaceBinding, routes.resolve("t", &v1, &buf));
    try std.testing.expectError(error.StaleWorkspaceBinding, routes.resolve(&a, "", &buf));
    try std.testing.expect(!std.mem.eql(u8, &a, &terminalId("t", "a", "/a", 2)));
}
