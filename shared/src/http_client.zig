//! HTTP/1.1, HTTP/2 and HTTP/3 over std.Io. Give each trust domain a long-lived client. Keep its
//! address stable and join all requests before deinit. Both allocators must be
//! safe to use from the tasks that share them. Redirects are caller-controlled.
const std = @import("std");
const Client = @This();
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Host = Io.net.HostName;
const Ip = Io.net.IpAddress;
pub const Tls = @import("http/tls/Client.zig");
pub const socks5 = @import("http/socks5.zig");
pub const WebSocket = @import("http/websocket.zig");
pub const Quic = @import("http/quic_client.zig");
const Session = @import("http/session.zig");
const Stream = @import("http/stream.zig");
const Header = std.http.Header;
pub const Head = std.http.Client.Response.Head;
const head_limit = 16 << 10;

pub const Options = struct {
    max_in_flight: usize = 32,
    max_idle: usize = 16,
    /// Idle async HTTP/1 and cold connection tasks. Set to zero if the
    /// underlying Io instance has a small shared concurrency limit.
    max_idle_workers: usize = 8,
    idle_ms: u32 = 30_000,
    /// Maximum active wait per burst read. Linux caps HTTP/2 and large
    /// HTTP/1 reads at 40 us. Linux HTTP/3 uses up to 120 us after
    /// inbound traffic, at most 16 us per read for concurrent requests.
    /// Windows caps raw QUIC reads at 55 us. Workers wait up to 20 us
    /// on Linux or 12 us on Windows. Zero disables all active waits.
    burst_wait_us: u8 = 120,
    /// Linux HTTP/3 async submissions. Joining a Future dispatches
    /// immediately. Zero keeps the portable event on every platform.
    coalesce_us: u8 = 12,
};

/// auto negotiates h2 and HTTP/1.1 over TLS. For cleartext, http2 means
/// prior knowledge (h2c). HTTP/3 is explicit, direct, and always uses QUIC.
pub const Protocol = enum { auto, http1, http2, http3 };

pub const Request = struct {
    protocol: Protocol = .auto,
    url: Str,
    method: std.http.Method = .GET,
    headers: []const Header = &.{},
    body: Str = "",
    /// Borrow one chunk at a time. HTTP/1.1 uses chunked transfer coding.
    /// HTTP/2 and HTTP/3 use DATA frames without a declared total length.
    upload: ?Upload = null,
    max_body_bytes: usize = 8 << 20,
    /// Optional exclusive destination for a buffered response. Its size is
    /// a hard limit, even when max_body_bytes is larger. Keep it alive until
    /// the last use of Response.body. Incompatible with a Receiver.
    response_buffer: ?[]u8 = null,
    /// Null lets a caller provide its own outer deadline (e.g. across redirects).
    timeout_ms: ?u32 = null,
    /// Reset when the transport accepts more request data or receives a
    /// response head/body. The absolute timeout_ms still applies.
    idle_timeout_ms: u32 = 0,
    progress: ?*Progress = null,
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Empty means direct. HTTP(S), SOCKS5 and SOCKS5h support TCP only.
    proxy_url: Str = "",
    /// Bypass DNS but still authenticate the URL host. Incompatible with proxies.
    address: ?Ip = null,
    receiver: ?Receiver = null,
    capture_headers: bool = false,
    /// Optional monotonic timestamp of the final response head. Read after joining.
    headers_at: ?*Io.Timestamp = null,

    pub fn buffersResponse(req: *const Request) bool {
        const sink = req.receiver orelse return true;
        return sink.nonblocking and sink.on_chunk == null;
    }

    pub fn bodyLimit(req: *const Request) usize {
        return if (req.response_buffer) |buf| @min(buf.len, req.max_body_bytes) else req.max_body_bytes;
    }

    pub fn advance(req: *const Request) void {
        if (req.progress) |progress| progress.advance();
    }
};

const Progress = struct {
    io: Io,
    ms: u32,
    until: std.atomic.Value(i64) = .init(0),

    fn advance(p: *Progress) void {
        p.until.store(Io.Clock.awake.now(p.io).toMicroseconds() + @as(i64, p.ms) * 1000, .release);
    }

    fn deadline(p: *const Progress, end: ?Io.Timestamp) ?Io.Timestamp {
        if (p.ms == 0) return end;
        const idle: Io.Timestamp = .fromNanoseconds(@as(i96, p.until.load(.acquire)) * 1000);
        return if (end != null and end.?.compare(.lt, idle)) end else idle;
    }

    fn attach(p: *Progress, original: Request) Request {
        var req = original;
        req.progress = null;
        if (p.ms != 0) {
            p.advance();
            req.progress = p;
        }
        return req;
    }
};

/// next returns a borrowed chunk valid until its next call. Null signals
/// EOF. Callbacks that wait for input must use the supplied cancellable Io.
/// On multiplexed streams an early response can cancel the producer.
/// Its context may run concurrently with the response receiver.
pub const Upload = struct {
    ctx: *anyopaque,
    next: *const fn (*anyopaque, Io) anyerror!?Str,
};

pub fn isEventStream(head: Head) bool {
    const mime = std.mem.trim(u8, std.mem.sliceTo(head.content_type orelse "", ';'), " \t");
    return head.status != .no_content and std.ascii.eqlIgnoreCase(mime, "text/event-stream");
}

pub const BodyMode = enum { buffer, stream, skip };
/// Callbacks run serially on the transfer task. Bytes are borrowed until return.
/// A skipped or failed transfer discards the HTTP/1.1 socket or resets only
/// its multiplexed stream. Head is a normalized view on HTTP/2 and HTTP/3.
pub const Receiver = struct {
    /// Callbacks do only local work. Allows timed requests on warm
    /// connections to run on the caller. With no on_chunk, a multiplexed
    /// reader may prefetch a bounded part of a 200 response before on_head.
    nonblocking: bool = false,
    ctx: *anyopaque,
    on_head: *const fn (*anyopaque, Head) anyerror!BodyMode,
    /// A callback may return error.PrefixComplete to finish successfully
    /// after a prefix. Unread data is discarded just as for BodyMode.skip.
    on_chunk: ?*const fn (*anyopaque, Str) anyerror!void = null,
};

/// Collect up to limit bytes. Optionally stop after the chunk containing
/// a case-insensitive delimiter, including one split across two chunks.
pub fn appendPrefix(a: Allocator, buf: *std.ArrayList(u8), limit: usize, bytes: Str, end: ?Str) !void {
    const before = buf.items.len;
    try buf.appendSlice(a, bytes[0..@min(limit -| before, bytes.len)]);
    if (buf.items.len >= limit) return error.PrefixComplete;
    if (end) |marker| {
        const from = before -| (marker.len -| 1);
        if (std.ascii.findIgnoreCase(buf.items[from..], marker) != null) return error.PrefixComplete;
    }
}

pub const Response = struct {
    protocol: Protocol = .http1,
    status: u16,
    headers: []u8 = &.{},
    body: []u8 = &.{},
    borrowed_body: bool = false,

    pub fn deinit(self: Response, a: Allocator) void {
        a.free(self.headers);
        if (!self.borrowed_body) a.free(self.body);
    }
};

pub const Stats = struct {
    active: usize = 0,
    idle: usize = 0,
    opened: u64 = 0,
    reused: u64 = 0,
    /// HTTP/1.1 retirement reasons on otherwise successful exchanges.
    peer_close: u64 = 0,
    incomplete_framing: u64 = 0,
    trailing_bytes: u64 = 0,
    idle_expired: u64 = 0,
    idle_evicted: u64 = 0,
    /// Only stale, reused GET/HEAD connections are eligible for retry.
    retry_write: u64 = 0,
    retry_eof: u64 = 0,
    retry_reset: u64 = 0,
};

allocator: Allocator,
io: Io,
options: Options,
mutex: Io.Mutex = .init,
idle: std.DoublyLinkedList = .{},
pool: Session.Pool = .{},
counts: Stats = .{},
active: std.atomic.Value(usize) = .init(0),
ca_bundle: std.crypto.Certificate.Bundle = .empty,
ca_lock: Io.RwLock = .init,
ca_ready: bool = false,
timers: std.DoublyLinkedList = .{},
changed: Io.Condition = .init,
watcher: ?Io.Future(void) = null,
spare: ?*Worker = null,
spare_count: usize = 0,
wake: ?Io.Timestamp = null,

pub fn init(a: Allocator, io: Io, options: Options) Client {
    return .{ .allocator = a, .io = io, .options = options };
}

pub fn deinit(self: *Client) void {
    std.debug.assert(self.active.load(.monotonic) == 0);
    if (self.watcher) |*task| task.cancel(self.io);
    while (self.idle.popFirst()) |node| Connection.fromNode(node).close(self);
    while (self.spare) |w| {
        self.spare = w.next;
        w.ready.set(self.io);
        w.task.await(self.io);
        self.allocator.destroy(w);
    }
    self.pool.deinit();
    self.ca_bundle.deinit(self.allocator);
    self.* = undefined;
}

pub fn stats(self: *Client) Stats {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var snapshot = self.counts;
    snapshot.idle += self.pool.idle;
    snapshot.active = self.active.load(.monotonic);
    return snapshot;
}

fn ensureWatcherLocked(self: *Client) !void {
    if (self.watcher == null) self.watcher = try self.io.concurrent(watch, .{self});
}

fn reserve(self: *Client, req: Request, background: bool) !?Io.Timestamp {
    if (req.cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
    if (req.timeout_ms == 0) return error.Timeout;
    if (self.active.fetchAdd(1, .monotonic) >= self.options.max_in_flight) {
        self.release();
        return error.ClientBusy;
    }
    errdefer self.release();
    if (background and (req.timeout_ms != null or req.cancel != null or req.idle_timeout_ms != 0)) {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        try self.ensureWatcherLocked();
    }
    return if (req.timeout_ms) |ms| Io.Clock.awake.now(self.io).addDuration(.fromMilliseconds(ms)) else null;
}

fn release(self: *Client) void {
    _ = self.active.fetchSub(1, .monotonic);
}

/// Single-owner handle. Join with await or cancel before releasing the
/// request slices, callback context, allocator or client. As in Io.Future, a
/// successful join transfers the response to the caller exactly once.
pub const Future = struct {
    pending: ?*Pending,
    result: anyerror!Response = undefined,

    pub fn await(self: *Future, io: Io) anyerror!Response {
        return self.join(io, false);
    }

    pub fn cancel(self: *Future, io: Io) anyerror!Response {
        return self.join(io, true);
    }

    fn join(self: *Future, io: Io, cancel_now: bool) anyerror!Response {
        const p = self.pending orelse return self.result;
        const client = p.client;
        if (cancel_now) {
            client.mutex.lockUncancelable(io);
            p.stopLocked(error.Canceled);
            client.mutex.unlock(io);
        }
        if (@import("builtin").os.tag == .linux and !cancel_now and p.flag == null and p.progress.ms == 0 and !p.done.isSet()) {
            if (p.session) |s| s.helpPending(&p.stream, p.end);
        }
        p.done.waitUncancelable(io);
        self.result = if (p.session) |s| s.joined(&p.stream) else p.result;
        if (p.worker) |w| {
            // stopLocked has already joined a canceled worker.
            if (p.reason == null) w.task.await(io);
            client.allocator.destroy(w);
        }
        if (p.reason) |err| {
            // Pair with the watcher's final signal before freeing its event.
            client.mutex.lockUncancelable(io);
            client.mutex.unlock(io);
            if (self.result) |res| res.deinit(p.allocator) else |_| {}
            self.result = err;
        }
        client.allocator.destroy(p);
        self.pending = null;
        return self.result;
    }
};

/// One owner submits work and consumes results. Keep the queue at a
/// stable address from the first submit until deinit. Handles finish in
/// completion order, so a slow stream never holds up a faster sibling.
pub const CompletionQueue = struct {
    pub const Result = struct {
        tag: usize,
        response: anyerror!Response,
    };

    client: *Client,
    active: std.DoublyLinkedList = .{},
    ready: std.DoublyLinkedList = .{},
    available: Io.Event = .unset,
    waiting_on: ?*Session = null,
    count: usize = 0,

    /// Both unfinished and uncollected requests count towards this
    /// queue's limit. Request storage follows the same rules as start().
    pub fn submit(q: *CompletionQueue, a: Allocator, req: Request, tag: usize) !void {
        const c = q.client;
        if (q.count >= c.options.max_in_flight) return error.ClientBusy;
        const op = try c.start(a, req);
        const p = op.pending.?;
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        p.queue = q;
        p.tag = tag;
        q.count += 1;
        q.active.append(&p.queue_node);
        // start can finish before registration. When the watcher is
        // canceling outside the lock it will publish on its return.
        if (p.completed or p.done.isSet()) q.publishLocked(p);
    }

    fn publishLocked(q: *CompletionQueue, p: *Pending) void {
        q.active.remove(&p.queue_node);
        const wake = q.ready.first == null;
        q.ready.append(&p.queue_node);
        if (wake) q.available.set(q.client.io);
    }

    fn pendingFor(node: *std.DoublyLinkedList.Node) *Pending {
        return @alignCast(@fieldParentPtr("queue_node", node));
    }

    /// Cancel the first outstanding request matching tag. Its result
    /// still arrives through next so the owner can release its storage.
    pub fn cancel(q: *CompletionQueue, tag: usize) bool {
        const c = q.client;
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        var it = q.active.first;
        while (it) |node| : (it = node.next) {
            const p = pendingFor(node);
            if (p.tag != tag or p.reason != null) continue;
            p.stopLocked(error.Canceled);
            return true;
        }
        return false;
    }

    // Under client.mutex. The single consumer keeps every session
    // reference until it collects the item. Only lend it the reader
    // when all outstanding work is its own buffered, bodyless traffic.
    fn exclusiveSession(q: *CompletionQueue) ?*Session {
        const s = pendingFor(q.active.first orelse return null).session orelse return null;
        if (s.driver != .http3 or s.refs != q.count) return null;
        var node = q.active.first;
        while (node) |it| : (node = it.next) {
            const p = pendingFor(it);
            if (p.session != s or p.reason != null or p.flag != null or p.progress.ms != 0 or
                p.stream.req.receiver != null or p.stream.req.body.len != 0) return null;
        }
        return s;
    }

    fn wait(q: *CompletionQueue) Io.Cancelable!void {
        const c = q.client;
        if (@import("builtin").os.tag == .linux) {
            try c.mutex.lock(c.io);
            q.waiting_on = if (q.ready.first == null) q.exclusiveSession() else null;
            c.mutex.unlock(c.io);
            if (q.waiting_on) |s| {
                defer {
                    c.mutex.lockUncancelable(c.io);
                    q.waiting_on = null;
                    c.mutex.unlock(c.io);
                }
                try s.helpQueue(q);
                try c.io.checkCancel();
                return q.available.wait(c.io);
            }
        }
        try q.available.wait(c.io);
    }

    /// Null after draining the queue. Canceling this wait leaves the
    /// requests owned by the queue. The caller owns each successful reply.
    pub fn next(q: *CompletionQueue) Io.Cancelable!?Result {
        if (q.count == 0) return null;
        const c = q.client;
        if (!q.available.isSet()) try q.wait();
        const p = blk: {
            try c.mutex.lock(c.io);
            defer c.mutex.unlock(c.io);
            const item = pendingFor(q.ready.popFirst().?);
            if (q.ready.first == null) q.available.reset();
            item.queue = null;
            break :blk item;
        };
        q.count -= 1;
        var op: Future = .{ .pending = p };
        const tag = p.tag;
        return .{ .tag = tag, .response = op.await(c.io) };
    }

    /// Cancel all remaining operations, join their tasks and release
    /// any successful responses that were never collected.
    pub fn deinit(q: *CompletionQueue) void {
        const c = q.client;
        while (q.count != 0) {
            c.mutex.lockUncancelable(c.io);
            const node = q.active.popFirst() orelse q.ready.popFirst().?;
            const p = pendingFor(node);
            p.queue = null;
            c.mutex.unlock(c.io);
            q.count -= 1;
            var op: Future = .{ .pending = p };
            const a = p.allocator;
            if (op.cancel(c.io)) |r| r.deinit(a) else |_| {}
        }
        q.* = undefined;
    }
};

pub fn completions(self: *Client) CompletionQueue {
    return .{ .client = self };
}

/// Reuse a bounded number of sleeping tasks for fallback exchanges.
/// The caller can join a completed request after the worker starts its next.
const Worker = struct {
    next: ?*Worker = null,
    task: Io.Future(void) = undefined,
    ready: Io.Event = .unset,
    pending: ?*Pending = null,
    req: Request = undefined,

    fn submit(p: *Pending, req: Request) !void {
        const c = p.client;
        c.mutex.lockUncancelable(c.io);
        const cached = c.spare;
        if (cached) |w| {
            c.spare = w.next;
            c.spare_count -= 1;
        }
        c.mutex.unlock(c.io);
        const slot = cached orelse blk: {
            const w = try c.allocator.create(Worker);
            errdefer c.allocator.destroy(w);
            w.* = .{};
            // Publish the Future before run() may recycle this worker.
            w.task = try c.io.concurrent(Worker.run, .{ w, c.io, c.options.burst_wait_us });
            break :blk w;
        };
        p.worker = slot;
        slot.pending = p;
        slot.req = req;
        slot.ready.set(c.io);
    }

    fn run(w: *Worker, io: Io, burst_us: u8) void {
        const handoff_us = @min(burst_us, switch (@import("builtin").os.tag) {
            .windows => 12,
            .linux => 20,
            else => 0,
        });
        while (true) {
            // Cancellation only targets an assigned job. The job must always
            // reach complete() to release admission, even if already canceled.
            w.ready.waitUncancelable(io);
            w.ready.reset();
            const p = w.pending orelse return;
            p.result = p.client.exchange(p.allocator, w.req, null, true, p.workerSocket());
            w.pending = null;
            w.req = undefined;
            if (!p.complete()) return;
            // A caller joining this result often immediately resubmits.
            // Only the reusable worker waits actively. Its first wait and
            // idle waits remain parked. No references to p survive complete.
            if (handoff_us != 0) w.waitForHandoff(io, handoff_us);
        }
    }

    fn waitForHandoff(w: *Worker, io: Io, us: u8) void {
        if (w.ready.isSet()) return;
        const begin = Io.Clock.awake.now(io);
        const budget = @as(u64, us) * std.time.ns_per_us;
        for (0..2048) |_| {
            for (0..4) |_| {
                if (w.ready.isSet()) return;
                std.atomic.spinLoopHint();
            }
            if (begin.untilNow(io, .awake).nanoseconds >= budget) return;
        }
    }
};

// On macOS a task cancellation racing the first read can leave recvmsg
// asleep. Pin only the worker's exclusive HTTP/1 socket while interrupting
// that read. Multiplexed connections must still cancel individual streams.
const WorkerSocket = struct {
    const needed = @import("builtin").os.tag == .macos;

    mutex: Io.Mutex = .init,
    stream: ?*Io.net.Stream = null,
    stopped: bool = false,

    fn attach(w: *WorkerSocket, io: Io, stream: *Io.net.Stream) !void {
        w.mutex.lockUncancelable(io);
        defer w.mutex.unlock(io);
        if (w.stopped) return error.Canceled;
        w.stream = stream;
    }

    fn detach(w: *WorkerSocket, io: Io, reusable: *bool) void {
        w.mutex.lockUncancelable(io);
        defer w.mutex.unlock(io);
        w.stream = null;
        if (w.stopped) reusable.* = false;
    }

    fn stop(w: *WorkerSocket, io: Io) void {
        w.mutex.lockUncancelable(io);
        defer w.mutex.unlock(io);
        w.stopped = true;
        if (w.stream) |socket| interruptExpired(socket, io);
    }
};

const Pending = struct {
    client: *Client,
    allocator: Allocator,
    worker: ?*Worker = null,
    worker_socket: if (WorkerSocket.needed) WorkerSocket else void = if (WorkerSocket.needed) .{} else {},
    queue: ?*CompletionQueue = null,
    queue_node: std.DoublyLinkedList.Node = .{},
    tag: usize = undefined,
    result: anyerror!Response = undefined,
    direct: ?*Io.net.Stream = null,
    session: ?*Session = null,
    stream: Stream = undefined,
    end: ?Io.Timestamp,
    flag: ?*const std.atomic.Value(bool),
    progress: Progress,
    reason: ?anyerror = null,
    done: Io.Event = .unset,
    node: std.DoublyLinkedList.Node = .{},
    registered: bool = false,
    completed: bool = false,

    fn init(c: *Client, a: Allocator, req: Request, end: ?Io.Timestamp) Pending {
        return .{ .client = c, .allocator = a, .end = end, .flag = req.cancel, .progress = .{ .io = c.io, .ms = req.idle_timeout_ms } };
    }

    fn workerSocket(p: *Pending) ?*WorkerSocket {
        return if (WorkerSocket.needed) &p.worker_socket else null;
    }

    fn monitored(p: *Pending) bool {
        return p.end != null or p.flag != null or p.progress.ms != 0;
    }

    fn armLocked(p: *Pending) void {
        const c = p.client;
        c.timers.append(&p.node);
        p.registered = true;
        const next = p.wakeTime(Io.Clock.awake.now(c.io));
        if (c.wake == null or next.compare(.lt, c.wake.?)) {
            c.wake = next;
            c.changed.signal(c.io);
        }
    }

    fn wakeTime(p: *Pending, now: Io.Timestamp) Io.Timestamp {
        const deadline = p.progress.deadline(p.end);
        if (p.flag == null) return deadline.?;
        const check = now.addDuration(.fromMilliseconds(50));
        return if (deadline) |end| if (end.compare(.lt, check)) end else check else check;
    }

    fn complete(p: *Pending) bool {
        const c = p.client;
        c.mutex.lockUncancelable(c.io);
        c.release();
        const completed = p.reason == null;
        if (completed) {
            if (p.registered) c.timers.remove(&p.node);
            p.completed = true;
            if (p.queue) |q| {
                if (@import("builtin").os.tag == .linux) {
                    // Stream completion holds the session lock too.
                    if (q.waiting_on) |s| {
                        std.debug.assert(p.session == s);
                        s.offerReader();
                    }
                }
                q.publishLocked(p);
            }
        }
        // Only successful handoffs can be reused. A concurrent cancel
        // owns the task until it has joined it outside this lock.
        var cached = false;
        if (completed and c.spare_count < c.options.max_idle_workers) {
            if (p.worker) |w| {
                w.next = c.spare;
                c.spare = w;
                c.spare_count += 1;
                p.worker = null;
                cached = true;
            }
        }
        c.mutex.unlock(c.io);
        if (completed) p.done.set(c.io);
        return cached;
    }

    fn completedStream(st: *Stream) void {
        const p: *Pending = @alignCast(@fieldParentPtr("stream", st));
        _ = p.complete();
    }

    fn enqueue(p: *Pending, req: Request) !bool {
        if (req.upload != null or !req.buffersResponse() or req.protocol == .http1 or
            (req.protocol == .auto and !std.ascii.startsWithIgnoreCase(req.url, "https://"))) return false;
        var buf: [Host.max_len]u8 = undefined;
        const target = prepare(req, &buf) catch return false;
        const session = Session.borrow(p.client, target.route, req.protocol, 1) orelse return false;
        errdefer session.release();
        p.session = session;
        p.stream = Stream.init(p.client.io, p.allocator, p.client.allocator, target.uri, req, if (req.protocol == .http3) .http3 else .http2);
        p.stream.detach = session;
        p.stream.terminal = completedStream;
        try session.enqueue(&p.stream);
        return true;
    }

    /// Exactly one of completion, explicit cancellation or timeout wins under
    /// the mutex. Never join an I/O task while holding the pool lock.
    fn stopLocked(p: *Pending, reason: anyerror) void {
        if (p.completed or p.reason != null) return;
        const c = p.client;
        if (p.registered) c.timers.remove(&p.node);
        p.reason = reason;
        c.mutex.unlock(c.io);
        if (p.direct) |socket| {
            interruptExpired(socket, c.io);
        } else if (p.session) |s| {
            s.abort(&p.stream, reason);
        } else {
            if (p.workerSocket()) |w| w.stop(c.io);
            p.worker.?.task.cancel(c.io);
        }
        c.mutex.lockUncancelable(c.io);
        if (p.queue) |q| q.publishLocked(p);
        p.done.set(c.io);
    }
};

/// One lazy deadline watcher for all async transfers. With no timed requests
/// it sleeps indefinitely. Only atomic cancellation flags require polling.
fn watch(self: *Client) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    again: while (true) {
        self.wake = null;
        const now = Io.Clock.awake.now(self.io);
        var it = self.timers.first;
        while (it) |node| : (it = node.next) {
            const p: *Pending = @alignCast(@fieldParentPtr("node", node));
            if (p.flag) |f| if (f.load(.acquire)) {
                p.stopLocked(error.Canceled);
                continue :again;
            };
            const next = p.wakeTime(now);
            if (next.compare(.lte, now)) {
                p.stopLocked(error.Timeout);
                continue :again;
            }
            if (self.wake == null or next.compare(.lt, self.wake.?)) self.wake = next;
        }
        const wait: Io.Timeout = if (self.wake) |at| .{ .deadline = .{ .clock = .awake, .raw = at } } else .none;
        self.changed.waitTimeout(self.io, &self.mutex, wait) catch |err| switch (err) {
            error.Canceled => return,
            error.Timeout => {},
        };
    }
}

/// Dispatch without blocking on network I/O. Admission is bounded even if
/// the Io implementation allows an unlimited number of worker threads.
pub fn start(self: *Client, a: Allocator, req: Request) !Future {
    const end = try self.reserve(req, true);
    errdefer self.release();
    const p = try self.allocator.create(Pending);
    errdefer self.allocator.destroy(p);
    p.* = .init(self, a, req, end);
    // Dispatch outside the pool lock. A very fast operation can finish
    // before registration, so check its state under the same lock.
    const transfer = p.progress.attach(req);
    if (!try p.enqueue(transfer)) try Worker.submit(p, transfer);
    if (p.monitored()) {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (p.completed) return .{ .pending = p };
        p.armLocked();
    }
    return .{ .pending = p };
}

/// Concurrent buffered fetches in input order. On success the caller owns
/// every response. On failure the client cancels and cleans up the group.
/// The request and result slices must have the same length.
pub fn fetchBatch(self: *Client, a: Allocator, requests: []const Request, results: []Response) anyerror!void {
    const n = requests.len;
    if (n != results.len) return error.InvalidBatchSize;
    if (n == 0) return;
    if (n > self.options.max_in_flight) return error.ClientBusy;
    if (n == 1) {
        results[0] = try self.fetch(a, requests[0]);
        return;
    }
    if (try self.multiplex(a, requests, results)) return;
    // Different origins, per-transfer deadlines and streaming callbacks
    // use the ordinary async path, so every request keeps its own policy.
    const futures = try self.allocator.alloc(Future, n);
    defer self.allocator.free(futures);
    var started: usize = 0;
    var received: usize = 0;
    errdefer {
        for (results[0..received]) |r| r.deinit(a);
        for (futures[received..started]) |*op| {
            if (op.pending != null) if (op.cancel(self.io)) |r| r.deinit(a) else |_| {};
        }
    }
    for (requests, futures) |req, *op| {
        op.* = try self.start(a, req);
        started += 1;
    }
    for (futures, results) |*op, *result| {
        // Io.Future.cancel on the outer batch must also interrupt a
        // stalled transfer on the mixed-protocol fallback path.
        try op.pending.?.done.wait(self.io);
        result.* = try op.await(self.io);
        received += 1;
    }
}

pub fn startBatch(self: *Client, a: Allocator, requests: []const Request, results: []Response) !Io.Future(anyerror!void) {
    return self.io.concurrent(fetchBatch, .{ self, a, requests, results });
}

fn multiplex(self: *Client, a: Allocator, requests: []const Request, results: []Response) !bool {
    const n = requests.len;
    const protocol = requests[0].protocol;
    if (protocol == .http3 and n > Session.max_h3_streams) return false;
    if (protocol == .http1 or (protocol == .auto and !std.ascii.startsWithIgnoreCase(requests[0].url, "https://"))) return false;
    for (requests) |req| {
        if (req.protocol != protocol or req.upload != null or req.receiver != null or req.cancel != null or req.timeout_ms != null or req.idle_timeout_ms != 0) return false;
    }
    var host: [Host.max_len]u8 = undefined;
    const target = try prepare(requests[0], &host);
    const streams = try self.allocator.alloc(Stream, n);
    defer self.allocator.free(streams);
    for (requests, streams, 0..) |req, *st, i| {
        var other: [Host.max_len]u8 = undefined;
        const endpoint = if (i == 0) target else try prepare(req, &other);
        if (!endpoint.route.matches(target.route)) return false;
        st.* = Stream.init(self.io, a, self.allocator, endpoint.uri, req, if (protocol == .http3) .http3 else .http2);
    }
    const before = self.active.fetchAdd(n, .monotonic);
    defer _ = self.active.fetchSub(n, .monotonic);
    if (before > self.options.max_in_flight - n) return error.ClientBusy;
    const session = if (protocol == .auto)
        Session.borrow(self, target.route, protocol, n) orelse return false
    else switch (try Session.acquire(self, target.route, target.proxy, protocol, n)) {
        .http1 => unreachable,
        .session => |s| s,
    };
    defer session.releaseGroup(n);
    defer for (streams) |*st| st.deinit();
    try session.requestGroup(streams);
    var received: usize = 0;
    errdefer for (results[0..received]) |r| r.deinit(a);
    for (streams, results) |*st, *result| {
        result.* = try st.take();
        received += 1;
    }
    return true;
}

/// Run in the current task. A pooled HTTP/1 socket can be interrupted by
/// the same deadline watcher used by start(). Dialing, callbacks and TLS
/// setup use a cancelable task so every stage remains interruptible.
pub fn fetch(self: *Client, a: Allocator, req: Request) !Response {
    return self.run(a, req, try self.reserve(req, false));
}

fn run(self: *Client, a: Allocator, req: Request, end: ?Io.Timestamp) anyerror!Response {
    defer self.release();
    if (end == null and req.cancel == null and req.idle_timeout_ms == 0) return self.exchange(a, req, null, true, null);
    var p = Pending.init(self, a, req, end);
    const progress = &p.progress;
    const transfer = progress.attach(req);
    var allow_cached = true;
    if (req.upload == null and (req.receiver == null or req.receiver.?.nonblocking)) {
        try self.io.checkCancel();
        var host: [Host.max_len]u8 = undefined;
        const target = try prepare(transfer, &host);
        if (req.protocol == .http1 or req.protocol == .auto) if (self.take(target.route)) |tcp| {
            if (try self.timedReuse(&p, tcp, target, transfer)) |reply| return reply;
            // Safe retry after an idle peer closed. Keep the original deadline.
            allow_cached = false;
        };
        if (allow_cached and (req.protocol == .http2 or req.protocol == .http3 or (req.protocol == .auto and target.route.tls))) {
            if (Session.borrow(self, target.route, req.protocol, 1)) |s| {
                defer s.release();
                return s.request(a, target.uri, transfer, .{ .timed = end });
            }
        }
    }
    var done: Io.Event = .unset;
    var worker = try self.io.concurrent(exchange, .{ self, a, transfer, &done, allow_cached, p.workerSocket() });
    errdefer {
        if (p.workerSocket()) |w| w.stop(self.io);
        if (worker.cancel(self.io)) |res| res.deinit(a) else |_| {}
    }
    try waitFor(self.io, &done, transfer, end);
    return worker.await(self.io);
}

/// Wait for response progress. The absolute deadline spans every chunk,
/// including the time spent in callbacks. Only idle time is reset.
pub fn waitFor(io: Io, done: *Io.Event, req: Request, end: ?Io.Timestamp) !void {
    if (req.cancel == null and end == null and req.progress == null) return done.wait(io);
    while (true) {
        if (req.cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
        var wait: Io.Timeout = .none;
        if (if (req.progress) |p| p.deadline(end) else end) |deadline| {
            const remaining = Io.Clock.awake.now(io).durationTo(deadline);
            if (remaining.nanoseconds <= 0) return error.Timeout;
            wait = .{ .duration = .{ .raw = remaining, .clock = .awake } };
        }
        if (done.isSet()) return;
        if (req.cancel != null and (wait == .none or wait.duration.raw.toMilliseconds() > 50))
            wait = .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } };
        done.waitTimeout(io, wait) catch |err| switch (err) {
            error.Timeout => continue,
            error.Canceled => return err,
        };
    }
}

pub fn isToken(value: Str) bool {
    if (value.len == 0) return false;
    for (value) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_\x60|~", c) == null) return false;
    return true;
}

pub fn isFieldValue(value: Str) bool {
    for (value) |ch| if ((ch < 32 and ch != '\t') or ch == 127) return false;
    return true;
}

pub fn checkHeaders(headers: []const Header) !void {
    if (headers.len > 128) return error.InvalidHeader;
    for (headers, 0..) |h, i| {
        if (!isToken(h.name) or !isFieldValue(h.value)) return error.InvalidHeader;
        for ([_]Str{ "Host", "Content-Length", "Connection", "Transfer-Encoding", "Accept-Encoding", "Proxy-Authorization", "Proxy-Connection", "Expect", "Upgrade", "Trailer", "TE" }) |name|
            if (std.ascii.eqlIgnoreCase(h.name, name)) return error.InvalidHeader;
        for (headers[0..i]) |prev| if (std.ascii.eqlIgnoreCase(h.name, prev.name)) return error.InvalidHeader;
    }
}

pub fn quic(self: *Client, options: Quic.Options) !*Quic {
    return Quic.connect(self, options);
}

pub fn webSocket(self: *Client, options: WebSocket.Options) !*WebSocket {
    return WebSocket.connect(self, options);
}

/// Resolve against the current hop into the caller's scratch arena.
/// The caller validates the next origin and chooses its proxy policy.
pub fn redirectUri(arena: Allocator, base: std.Uri, location: Str) !std.Uri {
    if (location.len > 8192) return error.RedirectTooLong;
    var storage = try arena.alloc(u8, location.len + 16384);
    @memcpy(storage[0..location.len], location);
    var next = try base.resolveInPlace(location.len, &storage);
    next.fragment = null;
    return next;
}

pub fn parseUrl(url: Str) !std.Uri {
    return parseEndpoint(url, false);
}

pub fn parseEndpoint(url: Str, websocket: bool) !std.Uri {
    for (url) |ch| if (ch <= 32 or ch == 127 or ch == '\\') return error.InvalidUrl;
    const uri = try std.Uri.parse(url);
    const ws = websocket and (std.ascii.eqlIgnoreCase(uri.scheme, "ws") or std.ascii.eqlIgnoreCase(uri.scheme, "wss"));
    if ((!ws and !std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) or
        uri.user != null or uri.password != null or uri.host == null or uri.fragment != null) return error.InvalidUrl;
    return uri;
}

fn routeHost(uri: std.Uri, buf: *[Host.max_len]u8) !Host {
    const name = (uri.host orelse return error.InvalidUrl).toRaw(buf) catch return error.InvalidUrl;
    if (name.len > 2 and name[0] == '[' and name[name.len - 1] == ']') {
        const bare = name[1 .. name.len - 1];
        _ = Ip.parse(bare, 0) catch return error.InvalidUrl;
        return .{ .bytes = bare };
    }
    return Host.init(name);
}

pub fn parseProxy(url: Str) !?std.Uri {
    if (url.len == 0) return null;
    const proxy = try std.Uri.parse(url);
    if (!std.ascii.eqlIgnoreCase(proxy.scheme, "http") and !std.ascii.eqlIgnoreCase(proxy.scheme, "https") and socks5.kindOf(proxy.scheme) == null) return error.UnsupportedProxy;
    if (proxy.host == null) return error.InvalidUrl;
    return proxy;
}

pub const Route = struct {
    host: Host,
    port: u16,
    tls: bool,
    proxy_url: Str,
    address: ?Ip,
    websocket: bool = false,

    pub fn init(uri: std.Uri, buf: *[Host.max_len]u8, address: ?Ip, proxy: Str) !Route {
        const tls = std.ascii.eqlIgnoreCase(uri.scheme, "https") or std.ascii.eqlIgnoreCase(uri.scheme, "wss");
        const port = uri.port orelse if (tls) @as(u16, 443) else 80;
        if (address) |ip| if (ip.getPort() != port or proxy.len != 0) return error.InvalidRoute;
        return .{ .host = try routeHost(uri, buf), .port = port, .tls = tls, .address = address, .proxy_url = proxy };
    }

    pub fn matches(a: Route, b: Route) bool {
        if (a.tls != b.tls or a.port != b.port or !a.host.eql(b.host) or !std.mem.eql(u8, a.proxy_url, b.proxy_url)) return false;
        if (a.address) |ip| return b.address != null and ip.eql(&b.address.?);
        return b.address == null;
    }
};

pub fn ensureCa(self: *Client, now: Io.Timestamp) !void {
    try self.ca_lock.lock(self.io);
    defer self.ca_lock.unlock(self.io);
    if (!self.ca_ready) {
        try self.ca_bundle.rescan(self.allocator, self.io, now);
        self.ca_ready = true;
    }
}

pub const Connection = struct {
    pub fn isHttp2(c: *const Connection) bool {
        return c.h2c or (c.secure != null and c.secure.?.client.alpn == .h2);
    }

    h2c: bool = false,
    large_buffers: ?[]u8 = null,
    storage_kind: StorageKind,
    node: std.DoublyLinkedList.Node = .{},
    idle_since: Io.Timestamp = undefined,
    idle_ms: u32 = std.math.maxInt(u32),
    route: Route,
    host_buffer: [Host.max_len]u8 = undefined,
    stream: Io.net.Stream,
    in: Io.net.Stream.Reader = undefined,
    out: Io.net.Stream.Writer = undefined,
    secure: ?*Secure = null,
    proxy_tls: ?*Secure = null,
    events: if (@import("builtin").os.tag == .windows) @import("http/tcp_windows.zig").Events else void = if (@import("builtin").os.tag == .windows) .{} else {},
    burst: if (@import("builtin").os.tag == .linux) @import("http/tcp_linux.zig") else void = undefined,

    pub fn streamTo(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        var vec = [_][]u8{limit.slice(try w.writableSliceGreedy(1))};
        const n = try r.vtable.readVec(r, &vec);
        w.advance(n);
        return n;
    }

    const Secure = struct {
        client: Tls,
        // Keep a partial maximum-size HTTP/2 frame (including its 9-byte
        // header) while decrypting the next full TLS record.
        read_buffer: [Tls.min_buffer_len + head_limit + 9]u8,
        write_buffer: [Tls.min_buffer_len]u8,

        fn destroy(s: *Secure, a: Allocator) void {
            s.client.clearKeys();
            a.destroy(s);
        }
    };

    // Keep both directions and Connection in one allocation. Read two
    // records at once on Linux so adjacent frames can share the same syscall.
    const StorageKind = enum { basic, websocket, multiplex };

    fn Storage(comptime kind: StorageKind) type {
        // Keep two records available for multiplexed writes on the
        // platforms that flush the first large upload separately.
        const os = @import("builtin").os.tag;
        const wide = (os == .windows or os == .linux) and kind == .multiplex;
        const tx_records = if (kind == .websocket or wide) 2 else 1;
        // On Linux a single non-blocking read can collect a full 64 KiB
        // burst of multiplexed records. Keep the OS receive window adaptive.
        const rx_records = if (@import("builtin").os.tag == .linux)
            (if (kind == .multiplex) 4 else 2)
        else
            tx_records;
        return struct {
            conn: Connection,
            rx: [Tls.min_buffer_len * rx_records]u8,
            tx: [Tls.min_buffer_len * tx_records]u8,

            fn create(client: *Client, stream: Io.net.Stream, route: Route) !*Connection {
                const storage = try client.allocator.create(@This());
                storage.conn = .{
                    .storage_kind = kind,
                    .stream = stream,
                    .route = route,
                    .in = stream.reader(client.io, &storage.rx),
                    .out = stream.writer(client.io, &storage.tx),
                };
                return &storage.conn;
            }

            fn destroy(c: *Connection, a: Allocator) void {
                const storage: *@This() = @alignCast(@fieldParentPtr("conn", c));
                a.destroy(storage);
            }
        };
    }

    /// HTTP/1 has exclusive use of both interfaces. Retain one allocation
    /// per bulk connection and size the output slice for this upload. The
    /// larger Windows writes avoid stalls across the socket send window.
    fn prepareBulk(c: *Connection, a: Allocator, size: usize) void {
        const windows = @import("builtin").os.tag == .windows;
        const rx_len = Tls.min_buffer_len * (if (windows) 8 else 4);
        const records: usize = if (!windows) 4 else if (size >= 512 << 10) 32 else 8;
        const total = rx_len + Tls.min_buffer_len * records;
        if (c.large_buffers) |buf| {
            if (total <= buf.len) {
                const tx = &c.out.interface;
                if (tx.end == 0) tx.buffer = buf[rx_len..total];
                return;
            }
        } else if (windows) {
            @import("http/tcp_windows.zig").bulkWindows(c.stream, 1 << 20, 1 << 20);
        }
        const buf = a.alloc(u8, total) catch return;
        const rx = &c.in.interface;
        const unread = rx.buffered();
        @memcpy(buf[0..unread.len], unread);
        rx.buffer = buf[0..rx_len];
        rx.seek = 0;
        rx.end = unread.len;
        c.growOutput(buf[rx_len..]);
        if (c.large_buffers) |old| a.free(old);
        c.large_buffers = buf;
    }

    /// Keep TLS and the nonblocking writer attached to the same interface.
    /// Only the connection's current writer may change this buffer.
    pub fn growOutput(c: *Connection, buf: []u8) void {
        const tx = &c.out.interface;
        std.debug.assert(buf.len >= tx.buffer.len);
        @memcpy(buf[0..tx.end], tx.buffered());
        tx.buffer = buf;
    }

    fn destroy(c: *Connection, a: Allocator) void {
        if (c.large_buffers) |buffers| a.free(buffers);
        if (@import("builtin").os.tag == .windows) c.events.deinit();
        switch (c.storage_kind) {
            inline else => |kind| Storage(kind).destroy(c, a),
        }
    }

    fn fromNode(node: *std.DoublyLinkedList.Node) *Connection {
        return @alignCast(@fieldParentPtr("node", node));
    }

    fn ioError(c: *Connection, err: anyerror) anyerror {
        if (c.in.err) |e| if (e == error.Canceled) return e;
        if (c.out.err) |e| if (e == error.Canceled) return e;
        return err;
    }

    pub fn input(c: *Connection) *Io.Reader {
        const tls = c.secure orelse c.proxy_tls orelse return &c.in.interface;
        return &tls.client.reader;
    }

    /// Convert a writer drain into a short scatter/gather send. Subsequent
    /// calls will provide unconsumed bytes and further copies of a splat.
    pub fn writeBuffers(w: *Io.Writer, data: []const []const u8, splat: usize, vec: anytype) u32 {
        var count: u32 = 0;
        for (0..1 + data.len - @as(usize, @intFromBool(splat == 0))) |i| {
            const bytes = if (i == 0) w.buffered() else data[i - 1];
            if (bytes.len == 0) continue;
            const n = @min(bytes.len, std.math.maxInt(u32));
            vec[count] = if (@hasField(@TypeOf(vec[0]), "buf"))
                .{ .buf = bytes.ptr, .len = @intCast(n) }
            else
                .{ .base = bytes.ptr, .len = n };
            count += 1;
            if (count == vec.len or n < bytes.len) break;
        }
        return count;
    }

    pub fn output(c: *Connection) *Io.Writer {
        const tls = c.secure orelse c.proxy_tls orelse return &c.out.interface;
        return &tls.client.writer;
    }

    pub fn reader(c: *Connection) std.http.Reader {
        return .{ .in = c.input(), .interface = undefined, .state = .ready, .side = .response, .max_head_len = head_limit };
    }

    pub fn flush(c: *Connection) !void {
        try c.output().flush();
    }

    pub fn close(c: *Connection, client: *Client) void {
        c.stream.close(client.io);
        if (c.secure) |s| s.destroy(client.allocator);
        if (c.proxy_tls) |s| s.destroy(client.allocator);
        client.allocator.free(c.route.proxy_url);
        c.destroy(client.allocator);
    }

    fn handshake(c: *Connection, client: *Client, host: Host, protocol: Protocol) !*Secure {
        const io = client.io;
        const now = Io.Clock.real.now(io);
        try client.ensureCa(now);
        const s = try client.allocator.create(Secure);
        errdefer client.allocator.destroy(s);
        var entropy: [Tls.Options.entropy_len]u8 = undefined;
        try io.randomSecure(&entropy);
        defer std.crypto.secureZero(u8, &entropy);
        s.client = try Tls.init(c.input(), c.output(), .{
            .host = .{ .explicit = host.bytes },
            .offer = switch (protocol) {
                .auto => .auto,
                .http1 => .http1,
                .http2 => .h2,
                .http3 => unreachable,
            },
            .ca = .{ .bundle = .{ .gpa = client.allocator, .io = io, .lock = &client.ca_lock, .bundle = &client.ca_bundle } },
            .read_buffer = &s.read_buffer,
            .write_buffer = &s.write_buffer,
            .entropy = &entropy,
            .realtime_now = now,
        });
        return s;
    }
};

fn take(self: *Client, route: Route) ?*Connection {
    const now = Io.Clock.awake.now(self.io);
    var garbage: std.DoublyLinkedList = .{};
    defer while (garbage.popFirst()) |node| Connection.fromNode(node).close(self);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var scan = self.idle.first;
    while (scan) |node| {
        scan = node.next;
        const c = Connection.fromNode(node);
        const limit = @min(self.options.idle_ms, c.idle_ms);
        if (c.idle_since.durationTo(now).toMilliseconds() < limit) continue;
        self.idle.remove(node);
        self.counts.idle -= 1;
        self.counts.idle_expired +%= 1;
        garbage.append(node);
    }
    var it = self.idle.last;
    while (it) |node| : (it = node.prev) {
        const c = Connection.fromNode(node);
        if (!c.route.matches(route)) continue;
        self.idle.remove(node);
        self.counts.idle -= 1;
        self.counts.reused +%= 1;
        return c;
    }
    return null;
}

fn recycle(self: *Client, c: *Connection) void {
    if (self.options.max_idle == 0 or self.options.idle_ms == 0 or c.idle_ms == 0) return c.close(self);
    self.mutex.lockUncancelable(self.io);
    const evicted = if (self.counts.idle == self.options.max_idle) self.idle.popFirst() else null;
    c.idle_since = Io.Clock.awake.now(self.io);
    self.idle.append(&c.node);
    if (evicted == null) self.counts.idle += 1 else self.counts.idle_evicted +%= 1;
    const other = if (self.counts.idle + self.pool.idle > self.options.max_idle) self.pool.evict() else null;
    self.mutex.unlock(self.io);
    if (other) |s| s.close();
    if (evicted) |node| Connection.fromNode(node).close(self);
}

fn proxyAuth(w: *Io.Writer, a: Allocator, proxy: std.Uri) !void {
    const user = proxy.user orelse return;
    var temp = std.heap.ArenaAllocator.init(a);
    defer temp.deinit();
    const ar = temp.allocator();
    const pair = try std.fmt.allocPrint(ar, "{s}:{s}", .{
        try user.toRawMaybeAlloc(ar),
        if (proxy.password) |pw| try pw.toRawMaybeAlloc(ar) else "",
    });
    try w.print("Proxy-Authorization: Basic {b64}\r\n", .{pair});
}

// Flushes are deliberately grouped at the HTTP/TLS frame boundary. Do not
// hold a short final write for a delayed TCP ACK from the peer.
fn noDelay(io: Io, stream: Io.net.Stream) Io.Cancelable!void {
    if (@import("builtin").os.tag == .windows) return @import("http/tcp_windows.zig").noDelay(io, stream);
    const posix = std.posix;
    const value: c_int = 1;
    posix.setsockopt(stream.socket.handle, posix.IPPROTO.TCP, posix.TCP.NODELAY, std.mem.asBytes(&value)) catch {};
}

pub fn connect(self: *Client, route: Route, proxy: ?std.Uri, protocol: Protocol) !*Connection {
    const a = self.allocator;
    var buf: [Host.max_len]u8 = undefined;
    const kind = if (proxy) |p| socks5.kindOf(p.scheme) else null;
    const host = if (proxy) |p| try routeHost(p, &buf) else route.host;
    const proxy_tls = proxy != null and std.ascii.eqlIgnoreCase(proxy.?.scheme, "https");
    const default_port: u16 = if (kind != null) socks5.default_port else if (proxy_tls) 443 else 80;
    const port = if (proxy) |p| p.port orelse default_port else route.port;
    if (proxy != null and host.eql(route.host) and port == route.port) return error.ProxyMisconfigured;
    const address = (route.address orelse Ip.parse(host.bytes, port)) catch null;
    const stream = if (address) |ip| try ip.connect(self.io, .{ .mode = .stream }) else try host.connect(self.io, port, .{ .mode = .stream });
    errdefer stream.close(self.io);
    try noDelay(self.io, stream);
    const multiplexed = protocol == .http2 or (protocol == .auto and route.tls);
    const layout: Connection.StorageKind = if (route.websocket)
        .websocket
    else if (multiplexed and (@import("builtin").os.tag == .linux or @import("builtin").os.tag == .windows))
        .multiplex
    else
        .basic;
    const c = switch (layout) {
        inline else => |layout_kind| try Connection.Storage(layout_kind).create(self, stream, route),
    };
    errdefer c.destroy(a);
    c.h2c = !route.tls and protocol == .http2;
    @memcpy(c.host_buffer[0..route.host.bytes.len], route.host.bytes);
    c.route.host = .{ .bytes = c.host_buffer[0..route.host.bytes.len] };
    c.route.proxy_url = try a.dupe(u8, route.proxy_url);
    errdefer a.free(c.route.proxy_url);
    if (proxy_tls) c.proxy_tls = try c.handshake(self, host, .http1);
    errdefer if (c.proxy_tls) |s| s.destroy(a);
    if (proxy) |p| {
        if (kind) |k| {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const target: socks5.Target = if (k == .socks5h)
                .{ .name = route.host.bytes }
            else
                .{ .ip = try socks5.resolve(self.io, route.host, route.port) };
            try socks5.handshake(c.input(), c.output(), target, route.port, .{
                .user = if (p.user) |u| try u.toRawMaybeAlloc(arena.allocator()) else "",
                .pass = if (p.password) |pw| try pw.toRawMaybeAlloc(arena.allocator()) else "",
            });
        } else if (route.tls or route.websocket) {
            const w = c.output();
            var authority: [Host.max_len + 8]u8 = undefined;
            const hostport = if (std.mem.indexOfScalar(u8, route.host.bytes, ':') != null)
                try std.fmt.bufPrint(&authority, "[{s}]:{d}", .{ route.host.bytes, route.port })
            else
                try std.fmt.bufPrint(&authority, "{s}:{d}", .{ route.host.bytes, route.port });
            try w.print("CONNECT {s} HTTP/1.1\r\nHost: {s}\r\n", .{ hostport, hostport });
            try proxyAuth(w, a, p);
            try w.writeAll("\r\n");
            try w.flush();
            var r = c.reader();
            const head = try receiveHead(&r, null, null);
            if (head.status != .ok) return error.ProxyConnectFailed;
        }
    }
    if (route.tls) c.secure = c.handshake(self, route.host, protocol) catch |err| return c.ioError(err);
    if (@import("builtin").os.tag == .windows) @import("http/tcp_windows.zig").install(c);
    if (@import("builtin").os.tag == .linux and c.proxy_tls == null)
        @import("http/tcp_linux.zig").install(c, self.options.burst_wait_us);
    self.mutex.lockUncancelable(self.io);
    self.counts.opened +%= 1;
    self.mutex.unlock(self.io);
    return c;
}

fn writePayload(w: *Io.Writer, req: Request, bytes: Str) !void {
    if (req.progress == null) return w.writeAll(bytes);
    var rest = bytes;
    while (rest.len > 0) {
        const n = @min(rest.len, 64 << 10);
        try w.writeAll(rest[0..n]);
        req.advance();
        rest = rest[n..];
    }
}

fn send(c: *Connection, a: Allocator, uri: std.Uri, proxy: ?std.Uri, req: Request) !void {
    const w = c.output();
    try w.print("{s} ", .{@tagName(req.method)});
    const forward = proxy != null and !c.route.tls and socks5.kindOf(proxy.?.scheme) == null;
    if (forward) try w.print("http://{f}", .{uri.fmt(.{ .authority = true })});
    try w.print("{f} HTTP/1.1\r\nHost: {f}\r\nAccept-Encoding: identity\r\n", .{
        uri.fmt(.{ .path = true, .query = true }), uri.fmt(.{ .authority = true }),
    });
    if (forward) try proxyAuth(w, a, proxy.?);
    if (req.upload != null) {
        try w.writeAll("Transfer-Encoding: chunked\r\n");
    } else if (req.method.requestHasBody() or req.body.len != 0) {
        try w.print("Content-Length: {d}\r\n", .{req.body.len});
    }
    for (req.headers) |h| try w.print("{s}: {s}\r\n", .{ h.name, h.value });
    try w.writeAll("\r\n");
    if (req.upload) |source| {
        const io = c.in.io;
        try c.flush();
        while (true) {
            try io.checkCancel();
            const bytes = try source.next(source.ctx, io) orelse break;
            if (bytes.len == 0) continue;
            try w.print("{x}\r\n", .{bytes.len});
            try writePayload(w, req, bytes);
            try w.writeAll("\r\n");
            try c.flush();
        }
        try w.writeAll("0\r\n\r\n");
    } else try writePayload(w, req, req.body);
    try c.flush();
}

fn receiveHead(r: *std.http.Reader, reused: ?*const Connection, idle_ms_out: ?*u32) !Head {
    // The standard parser expects decimal status digits. Check them before
    // parsing, and never pool ambiguous or upgraded responses.
    for (0..8) |index| {
        const raw = r.receiveHead() catch |err| {
            // A stale keep-alive can end with a FIN or an RST. The HTTP
            // reader leaves a partial head in its buffer. Never replay if
            // we received even an interim response, or a partial TLS record.
            if (index != 0) return if (err == error.HttpConnectionClosing) error.HttpRequestTruncated else err;
            if (err == error.ReadFailed and r.in.bufferedLen() == 0) {
                if (reused) |c| {
                    if (c.in.err != null and c.in.err.? == error.ConnectionResetByPeer and c.in.interface.bufferedLen() == 0 and
                        (c.proxy_tls == null or c.proxy_tls.?.client.reader.bufferedLen() == 0))
                        return error.ConnectionResetByPeer;
                }
            }
            return err;
        };
        if (raw.len < 12) return error.InvalidStatus;
        for (raw[9..12]) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidStatus;
        var head = try Head.parse(raw);
        const status = @backingInt(head.status);
        if (status < 100 or status >= 600 or status == 101) return error.InvalidStatus;
        if (head.transfer_encoding != .none and head.content_length != null) return error.InvalidResponse;
        if (status < 200) {
            r.state = .ready;
            continue;
        }
        var server_idle_ms: u32 = std.math.maxInt(u32);
        var it = head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "connection")) {
                var tokens = std.mem.tokenizeAny(u8, h.value, " \t,");
                while (tokens.next()) |t| if (std.ascii.eqlIgnoreCase(t, "close")) {
                    head.keep_alive = false;
                };
            } else if (std.ascii.eqlIgnoreCase(h.name, "keep-alive")) {
                var params = std.mem.tokenizeAny(u8, h.value, " \t,");
                while (params.next()) |param| {
                    const eq = std.mem.indexOfScalar(u8, param, '=') orelse continue;
                    const key = std.mem.trim(u8, param[0..eq], " \t");
                    const val = std.mem.trim(u8, param[eq + 1 ..], " \t\"");
                    if (std.ascii.eqlIgnoreCase(key, "timeout")) {
                        const secs = std.fmt.parseUnsigned(u32, val, 10) catch continue;
                        if (secs <= 1) {
                            head.keep_alive = false;
                            server_idle_ms = 0;
                        } else {
                            // Keep a 1-second margin below the peer's close timer so a
                            // non-idempotent POST never lands on an already-closed socket.
                            const safe_s = @min(secs - 1, std.math.maxInt(u32) / 1000);
                            server_idle_ms = @min(server_idle_ms, safe_s * 1000);
                        }
                    } else if (std.ascii.eqlIgnoreCase(key, "max")) {
                        const max_req = std.fmt.parseUnsigned(u32, val, 10) catch continue;
                        if (max_req <= 1) {
                            head.keep_alive = false;
                            server_idle_ms = 0;
                        }
                    }
                }
            }
        }
        if (idle_ms_out) |out| out.* = server_idle_ms;
        return head;
    }
    return error.InvalidResponse;
}

fn receiveBody(a: Allocator, r: *std.http.Reader, req: Request, head: Head, mode: BodyMode) ![]u8 {
    if (head.content_encoding != .identity) return error.UnsupportedEncoding;
    const limit = req.bodyLimit();
    if ((head.content_length orelse 0) > limit) return error.StreamTooLong;
    var buf: [8192]u8 = undefined;
    const in = r.bodyReader(&buf, head.transfer_encoding, head.content_length);
    if (mode == .buffer and req.progress == null) {
        if (head.content_length) |len| {
            const bytes = if (req.response_buffer) |out| out[0..@intCast(len)] else try a.alloc(u8, @intCast(len));
            errdefer if (req.response_buffer == null) a.free(bytes);
            if (try in.readSliceShort(bytes) != len) return error.TruncatedResponse;
            return bytes;
        }
        if (req.response_buffer == null) return in.allocRemaining(a, .limited(limit));
    }
    var collected: std.ArrayList(u8) = .empty;
    defer collected.deinit(a);
    const feed = if (mode == .stream) req.receiver.?.on_chunk orelse return error.MissingReceiver else null;
    var total: usize = 0;
    while (true) {
        if (in.bufferedLen() == 0) in.fillMore() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        const data = in.buffered();
        if (data.len > limit - total) return error.StreamTooLong;
        req.advance();
        if (req.response_buffer) |out| {
            @memcpy(out[total..][0..data.len], data);
        } else if (feed) |on_chunk| {
            try on_chunk(req.receiver.?.ctx, data);
        } else try collected.appendSlice(a, data);
        total += data.len;
        in.tossBuffered();
    }
    if (head.content_length) |len| if (total != len) return error.TruncatedResponse;
    if (req.response_buffer) |out| return out[0..total];
    return collected.toOwnedSlice(a);
}

const Endpoint = struct {
    uri: std.Uri,
    route: Route,
    proxy: ?std.Uri,
};

fn prepare(req: Request, buf: *[Host.max_len]u8) !Endpoint {
    const uri = try parseUrl(req.url);
    if (req.response_buffer != null and req.receiver != null) return error.InvalidReceiver;
    if (req.upload != null and req.body.len != 0) return error.InvalidUpload;
    if (req.method == .CONNECT or req.method == .TRACE or
        ((req.body.len != 0 or req.upload != null) and !req.method.requestHasBody() and req.method != .DELETE)) return error.InvalidMethod;
    try checkHeaders(req.headers);
    const route = try Route.init(uri, buf, req.address, req.proxy_url);
    return .{ .uri = uri, .route = route, .proxy = try checkedProxy(route, req.protocol) };
}

pub fn checkedProxy(route: Route, protocol: Protocol) !?std.Uri {
    const proxy = try parseProxy(route.proxy_url);
    if (protocol == .http3 and (!route.tls or proxy != null)) return error.InvalidRoute;
    if (protocol == .http2 and !route.tls and proxy != null and socks5.kindOf(proxy.?.scheme) == null) return error.UnsupportedProxy;
    return proxy;
}

fn interruptExpired(socket: *Io.net.Stream, io: Io) void {
    if (@import("builtin").os.tag == .windows and @import("http/tcp_windows.zig").interrupt(socket, io)) return;
    socket.shutdown(io, .both) catch {};
}

fn timedReuse(self: *Client, p: *Pending, tcp: *Connection, target: Endpoint, req: Request) !?Response {
    var reusable = false;
    defer if (reusable) self.recycle(tcp) else tcp.close(self);
    {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        try self.ensureWatcherLocked();
        p.direct = &tcp.stream;
        p.armLocked();
    }
    const result = self.http1(tcp, p.allocator, req, target, true, &reusable, null);
    self.mutex.lockUncancelable(self.io);
    if (p.reason) |reason| {
        self.mutex.unlock(self.io);
        // The watcher drops the mutex around shutdown. Hold the socket
        // and the stack event until it has finished using both.
        p.done.waitUncancelable(self.io);
        self.mutex.lockUncancelable(self.io);
        self.mutex.unlock(self.io);
        reusable = false;
        if (result) |reply| {
            if (reply) |r| r.deinit(p.allocator);
        } else |_| {}
        return reason;
    }
    self.timers.remove(&p.node);
    self.mutex.unlock(self.io);
    return result;
}

fn exchange(self: *Client, a: Allocator, req: Request, done: ?*Io.Event, allow_cached: bool, socket: ?*WorkerSocket) anyerror!Response {
    defer if (done) |e| e.set(self.io);
    try self.io.checkCancel();
    var buf: [Host.max_len]u8 = undefined;
    const target = try prepare(req, &buf);
    const route = target.route;
    const tls = route.tls;
    const proxy = target.proxy;
    const cached = if (allow_cached and (req.protocol == .http1 or req.protocol == .auto)) self.take(route) else null;
    var c = cached orelse if ((req.protocol == .auto and tls) or req.protocol == .http2 or req.protocol == .http3)
        switch (try Session.acquire(self, route, proxy, req.protocol, 1)) {
            .http1 => |tcp| tcp,
            .session => |s| {
                defer s.release();
                return s.request(a, target.uri, req, .direct);
            },
        }
    else
        try self.connect(route, proxy, .http1);
    var reusable = false;
    defer if (reusable) self.recycle(c) else c.close(self);
    if (try self.http1(c, a, req, target, cached != null, &reusable, socket)) |r| return r;
    try self.io.checkCancel();
    const fresh = try self.connect(route, proxy, .http1);
    c.close(self);
    c = fresh;
    return (try self.http1(c, a, req, target, false, &reusable, socket)).?;
}

/// Pull-based HTTP/1.1 GET, e.g. a subscription that must be established
/// before the caller submits a separate request. The caller owns the read
/// loop and its cancellation scope. Keep this value still once bodyReader
/// is called. Header slices expire on the first body read.
pub const Download = struct {
    client: *Client,
    conn: *Connection,
    head: Head,
    parser: std.http.Reader,

    pub fn bodyReader(d: *Download, buf: []u8) *Io.Reader {
        const status = @backingInt(d.head.status);
        if (status == 204 or status == 304) return d.parser.bodyReader(buf, .none, 0);
        return d.parser.bodyReader(buf, d.head.transfer_encoding, d.head.content_length);
    }

    pub fn deinit(d: *Download) void {
        const client = d.client;
        defer client.release();
        // A caller may return at any point, even before consuming the body.
        if (d.parser.state == .ready and d.head.keep_alive and d.parser.in.bufferedLen() == 0 and
            (d.head.content_length != null or d.head.transfer_encoding == .chunked))
        {
            d.client.recycle(d.conn);
        } else d.conn.close(d.client);
        d.* = undefined;
    }
};

pub const DownloadOptions = struct {
    url: Str,
    headers: []const Header = &.{},
    address: ?Ip = null,
    proxy_url: Str = "",
};

pub fn openDownload(self: *Client, opts: DownloadOptions) !Download {
    const req: Request = .{ .url = opts.url, .headers = opts.headers, .address = opts.address, .proxy_url = opts.proxy_url, .protocol = .http1 };
    _ = try self.reserve(req, false);
    errdefer self.release();
    var host: [Host.max_len]u8 = undefined;
    const target = try prepare(req, &host);
    var cached = self.take(target.route);
    while (true) {
        const c = cached orelse try self.connect(target.route, target.proxy, .http1);
        errdefer c.close(self);
        var parser = c.reader();
        if (try self.requestHead(c, &parser, self.allocator, req, target, cached != null)) |head| {
            if (head.content_encoding != .identity) return error.UnsupportedEncoding;
            return .{ .client = self, .conn = c, .head = head, .parser = parser };
        }
        try self.io.checkCancel();
        c.close(self);
        cached = null;
    }
}

// A null result is the one retryable case. Only safe reads on a reused
// socket, before a response or callback, can proceed on a new connection.
fn requestHead(self: *Client, c: *Connection, reader: *std.http.Reader, a: Allocator, req: Request, target: Endpoint, reused: bool) !?Head {
    const retry = reused and (req.method == .GET or req.method == .HEAD);
    if (req.body.len > 64 << 10 and c.secure != null)
        c.prepareBulk(self.allocator, req.body.len);
    send(c, a, target.uri, target.proxy, req) catch |err| {
        const cause = c.ioError(err);
        if (retry and cause == error.WriteFailed) {
            self.mutex.lockUncancelable(self.io);
            self.counts.retry_write +%= 1;
            self.mutex.unlock(self.io);
            return null;
        }
        return cause;
    };
    const head = receiveHead(reader, if (retry) c else null, &c.idle_ms) catch |err| {
        const cause = c.ioError(err);
        if (retry and (cause == error.HttpConnectionClosing or cause == error.ConnectionResetByPeer)) {
            self.mutex.lockUncancelable(self.io);
            if (cause == error.HttpConnectionClosing) {
                self.counts.retry_eof +%= 1;
            } else self.counts.retry_reset +%= 1;
            self.mutex.unlock(self.io);
            return null;
        }
        return cause;
    };
    if (req.headers_at) |at| at.* = Io.Clock.awake.now(self.io);
    req.advance();
    return head;
}

fn http1(self: *Client, c: *Connection, a: Allocator, req: Request, target: Endpoint, reused: bool, reusable: *bool, socket: ?*WorkerSocket) !?Response {
    if (socket) |w| try w.attach(self.io, &c.stream);
    defer if (socket) |w| w.detach(self.io, reusable);
    var reader = c.reader();
    const head = try self.requestHead(c, &reader, a, req, target, reused) orelse return null;
    var result: Response = .{ .status = @backingInt(head.status), .borrowed_body = req.response_buffer != null };
    errdefer result.deinit(a);
    if (req.capture_headers) result.headers = try a.dupe(u8, head.bytes);
    const mode = if (req.receiver) |sink| try sink.on_head(sink.ctx, head) else .buffer;
    if (mode == .skip) return result;
    const no_body = req.method == .HEAD or result.status == 204 or result.status == 304;
    if (!no_body) result.body = receiveBody(a, &reader, req, head, mode) catch |err| switch (err) {
        error.PrefixComplete => return result,
        else => return c.ioError(err),
    };
    const framed = head.content_length != null or head.transfer_encoding == .chunked;
    if (framed and !no_body and reader.state != .ready) return error.TruncatedResponse;
    reusable.* = head.keep_alive and (no_body or framed) and reader.in.bufferedLen() == 0;
    if (!reusable.*) {
        self.mutex.lockUncancelable(self.io);
        if (!head.keep_alive)
            self.counts.peer_close +%= 1
        else if (!no_body and !framed)
            self.counts.incomplete_framing +%= 1
        else
            self.counts.trailing_bytes +%= 1;
        self.mutex.unlock(self.io);
    }
    return result;
}

test {
    _ = WebSocket;
    _ = WebSocket.Frame;
    _ = Quic;
    _ = @import("http/quic.zig");
    _ = @import("http_client_test.zig");
}
