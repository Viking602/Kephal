//! Persistent binary-framed IPC v2 connection per worker lane.
//!
//! Eliminates per-request Named Pipe / Unix socket handshakes, process SID
//! lookups, SHA-256 endpoint hashing, secure nonce generation, JSON validation
//! scans, and outer V1Request/V1Response JSON envelope marshaling.
//!
//! Keeps stop-aware cancellation (`Stop` + `CancelIoEx` on Windows, bounded
//! `poll` on POSIX) so UI shutdown never hangs behind an in-flight RPC or
//! long-poll `events` call.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const framing = @import("framing.zig");
const pipe = @import("windows_pipe.zig");
const unix = @import("unix_socket.zig");
const Allocator = std.mem.Allocator;

const is_win = builtin.os.tag == .windows;
pub const Stop = if (is_win) pipe.Stop else unix.Stop;

const max_retained_buf: usize = 512 * 1024;

/// Methods that are guaranteed side-effect-free reads and safe to retry once
/// if an idle persistent pipe/socket was closed by the daemon before delivery.
fn isIdempotentRead(method: []const u8) bool {
    const reads = [_][]const u8{
        "ping",
        "snapshot",
        "events",
        "history",
        "thread.markers",
        "settings.get",
        "usage.stats",
        "storage.stats",
        "probe",
        "providers.quotas",
        "providers.oauth.status",
        "runtime.auth.status",
        "runtime.install.status",
        "computer.status",
        "computer.list_tools",
        "computer.install.status",
        "computer.check_update",
        "extensions.get",
        "extensions.market",
        "extensions.pi_market.search",
        "sandbox.config.get",
        "cli.config.get",
        "relay.status",
        "updater.status",
        "board.list",
        "bot.state",
        "dag.studio.get",
        "dag.run.list",
        "files",
        "file",
        "changes",
        "diff",
        "git.branches",
        "git.log",
        "github.pr.list",
        "github.issue.list",
        "github.pr.detail",
        "github.issue.detail",
        "github.prs",
        "github.issues",
        "github.pr.get",
        "github.issue.get",
    };
    for (reads) |name| {
        if (std.mem.eql(u8, method, name)) return true;
    }
    return false;
}

fn isDisconnectError(err: anyerror) bool {
    return switch (err) {
        error.PipeClosed, error.EndOfStream, error.BrokenPipe, error.IoReadFailed, error.IoWriteFailed => true,
        else => false,
    };
}

pub const PersistentConn = struct {
    allocator: Allocator,
    io: std.Io,
    data_dir: []const u8,
    stop: ?*const Stop = null,
    wide_path: if (is_win) ?[:0]u16 else void = if (is_win) null else {},
    sock_path: if (!is_win) ?[]u8 else void = if (!is_win) null else {},
    handle: if (is_win) ?pipe.Handle else std.c.fd_t = if (is_win) null else -1,
    io_event: if (is_win) ?pipe.Handle else void = if (is_win) null else {},
    peer_pid: ?u32 = null,
    next_stream_id: u32 = 1,
    write_buf: std.ArrayList(u8) = .empty,
    read_buf: std.ArrayList(u8) = .empty,

    pub fn init(a: Allocator, io: std.Io, data_dir: []const u8, stop: ?*const Stop) PersistentConn {
        return .{
            .allocator = a,
            .io = io,
            .data_dir = data_dir,
            .stop = stop,
        };
    }

    pub fn deinit(self: *PersistentConn) void {
        self.disconnect();
        if (is_win) {
            if (self.io_event) |ev| {
                pipe.closeHandle(ev);
                self.io_event = null;
            }
            if (self.wide_path) |wp| {
                self.allocator.free(wp);
                self.wide_path = null;
            }
        } else {
            if (self.sock_path) |sp| {
                self.allocator.free(sp);
                self.sock_path = null;
            }
        }
        self.write_buf.deinit(self.allocator);
        self.read_buf.deinit(self.allocator);
    }

    pub fn isOpen(self: *const PersistentConn) bool {
        return if (is_win) self.handle != null else self.handle >= 0;
    }

    pub fn disconnect(self: *PersistentConn) void {
        if (is_win) {
            if (self.handle) |h| {
                pipe.closeHandle(h);
                self.handle = null;
            }
        } else {
            if (self.handle >= 0) {
                shared.transport_unix.closeFd(self.handle);
                self.handle = -1;
            }
        }
        self.peer_pid = null;
    }

    fn nowMs(self: *const PersistentConn) u64 {
        if (is_win) return pipe.tickMs();
        const ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        return if (ms > 0) @intCast(ms) else 0;
    }

    fn connect(self: *PersistentConn, deadline: u64) !void {
        if (self.isOpen()) return;
        if (is_win) {
            if (self.wide_path == null) {
                self.wide_path = try pipe.pipePathWide(self.allocator, self.data_dir);
            }
            if (self.io_event == null) {
                self.io_event = try pipe.createEvent();
            }
            const h = try pipe.openPipe(self.wide_path.?.ptr, deadline, self.stop);
            self.handle = h;
            self.peer_pid = pipe.serverPid(h);
        } else {
            if (self.stop) |flag| if (flag.isSet()) return error.Canceled;
            if (self.sock_path == null) {
                self.sock_path = try shared.transport_unix.socketPath(
                    self.allocator,
                    shared.transport_unix.currentUid(),
                    self.data_dir,
                );
            }
            const fd = try shared.transport_unix.dial(self.allocator, self.data_dir);
            self.handle = fd;
            self.peer_pid = shared.transport_unix.queryPeerPid(fd);
        }
    }

    fn writeAll(self: *PersistentConn, data: []const u8, deadline: u64) !void {
        if (is_win) {
            try pipe.transferData(true, self.handle.?, self.io_event.?, data, deadline, self.stop);
        } else {
            var pos: usize = 0;
            while (pos < data.len) {
                try self.waitPosix(false, deadline);
                const rc = std.c.send(self.handle, data[pos..].ptr, data.len - pos, std.c.MSG.NOSIGNAL);
                if (rc < 0) {
                    const e = std.c._errno().*;
                    if (e == @backingInt(std.c.E.INTR)) continue;
                    return error.IoWriteFailed;
                }
                if (rc == 0) return error.BrokenPipe;
                pos += @intCast(rc);
            }
        }
    }

    fn readExact(self: *PersistentConn, buf: []u8, deadline: u64) !void {
        if (is_win) {
            try pipe.transferData(false, self.handle.?, self.io_event.?, buf, deadline, self.stop);
        } else {
            var pos: usize = 0;
            while (pos < buf.len) {
                try self.waitPosix(true, deadline);
                const rc = std.c.read(self.handle, buf[pos..].ptr, buf.len - pos);
                if (rc < 0) {
                    const e = std.c._errno().*;
                    if (e == @backingInt(std.c.E.INTR)) continue;
                    return error.IoReadFailed;
                }
                if (rc == 0) return error.EndOfStream;
                pos += @intCast(rc);
            }
        }
    }

    fn waitPosix(self: *const PersistentConn, reading: bool, deadline: u64) !void {
        if (is_win) return;
        while (true) {
            if (self.stop) |flag| if (flag.isSet()) return error.Canceled;
            const now = self.nowMs();
            if (now >= deadline) return error.Timeout;
            const rem = deadline - now;
            const slice_ms: c_int = @intCast(@min(rem, if (self.stop != null) @as(u64, 50) else @as(u64, 1000)));
            var fds = [1]std.c.pollfd{.{
                .fd = self.handle,
                .events = if (reading) std.c.POLL.IN else std.c.POLL.OUT,
                .revents = 0,
            }};
            const rc = std.c.poll(&fds, 1, slice_ms);
            if (rc > 0) return;
            if (rc < 0) {
                const e = std.c._errno().*;
                if (e == @backingInt(std.c.E.INTR)) continue;
                return if (reading) error.IoReadFailed else error.IoWriteFailed;
            }
        }
    }

    fn encodeRequestIntoWriteBuf(
        self: *PersistentConn,
        stream_id: u32,
        method: []const u8,
        command_id: []const u8,
        params_json: []const u8,
        timeout_ms: u32,
    ) !void {
        if (method.len > std.math.maxInt(u16) or command_id.len > std.math.maxInt(u16)) {
            return error.InvalidFrameSize;
        }
        const body_len = 8 + method.len + command_id.len + params_json.len;
        if (body_len > shared.frame.max_frame) return error.InvalidFrameSize;
        const total = shared.frame.header_size + body_len;
        self.write_buf.clearRetainingCapacity();
        try self.write_buf.resize(self.allocator, total);
        const hdr = (shared.frame.Header{
            .kind = .req,
            .codec = .json,
            .stream_id = stream_id,
            .body_len = @intCast(body_len),
        }).encode();
        const dst = self.write_buf.items;
        @memcpy(dst[0..shared.frame.header_size], &hdr);
        var pos: usize = shared.frame.header_size;
        std.mem.writeInt(u16, dst[pos..][0..2], @intCast(method.len), .little);
        std.mem.writeInt(u16, dst[pos + 2 ..][0..2], @intCast(command_id.len), .little);
        std.mem.writeInt(u32, dst[pos + 4 ..][0..4], @max(1000, timeout_ms), .little);
        pos += 8;
        @memcpy(dst[pos..][0..method.len], method);
        pos += method.len;
        @memcpy(dst[pos..][0..command_id.len], command_id);
        pos += command_id.len;
        @memcpy(dst[pos..][0..params_json.len], params_json);
    }

    fn trimBuffers(self: *PersistentConn) void {
        if (self.write_buf.capacity > max_retained_buf) {
            self.write_buf.shrinkAndFree(self.allocator, 0);
        } else {
            self.write_buf.clearRetainingCapacity();
        }
        if (self.read_buf.capacity > max_retained_buf) {
            self.read_buf.shrinkAndFree(self.allocator, 0);
        } else {
            self.read_buf.clearRetainingCapacity();
        }
    }

    /// Execute one RPC over the persistent binary IPC v2 connection.
    /// Automatically opens on first use, reuses the live handle across calls,
    /// and retries once on stale-pipe disconnect for idempotent reads or
    /// command-ID-deduplicated mutations.
    pub fn call(
        self: *PersistentConn,
        a: Allocator,
        method: []const u8,
        command_id: []const u8,
        params_json: []const u8,
        timeout_ms: u32,
    ) !framing.CallResult {
        if (self.data_dir.len == 0 or timeout_ms == 0) return error.InvalidArgument;
        if (params_json.len > shared.frame.max_frame) return error.InvalidFrameSize;
        const can_retry = command_id.len > 0 or isIdempotentRead(method);
        const deadline = self.nowMs() + timeout_ms;

        var attempt: u8 = 0;
        while (attempt < 2) : (attempt += 1) {
            const reused = self.isOpen();
            if (!reused) {
                try self.connect(deadline);
            }
            const stream_id = self.next_stream_id;
            self.next_stream_id = if (stream_id == std.math.maxInt(u32)) 1 else stream_id + 1;

            try self.encodeRequestIntoWriteBuf(stream_id, method, command_id, params_json, timeout_ms);
            defer self.trimBuffers();

            self.writeAll(self.write_buf.items, deadline) catch |err| {
                self.disconnect();
                if (attempt == 0 and reused and can_retry and isDisconnectError(err)) continue;
                return err;
            };

            const reply = self.readResponse(a, stream_id, deadline) catch |err| {
                self.disconnect();
                if (attempt == 0 and reused and can_retry and isDisconnectError(err)) continue;
                return err;
            };
            return reply;
        }
        unreachable;
    }

    fn readResponse(self: *PersistentConn, a: Allocator, stream_id: u32, deadline: u64) !framing.CallResult {
        while (true) {
            var hdr_bytes: [shared.frame.header_size]u8 = undefined;
            try self.readExact(&hdr_bytes, deadline);
            const hdr = try shared.frame.Header.decode(&hdr_bytes);
            // For a full conversation (or another large reply), receive into
            // the result's own arena. The worker can transfer this allocation
            // to the view cache without doubling the peak or retaining a
            // large scratch buffer on the connection.
            if (hdr.stream_id == stream_id and hdr.kind == .res_ok and
                (hdr.codec == .raw_bytes or hdr.body_len > max_retained_buf))
            {
                var result = try framing.fromV2(a, hdr.codec, false, "", self.peer_pid);
                errdefer result.deinit();
                const body = try result.response.arena.allocator().alloc(u8, hdr.body_len);
                if (body.len > 0) try self.readExact(body, deadline);
                result.response.value.result.bytes = body;
                return result;
            }
            self.read_buf.clearRetainingCapacity();
            try self.read_buf.resize(self.allocator, hdr.body_len);
            if (hdr.body_len > 0) {
                try self.readExact(self.read_buf.items, deadline);
            }
            if (hdr.stream_id != stream_id) continue;
            switch (hdr.kind) {
                .res_ok => return framing.fromV2(a, hdr.codec, false, self.read_buf.items, self.peer_pid),
                .res_err => return framing.fromV2(a, hdr.codec, true, self.read_buf.items, self.peer_pid),
                .push_delta, .ping, .pong => continue,
                else => return error.InvalidFrameKind,
            }
        }
    }

    pub fn typed(
        self: *PersistentConn,
        comptime T: type,
        a: Allocator,
        method: []const u8,
        command_id: []const u8,
        params: anytype,
        timeout_ms: u32,
    ) !std.json.Parsed(T) {
        const encoded = try std.json.Stringify.valueAlloc(a, params, .{ .emit_null_optional_fields = false });
        defer a.free(encoded);
        const result = try self.call(a, method, command_id, encoded, timeout_ms);
        defer result.deinit();
        return result.decode(T, a);
    }
};
