const std = @import("std");
const rpc = @import("ipc_client.zig");
const p = @import("protocol.zig");
const Allocator = std.mem.Allocator;
pub const WakeFn = *const fn (?*anyopaque) void;
pub const EventBatch = std.json.Parsed(?[]const p.DaemonEvent);

/// next is private to the queues. The consumer owns a node returned by take().
pub const Completion = struct {
    next: ?*Completion = null,
    allocator: Allocator,
    ticket: u64 = 0,
    method: []const u8 = "",
    command_id: []const u8 = "",
    params_json: []const u8 = "",
    timeout_ms: u32 = 0,
    streaming: bool = false,
    outcome: union(enum) {
        pending,
        rpc: anyerror!rpc.CallResult,
        events: EventBatch,
        connection: ?anyerror,
    } = .pending,

    pub fn deinit(node: *Completion) void {
        const a = node.allocator;
        a.free(node.method);
        a.free(node.command_id);
        a.free(node.params_json);
        switch (node.outcome) {
            .rpc => |res| if (res) |r| r.deinit() else |_| {},
            .events => |batch| batch.deinit(),
            else => {},
        }
        a.destroy(node);
    }
};

const Queue = struct {
    head: ?*Completion = null,
    tail: ?*Completion = null,
    len: usize = 0,

    fn push(q: *Queue, node: *Completion) void {
        if (q.tail) |tail| tail.next = node else q.head = node;
        q.tail = node;
        q.len += 1;
    }
    fn pop(q: *Queue) ?*Completion {
        const node = q.head orelse return null;
        q.head = node.next;
        if (q.head == null) q.tail = null;
        node.next = null;
        q.len -= 1;
        return node;
    }
};

fn isTerminalInputMethod(method: []const u8) bool {
    return std.mem.eql(u8, method, "tern.pty.input") or
        std.mem.eql(u8, method, "terminal.input") or
        std.mem.eql(u8, method, "tern.pty.resize") or
        std.mem.eql(u8, method, "terminal.resize");
}

fn isFastQueryMethod(method: []const u8) bool {
    const fast = [_][]const u8{
        "sandbox.config.get",
        "tern.config.get",
        "relay.status",
        "storage.stats",
        "usage.stats",
        "updater.status",
        "providers.oauth.status",
        "runtime.auth.status",
        "runtime.install.status",
        "extensions.get",
        "extensions.plugin.badges",
        "board.list",
        "dag.studio.get",
        "dag.run.list",
    };
    for (fast) |name| if (std.mem.eql(u8, method, name)) return true;
    return false;
}

fn isBackgroundMethod(method: []const u8) bool {
    const bg = [_][]const u8{
        "probe",
        "providers.quotas",
        "computer.status",
        "computer.list_tools",
        "computer.check_update",
        "extensions.market",
        "extensions.pi_market.search",
        "sandbox.test",
        "github.prs",
        "github.issues",
        "github.pr.get",
        "github.issue.get",
        "github.pr.list",
        "github.issue.list",
        "github.pr.detail",
        "github.issue.detail",
        "thread.generate_title",
    };
    for (bg) |name| if (std.mem.eql(u8, method, name)) return true;
    return false;
}

const Lane = enum { fg, query, bg, input };

pub const AsyncWorker = struct {
    allocator: Allocator,
    client: rpc.Client,
    mutex: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    pending: Queue = .{},
    query_pending: Queue = .{},
    bg_pending: Queue = .{},
    input_pending: Queue = .{},
    ready: Queue = .{},
    stopping: std.atomic.Value(bool) = .init(false),
    notify_on_poll: std.atomic.Value(bool) = .init(false),
    next_ticket: u64 = 1,
    rpc_busy: bool = false,
    query_busy: bool = false,
    bg_busy: bool = false,
    input_busy: bool = false,
    rpc_thread: std.Thread,
    query_thread: ?std.Thread,
    bg_thread: ?std.Thread,
    input_thread: ?std.Thread,
    event_thread: ?std.Thread,
    wake_fn: ?WakeFn,
    wake_context: ?*anyopaque,

    /// Uses a thread-safe allocator. io and the callback context outlive destroy().
    pub fn create(a: Allocator, client: rpc.Client, after: i64, wake_fn: ?WakeFn, wake_context: ?*anyopaque) !*AsyncWorker {
        return createInternal(a, client, after, wake_fn, wake_context);
    }
    pub fn createRpcOnly(a: Allocator, client: rpc.Client, wake_fn: ?WakeFn, wake_context: ?*anyopaque) !*AsyncWorker {
        return createInternal(a, client, null, wake_fn, wake_context);
    }
    fn createInternal(a: Allocator, client: rpc.Client, after: ?i64, wake_fn: ?WakeFn, wake_context: ?*anyopaque) !*AsyncWorker {
        if ((after orelse 0) < 0) return error.InvalidCursor;
        const self = try a.create(AsyncWorker);
        errdefer a.destroy(self);
        const dir = try a.dupe(u8, client.data_dir);
        errdefer a.free(dir);
        self.* = .{
            .allocator = a,
            .client = .{ .io = client.io, .data_dir = dir, .stop = &self.stopping },
            .rpc_thread = undefined,
            .query_thread = null,
            .bg_thread = null,
            .input_thread = null,
            .event_thread = null,
            .wake_fn = wake_fn,
            .wake_context = wake_context,
        };
        self.rpc_thread = try std.Thread.spawn(.{}, rpcLoop, .{ self, Lane.fg });
        errdefer {
            self.stop();
            self.rpc_thread.join();
        }
        // Separate fast interactive settings/studio queries from multi-second probes
        // (`probe`, `computer.check_update`, `providers.quotas`) so tabs like Isolation
        // never wait behind slow background scans or stall foreground chat snapshots.
        self.query_thread = if (after != null) try std.Thread.spawn(.{}, rpcLoop, .{ self, Lane.query }) else null;
        errdefer if (self.query_thread) |thread| {
            self.stop();
            thread.join();
        };
        // Enable dedicated background-probe and terminal-input lanes for full daemon
        // workers so slow probes or heavy snapshots never head-of-line block keystrokes.
        self.bg_thread = if (after != null) try std.Thread.spawn(.{}, rpcLoop, .{ self, Lane.bg }) else null;
        errdefer if (self.bg_thread) |thread| {
            self.stop();
            thread.join();
        };
        self.input_thread = if (after != null) try std.Thread.spawn(.{}, rpcLoop, .{ self, Lane.input }) else null;
        errdefer if (self.input_thread) |thread| {
            self.stop();
            thread.join();
        };
        self.event_thread = if (after) |cursor| try std.Thread.spawn(.{}, pollLoop, .{ self, cursor }) else null;
        return self;
    }

    pub fn stop(self: *AsyncWorker) void {
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.stopping.store(true, .release);
        self.cv.broadcast(io);
    }

    pub fn destroy(self: *AsyncWorker) void {
        self.stop();
        self.rpc_thread.join();
        if (self.query_thread) |thread| thread.join();
        if (self.bg_thread) |thread| thread.join();
        if (self.input_thread) |thread| thread.join();
        if (self.event_thread) |thread| thread.join();
        while (self.pending.pop()) |node| node.deinit();
        while (self.query_pending.pop()) |node| node.deinit();
        while (self.bg_pending.pop()) |node| node.deinit();
        while (self.input_pending.pop()) |node| node.deinit();
        while (self.ready.pop()) |node| node.deinit();
        self.allocator.free(self.client.data_dir);
        self.allocator.destroy(self);
    }

    pub fn submit(self: *AsyncWorker, method: []const u8, command_id: []const u8, params_json: []const u8, timeout_ms: u32) !u64 {
        return self.enqueue(method, command_id, params_json, timeout_ms, false);
    }
    pub fn subscribe(self: *AsyncWorker, method: []const u8, params: []const u8) !u64 {
        return self.enqueue(method, "", params, 5000, true);
    }
    fn enqueue(self: *AsyncWorker, method: []const u8, command_id: []const u8, params_json: []const u8, timeout_ms: u32, streaming: bool) !u64 {
        const a = self.allocator;
        const node = try a.create(Completion);
        node.* = .{ .allocator = a, .timeout_ms = timeout_ms, .streaming = streaming };
        errdefer node.deinit();
        node.method = try a.dupe(u8, method);
        node.command_id = try a.dupe(u8, command_id);
        node.params_json = try a.dupe(u8, params_json);
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.stopping.load(.acquire)) return error.Stopped;
        node.ticket = self.next_ticket;
        self.next_ticket += 1;
        if (self.input_thread != null and !streaming and isTerminalInputMethod(method)) {
            self.input_pending.push(node);
        } else if (self.query_thread != null and !streaming and isFastQueryMethod(method)) {
            self.query_pending.push(node);
        } else if (self.bg_thread != null and !streaming and isBackgroundMethod(method)) {
            self.bg_pending.push(node);
        } else {
            self.pending.push(node);
        }
        self.cv.broadcast(io);
        return node.ticket;
    }

    pub fn take(self: *AsyncWorker) ?*Completion {
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const node = self.ready.pop();
        if (node != null) self.cv.broadcast(io);
        return node;
    }

    // Transfer the current list in one critical section. Later arrivals remain
    // queued for the next UI turn, even under continuous event traffic.
    pub fn takeBatch(self: *AsyncWorker) ?*Completion {
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const batch = self.ready.head;
        self.ready = .{};
        if (batch != null) self.cv.broadcast(io);
        return batch;
    }

    fn publish(self: *AsyncWorker, node: *Completion) void {
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        const needs_wake = self.ready.head == null;
        self.ready.push(node);
        self.mutex.unlock(io);
        if (needs_wake) if (self.wake_fn) |wake| wake(self.wake_context);
    }

    fn rpcLoop(self: *AsyncWorker, lane: Lane) void {
        const io = self.client.io;
        const queue = switch (lane) {
            .fg => &self.pending,
            .query => &self.query_pending,
            .bg => &self.bg_pending,
            .input => &self.input_pending,
        };
        const busy = switch (lane) {
            .fg => &self.rpc_busy,
            .query => &self.query_busy,
            .bg => &self.bg_busy,
            .input => &self.input_busy,
        };
        while (true) {
            self.mutex.lockUncancelable(io);
            while (queue.head == null and !self.stopping.load(.acquire))
                self.cv.waitUncancelable(io, &self.mutex);
            const node = if (self.stopping.load(.acquire)) null else queue.pop();
            busy.* = node != null;
            self.mutex.unlock(io);
            const job = node orelse return;
            job.outcome = .{ .rpc = if (job.streaming) self.client.request(self.allocator, job.method, job.command_id, job.params_json, job.timeout_ms, self, deliverStream) else self.client.call(self.allocator, job.method, job.command_id, job.params_json, job.timeout_ms) };
            self.publish(job);
            self.mutex.lockUncancelable(io);
            busy.* = false;
            self.cv.broadcast(io);
            self.mutex.unlock(io);
        }
    }

    /// Wait for already accepted outbound RPCs during an orderly desktop close.
    pub fn flushPending(self: *AsyncWorker) void {
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.rpc_busy or self.pending.head != null or self.input_busy or self.input_pending.head != null) self.cv.waitUncancelable(io, &self.mutex);
    }
    fn deliverStream(self: *AsyncWorker, result: rpc.CallResult) !void {
        const io = self.client.io;
        self.mutex.lockUncancelable(io);
        while (self.ready.len >= 32 and !self.stopping.load(.acquire)) self.cv.waitUncancelable(io, &self.mutex);
        self.mutex.unlock(io);
        if (self.stopping.load(.acquire)) return error.Canceled;
        const item = try self.allocator.create(Completion);
        item.* = .{ .allocator = self.allocator, .outcome = .{ .rpc = result } };
        self.publish(item);
    }
    fn pollLoop(self: *AsyncWorker, initial: i64) void {
        const io = self.client.io;
        var after = initial;
        var online: ?bool = null;
        var fail_count: u32 = 0;
        var spare: ?*Completion = null;
        defer if (spare) |node| node.deinit();
        while (!self.stopping.load(.acquire)) {
            self.mutex.lockUncancelable(io);
            while (self.ready.len >= 32 and !self.stopping.load(.acquire)) self.cv.waitUncancelable(io, &self.mutex);
            self.mutex.unlock(io);
            if (self.stopping.load(.acquire)) return;
            const node = spare orelse self.allocator.create(Completion) catch {
                io.sleep(.fromMilliseconds(100), .awake) catch return;
                continue;
            };
            spare = node;
            node.* = .{ .allocator = self.allocator };
            // Use a 1ms non-blocking probe on initial connect/reconnect so cold-start
            // does not stall for 1000ms waiting on an empty long-poll before setting
            // store.connected = true and dispatching snapshot/settings/probe RPCs.
            const wait_ms: i64 = if (online == true) 1000 else 1;
            const batch = self.client.events(self.allocator, .{ .After = after, .WaitMillis = wait_ms, .ClientKind = "gui" }) catch |err| {
                if (online != false and !self.stopping.load(.acquire)) {
                    node.outcome = .{ .connection = err };
                    spare = null;
                    self.publish(node);
                }
                online = false;
                fail_count +|= 1;
                // A replacement daemon may have a new database and a lower sequence.
                after = 0;
                const backoff_ms: i64 = if (fail_count <= 30) 35 else 200;
                io.sleep(.fromMilliseconds(backoff_ms), .awake) catch return;
                continue;
            };
            fail_count = 0;
            const events = batch.value orelse &.{};
            const requested = self.notify_on_poll.swap(false, .acq_rel);
            if (events.len != 0) {
                for (events) |ev| after = @max(after, ev.seq);
                node.outcome = .{ .events = batch };
                spare = null;
                self.publish(node);
            } else {
                batch.deinit();
                if (online != true or requested) {
                    node.outcome = .{ .connection = null };
                    spare = null;
                    self.publish(node);
                }
            }
            online = true;
        }
    }
};
