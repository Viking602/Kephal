//! One worker per active Bot. Dequeue and commit under actor_mu, run inference outside it.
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
        return llm.generate(ar, route, input);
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
    live: std.ArrayList(u8) = .empty,
    last_emit: ?std.Io.Timestamp = null,
    live_id: Str,
    cancel: std.atomic.Value(bool) = .init(false),

    pub fn checkLocked(j: *Job) !void {
        const d = j.daemon;
        if (j.cancel.load(.acquire) or d.stopping.load(.acquire)) return error.Canceled;
        var temp = std.heap.ArenaAllocator.init(d.allocator);
        defer temp.deinit();
        const saved = try store.load(temp.allocator(), &d.store, j.bot.id);
        if (saved.version != j.bot.version) return error.BotChanged;
        try verify(temp.allocator(), d, saved);
    }

    fn onText(ctx: *anyopaque, text: Str) void {
        const j: *Job = @ptrCast(@alignCast(ctx));
        const now = std.Io.Clock.awake.now(io());
        if (j.last_emit) |last| if (last.durationTo(now).toMilliseconds() < 125) return;
        const d = j.daemon;
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        if (j.cancel.load(.acquire) or d.stopping.load(.acquire)) return;
        j.live.clearRetainingCapacity();
        j.live.appendSlice(d.allocator, text) catch return;
        j.last_emit = now;
        _ = d.store.emitEvent("BotProgress", "bot", "", j.message_id, 0, null) catch return;
        d.event_cv.broadcast(io());
    }

    // Every return path reacquires actor_mu before the worker publishes a result.
    pub fn generate(j: *Job, system: Str, prompt: Str, exchanges: []const llm.Exchange, tools: bool) !llm.Result {
        const d = j.daemon;
        var round = std.heap.ArenaAllocator.init(d.allocator);
        defer round.deinit();
        const ar = round.allocator();
        try j.checkLocked();
        const snap = try Snapshot.capture(ar, d);
        d.actor_mu.unlock(io());
        const response = snap.generate(ar, d, j.bot, .{
            .instructions = system,
            .prompt = prompt,
            .effort = j.bot.effort,
            .tools = tools,
            .exchanges = exchanges,
            .observer = .{ .ctx = j, .on_text = onText },
            .cancel = &j.cancel,
        });
        d.actor_mu.lockUncancelable(io());
        j.live.clearRetainingCapacity();
        j.last_emit = null;
        try j.checkLocked();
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
        }
        if (!j.decision.?) return error.Declined;
    }

    fn worker(j: *Job) void {
        const d = j.daemon;
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        const answer = agent.runLocked(j);
        if (answer) |text| {
            store.reply(j.arena.allocator(), &d.store, j.bot, j.message_id, "assistant", text) catch |err|
                std.log.warn("Bot response not saved: {s}", .{@errorName(err)});
        } else |err| {
            store.exec(&d.store, "UPDATE bot_steps SET status='interrupted' WHERE message_id=? AND status='running'", &.{j.message_id}) catch {};
            store.reply(j.arena.allocator(), &d.store, j.bot, j.message_id, "error", @errorName(err)) catch |save_err|
                std.log.warn("Bot failure not saved: {s}", .{@errorName(save_err)});
            routines.pauseAfterFailure(&d.store, j.bot.id, j.message_id, err) catch |pause_err|
                std.log.warn("Bot routine not paused: {s}", .{@errorName(pause_err)});
        }
        _ = j.engine.jobs.remove(j.bot.id);
        j.engine.resumeQueued(d) catch |err| std.log.warn("Bot queue: {s}", .{@errorName(err)});
        if (j.engine.timer != null) j.engine.alarm.signal(io());
        j.live.deinit(d.allocator);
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
        if (self.timer == null) self.timer = try std.Thread.spawn(.{}, timerMain, .{ self, d });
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
        if (j.decision == null) state.approval = j.approval;
        if (j.live.items.len == 0) return null;
        return .{ .id = j.live_id, .turn_id = j.message_id, .role = "assistant", .status = "running", .content = j.live.items };
    }

    pub fn decide(self: *Engine, d: *Daemon, bot_id: Str, approval_id: Str, decision: Str) !void {
        const job = self.jobs.get(bot_id) orelse return error.ApprovalExpired;
        const pending = job.approval orelse return error.ApprovalExpired;
        if (job.decision != null or !std.mem.eql(u8, pending.id, approval_id)) return error.ApprovalExpired;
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
            \\ORDER BY m.rowid LIMIT 1
        , &.{bot_id});
        if (rows.len == 0) return arena.deinit();
        const bot = try store.load(ar, &d.store, bot_id);
        const job = try a.create(Job);
        errdefer a.destroy(job);
        const live_id = try std.mem.concat(ar, u8, &.{ rows[0].id, "/live" });
        job.* = .{ .engine = self, .daemon = d, .arena = arena, .bot = bot, .message_id = rows[0].id, .request = rows[0].content, .live_id = live_id };
        try self.jobs.put(a, bot.id, job);
        errdefer _ = self.jobs.remove(bot.id);
        try store.exec(&d.store, "UPDATE bot_messages SET role='user' WHERE id=?", &.{job.message_id});
        errdefer store.exec(&d.store, "UPDATE bot_messages SET role='queued' WHERE id=?", &.{job.message_id}) catch {};
        _ = d.active_bot_jobs.fetchAdd(1, .acq_rel);
        errdefer _ = d.active_bot_jobs.fetchSub(1, .acq_rel);
        const th = try std.Thread.spawn(.{}, Job.worker, .{job});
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
        const j = self.jobs.get(id) orelse return;
        if (message.len > 0 and !std.mem.eql(u8, message, j.message_id)) return error.BotChanged;
        j.cancel.store(true, .release);
        d.event_cv.broadcast(io());
    }

    pub fn deinit(self: *Engine, d: *Daemon) void {
        d.actor_mu.lockUncancelable(io());
        self.closing = true;
        self.alarm.broadcast(io());
        var it = self.jobs.valueIterator();
        while (it.next()) |job| job.*.cancel.store(true, .release);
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
            \\INSERT INTO bot_messages(id,bot_id,conversation_id,parent_id,role,content)
            \\SELECT lower(hex(randomblob(16))),m.bot_id,m.conversation_id,m.id,'error','BotInterrupted'
            \\FROM bot_messages m WHERE m.role='user' AND m.fingerprint LIKE 'send/%'
            \\AND NOT EXISTS(SELECT 1 FROM bot_messages reply WHERE reply.bot_id=m.bot_id AND reply.parent_id=m.id)
        , &.{});
        const queued = try store.query(Str, ar, &d.store,
            \\SELECT DISTINCT json_quote(b.thread_id) FROM bot_dispatches b JOIN runs r ON b.run_id=r.id
            \\WHERE r.state='queued' AND r.thread_id=b.thread_id AND r.id=(
            \\ SELECT id FROM runs WHERE thread_id=b.thread_id AND state='queued' ORDER BY ordinal,rowid LIMIT 1)
        , &.{});
        for (queued) |tid| d.drainThreadQueueLocked(tid);
        try store.exec(&d.store, "UPDATE bot_steps SET status='interrupted' WHERE status='running'", &.{});
        if (try routines.earliest(ar, &d.store) != 0) try self.arm(d);
        try self.resumeQueued(d);
    }
};
