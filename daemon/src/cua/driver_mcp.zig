//! Persistent MCP stdio client pool for the computer-use driver (`<driver> mcp`).
//! Keeps one long-lived `cua-driver mcp` child process per Kephal thread so driver-side
//! session state (`snapshot_id`, `element_token`, `since:"latest"`, agent cursor overlay)
//! and cached `tools/list` schemas persist across tool calls (matching Cindy's `computer.ts`
//! and Go `internal/cua/pool.go`).
//!
//! Safety guarantees:
//! - Read-only calls automatically reconnect once on transport disconnect.
//! - Write calls evict the broken session and return `error.ActionOutcomeUnknown`
//!   without replaying the action.
//! - `closeSession` / `closeAll` cleanly terminate parked driver processes on disable or shutdown.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const Error = error{
    DriverTimeout,
    DriverClosed,
    DriverProtocol,
    ActionOutcomeUnknown,
};

const max_pooled_sessions: usize = 8;
const handshake_timeout_ms: i64 = 15_000;
const tools_list_timeout_ms: i64 = 5_000;

/// One-shot helper kept for standalone unit tests: starts `<bin> mcp`, runs `initialize`
/// and a single `tools/call`, then stops the driver process.
pub fn callToolAlloc(a: Allocator, bin: []const u8, name: []const u8, args_json: []const u8, timeout_ms: i64) ![]u8 {
    const io = @import("../workspace/workspace.zig").sharedProcIo();
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "mcp" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
    defer child.kill(io);
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + timeout_ms;
    var reader: LineReader = .{ .io = io, .file = child.stdout.?, .deadline = deadline };
    defer reader.buf.deinit(a);
    const stdin = child.stdin.?;

    try stdin.writeStreamingAll(io,
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"kephal","version":"0.2.0"}}}
    ++ "\n");
    const init = try reader.awaitResponse(a, 1);
    a.free(init);
    try stdin.writeStreamingAll(io, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n");

    const name_json = try std.json.Stringify.valueAlloc(a, name, .{});
    defer a.free(name_json);
    const call = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{{\"name\":{s},\"arguments\":{s}}}}}\n", .{ name_json, args_json });
    defer a.free(call);
    try stdin.writeStreamingAll(io, call);
    return reader.awaitResponse(a, 2);
}

// ── Persistent Per-Session Driver Pool ───────────────────────────────────────

pub const DriverSession = struct {
    key: []u8,
    bin: []u8,
    gen: u64,
    invalidated: bool = false,
    io: std.Io,
    child: std.process.Child,
    buf: std.ArrayList(u8) = .empty,
    next_id: i64 = 2,
    /// Cached JSON string of the driver's `tools/list` result (`{"tools":[...]}`), or empty if skipped.
    tools_list_json: []u8 = &.{},
    // Ownership lasts for the session. Only the creating turn may preview the display.
    display_ids: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    preview_epoch: u64 = 0,
    preview_windows: std.ArrayList(u32) = .empty,

    // The desktop can read ownership while a tool has the session checked out.
    pub fn reserveDisplay(self: *DriverSession) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        pool_mu.lockUncancelable(io);
        defer pool_mu.unlock(io);
        try self.display_ids.ensureUnusedCapacity(std.heap.page_allocator, 1);
    }

    pub fn recordDisplay(self: *DriverSession, id: u32, epoch: ?u64) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        pool_mu.lockUncancelable(io);
        defer pool_mu.unlock(io);
        if (epoch) |value| {
            self.display_ids.putAssumeCapacity(id, value);
            if (value != self.preview_epoch) {
                self.preview_windows.clearRetainingCapacity();
                self.preview_epoch = value;
            }
        } else {
            _ = self.display_ids.remove(id);
            if (self.display_ids.count() == 0) self.preview_windows.clearRetainingCapacity();
        }
    }

    pub fn recordPreviewWindow(self: *DriverSession, epoch: u64, id: u32) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        pool_mu.lockUncancelable(io);
        defer pool_mu.unlock(io);
        if (epoch == 0 or epoch != self.preview_epoch or self.display_ids.count() == 0 or
            std.mem.indexOfScalar(u32, self.preview_windows.items, id) != null) return false;
        // The tool already succeeded. A preview failure must not cause an action retry.
        self.preview_windows.append(std.heap.page_allocator, id) catch return false;
        return true;
    }

    fn start(key: []const u8, bin: []const u8, gen: u64) !*DriverSession {
        const pa = std.heap.page_allocator;
        const io = @import("../workspace/workspace.zig").sharedProcIo();
        const key_dup = try pa.dupe(u8, key);
        errdefer pa.free(key_dup);
        const bin_dup = try pa.dupe(u8, bin);
        errdefer pa.free(bin_dup);

        var child = try std.process.spawn(io, .{
            .argv = &.{ bin, "mcp" },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            .create_no_window = true,
        });
        errdefer child.kill(io);

        const sess = try pa.create(DriverSession);
        errdefer pa.destroy(sess);
        sess.* = .{
            .key = key_dup,
            .bin = bin_dup,
            .gen = gen,
            .io = io,
            .child = child,
        };
        errdefer {
            sess.buf.deinit(pa);
            if (sess.tools_list_json.len > 0) pa.free(sess.tools_list_json);
        }

        const stdin = sess.child.stdin orelse return Error.DriverClosed;
        try stdin.writeStreamingAll(io,
            \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"kephal","version":"0.2.0"}}}
        ++ "\n");
        const init_res = try sess.awaitResponse(pa, 1, handshake_timeout_ms);
        defer pa.free(init_res);
        try stdin.writeStreamingAll(io, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n");

        // Query `tools/list` when the driver advertises tools capability so the facade
        // can adapt arguments to the exact installed driver schema (`additionalProperties:false`).
        if (initAdvertisesTools(pa, init_res)) {
            const list_id = sess.next_id;
            sess.next_id += 1;
            const req = try std.fmt.allocPrint(pa, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/list\",\"params\":{{}}}}\n", .{list_id});
            defer pa.free(req);
            if (stdin.writeStreamingAll(io, req)) |_| {
                if (sess.awaitResponse(pa, list_id, tools_list_timeout_ms)) |list_json| {
                    sess.tools_list_json = list_json;
                } else |_| {}
            } else |_| {}
        }

        return sess;
    }

    pub fn toolsListJson(self: *const DriverSession) []const u8 {
        return self.tools_list_json;
    }

    /// Run one `tools/call` on this live session.
    pub fn callToolAlloc(self: *DriverSession, out_a: Allocator, name: []const u8, args_json: []const u8, timeout_ms: i64) ![]u8 {
        const stdin = self.child.stdin orelse return Error.DriverClosed;
        const req_id = self.next_id;
        self.next_id += 1;

        const name_json = try std.json.Stringify.valueAlloc(out_a, name, .{});
        defer out_a.free(name_json);
        const call = try std.fmt.allocPrint(
            out_a,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":{s},\"arguments\":{s}}}}}\n",
            .{ req_id, name_json, args_json },
        );
        defer out_a.free(call);
        stdin.writeStreamingAll(self.io, call) catch return Error.DriverClosed;
        return self.awaitResponse(out_a, req_id, timeout_ms);
    }

    fn awaitResponse(self: *DriverSession, out_a: Allocator, id: i64, timeout_ms: i64) ![]u8 {
        const pa = std.heap.page_allocator;
        const stdout = self.child.stdout orelse return Error.DriverClosed;
        const deadline = std.Io.Clock.awake.now(self.io).toMilliseconds() + timeout_ms;
        while (true) {
            const line = try nextLineFromBuf(self.io, stdout, pa, &self.buf, deadline);
            defer pa.free(line);
            const parsed = std.json.parseFromSlice(std.json.Value, pa, line, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const o = parsed.value.object;
            const got = o.get("id") orelse continue;
            if (got != .integer or got.integer != id) continue;
            if (o.get("result")) |r| return std.json.Stringify.valueAlloc(out_a, r, .{});
            if (o.get("error")) |e| {
                const enc = try std.json.Stringify.valueAlloc(out_a, e, .{});
                defer out_a.free(enc);
                return std.fmt.allocPrint(out_a, "{{\"isError\":true,\"error\":{s}}}", .{enc});
            }
            return Error.DriverProtocol;
        }
    }

    pub fn destroy(self: *DriverSession) void {
        unregisterActiveSession(self);
        const pa = std.heap.page_allocator;
        if (self.child.stdin) |*in_f| {
            in_f.close(self.io);
            self.child.stdin = null;
        }
        self.child.kill(self.io);
        self.buf.deinit(pa);
        self.display_ids.deinit(pa);
        self.preview_windows.deinit(pa);
        if (self.tools_list_json.len > 0) pa.free(self.tools_list_json);
        pa.free(self.key);
        pa.free(self.bin);
        pa.destroy(self);
    }
};

fn initAdvertisesTools(a: Allocator, init_res_json: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, a, init_res_json, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const caps = parsed.value.object.get("capabilities") orelse return false;
    if (caps != .object) return false;
    return caps.object.get("tools") != null;
}

const StartingSession = struct {
    key: []const u8,
    closed: bool = false,
};

var pool_mu: std.Io.Mutex = .init;
var pool_sessions: std.ArrayList(*DriverSession) = .empty;
var active_sessions: std.ArrayList(*DriverSession) = .empty;
var starting_sessions: std.ArrayList(*StartingSession) = .empty;
var pool_gen: u64 = 1;

/// GUI only. Never start or check out a driver to discover previews.
pub fn displayIdsAlloc(a: Allocator, thread: []const u8, epoch: u64, windows: *std.ArrayList(u32)) ![]u32 {
    if (thread.len == 0 or epoch == 0) return &.{};
    const io = std.Io.Threaded.global_single_threaded.io();
    pool_mu.lockUncancelable(io);
    defer pool_mu.unlock(io);
    var ids: std.ArrayList(u32) = .empty;
    errdefer ids.deinit(a);
    for ([_][]*DriverSession{ pool_sessions.items, active_sessions.items }) |sessions| {
        for (sessions) |s| {
            if (s.invalidated or s.gen != pool_gen or !std.mem.eql(u8, s.key, thread)) continue;
            const before = ids.items.len;
            var it = s.display_ids.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* == epoch) try ids.append(a, entry.key_ptr.*);
            }
            if (ids.items.len != before and s.preview_epoch == epoch) try windows.appendSlice(a, s.preview_windows.items);
        }
    }
    return ids.toOwnedSlice(a);
}

fn removeSessionPtr(list: *std.ArrayList(*DriverSession), target: *DriverSession) void {
    for (list.items, 0..) |s, i| {
        if (s == target) {
            _ = list.orderedRemove(i);
            return;
        }
    }
}

fn removeStartingPtr(target: *StartingSession) void {
    for (starting_sessions.items, 0..) |st, i| {
        if (st == target) {
            _ = starting_sessions.orderedRemove(i);
            return;
        }
    }
}

fn unregisterActiveSession(sess: *DriverSession) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    pool_mu.lockUncancelable(io);
    defer pool_mu.unlock(io);
    removeSessionPtr(&active_sessions, sess);
}

fn canonicalSessionKey(raw: []const u8) []const u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    return if (t.len > 0) t else "__default__";
}

/// Checkout an existing parked session for `(session_key, bin)`, or start a fresh one.
/// Caller owns the returned session exclusively until passing it back to `checkin` or `destroy`.
pub fn checkoutSession(session_key: []const u8, bin: []const u8) !*DriverSession {
    const key = canonicalSessionKey(session_key);
    const io = std.Io.Threaded.global_single_threaded.io();
    var stale: ?*DriverSession = null;
    var starting: StartingSession = .{ .key = key };
    var starting_registered = false;
    const gen: u64 = blk: {
        pool_mu.lockUncancelable(io);
        defer pool_mu.unlock(io);
        var i: usize = 0;
        while (i < pool_sessions.items.len) : (i += 1) {
            const s = pool_sessions.items[i];
            if (std.mem.eql(u8, s.key, key)) {
                _ = pool_sessions.orderedRemove(i);
                if (std.mem.eql(u8, s.bin, bin)) {
                    active_sessions.append(std.heap.page_allocator, s) catch {
                        s.invalidated = true;
                    };
                    return s;
                }
                stale = s;
                break;
            }
        }
        starting_sessions.append(std.heap.page_allocator, &starting) catch {
            starting.closed = true;
        };
        starting_registered = !starting.closed;
        break :blk pool_gen;
    };
    defer if (starting_registered) {
        pool_mu.lockUncancelable(io);
        defer pool_mu.unlock(io);
        removeStartingPtr(&starting);
    };
    if (stale) |s| s.destroy();
    const sess = try DriverSession.start(key, bin, gen);
    {
        pool_mu.lockUncancelable(io);
        defer pool_mu.unlock(io);
        if (starting_registered) {
            removeStartingPtr(&starting);
            starting_registered = false;
        }
        if (starting.closed) sess.invalidated = true;
        active_sessions.append(std.heap.page_allocator, sess) catch {
            sess.invalidated = true;
        };
    }
    return sess;
}

/// Return a healthy session to the pool (destroying it instead if `closeSession`/`closeAll` ran meanwhile).
pub fn checkinSession(sess: *DriverSession) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var evicted: ?*DriverSession = null;
    {
        pool_mu.lockUncancelable(io);
        defer pool_mu.unlock(io);
        removeSessionPtr(&active_sessions, sess);
        if (sess.gen != pool_gen or sess.invalidated) {
            evicted = sess;
        } else {
            // Drop any duplicate entry for the same key.
            var i: usize = 0;
            while (i < pool_sessions.items.len) {
                if (std.mem.eql(u8, pool_sessions.items[i].key, sess.key)) {
                    evicted = pool_sessions.orderedRemove(i);
                    break;
                }
                i += 1;
            }
            if (pool_sessions.items.len >= max_pooled_sessions and evicted == null) {
                evicted = pool_sessions.orderedRemove(0);
            }
            pool_sessions.append(std.heap.page_allocator, sess) catch {
                evicted = sess;
            };
        }
    }
    if (evicted) |e| e.destroy();
}

/// Close and terminate any parked driver session for `session_key`, and invalidate
/// any currently checked-out or starting session so it is destroyed on check-in.
pub fn closeSession(session_key: []const u8) void {
    const key = canonicalSessionKey(session_key);
    const io = std.Io.Threaded.global_single_threaded.io();
    var found: [max_pooled_sessions + 4]*DriverSession = undefined;
    var count: usize = 0;
    {
        pool_mu.lockUncancelable(io);
        defer pool_mu.unlock(io);
        var i: usize = 0;
        while (i < pool_sessions.items.len) {
            if (std.mem.eql(u8, pool_sessions.items[i].key, key)) {
                const s = pool_sessions.orderedRemove(i);
                if (count < found.len) {
                    found[count] = s;
                    count += 1;
                }
                continue;
            }
            i += 1;
        }
        for (active_sessions.items) |s| {
            if (std.mem.eql(u8, s.key, key)) s.invalidated = true;
        }
        for (starting_sessions.items) |st| {
            if (std.mem.eql(u8, st.key, key)) st.closed = true;
        }
    }
    for (found[0..count]) |s| s.destroy();
}

/// Close and terminate all parked driver sessions and invalidate any currently checked-out ones.
pub fn closeAll() void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var to_kill: [max_pooled_sessions + 4]*DriverSession = undefined;
    var count: usize = 0;
    {
        pool_mu.lockUncancelable(io);
        defer pool_mu.unlock(io);
        pool_gen +%= 1;
        for (active_sessions.items) |s| s.invalidated = true;
        for (starting_sessions.items) |st| st.closed = true;
        for (pool_sessions.items) |s| {
            if (count < to_kill.len) {
                to_kill[count] = s;
                count += 1;
            }
        }
        pool_sessions.clearRetainingCapacity();
    }
    for (to_kill[0..count]) |s| s.destroy();
}

/// The caller keeps the session for any readback, and destroys it on error.
/// A reconnect shares the original deadline and cannot replay a write.
pub fn callWithRetryAlloc(
    session: **DriverSession,
    a: Allocator,
    name: []const u8,
    args_json: []const u8,
    read_only: bool,
    deadline: i64,
) ![]u8 {
    const sess = session.*;
    const remaining = deadline - std.Io.Clock.awake.now(sess.io).toMilliseconds();
    if (remaining <= 0) return Error.DriverTimeout;
    return sess.callToolAlloc(a, name, args_json, remaining) catch |err| {
        if (!read_only) return switch (err) {
            Error.DriverClosed, Error.DriverTimeout, Error.DriverProtocol => Error.ActionOutcomeUnknown,
            else => err,
        };
        if (err != Error.DriverClosed and err != Error.DriverTimeout) return err;
        if (std.Io.Clock.awake.now(sess.io).toMilliseconds() >= deadline) return err;
        const io = std.Io.Threaded.global_single_threaded.io();
        var starting: StartingSession = .{ .key = sess.key };
        var starting_registered = false;
        {
            pool_mu.lockUncancelable(io);
            defer pool_mu.unlock(io);
            starting_sessions.append(std.heap.page_allocator, &starting) catch {
                starting.closed = true;
            };
            starting_registered = !starting.closed;
        }
        defer if (starting_registered) {
            pool_mu.lockUncancelable(io);
            defer pool_mu.unlock(io);
            removeStartingPtr(&starting);
        };
        const retry = try DriverSession.start(sess.key, sess.bin, sess.gen);
        {
            pool_mu.lockUncancelable(io);
            defer pool_mu.unlock(io);
            if (starting_registered) {
                removeStartingPtr(&starting);
                starting_registered = false;
            }
            if (sess.invalidated or starting.closed) retry.invalidated = true;
            removeSessionPtr(&active_sessions, sess);
            active_sessions.append(std.heap.page_allocator, retry) catch {
                retry.invalidated = true;
            };
        }
        sess.destroy();
        session.* = retry;
        const left = deadline - std.Io.Clock.awake.now(retry.io).toMilliseconds();
        if (left <= 0) return Error.DriverTimeout;
        return retry.callToolAlloc(a, name, args_json, left);
    };
}

// ── Line Reader Helpers ──────────────────────────────────────────────────────

fn nextLineFromBuf(io: std.Io, file: std.Io.File, buf_a: Allocator, buf: *std.ArrayList(u8), deadline: i64) ![]u8 {
    var scanned: usize = 0;
    while (true) {
        if (std.mem.findScalarPos(u8, buf.items, scanned, '\n')) |nl| {
            if (nl > @import("shared").frame.max_frame) return Error.DriverProtocol;
            const line = try buf_a.dupe(u8, std.mem.trim(u8, buf.items[0..nl], " \t\r"));
            const rest = buf.items.len - (nl + 1);
            std.mem.copyForwards(u8, buf.items[0..rest], buf.items[nl + 1 ..]);
            buf.shrinkRetainingCapacity(rest);
            return line;
        }
        scanned = buf.items.len;
        if (scanned > @import("shared").frame.max_frame) return Error.DriverProtocol;
        const now = std.Io.Clock.awake.now(io).toMilliseconds();
        if (now >= deadline) return Error.DriverTimeout;
        var chunk: [16384]u8 = undefined;
        const got = if (builtin.os.tag == .windows) blk: {
            const op = io.operateTimeout(.{ .file_read_streaming = .{ .file = file, .data = &.{&chunk} } }, .{
                .duration = .{ .raw = .fromMilliseconds(deadline - now), .clock = .awake },
            }) catch |err| return if (err == error.Timeout) Error.DriverTimeout else Error.DriverClosed;
            break :blk op.file_read_streaming catch return Error.DriverClosed;
        } else blk: {
            var fds = [_]std.posix.pollfd{.{ .fd = file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const n = std.posix.poll(&fds, @intCast(@min(deadline - now, 1000))) catch return Error.DriverClosed;
            if (n == 0) continue;
            break :blk file.readStreaming(io, &.{&chunk}) catch return Error.DriverClosed;
        };
        if (got == 0) return Error.DriverClosed;
        try buf.appendSlice(buf_a, chunk[0..got]);
    }
}

const LineReader = struct {
    io: std.Io,
    file: std.Io.File,
    deadline: i64,
    buf: std.ArrayList(u8) = .empty,

    fn awaitResponse(self: *LineReader, a: Allocator, id: i64) ![]u8 {
        while (true) {
            const line = try nextLineFromBuf(self.io, self.file, a, &self.buf, self.deadline);
            defer a.free(line);
            const parsed = std.json.parseFromSlice(std.json.Value, a, line, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const o = parsed.value.object;
            const got = o.get("id") orelse continue; // a notification
            if (got != .integer or got.integer != id) continue;
            if (o.get("result")) |r| return std.json.Stringify.valueAlloc(a, r, .{});
            if (o.get("error")) |e| {
                const enc = try std.json.Stringify.valueAlloc(a, e, .{});
                defer a.free(enc);
                return std.fmt.allocPrint(a, "{{\"isError\":true,\"error\":{s}}}", .{enc});
            }
            return Error.DriverProtocol;
        }
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

test "driver MCP client runs initialize and one tools/call on a stdio driver" {
    const a = std.testing.allocator;
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = @import("../test_tmp.zig").path("driver-mcp-unit-test");
    {
        var f = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io,
            \\#!/bin/sh
            \\[ "$1" = "mcp" ] || exit 2
            \\while IFS= read -r line; do
            \\  case "$line" in
            \\    *'"id":1'*) echo '{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}' ;;
            \\    *'"get_screen_size"'*) echo '{"jsonrpc":"2.0","method":"notifications/progress"}'; echo '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"1920x1080"}]}}' ;;
            \\    *'"tools/call"'*) echo '{"jsonrpc":"2.0","id":2,"error":{"code":-32602,"message":"bad tool"}}' ;;
            \\  esac
            \\done
            \\
        );
        try f.setPermissions(io, .executable_file);
    }
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const ok = try callToolAlloc(a, path, "get_screen_size", "{}", 10_000);
    defer a.free(ok);
    try std.testing.expect(std.mem.indexOf(u8, ok, "1920x1080") != null);

    const bad = try callToolAlloc(a, path, "nope", "{}", 10_000);
    defer a.free(bad);
    try std.testing.expect(std.mem.indexOf(u8, bad, "\"isError\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, bad, "bad tool") != null);
}

test "driver MCP pool reuses one live driver process per thread and caches tools/list schemas" {
    const a = std.testing.allocator;
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = @import("../test_tmp.zig").path("driver-mcp-pool-test");
    {
        var f = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io,
            \\#!/bin/sh
            \\[ "$1" = "mcp" ] || exit 2
            \\calls=0
            \\while IFS= read -r line; do
            \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
            \\  case "$line" in
            \\    *'"method":"initialize"'*)
            \\      echo "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"capabilities\":{\"tools\":{}}}}"
            \\      ;;
            \\    *'"method":"tools/list"'*)
            \\      echo "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"tools\":[{\"name\":\"list_windows\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"on_screen_only\":{\"type\":\"boolean\"}},\"additionalProperties\":false}}]}}"
            \\      ;;
            \\    *'"method":"tools/call"'*)
            \\      calls=$((calls + 1))
            \\      echo "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"pid=$$ call=$calls\"}]}}"
            \\      ;;
            \\  esac
            \\done
            \\
        );
        try f.setPermissions(io, .executable_file);
    }
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    defer closeAll();

    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 10_000;
    {
        var first = try checkoutSession("thr-pool-1", path);
        defer checkinSession(first);
        const r1 = try callWithRetryAlloc(&first, a, "list_windows", "{}", true, deadline);
        defer a.free(r1);
        try std.testing.expect(std.mem.indexOf(u8, r1, "call=1") != null);
    }
    var sess = try checkoutSession("thr-pool-1", path);
    defer sess.destroy();
    const r2 = try callWithRetryAlloc(&sess, a, "list_windows", "{}", true, deadline);
    defer a.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "call=2") != null);

    try std.testing.expect(std.mem.indexOf(u8, sess.toolsListJson(), "on_screen_only") != null);
    sess.child.kill(sess.io);
    const fresh = try callWithRetryAlloc(&sess, a, "list_windows", "{}", true, deadline);
    defer a.free(fresh);
    try std.testing.expect(std.mem.indexOf(u8, fresh, "call=1") != null);
    sess.child.kill(sess.io);
    try std.testing.expectError(Error.ActionOutcomeUnknown, callWithRetryAlloc(&sess, a, "click", "{}", false, deadline));

    // closeSession while a session is checked out must invalidate it so checkinSession destroys it
    // instead of parking a deleted thread's driver back into the pool.
    {
        var live = try checkoutSession("thr-pool-deleted", path);
        const r3 = try callWithRetryAlloc(&live, a, "list_windows", "{}", true, deadline);
        defer a.free(r3);
        try std.testing.expect(std.mem.indexOf(u8, r3, "call=1") != null);
        closeSession("thr-pool-deleted");
        checkinSession(live);
    }
    var after_delete = try checkoutSession("thr-pool-deleted", path);
    defer after_delete.destroy();
    const r4 = try callWithRetryAlloc(&after_delete, a, "list_windows", "{}", true, deadline);
    defer a.free(r4);
    try std.testing.expect(std.mem.indexOf(u8, r4, "call=1") != null);
}
