//! A due occurrence is committed to the Bot inbox in the same transaction as its next deadline.
const std = @import("std");
const wire = @import("shared").protocol;
const store = @import("store.zig");
const engine = @import("engine.zig");
const Store = @import("../store/db.zig").Store;
const Daemon = @import("../core/actor.zig").Daemon;
const sql = @import("../c_libs.zig").sqlite;
const Routine = wire.BotRoutine;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const fmt = std.fmt.allocPrint;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub fn earliest(ar: Allocator, st: *Store) !i64 {
    const rows = try store.query(i64, ar, st, "SELECT next_at FROM bot_routines WHERE next_at>0 ORDER BY next_at LIMIT 1", &.{});
    return if (rows.len == 0) 0 else rows[0];
}

pub fn list(ar: Allocator, st: *Store, bot: wire.Bot) ![]const Routine {
    return store.query(Routine, ar, st,
        \\SELECT json_set(s.data,'$.next_at',s.next_at,
        \\ '$.next_local',CASE WHEN s.next_at>0 THEN strftime('%Y-%m-%d %H:%M:%S',s.next_at,'unixepoch','localtime') ELSE '' END,
        \\ '$.last_local',coalesce(strftime('%Y-%m-%d %H:%M:%S',m.created_at,'localtime'),''),
        \\ '$.last_status',CASE WHEN msg.role='error' THEN CASE msg.content
        \\ WHEN 'Declined' THEN 'declined' WHEN 'Canceled' THEN 'stopped' WHEN 'BotInterrupted' THEN 'interrupted' ELSE 'failed' END
        \\ WHEN msg.role='assistant' THEN CASE WHEN EXISTS(
        \\ SELECT 1 FROM bot_steps WHERE message_id=m.id AND status IN ('failed','interrupted','canceled','cancelled','needs_reconcile'))
        \\ THEN 'partial' ELSE 'completed' END
        \\ WHEN m.role='user' THEN 'running' ELSE coalesce(m.role,'') END,
        \\ '$.last_result',substr(coalesce(msg.content,''),1,240))
        \\FROM bot_routines s LEFT JOIN bot_messages m ON m.id=s.last_message
        \\LEFT JOIN bot_messages msg ON msg.rowid=(
        \\ SELECT r.rowid FROM bot_messages r
        \\ WHERE r.bot_id=s.bot_id AND r.parent_id=m.id AND r.role IN ('assistant','error') AND r.fingerprint<>'segment'
        \\ ORDER BY (r.role='error') DESC, r.rowid DESC LIMIT 1
        \\)
        \\WHERE s.bot_id=? AND s.conversation_id=? ORDER BY s.next_at=0,s.next_at,s.rowid DESC
    , &.{ bot.id, bot.conversation_id });
}

fn next(ar: Allocator, st: *Store, r: Routine, from: i64, previous: i64) !i64 {
    if (r.kind == .after or r.kind == .every) {
        const min: i64 = if (r.kind == .every) 10 else 1;
        if (r.seconds < min or r.seconds > 366 * 86400) return error.InvalidBotTime;
        if (previous <= 0) return from + r.seconds;
        if (r.kind == .after) return 0;
        // Keep the original cadence. Coalesce missed periods after sleep into a single turn.
        return from + r.seconds - @mod(from - previous, r.seconds);
    }
    if (r.kind == .at and previous != 0) return 0;
    const fixed = r.kind == .at;
    if (r.time.len != (if (fixed) @as(usize, 16) else 5) or r.weekday < 1 or r.weekday > 7) return error.InvalidBotTime;
    const stamp = try fmt(ar, "{d}", .{from});
    const weekday = if (r.kind == .weekly) try fmt(ar, "{d}", .{r.weekday % 7}) else "";
    // Rebuild the local calendar time each day. Skip nonexistent spring-forward times.
    const rows = try store.query(i64, ar, st,
        \\WITH RECURSIVE days(n) AS (SELECT 0 UNION ALL SELECT n+1 FROM days WHERE n<14),
        \\ slots(s) AS (SELECT CASE WHEN length(?2)=16 THEN ?2
        \\ ELSE date(?1,'unixepoch','localtime','+'||n||' days')||' '||?2 END FROM days)
        \\SELECT unixepoch(s,'utc') FROM slots WHERE unixepoch(s,'utc')>CAST(?1 AS INTEGER)
        \\ AND (?3='' OR strftime('%w',s)=?3)
        \\ AND strftime('%Y-%m-%d %H:%M',unixepoch(s,'utc'),'unixepoch','localtime')=s
        \\ ORDER BY 1 LIMIT 1
    , &.{ stamp, r.time, weekday });
    return if (rows.len == 1) rows[0] else error.InvalidBotTime;
}

fn first(ar: Allocator, st: *Store, r: Routine, instant: std.Io.Timestamp) !i64 {
    // Deadlines use whole seconds. A relative timer must wait at least the requested duration.
    const relative = r.kind == .after or r.kind == .every;
    const round_up = relative and @mod(instant.nanoseconds, std.time.ns_per_s) != 0;
    return next(ar, st, r, instant.toSeconds() + @as(i64, @intFromBool(round_up)), 0);
}

fn spec(r: Routine) Routine {
    return .{
        .name = std.mem.trim(u8, r.name, " \t\r\n"),
        .prompt = std.mem.trim(u8, r.prompt, " \t\r\n"),
        .kind = r.kind,
        .seconds = r.seconds,
        .time = std.mem.trim(u8, r.time, " \t\r\n"),
        .weekday = r.weekday,
    };
}

fn sameTime(a: Routine, b: Routine) bool {
    return a.kind == b.kind and a.seconds == b.seconds and eq(a.time, b.time) and a.weekday == b.weekday;
}

fn write(ar: Allocator, st: *Store, bot: wire.Bot, value: Routine, due: i64, create_key: ?Str) !void {
    var r = spec(value);
    r.id = value.id;
    r.version = value.version;
    r.state = value.state;
    const raw = try std.json.Stringify.valueAlloc(ar, r, .{});
    const deadline = try fmt(ar, "{d}", .{due});
    if (create_key) |key| {
        try store.exec(st, "INSERT INTO bot_routines(id,bot_id,conversation_id,data,next_at,create_key) VALUES(?,?,?,?,?,?)", &.{ r.id, bot.id, bot.conversation_id, raw, deadline, key });
    } else {
        try store.exec(st, "UPDATE bot_routines SET data=?,next_at=? WHERE id=? AND bot_id=? AND conversation_id=?", &.{ raw, deadline, r.id, bot.id, bot.conversation_id });
    }
}

fn pending(r: Routine) bool {
    return eq(r.last_status, "queued") or eq(r.last_status, "running");
}

fn enqueue(ar: Allocator, st: *Store, bot: wire.Bot, r: Routine, tick: ?i64) !void {
    if (pending(r)) return error.BotRoutineBusy;
    if (try store.queued(ar, st, bot) >= 32) return error.BotQueueFull;
    const id = try store.id(ar);
    const automatic = tick != null;
    const due = if (tick) |at| try next(ar, st, r, at, r.next_at) else r.next_at;
    var updated = r;
    if (automatic and due == 0) updated.state = .finished;
    if (!automatic or updated.state != r.state) updated.version += 1;
    const key = try fmt(ar, "routine/{s}/{s}", .{ r.id, id });
    try sql.exec(st.db, "BEGIN IMMEDIATE");
    errdefer sql.exec(st.db, "ROLLBACK") catch {};
    try store.send(st, bot, id, key, r.prompt, "send/routine");
    try store.exec(st, "UPDATE bot_messages SET routine_id=?,routine_name=?,scheduled_for=? WHERE id=?", &.{
        r.id, r.name, if (automatic) try fmt(ar, "{d}", .{r.next_at}) else "0", id,
    });
    try store.exec(st, "UPDATE bot_routines SET last_message=? WHERE id=?", &.{ id, r.id });
    try write(ar, st, bot, updated, due, null);
    try sql.exec(st.db, "COMMIT");
}

pub fn change(ar: Allocator, d: *Daemon, bot: wire.Bot, req: wire.BotRequest) !void {
    const st = &d.store;
    const requested = req.routine orelse return error.InvalidParams;
    const action = req.routine_action orelse return error.InvalidParams;
    if (!eq(bot.conversation_id, req.conversation_id)) return error.BotChanged;
    if (action != .delete and action != .pause) try engine.verify(ar, d, bot);
    const all = try list(ar, st, bot);
    const creating = action == .save and requested.id.len == 0;
    var r = if (creating) Routine{} else for (all) |row| {
        if (eq(row.id, requested.id)) break row;
    } else return error.BotRoutineChanged;
    if (requested.version != r.version) return error.BotRoutineChanged;
    switch (action) {
        .delete => return store.exec(st, "DELETE FROM bot_routines WHERE id=? AND bot_id=?", &.{ r.id, bot.id }),
        .run => return enqueue(ar, st, bot, r, null),
        .pause => {
            if (r.state != .active) return error.BotRoutineChanged;
            r.state = .paused;
            r.next_at = 0;
        },
        .@"resume" => {
            if (r.state != .paused) return error.BotRoutineChanged;
            r.state = .active;
            r.next_at = try first(ar, st, r, std.Io.Clock.real.now(engine.io()));
        },
        .save => {
            const input = spec(requested);
            if (input.name.len == 0 or input.name.len > 160 or input.prompt.len == 0 or input.prompt.len > 32768 or
                std.mem.indexOfAny(u8, input.name, "\r\n\x00") != null) return error.InvalidParams;
            if (creating) {
                if (req.client_id.len == 0 or req.client_id.len > 256) return error.InvalidParams;
                const duplicates = try store.query(Routine, ar, st, "SELECT data FROM bot_routines WHERE bot_id=? AND create_key=?", &.{ bot.id, req.client_id });
                if (duplicates.len != 0) {
                    for (all) |existing| {
                        if (eq(existing.id, duplicates[0].id) and sameTime(existing, input) and
                            eq(existing.name, input.name) and eq(existing.prompt, input.prompt)) return;
                    }
                    return error.CommandConflict;
                }
                if (all.len >= 64) return error.BotRoutineLimit;
            }
            const deadline = try first(ar, st, input, std.Io.Clock.real.now(engine.io()));
            var updated = input;
            updated.id = if (creating) try store.id(ar) else r.id;
            updated.version = r.version;
            if (r.state == .paused) updated.state = .paused;
            updated.next_at = if (updated.state == .paused) 0 else if (sameTime(input, r) and r.next_at > 0) r.next_at else deadline;
            r = updated;
        },
    }
    r.version += 1;
    try write(ar, st, bot, r, r.next_at, if (creating) req.client_id else null);
}

pub fn pauseAfterFailure(st: *Store, bot_id: Str, message: Str, err: anyerror) !void {
    switch (err) {
        error.BotProjectRemoved, error.BotModelRequired, error.BotModelChanged, error.ModelUnavailable, error.AmbiguousModel, error.InvalidModel => {},
        error.InvalidEndpoint, error.InvalidOAuthEndpoint, error.InvalidHeader, error.MissingProviderKey => {},
        error.BotUnauthorized, error.OAuthNotSignedIn, error.OAuthExpired, error.OAuthServerChanged, error.CodexOAuthNotSignedIn, error.CodexOAuthAccountChanged => {},
        else => return,
    }
    try store.exec(st,
        \\UPDATE bot_routines SET next_at=0,data=json_set(data,'$.state','paused','$.version',json_extract(data,'$.version')+1)
        \\WHERE bot_id=? AND last_message=? AND next_at>0
    , &.{ bot_id, message });
}

/// actor_mu serializes pending edits, deletion, inbox delivery and the advancement of each deadline.
pub fn fire(ar: Allocator, d: *Daemon, at: i64) !bool {
    const st = &d.store;
    const bots = try store.query(Str, ar, st,
        \\SELECT json_quote(bot_id) FROM bot_routines WHERE next_at>0 AND next_at<=CAST(? AS INTEGER)
        \\GROUP BY bot_id ORDER BY min(next_at)
    , &.{try fmt(ar, "{d}", .{at})});
    var changed = false;
    for (bots) |bot_id| {
        const bot = try store.load(ar, st, bot_id);
        for (try list(ar, st, bot)) |r| {
            if (r.next_at <= 0 or r.next_at > at) continue;
            if (pending(r)) {
                if (r.kind == .every or r.kind == .daily or r.kind == .weekly) {
                    try write(ar, st, bot, r, try next(ar, st, r, at, r.next_at), null);
                    changed = true;
                }
                continue;
            }
            enqueue(ar, st, bot, r, at) catch |err| {
                if (err == error.BotQueueFull) break;
                return err;
            };
            changed = true;
        }
    }
    return changed;
}

test "Bot routines validate calendar times, coalesce missed deadlines and skip overlapping runs" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try Daemon.init(t.allocator, ":memory:", "v", "build", "exe");
    defer d.deinit();
    const st = &d.store;
    const at = 1_800_000_000;
    const base = std.Io.Timestamp.fromNanoseconds(at * std.time.ns_per_s);
    const delay = Routine{ .kind = .after, .seconds = 1 };
    try t.expectEqual(at + 1, try first(a, st, delay, base));
    try t.expectEqual(at + 2, try first(a, st, delay, base.addDuration(.fromMilliseconds(999))));
    const daily = try next(a, st, .{ .kind = .daily, .time = "09:30" }, at, 0);
    try t.expect(daily > at and daily <= at + 25 * 3600);
    const week = try next(a, st, .{ .kind = .weekly, .time = "07:00", .weekday = 7 }, at, 0);
    const time = (try store.query(Str, a, st, "SELECT json_quote(strftime('%w %H:%M',?,'unixepoch','localtime'))", &.{try fmt(a, "{d}", .{week})}))[0];
    try t.expectEqualStrings("0 07:00", time);
    try t.expectError(error.InvalidBotTime, next(a, st, .{ .kind = .at, .time = "2025-01-12 14:03" }, at, 0));
    try t.expectError(error.InvalidBotTime, next(a, st, .{ .kind = .at, .time = "2032-02-31 09:00" }, at, 0));
    try t.expectError(error.InvalidBotTime, next(a, st, .{ .time = "25:10" }, at, 0));
    try t.expectError(error.InvalidBotTime, next(a, st, .{ .kind = .every, .seconds = 0 }, at, 0));
    const bot = wire.Bot{ .id = "bot", .conversation_id = "scope", .version = 1 };
    try store.set(a, st, bot);
    const r = Routine{ .id = "hourly", .name = "Summary", .kind = .every, .seconds = 60, .prompt = "inspect", .version = 1 };
    try write(a, st, bot, r, at, "new");
    try t.expect(!try fire(a, d, at - 1));
    try t.expect(try fire(a, d, at + 124));
    try t.expectEqual(at + 180, try earliest(a, st));
    try t.expect(!try fire(a, d, at + 124));
    try t.expect(try fire(a, d, at + 180));
    try t.expectEqual(at + 240, try earliest(a, st));
    try t.expectEqual(1, try store.queued(a, st, bot));
    var req = wire.BotRequest{ .bot_id = bot.id, .routine = r, .routine_action = .pause, .conversation_id = "old" };
    try t.expectError(error.BotChanged, change(a, d, bot, req));
    req.conversation_id = "scope";
    try change(a, d, bot, req);
    try t.expectEqual(0, try earliest(a, st));
    try t.expect(!try fire(a, d, at + 1234));
    try t.expectError(error.BotRoutineChanged, change(a, d, bot, req));
    req.routine_action = .delete;
    req.routine = (try list(a, st, bot))[0];
    try change(a, d, bot, req);
    try t.expectEqual(0, (try list(a, st, bot)).len);
    try t.expectEqual(1, try store.queued(a, st, bot));
}

test "Routine results distinguish decline, interruption and authorization failures, and stop on scope changes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try Daemon.init(t.allocator, ":memory:", "v", "build", "exe");
    defer d.deinit();
    const st = &d.store;
    var bot = wire.Bot{ .id = "bot", .conversation_id = "scope", .version = 1, .model = .{ .model_id = "model" } };
    try store.set(a, st, bot);
    const r = Routine{ .id = "daily", .name = "Report", .kind = .every, .seconds = 60, .prompt = "inspect", .version = 1 };
    try write(a, st, bot, r, 1000, "daily");
    var last_message: Str = "";
    for ([_]anyerror{ error.Declined, error.Canceled, error.BotInterrupted, error.BotUnauthorized }, [_]Str{ "declined", "stopped", "interrupted", "failed" }, 0..) |err, status, i| {
        const due = try earliest(a, st);
        try t.expectEqual(@as(i64, @intCast(1000 + i * 60)), due);
        try t.expect(try fire(a, d, due));
        const messages = try store.query(Str, a, st, "SELECT json_quote(id) FROM bot_messages WHERE role='queued'", &.{});
        try t.expectEqual(1, messages.len);
        try store.exec(st, "UPDATE bot_messages SET role='user' WHERE id=?", &.{messages[0]});
        try store.steer(a, st, bot, messages[0], 0, messages[0], "add detail", "steer/test");
        const running = (try list(a, st, bot))[0];
        try t.expectEqualStrings("running", running.last_status);
        try t.expectEqualStrings("", running.last_result);
        try store.reply(a, st, bot, messages[0], "error", @errorName(err));
        try pauseAfterFailure(st, bot.id, messages[0], err);
        try t.expectEqualStrings(status, (try list(a, st, bot))[0].last_status);
        last_message = messages[0];
    }
    try t.expectEqual(0, try earliest(a, st));
    try t.expect((try list(a, st, bot))[0].state == .paused);
    for ([_]anyerror{ error.InvalidEndpoint, error.AmbiguousModel, error.CodexOAuthAccountChanged, error.OAuthServerChanged, error.OAuthExpired }) |err| {
        try write(a, st, bot, r, 2000, null);
        try pauseAfterFailure(st, bot.id, last_message, err);
        try t.expectEqual(0, try earliest(a, st));
    }
    try write(a, st, bot, r, 2000, null);
    try pauseAfterFailure(st, bot.id, last_message, error.Timeout);
    try pauseAfterFailure(st, bot.id, last_message, error.BotRateLimited);
    try t.expectEqual(2000, try earliest(a, st));
    bot.model = .{};
    try store.set(a, st, bot);
    try t.expectEqual(0, try earliest(a, st));
    try write(a, st, bot, r, 2100, null);
    bot.conversation_id = "other";
    try store.set(a, st, bot);
    try t.expectEqual(0, try earliest(a, st));
    try t.expectEqual(0, (try list(a, st, bot)).len);
    try t.expect(!try fire(a, d, 2100));
}
