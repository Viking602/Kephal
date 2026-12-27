//! One conversation per Bot. Receive and commit under actor_mu, run inference outside it.
const std = @import("std");
const wire = @import("shared").protocol;
const Daemon = @import("../core/actor.zig").Daemon;
const store = @import("store.zig");
const models = @import("models.zig");
const llm = @import("llm.zig");
const agent = @import("agent.zig");
const routines = @import("routines.zig");
const Str = []const u8;
const Allocator = std.mem.Allocator;
const max_updates = 32;
const max_update_bytes = 64 * 1024;

fn checkUpdate(count: usize, bytes: usize, text: Str) !void {
    if (count >= max_updates or bytes + text.len > max_update_bytes) return error.BotSteerLimit;
}

pub fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn notify(d: *Daemon) void {
    _ = d.store.emitEvent("BotChanged", "bot", "", "", 0, null) catch {};
    d.event_cv.broadcast(io());
}

pub fn verify(ar: Allocator, d: *Daemon, bot: wire.Bot) !void {
    try store.requireScope(&d.store, bot);
    if (bot.model.model_id.len == 0) return error.BotModelRequired;
    const key = try models.binding(ar, d.settings_json, d.probe_json, bot.model);
    if (!std.mem.eql(u8, bot.binding, &key)) return error.BotModelChanged;
}

const Snapshot = struct {
    settings: Str,
    probe: Str,

    pub fn capture(ar: Allocator, d: *Daemon) !Snapshot {
        return .{ .settings = try ar.dupe(u8, d.settings_json), .probe = try ar.dupe(u8, d.probe_json) };
    }

    pub fn generate(snap: Snapshot, ar: Allocator, d: *Daemon, bot: wire.Bot, input: llm.Input) !llm.Result {
        const route = try models.resolve(ar, d.data_dir, snap.settings, snap.probe, bot.model, bot.conversation_id);
        return llm.generate(&d.bot_http, ar, route, input);
    }
};
pub const ModelSnapshot = Snapshot;

pub const Job = struct {
    engine: *Engine,
    daemon: *Daemon,
    arena: std.heap.ArenaAllocator,
    bot: wire.Bot,
    message_id: Str,
    request: Str,
    approval: ?wire.BotApproval = null,
    decision: ?bool = null,
    emitted_segments: usize = 0,
    last_sent_text: Str = "",
    steps: usize = 0,
    // actor_mu protects the inbox. Only the worker can allocate in arena,
    // including while it has dropped actor_mu for file or command I/O.
    steering: [max_updates]Str = undefined,
    received: usize = 0,
    consumed: usize = 0,
    steering_bytes: usize = 0,
    // Text loaded before launch belongs to arena. Live updates must use
    // the daemon allocator while the worker may be allocating outside the lock.
    restored: usize = 0,
    interrupt: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),

    pub fn hasSteering(j: *const Job) bool {
        return j.consumed < j.received;
    }

    pub fn takeSteering(j: *Job) []const Str {
        const pending = j.steering[j.consumed..j.received];
        j.consumed = j.received;
        j.interrupt.store(false, .release);
        return pending;
    }

    fn stop(j: *Job) void {
        j.cancel.store(true, .release);
        j.interrupt.store(true, .release);
    }

    pub fn checkLocked(j: *Job) !void {
        const d = j.daemon;
        if (j.cancel.load(.acquire) or d.stopping.load(.acquire)) return error.Canceled;
        var temp = std.heap.ArenaAllocator.init(d.allocator);
        defer temp.deinit();
        const saved = try store.load(temp.allocator(), &d.store, j.bot.id);
        if (saved.version != j.bot.version) return error.BotChanged;
        try verify(temp.allocator(), d, saved);
    }

    // Every return path reacquires actor_mu before the worker publishes a result.
    // Following Grok Bot's model, raw model prose is never streamed to chat:
    // user-visible bubbles are emitted explicitly via the `send_message` tool.
    pub fn generate(j: *Job, system: Str, prompt: Str, exchanges: []const llm.Exchange, tools: bool) !llm.Result {
        const d = j.daemon;
        var round = std.heap.ArenaAllocator.init(d.allocator);
        defer round.deinit();
        const ar = round.allocator();
        try j.checkLocked();
        if (j.hasSteering()) return error.BotSteered;
        const snap = try Snapshot.capture(ar, d);
        d.actor_mu.unlock(io());
        const response = snap.generate(ar, d, j.bot, .{
            .instructions = system,
            .prompt = prompt,
            .effort = j.bot.effort,
            .tools = tools,
            .exchanges = exchanges,
            .observer = null,
            .cancel = &j.interrupt,
        });
        d.actor_mu.lockUncancelable(io());
        try j.checkLocked();
        // Even an already-completed HTTP response can lose the race to a
        // steer. Never commit its text, tool calls or approval decision.
        if (j.hasSteering()) return error.BotSteered;
        return (try response).clone(j.arena.allocator());
    }

    pub fn approve(j: *Job, edit: wire.BotApproval) !void {
        const d = j.daemon;
        j.approval = edit;
        j.approval.?.id = try store.id(j.arena.allocator());
        j.decision = null;
        defer j.approval = null;
        notify(d);
        while (j.decision == null) {
            d.event_cv.waitUncancelable(io(), &d.actor_mu);
            try j.checkLocked();
            if (j.hasSteering()) return error.BotSteered;
        }
        if (!j.decision.?) return error.Declined;
    }

    fn worker(j: *Job) void {
        const d = j.daemon;
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        if (agent.runLocked(j)) |_| {} else |err| {
            store.exec(&d.store, "UPDATE bot_steps SET status='interrupted' WHERE message_id=? AND status='running'", &.{j.message_id}) catch {};
            store.reply(j.arena.allocator(), &d.store, j.bot, j.message_id, "error", @errorName(err)) catch |save_err|
                std.log.warn("Bot failure not saved: {s}", .{@errorName(save_err)});
            routines.pauseAfterFailure(&d.store, j.bot.id, j.message_id, err) catch |pause_err|
                std.log.warn("Bot routine not paused: {s}", .{@errorName(pause_err)});
        }
        _ = j.engine.jobs.remove(j.bot.id);
        j.engine.resumeQueued(d) catch |err| std.log.warn("Bot queue: {s}", .{@errorName(err)});
        if (j.engine.timer != null) j.engine.alarm.signal(io());
        for (j.steering[j.restored..j.received]) |text| d.allocator.free(text);
        j.arena.deinit();
        d.allocator.destroy(j);
        _ = d.active_bot_jobs.fetchSub(1, .acq_rel);
        notify(d);
    }
};

pub const Engine = struct {
    const max_jobs = 16;

    jobs: std.StringHashMapUnmanaged(*Job) = .empty,
    closing: bool = false,
    timer: ?std.Thread = null,
    alarm: std.Io.Condition = .init,

    pub fn arm(self: *Engine, d: *Daemon) !void {
        if (self.closing or d.stopping.load(.acquire) or d.draining.load(.acquire)) return error.DaemonRestarting;
        if (self.timer == null) self.timer = try std.Thread.spawn(@import("shared").worker_thread, timerMain, .{ self, d });
        self.alarm.signal(io());
    }

    fn timerMain(self: *Engine, d: *Daemon) void {
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        while (!self.closing and !d.stopping.load(.acquire) and !d.draining.load(.acquire)) {
            const delay = self.tick(d) catch |err| blk: {
                std.log.warn("Bot timer: {s}", .{@errorName(err)});
                break :blk @as(?i64, 5000);
            };
            if (delay) |ms| {
                self.alarm.waitTimeout(io(), &d.actor_mu, .{
                    .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake },
                }) catch {};
            } else self.alarm.waitUncancelable(io(), &d.actor_mu);
        }
    }

    fn tick(self: *Engine, d: *Daemon) !?i64 {
        var arena = std.heap.ArenaAllocator.init(d.allocator);
        defer arena.deinit();
        const ar = arena.allocator();
        const at = std.Io.Clock.real.now(io()).toSeconds();
        var due = try routines.earliest(ar, &d.store);
        if (due > 0 and due <= at) {
            if (try routines.fire(ar, d, at)) notify(d);
            try self.resumeQueued(d);
            due = try routines.earliest(ar, &d.store);
        }
        if (due == 0) return null;
        // A full queue or an overlapping manual run will also wake us on completion.
        if (due <= at) return 5000;
        // Recheck wall clock changes after sleep. No periodic wakeups without an active routine.
        return std.math.clamp(due * 1000 - std.Io.Clock.real.now(io()).toMilliseconds(), 250, 60_000);
    }

    pub fn busy(self: *const Engine, id: Str) bool {
        return self.jobs.contains(id);
    }

    pub fn status(self: *const Engine, state: *wire.BotState) ?wire.BotMessage {
        const j = self.jobs.get(state.bot_id) orelse return null;
        state.busy = true;
        state.active_message = j.message_id;
        if (!j.hasSteering() and j.decision == null) state.approval = j.approval;
        return null;
    }

    /// Resolve the recipient here while holding the same lock as worker
    /// completion. Clients can keep sending without a busy/idle round trip.
    pub fn receive(self: *Engine, ar: Allocator, d: *Daemon, bot: wire.Bot, expected: Str, key: Str, text: Str, fp: Str) !void {
        if (self.closing or d.stopping.load(.acquire) or d.draining.load(.acquire)) return error.DaemonRestarting;
        if (self.jobs.get(bot.id)) |j| {
            if ((expected.len != 0 and !std.mem.eql(u8, expected, j.message_id)) or
                !std.mem.eql(u8, bot.conversation_id, j.bot.conversation_id) or
                j.cancel.load(.acquire) or j.decision == false) return error.BotTurnChanged;
            try j.checkLocked();
            try checkUpdate(j.received, j.steering_bytes, text);
            const saved = try d.allocator.dupe(u8, text);
            errdefer d.allocator.free(saved);
            try store.steer(ar, &d.store, bot, j.message_id, j.steps, key, text, fp);
            j.steering[j.received] = saved;
            j.received += 1;
            j.steering_bytes += text.len;
            j.interrupt.store(true, .release);
            return;
        }

        // A Bot waiting for a worker already has a visible conversation.
        // Fold additional messages into its very first model request.
        if (try store.waitingChat(ar, &d.store, bot)) |id| {
            if (expected.len != 0 and !std.mem.eql(u8, id, expected)) return error.BotTurnChanged;
            try verify(ar, d, bot);
            const updates = try store.updates(ar, &d.store, bot, id);
            var bytes: usize = 0;
            for (updates) |update| bytes += update.len;
            try checkUpdate(updates.len, bytes, text);
            try store.steer(ar, &d.store, bot, id, 0, key, text, fp);
            return self.start(d, bot.id);
        }
        if (expected.len != 0) return error.BotTurnChanged;
        try verify(ar, d, bot);
        const id = try store.id(ar);
        try store.send(&d.store, bot, id, key, text, fp);
        errdefer store.abortSend(&d.store, id);
        try self.start(d, bot.id);
    }

    pub fn decide(self: *Engine, d: *Daemon, bot_id: Str, approval_id: Str, decision: Str) !void {
        const job = self.jobs.get(bot_id) orelse return error.ApprovalExpired;
        const pending = job.approval orelse return error.ApprovalExpired;
        if (job.hasSteering() or job.decision != null or !std.mem.eql(u8, pending.id, approval_id)) return error.ApprovalExpired;
        job.decision = if (std.mem.eql(u8, decision, "accept")) true else if (std.mem.eql(u8, decision, "decline")) false else return error.InvalidParams;
        notify(d);
    }

    pub fn start(self: *Engine, d: *Daemon, bot_id: Str) !void {
        if (self.closing or d.stopping.load(.acquire) or d.draining.load(.acquire)) return error.DaemonRestarting;
        // Worker completion calls resumeQueued for both kinds of contention.
        if (self.busy(bot_id) or self.jobs.count() >= max_jobs) return;
        const a = d.allocator;
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const ar = arena.allocator();
        const rows = try store.query(struct { id: Str, content: Str }, ar, &d.store,
            \\SELECT json_object('id',m.id,'content',m.content) FROM bot_messages m JOIN bots b ON m.bot_id=b.id
            \\WHERE m.bot_id=? AND m.role='queued' AND m.conversation_id=json_extract(b.data,'$.conversation_id')
            \\ORDER BY m.routine_id<>'',m.rowid LIMIT 1
        , &.{bot_id});
        if (rows.len == 0) return arena.deinit();
        const bot = try store.load(ar, &d.store, bot_id);
        const updates = try store.updates(ar, &d.store, bot, rows[0].id);
        const job = try a.create(Job);
        errdefer a.destroy(job);
        job.* = .{ .engine = self, .daemon = d, .arena = arena, .bot = bot, .message_id = rows[0].id, .request = rows[0].content };
        for (updates) |update| {
            try checkUpdate(job.received, job.steering_bytes, update);
            job.steering[job.received] = update;
            job.received += 1;
            job.steering_bytes += update.len;
        }
        job.restored = job.received;
        try self.jobs.put(a, bot.id, job);
        errdefer _ = self.jobs.remove(bot.id);
        try store.exec(&d.store, "UPDATE bot_messages SET role='user' WHERE id=?", &.{job.message_id});
        errdefer store.exec(&d.store, "UPDATE bot_messages SET role='queued' WHERE id=?", &.{job.message_id}) catch {};
        _ = d.active_bot_jobs.fetchAdd(1, .acq_rel);
        errdefer _ = d.active_bot_jobs.fetchSub(1, .acq_rel);
        const th = try std.Thread.spawn(@import("shared").worker_thread, Job.worker, .{job});
        th.detach();
    }

    fn resumeQueued(self: *Engine, d: *Daemon) !void {
        if (self.closing or d.stopping.load(.acquire) or d.draining.load(.acquire)) return;
        var temp = std.heap.ArenaAllocator.init(d.allocator);
        defer temp.deinit();
        const ids = try store.query(Str, temp.allocator(), &d.store, "SELECT json_quote(bot_id) FROM bot_messages WHERE role='queued' GROUP BY bot_id ORDER BY min(rowid)", &.{});
        for (ids) |id| {
            if (self.jobs.count() >= max_jobs) break;
            try self.start(d, id);
        }
    }

    pub fn stop(self: *Engine, d: *Daemon, id: Str, message: Str) !void {
        const j = self.jobs.get(id) orelse {
            var arena = std.heap.ArenaAllocator.init(d.allocator);
            defer arena.deinit();
            const ar = arena.allocator();
            const bot = try store.load(ar, &d.store, id);
            const waiting = try store.waitingChat(ar, &d.store, bot) orelse return;
            if (message.len > 0 and !std.mem.eql(u8, message, waiting)) return error.BotChanged;
            try store.stopWaiting(ar, &d.store, bot, waiting);
            notify(d);
            return;
        };
        if (message.len > 0 and !std.mem.eql(u8, message, j.message_id)) return error.BotChanged;
        j.stop();
        d.event_cv.broadcast(io());
    }

    pub fn deinit(self: *Engine, d: *Daemon) void {
        d.actor_mu.lockUncancelable(io());
        self.closing = true;
        self.alarm.broadcast(io());
        var it = self.jobs.valueIterator();
        while (it.next()) |job| job.*.stop();
        d.event_cv.broadcast(io());
        while (self.jobs.count() > 0) d.event_cv.waitUncancelable(io(), &d.actor_mu);
        self.jobs.deinit(d.allocator);
        d.actor_mu.unlock(io());
        if (self.timer) |timer| timer.join();
    }

    /// Never regenerate a plan after a crash. Already accepted work retains its original RunID.
    pub fn recover(self: *Engine, d: *Daemon) !void {
        var arena = std.heap.ArenaAllocator.init(d.allocator);
        defer arena.deinit();
        const ar = arena.allocator();
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        store.recoverResults(ar, &d.store) catch |err| std.log.warn("Bot receipts: {s}", .{@errorName(err)});
        try store.exec(&d.store,
            \\INSERT INTO bot_messages(id,bot_id,conversation_id,parent_id,role,content,fingerprint)
            \\SELECT lower(hex(randomblob(16))),m.bot_id,m.conversation_id,m.id,'error','BotInterrupted','final'
            \\FROM bot_messages m WHERE m.role='user' AND m.fingerprint LIKE 'send/%'
            \\AND NOT EXISTS(SELECT 1 FROM bot_messages reply WHERE reply.bot_id=m.bot_id AND reply.parent_id=m.id
            \\ AND reply.role IN ('assistant','error') AND reply.fingerprint<>'segment')
        , &.{});
        // Accepted dispatches share the daemon's startup queue with human turns and checks.
        try store.exec(&d.store, "UPDATE bot_steps SET status='interrupted' WHERE status='running'", &.{});
        if (try routines.earliest(ar, &d.store) != 0) try self.arm(d);
        try self.resumeQueued(d);
    }
};
