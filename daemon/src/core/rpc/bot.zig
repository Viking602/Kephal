//! All Bot operations return a fresh scoped BotState. Network work runs outside actor_mu.
const std = @import("std");
const wire = @import("shared").protocol;
const rpc = @import("registry.zig");
const engine = @import("../../bot/engine.zig");
const models = @import("../../bot/models.zig");
const routines = @import("../../bot/routines.zig");
const store = @import("../../bot/store.zig");
const dispatch = @import("../../bot/dispatch.zig");
const hash = @import("../../workspace/workspace.zig").sha256Hex;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Ctx = rpc.Ctx;

pub const methods = [_]rpc.Method{
    .{ .method = "bot.state", .handle = state },
    .{ .method = "bot.save", .handle = save },
    .{ .method = "bot.delete", .handle = delete },
    .{ .method = "bot.send", .handle = send },
    .{ .method = "bot.dispatch", .handle = manual },
    .{ .method = "bot.cancel", .handle = cancel },
    .{ .method = "bot.stop", .handle = stop },
    .{ .method = "bot.decide", .handle = decide },
    .{ .method = "bot.models.test", .handle = testModel, .blocking = true },
    .{ .method = "bot.routine", .handle = routine },
};

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn snapshot(ctx: *const Ctx, requested: Str, tested: bool, summary_only: bool) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const d = ctx.daemon;
    const bots = try store.summaries(ar, &d.store);
    for (bots) |*b| b.running = b.running or ctx.subs.bots.busy(b.id);
    var result = wire.BotState{ .bots = bots, .test_result = if (tested) "ok" else "" };
    if (!summary_only) result.models = try models.list(ar, d.settings_json, d.probe_json);
    for (bots) |bot| {
        if (requested.len > 0 and !eq(requested, bot.id)) continue;
        result.bot_id = bot.id;
        if (summary_only) break;
        const live = ctx.subs.bots.status(&result);
        result.queued = try store.queued(ar, &d.store, bot);
        if (!result.busy and result.queued != 0) {
            if (try store.waitingChat(ar, &d.store, bot)) |chat| {
                result.busy = true;
                result.active_message = chat;
                result.queued -= 1;
            }
        }
        result.threads = try store.threads(ar, &d.store, bot);
        try store.messages(ar, &d.store, bot, "", live, &result);
        result.dispatches = try store.dispatches(ar, &d.store, bot, "");
        result.routines = try routines.list(ar, &d.store, bot);
        break;
    }
    return std.json.Stringify.valueAlloc(ctx.a, result, .{});
}

fn state(ctx: *const Ctx) ![]u8 {
    const p = try ctx.parse(wire.BotRequest);
    defer p.deinit();
    if (p.value.run_id.len > 0) {
        var preview = wire.BotState{ .bot_id = p.value.bot_id };
        if (ctx.subs.bots.status(&preview)) |live| {
            if (eq(live.turn_id, p.value.run_id)) {
                preview.messages = &.{live};
                return std.json.Stringify.valueAlloc(ctx.a, preview, .{});
            }
        }
        return std.json.Stringify.valueAlloc(ctx.a, wire.BotState{}, .{});
    }
    if (p.value.before_turn.len > 0) {
        const ar = p.arena.allocator();
        const st = &ctx.daemon.store;
        const bot = try store.load(ar, st, p.value.bot_id);
        if (!eq(bot.conversation_id, p.value.conversation_id)) return error.BotChanged;
        var page = wire.BotState{ .bot_id = bot.id };
        try store.messages(ar, st, bot, p.value.before_turn, null, &page);
        return std.json.Stringify.valueAlloc(ctx.a, page, .{});
    }
    return snapshot(ctx, p.value.bot_id, false, p.value.summary_only);
}

fn changeable(ctx: *const Ctx, ar: Allocator, bot_id: Str) !void {
    const st = &ctx.daemon.store;
    if (ctx.subs.bots.busy(bot_id) or try store.active(ar, st, bot_id, "") or
        try store.queued(ar, st, try store.load(ar, st, bot_id)) > 0) return error.BotBusy;
}

fn validateModel(ctx: *const Ctx, ar: Allocator, bot: wire.Bot) !Str {
    const d = ctx.daemon;
    if (bot.model.model_id.len == 0) return error.BotModelRequired;
    const key = try models.binding(ar, d.settings_json, d.probe_json, bot.model);
    if (bot.effort.len > 0) {
        for (try models.list(ar, d.settings_json, d.probe_json)) |row| {
            if (!row.ref.eql(bot.model)) continue;
            for (row.efforts orelse &.{}) |level| if (eq(level, bot.effort)) return ar.dupe(u8, &key);
        }
        return error.InvalidEffort;
    }
    return ar.dupe(u8, &key);
}

fn save(ctx: *const Ctx) ![]u8 {
    const p = try ctx.parse(wire.BotRequest);
    defer p.deinit();
    const ar = p.arena.allocator();
    const st = &ctx.daemon.store;
    var bot = p.value.bot orelse return error.InvalidParams;
    bot.preview = "";
    bot.running = false;
    bot.name = std.mem.trim(u8, bot.name, " \t\r\n");
    if (bot.avatar.len != 0 and !wire.Bot.isPhoto(bot.avatar) and std.meta.stringToEnum(wire.Bot.Symbol, bot.avatar) == null)
        return error.InvalidParams;
    if (bot.name.len == 0 or bot.name.len > 200 or bot.instructions.len > 16384 or
        (p.value.bot_id.len > 0 and !eq(p.value.bot_id, bot.id)) or eq(bot.project_id, "__dag_headless__")) return error.InvalidParams;
    try store.requireScope(st, bot);
    if (bot.model.model_id.len == 0) {
        bot.model = .{};
        bot.effort = "";
        bot.binding = "";
    } else bot.binding = try validateModel(ctx, ar, bot);
    if (bot.id.len == 0) {
        if (bot.version != 0) return error.CommandConflict;
        bot.id = try store.id(ar);
        bot.conversation_id = try store.id(ar);
    } else {
        const old = try store.load(ar, st, bot.id);
        if (bot.version != old.version) return error.CommandConflict;
        try changeable(ctx, ar, bot.id);
        bot.conversation_id = if (old.invalidated or !eq(old.project_id, bot.project_id)) try store.id(ar) else old.conversation_id;
    }
    bot.version += 1;
    try store.set(ar, st, bot);
    engine.notify(ctx.daemon);
    return snapshot(ctx, bot.id, false, false);
}

fn delete(ctx: *const Ctx) ![]u8 {
    const p = try ctx.parse(wire.BotRequest);
    defer p.deinit();
    if (p.value.bot_id.len == 0) return error.InvalidParams;
    try changeable(ctx, p.arena.allocator(), p.value.bot_id);
    try store.remove(&ctx.daemon.store, p.value.bot_id);
    ctx.subs.bots.alarm.signal(engine.io());
    engine.notify(ctx.daemon);
    return snapshot(ctx, "", false, false);
}

fn routine(ctx: *const Ctx) ![]u8 {
    const args = try ctx.parse(wire.BotRequest);
    defer args.deinit();
    const ar = args.arena.allocator();
    const d = ctx.daemon;
    const bot = try store.load(ar, &d.store, args.value.bot_id);
    try ctx.subs.bots.arm(d);
    try routines.change(ar, d, bot, args.value);
    if (args.value.routine_action == .run) try ctx.subs.bots.start(d, bot.id);
    engine.notify(d);
    return snapshot(ctx, bot.id, false, false);
}

fn send(ctx: *const Ctx) ![]u8 {
    return submit(ctx, false);
}

fn manual(ctx: *const Ctx) ![]u8 {
    return submit(ctx, true);
}

fn submit(ctx: *const Ctx, is_manual: bool) ![]u8 {
    const parsed = try ctx.parse(wire.BotRequest);
    defer parsed.deinit();
    const ar = parsed.arena.allocator();
    const p = parsed.value;
    const d = ctx.daemon;
    const key = if (p.client_id.len > 0) p.client_id else ctx.command_id;
    const text = std.mem.trim(u8, p.text, " \r\n\t");
    if (text.len == 0 or text.len > 32768 or key.len == 0 or key.len > 256) return error.InvalidParams;
    const bot = try store.load(ar, &d.store, p.bot_id);
    try store.requireScope(&d.store, bot);
    if (p.conversation_id.len != 0 and !eq(p.conversation_id, bot.conversation_id)) return error.BotChanged;
    // Fingerprint the client request, never the worker that happens to be
    // running. A retry can arrive after the Bot has finished replying.
    const targeted = !is_manual and p.run_id.len > 0;
    const payload = if (targeted)
        try std.json.Stringify.valueAlloc(ar, .{ text, p.run_id }, .{})
    else
        try std.json.Stringify.valueAlloc(ar, .{ text, p.project_id, p.thread_id, p.agent }, .{});
    const fp = try std.mem.concat(ar, u8, &.{ if (targeted) "steer/" else if (is_manual) "manual/" else "send/", &hash(payload) });
    if (try store.previouslySent(ar, &d.store, bot, key, fp)) return snapshot(ctx, bot.id, false, false);
    if (is_manual) {
        if (ctx.subs.bots.busy(bot.id) or try store.waitingChat(ar, &d.store, bot) != null) return error.BotBusy;
        const message = try store.id(ar);
        try store.send(&d.store, bot, message, key, text, fp);
        errdefer store.abortSend(&d.store, message);
        _ = try dispatch.submitLocked(d, ar, .{
            .bot_id = bot.id,
            .message_id = message,
            .step = 0,
            .scope_project_id = bot.project_id,
            .project_id = if (p.project_id.len > 0) p.project_id else bot.project_id,
            .thread_id = p.thread_id,
            .agent = p.agent,
            .task = text,
        });
    } else {
        try ctx.subs.bots.receive(ar, d, bot, p.run_id, key, text, fp);
    }
    engine.notify(d);
    return snapshot(ctx, bot.id, false, false);
}

fn cancel(ctx: *const Ctx) ![]u8 {
    const p = try ctx.parse(wire.BotRequest);
    defer p.deinit();
    try dispatch.cancelLocked(ctx.daemon, p.value.bot_id, p.value.run_id);
    engine.notify(ctx.daemon);
    return snapshot(ctx, p.value.bot_id, false, false);
}

fn stop(ctx: *const Ctx) ![]u8 {
    const p = try ctx.parse(wire.BotRequest);
    defer p.deinit();
    try ctx.subs.bots.stop(ctx.daemon, p.value.bot_id, p.value.run_id);
    return snapshot(ctx, p.value.bot_id, false, false);
}

fn decide(ctx: *const Ctx) ![]u8 {
    const p = try ctx.parse(wire.BotRequest);
    defer p.deinit();
    try ctx.subs.bots.decide(ctx.daemon, p.value.bot_id, p.value.approval_id, p.value.decision);
    return snapshot(ctx, p.value.bot_id, false, false);
}

fn testModel(ctx: *const Ctx) ![]u8 {
    const p = try ctx.parse(wire.BotRequest);
    defer p.deinit();
    const ar = p.arena.allocator();
    const bot = p.value.bot orelse return error.InvalidParams;
    const d = ctx.daemon;
    const gio = std.Io.Threaded.global_single_threaded.io();
    d.actor_mu.lockUncancelable(gio);
    const snap, const key = blk: {
        defer d.actor_mu.unlock(gio);
        if (d.stopping.load(.acquire) or d.draining.load(.acquire)) return error.DaemonRestarting;
        const key = try validateModel(ctx, ar, bot);
        const snap = try engine.ModelSnapshot.capture(ar, d);
        _ = d.active_bot_jobs.fetchAdd(1, .acq_rel);
        break :blk .{ snap, key };
    };
    defer _ = d.active_bot_jobs.fetchSub(1, .acq_rel);
    const result = try snap.generate(ar, d, bot, .{
        .instructions = "Return only OK. No tools.",
        .prompt = "Connection test",
        .timeout_ms = 20_000,
        .effort = bot.effort,
        .cancel = &d.stopping,
    });
    if (result.text.len == 0 or result.calls.len != 0) return error.InvalidBotTest;
    d.actor_mu.lockUncancelable(gio);
    defer d.actor_mu.unlock(gio);
    if (!eq(key, try validateModel(ctx, ar, bot))) return error.BotModelChanged;
    return snapshot(ctx, p.value.bot_id, true, false);
}

test {
    _ = @import("../../bot/integration_test.zig");
}
