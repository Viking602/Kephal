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

fn perform(io: std.Io, a: Allocator, path: []const u8, bytes: []const u8) anyerror![]u8 {
    const address = try std.Io.net.UnixAddress.init(path);
    const stream = try address.connect(io);
    defer stream.close(io);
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

pub const Stop = std.atomic.Value(bool);
fn timer(io: std.Io, timeout: u32, stop: ?*const Stop) anyerror!void {
    const end = std.Io.Clock.awake.now(io).toMilliseconds() + timeout;
    while (true) {
        if (stop) |flag| if (flag.load(.acquire)) return error.Canceled;
        const left = end - std.Io.Clock.awake.now(io).toMilliseconds();
        if (left <= 0) return error.Timeout;
        try io.sleep(.fromMilliseconds(if (stop == null) left else @min(left, 50)), .awake);
    }
}

pub fn exchange(io: std.Io, a: Allocator, dir: []const u8, bytes: []const u8, timeout: u32, stop: ?*const Stop) ![]u8 {
    const uid = if (builtin.os.tag == .linux) std.os.linux.getuid() else std.c.getuid();
    const path = try socketPath(a, uid, dir);
    defer a.free(path);
    const Outcome = union(enum) { reply: anyerror![]u8, timer: anyerror!void };
    var buffer: [2]Outcome = undefined;
    var select = std.Io.Select(Outcome).init(io, &buffer);
    defer while (select.cancel()) |rest| {
        if (rest == .reply) if (rest.reply) |reply| a.free(reply) else |_| {};
    };
    try select.concurrent(.reply, perform, .{ io, a, path, bytes });
    try select.concurrent(.timer, timer, .{ io, timeout, stop });
    switch (try select.await()) {
        .reply => |reply| return reply,
        .timer => |expired| {
            try expired;
            unreachable;
        },
    }
}
