//! Cross-platform unified IPC Transport + persistent v1/v2 framing session.
//! Reused by Daemon Server, CLI/MCP Clients, Browser Engine, and (in Phase 6) GUI.
const std = @import("std");
const builtin = @import("builtin");
const frame = @import("frame.zig");
const proto = @import("protocol.zig");
const unix = @import("transport_unix.zig");
const win = @import("transport_win.zig");
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;
const high_water_buf: usize = 512 << 10;

pub const Listener = struct {
    inner: if (is_windows) win.Listener else unix.Listener,

    pub fn bind(a: Allocator, data_dir: []const u8) !Listener {
        return .{ .inner = if (is_windows) try win.Listener.bind(a, data_dir) else try unix.Listener.bind(a, data_dir) };
    }

    pub fn accept(self: *Listener) !Conn {
        if (is_windows) {
            return .{ .inner = try self.inner.accept(), .is_server = true };
        } else {
            return .{ .inner = try self.inner.accept(), .is_server = true };
        }
    }

    pub fn close(self: *Listener) void {
        self.inner.close();
    }
};

/// Persistent full-duplex connection carrying reusable read/write buffers.
pub const Conn = struct {
    inner: if (is_windows) win.PipeConn else unix.Fd,
    is_server: bool = false,
    read_buf: std.ArrayList(u8) = .empty,
    write_buf: std.ArrayList(u8) = .empty,

    pub fn dial(a: Allocator, data_dir: []const u8) !Conn {
        return .{
            .inner = if (is_windows) try win.dial(a, data_dir) else try unix.dial(a, data_dir),
            .is_server = false,
        };
    }

    pub fn peerPid(self: *const Conn) ?u32 {
        return if (is_windows) self.inner.peerPid(self.is_server) else unix.queryPeerPid(self.inner);
    }

    pub fn isPeerClosed(self: *const Conn) bool {
        if (is_windows) return false;
        var pfd = [1]std.c.pollfd{.{ .fd = self.inner, .events = std.c.POLL.IN | std.c.POLL.HUP, .revents = 0 }};
        const rc = std.c.poll(&pfd, 1, 0);
        if (rc < 0) return true;
        if (rc == 0) return false;
        if ((pfd[0].revents & (std.c.POLL.HUP | std.c.POLL.ERR | std.c.POLL.NVAL)) != 0) return true;
        if ((pfd[0].revents & std.c.POLL.IN) != 0) {
            var b: [1]u8 = undefined;
            const n = std.c.recv(self.inner, &b, 1, std.c.MSG.PEEK | std.c.MSG.DONTWAIT);
            if (n == 0) return true;
        }
        return false;
    }

    pub fn readExact(self: *Conn, buf: []u8) !void {
        if (is_windows) try self.inner.readExact(buf) else try unix.readExact(self.inner, buf);
    }

    pub fn writeAll(self: *Conn, buf: []const u8) !void {
        if (is_windows) try self.inner.writeAll(buf) else try unix.writeAll(self.inner, buf);
    }

    pub fn shutdown(self: *Conn) void {
        if (is_windows) self.inner.cancelIo() else unix.shutdownReadWrite(self.inner);
    }

    pub fn close(self: *Conn, a: Allocator) void {
        if (is_windows) self.inner.close() else unix.closeFd(self.inner);
        self.read_buf.deinit(a);
        self.write_buf.deinit(a);
    }

    fn prepareBuf(buf: *std.ArrayList(u8), a: Allocator, len: usize) ![]u8 {
        if (len < high_water_buf and buf.capacity > high_water_buf * 2) {
            buf.deinit(a);
            buf.* = .empty;
        }
        try buf.resize(a, len);
        return buf.items;
    }

    /// Sniff first 4 bytes to distinguish v1 (4B BE len) vs v2 ('KP', 2, kind).
    /// Returns the detected protocol version and the already-read 4-byte prefix.
    pub fn sniffPrefix(self: *Conn) !struct { version: frame.ProtocolVersion, first4: [4]u8 } {
        var first4: [4]u8 = undefined;
        try self.readExact(&first4);
        return .{
            .version = try frame.sniffProtocol(&first4),
            .first4 = first4,
        };
    }

    /// Read a v1 payload given the already-read 4-byte big-endian length header.
    /// Returned slice borrows `self.read_buf` until the next read.
    pub fn readV1BodyWithPrefix(self: *Conn, a: Allocator, first4: *const [4]u8) ![]const u8 {
        const len = try frame.decodeV1Length(first4);
        const dst = try prepareBuf(&self.read_buf, a, len);
        try self.readExact(dst);
        return dst;
    }

    pub fn readV1Frame(self: *Conn, a: Allocator) ![]const u8 {
        var hdr: [4]u8 = undefined;
        try self.readExact(&hdr);
        return self.readV1BodyWithPrefix(a, &hdr);
    }

    pub fn writeV1Frame(self: *Conn, a: Allocator, payload: []const u8) !void {
        const len_hdr = try frame.encodeV1Length(payload.len);
        const dst = try prepareBuf(&self.write_buf, a, 4 + payload.len);
        @memcpy(dst[0..4], &len_hdr);
        @memcpy(dst[4..], payload);
        try self.writeAll(dst);
    }

    pub const V2Message = struct {
        header: frame.Header,
        body: []const u8,
    };

    /// Read a v2 frame given an optional already-read 4-byte prefix.
    pub fn readV2FrameWithPrefix(self: *Conn, a: Allocator, prefix: ?[4]u8) !V2Message {
        var raw_hdr: [frame.header_size]u8 = undefined;
        if (prefix) |p4| {
            @memcpy(raw_hdr[0..4], &p4);
            try self.readExact(raw_hdr[4..]);
        } else {
            try self.readExact(&raw_hdr);
        }
        const hdr = try frame.Header.decode(&raw_hdr);
        if (hdr.body_len == 0) {
            return .{ .header = hdr, .body = "" };
        }
        const dst = try prepareBuf(&self.read_buf, a, hdr.body_len);
        try self.readExact(dst);
        return .{ .header = hdr, .body = dst };
    }

    pub fn readV2Frame(self: *Conn, a: Allocator) !V2Message {
        return self.readV2FrameWithPrefix(a, null);
    }

    pub fn writeV2Frame(self: *Conn, a: Allocator, header: frame.Header, body: []const u8) !void {
        if (body.len > frame.max_frame) return error.InvalidFrameSize;
        var h = header;
        h.body_len = @intCast(body.len);
        const enc_hdr = h.encode();
        // A frame writer owns the connection for this entire call. Keep one
        // write for small replies. Large, already contiguous payloads can be
        // sent directly without growing a second persistent output buffer.
        if (body.len > high_water_buf) {
            try self.writeAll(&enc_hdr);
            return self.writeAll(body);
        }
        const dst = try prepareBuf(&self.write_buf, a, frame.header_size + body.len);
        @memcpy(dst[0..frame.header_size], &enc_hdr);
        if (body.len > 0) @memcpy(dst[frame.header_size..], body);
        try self.writeAll(dst);
    }
};

/// Persistent v2 multiplexed client (reuses one connection & buffers across unlimited calls).
pub const V2Client = struct {
    allocator: Allocator,
    conn: Conn,
    next_stream_id: u32 = 1,

    pub fn connect(a: Allocator, data_dir: []const u8) !V2Client {
        return .{
            .allocator = a,
            .conn = try Conn.dial(a, data_dir),
        };
    }

    pub fn close(self: *V2Client) void {
        self.conn.close(self.allocator);
    }

    pub const CallReply = struct {
        codec: frame.Codec,
        flags: frame.Flags,
        body: []u8,
        is_error: bool,

        pub fn deinit(self: CallReply, a: Allocator) void {
            a.free(self.body);
        }
    };

    /// Synchronous call over the persistent v2 connection (zero re-dial, zero JSON wrapper).
    pub fn call(self: *V2Client, method: []const u8, command_id: []const u8, params: []const u8, timeout_ms: u32) !CallReply {
        const sid = self.next_stream_id;
        self.next_stream_id +%= 1;
        if (self.next_stream_id == 0) self.next_stream_id = 1;

        const req_body = try (frame.V2Request{
            .method = method,
            .command_id = command_id,
            .timeout_ms = timeout_ms,
            .params = params,
        }).encodeAlloc(self.allocator);
        defer self.allocator.free(req_body);

        try self.conn.writeV2Frame(self.allocator, .{
            .kind = .req,
            .codec = .json,
            .stream_id = sid,
            .body_len = @intCast(req_body.len),
        }, req_body);

        while (true) {
            const msg = try self.conn.readV2Frame(self.allocator);
            if (msg.header.stream_id != sid) continue; // skip interleaved pushes on sync call
            switch (msg.header.kind) {
                .res_ok => return .{
                    .codec = msg.header.codec,
                    .flags = msg.header.flags,
                    .body = try self.allocator.dupe(u8, msg.body),
                    .is_error = false,
                },
                .res_err => return .{
                    .codec = msg.header.codec,
                    .flags = msg.header.flags,
                    .body = try self.allocator.dupe(u8, msg.body),
                    .is_error = true,
                },
                else => continue,
            }
        }
    }
};

/// One-shot v1 compatibility client (used by CLI / fallback paths against legacy Go daemon).
pub fn callV1(a: Allocator, data_dir: []const u8, method: []const u8, command_id: []const u8, params_json: []const u8, timeout_ms: u32) !std.json.Parsed(proto.V1Response) {
    var conn = try Conn.dial(a, data_dir);
    defer conn.close(a);

    var req_id_bytes: [16]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().randomSecure(&req_id_bytes) catch {
        @memset(&req_id_bytes, 0x5A);
    };
    const req_id = std.fmt.bytesToHex(req_id_bytes, .lower);

    const payload = try std.json.Stringify.valueAlloc(a, proto.V1Request{
        .version = 1,
        .request_id = &req_id,
        .command_id = command_id,
        .method = method,
        .params = .{ .bytes = if (params_json.len == 0) "null" else params_json },
        .timeout_ms = timeout_ms,
    }, .{});
    defer a.free(payload);

    try conn.writeV1Frame(a, payload);
    const reply_bytes = try conn.readV1Frame(a);
    return proto.parse(proto.V1Response, a, reply_bytes);
}

test "Windows closing a listener wakes a pending accept with no client" {
    if (!is_windows) return error.SkipZigTest;
    const io = std.Io.Threaded.global_single_threaded.io();
    var name: [80]u8 = undefined;
    const dir = try std.fmt.bufPrint(&name, "kephal-close-test-{d}", .{std.Io.Clock.awake.now(io).nanoseconds});
    var listener = try Listener.bind(std.testing.allocator, dir);
    defer listener.close();
    const Waiter = struct {
        fn run(ln: *Listener, closed: *bool) void {
            var conn = ln.accept() catch |err| {
                closed.* = err == error.Closed;
                return;
            };
            conn.close(std.testing.allocator);
        }
    };
    var closed = false;
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{ &listener, &closed });
    for (0..200) |_| {
        if (listener.inner.active_pipe.load(.acquire) != std.math.maxInt(usize)) break;
        io.sleep(.fromMilliseconds(1), .awake) catch break;
    }
    const waiting = listener.inner.active_pipe.load(.acquire) != std.math.maxInt(usize);
    listener.close();
    thread.join();
    try std.testing.expect(waiting and closed);
}

test "v1 and v2 dual-mode auto-sniff over single Listener" {
    if (is_windows) return;
    const a = std.testing.allocator;
    const dir = "/tmp/kephal-shared-dual-mode-test";
    var ln = try Listener.bind(a, dir);
    defer ln.close();

    const Server = struct {
        fn serve(alloc: Allocator, listener: *Listener) void {
            var served: usize = 0;
            while (served < 2) : (served += 1) {
                var c = listener.accept() catch return;
                defer c.close(alloc);
                const sniff = c.sniffPrefix() catch return;
                switch (sniff.version) {
                    .v1 => {
                        const raw = c.readV1BodyWithPrefix(alloc, &sniff.first4) catch return;
                        const parsed = proto.parse(proto.V1Request, alloc, raw) catch return;
                        defer parsed.deinit();
                        const res = std.json.Stringify.valueAlloc(alloc, proto.V1Response{
                            .version = 1,
                            .request_id = parsed.value.request_id,
                            .result = .{ .bytes = "{\"ok\":true}" },
                        }, .{}) catch return;
                        defer alloc.free(res);
                        c.writeV1Frame(alloc, res) catch return;
                    },
                    .v2 => {
                        var first_prefix: ?[4]u8 = sniff.first4;
                        while (true) {
                            const f = c.readV2FrameWithPrefix(alloc, first_prefix) catch break;
                            first_prefix = null;
                            const req = frame.V2Request.decode(f.body) catch break;
                            c.writeV2Frame(alloc, .{
                                .kind = .res_ok,
                                .codec = .json,
                                .stream_id = f.header.stream_id,
                                .body_len = 0,
                            }, req.method) catch break;
                        }
                    },
                }
            }
        }
    };

    const t = try std.Thread.spawn(.{}, Server.serve, .{ a, &ln });

    // 1. Test legacy v1 request
    const r1 = try callV1(a, dir, "ping", "", "null", 5000);
    defer r1.deinit();
    try std.testing.expectEqualStrings("{\"ok\":true}", r1.value.result.bytes);

    // 2. Test persistent v2 connection executing 2 calls with ZERO reconnect!
    {
        var v2 = try V2Client.connect(a, dir);
        defer v2.close();
        const r2a = try v2.call("ping", "", "null", 5000);
        defer r2a.deinit(a);
        try std.testing.expectEqualStrings("ping", r2a.body);

        const r2b = try v2.call("snapshot", "", "{}", 5000);
        defer r2b.deinit(a);
        try std.testing.expectEqualStrings("snapshot", r2b.body);
    }
    t.join();
}
