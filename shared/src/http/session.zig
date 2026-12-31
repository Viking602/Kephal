//! Origin-scoped multiplexed connections. The pool lock owns references and
//! connection establishment. Each session owns its stream lock and one reader.
//! No network operation, task join or user callback runs under the pool lock.
const std = @import("std");
const Client = @import("../http_client.zig");
const Stream = @import("stream.zig");
const Http2 = @import("http2.zig");
const Http3 = @import("http3.zig");
pub const max_h3_streams = @import("quic.zig").max_streams;
const Session = @This();
const linux = @import("builtin").os.tag == .linux;
const Io = std.Io;
const List = std.DoublyLinkedList;
const Allocator = std.mem.Allocator;

pub const Pool = struct {
    sessions: List = .{},
    idle: usize = 0,
    dialing: List = .{},
    changed: Io.Condition = .init,

    pub fn deinit(pool: *Pool) void {
        std.debug.assert(pool.dialing.first == null);
        while (pool.sessions.popFirst()) |node| fromNode(node).close();
    }

    // Called under Client.mutex. The caller joins the detached reader outside.
    pub fn evict(pool: *Pool) ?*Session {
        var it = pool.sessions.first;
        while (it) |node| : (it = node.next) {
            const s = fromNode(node);
            if (s.refs != 0) continue;
            pool.sessions.remove(node);
            pool.idle -= 1;
            return s;
        }
        return null;
    }
};

const Dial = struct {
    route: Client.Route,
    h3: bool,
    node: List.Node = .{},
};

pub const Lease = union(enum) {
    http1: *Client.Connection,
    session: *Session,
};

client: *Client,
driver: union(enum) { http2: *Http2, http3: *Http3 },
node: List.Node = .{},
refs: usize = 1,
idle_since: Io.Timestamp = undefined,
draining: std.atomic.Value(bool) = .init(false),

mutex: Io.Mutex = .init,
reader: ?Io.Future(void) = null,
writer: ?Io.Future(void) = null,
closing: bool = false,
submit_lock: Io.Mutex = .init,
submitted: Io.Event = .unset,
submit_timer: if (linux) ?@import("udp_linux.zig").SubmitTimer else void = if (linux) null else {},
queued: List = .{},
drive_pending: bool = false,
streams: List = .{},
heads: List = .{},
by_id: [64]?*Stream = @splat(null),
waiting: bool = false,
failure: ?anyerror = null,
handoff: if (linux) Handoff else void = if (linux) .{} else {},

fn fromNode(node: *List.Node) *Session {
    return @alignCast(@fieldParentPtr("node", node));
}

fn route(self: *Session) Client.Route {
    return switch (self.driver) {
        .http2 => |h| h.tcp.route,
        .http3 => |h| h.route,
    };
}

// Entry to a warm session does not block on reads or socket writes. A
// dedicated writer drains a burst in one pass, sharing the TLS/UDP flush.
pub fn borrow(client: *Client, origin: Client.Route, protocol: Client.Protocol, count: usize) ?*Session {
    const io = client.io;
    client.mutex.lockUncancelable(io);
    defer client.mutex.unlock(io);
    var it = client.pool.sessions.last;
    while (it) |node| : (it = node.prev) {
        const s = fromNode(node);
        if ((s.driver == .http3) != (protocol == .http3) or s.draining.load(.acquire) or !s.route().matches(origin)) continue;
        if (s.refs == 0 and s.idle_since.untilNow(io, .awake).toMilliseconds() >= client.options.idle_ms) continue;
        if (s.hasCapacity(count)) return s.retainLocked(count);
    }
    return null;
}

fn hasCapacity(s: *Session, count: usize) bool {
    return s.driver != .http3 or s.refs + count <= max_h3_streams;
}

fn retainLocked(s: *Session, count: usize) *Session {
    const c = s.client;
    if (s.refs == 0) c.pool.idle -= 1;
    s.refs += count;
    c.counts.reused +%= count;
    return s;
}

fn startWriterLocked(s: *Session) !void {
    if (s.closing) return error.ConnectionClosed;
    if (s.writer != null) return;
    const io = s.client.io;
    if (linux and s.driver == .http3 and s.client.options.coalesce_us != 0)
        s.submit_timer = @import("udp_linux.zig").SubmitTimer.init(io);
    errdefer s.closeSubmitTimer();
    s.writer = try io.concurrent(writeLoop, .{s});
}

pub fn ensureWriter(s: *Session) !void {
    const io = s.client.io;
    try s.submit_lock.lock(io);
    defer s.submit_lock.unlock(io);
    try s.startWriterLocked();
}

fn closeSubmitTimer(s: *Session) void {
    if (linux) if (s.submit_timer) |timer| {
        timer.file.close(s.client.io);
        s.submit_timer = null;
    };
}

/// Under submit_lock. Keep the event as the source of truth so a waiting
/// caller can help the writer before the one-shot timer fires.
fn notifyLocked(s: *Session, delay_us: u8) !void {
    try s.startWriterLocked();
    if (linux) if (s.submit_timer) |timer| {
        if (s.submitted.isSet()) return;
        try timer.arm(delay_us);
    };
    s.submitted.set(s.client.io);
}

fn awaitWork(s: *Session, io: Io) Io.Cancelable!void {
    if (linux) if (s.submit_timer) |timer| {
        if (timer.wait(io)) |_| return else |err| {
            if (err == error.Canceled) return error.Canceled;
            s.submit_lock.lockUncancelable(io);
            s.closeSubmitTimer();
            s.submit_lock.unlock(io);
        }
    };
    return s.submitted.wait(io);
}

pub fn enqueue(s: *Session, st: *Stream) !void {
    const io = s.client.io;
    try s.submit_lock.lock(io);
    defer s.submit_lock.unlock(io);
    if (s.queued.first == null) {
        const batchable = st.terminal != null and st.req.cancel == null and st.req.idle_timeout_ms == 0;
        try s.notifyLocked(if (batchable) s.client.options.coalesce_us else 0);
    }
    s.queued.append(&st.node);
}

/// Send a new chunk, a stream reset, or a pending sibling on the
/// writer task. Coalesce the signal with any new request submissions.
pub fn scheduleDrive(s: *Session) void {
    const io = s.client.io;
    s.submit_lock.lockUncancelable(io);
    // Uploads always have a writer. For a reset on a direct request,
    // fall back to a protected flush if a task cannot be created.
    s.notifyLocked(0) catch {
        s.submit_lock.unlock(io);
        const was = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(was);
        return s.drive();
    };
    defer s.submit_lock.unlock(io);
    s.drive_pending = true;
}

fn writeLoop(s: *Session) void {
    const io = s.client.io;
    while (true) {
        s.awaitWork(io) catch return;
        // HTTP/2 also uses this event to drain its wire buffer. It
        // must run even if there are no newly queued streams.
        if (!linux or s.driver != .http3) {
            s.mutex.lock(io) catch return;
        } else if (!s.mutex.tryLock()) {
            // The caller may already be sending this queue in helpPending.
            // Avoid parking on its receive lock just to find an empty list.
            // An awaiting caller can have taken our entire queue.
            s.submit_lock.lock(io) catch return;
            const empty = s.queued.first == null and !s.drive_pending;
            if (empty) s.submitted.reset();
            s.submit_lock.unlock(io);
            if (empty) continue;
            s.mutex.lock(io) catch return;
        }
        defer s.mutex.unlock(io);
        s.submit_lock.lockUncancelable(io);
        s.submitted.reset();
        if (linux and s.driver == .http2) s.driver.http2.upload_turn = .filling;
        s.beginWrites(null);
        if (linux and s.driver == .http2) {
            const d = s.driver.http2;
            if (d.upload_turn == .awaiting and s.failure == null) {
                // Yield the mutex to the reader. A new submission wakes
                // this same event. Never depend on the peer for progress.
                s.mutex.unlock(io);
                const wake = s.submitted.waitTimeout(io, .{ .duration = .{
                    .clock = .awake,
                    .raw = .fromMicroseconds(480),
                } });
                s.mutex.lockUncancelable(io);
                d.upload_turn = .unrestricted;
                wake catch |err| switch (err) {
                    error.Canceled => return,
                    error.Timeout => {},
                };
                if (s.waiting and s.failure == null) s.drive();
            } else d.upload_turn = .unrestricted;
        }
        if (s.driver == .http2 and s.failure == null)
            s.driver.http2.drainUpload(s) catch |err| s.stop(err);
    }
}

/// Called with both locks. A timer already read by the writer can
/// race with a disarm. The queue and event are reconciled under submit_lock.
/// An awaiting caller can take its queue while that writer is waking up.
fn beginWrites(s: *Session, end: ?Io.Timestamp) void {
    if (linux) if (s.submit_timer) |timer| {
        if (s.submitted.isSet()) {
            timer.disarm();
            s.submitted.reset();
        }
    };
    var requests = s.queued;
    const resume_drive = s.drive_pending;
    s.drive_pending = false;
    s.queued = .{};
    s.submit_lock.unlock(s.client.io);
    if (requests.first == null and !resume_drive) return;
    if (s.draining.load(.acquire)) {
        while (requests.popFirst()) |node| {
            const st = Stream.fromNode(node);
            st.stage = .detached;
            st.fail(s.failure orelse error.StreamRefused);
        }
        // GOAWAY can still permit uploads on already accepted streams.
        if (resume_drive and s.failure == null) s.driveUntil(end);
        return;
    }
    while (requests.popFirst()) |node| {
        const st = Stream.fromNode(node);
        st.stage = .active;
        s.streams.append(node);
    }
    s.driveUntil(end);
}

/// Coalesce adjacent asynchronous submissions while awaiting their results.
/// Do not wait for either lock or interrupt a read already in progress.
/// The caller can finish siblings too. One reader owns the TLS decoder
/// or UDP receive buffer at a time, even when several futures are awaited.
pub fn helpPending(s: *Session, st: *Stream, end: ?Io.Timestamp) void {
    if (!linux or !s.mutex.tryLock()) return;
    const io = s.client.io;
    defer s.mutex.unlock(io);
    if (st.done() or s.failure != null or s.draining.load(.acquire)) return;
    if (!Handoff.hasTime(io, end)) return;
    switch (s.driver) {
        inline else => |d| if (!d.canHandoff()) return,
    }
    const old = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(old);
    const r = &s.handoff;
    const take = r.owner == .free;
    if (take) {
        // Claim first so drive() won't wake a second reader for this burst.
        r.claimReader();
    }
    // Let the writer keep ownership of a group of timed uploads.
    // QUIC can transmit with a deadline and recover individual packets.
    if ((end == null or s.driver == .http3) and s.submitted.isSet() and s.submit_lock.tryLock())
        s.beginWrites(end);
    const active = st.stage != .detached and !st.done() and s.failure == null;
    if (take) {
        switch (s.driver) {
            inline else => |d| if (active) r.receive(s, st, d, end) catch {} else r.release(s, d),
        }
    } else if (active and r.owner == .background) r.prefer_caller = true;
}

// The queue already owns every reference. Concurrent submissions can
// still arrive, so the writer and reader must always remain available.
pub fn helpQueue(s: *Session, q: *Client.CompletionQueue) Io.Cancelable!void {
    const io = s.client.io;
    try s.mutex.lock(io);
    defer s.mutex.unlock(io);
    if (s.failure != null or s.draining.load(.acquire) or q.available.isSet()) return;
    const driver = s.driver.http3;
    if (!driver.canHandoff()) return;
    const r = &s.handoff;
    const take = r.owner == .free;
    if (take) r.claimReader();
    const old = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(old);
    _ = s.sendQueued();
    if (take) try r.receive(s, q, driver, null);
}

/// The stream terminal callback holds both locks. The owner collects the
/// result without borrowing any session pointers from the publishing task.
pub fn offerReader(s: *Session) void {
    if (s.handoff.owner == .free) s.handoff.offered = true;
}

/// After draining an input burst, include fresh requests in the same
/// protocol flush. Never delay a pending upload or reset.
pub fn sendQueued(s: *Session) bool {
    if (!s.submitted.isSet() or s.draining.load(.acquire) or !s.submit_lock.tryLock()) return false;
    if (s.queued.first == null or s.drive_pending) {
        s.submit_lock.unlock(s.client.io);
        return false;
    }
    s.beginWrites(null);
    return true;
}

pub fn abort(s: *Session, st: *Stream, err: anyerror) void {
    const io = s.client.io;
    s.mutex.lockUncancelable(io);
    defer s.mutex.unlock(io);
    if (st.head_state == .queued) {
        // No callback has borrowed this context yet. A sibling may even
        // be canceling us from its own on_head. Never wait for it here.
        s.heads.remove(&st.head_node);
        st.head_state = .idle;
        st.err = err;
        s.retireLocked(st);
        st.signal(); // Also release the deferred terminal signal after FIN.
        return;
    }
    if (st.head_state == .running) {
        // stopLocked already reserved completion for cancellation. Wait
        // for the reader to stop borrowing the callback context before
        // allowing the caller to destroy its Future.
        st.err = err;
        s.mutex.unlock(io);
        st.ready.waitUncancelable(io);
        s.mutex.lockUncancelable(io);
    }
    s.retireLocked(st);
    st.fail(err);
}

/// Only opted-in, nonblocking header consumers enter this queue. The
/// decoder is at a safe boundary before the mutex is yielded. A callback
/// may enqueue a new request. Chunk consumers keep independent tasks.
pub fn deliverHeads(s: *Session) void {
    const io = s.client.io;
    while (s.heads.popFirst()) |node| {
        const st: *Stream = @alignCast(@fieldParentPtr("head_node", node));
        std.debug.assert(st.head_state == .queued);
        if (st.err == null) {
            st.head_state = .running;
            s.mutex.unlock(io);
            const mode = st.deliverHead();
            s.mutex.lockUncancelable(io);
            st.mode = mode catch |err| blk: {
                st.err = err;
                break :blk .skip;
            };
            if (st.mode == .stream) st.err = error.MissingReceiver;
        }
        st.head_delivered = true;
        st.head_state = .idle;
        st.ready.set(io);
        if (!st.ended and (st.err != null or st.mode == .skip)) {
            s.retireLocked(st);
            st.ended = true;
        }
        if (st.done()) st.signal() else if (st.paused) s.resumeStream(st);
    }
}

/// Called under mutex at the terminal frame. A fully closed stream needs
/// no reset or further driver work. Remove it before publishing completion
/// so its owner can collect the result while other streams are still read.
pub fn detachFinished(s: *Session, st: *Stream) void {
    if (!st.ended or !st.send_fin) return;
    std.debug.assert(st.stage == .active);
    if (s.driver == .http3) s.driver.http3.forget(st.id.?);
    s.unlist(st);
    st.stage = .detached;
}

pub fn joined(s: *Session, st: *Stream) !Client.Response {
    defer s.release();
    defer st.deinit();
    return s.collect(st);
}

fn collect(s: *Session, st: *Stream) !Client.Response {
    if (st.stage != .detached) s.remove(st);
    return st.take();
}

pub fn acquire(client: *Client, origin: Client.Route, proxy: ?std.Uri, protocol: Client.Protocol, count: usize) !Lease {
    const io = client.io;
    const pool = &client.pool;
    const want_h3 = protocol == .http3;
    var dial: Dial = .{ .route = origin, .h3 = want_h3 };
    var waited = false;
    try client.mutex.lock(io);
    retry: while (true) {
        const now = Io.Clock.awake.now(io);
        var it = pool.sessions.last;
        while (it) |node| : (it = node.prev) {
            const s = fromNode(node);
            const closing = s.draining.load(.acquire);
            if (s.refs == 0 and (closing or s.idle_since.durationTo(now).toMilliseconds() >= client.options.idle_ms)) {
                pool.sessions.remove(node);
                pool.idle -= 1;
                client.mutex.unlock(io);
                s.close();
                try client.mutex.lock(io);
                continue :retry;
            }
            if (closing or (s.driver == .http3) != want_h3 or !s.route().matches(origin)) continue;
            if (!s.hasCapacity(count)) continue;
            _ = s.retainLocked(count);
            client.mutex.unlock(io);
            return .{ .session = s };
        }

        // Coalesce a cold burst into one DNS lookup and handshake. If the
        // server negotiated HTTP/1.1, allow waiters to open parallel sockets.
        it = pool.dialing.first;
        while (it) |node| : (it = node.next) {
            const other: *Dial = @alignCast(@fieldParentPtr("node", node));
            if (other.h3 != want_h3 or !other.route.matches(origin)) continue;
            if (waited and protocol == .auto) break;
            pool.changed.wait(io, &client.mutex) catch |err| {
                client.mutex.unlock(io);
                return err;
            };
            waited = true;
            continue :retry;
        }
        pool.dialing.append(&dial.node);
        client.mutex.unlock(io);
        break;
    }
    defer {
        client.mutex.lockUncancelable(io);
        pool.dialing.remove(&dial.node);
        pool.changed.broadcast(io);
        client.mutex.unlock(io);
    }

    const s = try client.allocator.create(Session);
    errdefer client.allocator.destroy(s);
    if (want_h3) {
        s.* = .{ .client = client, .driver = .{ .http3 = try Http3.open(client, origin) } };
    } else {
        const c = try client.connect(origin, proxy, protocol);
        if (!c.isHttp2()) {
            client.allocator.destroy(s);
            return .{ .http1 = c };
        }
        errdefer c.close(client);
        s.* = .{ .client = client, .driver = .{ .http2 = try Http2.open(client, c) } };
        if (linux and c.proxy_tls == null) @import("tcp_linux.zig").multiplex(c, s);
    }
    errdefer s.destroyDriver();
    if (s.driver == .http3) try s.driver.http3.startTimer(s);
    s.reader = try io.concurrent(readLoop, .{s});
    client.mutex.lockUncancelable(io);
    if (want_h3) client.counts.opened +%= 1;
    s.refs = count;
    client.counts.reused +%= count - 1;
    pool.sessions.append(&s.node);
    client.mutex.unlock(io);
    return .{ .session = s };
}

pub fn release(self: *Session) void {
    self.releaseGroup(1);
}

pub fn releaseGroup(self: *Session, count: usize) void {
    const c = self.client;
    c.mutex.lockUncancelable(c.io);
    self.refs -= count;
    if (self.refs != 0) {
        c.mutex.unlock(c.io);
        return;
    }
    c.pool.sessions.remove(&self.node);
    if (self.draining.load(.acquire) or c.options.idle_ms == 0 or c.options.max_idle == 0) {
        c.mutex.unlock(c.io);
        return self.close();
    }
    self.idle_since = Io.Clock.awake.now(c.io);
    c.pool.sessions.append(&self.node);
    c.pool.idle += 1;
    const evicted = if (c.pool.idle + c.counts.idle > c.options.max_idle) c.pool.evict() else null;
    c.mutex.unlock(c.io);
    if (evicted) |old| old.close();
}

fn destroyDriver(self: *Session) void {
    switch (self.driver) {
        inline else => |d| d.close(self.client),
    }
}

pub fn close(self: *Session) void {
    std.debug.assert(self.refs == 0);
    // A final control frame from the reader could encounter backpressure
    // even after the last reference has been returned to the pool.
    self.submit_lock.lockUncancelable(self.client.io);
    self.closing = true;
    self.submit_lock.unlock(self.client.io);
    if (self.writer) |*task| task.cancel(self.client.io);
    self.closeSubmitTimer();
    if (self.reader) |*task| task.cancel(self.client.io);
    self.destroyDriver();
    self.client.allocator.destroy(self);
}

fn readLoop(s: *Session) void {
    const io = s.client.io;
    s.mutex.lockUncancelable(io);
    defer s.mutex.unlock(io);
    switch (s.driver) {
        inline else => |d| s.readAll(d) catch |err| s.stop(err),
    }
}

fn readAll(s: *Session, driver: anytype) !void {
    const io = s.client.io;
    if (@TypeOf(driver) == *Http3) try driver.process(s);
    const lend = linux and driver.canHandoff();
    while (s.failure == null) {
        if (lend) try s.handoff.beginBackground(s);
        if (s.failure != null) return;
        if (linux and @TypeOf(driver) == *Http3) driver.prepareRead(s);
        s.mutex.unlock(io);
        const data = driver.receive(null);
        s.mutex.lockUncancelable(io);
        if (lend) {
            s.handoff.owner = .free;
            s.handoff.offered = false;
        }
        if (s.failure != null) return;
        try driver.processInput(s, try data orelse continue);
        if (lend and s.handoff.owner == .free) {
            if (s.handoff.offered) {
                s.handoff.lend(io);
            } else if (s.handoff.prefer_caller and Handoff.idle(s)) s.handoff.release(s, driver);
        }
        try io.checkCancel();
    }
}

// Linux Threaded supports a bounded wait for a complete frame/datagram.
// A caller awaiting a buffered response can also deliver other streams.
// The reader retains ownership across partial reads. All owner
// changes happen under s.mutex, and no socket wait holds that lock.
const Handoff = struct {
    owner: enum { free, background, caller } = .free,
    prefer_caller: bool = false,
    offered: bool = false,
    resume_at: ?Io.Timestamp = null,
    changed: Io.Condition = .init,

    // A single millisecond can round down to a zero-length poll.
    const budget = Io.Duration.fromMilliseconds(2);

    fn beginBackground(r: *Handoff, s: *Session) Io.Cancelable!void {
        const io = s.client.io;
        while (r.owner == .caller or r.resume_at != null) {
            const timeout: Io.Timeout = if (r.owner == .caller)
                .{ .duration = .{ .clock = .awake, .raw = budget } }
            else blk: {
                const when = r.resume_at.?;
                if (Io.Clock.awake.now(io).compare(.gte, when)) break;
                break :blk .{ .deadline = .{ .clock = .awake, .raw = when } };
            };
            r.changed.waitTimeout(io, &s.mutex, timeout) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => {},
            };
        }
        r.resume_at = null;
        r.owner = .background;
    }

    fn hasTime(io: Io, end: ?Io.Timestamp) bool {
        const expiry = end orelse return true;
        return Io.Clock.awake.now(io).durationTo(expiry).nanoseconds > budget.nanoseconds;
    }

    fn claim(r: *Handoff, s: *Session, st: *Stream, end: ?Io.Timestamp) bool {
        if (!st.req.buffersResponse() or st.req.cancel != null or st.req.idle_timeout_ms != 0 or
            s.failure != null or r.owner == .caller) return false;
        if (s.streams.first != null) return false;
        switch (s.driver) {
            inline else => |d| if (!d.canHandoff()) return false,
        }
        if (!hasTime(s.client.io, end)) return false;
        if (r.owner == .background) {
            r.prefer_caller = true;
            return false;
        }
        r.claimReader();
        return true;
    }

    fn claimReader(r: *Handoff) void {
        r.owner = .caller;
        r.resume_at = null;
    }

    fn lend(r: *Handoff, io: Io) void {
        r.owner = .free;
        r.prefer_caller = false;
        r.resume_at = Io.Clock.awake.now(io).addDuration(budget);
    }

    // A buffered group stays on the list until its caller has the lock
    // to collect it. Groups are appended atomically and never interleaved.
    fn idle(s: *Session) bool {
        const first = s.streams.first orelse return true;
        const g = Stream.fromNode(first).group orelse return false;
        return g.remaining == 0 and Stream.fromNode(s.streams.last.?).group == g;
    }

    fn release(r: *Handoff, s: *Session, driver: anytype) void {
        const io = s.client.io;
        r.owner = .free;
        r.prefer_caller = false;
        if (s.failure == null and idle(s) and !driver.buffered()) {
            // Let the next short request take over immediately. If the
            // connection goes idle, resume normal reads after one wait.
            r.lend(io);
        } else r.wake(io);
    }

    fn wake(r: *Handoff, io: Io) void {
        r.resume_at = null;
        r.changed.signal(io);
    }

    fn receive(r: *Handoff, s: *Session, target: anytype, driver: anytype, end: ?Io.Timestamp) Io.Cancelable!void {
        const queue = @TypeOf(target) == *Client.CompletionQueue;
        const io = s.client.io;
        defer if (queue and s.failure == null and target.available.isSet()) r.lend(io) else r.release(s, driver);
        const now = Io.Clock.awake.now(io);
        var until = now.addDuration(budget);
        if (end) |expiry| {
            if (expiry.compare(.lte, now)) return;
            if (expiry.compare(.lt, until)) until = expiry;
        }
        while (s.failure == null) {
            if (queue) {
                if (target.available.isSet() or s.streams.first == null) break;
            } else {
                const st = target;
                if (if (st.group) |g| g.ready.isSet() else st.done()) break;
                // Only read ahead for a successful, bounded response.
                if (st.req.receiver != null and st.ready.isSet() and
                    (st.result.status != 200 or st.received >= 64 << 10)) break;
            }
            if (@TypeOf(driver) == *Http3) driver.prepareRead(s);
            s.mutex.unlock(io);
            const data = driver.receive(until);
            s.mutex.lockUncancelable(io);
            const packet = (data catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return s.stop(err),
            }) orelse break;
            if (s.failure != null) return;
            driver.processInput(s, packet) catch |err| return s.stop(err);
            if (Io.Clock.awake.now(io).compare(.gte, until)) break;
        }
    }
};

// Only client-initiated request streams are indexed. Their IDs advance
// by two on HTTP/2 (odd) and by four on HTTP/3 (low two bits zero). A
// long-lived request can outlast a full turn of the table. Always check
// the complete ID and fall back to the list on a collision.
fn slot(id: u64) usize {
    return @intCast((if (id & 1 != 0) id >> 1 else id >> 2) % 64);
}

pub fn clearIndex(self: *Session, st: *Stream) void {
    if (st.id) |id| {
        const entry = &self.by_id[slot(id)];
        if (entry.* == st) entry.* = null;
    }
}

fn unlist(self: *Session, st: *Stream) void {
    self.clearIndex(st);
    self.streams.remove(&st.node);
}

pub fn find(self: *Session, id: u64) ?*Stream {
    const entry = &self.by_id[slot(id)];
    if (entry.*) |st| if (st.id == id) return st;
    var it = self.streams.first;
    while (it) |node| : (it = node.next) {
        const st = Stream.fromNode(node);
        if (st.id == id) {
            entry.* = st;
            return st;
        }
    }
    return null;
}

test "canceling a queued header releases its terminal signal even after FIN" {
    const t = std.testing;
    var client = Client.init(t.allocator, t.io, .{});
    defer client.deinit();
    var s: Session = .{ .client = &client, .driver = .{ .http2 = undefined } };
    const url = "https://example.org/";
    var st = Stream.init(t.io, t.allocator, t.allocator, try std.Uri.parse(url), .{ .url = url }, .http2);
    defer st.deinit();
    st.detach = &s;
    s.activate(&st);
    st.head_state = .queued;
    s.heads.append(&st.head_node);
    st.ended = true;
    st.send_fin = true;
    st.signal();
    try t.expect(!st.ready.isSet());
    s.abort(&st, error.Canceled);
    try t.expect(st.ready.isSet());
    try t.expect(st.err != null and st.err.? == error.Canceled);
    try t.expect(s.heads.first == null and s.streams.first == null);
}

test "a long-lived request survives stream index collisions and retirement" {
    var s: Session = .{ .client = undefined, .driver = .{ .http3 = undefined } };
    var a: Stream = undefined;
    var b: Stream = undefined;
    for ([_]u64{ 0, 1 }) |id| {
        a.node = .{};
        b.node = .{};
        a.id = id;
        b.id = id + 256;
        s.streams.append(&a.node);
        s.streams.append(&b.node);
        try std.testing.expect(s.find(id) == &a);
        try std.testing.expect(s.find(id + 256) == &b);
        try std.testing.expect(s.find(id) == &a);
        s.unlist(&a);
        try std.testing.expect(s.find(id) == null);
        try std.testing.expect(s.find(id + 256) == &b);
        s.clearIndex(&b);
        b.id = null;
        s.unlist(&b);
        try std.testing.expect(s.by_id[slot(id)] == null);
    }
}

pub fn stop(self: *Session, err: anyerror) void {
    if (self.failure != null) return;
    self.draining.store(true, .release);
    self.failure = err;
    var it = self.streams.first;
    while (it) |node| : (it = node.next) Stream.fromNode(node).fail(err);
}

pub fn goAway(self: *Session, first_rejected: u64) void {
    self.draining.store(true, .release);
    var it = self.streams.first;
    while (it) |node| : (it = node.next) {
        const st = Stream.fromNode(node);
        if (st.id == null or st.id.? >= first_rejected) st.fail(error.StreamRefused);
    }
}

pub fn drive(self: *Session) void {
    self.driveUntil(null);
}

fn driveUntil(self: *Session, end: ?Io.Timestamp) void {
    if (linux and self.handoff.resume_at != null and self.streams.first != null)
        self.handoff.wake(self.client.io);
    switch (self.driver) {
        inline else => |d| {
            const result = if (linux and @TypeOf(d) == *Http3 and end != null) d.driveUntil(self, end.?) else d.drive(self);
            result catch |err| self.stop(err);
        },
    }
}

pub fn remove(self: *Session, st: *Stream) void {
    const io = self.client.io;
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    self.retireLocked(st);
}

fn retireLocked(s: *Session, st: *Stream) void {
    const io = s.client.io;
    switch (st.stage) {
        .queued => {
            s.submit_lock.lockUncancelable(io);
            s.queued.remove(&st.node);
            s.submit_lock.unlock(io);
        },
        .active => s.unlink(st),
        .detached => {},
    }
    st.stage = .detached;
}

/// Release the protocol state under the session lock. A caller can
/// be canceled again during cleanup (e.g. total and idle timeouts
/// expire together). A reset belongs to the shared connection.
fn finishStream(s: *Session, st: *Stream) bool {
    s.unlist(st);
    if (s.failure != null) return false;
    if (st.id != null) {
        const complete = st.ended and st.send_fin;
        const io = s.client.io;
        const old = if (complete) null else io.swapCancelProtection(.blocked);
        defer if (old) |protection| {
            _ = io.swapCancelProtection(protection);
        };
        switch (s.driver) {
            inline else => |d| d.release(st) catch |err| {
                s.stop(err);
                return false;
            },
        }
        if (!complete) return true;
    }
    return s.waiting;
}

fn unlink(self: *Session, st: *Stream) void {
    if (self.finishStream(st)) self.scheduleDrive();
}

pub fn resumeStream(self: *Session, st: *Stream) void {
    if (st.done() or self.failure != null) return;
    st.paused = false;
    switch (self.driver) {
        inline else => |driver| driver.resumeStream(self, st) catch |err| self.stop(err),
    }
}

pub const Dispatch = union(enum) {
    direct,
    timed: ?Io.Timestamp,
};

/// Must hold the session mutex. The stream remains listed until remove().
pub fn activate(self: *Session, st: *Stream) void {
    st.stage = .active;
    self.streams.append(&st.node);
}

pub fn request(self: *Session, a: Allocator, uri: std.Uri, req: Client.Request, dispatch: Dispatch) anyerror!Client.Response {
    const io = self.client.io;
    var st = Stream.init(io, a, self.client.allocator, uri, req, if (self.driver == .http2) .http2 else .http3);
    defer st.deinit();
    const end = if (dispatch == .timed) dispatch.timed else null;
    if (req.upload) |source| return @import("outbound.zig").request(self, &st, source, end);
    if (req.buffersResponse()) st.detach = self;
    if (dispatch == .timed and (!linux or !req.buffersResponse() or !self.mutex.tryLock())) {
        try self.enqueue(&st);
    } else {
        if (dispatch == .direct) try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        if (self.draining.load(.acquire)) return self.failure orelse error.StreamRefused;
        // A sole, bounded request can send directly using nonblocking
        // TCP or a QUIC deadline. Siblings keep their own lifetimes.
        const receive_here = linux and self.handoff.claim(self, &st, end);
        if (dispatch == .direct) {
            self.activate(&st);
            self.drive();
        } else if (linux and receive_here and end != null and
            req.body.len <= (if (self.driver == .http2) @as(usize, 256 << 10) else 64 << 10))
        {
            self.activate(&st);
            self.driveUntil(end);
        } else {
            self.enqueue(&st) catch |err| {
                if (linux and receive_here) switch (self.driver) {
                    inline else => |d| self.handoff.release(self, d),
                };
                return err;
            };
        }
        if (linux and receive_here) switch (self.driver) {
            inline else => |d| self.handoff.receive(self, &st, d, end) catch |err| {
                self.retireLocked(&st);
                return err;
            },
        };
    }
    if (req.receiver == null) {
        Client.waitFor(io, &st.ready, req, end) catch |err| {
            self.remove(&st);
            return err;
        };
        return self.collect(&st);
    }
    defer self.remove(&st);
    return st.wait(self, end);
}

/// Atomically submit a same-origin group. Only the last completion wakes
/// the caller. A cancellation resets unfinished streams under the same lock.
pub fn requestGroup(self: *Session, streams: []Stream) !void {
    const io = self.client.io;
    var group: Stream.Group = .{ .remaining = streams.len };
    try self.mutex.lock(io);
    defer self.mutex.unlock(io);
    if (self.draining.load(.acquire)) return self.failure orelse error.StreamRefused;
    const receive_here = linux and self.handoff.claim(self, &streams[0], null);
    for (streams) |*st| {
        st.group = &group;
        self.streams.append(&st.node);
    }
    self.drive();
    const status: Io.Cancelable!void = wait: {
        if (linux and receive_here) switch (self.driver) {
            inline else => |d| self.handoff.receive(self, &streams[0], d, null) catch |err| break :wait err,
        };
        if (group.ready.isSet()) break :wait;
        self.mutex.unlock(io);
        defer self.mutex.lockUncancelable(io);
        break :wait group.ready.wait(io);
    };
    var flush = self.waiting;
    for (streams) |*st| {
        if (self.finishStream(st)) flush = true;
    }
    if (self.failure == null and flush) self.scheduleDrive();
    try status;
    if (group.failure) |err| return err;
}
