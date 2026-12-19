//! Exercise real Bot RPCs, provider HTTP, dispatch, queue, store and summary.
//! Only the provider and the external agent executable are replaced.
const std = @import("std");
const testing = std.testing;
const protocol = @import("shared").protocol;
const Daemon = @import("../core/actor.zig").Daemon;
const Subsystems = @import("../core/router.zig").Subsystems;
const Turn = @import("../runtime/executor.zig").LiveTurnSpec;
const maintenance = @import("../store/maintenance.zig");
const store = @import("store.zig");
const Str = []const u8;

fn runAgent(_: ?*anyopaque, d: *Daemon, turn: *Turn) void {
    defer {
        turn.deinit(d.allocator);
        d.allocator.destroy(turn);
        _ = d.active_runs.fetchSub(1, .acq_rel);
    }
    defer d.finishThreadLeaseAndDrain(turn.thread_id, turn.run_id, turn.epoch);
    const io = std.Io.Threaded.global_single_threaded.io();
    d.actor_mu.lockUncancelable(io);
    defer d.actor_mu.unlock(io);
    if (!d.isCurrentWriterLocked(turn.thread_id, turn.run_id, turn.epoch)) return;
    const valid = std.mem.eql(u8, turn.runtime, "pi") and std.mem.eql(u8, turn.thread_id, "existing") and
        std.mem.eql(u8, turn.prompt[turn.user_offset..], "review diff") and std.mem.eql(u8, turn.permission_mode, "approval-required");
    const seq = d.store.nextTimelineSeq(turn.thread_id);
    const entry = std.json.Stringify.valueAlloc(d.allocator, .{
        .ID = "worker-reply",
        .ThreadID = turn.thread_id,
        .RunID = turn.run_id,
        .Seq = seq,
        .Kind = "assistant",
        .Text = if (valid) @as(Str, "fixture-diff-ok") else "wrong worker",
        .Status = "completed",
    }, .{}) catch return;
    defer d.allocator.free(entry);
    d.store.upsertTimelineEntry("worker-reply", turn.thread_id, turn.run_id, seq, entry) catch return;
    const run = std.json.Stringify.valueAlloc(d.allocator, .{
        .ID = turn.run_id,
        .ThreadID = turn.thread_id,
        .Kind = "agent",
        .State = "completed",
        .Epoch = turn.epoch,
    }, .{}) catch return;
    defer d.allocator.free(run);
    d.store.updateRunJson(turn.run_id, "completed", run) catch return;
    _ = d.store.emitEvent("RunFinished", "pi", turn.thread_id, turn.run_id, @intCast(turn.epoch), seq) catch return;
    d.event_cv.broadcast(io);
}

fn functionCall(ar: std.mem.Allocator, name: Str, args: anytype) !Str {
    const item = .{
        .type = "function_call",
        .name = name,
        .call_id = name,
        .arguments = try std.json.Stringify.valueAlloc(ar, args, .{}),
    };
    const payload = try std.json.Stringify.valueAlloc(ar, .{
        .type = "response.completed",
        .response = .{ .status = "completed", .output = .{item} },
    }, .{});
    return std.fmt.allocPrint(ar, "data: {s}\n\n", .{payload});
}

fn serve(listener: *std.Io.net.Server) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const item =
        \\{"type":"function_call","call_id":"step-1","name":"dispatch","arguments":"{\"project_id\":\"p-bot\",\"thread_id\":\"existing\",\"agent\":\"pi\",\"task\":\"review diff\"}"}
    ;
    const interrupted = "data: {\"type\":\"response.output_item.done\",\"item\":" ++ item ++ "}";
    const proposal = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[" ++ item ++ "]}}";
    const summary =
        \\data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Bot summary: verified"}]}]}}
    ;
    const edit = try functionCall(ar, "edit_file", .{ .project_id = "p-bot", .path = "note.txt", .old_text = "before", .new_text = "after" });
    const exchanges = [_]struct { input: Str, tools: bool = true, output: Str }{
        .{ .input = "interrupted turn", .tools = true, .output = interrupted ++ "\n\n" },
        .{ .input = "check it", .tools = true, .output = proposal ++ "\n\n" },
        .{ .input = "fixture-diff-ok", .tools = true, .output = summary ++ "\n\n" },
        .{ .input = "scope check", .output = try functionCall(ar, "list_files", .{ .project_id = "outside", .path = "" }) },
        .{ .input = "inspect first", .output = try functionCall(ar, "list_threads", .{ .project_id = "p-bot", .query = "Exist", .cursor = "" }) },
        .{ .input = "next_cursor", .output = try functionCall(ar, "read_thread", .{ .project_id = "p-bot", .thread_id = "existing" }) },
        .{ .input = "fixture-diff-ok", .output = try functionCall(ar, "list_files", .{ .project_id = "p-bot", .path = "" }) },
        .{ .input = "note.txt", .output = try functionCall(ar, "read_file", .{ .project_id = "p-bot", .path = "note.txt", .offset = "" }) },
        .{ .input = "before", .output = edit },
        .{ .input = "queued question", .output = summary ++ "\n\n" },
        .{ .input = "approve this", .output = edit },
        .{ .input = "written", .output = summary ++ "\n\n" },
        .{ .input = "resume waiting", .output = summary ++ "\n\n" },
        .{ .input = "scheduled review", .output = summary ++ "\n\n" },
        .{ .input = "scheduled review", .output = summary ++ "\n\n" },
    };
    for (exchanges) |exchange| {
        const conn = try listener.accept(testing.io);
        defer conn.close(testing.io);
        var in_buffer: [4096]u8 = undefined;
        var out_buffer: [4096]u8 = undefined;
        var in = conn.reader(testing.io, &in_buffer);
        var out = conn.writer(testing.io, &out_buffer);
        var server = std.http.Server.init(&in.interface, &out.interface);
        var request = try server.receiveHead();
        try testing.expectEqual(std.http.Method.POST, request.head.method);
        try testing.expectEqualStrings("/v1/responses", request.head.target);
        const reader = try request.readerExpectContinue(&.{});
        const body = try reader.allocRemaining(testing.allocator, .limited(256 * 1024));
        defer testing.allocator.free(body);
        const value = try std.json.parseFromSlice(std.json.Value, testing.allocator, body, .{});
        defer value.deinit();
        const obj = value.value.object;
        try testing.expectEqualStrings("team/reviewer", obj.get("model").?.string);
        try testing.expectEqual(exchange.tools, obj.contains("tools"));
        try testing.expect(std.mem.indexOf(u8, body, "outsider-private") == null);
        try testing.expect(std.mem.indexOf(u8, body, exchange.input) != null);
        try request.respond(exchange.output, .{
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }},
        });
    }
}

fn rpc(d: *Daemon, ar: std.mem.Allocator, method: Str, params: protocol.BotRequest) !protocol.BotState {
    const args = try std.json.Stringify.valueAlloc(ar, params, .{ .emit_null_optional_fields = false });
    const reply = try d.dispatchRpc(method, "", args, false);
    defer reply.deinit(d.allocator);
    return std.json.parseFromSliceLeaky(protocol.BotState, ar, reply.body, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
}

fn runTurn(d: *Daemon, ar: std.mem.Allocator, req: protocol.BotRequest) !protocol.BotState {
    _ = try rpc(d, ar, "bot.send", req);
    return waitForIdle(d, ar, req.bot_id);
}

fn waitForIdle(d: *Daemon, ar: std.mem.Allocator, bot_id: Str) !protocol.BotState {
    const start = std.Io.Clock.awake.now(testing.io);
    while (d.active_bot_jobs.load(.acquire) != 0 or d.active_runs.load(.acquire) != 0) {
        if (start.untilNow(testing.io, .awake).toMilliseconds() > 8000) return error.BotDidNotFinish;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return rpc(d, ar, "bot.state", .{ .bot_id = bot_id });
}

fn waitForEdit(d: *Daemon, ar: std.mem.Allocator, req: protocol.BotRequest) !protocol.BotState {
    var state = try rpc(d, ar, "bot.send", req);
    const start = std.Io.Clock.awake.now(testing.io);
    while (state.approval == null) {
        if (!state.busy or start.untilNow(testing.io, .awake).toMilliseconds() > 8000) return error.ExpectedBotEdit;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
        state = try rpc(d, ar, "bot.state", .{ .bot_id = req.bot_id });
    }
    return state;
}

test "bot integration: scoped decision model dispatches to a human thread then summarizes its exact run" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(testing.io, .{});
    defer listener.deinit(testing.io);

    const d = try Daemon.init(a, ":memory:", "test", "test", "kephal");
    defer d.deinit();
    const subs = try Subsystems.init(a, "test", ":memory:", "", &d.store);
    defer subs.deinit();
    d.turn_runner_hook = runAgent;
    const settings = try std.json.Stringify.valueAlloc(a, .{ .settings = .{
        .title_generator = .{ .disabled = true },
        .model_providers = .{.{
            .id = "local-bot",
            .api = "openai-responses",
            .base_url = try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}/v1", .{listener.socket.address.getPort()}),
            .enabled = true,
            .models = .{.{ .id = "team/reviewer", .enabled = true, .tool_calling = true }},
        }},
    } }, .{});
    a.free(d.settings_json);
    d.settings_json = settings;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "note.txt", .data = "before" });
    const path = try tmp.dir.realPathFileAlloc(testing.io, ".", ar);
    try d.store.upsertProject("p-bot", path, try std.json.Stringify.valueAlloc(ar, .{ .ID = "p-bot", .Name = "Demo", .Path = path }, .{}));
    try d.store.upsertProject("outside", "other", "{\"ID\":\"outside\",\"Name\":\"outsider-private\",\"Path\":\"other\"}");
    const thread = try std.json.Stringify.valueAlloc(ar, .{
        .ID = "existing",
        .ProjectID = "p-bot",
        .Title = "Existing",
        .Worktree = path,
        .Runtime = "pi",
        .PermissionMode = "full-access",
        .Draft = "unsent draft",
    }, .{});
    try d.store.upsertThread("existing", "p-bot", path, 1, "hot", "", thread, thread);
    subs.attach(d);
    try testing.expectError(error.InvalidParams, rpc(d, ar, "bot.save", .{ .bot = .{ .name = "Bad avatar", .avatar = "../private" } }));
    const created = try rpc(d, ar, "bot.save", .{ .bot = .{
        .name = "Reviewer",
        .avatar = "rocket",
        .project_id = "p-bot",
        .model = .{ .provider_id = "local-bot", .model_id = "team/reviewer" },
    } });
    try testing.expect(created.bot_id.len != 0);
    try testing.expectEqualStrings("rocket", created.bots[0].avatar);
    const sidebar = try rpc(d, ar, "bot.state", .{ .summary_only = true });
    try testing.expectEqualStrings("rocket", sidebar.bots[0].avatar);
    var provider = try testing.io.concurrent(serve, .{&listener});
    defer provider.cancel(testing.io) catch {};
    const interrupted = try runTurn(d, ar, .{ .bot_id = created.bot_id, .client_id = "incomplete", .text = "interrupted turn" });
    try testing.expectEqual(0, interrupted.dispatches.len);
    try testing.expectEqual(2, interrupted.messages.len);
    try testing.expectEqualStrings("error", interrupted.messages[1].role);
    try testing.expectEqualStrings("IncompleteBotReply", interrupted.messages[1].content);
    const req: protocol.BotRequest = .{ .bot_id = created.bot_id, .client_id = "stable-request", .text = "check it" };
    const state = try runTurn(d, ar, req);
    try testing.expectEqual(1, state.dispatches.len);
    const job = state.dispatches[0];
    try testing.expectEqualStrings("existing", job.thread_id);
    try testing.expectEqualStrings("completed", job.state);
    try testing.expectEqualStrings("fixture-diff-ok", job.result);
    try testing.expectEqual(5, state.messages.len);
    try testing.expectEqualStrings("dispatch", state.messages[3].tool);
    const final = state.messages[state.messages.len - 1];
    try testing.expectEqualStrings("assistant", final.role);
    try testing.expectEqualStrings("Bot summary: verified", final.content);
    const replay = try rpc(d, ar, "bot.send", req);
    try testing.expectEqual(1, replay.dispatches.len);
    try testing.expectEqualStrings(job.run_id, replay.dispatches[0].run_id);
    const saved = (try d.store.getThreadJsonAlloc("existing")).?;
    defer a.free(saved);
    try testing.expect(std.mem.indexOf(u8, saved, "unsent draft") != null);
    const entries = try maintenance.runEntriesJsonAlloc(a, &d.store, job.run_id);
    defer a.free(entries);
    try testing.expect(std.mem.indexOf(u8, entries, "fixture-diff-ok") != null);
    var packed_runs = try maintenance.run(a, &d.store, .{}, .{ .CompactLegacyTimelines = true }, 0);
    defer packed_runs.deinit(a);
    try testing.expect(packed_runs.db.compacted_runs > 0);
    try testing.expectEqualStrings(job.result, (try store.dispatches(ar, &d.store, created.bots[0], ""))[0].result);
    try store.exec(&d.store, "UPDATE bot_dispatches SET result=NULL WHERE run_id=?", &.{job.run_id});
    try store.recoverResults(ar, &d.store);
    try testing.expectEqualStrings(job.result, (try store.dispatches(ar, &d.store, created.bots[0], ""))[0].result);

    const id = created.bot_id;
    try testing.expectError(error.BotChanged, rpc(d, ar, "bot.send", .{ .bot_id = id, .conversation_id = "stale", .client_id = "old", .text = "wrong conversation" }));
    const blocked = try runTurn(d, ar, .{ .bot_id = id, .client_id = "scope", .text = "scope check" });
    try testing.expectEqualStrings("Forbidden", blocked.messages[blocked.messages.len - 1].content);
    const pending = try waitForEdit(d, ar, .{ .bot_id = id, .client_id = "edit-1", .text = "inspect first" });
    try testing.expectEqualStrings("note.txt", pending.approval.?.path);
    const stale_preview = try rpc(d, ar, "bot.state", .{ .bot_id = id, .run_id = "old" });
    try testing.expect(stale_preview.messages.len == 0 and stale_preview.bots.len == 0 and stale_preview.approval == null);
    try testing.expectEqualStrings("before", pending.approval.?.old_text);
    try testing.expectEqual(1, pending.dispatches.len);
    try testing.expectError(error.ApprovalExpired, rpc(d, ar, "bot.decide", .{ .bot_id = id, .approval_id = "wrong", .decision = "accept" }));
    try testing.expectError(error.BotChanged, rpc(d, ar, "bot.stop", .{ .bot_id = id, .run_id = "old" }));
    const queued: protocol.BotRequest = .{ .bot_id = id, .client_id = "next", .text = "queued question" };
    for (0..2) |_| try testing.expectEqual(1, (try rpc(d, ar, "bot.send", queued)).queued);
    try testing.expectError(error.BotBusy, rpc(d, ar, "bot.save", .{ .bot = created.bots[0] }));
    _ = try rpc(d, ar, "bot.decide", .{ .bot_id = id, .approval_id = pending.approval.?.id, .decision = "decline" });
    const drained = try waitForIdle(d, ar, id);
    try testing.expectEqual(0, drained.queued);
    const tail = drained.messages[drained.messages.len - 3 ..];
    try testing.expectEqualStrings("Declined", tail[0].content);
    try testing.expectEqualStrings("queued question", tail[1].content);
    try testing.expectEqualStrings("assistant", tail[2].role);
    try testing.expectEqualStrings("before", try tmp.dir.readFileAlloc(testing.io, "note.txt", ar, .limited(128)));
    const next = try waitForEdit(d, ar, .{ .bot_id = id, .client_id = "edit-2", .text = "approve this" });
    try testing.expectError(error.ApprovalExpired, rpc(d, ar, "bot.decide", .{ .bot_id = id, .approval_id = pending.approval.?.id, .decision = "accept" }));
    _ = try rpc(d, ar, "bot.decide", .{ .bot_id = id, .approval_id = next.approval.?.id, .decision = "accept" });
    const done = try waitForIdle(d, ar, id);
    try testing.expectEqual(1, done.dispatches.len);
    try testing.expectEqualStrings("after", try tmp.dir.readFileAlloc(testing.io, "note.txt", ar, .limited(128)));

    // Simulate a crash between claiming a turn and finishing it. Only the untouched request is dequeued.
    try store.send(&d.store, created.bots[0], "unfinished", "unfinished", "never replay", "send/test");
    try store.exec(&d.store, "UPDATE bot_messages SET role='user' WHERE id='unfinished'", &.{});
    {
        // Occupy the worker slots without starting unrelated provider requests.
        const slots = "0123456789abcdef";
        var occupied: @import("engine.zig").Job = undefined;
        defer subs.bots.jobs.clearRetainingCapacity();
        for (0..slots.len) |i| try subs.bots.jobs.put(a, slots[i..][0..1], &occupied);
        const waiting: protocol.BotRequest = .{ .bot_id = id, .client_id = "waiting", .text = "resume waiting" };
        for (0..2) |_| try testing.expectEqual(1, (try rpc(d, ar, "bot.send", waiting)).queued);
    }
    try subs.bots.recover(d);
    const recovered = try waitForIdle(d, ar, id);
    try testing.expectEqual(0, recovered.queued);
    try testing.expectEqualStrings("BotInterrupted", recovered.messages[recovered.messages.len - 3].content);
    const resumed = recovered.messages[recovered.messages.len - 2];
    try testing.expectEqualStrings("resume waiting", resumed.content);
    try testing.expectEqualStrings("assistant", recovered.messages[recovered.messages.len - 1].role);
    for (0..50) |i| {
        const key = try std.fmt.allocPrint(ar, "page-{d}", .{i});
        try store.send(&d.store, created.bots[0], key, key, "question", "manual/test");
        try store.reply(ar, &d.store, created.bots[0], key, "assistant", "answer");
    }
    const latest = try rpc(d, ar, "bot.state", .{ .bot_id = id });
    try testing.expect(latest.has_older);
    try testing.expectEqual(100, latest.messages.len);
    try testing.expectEqualStrings("page-0", latest.messages[0].id);
    const previous = try rpc(d, ar, "bot.state", .{ .bot_id = id, .conversation_id = created.bots[0].conversation_id, .before_turn = latest.messages[0].id });
    try testing.expect(!previous.has_older);
    try testing.expectEqual(recovered.messages.len, previous.messages.len);
    try testing.expectEqualStrings(resumed.id, previous.messages[previous.messages.len - 1].turn_id);
    try testing.expectError(error.BotChanged, rpc(d, ar, "bot.state", .{ .bot_id = id, .conversation_id = "stale", .before_turn = "page-0" }));
    var trigger = protocol.BotRequest{
        .bot_id = id,
        .conversation_id = created.bots[0].conversation_id,
        .client_id = "timer-1",
        .routine_action = .save,
        .routine = .{ .name = "Review", .prompt = "scheduled review", .kind = .after, .seconds = 2 },
    };
    const armed = try rpc(d, ar, "bot.routine", trigger);
    try testing.expectEqual(1, armed.routines.len);
    const deadline = armed.routines[0].next_at;
    try testing.expect(deadline > 0);
    try testing.expectEqual(deadline, (try rpc(d, ar, "bot.routine", trigger)).routines[0].next_at);
    const idle = try d.dispatchRpc("shutdown", "", "{\"if_idle\":true}", false);
    defer idle.deinit(a);
    try testing.expectEqualStrings("false", idle.body);
    const began = std.Io.Clock.awake.now(testing.io);
    while (true) {
        const current = try rpc(d, ar, "bot.state", .{ .bot_id = id });
        if (std.mem.eql(u8, current.routines[0].last_status, "completed")) {
            const result = current.messages[current.messages.len - 2 ..];
            try testing.expectEqualStrings("Review", result[0].routine_name);
            try testing.expectEqual(deadline, result[0].scheduled_for);
            try testing.expectEqualStrings("Bot summary: verified", result[1].content);
            try testing.expect(current.routines[0].state == .finished and current.routines[0].next_at == 0);
            trigger.routine = current.routines[0];
            break;
        }
        if (began.untilNow(testing.io, .awake).toMilliseconds() > 7500) return error.TimerDidNotFire;
        try testing.io.sleep(.fromMilliseconds(60), .awake);
    }
    trigger.routine_action = .run;
    _ = try rpc(d, ar, "bot.routine", trigger);
    try testing.expectError(error.BotRoutineChanged, rpc(d, ar, "bot.routine", trigger));
    const manual = try waitForIdle(d, ar, id);
    try testing.expectEqual(0, manual.messages[manual.messages.len - 2].scheduled_for);
    try testing.expect(manual.routines[0].state == .finished and manual.routines[0].next_at == 0);
    try provider.await(testing.io);
}

fn runAgentWithApprovals(_: ?*anyopaque, d: *Daemon, turn: *Turn) void {
    defer {
        turn.deinit(d.allocator);
        d.allocator.destroy(turn);
        _ = d.active_runs.fetchSub(1, .acq_rel);
    }
    defer d.finishThreadLeaseAndDrain(turn.thread_id, turn.run_id, turn.epoch);
    const io = std.Io.Threaded.global_single_threaded.io();
    const warm_pool = @import("../runtime/warm_pool.zig");
    const gate_a = std.heap.page_allocator;

    const reqs = [_]struct { id: Str, cmd: Str }{
        .{ .id = "appr-bot-fast-1", .cmd = "gh issue list --state open" },
        .{ .id = "appr-bot-llm-2", .cmd = "zig build test" },
    };
    var all_accepted = true;
    for (reqs) |req| {
        warm_pool.runtime_asks.open(gate_a, req.id) catch {
            all_accepted = false;
            break;
        };
        const sum = std.fmt.allocPrint(d.allocator, "{{\"command\":\"{s}\"}}", .{req.cmd}) catch {
            all_accepted = false;
            break;
        };
        defer d.allocator.free(sum);
        const card = std.json.Stringify.valueAlloc(d.allocator, .{
            .ID = req.id,
            .ThreadID = turn.thread_id,
            .RunID = turn.run_id,
            .Method = "item/commandExecution/requestApproval",
            .Summary = sum,
            .State = "pending",
        }, .{}) catch {
            all_accepted = false;
            break;
        };
        defer d.allocator.free(card);
        {
            d.actor_mu.lockUncancelable(io);
            defer d.actor_mu.unlock(io);
            d.store.upsertApproval(req.id, turn.run_id, "pending", card) catch {
                all_accepted = false;
                break;
            };
            d.event_cv.broadcast(io);
        }
        const dec = warm_pool.runtime_asks.take(gate_a, req.id, 5000);
        if (dec) |val| {
            defer gate_a.free(val);
            if (!std.mem.eql(u8, val, "accept") and !std.mem.eql(u8, val, "acceptForSession")) all_accepted = false;
        } else {
            _ = warm_pool.runtime_asks.remove(gate_a, req.id);
            all_accepted = false;
        }
        {
            d.actor_mu.lockUncancelable(io);
            defer d.actor_mu.unlock(io);
            d.store.upsertApproval(req.id, turn.run_id, "resolved", card) catch {};
            d.event_cv.broadcast(io);
        }
    }

    d.actor_mu.lockUncancelable(io);
    defer d.actor_mu.unlock(io);
    if (!d.isCurrentWriterLocked(turn.thread_id, turn.run_id, turn.epoch)) return;
    const seq = d.store.nextTimelineSeq(turn.thread_id);
    const entry = std.json.Stringify.valueAlloc(d.allocator, .{
        .ID = "worker-appr-reply",
        .ThreadID = turn.thread_id,
        .RunID = turn.run_id,
        .Seq = seq,
        .Kind = "assistant",
        .Text = if (all_accepted) @as(Str, "both-approvals-passed") else "approval-failed",
        .Status = "completed",
    }, .{}) catch return;
    defer d.allocator.free(entry);
    d.store.upsertTimelineEntry("worker-appr-reply", turn.thread_id, turn.run_id, seq, entry) catch return;
    const run = std.json.Stringify.valueAlloc(d.allocator, .{
        .ID = turn.run_id,
        .ThreadID = turn.thread_id,
        .Kind = "agent",
        .State = "completed",
        .Epoch = turn.epoch,
    }, .{}) catch return;
    defer d.allocator.free(run);
    d.store.updateRunJson(turn.run_id, "completed", run) catch return;
    _ = d.store.emitEvent("RunFinished", "pi", turn.thread_id, turn.run_id, @intCast(turn.epoch), seq) catch return;
    d.event_cv.broadcast(io);
}

fn serveGrokBotFlow(listener: *std.Io.net.Server) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    // Turn 1 Round 1: private scratchpad prose + parallel [run_command, send_message(final="false")].
    // The harness MUST keep scratchpad prose private, deliver send_message immediately BEFORE run_command,
    // and execute run_command directly without dispatching an agent.
    const private_note = .{
        .type = "message",
        .content = .{.{ .type = "output_text", .text = "PRIVATE_SCRATCHPAD_NEVER_SHOW" }},
    };
    const run_cmd_item = .{
        .type = "function_call",
        .name = "run_command",
        .call_id = "cmd-1",
        .arguments = try std.json.Stringify.valueAlloc(ar, .{ .project_id = "p-seg", .command = "echo hello-direct-bot" }, .{}),
    };
    const heads_up_item = .{
        .type = "function_call",
        .name = "send_message",
        .call_id = "msg-1",
        .arguments = try std.json.Stringify.valueAlloc(ar, .{ .text = "我去直接跑一下命令。", .final = "false" }, .{}),
    };
    const round1 = try std.fmt.allocPrint(ar, "data: {s}\n\n", .{try std.json.Stringify.valueAlloc(ar, .{
        .type = "response.completed",
        .response = .{ .status = "completed", .output = .{ private_note, run_cmd_item, heads_up_item } },
    }, .{})});

    // Turn 1 Round 2: two intentional send_message bubbles, the second with final="true",
    // closing the turn immediately with ZERO wasted extra round-trip.
    const bubble2 = .{
        .type = "function_call",
        .name = "send_message",
        .call_id = "msg-2",
        .arguments = try std.json.Stringify.valueAlloc(ar, .{ .text = "命令已执行，输出包含 hello-direct-bot。", .final = "false" }, .{}),
    };
    const bubble3 = .{
        .type = "function_call",
        .name = "send_message",
        .call_id = "msg-3",
        .arguments = try std.json.Stringify.valueAlloc(ar, .{ .text = "还需要我继续查什么吗？", .final = "true" }, .{}),
    };
    const round2 = try std.fmt.allocPrint(ar, "data: {s}\n\n", .{try std.json.Stringify.valueAlloc(ar, .{
        .type = "response.completed",
        .response = .{ .status = "completed", .output = .{ bubble2, bubble3 } },
    }, .{})});

    // Turn 2: two consecutive silent tool rounds trigger Grok-Bot <system_reminder> middleware,
    // followed by send_message(final="false") and "(pass)" silent termination.
    const silent1 = try functionCall(ar, "list_files", .{ .project_id = "p-seg", .path = "" });
    const silent2 = try functionCall(ar, "search_files", .{ .project_id = "p-seg", .query = "hello", .path = "" });
    const after_reminder = try functionCall(ar, "send_message", .{ .text = "查完目录了，一切正常。", .final = "false" });
    const pass_reply =
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"(pass)\"}]}]}}\n\n";

    // Turn 3: dispatched agent triggers both Tier-1 fast-path approval and Tier-2 LLM autonomous judge.
    const dispatch_round = try functionCall(ar, "dispatch", .{
        .project_id = "p-seg",
        .thread_id = "",
        .agent = "pi",
        .task = "run checks and tests",
    });
    const judge_reply =
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"{\\\"decision\\\":\\\"accept\\\",\\\"reason\\\":\\\"requested test command\\\"}\"}]}]}}\n\n";
    const dispatch_final = try functionCall(ar, "send_message", .{ .text = "代理已经完成检查。", .final = "true" });

    const exchanges = [_]struct { input: Str, tools: bool, output: Str }{
        .{ .input = "check direct tools", .tools = true, .output = round1 },
        .{ .input = "hello-direct-bot", .tools = true, .output = round2 },
        .{ .input = "silent tool rounds", .tools = true, .output = silent1 },
        .{ .input = "entries", .tools = true, .output = silent2 },
        .{ .input = "<system_reminder>", .tools = true, .output = after_reminder },
        .{ .input = "\\\"sent\\\":true", .tools = true, .output = pass_reply },
        .{ .input = "dispatch with approvals", .tools = true, .output = dispatch_round },
        .{ .input = "zig build test", .tools = false, .output = judge_reply },
        .{ .input = "both-approvals-passed", .tools = true, .output = dispatch_final },
    };

    for (exchanges) |exchange| {
        const conn = try listener.accept(testing.io);
        defer conn.close(testing.io);
        var in_buffer: [4096]u8 = undefined;
        var out_buffer: [4096]u8 = undefined;
        var in = conn.reader(testing.io, &in_buffer);
        var out = conn.writer(testing.io, &out_buffer);
        var server = std.http.Server.init(&in.interface, &out.interface);
        var request = try server.receiveHead();
        const reader = try request.readerExpectContinue(&.{});
        const body = try reader.allocRemaining(testing.allocator, .limited(256 * 1024));
        defer testing.allocator.free(body);
        const value = try std.json.parseFromSlice(std.json.Value, testing.allocator, body, .{});
        defer value.deinit();
        try testing.expectEqual(exchange.tools, value.value.object.contains("tools"));
        try testing.expect(std.mem.indexOf(u8, body, exchange.input) != null);
        try request.respond(exchange.output, .{
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }},
        });
    }
}

test "bot integration: Grok-Bot send_message bubbles, direct tools, silent-tool reminder, and autonomous approval" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(testing.io, .{});
    defer listener.deinit(testing.io);

    const d = try Daemon.init(a, ":memory:", "test", "test", "kephal");
    defer d.deinit();
    const subs = try Subsystems.init(a, "test", ":memory:", "", &d.store);
    defer subs.deinit();
    d.turn_runner_hook = runAgentWithApprovals;
    const settings = try std.json.Stringify.valueAlloc(a, .{ .settings = .{
        .title_generator = .{ .disabled = true },
        .model_providers = .{.{
            .id = "local-bot",
            .api = "openai-responses",
            .base_url = try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}/v1", .{listener.socket.address.getPort()}),
            .enabled = true,
            .models = .{.{ .id = "team/fast", .enabled = true, .tool_calling = true, .efforts = .{ "low", "medium", "high" } }},
        }},
    } }, .{});
    a.free(d.settings_json);
    d.settings_json = settings;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "note.txt", .data = "hello world" });
    const path = try tmp.dir.realPathFileAlloc(testing.io, ".", ar);
    try d.store.upsertProject("p-seg", path, try std.json.Stringify.valueAlloc(ar, .{ .ID = "p-seg", .Name = "SegDemo", .Path = path }, .{}));
    subs.attach(d);

    const created = try rpc(d, ar, "bot.save", .{ .bot = .{
        .name = "FastBot",
        .project_id = "p-seg",
        .model = .{ .provider_id = "local-bot", .model_id = "team/fast" },
    } });
    var provider = try testing.io.concurrent(serveGrokBotFlow, .{&listener});
    defer provider.cancel(testing.io) catch {};

    // Turn 1: send_message bubbles are intentionally emitted by tool calls; private prose never leaks!
    const state1 = try runTurn(d, ar, .{ .bot_id = created.bot_id, .client_id = "seg-1", .text = "check direct tools" });
    try testing.expectEqual(@as(usize, 0), state1.dispatches.len);
    var t1_bubbles: std.ArrayList(Str) = .empty;
    for (state1.messages) |m| {
        if (std.mem.eql(u8, m.role, "assistant")) try t1_bubbles.append(ar, m.content);
        try testing.expect(std.mem.indexOf(u8, m.content, "PRIVATE_SCRATCHPAD") == null);
    }
    try testing.expectEqual(@as(usize, 3), t1_bubbles.items.len);
    try testing.expectEqualStrings("我去直接跑一下命令。", t1_bubbles.items[0]);
    try testing.expectEqualStrings("命令已执行，输出包含 hello-direct-bot。", t1_bubbles.items[1]);
    try testing.expectEqualStrings("还需要我继续查什么吗？", t1_bubbles.items[2]);

    // Turn 2: consecutive silent tool rounds trigger <system_reminder> and "(pass)" is suppressed!
    const state2 = try runTurn(d, ar, .{ .bot_id = created.bot_id, .client_id = "seg-2", .text = "silent tool rounds" });
    var t2_bubbles: std.ArrayList(Str) = .empty;
    for (state2.messages) |m| {
        if (std.mem.eql(u8, m.role, "assistant")) {
            try testing.expect(!std.mem.eql(u8, m.content, "(pass)"));
            try t2_bubbles.append(ar, m.content);
        }
    }
    try testing.expectEqual(@as(usize, 4), t2_bubbles.items.len);
    try testing.expectEqualStrings("查完目录了，一切正常。", t2_bubbles.items[3]);
    try testing.expectEqualStrings("assistant", state2.messages[state2.messages.len - 1].role);

    // Turn 3: Bot dispatches an agent and autonomously approves both fast-path and LLM-judged requests!
    const state3 = try runTurn(d, ar, .{ .bot_id = created.bot_id, .client_id = "seg-3", .text = "dispatch with approvals" });
    try testing.expectEqual(@as(usize, 1), state3.dispatches.len);
    try testing.expectEqualStrings("completed", state3.dispatches[0].state);
    try testing.expectEqualStrings("both-approvals-passed", state3.dispatches[0].result);
    try testing.expectEqualStrings("代理已经完成检查。", state3.messages[state3.messages.len - 1].content);

    try provider.await(testing.io);
}
