//! A single borrowed write on a multiplexed stream. The session owns
//! the protocol state. The producer owns the chunk until both the
//! frame header and payload have been accepted by that state.
const std = @import("std");
const Client = @import("../http_client.zig");
const Session = @import("session.zig");
const Stream = @import("stream.zig");
const Io = std.Io;
const Outbound = @This();

ready: Io.Event = .unset,
prefix: []const u8 = "",
bytes: []const u8 = "",
ending: bool = false,

/// Called under the session lock. Exactly one producer waits for space.
pub fn wait(s: *Session, event: *Io.Event) !void {
    const io = s.client.io;
    event.reset();
    s.mutex.unlock(io);
    defer s.mutex.lockUncancelable(io);
    try event.wait(io);
}

pub fn put(out: *Outbound, s: *Session, st: *Stream, bytes: []const u8, fin: bool) !void {
    const io = st.io;
    // The HTTP/3 DATA prefix can itself be split by flow control.
    var header: [9]u8 = undefined;
    const n = if (s.driver == .http3 and bytes.len != 0)
        try @import("http3.zig").writeData(&header, bytes.len)
    else
        0;
    try s.mutex.lock(io);
    defer s.mutex.unlock(io);
    if (st.err) |err| return err;
    if (st.stage == .detached or !st.canSend() or st.send_fin) return error.ConnectionClosed;
    std.debug.assert(st.outbound == out and st.sent == 0);
    out.prefix = header[0..n];
    out.bytes = bytes;
    out.ending = fin;
    defer {
        out.prefix = "";
        out.bytes = "";
        out.ending = false;
        st.sent = 0;
    }
    errdefer if (st.isTunnel()) st.fail(error.WriteFailed);
    // WebSockets send under the lock as before. A cancellable upload
    // delegates socket writes to the session so a stalled producer
    // cannot cancel a sibling's write or hold the lock while waiting.
    if (st.isTunnel()) s.drive() else if (st.stage == .active) s.scheduleDrive();
    while (true) {
        if (st.err) |err| return err;
        if (st.sent == bytes.len and (!fin or st.send_fin)) return;
        if (!st.canSend() or st.send_fin) return error.ConnectionClosed;
        try wait(s, &out.ready);
    }
}

fn produce(out: *Outbound, s: *Session, st: *Stream, source: Client.Upload) !void {
    while (true) {
        try st.io.checkCancel();
        const bytes = try source.next(source.ctx, st.io) orelse return out.put(s, st, "", true);
        if (bytes.len == 0) continue;
        try out.put(s, st, bytes, false);
    }
}

fn run(out: *Outbound, s: *Session, st: *Stream, source: Client.Upload) void {
    out.produce(s, st, source) catch |err| {
        s.mutex.lockUncancelable(st.io);
        defer s.mutex.unlock(st.io);
        // A complete early response wins over stopping the upload.
        if (!st.done() and !st.send_fin) st.fail(err);
    };
}

/// A peer may send a full response before asking for the remaining
/// upload. Keep reading independently and always join the producer
/// before releasing either its context or the stream.
pub fn request(s: *Session, st: *Stream, source: Client.Upload, end: ?Io.Timestamp) !Client.Response {
    var out: Outbound = .{};
    st.outbound = &out;
    try s.enqueue(st);
    defer s.remove(st);
    var sender = try st.io.concurrent(run, .{ &out, s, st, source });
    defer sender.cancel(st.io);
    return st.wait(s, end);
}
