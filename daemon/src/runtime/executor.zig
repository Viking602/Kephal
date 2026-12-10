//! Live Subprocess Turn Executor connecting all 5 independent Runtime protocols
//! (`codex`, `claude`, `pi`, `dim`, plus standalone fallback `acp` for `agy`) to Core Actor:
//! spawns real CLI child processes with full bidirectional JSON-RPC/stream handshakes,
//! streams deltas in-place into SQLite timeline, persists bound ProviderIDs, and broadcasts events.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const reg = @import("registry.zig");
const discover = @import("discover.zig");
const thread_lock = @import("thread_lock.zig");
const core = reg.core;
const Daemon = @import("../core/actor.zig").Daemon;
const Allocator = std.mem.Allocator;

pub const ExecutionOutcome = struct {
    completed: bool = false,
    failed: bool = false,
    cancelled: bool = false,
    text_bytes: usize = 0,
    reasoning_bytes: usize = 0,
    tool_events: usize = 0,
    input_tokens: i64 = 0,
    output_tokens: i64 = 0,
    bound_session_id: []u8 = &.{},
    error_message: []u8 = &.{},

    pub fn deinit(self: *ExecutionOutcome, a: Allocator) void {
        if (self.bound_session_id.len > 0) a.free(self.bound_session_id);
        if (self.error_message.len > 0) a.free(self.error_message);
        self.bound_session_id = &.{};
        self.error_message = &.{};
    }
};

pub const LiveTurnSpec = struct {
    thread_id: []u8,
    run_id: []u8,
    writer_id: []u8,
    epoch: u64 = 0,
    runtime: []u8,
    model: []u8,
    effort: []u8,
    permission_mode: []u8,
    service_tier: []u8,
    provider_id: []u8,
    cwd: []u8,
    prompt: []u8,
    created_at: []u8,
    started_at: []u8,

    pub fn deinit(self: *LiveTurnSpec, a: Allocator) void {
        a.free(self.thread_id);
        a.free(self.run_id);
        a.free(self.writer_id);
        a.free(self.runtime);
        a.free(self.model);
        a.free(self.effort);
        a.free(self.permission_mode);
        a.free(self.service_tier);
        a.free(self.provider_id);
        a.free(self.cwd);
        a.free(self.prompt);
        a.free(self.created_at);
        a.free(self.started_at);
    }
};

pub fn formatIsoNowAlloc(a: Allocator) ![]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const secs_i64 = std.Io.Clock.real.now(io).toSeconds();
    const secs: u64 = if (secs_i64 > 0) @intCast(secs_i64) else 0;
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const ed = es.getEpochDay();
    const yd = ed.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    });
}

/// Resolve an agent CLI executable path from probe_cache.json, common user/homebrew paths, or PATH.
pub fn resolveRuntimeExeAlloc(a: Allocator, probe_json: []const u8, runtime_id: []const u8) ![]u8 {
    // 1. Check probe_cache / probe_json for exact probed path
    if (probe_json.len > 2) {
        if (std.json.parseFromSlice(std.json.Value, a, probe_json, .{})) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (parsed.value.object.get(runtime_id)) |rt_v| {
                    if (rt_v == .object) {
                        if (rt_v.object.get("Path")) |pv| {
                            if (pv == .string and pv.string.len > 0) {
                                const io = std.Io.Threaded.global_single_threaded.io();
                                if (std.Io.Dir.cwd().statFile(io, pv.string, .{})) |_| {
                                    return a.dupe(u8, pv.string);
                                } else |_| {}
                            }
                        }
                    }
                }
            }
        } else |_| {}
    }

    if (discover.findSpec(runtime_id)) |spec| {
        if (try discover.findRuntimeExecutableAlloc(a, spec)) |path| return path;
    }
    return a.dupe(u8, if (std.mem.eql(u8, runtime_id, "dim")) "dimcode" else runtime_id);
}

pub const buildChildEnv = discover.childEnvAlloc;

const LiveSink = struct {
    a: Allocator,
    daemon: *Daemon,
    thread_id: []const u8,
    run_id: []const u8,
    runtime_id: []const u8,
    epoch: u64 = 0,
    outcome: ExecutionOutcome = .{},
    assistant_seq: i64 = 0,
    assistant_id: [64]u8 = undefined,
    assistant_id_len: usize = 0,
    assistant_buf: std.ArrayList(u8) = .empty,
    reasoning_seq: i64 = 0,
    reasoning_id: [64]u8 = undefined,
    reasoning_id_len: usize = 0,
    reasoning_buf: std.ArrayList(u8) = .empty,
    tool_seqs: std.StringHashMapUnmanaged(ToolState) = .empty,

    const ToolState = struct {
        seq: i64,
        title: []u8,
        output: std.ArrayList(u8) = .empty,
    };

    fn deinit(self: *LiveSink) void {
        self.assistant_buf.deinit(self.a);
        self.reasoning_buf.deinit(self.a);
        var it = self.tool_seqs.iterator();
        while (it.next()) |kv| {
            self.a.free(kv.key_ptr.*);
            self.a.free(kv.value_ptr.title);
            kv.value_ptr.output.deinit(self.a);
        }
        self.tool_seqs.deinit(self.a);
    }

    fn onEvent(ctx_ptr: *anyopaque, ev: core.TurnEvent) void {
        const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
        switch (ev.kind) {
            .session_bound => {
                if (ev.id.len > 0) {
                    if (self.outcome.bound_session_id.len > 0) self.a.free(self.outcome.bound_session_id);
                    self.outcome.bound_session_id = self.a.dupe(u8, ev.id) catch &.{};
                }
            },
            .text_delta => {
                if (ev.text.len == 0) return;
                self.outcome.text_bytes += ev.text.len;
                self.assistant_buf.appendSlice(self.a, ev.text) catch return;
                if (self.assistant_seq == 0) {
                    self.finishReasoningIfOpen();
                    self.assistant_seq = self.allocSeq();
                    const s = std.fmt.bufPrint(&self.assistant_id, "{s}-asst-{d}", .{ self.run_id, self.assistant_seq }) catch "asst";
                    self.assistant_id_len = s.len;
                }
                self.upsertEntry(self.assistant_id[0..self.assistant_id_len], self.assistant_seq, "assistant", "", self.assistant_buf.items, "streaming");
            },
            .reasoning_delta => {
                if (ev.text.len == 0) return;
                self.outcome.reasoning_bytes += ev.text.len;
                self.reasoning_buf.appendSlice(self.a, ev.text) catch return;
                if (self.reasoning_seq == 0) {
                    self.reasoning_seq = self.allocSeq();
                    const s = std.fmt.bufPrint(&self.reasoning_id, "{s}-reason-{d}", .{ self.run_id, self.reasoning_seq }) catch "reason";
                    self.reasoning_id_len = s.len;
                }
                self.upsertEntry(self.reasoning_id[0..self.reasoning_id_len], self.reasoning_seq, "reasoning", "Thinking", self.reasoning_buf.items, "streaming");
            },
            .tool_start, .tool_update, .tool_end => {
                self.outcome.tool_events += 1;
                const tid = if (ev.id.len > 0) ev.id else "tool";
                const gop = self.tool_seqs.getOrPut(self.a, tid) catch return;
                if (!gop.found_existing) {
                    const k_dup = self.a.dupe(u8, tid) catch {
                        _ = self.tool_seqs.remove(tid);
                        return;
                    };
                    gop.key_ptr.* = k_dup;
                    gop.value_ptr.* = .{
                        .seq = self.allocSeq(),
                        .title = self.a.dupe(u8, if (ev.title.len > 0) ev.title else "tool") catch &.{},
                    };
                } else if (ev.title.len > 0 and gop.value_ptr.title.len == 0) {
                    gop.value_ptr.title = self.a.dupe(u8, ev.title) catch &.{};
                }
                if (ev.text.len > 0) {
                    gop.value_ptr.output.appendSlice(self.a, ev.text) catch {};
                }
                var eid_buf: [96]u8 = undefined;
                const eid = std.fmt.bufPrint(&eid_buf, "{s}-tool-{d}", .{ self.run_id, gop.value_ptr.seq }) catch "tool";
                const st = if (ev.kind == .tool_end)
                    (if (ev.status.len > 0) ev.status else "completed")
                else
                    "running";
                self.upsertEntry(eid, gop.value_ptr.seq, "tool", gop.value_ptr.title, gop.value_ptr.output.items, st);
            },
            .usage => {
                self.outcome.input_tokens = ev.input_tokens;
                self.outcome.output_tokens = ev.output_tokens;
            },
            .completed => {
                self.finishReasoningIfOpen();
                if (self.assistant_seq != 0) {
                    self.upsertEntry(self.assistant_id[0..self.assistant_id_len], self.assistant_seq, "assistant", "", self.assistant_buf.items, "completed");
                } else if (ev.text.len > 0) {
                    self.outcome.text_bytes += ev.text.len;
                    self.assistant_buf.appendSlice(self.a, ev.text) catch {};
                    self.assistant_seq = self.allocSeq();
                    const s = std.fmt.bufPrint(&self.assistant_id, "{s}-asst-{d}", .{ self.run_id, self.assistant_seq }) catch "asst";
                    self.assistant_id_len = s.len;
                    self.upsertEntry(self.assistant_id[0..self.assistant_id_len], self.assistant_seq, "assistant", "", self.assistant_buf.items, "completed");
                }
                self.outcome.completed = true;
            },
            .failed => {
                self.finishReasoningIfOpen();
                self.outcome.failed = true;
                if (ev.text.len > 0) {
                    if (self.outcome.error_message.len > 0) self.a.free(self.outcome.error_message);
                    self.outcome.error_message = self.a.dupe(u8, ev.text) catch &.{};
                }
            },
            else => {},
        }
    }

    fn finishReasoningIfOpen(self: *LiveSink) void {
        if (self.reasoning_seq != 0) {
            self.upsertEntry(self.reasoning_id[0..self.reasoning_id_len], self.reasoning_seq, "reasoning", "Thinking", self.reasoning_buf.items, "completed");
        }
    }

    fn allocSeq(self: *LiveSink) i64 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.daemon.actor_mu.lockUncancelable(io);
        defer self.daemon.actor_mu.unlock(io);
        if (!self.daemon.isCurrentWriterLocked(self.thread_id, self.run_id, self.epoch)) return 0;
        return self.daemon.store.nextTimelineSeq(self.thread_id);
    }

    fn upsertEntry(self: *LiveSink, eid: []const u8, seq: i64, kind: []const u8, title: []const u8, text: []const u8, status: []const u8) void {
        if (seq <= 0) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.daemon.actor_mu.lockUncancelable(io);
        defer self.daemon.actor_mu.unlock(io);
        if (!self.daemon.isCurrentWriterLocked(self.thread_id, self.run_id, self.epoch)) return;

        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(self.a);
        var f = true;
        rb.beginObject(self.a) catch return;
        rb.fieldString(self.a, &f, "ID", eid) catch return;
        rb.fieldString(self.a, &f, "ThreadID", self.thread_id) catch return;
        rb.fieldString(self.a, &f, "RunID", self.run_id) catch return;
        rb.fieldInt(self.a, &f, "Seq", seq) catch return;
        rb.fieldString(self.a, &f, "Kind", kind) catch return;
        if (title.len > 0) rb.fieldString(self.a, &f, "Title", title) catch return;
        rb.fieldString(self.a, &f, "Text", text) catch return;
        if (status.len > 0) rb.fieldString(self.a, &f, "Status", status) catch return;
        rb.endObject(self.a) catch return;

        self.daemon.store.upsertTimelineEntry(eid, self.thread_id, self.run_id, seq, rb.bytes()) catch return;
        const ev_seq = self.daemon.store.emitEvent("EntryUpdated", self.runtime_id, self.thread_id, self.run_id, 1, seq) catch seq;
        self.daemon.event_cv.broadcast(io);
        self.daemon.broadcastDelta(ev_seq, .{ .timeline = true }, self.thread_id, .entry_upsert, rb.bytes());
    }
};

pub fn writeJsonLine(io: std.Io, file: *std.Io.File, line: []const u8) !void {
    var w = file.writerStreaming(io, &.{});
    try w.interface.writeAll(line);
    try w.interface.writeAll("\n");
}

pub fn jsonIdEquals(val: std.json.Value, want: i64) bool {
    return switch (val) {
        .integer => |i| i == want,
        else => false,
    };
}

pub fn extractJsonErrorAlloc(a: Allocator, obj: std.json.ObjectMap) ?[]u8 {
    const ev = obj.get("error") orelse return null;
    if (ev == .object) {
        if (ev.object.get("message")) |mv| {
            if (mv == .string and mv.string.len > 0) return a.dupe(u8, mv.string) catch null;
        }
    } else if (ev == .string and ev.string.len > 0) {
        return a.dupe(u8, ev.string) catch null;
    }
    return a.dupe(u8, "RPC error") catch null;
}

/// Drive a live Codex `app-server --listen stdio://` turn via native JSON-RPC 2.0 handshake.
fn runCodexLive(
    a: Allocator,
    daemon: *Daemon,
    spec: *const LiveTurnSpec,
    exe: []const u8,
    sink: *LiveSink,
    lock_guard: *thread_lock.TurnLockGuard,
) !void {
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var env = try buildChildEnv(a);
    defer env.deinit();

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.appendSlice(a, &.{ exe, "app-server", "--listen", "stdio://" });
    const full_access = spec.permission_mode.len == 0 or std.mem.eql(u8, spec.permission_mode, "full-access") or std.mem.eql(u8, spec.permission_mode, "auto");
    if (full_access) {
        try argv.appendSlice(a, &.{ "-c", "approval_policy=never", "-c", "sandbox_mode=danger-full-access" });
    }
    var eff_arg: ?[]u8 = null;
    defer if (eff_arg) |e| a.free(e);
    if (spec.effort.len > 0) {
        eff_arg = try std.fmt.allocPrint(a, "model_reasoning_effort={s}", .{spec.effort});
        try argv.appendSlice(a, &.{ "-c", eff_arg.? });
    }
    try argv.appendSlice(a, &.{ "-c", "model_reasoning_summary=detailed" });
    if (std.mem.eql(u8, spec.service_tier, "fast")) {
        try argv.appendSlice(a, &.{ "-c", "features.fast_mode=true", "-c", "service_tier=fast" });
    } else if (std.mem.eql(u8, spec.service_tier, "ultrafast")) {
        try argv.appendSlice(a, &.{ "-c", "features.ultrafast_mode=true", "-c", "service_tier=ultrafast" });
    }

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = if (spec.cwd.len > 0) .{ .path = spec.cwd } else .inherit,
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    if (child.id) |pid| daemon.registerActivePid(spec.run_id, pid);
    defer {
        daemon.unregisterCodexControl(spec.run_id);
        daemon.unregisterActivePid(spec.run_id);
        if (child.stdin) |*in_f| {
            in_f.close(io);
            child.stdin = null;
        }
        child.kill(io);
    }

    var codex_rt = try reg.codex.CodexAdapter.init(a, exe);
    defer codex_rt.deinit();

    var stdin_f = child.stdin orelse return error.MissingStdin;
    var stdout_f = child.stdout orelse return error.MissingStdout;

    // 1. initialize (id=1)
    try writeJsonLine(io, &stdin_f, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"kephal\",\"title\":\"kephal\",\"version\":\"0.2.0-zig\"},\"capabilities\":{\"experimentalApi\":true}}}");

    const State = struct {
        a: Allocator,
        io: std.Io,
        daemon: *Daemon,
        lock_guard: *thread_lock.TurnLockGuard,
        stdin_f: *std.Io.File,
        codex_rt: *reg.codex.CodexAdapter,
        spec: *const LiveTurnSpec,
        sink: *LiveSink,
        full_access: bool,
        phase: enum { wait_init, wait_thread, wait_turn, done } = .wait_init,
        tried_fresh_thread: bool = false,
        bound_thread_id: []u8 = &.{},

        fn sendThreadOpen(st: *@This(), method: []const u8, rpc_id: i64, include_resume_id: bool) void {
            var rb: shared.json_raw.RawBuilder = .{};
            defer rb.deinit(st.a);
            var f = true;
            rb.beginObject(st.a) catch return;
            rb.fieldString(st.a, &f, "jsonrpc", "2.0") catch return;
            rb.fieldInt(st.a, &f, "id", rpc_id) catch return;
            rb.fieldString(st.a, &f, "method", method) catch return;
            rb.fieldKey(st.a, &f, "params") catch return;
            var pf = true;
            rb.beginObject(st.a) catch return;
            if (include_resume_id and st.spec.provider_id.len > 0) {
                rb.fieldString(st.a, &pf, "threadId", st.spec.provider_id) catch return;
            }
            if (st.spec.cwd.len > 0) rb.fieldString(st.a, &pf, "cwd", st.spec.cwd) catch return;
            if (st.spec.model.len > 0) rb.fieldString(st.a, &pf, "model", st.spec.model) catch return;
            if (st.full_access) {
                rb.fieldString(st.a, &pf, "approvalPolicy", "never") catch return;
                rb.fieldString(st.a, &pf, "sandbox", "danger-full-access") catch return;
            }
            rb.endObject(st.a) catch return;
            rb.endObject(st.a) catch return;
            writeJsonLine(st.io, st.stdin_f, rb.bytes()) catch {};
        }

        fn sendTurnStart(st: *@This()) void {
            var rb: shared.json_raw.RawBuilder = .{};
            defer rb.deinit(st.a);
            var f = true;
            rb.beginObject(st.a) catch return;
            rb.fieldString(st.a, &f, "jsonrpc", "2.0") catch return;
            rb.fieldInt(st.a, &f, "id", @as(i64, 3)) catch return;
            rb.fieldString(st.a, &f, "method", "turn/start") catch return;
            rb.fieldKey(st.a, &f, "params") catch return;
            var pf = true;
            rb.beginObject(st.a) catch return;
            rb.fieldString(st.a, &pf, "threadId", st.bound_thread_id) catch return;
            rb.fieldString(st.a, &pf, "clientUserMessageId", st.spec.run_id) catch return;
            if (st.spec.model.len > 0) rb.fieldString(st.a, &pf, "model", st.spec.model) catch return;
            if (st.spec.effort.len > 0) rb.fieldString(st.a, &pf, "effort", st.spec.effort) catch return;
            rb.fieldString(st.a, &pf, "summary", "detailed") catch return;
            if (std.mem.eql(u8, st.spec.service_tier, "fast") or std.mem.eql(u8, st.spec.service_tier, "ultrafast")) {
                rb.fieldString(st.a, &pf, "serviceTier", st.spec.service_tier) catch return;
            }
            rb.fieldKey(st.a, &pf, "input") catch return;
            rb.appendRaw(st.a, "[{\"type\":\"text\",\"text\":") catch return;
            rb.appendQuoted(st.a, st.spec.prompt) catch return;
            rb.appendRaw(st.a, "}]") catch return;
            rb.endObject(st.a) catch return;
            rb.endObject(st.a) catch return;
            writeJsonLine(st.io, st.stdin_f, rb.bytes()) catch {};
        }

        fn onLine(ptr: *anyopaque, line: []const u8) void {
            const st: *@This() = @ptrCast(@alignCast(ptr));
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            if (trimmed.len == 0 or trimmed[0] != '{') return;

            const parsed = std.json.parseFromSlice(std.json.Value, st.a, trimmed, .{}) catch return;
            defer parsed.deinit();
            if (parsed.value != .object) return;
            const obj = parsed.value.object;

            // Server-initiated request (has both method and id) -> auto-approve in full-access/auto mode
            if (obj.get("method")) |mv| {
                if (mv == .string) {
                    if (obj.get("id")) |id_v| {
                        if (std.mem.indexOf(u8, mv.string, "requestApproval") != null) {
                            const id_json = std.json.Stringify.valueAlloc(st.a, id_v, .{}) catch return;
                            defer st.a.free(id_json);
                            const dec = if (st.full_access) "accept" else "decline";
                            const reply = std.fmt.allocPrint(st.a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"decision\":\"{s}\"}}}}", .{ id_json, dec }) catch return;
                            defer st.a.free(reply);
                            writeJsonLine(st.io, st.stdin_f, reply) catch {};
                            return;
                        }
                    }

                    // Capture turn ID from `turn/started` notification so live `turn/steer` & `turn/interrupt` work immediately.
                    if (std.mem.eql(u8, mv.string, "turn/started")) {
                        if (obj.get("params")) |pv| {
                            if (pv == .object) {
                                if (pv.object.get("turn")) |tv| {
                                    if (tv == .object) {
                                        if (tv.object.get("id")) |tid_v| {
                                            if (tid_v == .string and tid_v.string.len > 0) {
                                                st.daemon.updateCodexTurnId(st.spec.run_id, tid_v.string);
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // Fallback: capture final agentMessage text if Codex emitted item/completed without delta
                    if (std.mem.eql(u8, mv.string, "item/completed") and st.sink.assistant_buf.items.len == 0) {
                        if (obj.get("params")) |pv| {
                            if (pv == .object) {
                                if (pv.object.get("item")) |iv| {
                                    if (iv == .object) {
                                        const itype = if (iv.object.get("type")) |tv| (if (tv == .string) tv.string else "") else "";
                                        const itext = if (iv.object.get("text")) |tx| (if (tx == .string) tx.string else "") else "";
                                        if (std.mem.eql(u8, itype, "agentMessage") and itext.len > 0) {
                                            LiveSink.onEvent(st.sink, .{ .kind = .text_delta, .text = itext });
                                        }
                                    }
                                }
                            }
                        }
                    }

                    const turn_sink: core.TurnSink = .{ .ctx = st.sink, .emit_fn = LiveSink.onEvent };
                    st.codex_rt.handleNotificationLine(trimmed, turn_sink) catch {};
                    if (st.sink.outcome.completed or st.sink.outcome.failed) st.phase = .done;
                    return;
                }
            }

            // Response to our JSON-RPC requests
            const id_val = obj.get("id") orelse return;
            if (st.phase == .wait_init and jsonIdEquals(id_val, 1)) {
                if (extractJsonErrorAlloc(st.a, obj)) |emsg| {
                    st.sink.outcome.failed = true;
                    st.sink.outcome.error_message = emsg;
                    st.phase = .done;
                    return;
                }
                writeJsonLine(st.io, st.stdin_f, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}") catch {};
                st.phase = .wait_thread;
                if (st.spec.provider_id.len > 0) {
                    st.sendThreadOpen("thread/resume", 2, true);
                } else {
                    st.tried_fresh_thread = true;
                    st.sendThreadOpen("thread/start", 2, false);
                }
                return;
            }
            if (st.phase == .wait_thread and (jsonIdEquals(id_val, 2) or jsonIdEquals(id_val, 20))) {
                if (extractJsonErrorAlloc(st.a, obj)) |emsg| {
                    if (!st.tried_fresh_thread) {
                        st.a.free(emsg);
                        st.tried_fresh_thread = true;
                        st.sendThreadOpen("thread/start", 20, false);
                        return;
                    }
                    st.sink.outcome.failed = true;
                    st.sink.outcome.error_message = emsg;
                    st.phase = .done;
                    return;
                }
                if (obj.get("result")) |rv| {
                    if (rv == .object) {
                        if (rv.object.get("thread")) |tv| {
                            if (tv == .object) {
                                if (tv.object.get("id")) |tid_v| {
                                    if (tid_v == .string and tid_v.string.len > 0) {
                                        st.bound_thread_id = st.a.dupe(u8, tid_v.string) catch &.{};
                                        LiveSink.onEvent(st.sink, .{ .kind = .session_bound, .id = st.bound_thread_id });
                                    }
                                }
                            }
                        }
                    }
                }
                if (st.bound_thread_id.len == 0) {
                    st.sink.outcome.failed = true;
                    st.sink.outcome.error_message = st.a.dupe(u8, "Codex returned empty thread ID") catch &.{};
                    st.phase = .done;
                    return;
                }
                // Upgrade cross-process session lock BEFORE sending `turn/start` so newly bound rollouts are strictly locked.
                st.lock_guard.upgradeSessionLock("codex", st.bound_thread_id, st.spec.writer_id, st.spec.thread_id, st.spec.run_id, st.spec.epoch) catch {
                    st.sink.outcome.failed = true;
                    st.sink.outcome.error_message = st.a.dupe(u8, "Another writer holds the lock for this Codex session; aborting before turn/start") catch &.{};
                    st.phase = .done;
                    return;
                };
                st.daemon.registerCodexControl(st.spec.run_id, st.spec.thread_id, st.spec.epoch, st.io, st.stdin_f, st.bound_thread_id);
                st.phase = .wait_turn;
                st.sendTurnStart();
                return;
            }
            if (st.phase == .wait_turn and jsonIdEquals(id_val, 3)) {
                if (extractJsonErrorAlloc(st.a, obj)) |emsg| {
                    st.sink.outcome.failed = true;
                    st.sink.outcome.error_message = emsg;
                    st.phase = .done;
                    return;
                }
                if (obj.get("result")) |rv| {
                    if (rv == .object) {
                        if (rv.object.get("turn")) |tv| {
                            if (tv == .object) {
                                if (tv.object.get("id")) |tid_v| {
                                    if (tid_v == .string and tid_v.string.len > 0) {
                                        st.daemon.updateCodexTurnId(st.spec.run_id, tid_v.string);
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    };

    var st: State = .{
        .a = a,
        .io = io,
        .daemon = daemon,
        .lock_guard = lock_guard,
        .stdin_f = &stdin_f,
        .codex_rt = &codex_rt,
        .spec = spec,
        .sink = sink,
        .full_access = full_access,
    };
    defer if (st.bound_thread_id.len > 0) a.free(st.bound_thread_id);

    var scanner: core.NdjsonScanner = .{};
    defer scanner.deinit(a);
    var buf: [8192]u8 = undefined;
    while (st.phase != .done and !daemon.isRunCancelled(spec.run_id)) {
        const n = stdout_f.readStreaming(io, &.{&buf}) catch break;
        if (n == 0) break;
        try scanner.feed(a, buf[0..n], &st, State.onLine);
    }
    daemon.unregisterCodexControl(spec.run_id);
    stdin_f.close(io);
    child.stdin = null;
}

/// Drive a live AGY ACP (`agy acp`) turn via standalone fallback ACP JSON-RPC 2.0 handshake.
fn runAgyLive(a: Allocator, daemon: *Daemon, spec: *const LiveTurnSpec, exe: []const u8, sink: *LiveSink) !void {
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var env = try buildChildEnv(a);
    defer env.deinit();

    var child = try std.process.spawn(io, .{
        .argv = &.{ exe, "acp" },
        .cwd = if (spec.cwd.len > 0) .{ .path = spec.cwd } else .inherit,
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    if (child.id) |pid| daemon.registerActivePid(spec.run_id, pid);
    defer {
        daemon.unregisterCodexControl(spec.run_id);
        daemon.unregisterActivePid(spec.run_id);
        if (child.stdin) |*in_f| {
            in_f.close(io);
            child.stdin = null;
        }
        child.kill(io);
    }

    var acp_rt = try reg.acp.AcpAdapter.init(a, exe);
    defer acp_rt.deinit();

    var stdin_f = child.stdin orelse return error.MissingStdin;
    var stdout_f = child.stdout orelse return error.MissingStdout;

    try writeJsonLine(io, &stdin_f, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{\"fs\":{\"readTextFile\":false,\"writeTextFile\":false},\"terminal\":false},\"clientInfo\":{\"name\":\"kephal\",\"title\":\"Kephal\"}}}");

    const State = struct {
        a: Allocator,
        io: std.Io,
        stdin_f: *std.Io.File,
        acp_rt: *reg.acp.AcpAdapter,
        spec: *const LiveTurnSpec,
        sink: *LiveSink,
        phase: enum { wait_init, wait_session, wait_model, wait_prompt, done } = .wait_init,
        tried_fresh: bool = false,
        session_id: []u8 = &.{},

        fn sendSessionOpen(st: *@This(), method: []const u8, rpc_id: i64, include_sid: bool) void {
            var rb: shared.json_raw.RawBuilder = .{};
            defer rb.deinit(st.a);
            var f = true;
            rb.beginObject(st.a) catch return;
            rb.fieldString(st.a, &f, "jsonrpc", "2.0") catch return;
            rb.fieldInt(st.a, &f, "id", rpc_id) catch return;
            rb.fieldString(st.a, &f, "method", method) catch return;
            rb.fieldKey(st.a, &f, "params") catch return;
            var pf = true;
            rb.beginObject(st.a) catch return;
            if (include_sid and st.spec.provider_id.len > 0) rb.fieldString(st.a, &pf, "sessionId", st.spec.provider_id) catch return;
            rb.fieldString(st.a, &pf, "cwd", if (st.spec.cwd.len > 0) st.spec.cwd else "/tmp") catch return;
            rb.fieldRaw(st.a, &pf, "mcpServers", "[]") catch return;
            rb.endObject(st.a) catch return;
            rb.endObject(st.a) catch return;
            writeJsonLine(st.io, st.stdin_f, rb.bytes()) catch {};
        }

        fn sendPrompt(st: *@This()) void {
            const req = st.acp_rt.buildPromptRequestAlloc(5, st.session_id, st.spec.prompt) catch return;
            defer st.a.free(req);
            st.phase = .wait_prompt;
            writeJsonLine(st.io, st.stdin_f, req) catch {};
        }

        fn onLine(ptr: *anyopaque, line: []const u8) void {
            const st: *@This() = @ptrCast(@alignCast(ptr));
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            if (trimmed.len == 0 or trimmed[0] != '{') return;
            const parsed = std.json.parseFromSlice(std.json.Value, st.a, trimmed, .{}) catch return;
            defer parsed.deinit();
            if (parsed.value != .object) return;
            const obj = parsed.value.object;

            if (obj.get("method")) |mv| {
                if (mv == .string) {
                    if (std.mem.eql(u8, mv.string, "session/request_permission")) {
                        if (obj.get("id")) |id_v| {
                            const id_json = std.json.Stringify.valueAlloc(st.a, id_v, .{}) catch return;
                            defer st.a.free(id_json);
                            var opt_id: []const u8 = "allow_once";
                            if (obj.get("params")) |pv| {
                                if (pv == .object) {
                                    if (pv.object.get("options")) |ov| {
                                        if (ov == .array and ov.array.items.len > 0 and ov.array.items[0] == .object) {
                                            if (ov.array.items[0].object.get("optionId")) |oid| {
                                                if (oid == .string and oid.string.len > 0) opt_id = oid.string;
                                            }
                                        }
                                    }
                                }
                            }
                            const reply = std.fmt.allocPrint(st.a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"outcome\":{{\"outcome\":\"selected\",\"optionId\":\"{s}\"}}}}}}", .{ id_json, opt_id }) catch return;
                            defer st.a.free(reply);
                            writeJsonLine(st.io, st.stdin_f, reply) catch {};
                            return;
                        }
                    }
                    const turn_sink: core.TurnSink = .{ .ctx = st.sink, .emit_fn = LiveSink.onEvent };
                    st.acp_rt.handleAcpLine(trimmed, turn_sink) catch {};
                    return;
                }
            }

            const id_val = obj.get("id") orelse return;
            if (st.phase == .wait_init and jsonIdEquals(id_val, 1)) {
                if (extractJsonErrorAlloc(st.a, obj)) |emsg| {
                    st.sink.outcome.failed = true;
                    st.sink.outcome.error_message = emsg;
                    st.phase = .done;
                    return;
                }
                st.phase = .wait_session;
                if (st.spec.provider_id.len > 0) {
                    st.sendSessionOpen("session/resume", 2, true);
                } else {
                    st.tried_fresh = true;
                    st.sendSessionOpen("session/new", 2, false);
                }
                return;
            }
            if (st.phase == .wait_session and (jsonIdEquals(id_val, 2) or jsonIdEquals(id_val, 20))) {
                if (extractJsonErrorAlloc(st.a, obj)) |emsg| {
                    if (!st.tried_fresh) {
                        st.a.free(emsg);
                        st.tried_fresh = true;
                        st.sendSessionOpen("session/new", 20, false);
                        return;
                    }
                    st.sink.outcome.failed = true;
                    st.sink.outcome.error_message = emsg;
                    st.phase = .done;
                    return;
                }
                if (obj.get("result")) |rv| {
                    if (rv == .object) {
                        if (rv.object.get("sessionId")) |sv| {
                            if (sv == .string and sv.string.len > 0) {
                                st.session_id = st.a.dupe(u8, sv.string) catch &.{};
                            }
                        }
                    }
                }
                if (st.session_id.len == 0 and st.spec.provider_id.len > 0) {
                    st.session_id = st.a.dupe(u8, st.spec.provider_id) catch &.{};
                }
                if (st.session_id.len == 0) {
                    st.sink.outcome.failed = true;
                    st.sink.outcome.error_message = st.a.dupe(u8, "AGY ACP returned empty sessionId") catch &.{};
                    st.phase = .done;
                    return;
                }
                LiveSink.onEvent(st.sink, .{ .kind = .session_bound, .id = st.session_id });
                if (st.spec.model.len > 0) {
                    var rb: shared.json_raw.RawBuilder = .{};
                    defer rb.deinit(st.a);
                    var f = true;
                    rb.beginObject(st.a) catch return;
                    rb.fieldString(st.a, &f, "jsonrpc", "2.0") catch return;
                    rb.fieldInt(st.a, &f, "id", @as(i64, 3)) catch return;
                    rb.fieldString(st.a, &f, "method", "session/set_config_option") catch return;
                    rb.fieldKey(st.a, &f, "params") catch return;
                    var pf = true;
                    rb.beginObject(st.a) catch return;
                    rb.fieldString(st.a, &pf, "sessionId", st.session_id) catch return;
                    rb.fieldString(st.a, &pf, "configId", "model") catch return;
                    rb.fieldString(st.a, &pf, "value", st.spec.model) catch return;
                    rb.endObject(st.a) catch return;
                    rb.endObject(st.a) catch return;
                    st.phase = .wait_model;
                    writeJsonLine(st.io, st.stdin_f, rb.bytes()) catch {};
                } else {
                    st.sendPrompt();
                }
                return;
            }
            if (st.phase == .wait_model and jsonIdEquals(id_val, 3)) {
                st.sendPrompt();
                return;
            }
            if (st.phase == .wait_prompt and jsonIdEquals(id_val, 5)) {
                if (extractJsonErrorAlloc(st.a, obj)) |emsg| {
                    st.sink.outcome.failed = true;
                    st.sink.outcome.error_message = emsg;
                } else {
                    LiveSink.onEvent(st.sink, .{ .kind = .completed });
                }
                st.phase = .done;
            }
        }
    };

    var st: State = .{ .a = a, .io = io, .stdin_f = &stdin_f, .acp_rt = &acp_rt, .spec = spec, .sink = sink };
    defer if (st.session_id.len > 0) a.free(st.session_id);
    var scanner: core.NdjsonScanner = .{};
    defer scanner.deinit(a);
    var buf: [8192]u8 = undefined;
    while (st.phase != .done and !daemon.isRunCancelled(spec.run_id)) {
        const n = stdout_f.readStreaming(io, &.{&buf}) catch break;
        if (n == 0) break;
        try scanner.feed(a, buf[0..n], &st, State.onLine);
    }
    stdin_f.close(io);
    child.stdin = null;
}

/// Drive a live Claude Code (`claude -p --input-format stream-json --output-format stream-json`) turn.
fn runClaudeLive(a: Allocator, daemon: *Daemon, spec: *const LiveTurnSpec, exe: []const u8, sink: *LiveSink) !void {
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var env = try buildChildEnv(a);
    defer env.deinit();

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.appendSlice(a, &.{ exe, "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages" });
    if (spec.permission_mode.len == 0 or std.mem.eql(u8, spec.permission_mode, "full-access")) {
        try argv.appendSlice(a, &.{ "--permission-mode", "bypassPermissions", "--dangerously-skip-permissions" });
    } else if (std.mem.eql(u8, spec.permission_mode, "accept-edits")) {
        try argv.appendSlice(a, &.{ "--permission-mode", "acceptEdits" });
    } else if (std.mem.eql(u8, spec.permission_mode, "plan")) {
        try argv.appendSlice(a, &.{ "--permission-mode", "plan" });
    }
    if (spec.provider_id.len > 0) try argv.appendSlice(a, &.{ "--resume", spec.provider_id });
    if (spec.model.len > 0) try argv.appendSlice(a, &.{ "--model", spec.model });
    if (spec.effort.len > 0) try argv.appendSlice(a, &.{ "--effort", spec.effort });

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = if (spec.cwd.len > 0) .{ .path = spec.cwd } else .inherit,
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    if (child.id) |pid| daemon.registerActivePid(spec.run_id, pid);
    defer {
        daemon.unregisterCodexControl(spec.run_id);
        daemon.unregisterActivePid(spec.run_id);
        if (child.stdin) |*in_f| {
            in_f.close(io);
            child.stdin = null;
        }
        child.kill(io);
    }

    var claude_rt = try reg.claude.ClaudeAdapter.init(a, exe);
    defer claude_rt.deinit();

    if (child.stdin) |*in_f| {
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        try rb.appendRaw(a, "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":");
        try rb.appendQuoted(a, spec.prompt);
        try rb.appendRaw(a, "}}");
        try writeJsonLine(io, in_f, rb.bytes());
        in_f.close(io);
        child.stdin = null;
    }

    const Ctx = struct { rt: *reg.claude.ClaudeAdapter, sink: *LiveSink };
    var cctx: Ctx = .{ .rt = &claude_rt, .sink = sink };
    var scanner: core.NdjsonScanner = .{};
    defer scanner.deinit(a);
    if (child.stdout) |*out_f| {
        var buf: [8192]u8 = undefined;
        while (!sink.outcome.completed and !sink.outcome.failed and !daemon.isRunCancelled(spec.run_id)) {
            const n = out_f.readStreaming(io, &.{&buf}) catch break;
            if (n == 0) break;
            try scanner.feed(a, buf[0..n], &cctx, struct {
                fn onLine(ptr: *anyopaque, line: []const u8) void {
                    const c: *Ctx = @ptrCast(@alignCast(ptr));
                    const ts: core.TurnSink = .{ .ctx = c.sink, .emit_fn = LiveSink.onEvent };
                    c.rt.handleStreamLine(line, ts) catch {};
                }
            }.onLine);
        }
    }
}

/// Drive a live Pi (`pi --mode rpc`) turn.
fn runPiLive(a: Allocator, daemon: *Daemon, spec: *const LiveTurnSpec, exe: []const u8, sink: *LiveSink) !void {
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var env = try buildChildEnv(a);
    defer env.deinit();

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.appendSlice(a, &.{ exe, "--mode", "rpc" });
    if (spec.model.len > 0) try argv.appendSlice(a, &.{ "--model", spec.model });
    if (spec.provider_id.len > 0) try argv.appendSlice(a, &.{ "--session", spec.provider_id });

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = if (spec.cwd.len > 0) .{ .path = spec.cwd } else .inherit,
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    if (child.id) |pid| daemon.registerActivePid(spec.run_id, pid);
    defer {
        daemon.unregisterCodexControl(spec.run_id);
        daemon.unregisterActivePid(spec.run_id);
        if (child.stdin) |*in_f| {
            in_f.close(io);
            child.stdin = null;
        }
        child.kill(io);
    }

    var pi_rt = try reg.pi.PiAdapter.init(a, exe);
    defer pi_rt.deinit();

    if (child.stdin) |*in_f| {
        const cmd = try pi_rt.buildPromptCommandAlloc("p1", spec.prompt);
        defer a.free(cmd);
        try writeJsonLine(io, in_f, cmd);
    }

    const Ctx = struct { rt: *reg.pi.PiAdapter, sink: *LiveSink };
    var pctx: Ctx = .{ .rt = &pi_rt, .sink = sink };
    var scanner: core.NdjsonScanner = .{};
    defer scanner.deinit(a);
    if (child.stdout) |*out_f| {
        var buf: [8192]u8 = undefined;
        while (!sink.outcome.completed and !sink.outcome.failed and !daemon.isRunCancelled(spec.run_id)) {
            const n = out_f.readStreaming(io, &.{&buf}) catch break;
            if (n == 0) break;
            try scanner.feed(a, buf[0..n], &pctx, struct {
                fn onLine(ptr: *anyopaque, line: []const u8) void {
                    const c: *Ctx = @ptrCast(@alignCast(ptr));
                    const ts: core.TurnSink = .{ .ctx = c.sink, .emit_fn = LiveSink.onEvent };
                    c.rt.handleEventLine(line, ts) catch {};
                }
            }.onLine);
        }
    }
    if (child.stdin) |*in_f| {
        in_f.close(io);
        child.stdin = null;
    }
}

/// Spawned on a detached worker thread by `run.send` so the IPC RPC returns immediately.
/// Enforces single-writer ownership via cross-process `TurnLockGuard` + monotonic writer `epoch`,
/// and NEVER releases the thread lease or drains queued runs until AFTER the child process exits.
pub fn runLiveTurnThread(daemon: *Daemon, spec: *LiveTurnSpec) void {
    const a = daemon.allocator;
    defer {
        spec.deinit(a);
        a.destroy(spec);
        _ = daemon.active_runs.fetchSub(1, .acq_rel);
    }

    var sink: LiveSink = .{
        .a = a,
        .daemon = daemon,
        .thread_id = spec.thread_id,
        .run_id = spec.run_id,
        .runtime_id = spec.runtime,
        .epoch = spec.epoch,
    };
    defer {
        sink.outcome.deinit(a);
        sink.deinit();
    }

    const rt = if (spec.runtime.len > 0) spec.runtime else "codex";

    // Acquire cross-process thread + session lock BEFORE spawning any runtime subprocess.
    var lock_guard: ?thread_lock.TurnLockGuard = null;
    {
        var attempts: usize = 0;
        while (attempts < 60) : (attempts += 1) {
            if (daemon.isRunCancelled(spec.run_id) or !daemon.isCurrentWriter(spec.thread_id, spec.run_id, spec.epoch)) {
                sink.outcome.cancelled = true;
                break;
            }
            if (thread_lock.TurnLockGuard.tryAcquire(
                a,
                daemon.data_dir,
                spec.thread_id,
                rt,
                spec.provider_id,
                spec.writer_id,
                spec.run_id,
                spec.epoch,
            )) |g| {
                lock_guard = g;
                break;
            } else |err| {
                if (err != error.LockBusy) {
                    sink.outcome.failed = true;
                    sink.outcome.error_message = std.fmt.allocPrint(a, "Failed to acquire thread lock: {s}", .{@errorName(err)}) catch &.{};
                    break;
                }
                const sleep_io = std.Io.Threaded.global_single_threaded.io();
                std.Io.sleep(sleep_io, .fromMilliseconds(50), .awake) catch {};
            }
        }
        if (lock_guard == null and !sink.outcome.cancelled and !sink.outcome.failed) {
            sink.outcome.failed = true;
            sink.outcome.error_message = a.dupe(u8, "Another writer holds the exclusive lock for this thread or Codex session.") catch &.{};
        }
    }
    defer if (lock_guard) |*g| g.release();

    if (!sink.outcome.cancelled and !sink.outcome.failed) {
        const exe = blk: {
            const io = std.Io.Threaded.global_single_threaded.io();
            daemon.actor_mu.lockUncancelable(io);
            const pcopy = a.dupe(u8, daemon.probe_json) catch "";
            daemon.actor_mu.unlock(io);
            defer if (pcopy.len > 0) a.free(pcopy);
            break :blk resolveRuntimeExeAlloc(a, pcopy, rt) catch a.dupe(u8, rt) catch return;
        };
        defer a.free(exe);

        const run_err: ?anyerror = blk: {
            if (std.mem.eql(u8, rt, "codex")) {
                runCodexLive(a, daemon, spec, exe, &sink, &lock_guard.?) catch |err| break :blk err;
            } else if (std.mem.eql(u8, rt, "agy")) {
                runAgyLive(a, daemon, spec, exe, &sink) catch |err| break :blk err;
            } else if (std.mem.eql(u8, rt, "claude")) {
                runClaudeLive(a, daemon, spec, exe, &sink) catch |err| break :blk err;
            } else if (std.mem.eql(u8, rt, "pi")) {
                runPiLive(a, daemon, spec, exe, &sink) catch |err| break :blk err;
            } else {
                sink.outcome.failed = true;
                sink.outcome.error_message = std.fmt.allocPrint(a, "Runtime '{s}' live runner is not active on this host yet.", .{rt}) catch &.{};
            }
            break :blk null;
        };

        if (daemon.isRunCancelled(spec.run_id)) {
            sink.outcome.cancelled = true;
            sink.outcome.failed = false;
        } else if (run_err) |err| {
            sink.outcome.failed = true;
            if (sink.outcome.error_message.len == 0) {
                sink.outcome.error_message = std.fmt.allocPrint(a, "Failed to run {s} ({s}): {s}", .{ rt, exe, @errorName(err) }) catch &.{};
            }
        } else if (!sink.outcome.completed and !sink.outcome.failed) {
            if (sink.outcome.text_bytes > 0) {
                LiveSink.onEvent(&sink, .{ .kind = .completed });
            } else {
                sink.outcome.failed = true;
                sink.outcome.error_message = std.fmt.allocPrint(a, "{s} exited before returning a response.", .{rt}) catch &.{};
            }
        }
    }

    const final_state = if (sink.outcome.cancelled) "cancelled" else if (sink.outcome.failed) "failed" else "completed";
    if (sink.outcome.failed or sink.outcome.cancelled) {
        const seq = sink.allocSeq();
        var eid_buf: [64]u8 = undefined;
        const eid = std.fmt.bufPrint(&eid_buf, "{s}-result-{d}", .{ spec.run_id, seq }) catch "res";
        const msg = if (sink.outcome.error_message.len > 0)
            sink.outcome.error_message
        else if (sink.outcome.cancelled)
            "Cancelled"
        else
            "Run failed";
        sink.upsertEntry(eid, seq, "result", final_state, msg, final_state);
    }

    // Persist final Run state + bound ProviderID on thread + emit RunFinished (fenced by writer epoch!)
    {
        const io = std.Io.Threaded.global_single_threaded.io();
        daemon.actor_mu.lockUncancelable(io);
        defer daemon.actor_mu.unlock(io);

        if (daemon.isCurrentWriterLocked(spec.thread_id, spec.run_id, spec.epoch)) {
            const finished_at = formatIsoNowAlloc(a) catch a.dupe(u8, "") catch return;
            defer a.free(finished_at);

            var rrb: shared.json_raw.RawBuilder = .{};
            defer rrb.deinit(a);
            var rf = true;
            rrb.beginObject(a) catch return;
            rrb.fieldString(a, &rf, "ID", spec.run_id) catch return;
            rrb.fieldString(a, &rf, "ThreadID", spec.thread_id) catch return;
            rrb.fieldString(a, &rf, "Kind", "agent") catch return;
            rrb.fieldString(a, &rf, "Input", spec.prompt) catch return;
            rrb.fieldString(a, &rf, "ProviderID", if (sink.outcome.bound_session_id.len > 0) sink.outcome.bound_session_id else spec.provider_id) catch return;
            rrb.fieldString(a, &rf, "WriterID", spec.writer_id) catch return;
            rrb.fieldString(a, &rf, "Detail", sink.outcome.error_message) catch return;
            rrb.fieldString(a, &rf, "State", final_state) catch return;
            rrb.fieldInt(a, &rf, "Epoch", @as(i64, @intCast(spec.epoch))) catch return;
            rrb.fieldString(a, &rf, "CreatedAt", spec.created_at) catch return;
            rrb.fieldString(a, &rf, "StartedAt", spec.started_at) catch return;
            rrb.fieldString(a, &rf, "FinishedAt", finished_at) catch return;
            rrb.endObject(a) catch return;

            daemon.store.updateRunJson(spec.run_id, final_state, rrb.bytes()) catch {};
            if (sink.outcome.bound_session_id.len > 0) {
                daemon.updateThreadProviderIdLocked(spec.thread_id, sink.outcome.bound_session_id, finished_at);
            }
            const ev_seq = daemon.store.emitEvent("RunFinished", rt, spec.thread_id, spec.run_id, @as(i64, @intCast(spec.epoch)), null) catch 0;
            daemon.event_cv.broadcast(io);
            daemon.broadcastDelta(ev_seq, .{ .runs = true, .threads = true }, spec.thread_id, .run_upsert, rrb.bytes());
        }
    }

    // Release OS cross-process locks AFTER child has completely exited and DB finalized,
    // THEN release thread lease and start the next queued run (if any).
    if (lock_guard) |*g| g.release();
    lock_guard = null;
    daemon.finishThreadLeaseAndDrain(spec.thread_id, spec.run_id, spec.epoch);
}

/// Legacy single-command subprocess turn helper (retained for unit tests).
pub fn executeSubprocessTurn(
    a: Allocator,
    daemon: *Daemon,
    runtimes: *reg.RuntimeRegistry,
    runtime_id: []const u8,
    argv: []const []const u8,
    cwd: []const u8,
    stdin_payload: []const u8,
    thread_id: []const u8,
    run_id: []const u8,
) !ExecutionOutcome {
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    errdefer child.kill(io);

    if (child.stdin) |*in_file| {
        if (stdin_payload.len > 0) {
            try writeJsonLine(io, in_file, stdin_payload);
        }
        in_file.close(io);
        child.stdin = null;
    }

    var sink: LiveSink = .{
        .a = a,
        .daemon = daemon,
        .thread_id = thread_id,
        .run_id = run_id,
        .runtime_id = runtime_id,
    };
    defer sink.deinit();

    const LineCtx = struct {
        runtimes: *reg.RuntimeRegistry,
        runtime_id: []const u8,
        dim_state: reg.dim.BlockStreamState = .{},
        sink: *LiveSink,

        fn onLine(ptr: *anyopaque, line: []const u8) void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            const ts: core.TurnSink = .{ .ctx = c.sink, .emit_fn = LiveSink.onEvent };
            if (std.mem.eql(u8, c.runtime_id, "codex")) {
                c.runtimes.codex_rt.handleNotificationLine(line, ts) catch {};
            } else if (std.mem.eql(u8, c.runtime_id, "claude")) {
                c.runtimes.claude_rt.handleStreamLine(line, ts) catch {};
            } else if (std.mem.eql(u8, c.runtime_id, "pi")) {
                c.runtimes.pi_rt.handleEventLine(line, ts) catch {};
            } else if (std.mem.eql(u8, c.runtime_id, "dim")) {
                c.runtimes.dim_rt.handleWireNotification(line, &c.dim_state, ts) catch {};
            } else if (std.mem.eql(u8, c.runtime_id, "agy")) {
                c.runtimes.acp_rt.handleAcpLine(line, ts) catch {};
            }
        }
    };

    var lctx: LineCtx = .{ .runtimes = runtimes, .runtime_id = runtime_id, .sink = &sink };
    var scanner: core.NdjsonScanner = .{};
    defer scanner.deinit(a);
    if (child.stdout) |*out_file| {
        var buf: [8192]u8 = undefined;
        while (true) {
            const n = out_file.readStreaming(io, &.{&buf}) catch break;
            if (n == 0) break;
            try scanner.feed(a, buf[0..n], &lctx, LineCtx.onLine);
        }
    }
    _ = child.wait(io) catch {};
    const out = sink.outcome;
    sink.outcome = .{};
    return out;
}

test "Live subprocess turn execution streams native Codex events straight into SQLite timeline" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();
    var rts = try reg.RuntimeRegistry.init(a);
    defer rts.deinit();

    const p = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/exec-test\",\"Name\":\"Exec\"}", false);
    defer p.deinit(a);
    const parsed_p = try shared.protocol.parse(shared.protocol.Project, a, p.body);
    defer parsed_p.deinit();

    const tc_params = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"Live\",\"Runtime\":\"codex\"}}", .{parsed_p.value.ID});
    defer a.free(tc_params);
    const t = try d.dispatchRpc("thread.create", "", tc_params, false);
    defer t.deinit(a);
    const parsed_t = try shared.protocol.parse(shared.protocol.Thread, a, t.body);
    defer parsed_t.deinit();

    const events =
        \\{"method":"item/reasoning/summaryTextDelta","params":{"itemId":"1","delta":"checking"}}
        \\{"method":"item/agentMessage/delta","params":{"itemId":"2","delta":"Zig executor works!"}}
        \\{"method":"turn/completed","params":{"turn":{"status":"completed"}}}
        \\
    ;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "events.jsonl", .data = events });
    const cwd = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(cwd);
    const argv: []const []const u8 = if (builtin.os.tag == .windows) &.{ "cmd.exe", "/d", "/c", "type events.jsonl" } else &.{ "/bin/cat", "events.jsonl" };
    var outcome = try executeSubprocessTurn(a, d, &rts, "codex", argv, cwd, "", parsed_t.value.ID, "run-live-1");
    defer outcome.deinit(a);
    try std.testing.expect(outcome.completed);
    try std.testing.expectEqual(@as(usize, 19), outcome.text_bytes);
    try std.testing.expectEqual(@as(usize, 8), outcome.reasoning_bytes);

    const tl = try d.store.queryThreadTimelineRaw(parsed_t.value.ID, 0, 10);
    defer a.free(tl);
    try std.testing.expect(std.mem.indexOf(u8, tl, "Zig executor works!") != null);
}
