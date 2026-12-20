//! A duplex byte stream carried by one extended CONNECT. The session reader
//! owns the protocol state. Neither WebSocket reads nor flow-controlled writes
//! hold its mutex while waiting on the other endpoint.
const std = @import("std");
const Client = @import("../http_client.zig");
const Outbound = @import("outbound.zig");
const Session = @import("session.zig");
const Stream = @import("stream.zig");
const Io = std.Io;
const Tunnel = @This();

session: *Session,
st: Stream,
input: Io.Reader,
output: Io.Writer,
rx: [4096]u8 = undefined,
tx: [32 << 10]u8 = undefined,
offset: usize = 0,
outbound: Outbound = .{},

/// Takes ownership of one session reference on success.
pub fn open(s: *Session, target: std.Uri, secure: bool, headers: []const std.http.Header) !*Tunnel {
    const a = s.client.allocator;
    const io = s.client.io;
    const t = try a.create(Tunnel);
    errdefer a.destroy(t);
    var uri = target;
    uri.scheme = if (secure) "https" else "http";
    const protocol: Client.Protocol = if (s.driver == .http2) .http2 else .http3;
    t.* = .{
        .session = s,
        .st = .init(io, a, a, uri, .{
            .method = .CONNECT,
            .protocol = protocol,
            .url = "",
            .headers = headers,
            .capture_headers = true,
            // Frame sizes are enforced by WebSocket.receive on each message.
            .max_body_bytes = std.math.maxInt(usize),
            .timeout_ms = null,
        }, protocol),
        .input = .{ .vtable = &.{ .stream = Client.Connection.streamTo, .readVec = readVec }, .buffer = &t.rx, .seek = 0, .end = 0 },
        .output = .{ .vtable = &.{ .drain = drain }, .buffer = &t.tx },
    };
    const st = &t.st;
    st.outbound = &t.outbound;
    errdefer st.deinit();
    {
        try s.mutex.lock(io);
        defer s.mutex.unlock(io);
        if (s.draining.load(.acquire)) return s.failure orelse error.StreamRefused;
        s.activate(st);
        s.drive();
    }
    errdefer s.remove(st);
    try st.ready.wait(io);
    try s.mutex.lock(io);
    defer s.mutex.unlock(io);
    if (st.err) |err| return err;
    // Header slices and the URI belonged to the connect call.
    st.req.headers = &.{};
    st.uri = undefined;
    return t;
}

pub fn interrupt(t: *Tunnel) void {
    t.session.abort(&t.st, error.ConnectionClosed);
}

pub fn destroy(t: *Tunnel) void {
    const s = t.session;
    const a = s.client.allocator;
    s.remove(&t.st);
    t.st.deinit();
    a.destroy(t);
    s.release();
}

// Both parties check their predicate while holding the session mutex.
fn readVec(r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
    const t: *Tunnel = @alignCast(@fieldParentPtr("input", r));
    const direct = data[0].len > r.buffer.len - r.end;
    const dst = if (direct) data[0] else r.buffer[r.end..];
    const st = &t.st;
    const s = t.session;
    s.mutex.lock(st.io) catch return error.ReadFailed;
    defer s.mutex.unlock(st.io);
    while (st.data.items.len == 0) {
        if (st.err != null) return error.ReadFailed;
        if (st.ended) return error.EndOfStream;
        Outbound.wait(s, &st.ready) catch return error.ReadFailed;
    }
    const src = st.data.items[t.offset..];
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    t.offset += n;
    if (t.offset == st.data.items.len) {
        t.offset = 0;
        st.data.clearRetainingCapacity();
        if (st.paused) s.resumeStream(st);
    }
    if (direct) return n;
    r.end += n;
    return 0;
}

// writeFrame masks directly into the output buffer and needs at most eight
// contiguous bytes for a single header field. Flush to make space, then retry.
fn drain(w: *Io.Writer, _: []const []const u8, _: usize) Io.Writer.Error!usize {
    const t: *Tunnel = @alignCast(@fieldParentPtr("output", w));
    std.debug.assert(w.end != 0);
    t.flush(false) catch return error.WriteFailed;
    return 0;
}

pub fn flush(t: *Tunnel, fin: bool) !void {
    const size = t.output.end;
    if (size == 0) return;
    try t.outbound.put(t.session, &t.st, t.tx[0..size], fin);
    t.output.end = 0;
}
