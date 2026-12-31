//! AF_UNIX NDJSON server & dedicated-thread CEF message-pump loop.
//! Coalesces high-frequency `mouse_move` / `wheel` / `resize` bursts, adapts pump cadence
//! (`2ms` active burst / `16ms` awake idle / `50ms` hidden), and enforces `15s` reconnect
//! grace + `60s` empty idle exit.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const local_stream = shared.local_stream;
const wire = @import("wire.zig");
const platform = @import("platform.zig");
const hub_mod = @import("hub.zig");
const cef_backend = @import("cef_backend.zig");

const Allocator = std.mem.Allocator;
const ConnHandle = hub_mod.ConnHandle;
const LocalServer = local_stream.Server;

pub const default_reconnect_grace_ms: i64 = 15_000;
pub const default_empty_grace_ms: i64 = 60_000;
const max_events_per_turn: usize = 64;
const awake_active_pump_ms: i64 = 2;
const awake_idle_pump_ms: i64 = 16;
const active_burst_window_ms: i64 = 500;
const idle_pump_ms: i64 = 50;

pub const Options = struct {
    socket_path: []const u8,
    profile_dir: []const u8,
    language: []const u8 = "",
    reconnect_grace_ms: i64 = default_reconnect_grace_ms,
    empty_grace_ms: i64 = default_empty_grace_ms,
    print_listening: bool = true,
};

const EventKind = enum(u8) {
    connected,
    disconnected,
    host,
    pump,
};

pub const LoopEvent = struct {
    kind: EventKind,
    client_id: u64 = 0,
    conn_handle: ?*ConnHandle = null,
    parsed_msg: ?std.json.Parsed(wire.HostMsg) = null,
    delay_ms: i64 = 0,

    fn deinit(self: *LoopEvent) void {
        if (self.conn_handle) |ch| {
            ch.release();
            self.conn_handle = null;
        }
        if (self.parsed_msg) |*pm| {
            pm.deinit();
            self.parsed_msg = null;
        }
    }
};

const EventQueue = struct {
    a: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    items: std.ArrayList(LoopEvent) = .empty,
    stopping: bool = false,
    readers: usize = 0,

    fn readerDone(self: *EventQueue) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.readers -= 1;
        if (self.readers == 0) self.cv.broadcast(self.io);
    }

    fn push(self: *EventQueue, ev: LoopEvent) void {
        self.mu.lockUncancelable(self.io);
        if (self.stopping) {
            self.mu.unlock(self.io);
            var copy = ev;
            copy.deinit();
            return;
        }
        // Coalesce duplicate wake-pump signals so high-frequency CEF callbacks never overflow queue.
        if (ev.kind == .pump and self.items.items.len > 0) {
            const last = &self.items.items[self.items.items.len - 1];
            if (last.kind == .pump) {
                if (ev.delay_ms < last.delay_ms) last.delay_ms = ev.delay_ms;
                self.cv.signal(self.io);
                self.mu.unlock(self.io);
                return;
            }
        }
        self.items.append(self.a, ev) catch {
            self.mu.unlock(self.io);
            var copy = ev;
            copy.deinit();
            return;
        };
        self.cv.signal(self.io);
        self.mu.unlock(self.io);
    }

    fn drainWait(self: *EventQueue, out: *std.ArrayList(LoopEvent), wait_ms: i64) !void {
        out.clearRetainingCapacity();
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.items.items.len == 0 and !self.stopping and wait_ms > 0) {
            self.cv.waitTimeout(self.io, &self.mu, .{
                .duration = .{ .raw = .fromMilliseconds(wait_ms), .clock = .awake },
            }) catch {};
        }
        const take = @min(self.items.items.len, max_events_per_turn);
        if (take > 0) {
            try out.appendSlice(self.a, self.items.items[0..take]);
            if (take == self.items.items.len) {
                self.items.clearRetainingCapacity();
            } else {
                const rem = self.items.items.len - take;
                std.mem.copyForwards(LoopEvent, self.items.items[0..rem], self.items.items[take..]);
                self.items.shrinkRetainingCapacity(rem);
            }
        }
    }

    fn deinit(self: *EventQueue) void {
        self.mu.lockUncancelable(self.io);
        self.stopping = true;
        self.cv.broadcast(self.io);
        while (self.readers != 0) self.cv.waitUncancelable(self.io, &self.mu);
        for (self.items.items) |*ev| ev.deinit();
        self.items.deinit(self.a);
        self.mu.unlock(self.io);
    }
};

fn wakePumpCallback(ctx: *anyopaque, delay_ms: i64) void {
    const q: *EventQueue = @ptrCast(@alignCast(ctx));
    q.push(.{ .kind = .pump, .delay_ms = delay_ms });
}

const AcceptCtx = struct {
    a: Allocator,
    io: std.Io,
    listener: *LocalServer,
    queue: *EventQueue,
    stopping: std.atomic.Value(bool) = .init(false),

    fn stop(self: *AcceptCtx, thread: std.Thread) void {
        self.stopping.store(true, .release);
        self.listener.stopAccepting();
        thread.join();
    }
};

const ReaderCtx = struct {
    a: Allocator,
    io: std.Io,
    client_id: u64,
    ch: *ConnHandle,
    queue: *EventQueue,
};

fn acceptLoop(ctx: *AcceptCtx) void {
    var cid: u64 = 0;
    while (!ctx.stopping.load(.acquire)) {
        var conn = ctx.listener.accept() catch return;
        if (ctx.stopping.load(.acquire)) {
            conn.close();
            return;
        }
        cid += 1;
        const ch = ConnHandle.create(ctx.a, conn) catch {
            conn.close();
            continue;
        };
        platform.debugLog(ctx.a, "client connected cid={d}", .{cid});
        ctx.queue.push(.{ .kind = .connected, .client_id = cid, .conn_handle = ch });
    }
}

// Start readers only after their connection is tracked. Every blocked read
// can then be interrupted by Hub.deinit, including on early CEF shutdown.
fn connectClient(queue: *EventQueue, hub: *hub_mod.Hub, item: *LoopEvent) !void {
    const ch = item.conn_handle orelse return error.MissingConnection;
    const rctx = try queue.a.create(ReaderCtx);
    errdefer queue.a.destroy(rctx);
    rctx.* = .{ .a = queue.a, .io = queue.io, .client_id = item.client_id, .ch = ch, .queue = queue };
    ch.acquire();
    hub.add(item.client_id, ch) catch |err| {
        ch.release();
        return err;
    };
    errdefer hub.remove(item.client_id);
    queue.mu.lockUncancelable(queue.io);
    queue.readers += 1;
    queue.mu.unlock(queue.io);
    errdefer queue.readerDone();
    const th = try std.Thread.spawn(shared.worker_thread, readClientLoop, .{rctx});
    item.conn_handle = null; // Transferred the original reference to the reader.
    th.detach();
}

fn readClientLoop(ctx: *ReaderCtx) void {
    const queue = ctx.queue;
    defer queue.readerDone();
    defer {
        platform.debugLog(ctx.a, "client disconnected cid={d}", .{ctx.client_id});
        ctx.ch.shutdown();
        ctx.ch.release();
        ctx.queue.push(.{ .kind = .disconnected, .client_id = ctx.client_id });
        ctx.a.destroy(ctx);
    }
    var reader = local_stream.LineReader.init(ctx.a, &ctx.ch.conn, 1 << 20);
    defer reader.deinit();
    while (true) {
        const line = (reader.nextLine() catch |err| {
            platform.debugLog(ctx.a, "client read error cid={d} err={s}", .{ ctx.client_id, @errorName(err) });
            return;
        }) orelse return;
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) continue;
        const parsed = std.json.parseFromSlice(wire.HostMsg, ctx.a, trimmed, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |err| {
            platform.debugLog(ctx.a, "host JSON parse failed cid={d} err={s} line={s}", .{ ctx.client_id, @errorName(err), trimmed[0..@min(trimmed.len, 160)] });
            continue;
        };
        ctx.queue.push(.{ .kind = .host, .client_id = ctx.client_id, .parsed_msg = parsed });
    }
}

/// Coalesce adjacent `mouse_move`, `wheel`, and `resize` events for the same client & tab.
pub fn coalesceLoopEvents(items: []LoopEvent) usize {
    var out_len: usize = 0;
    for (items) |*ev| {
        if (out_len > 0 and ev.kind == .host and ev.parsed_msg != null) {
            const prev = &items[out_len - 1];
            if (prev.kind == .host and prev.parsed_msg != null and prev.client_id == ev.client_id) {
                const pm = &prev.parsed_msg.?.value;
                const em = &ev.parsed_msg.?.value;
                if (pm.tab_id == em.tab_id and std.mem.eql(u8, pm.type, em.type)) {
                    if (std.mem.eql(u8, em.type, "mouse_move") and pm.mods == em.mods and !pm.leave and !em.leave) {
                        pm.x = em.x;
                        pm.y = em.y;
                        ev.deinit();
                        continue;
                    }
                    if (std.mem.eql(u8, em.type, "wheel") and pm.mods == em.mods and pm.precise == em.precise) {
                        pm.dx += em.dx;
                        pm.dy += em.dy;
                        pm.x = em.x;
                        pm.y = em.y;
                        ev.deinit();
                        continue;
                    }
                    if (std.mem.eql(u8, em.type, "resize")) {
                        prev.deinit();
                        prev.* = ev.*;
                        ev.parsed_msg = null;
                        continue;
                    }
                }
            }
        }
        if (out_len != (@intFromPtr(ev) - @intFromPtr(items.ptr)) / @sizeOf(LoopEvent)) {
            items[out_len] = ev.*;
            ev.parsed_msg = null;
            ev.conn_handle = null;
        }
        out_len += 1;
    }
    return out_len;
}

pub fn run(a: Allocator, io: std.Io, args: []const []const u8, opts: Options) !void {
    const proc_guard = platform.initProcess();
    defer proc_guard.deinit();

    if (comptime builtin.os.tag != .windows) {
        if (std.fs.path.dirname(opts.socket_path)) |dir| {
            if (dir.len > 0) {
                std.Io.Dir.cwd().createDirPath(io, dir) catch {};
                platform.ensurePrivateDir(dir);
            }
        }
        std.Io.Dir.cwd().deleteFile(io, opts.socket_path) catch {};
    }

    var listener = try LocalServer.bind(a, opts.socket_path);
    defer listener.close();

    var queue: EventQueue = .{ .a = a, .io = io };
    defer queue.deinit();
    var hub = hub_mod.Hub.init(a, io);
    defer hub.deinit();

    var backend = try cef_backend.CefBackend.init(a, io, args, opts.profile_dir, opts.language, &hub);
    defer backend.close();
    try backend.start(wakePumpCallback, &queue);

    if (opts.print_listening) {
        const ready_line = "listening\n";
        std.Io.File.stdout().writeStreamingAll(io, ready_line) catch {};
    }

    var accept_ctx: AcceptCtx = .{
        .a = a,
        .io = io,
        .listener = &listener,
        .queue = &queue,
    };
    const accept_thread = try std.Thread.spawn(shared.worker_thread, acceptLoop, .{&accept_ctx});
    defer accept_ctx.stop(accept_thread);

    const start_ms = platform.nowMs(io);
    var no_clients_since: ?i64 = start_ms;
    var empty_since: ?i64 = start_ms;
    var next_pump_ms: i64 = start_ms;
    var active_until_ms: i64 = start_ms + active_burst_window_ms;

    var batch: std.ArrayList(LoopEvent) = .empty;
    defer {
        for (batch.items) |*ev| ev.deinit();
        batch.deinit(a);
    }

    while (true) {
        const now = platform.nowMs(io);
        if (hub.hasClients()) {
            no_clients_since = null;
        } else {
            if (no_clients_since == null) no_clients_since = now;
            if (now - no_clients_since.? >= opts.reconnect_grace_ms) return;
        }
        if (!backend.isEmpty()) {
            empty_since = null;
        } else {
            if (empty_since == null) empty_since = now;
            if (now - empty_since.? >= opts.empty_grace_ms) return;
        }

        const base_delay: i64 = if (backend.hasAwakeTabs())
            (if (now < active_until_ms) awake_active_pump_ms else awake_idle_pump_ms)
        else
            idle_pump_ms;

        var delay = base_delay;
        const until_pump = next_pump_ms - now;
        if (until_pump < delay) delay = @max(0, until_pump);

        if (delay == 0) {
            backend.pumpWork();
            next_pump_ms = platform.nowMs(io) + base_delay;
            delay = base_delay;
        }

        try queue.drainWait(&batch, delay);
        if (batch.items.len == 0) {
            backend.pumpWork();
            next_pump_ms = platform.nowMs(io) + base_delay;
            continue;
        }

        const count = coalesceLoopEvents(batch.items);
        var keep_running = true;
        for (batch.items[0..count]) |*item| {
            if (item.kind == .host or (item.kind == .pump and item.delay_ms <= 4)) {
                active_until_ms = platform.nowMs(io) + active_burst_window_ms;
            }
            switch (item.kind) {
                .connected => connectClient(&queue, &hub, item) catch |err| {
                    platform.debugLog(a, "client startup failed cid={d} err={s}", .{ item.client_id, @errorName(err) });
                },
                .disconnected => hub.remove(item.client_id),
                .host => {
                    next_pump_ms = platform.nowMs(io);
                    if (item.parsed_msg) |pm| {
                        if (!backend.handle(item.client_id, pm.value)) {
                            keep_running = false;
                        }
                    }
                },
                .pump => {
                    const target = platform.nowMs(io) + @max(0, item.delay_ms);
                    if (target < next_pump_ms) next_pump_ms = target;
                },
            }
            item.deinit();
            if (!keep_running) return;
        }
    }
}

test "coalesceLoopEvents collapses mouse_move, accumulates wheel, keeps latest resize" {
    const a = std.testing.allocator;
    const p1 = try std.json.parseFromSlice(wire.HostMsg, a, "{\"type\":\"mouse_move\",\"tab_id\":1,\"x\":10,\"y\":20}", .{ .allocate = .alloc_always });
    const p2 = try std.json.parseFromSlice(wire.HostMsg, a, "{\"type\":\"mouse_move\",\"tab_id\":1,\"x\":30,\"y\":40}", .{ .allocate = .alloc_always });
    const p3 = try std.json.parseFromSlice(wire.HostMsg, a, "{\"type\":\"wheel\",\"tab_id\":1,\"dx\":1,\"dy\":-5}", .{ .allocate = .alloc_always });
    const p4 = try std.json.parseFromSlice(wire.HostMsg, a, "{\"type\":\"wheel\",\"tab_id\":1,\"dx\":2,\"dy\":-7}", .{ .allocate = .alloc_always });
    const p5 = try std.json.parseFromSlice(wire.HostMsg, a, "{\"type\":\"resize\",\"tab_id\":1,\"width_pt\":800,\"height_pt\":600}", .{ .allocate = .alloc_always });
    const p6 = try std.json.parseFromSlice(wire.HostMsg, a, "{\"type\":\"resize\",\"tab_id\":1,\"width_pt\":1000,\"height_pt\":700}", .{ .allocate = .alloc_always });

    var evs = [_]LoopEvent{
        .{ .kind = .host, .client_id = 1, .parsed_msg = p1 },
        .{ .kind = .host, .client_id = 1, .parsed_msg = p2 },
        .{ .kind = .host, .client_id = 1, .parsed_msg = p3 },
        .{ .kind = .host, .client_id = 1, .parsed_msg = p4 },
        .{ .kind = .host, .client_id = 1, .parsed_msg = p5 },
        .{ .kind = .host, .client_id = 1, .parsed_msg = p6 },
    };
    const n = coalesceLoopEvents(&evs);
    defer for (evs[0..n]) |*e| e.deinit();

    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqual(@as(f32, 30), evs[0].parsed_msg.?.value.x);
    try std.testing.expectEqual(@as(f32, 40), evs[0].parsed_msg.?.value.y);
    try std.testing.expectEqual(@as(f32, 3), evs[1].parsed_msg.?.value.dx);
    try std.testing.expectEqual(@as(f32, -12), evs[1].parsed_msg.?.value.dy);
    try std.testing.expectEqual(@as(f32, 1000), evs[2].parsed_msg.?.value.width_pt);
}

test "coalescing transfers each pending connection exactly once, including on early exit" {
    const t = std.testing;
    const payload =
        \\{"type":"mouse_move","tab_id":7}
    ;
    var ch: ConnHandle = .{ .a = t.allocator, .conn = undefined };
    var events = [_]LoopEvent{
        .{ .kind = .host, .parsed_msg = try std.json.parseFromSlice(wire.HostMsg, t.allocator, payload, .{}) },
        .{ .kind = .host, .parsed_msg = try std.json.parseFromSlice(wire.HostMsg, t.allocator, payload, .{}) },
        .{ .kind = .connected, .conn_handle = &ch },
    };
    defer for (&events) |*ev| {
        ev.conn_handle = null;
        ev.deinit();
    };
    const n = coalesceLoopEvents(&events);
    try t.expectEqual(2, n);
    try t.expect(events[1].conn_handle == &ch and events[2].conn_handle == null);
}

test "engine shutdown drains blocked accepts, readers and writers with clients still connected" {
    const t = std.testing;
    var nonce: [8]u8 = undefined;
    t.io.random(&nonce);
    const path = "/tmp/kephal-engine-" ++ std.fmt.bytesToHex(nonce, .lower) ++ ".sock";
    var listener = try LocalServer.bind(t.allocator, path);
    defer listener.close();
    var client = try local_stream.Conn.connect(t.allocator, path);
    defer client.close();
    {
        var queue: EventQueue = .{ .a = t.allocator, .io = t.io };
        defer queue.deinit();
        var hub = hub_mod.Hub.init(t.allocator, t.io);
        defer hub.deinit();
        var ctx = AcceptCtx{ .a = t.allocator, .io = t.io, .listener = &listener, .queue = &queue };
        const accept_thread = try std.Thread.spawn(shared.worker_thread, acceptLoop, .{&ctx});
        defer ctx.stop(accept_thread);
        var batch: std.ArrayList(LoopEvent) = .empty;
        defer {
            for (batch.items) |*item| item.deinit();
            batch.deinit(t.allocator);
        }
        try queue.drainWait(&batch, 5000);
        try t.expectEqual(1, batch.items.len);
        try connectClient(&queue, &hub, &batch.items[0]);
        hub.sendTo(1, "ready\n");
        var lr = local_stream.LineReader.init(t.allocator, &client, 64);
        defer lr.deinit();
        try t.expectEqualStrings("ready", (try lr.nextLine()).?);
    }
    var byte: [1]u8 = undefined;
    try t.expectEqual(0, try client.readSome(&byte));
}
