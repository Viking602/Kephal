//! One bounded FIFO writer per active DERP region. A stalled server may
//! drop packets but cannot block the control map, other regions, or the UI.
const std = @import("std");
const Io = std.Io;
const Derp = @import("derp.zig");
const Http = @import("shared").HttpClient;
const Key = @import("../noise.zig").Key;
const Map = @import("../control/netmap.zig");
const Str = []const u8;
const Relay = @This();
const Frame = struct {
    dest: ?Key,
    len: usize,
    bytes: [1500]u8 = undefined,
};

a: std.mem.Allocator,
io: Io,
candidates: [8]Map.Relay = undefined,
count: usize = 0,
home: bool,
private: *const Key,
context: *anyopaque,
packet: *const fn (*anyopaque, Key, Str) void,
connected: std.atomic.Value(bool) = .init(false),
stopping: std.atomic.Value(bool) = .init(false),
mu: Io.Mutex = .init,
stream: ?Io.net.Stream = null,
last_frame_ms: std.atomic.Value(u64) = .init(0),
storage: [128]Frame = undefined,
queue: Io.Queue(Frame) = undefined,
lab_port: u16 = 0,

pub fn start(self: *Relay, group: *Io.Group, regions: []const Map.Relay, id: u16) !void {
    for (regions) |r| {
        if (r.id != id) continue;
        self.candidates[self.count] = r;
        self.count += 1;
        if (self.count == self.candidates.len) break;
    }
    if (self.count == 0) return error.UnknownRelay;
    self.queue = .init(&self.storage);
    try group.concurrent(self.io, run, .{self});
}

pub fn stop(self: *Relay) void {
    self.stopping.store(true, .release);
    self.queue.close(self.io);
    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    if (self.stream) |s| s.shutdown(self.io, .both) catch {};
}

pub fn enqueue(self: *Relay, dest: ?Key, data: Str) !void {
    var f: Frame = .{ .dest = dest, .len = data.len };
    if (data.len > f.bytes.len) return error.PacketTooLarge;
    @memcpy(f.bytes[0..data.len], data);
    if (try self.queue.putUncancelable(self.io, &.{f}, 0) == 0) return error.Congested;
}

fn run(self: *Relay) void {
    var http = Http.init(self.a, self.io, .{});
    defer http.deinit();
    var i: usize = 0;
    while (!self.stopping.load(.acquire)) {
        const r = &self.candidates[i % self.count];
        var buf: [280]u8 = undefined;
        const url = if (@import("builtin").is_test and self.lab_port != 0)
            std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}", .{self.lab_port}) catch return
        else
            std.fmt.bufPrint(&buf, "https://{s}:{d}", .{ r.host.slice(), r.port }) catch return;
        self.session(&http, url) catch {};
        if (self.stopping.load(.acquire)) return;
        i +%= 1;
        Io.sleep(self.io, .fromMilliseconds(500 * (1 + @as(u32, @min(i, 29)))), .awake) catch return;
    }
}

fn markFrame(self: *Relay) void {
    self.last_frame_ms.store(@intCast(Io.Clock.awake.now(self.io).toMilliseconds()), .release);
}

/// DERP periodically sends keepalives. A silent TCP session after a
/// network change needs to reconnect even if no local packets are pending.
pub fn checkIdle(self: *Relay, now_ms: u64) void {
    if (!self.connected.load(.acquire)) return;
    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    if (now_ms -| self.last_frame_ms.load(.acquire) <= 120_000) return;
    if (self.stream) |s| s.shutdown(self.io, .both) catch {};
}

fn session(self: *Relay, http: *Http, url: Str) !void {
    var derp = try @import("deadline.zig").run(self.io, 15_000, Derp.connect, .{ http, url, self.private.*, self.home });
    defer derp.close();
    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.stopping.load(.acquire)) return;
        self.markFrame();
        self.stream = derp.tcp.stream;
    }
    defer {
        self.mu.lockUncancelable(self.io);
        self.stream = null;
        self.mu.unlock(self.io);
    }
    var writer: Io.Group = .init;
    try writer.concurrent(self.io, write, .{ self, &derp });
    defer {
        derp.tcp.stream.shutdown(self.io, .both) catch {};
        writer.cancel(self.io);
    }
    self.connected.store(true, .release);
    defer self.connected.store(false, .release);
    var frame: [65536 + 32]u8 = undefined;
    while (!self.stopping.load(.acquire)) {
        const event = try derp.next(&frame);
        self.markFrame();
        switch (event) {
            .packet => |p| if (p.data.len <= 1500) self.packet(self.context, p.from, p.data),
            .ping => |v| try self.enqueue(null, &v),
            else => {},
        }
    }
}

fn write(self: *Relay, derp: *Derp) void {
    defer derp.tcp.stream.shutdown(self.io, .both) catch {};
    while (!self.stopping.load(.acquire)) {
        const next = self.queue.getOne(self.io) catch return;
        if (next.dest) |key| {
            derp.send(key, next.bytes[0..next.len]) catch return;
        } else derp.pong(next.bytes[0..8].*) catch return;
    }
}
