//! Linux burst reads for TLS records, partial frames and WebSocket messages.
//! The initial read and all idle waits use the original cancellable Io reader.
const std = @import("std");
const Io = std.Io;
const Connection = @import("../http_client.zig").Connection;
const Burst = @This();

last: ?Io.Timestamp = null,
budget_ns: u64,
// Only the current reader touches these. A temporary receive deadline
// must leave the connection and both TLS buffers usable after handoff.
until: ?Io.Timestamp = null,
interrupted: ?Io.OperateTimeoutError = null,
session: *Session = undefined,
const Session = @import("session.zig");

/// Try the real socket while holding the session lock. A congested
/// connection switches to its one writer, which drains already encrypted
/// bytes outside the lock. No extra copy or task on the writable path.
pub fn multiplex(c: *Connection, s: *Session) void {
    c.burst.session = s;
    c.out.interface.vtable = &.{ .drain = drain };
}

fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
    const tcp: *Io.net.Stream.Writer = @alignCast(@fieldParentPtr("interface", w));
    const c: *Connection = @alignCast(@fieldParentPtr("out", tcp));
    const s = c.burst.session;
    const h = s.driver.http2;
    const posix = std.posix;
    var vec: [8]posix.iovec_const = undefined;
    const count = Connection.writeBuffers(w, data, splat, &vec);
    if (count == 0) return 0;
    if (!h.queuedOutput()) {
        const msg: posix.msghdr_const = .{
            .name = null,
            .namelen = 0,
            .iov = &vec,
            .iovlen = count,
            .control = null,
            .controllen = 0,
            .flags = 0,
        };
        while (true) {
            tcp.io.checkCancel() catch |err| {
                tcp.err = err;
                return error.WriteFailed;
            };
            const n = std.c.sendmsg(c.stream.socket.handle, &msg, posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL);
            if (n > 0) return w.consume(@intCast(n));
            if (n == 0) return error.WriteFailed;
            switch (posix.errno(n)) {
                .AGAIN => break,
                .INTR => continue,
                .CONNRESET, .PIPE => tcp.err = error.ConnectionResetByPeer,
                else => tcp.err = error.Unexpected,
            }
            return error.WriteFailed;
        }
    }
    const out = h.queueOutput(s) catch return error.WriteFailed;
    var n: usize = 0;
    for (vec[0..count]) |part| {
        try out.writeAll(part.base[0..part.len]);
        n += part.len;
    }
    return w.consume(n);
}

pub fn install(c: *Connection, us: u8) void {
    if (us == 0 and !c.isHttp2()) return;
    // A multiplexed connection already has a dedicated reader. Limit its
    // active wait across consecutive frames, even during a long transfer.
    const budget = if (c.isHttp2()) @min(us, 40) else us;
    c.burst = .{ .budget_ns = @as(u64, budget) * std.time.ns_per_us };
    c.in.interface.vtable = &.{ .readVec = readVec, .stream = Connection.streamTo };
}

fn readVec(r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
    const tcp: *Io.net.Stream.Reader = @alignCast(@fieldParentPtr("interface", r));
    const c: *Connection = @alignCast(@fieldParentPtr("in", tcp));
    const burst: *Burst = &c.burst;
    const io = tcp.io;
    const began = Io.Clock.awake.now(io);
    const last = burst.last;
    burst.last = began;
    const dst = r.buffer[r.end..];
    const budget = if (c.large_buffers != null) @min(burst.budget_ns, 40 * std.time.ns_per_us) else burst.budget_ns;
    if (budget != 0 and dst.len > 0 and last != null and last.?.durationTo(began).nanoseconds <= 250 * std.time.ns_per_us) {
        io.checkCancel() catch |err| {
            if (burst.until != null) burst.interrupted = err else tcp.err = err;
            return error.ReadFailed;
        };
        // Fill only the reader's own writable suffix. A partial TLS record
        // can occupy the prefix. readVec returns the count in caller data.
        for (0..256) |_| {
            const n = std.c.recvfrom(tcp.stream.socket.handle, dst.ptr, dst.len, std.posix.MSG.DONTWAIT, null, null);
            if (n > 0) {
                r.end += @intCast(n);
                return 0;
            }
            if (n == 0) return error.EndOfStream;
            // recvfrom consumes a pending socket error. A second read
            // would misreport a reset as an orderly end of the stream.
            switch (std.posix.errno(n)) {
                .AGAIN => {},
                .INTR => break,
                else => |err| {
                    tcp.err = switch (err) {
                        .CONNRESET => error.ConnectionResetByPeer,
                        .TIMEDOUT => error.ConnectionTimedOut,
                        .NOTCONN => error.SocketUnconnected,
                        .NETDOWN => error.NetworkDown,
                        .NOBUFS, .NOMEM => error.SystemResources,
                        .ACCES, .PERM => error.AccessDenied,
                        else => error.Unexpected,
                    };
                    return error.ReadFailed;
                },
            }
            if (began.untilNow(io, .awake).nanoseconds >= budget) break;
            for (0..16) |_| std.atomic.spinLoopHint();
        }
    }
    if (burst.until) |deadline| {
        // HTTP/2 peeks a complete frame before consuming it. A partial
        // frame, or the beginning of an encrypted record, stays in r.
        std.debug.assert(dst.len > 0);
        var vec = [_][]u8{dst};
        const result = io.operateTimeout(.{ .net_read = .{
            .socket_handle = tcp.stream.socket.handle,
            .data = &vec,
        } }, .{ .deadline = .{ .clock = .awake, .raw = deadline } }) catch |err| {
            burst.interrupted = err;
            return error.ReadFailed;
        };
        const n = (result.net_read catch |err| {
            tcp.err = err;
            return error.ReadFailed;
        }).data_len;
        if (n == 0) return error.EndOfStream;
        r.end += n;
        return 0;
    }
    const original = tcp.stream.reader(io, &.{}).interface.vtable;
    return original.readVec(r, data);
}
