const std = @import("std");
const builtin = @import("builtin");
const framing = @import("framing.zig");
const Allocator = std.mem.Allocator;

pub fn socketPath(a: Allocator, uid: u32, dir: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(dir, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(a, "/tmp/kephal-{d}/{s}.sock", .{ uid, hex[0..28] });
}

fn queryPeerPid(stream: std.Io.net.Stream) ?u32 {
    if (builtin.os.tag == .macos) {
        var pid: c_int = 0;
        var len: std.c.socklen_t = @sizeOf(c_int);
        // SOL_LOCAL (0), LOCAL_PEERPID (2)
        if (std.c.getsockopt(stream.socket.handle, 0, 2, &pid, &len) == 0 and pid > 0) {
            return @intCast(pid);
        }
    } else if (builtin.os.tag == .linux) {
        const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };
        var cred: Ucred = .{ .pid = 0, .uid = 0, .gid = 0 };
        var len: std.c.socklen_t = @sizeOf(Ucred);
        // SOL_SOCKET (1), SO_PEERCRED (17)
        if (std.c.getsockopt(stream.socket.handle, std.c.SOL.SOCKET, std.c.SO.PEERCRED, &cred, &len) == 0 and cred.pid > 0) {
            return @intCast(cred.pid);
        }
    }
    return null;
}

fn perform(io: std.Io, a: Allocator, path: []const u8, bytes: []const u8, peer_pid: ?*?u32) anyerror![]u8 {
    const address = try std.Io.net.UnixAddress.init(path);
    const stream = try address.connect(io);
    defer stream.close(io);
    if (peer_pid) |slot| slot.* = queryPeerPid(stream);
    var writer = stream.writer(io, &.{});
    try writer.interface.writeAll(bytes);
    var reader = stream.reader(io, &.{});
    var header: [4]u8 = undefined;
    try reader.interface.readSliceAll(&header);
    const reply = try a.alloc(u8, try framing.payloadSize(&header));
    errdefer a.free(reply);
    try reader.interface.readSliceAll(reply);
    return reply;
}

pub const Stop = struct {
    event: std.Io.Event = .unset,

    pub fn init() !Stop {
        return .{};
    }
    pub fn set(self: *Stop, io: std.Io) void {
        self.event.set(io);
    }
    pub fn isSet(self: *const Stop) bool {
        return self.event.isSet();
    }
    pub fn deinit(_: *Stop) void {}
};

fn timer(io: std.Io, timeout: u32, stop: ?*Stop) anyerror!void {
    if (stop) |flag| {
        try flag.event.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(timeout), .clock = .awake } });
        return error.Canceled;
    }
    try io.sleep(.fromMilliseconds(timeout), .awake);
    return error.Timeout;
}

fn watchStop(io: std.Io, stop: *Stop) anyerror!void {
    try stop.event.wait(io);
    return error.Canceled;
}

test "socket deadlines, parked timers and stream watches distinguish timeout from stop" {
    const io = std.testing.io;
    var stop = try Stop.init();
    defer stop.deinit();
    try std.testing.expectError(error.Timeout, timer(io, 10, &stop));
    try std.testing.expect(!stop.isSet());
    const Waiter = struct {
        fn run(flag: *Stop, canceled: *bool) void {
            timer(std.testing.io, 2000, flag) catch |err| {
                canceled.* = err == error.Canceled;
            };
        }
    };
    var canceled = false;
    const th = try std.Thread.spawn(.{}, Waiter.run, .{ &stop, &canceled });
    io.sleep(.fromMilliseconds(15), .awake) catch {};
    stop.set(io);
    th.join();
    try std.testing.expect(canceled);
    try std.testing.expectError(error.Canceled, watchStop(io, &stop));
}

pub fn exchange(io: std.Io, a: Allocator, dir: []const u8, bytes: []const u8, timeout: u32, stop: ?*Stop) ![]u8 {
    return exchangeFrames(io, a, dir, bytes, timeout, stop, null, {}, null);
}

pub fn exchangeFrames(io: std.Io, a: Allocator, dir: []const u8, bytes: []const u8, timeout: u32, stop: ?*Stop, peer_pid: ?*?u32, context: anytype, comptime receive: anytype) ![]u8 {
    const uid = if (builtin.os.tag == .linux) std.os.linux.getuid() else std.c.getuid();
    const path = try socketPath(a, uid, dir);
    defer a.free(path);
    if (@TypeOf(receive) != @TypeOf(null)) {
        const Runner = struct {
            fn run(run_io: std.Io, alloc: Allocator, sock_path: []const u8, req: []const u8, pid_slot: ?*?u32, ctx: @TypeOf(context)) anyerror!void {
                const address = try std.Io.net.UnixAddress.init(sock_path);
                const stream = try address.connect(run_io);
                defer stream.close(run_io);
                if (pid_slot) |slot| slot.* = queryPeerPid(stream);
                var writer = stream.writer(run_io, &.{});
                try writer.interface.writeAll(req);
                var reader = stream.reader(run_io, &.{});
                while (true) {
                    var header: [4]u8 = undefined;
                    try reader.interface.readSliceAll(&header);
                    const reply = try alloc.alloc(u8, try framing.payloadSize(&header));
                    // One owner: a receive error (Canceled at stop) must not free twice.
                    defer alloc.free(reply);
                    try reader.interface.readSliceAll(reply);
                    try receive(ctx, reply);
                }
            }
        };
        const Outcome = union(enum) { stream: anyerror!void, watcher: anyerror!void };
        var buffer: [2]Outcome = undefined;
        var select = std.Io.Select(Outcome).init(io, &buffer);
        defer while (select.cancel()) |_| {};
        try select.concurrent(.stream, Runner.run, .{ io, a, path, bytes, peer_pid, context });
        if (stop) |flag| try select.concurrent(.watcher, watchStop, .{ io, flag });
        switch (try select.await()) {
            .stream => |res| {
                try res;
                unreachable;
            },
            .watcher => |res| {
                try res;
                unreachable;
            },
        }
    }
    const Outcome = union(enum) { reply: anyerror![]u8, timer: anyerror!void };
    var buffer: [2]Outcome = undefined;
    var select = std.Io.Select(Outcome).init(io, &buffer);
    defer while (select.cancel()) |rest| {
        if (rest == .reply) if (rest.reply) |reply| a.free(reply) else |_| {};
    };
    try select.concurrent(.reply, perform, .{ io, a, path, bytes, peer_pid });
    try select.concurrent(.timer, timer, .{ io, timeout, stop });
    switch (try select.await()) {
        .reply => |reply| return reply,
        .timer => |expired| {
            try expired;
            unreachable;
        },
    }
}
