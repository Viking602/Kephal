//! Live Subprocess Turn Executor connecting all 5 independent Runtime protocols
//! (`codex`, `claude`, `pi`, `dim`, plus standalone fallback `acp` for `agy`) to Core Actor:
//! spawns real CLI child processes with full bidirectional JSON-RPC/stream handshakes,
//! streams deltas in-place into SQLite timeline with full chronological multi-segment fidelity,
//! forwards image/file attachments, captures stderr diagnostics, persists bound ProviderIDs,
//! and broadcasts events.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const build_info = @import("../build_info.zig");
const reg = @import("registry.zig");
const discover = @import("discover.zig");
const auth_probe = @import("auth.zig");
const warm_pool = @import("warm_pool.zig");
const thread_lock = @import("thread_lock.zig");
const dim_live = @import("dim_live.zig");
const dim_steer = @import("dim_steer.zig");
pub const session_handoff = @import("handoff.zig");
const providers = @import("../providers/providers.zig");
const cua = @import("../cua/cua.zig");
const core = reg.core;
const opencode = reg.opencode;
const Daemon = @import("../core/actor.zig").Daemon;
const agent_sandbox = @import("../sandbox/agent.zig");
const Allocator = std.mem.Allocator;

const max_inline_image_bytes: usize = 15 << 20;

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
    role: []u8 = &.{},
    provider_id: []u8,
    cwd: []u8,
    prompt: []u8,
    /// Never look up references found in a generated workspace prefix.
    user_offset: usize = 0,
    attachments: []core.OwnedAttachment = &.{},
    created_at: []u8,
    started_at: []u8,
    /// The thread is a branch made by thread.fork (it has ForkedFrom).
    branch: bool = false,
    /// Planned handoff mode/watermark resolved before executing the turn.
    handoff_plan: session_handoff.Plan = .{},
    /// Pre-handoff user prompt slice preserved for Codex `thread/inject_items` and resume-failure upgrade.
    raw_prompt: []const u8 = "",
    /// OS sandbox of the agent CLI for this turn (set by runLiveTurnThread, not owned).
    sandbox: ?*agent_sandbox.Sandbox = null,

    pub fn deinit(self: *LiveTurnSpec, a: Allocator) void {
        a.free(self.thread_id);
        a.free(self.run_id);
        a.free(self.writer_id);
        a.free(self.runtime);
        a.free(self.model);
        a.free(self.effort);
        a.free(self.permission_mode);
        a.free(self.service_tier);
        if (self.role.len > 0) a.free(self.role);
        a.free(self.provider_id);
        a.free(self.cwd);
        a.free(self.prompt);
        for (self.attachments) |*att| att.deinit(a);
        if (self.attachments.len > 0) a.free(self.attachments);
        a.free(self.created_at);
        a.free(self.started_at);
    }
};

pub fn formatIsoNowAlloc(a: Allocator) ![]u8 {
    var buf: [32]u8 = undefined;
    const s = formatIsoNowBuf(&buf);
    return a.dupe(u8, s);
}

pub fn formatIsoNowBuf(buf: *[32]u8) []const u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const secs_i64 = std.Io.Clock.real.now(io).toSeconds();
    const secs: u64 = if (secs_i64 > 0) @intCast(secs_i64) else 0;
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const ed = es.getEpochDay();
    const yd = ed.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    }) catch "1970-01-01T00:00:00Z";
}

/// Resolve an agent CLI executable path from probe_cache.json, common user/homebrew paths, or PATH.
/// Uses an in-memory cache keyed by `(runtime_id, hash(probe_json))` to avoid re-parsing `probe_json`
/// and running filesystem probes on every turn.
pub fn resolveRuntimeExeAlloc(a: Allocator, data_dir: []const u8, probe_json: []const u8, runtime_id: []const u8) ![]u8 {
    if (warm_pool.getCachedExeAlloc(a, probe_json, runtime_id)) |cached| return cached;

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
                                    warm_pool.putCachedExe(probe_json, runtime_id, pv.string);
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
        if (try discover.findRuntimeExecutableAlloc(a, data_dir, spec)) |path| return path;
    }
    return a.dupe(u8, if (std.mem.eql(u8, runtime_id, "dim")) "dimcode" else runtime_id);
}

pub const buildChildEnv = discover.childEnvAlloc;

/// Asynchronous bounded stderr drainer so child processes never block on a full stderr pipe
/// and fatal CLI startup/runtime errors are always captured for user diagnostics.
const StderrCapture = struct {
    a: Allocator,
    io: std.Io,
    file: std.Io.File,
    buf: std.ArrayList(u8) = .empty,
    thread: ?std.Thread = null,

    const max_bytes: usize = 16 << 10;

    fn start(self: *StderrCapture) void {
        self.thread = std.Thread.spawn(.{}, drainLoop, .{self}) catch null;
    }

    fn drainLoop(self: *StderrCapture) void {
        var tmp: [2048]u8 = undefined;
        while (true) {
            const n = self.file.readStreaming(self.io, &.{&tmp}) catch break;
            if (n == 0) break;
            if (self.buf.items.len < max_bytes) {
                const take = @min(n, max_bytes - self.buf.items.len);
                self.buf.appendSlice(self.a, tmp[0..take]) catch {};
            }
        }
    }

    fn finish(self: *StderrCapture) void {
        if (self.thread) |th| {
            th.join();
            self.thread = null;
        }
        self.file.close(self.io);
    }

    fn deinit(self: *StderrCapture) void {
        self.buf.deinit(self.a);
    }

    fn trimmedSummary(self: *StderrCapture) []const u8 {
        if (@import("command_output.zig").decodeIfNeeded(self.a, self.buf.items) catch null) |utf8| {
            self.buf.deinit(self.a);
            self.buf = .fromOwnedSlice(utf8);
        }
        const raw = std.mem.trim(u8, self.buf.items, " \t\r\n");
        if (raw.len <= 600) return raw;
        var end: usize = 600;
        while (end > 0 and raw[end] & 0xc0 == 0x80) end -= 1;
        return std.mem.trim(u8, raw[0..end], " \t\r\n");
    }
};

test "stderr summaries do not split a Chinese character at the byte limit" {
    var cap: StderrCapture = .{ .a = std.testing.allocator, .io = std.testing.io, .file = undefined };
    defer cap.deinit();
    const prefix: [599]u8 = @splat('a');
    try cap.buf.appendSlice(cap.a, prefix ++ "中文");
    try std.testing.expectEqualStrings(&prefix, cap.trimmedSummary());
}

const LiveSink = struct {
    a: Allocator,
    daemon: *Daemon,
    thread_id: []const u8,
    run_id: []const u8,
    runtime_id: []const u8,
    model: []const u8 = "",
    epoch: u64 = 0,
    turn_start_ms: i64 = 0,
    outcome: ExecutionOutcome = .{},
    assistant_seq: i64 = 0,
    assistant_id: [64]u8 = undefined,
    assistant_id_len: usize = 0,
    assistant_item_id: []u8 = &.{},
    assistant_started_at: [32]u8 = undefined,
    assistant_started_len: usize = 0,
    assistant_buf: std.ArrayList(u8) = .empty,
    reasoning_seq: i64 = 0,
    reasoning_id: [64]u8 = undefined,
    reasoning_id_len: usize = 0,
    reasoning_item_id: []u8 = &.{},
    reasoning_started_at: [32]u8 = undefined,
    reasoning_started_len: usize = 0,
    reasoning_buf: std.ArrayList(u8) = .empty,
    usage_seq: i64 = 0,
    usage_id: [64]u8 = undefined,
    usage_id_len: usize = 0,
    usage_input: i64 = 0,
    usage_output: i64 = 0,
    usage_cache_read: i64 = 0,
    usage_cache_write: i64 = 0,
    usage_total: i64 = 0,
    usage_cache_known: bool = false,
    usage_context_tokens: i64 = 0,
    usage_context_window: i64 = 0,
    usage_duration_ms: i64 = 0,
    usage_tok_per_sec: f64 = 0,
    stream_active_ms: i64 = 0,
    stream_span_start_ms: i64 = 0,
    stream_span_last_ms: i64 = 0,
    usage_service_tier: [32]u8 = undefined,
    usage_service_tier_len: usize = 0,
    usage_json: []u8 = &.{},
    usage_has_data: bool = false,
    tool_seqs: std.StringHashMapUnmanaged(ToolState) = .empty,
    plan_seqs: std.StringHashMapUnmanaged(PlanState) = .empty,
    /// Set atomically by `tryDeliverSteer` so post-steer output closes any open
    /// pre-steer assistant/reasoning bubble and opens a fresh block strictly below
    /// the steering bubble in chronological order.
    pending_steer_split: std.atomic.Value(bool) = .init(false),
    /// Coalesce rapid in-flight token/tool-output SQLite writes to ~22 Hz (45 ms)
    /// while flushing the first delta and every block/tool completion immediately.
    /// Eliminates O(N^2) per-token WAL write amplification and page fragmentation.
    last_assistant_persist_ms: i64 = 0,
    last_reasoning_persist_ms: i64 = 0,
    assistant_dirty: bool = false,
    reasoning_dirty: bool = false,

    const stream_persist_interval_ms: i64 = 45;
    const tool_persist_interval_ms: i64 = 60;

    const ToolState = struct {
        seq: i64,
        title: []u8,
        output: std.ArrayList(u8) = .empty,
        started_at: [32]u8 = undefined,
        started_len: usize = 0,
        exit_code: ?i32 = null,
        done: bool = false,
        last_persist_ms: i64 = 0,
        dirty: bool = false,
    };

    const PlanState = struct {
        seq: i64,
        text: std.ArrayList(u8) = .empty,
        started_at: [32]u8 = undefined,
        started_len: usize = 0,
    };

    fn deinit(self: *LiveSink) void {
        self.flushDirtyStreaming();
        self.assistant_buf.deinit(self.a);
        self.reasoning_buf.deinit(self.a);
        if (self.assistant_item_id.len > 0) self.a.free(self.assistant_item_id);
        if (self.reasoning_item_id.len > 0) self.a.free(self.reasoning_item_id);
        if (self.usage_json.len > 0) self.a.free(self.usage_json);
        var it = self.tool_seqs.iterator();
        while (it.next()) |kv| {
            self.a.free(kv.key_ptr.*);
            self.a.free(kv.value_ptr.title);
            kv.value_ptr.output.deinit(self.a);
        }
        self.tool_seqs.deinit(self.a);
        var pit = self.plan_seqs.iterator();
        while (pit.next()) |kv| {
            self.a.free(kv.key_ptr.*);
            kv.value_ptr.text.deinit(self.a);
        }
        self.plan_seqs.deinit(self.a);
    }

    fn setItemId(self: *LiveSink, slot: *[]u8, id: []const u8) void {
        if (slot.*.len > 0) self.a.free(slot.*);
        slot.* = if (id.len > 0) (self.a.dupe(u8, id) catch &.{}) else &.{};
    }

    fn onEvent(ctx_ptr: *anyopaque, ev: core.TurnEvent) void {
        const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
        switch (ev.kind) {
            .text_delta, .reasoning_delta, .tool_start, .plan_update => {
                if (self.pending_steer_split.swap(false, .acq_rel)) {
                    self.finishReasoningIfOpen();
                    self.finishAssistantIfOpen();
                }
            },
            else => {},
        }
        switch (ev.kind) {
            .session_bound => {
                if (ev.id.len > 0) {
                    if (self.outcome.bound_session_id.len > 0) self.a.free(self.outcome.bound_session_id);
                    self.outcome.bound_session_id = self.a.dupe(u8, ev.id) catch &.{};
                }
            },
            .stream_activity => {
                self.noteStreamDelta();
            },
            .stream_pause => {
                self.closeStreamSpan();
                self.flushDirtyStreaming();
            },
            .text_delta => {
                if (ev.text.len == 0) return;
                self.finishReasoningIfOpen();
                if (self.assistant_seq != 0 and ev.id.len > 0 and self.assistant_item_id.len > 0 and !std.mem.eql(u8, ev.id, self.assistant_item_id)) {
                    self.finishAssistantIfOpen();
                }
                self.noteStreamDelta();
                self.outcome.text_bytes += ev.text.len;
                const newly_started = self.assistant_seq == 0;
                if (newly_started) {
                    self.assistant_buf.clearRetainingCapacity();
                    self.assistant_seq = self.allocSeq();
                    const s = std.fmt.bufPrint(&self.assistant_id, "{s}-asst-{d}", .{ self.run_id, self.assistant_seq }) catch "asst";
                    self.assistant_id_len = s.len;
                    const ts = formatIsoNowBuf(&self.assistant_started_at);
                    self.assistant_started_len = ts.len;
                    self.setItemId(&self.assistant_item_id, ev.id);
                } else if (self.assistant_item_id.len == 0 and ev.id.len > 0) {
                    self.setItemId(&self.assistant_item_id, ev.id);
                }
                self.assistant_buf.appendSlice(self.a, ev.text) catch return;
                const now_ms = std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
                if (newly_started or now_ms - self.last_assistant_persist_ms >= stream_persist_interval_ms) {
                    self.assistant_dirty = false;
                    self.last_assistant_persist_ms = now_ms;
                    self.upsertEntry(
                        self.assistant_id[0..self.assistant_id_len],
                        self.assistant_seq,
                        "assistant",
                        "",
                        self.assistant_buf.items,
                        "inProgress",
                        self.assistant_started_at[0..self.assistant_started_len],
                        "",
                        null,
                    );
                } else {
                    self.assistant_dirty = true;
                }
            },
            .text_end => {
                if (self.stream_span_start_ms > 0) self.noteStreamDelta();
                self.finishReasoningIfOpen();
                if (self.assistant_seq != 0) {
                    if (self.assistant_buf.items.len == 0 and ev.text.len > 0) {
                        self.outcome.text_bytes += ev.text.len;
                        self.assistant_buf.appendSlice(self.a, ev.text) catch {};
                    }
                    self.finishAssistantIfOpen();
                } else {
                    self.closeStreamSpan();
                    if (ev.text.len > 0) {
                        self.outcome.text_bytes += ev.text.len;
                        const seq = self.allocSeq();
                        var eid_buf: [64]u8 = undefined;
                        const eid = std.fmt.bufPrint(&eid_buf, "{s}-asst-{d}", .{ self.run_id, seq }) catch "asst";
                        var ts_buf: [32]u8 = undefined;
                        const ts = formatIsoNowBuf(&ts_buf);
                        self.upsertEntry(eid, seq, "assistant", "", ev.text, "completed", ts, ts, null);
                    }
                }
            },
            .reasoning_delta => {
                if (ev.text.len == 0) return;
                self.finishAssistantIfOpen();
                if (self.reasoning_seq != 0 and ev.id.len > 0 and self.reasoning_item_id.len > 0 and !std.mem.eql(u8, ev.id, self.reasoning_item_id)) {
                    self.finishReasoningIfOpen();
                }
                self.noteStreamDelta();
                self.outcome.reasoning_bytes += ev.text.len;
                const newly_started = self.reasoning_seq == 0;
                if (newly_started) {
                    self.reasoning_buf.clearRetainingCapacity();
                    self.reasoning_seq = self.allocSeq();
                    const s = std.fmt.bufPrint(&self.reasoning_id, "{s}-reason-{d}", .{ self.run_id, self.reasoning_seq }) catch "reason";
                    self.reasoning_id_len = s.len;
                    const ts = formatIsoNowBuf(&self.reasoning_started_at);
                    self.reasoning_started_len = ts.len;
                    self.setItemId(&self.reasoning_item_id, ev.id);
                } else if (self.reasoning_item_id.len == 0 and ev.id.len > 0) {
                    self.setItemId(&self.reasoning_item_id, ev.id);
                }
                self.reasoning_buf.appendSlice(self.a, ev.text) catch return;
                const now_ms = std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
                if (newly_started or now_ms - self.last_reasoning_persist_ms >= stream_persist_interval_ms) {
                    self.reasoning_dirty = false;
                    self.last_reasoning_persist_ms = now_ms;
                    self.upsertEntry(
                        self.reasoning_id[0..self.reasoning_id_len],
                        self.reasoning_seq,
                        "reasoning",
                        "Thinking",
                        self.reasoning_buf.items,
                        "inProgress",
                        self.reasoning_started_at[0..self.reasoning_started_len],
                        "",
                        null,
                    );
                } else {
                    self.reasoning_dirty = true;
                }
            },
            .reasoning_end => {
                if (self.stream_span_start_ms > 0) self.noteStreamDelta();
                if (self.reasoning_seq != 0) {
                    if (self.reasoning_buf.items.len == 0 and ev.text.len > 0) {
                        self.outcome.reasoning_bytes += ev.text.len;
                        self.reasoning_buf.appendSlice(self.a, ev.text) catch {};
                    }
                    self.finishReasoningIfOpen();
                } else {
                    self.closeStreamSpan();
                    if (ev.text.len > 0) {
                        self.outcome.reasoning_bytes += ev.text.len;
                        const seq = self.allocSeq();
                        var eid_buf: [64]u8 = undefined;
                        const eid = std.fmt.bufPrint(&eid_buf, "{s}-reason-{d}", .{ self.run_id, seq }) catch "reason";
                        var ts_buf: [32]u8 = undefined;
                        const ts = formatIsoNowBuf(&ts_buf);
                        self.upsertEntry(eid, seq, "reasoning", "Thinking", ev.text, "completed", ts, ts, null);
                    }
                }
            },
            .tool_start, .tool_update, .tool_end => {
                self.outcome.tool_events += 1;
                const tid = if (ev.id.len > 0) ev.id else "tool";
                const gop = self.tool_seqs.getOrPut(self.a, tid) catch return;
                if (!gop.found_existing) {
                    // Close open text/reasoning blocks BEFORE allocating the tool seq so
                    // timeline order strictly stays `[asst 1] -> [tool] -> [asst 2]`.
                    self.finishAssistantIfOpen();
                    self.finishReasoningIfOpen();
                    const k_dup = self.a.dupe(u8, tid) catch {
                        _ = self.tool_seqs.remove(tid);
                        return;
                    };
                    gop.key_ptr.* = k_dup;
                    var ts_state: ToolState = .{
                        .seq = self.allocSeq(),
                        .title = self.a.dupe(u8, if (ev.title.len > 0) ev.title else "tool") catch &.{},
                    };
                    const ts = formatIsoNowBuf(&ts_state.started_at);
                    ts_state.started_len = ts.len;
                    gop.value_ptr.* = ts_state;
                } else if (ev.title.len > 0 and !std.mem.eql(u8, gop.value_ptr.title, ev.title)) {
                    const next_title = self.a.dupe(u8, ev.title) catch gop.value_ptr.title;
                    if (next_title.ptr != gop.value_ptr.title.ptr) {
                        self.a.free(gop.value_ptr.title);
                        gop.value_ptr.title = next_title;
                    }
                }
                if (ev.text.len > 0) {
                    if (ev.replace) {
                        gop.value_ptr.output.clearRetainingCapacity();
                    }
                    gop.value_ptr.output.appendSlice(self.a, ev.text) catch {};
                }
                if (ev.exit_code) |ec| gop.value_ptr.exit_code = ec;
                const is_done = ev.kind == .tool_end;
                if (is_done) gop.value_ptr.done = true;

                const now_ms = std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
                const must_persist = !gop.found_existing or ev.kind == .tool_start or is_done or
                    (now_ms - gop.value_ptr.last_persist_ms >= tool_persist_interval_ms);
                if (!must_persist) {
                    gop.value_ptr.dirty = true;
                    return;
                }
                gop.value_ptr.dirty = false;
                gop.value_ptr.last_persist_ms = now_ms;

                var eid_buf: [96]u8 = undefined;
                const eid = std.fmt.bufPrint(&eid_buf, "{s}-tool-{d}", .{ self.run_id, gop.value_ptr.seq }) catch "tool";
                const st: []const u8 = if (is_done) blk: {
                    if (ev.status.len == 0 or std.ascii.eqlIgnoreCase(ev.status, "running") or std.ascii.eqlIgnoreCase(ev.status, "inProgress")) {
                        break :blk if (gop.value_ptr.exit_code != null and gop.value_ptr.exit_code.? != 0) "failed" else "completed";
                    }
                    break :blk ev.status;
                } else "inProgress";
                var end_buf: [32]u8 = undefined;
                const ended = if (is_done) formatIsoNowBuf(&end_buf) else "";
                // A diagnostic can span multiple deltas. Repair the assembled
                // shell output once, before persisting and broadcasting it.
                const output = gop.value_ptr.output.items;
                const title = gop.value_ptr.title;
                const repaired = if (is_done and (std.mem.startsWith(u8, title, "Shell · ") or std.mem.eql(u8, title, "Shell")))
                    shared.shell_output.repairAlloc(self.a, output) catch null
                else
                    null;
                defer if (repaired) |text| self.a.free(text);
                self.upsertEntry(
                    eid,
                    gop.value_ptr.seq,
                    "tool",
                    gop.value_ptr.title,
                    repaired orelse output,
                    st,
                    gop.value_ptr.started_at[0..gop.value_ptr.started_len],
                    ended,
                    gop.value_ptr.exit_code,
                );
            },
            // A plan card, or a titled status card (Kind "event", e.g. compaction).
            .plan_update, .event => {
                const is_event = ev.kind == .event;
                const pid = if (ev.id.len > 0) ev.id else "turn-plan";
                const gop = self.plan_seqs.getOrPut(self.a, pid) catch return;
                if (!gop.found_existing) {
                    const k_dup = self.a.dupe(u8, pid) catch {
                        _ = self.plan_seqs.remove(pid);
                        return;
                    };
                    gop.key_ptr.* = k_dup;
                    var ps: PlanState = .{ .seq = self.allocSeq() };
                    const ts = formatIsoNowBuf(&ps.started_at);
                    ps.started_len = ts.len;
                    gop.value_ptr.* = ps;
                }
                if (ev.text.len > 0) {
                    if (ev.replace) gop.value_ptr.text.clearRetainingCapacity();
                    gop.value_ptr.text.appendSlice(self.a, ev.text) catch {};
                }
                var eid_buf: [96]u8 = undefined;
                const eid = std.fmt.bufPrint(&eid_buf, "{s}-{s}-{d}", .{ self.run_id, if (is_event) "event" else "plan", gop.value_ptr.seq }) catch "plan";
                const st = if (ev.status.len > 0) ev.status else "inProgress";
                var end_buf: [32]u8 = undefined;
                const done = if (is_event) !std.mem.eql(u8, st, "inProgress") else std.mem.eql(u8, st, "completed");
                const ended = if (done) formatIsoNowBuf(&end_buf) else "";
                self.upsertEntry(
                    eid,
                    gop.value_ptr.seq,
                    if (is_event) "event" else "plan",
                    if (ev.title.len > 0) ev.title else if (is_event) "event" else "Plan",
                    gop.value_ptr.text.items,
                    st,
                    gop.value_ptr.started_at[0..gop.value_ptr.started_len],
                    ended,
                    null,
                );
            },
            .usage => {
                // Merge partial usage updates (e.g., mid-turn `usage_update` carrying context_tokens/context_window
                // followed by final `session/prompt` result.usage carrying input/output/cache totals) so neither
                // overwrites the other, and emit canonical snake_case JSON matching telemetry.zig.
                const has_spend = ev.input_tokens > 0 or ev.output_tokens > 0 or ev.cache_read_tokens > 0 or ev.cache_write_tokens > 0 or ev.total_tokens > 0;
                if (has_spend) {
                    self.usage_input = ev.input_tokens;
                    self.usage_output = ev.output_tokens;
                    self.usage_cache_read = ev.cache_read_tokens;
                    self.usage_cache_write = ev.cache_write_tokens;
                    const sum = ev.input_tokens +| ev.cache_read_tokens +| ev.cache_write_tokens +| ev.output_tokens;
                    self.usage_total = if (ev.total_tokens > 0) @max(ev.total_tokens, sum) else sum;
                    self.outcome.input_tokens = self.usage_input;
                    self.outcome.output_tokens = self.usage_output;
                }
                if (ev.cache_known or ev.cache_read_tokens > 0 or ev.cache_write_tokens > 0) {
                    self.usage_cache_known = true;
                }
                if (ev.context_tokens > 0) {
                    self.usage_context_tokens = ev.context_tokens;
                }
                if (ev.context_window > 0) {
                    self.usage_context_window = ev.context_window;
                }
                if (ev.service_tier.len > 0) {
                    const n = @min(ev.service_tier.len, self.usage_service_tier.len);
                    @memcpy(self.usage_service_tier[0..n], ev.service_tier[0..n]);
                    self.usage_service_tier_len = n;
                }

                // Codex reports all output generated this turn, including tool arguments
                // and reasoning that never arrived as visible text deltas.
                const turn_usage = std.mem.eql(u8, self.runtime_id, "codex");
                const stream_ms = if (turn_usage) 0 else self.streamingDurationMs();
                if (self.turn_start_ms > 0) {
                    const now_ms = std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
                    if (now_ms > self.turn_start_ms) {
                        self.usage_duration_ms = now_ms - self.turn_start_ms;
                    }
                }
                const scope: shared.token_rate.Scope = if (turn_usage) .turn else .provider;
                self.usage_tok_per_sec = scope.rate(self.usage_output, self.usage_duration_ms, stream_ms, 0);

                if (self.usage_total > 0 or self.usage_output > 0 or self.usage_context_tokens > 0 or self.usage_context_window > 0) {
                    self.usage_has_data = true;
                    if (self.usage_seq == 0) {
                        self.usage_seq = self.allocSeq();
                        const s = std.fmt.bufPrint(&self.usage_id, "{s}-usage", .{self.run_id}) catch "usage";
                        self.usage_id_len = s.len;
                    }
                    var ub: shared.json_raw.RawBuilder = .{};
                    defer ub.deinit(self.a);
                    var uf = true;
                    ub.beginObject(self.a) catch return;
                    if (turn_usage) ub.fieldString(self.a, &uf, "usage_scope", "turn") catch return;
                    ub.fieldInt(self.a, &uf, "total_tokens", self.usage_total) catch return;
                    ub.fieldInt(self.a, &uf, "input_tokens", self.usage_input) catch return;
                    ub.fieldInt(self.a, &uf, "output_tokens", self.usage_output) catch return;
                    ub.fieldInt(self.a, &uf, "cache_read_tokens", self.usage_cache_read) catch return;
                    ub.fieldInt(self.a, &uf, "cache_write_tokens", self.usage_cache_write) catch return;
                    ub.fieldBool(self.a, &uf, "cache_known", self.usage_cache_known) catch return;
                    if (self.usage_context_tokens > 0) ub.fieldInt(self.a, &uf, "context_tokens", self.usage_context_tokens) catch return;
                    if (self.usage_context_window > 0) ub.fieldInt(self.a, &uf, "context_window", self.usage_context_window) catch return;
                    if (self.usage_duration_ms > 0) ub.fieldInt(self.a, &uf, "duration_ms", self.usage_duration_ms) catch return;
                    if (stream_ms > 0) ub.fieldInt(self.a, &uf, "stream_duration_ms", stream_ms) catch return;
                    if (self.usage_tok_per_sec > 0.0) {
                        var tps_buf: [32]u8 = undefined;
                        if (std.fmt.bufPrint(&tps_buf, "{d:.1}", .{self.usage_tok_per_sec})) |tps_s| {
                            ub.fieldRaw(self.a, &uf, "tok_per_sec", tps_s) catch return;
                        } else |_| {}
                    }
                    if (self.usage_service_tier_len > 0) {
                        ub.fieldString(self.a, &uf, "service_tier", self.usage_service_tier[0..self.usage_service_tier_len]) catch return;
                    }
                    ub.endObject(self.a) catch return;
                    if (self.a.dupe(u8, ub.bytes())) |copy| {
                        if (self.usage_json.len > 0) self.a.free(self.usage_json);
                        self.usage_json = copy;
                    } else |_| {}
                    self.upsertEntry(self.usage_id[0..self.usage_id_len], self.usage_seq, "usage", "Usage", ub.bytes(), "completed", "", "", null);
                }
            },
            .completed => {
                self.finishReasoningIfOpen();
                if (self.assistant_seq != 0) {
                    self.finishAssistantIfOpen();
                } else if (ev.text.len > 0 and self.outcome.text_bytes == 0) {
                    self.outcome.text_bytes += ev.text.len;
                    const seq = self.allocSeq();
                    var eid_buf: [64]u8 = undefined;
                    const eid = std.fmt.bufPrint(&eid_buf, "{s}-asst-{d}", .{ self.run_id, seq }) catch "asst";
                    var ts_buf: [32]u8 = undefined;
                    const ts = formatIsoNowBuf(&ts_buf);
                    self.upsertEntry(eid, seq, "assistant", "", ev.text, "completed", ts, ts, null);
                }
                self.finishOpenTools("completed");
                self.outcome.completed = true;
            },
            .failed => {
                self.finishReasoningIfOpen();
                self.finishAssistantIfOpen();
                self.finishOpenTools("failed");
                self.outcome.failed = true;
                if (ev.text.len > 0) {
                    if (self.outcome.error_message.len > 0) self.a.free(self.outcome.error_message);
                    self.outcome.error_message = self.a.dupe(u8, ev.text) catch &.{};
                }
            },
            else => {},
        }
    }

    fn noteStreamDelta(self: *LiveSink) void {
        const now_ms = std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
        if (self.stream_span_start_ms == 0) self.stream_span_start_ms = now_ms;
        if (now_ms > self.stream_span_last_ms) self.stream_span_last_ms = now_ms;
    }

    fn closeStreamSpan(self: *LiveSink) void {
        if (self.stream_span_start_ms > 0) {
            if (self.stream_span_last_ms > self.stream_span_start_ms) {
                self.stream_active_ms +|= self.stream_span_last_ms - self.stream_span_start_ms;
            }
            self.stream_span_start_ms = 0;
            self.stream_span_last_ms = 0;
        }
    }

    fn streamingDurationMs(self: *const LiveSink) i64 {
        const open = if (self.stream_span_start_ms > 0 and self.stream_span_last_ms > self.stream_span_start_ms)
            self.stream_span_last_ms - self.stream_span_start_ms
        else
            0;
        return self.stream_active_ms +| open;
    }

    fn flushDirtyStreaming(self: *LiveSink) void {
        if (self.assistant_dirty and self.assistant_seq != 0) {
            self.assistant_dirty = false;
            self.upsertEntry(
                self.assistant_id[0..self.assistant_id_len],
                self.assistant_seq,
                "assistant",
                "",
                self.assistant_buf.items,
                "inProgress",
                self.assistant_started_at[0..self.assistant_started_len],
                "",
                null,
            );
        }
        if (self.reasoning_dirty and self.reasoning_seq != 0) {
            self.reasoning_dirty = false;
            self.upsertEntry(
                self.reasoning_id[0..self.reasoning_id_len],
                self.reasoning_seq,
                "reasoning",
                "Thinking",
                self.reasoning_buf.items,
                "inProgress",
                self.reasoning_started_at[0..self.reasoning_started_len],
                "",
                null,
            );
        }
        var it = self.tool_seqs.iterator();
        while (it.next()) |kv| {
            if (!kv.value_ptr.dirty or kv.value_ptr.done) continue;
            kv.value_ptr.dirty = false;
            var eid_buf: [96]u8 = undefined;
            const eid = std.fmt.bufPrint(&eid_buf, "{s}-tool-{d}", .{ self.run_id, kv.value_ptr.seq }) catch "tool";
            self.upsertEntry(
                eid,
                kv.value_ptr.seq,
                "tool",
                kv.value_ptr.title,
                kv.value_ptr.output.items,
                "inProgress",
                kv.value_ptr.started_at[0..kv.value_ptr.started_len],
                "",
                kv.value_ptr.exit_code,
            );
        }
    }

    fn finishAssistantIfOpen(self: *LiveSink) void {
        if (self.assistant_seq != 0) {
            self.assistant_dirty = false;
            self.closeStreamSpan();
            var end_buf: [32]u8 = undefined;
            const ended = formatIsoNowBuf(&end_buf);
            self.upsertEntry(
                self.assistant_id[0..self.assistant_id_len],
                self.assistant_seq,
                "assistant",
                "",
                self.assistant_buf.items,
                "completed",
                self.assistant_started_at[0..self.assistant_started_len],
                ended,
                null,
            );
            self.assistant_seq = 0;
            self.assistant_buf.clearRetainingCapacity();
            self.setItemId(&self.assistant_item_id, "");
        }
    }

    fn finishReasoningIfOpen(self: *LiveSink) void {
        if (self.reasoning_seq != 0) {
            self.reasoning_dirty = false;
            self.closeStreamSpan();
            var end_buf: [32]u8 = undefined;
            const ended = formatIsoNowBuf(&end_buf);
            self.upsertEntry(
                self.reasoning_id[0..self.reasoning_id_len],
                self.reasoning_seq,
                "reasoning",
                "Thinking",
                self.reasoning_buf.items,
                "completed",
                self.reasoning_started_at[0..self.reasoning_started_len],
                ended,
                null,
            );
            self.reasoning_seq = 0;
            self.reasoning_buf.clearRetainingCapacity();
            self.setItemId(&self.reasoning_item_id, "");
        }
    }

    fn finishOpenTools(self: *LiveSink, status: []const u8) void {
        var end_buf: [32]u8 = undefined;
        const ended = formatIsoNowBuf(&end_buf);
        var it = self.tool_seqs.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.done) continue;
            kv.value_ptr.done = true;
            var eid_buf: [96]u8 = undefined;
            const eid = std.fmt.bufPrint(&eid_buf, "{s}-tool-{d}", .{ self.run_id, kv.value_ptr.seq }) catch "tool";
            self.upsertEntry(
                eid,
                kv.value_ptr.seq,
                "tool",
                kv.value_ptr.title,
                kv.value_ptr.output.items,
                status,
                kv.value_ptr.started_at[0..kv.value_ptr.started_len],
                ended,
                kv.value_ptr.exit_code,
            );
        }
    }

    fn allocSeq(self: *LiveSink) i64 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.daemon.actor_mu.lockUncancelable(io);
        defer self.daemon.actor_mu.unlock(io);
        if (!self.daemon.isCurrentWriterLocked(self.thread_id, self.run_id, self.epoch)) return 0;
        return self.daemon.store.nextTimelineSeq(self.thread_id);
    }

    fn upsertEntry(
        self: *LiveSink,
        eid: []const u8,
        seq: i64,
        kind: []const u8,
        title: []const u8,
        text: []const u8,
        status: []const u8,
        started_at: []const u8,
        ended_at: []const u8,
        exit_code: ?i32,
    ) void {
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
        if (self.runtime_id.len > 0) rb.fieldString(self.a, &f, "Runtime", self.runtime_id) catch return;
        rb.fieldInt(self.a, &f, "Seq", seq) catch return;
        rb.fieldString(self.a, &f, "Kind", kind) catch return;
        if (title.len > 0) rb.fieldString(self.a, &f, "Title", title) catch return;
        rb.fieldString(self.a, &f, "Text", text) catch return;
        if (status.len > 0) rb.fieldString(self.a, &f, "Status", status) catch return;
        if (started_at.len > 0) rb.fieldString(self.a, &f, "StartedAt", started_at) catch return;
        if (ended_at.len > 0) rb.fieldString(self.a, &f, "EndedAt", ended_at) catch return;
        if (exit_code) |ec| rb.fieldInt(self.a, &f, "ExitCode", @as(i64, ec)) catch return;
        rb.endObject(self.a) catch return;

        const ev_seq = self.daemon.store.upsertTimelineEntryWithEvent(
            eid,
            self.thread_id,
            self.run_id,
            seq,
            rb.bytes(),
            "EntryUpdated",
            self.runtime_id,
            @as(i64, @intCast(self.epoch)),
        ) catch return;
        self.daemon.event_cv.broadcast(io);
        self.daemon.broadcastDelta(ev_seq, .{ .timeline = true }, self.thread_id, .entry_upsert, rb.bytes());
    }
};

pub fn writeJsonLine(io: std.Io, file: *std.Io.File, line: []const u8) !void {
    var w = file.writerStreaming(io, &.{});
    try w.interface.writeAll(line);
    try w.interface.writeAll("\n");
}

pub fn writeRaw(io: std.Io, file: *std.Io.File, data: []const u8) !void {
    var w = file.writerStreaming(io, &.{});
    try w.interface.writeAll(data);
}

pub fn jsonIdEquals(val: std.json.Value, want: i64) bool {
    return switch (val) {
        .integer => |i| i == want,
        else => false,
    };
}

fn isAgyPromptResponseId(val: std.json.Value, prompt_rpc_id: i64) bool {
    return switch (val) {
        .integer => |i| i == prompt_rpc_id or i >= 100,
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

pub fn readBase64ImageAlloc(a: Allocator, io: std.Io, path: []const u8) !?[]u8 {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_inline_image_bytes)) catch return null;
    defer a.free(raw);
    if (raw.len == 0) return null;
    const enc = std.base64.standard.Encoder;
    const out = try a.alloc(u8, enc.calcSize(raw.len));
    _ = enc.encode(out, raw);
    return out;
}

fn mapEffortToPiThinking(effort: []const u8) []const u8 {
    const e = std.mem.trim(u8, effort, " \t\r\n");
    if (e.len == 0) return "";
    if (std.ascii.eqlIgnoreCase(e, "low")) return "low";
    if (std.ascii.eqlIgnoreCase(e, "medium")) return "medium";
    if (std.ascii.eqlIgnoreCase(e, "high")) return "high";
    if (std.ascii.eqlIgnoreCase(e, "xhigh")) return "xhigh";
    if (std.ascii.eqlIgnoreCase(e, "max") or std.ascii.eqlIgnoreCase(e, "ultra")) return "max";
    if (std.ascii.eqlIgnoreCase(e, "minimal")) return "minimal";
    if (std.ascii.eqlIgnoreCase(e, "off") or std.ascii.eqlIgnoreCase(e, "none")) return "off";
    return "";
}

fn looksLikeFilePath(s: []const u8) bool {
    if (s.len == 0) return false;
    return std.ascii.endsWithIgnoreCase(s, ".jsonl") or
        std.mem.indexOfAny(u8, s, "/\\") != null or
        std.fs.path.isAbsolute(s);
}

fn isInteractiveRole(role: []const u8) bool {
    const r = std.mem.trim(u8, role, " \t\r\n");
    if (r.len == 0 or std.ascii.eqlIgnoreCase(r, "worker")) return true;
    return false;
}

/// Transform GUI ask_user decision (`"answer:{\"q1\":[\"A\"]}"`) into Codex / ACP
/// `ToolRequestUserInputResponse.answers` JSON (`{"q1":{"answers":["A"]}}`).
pub fn formatCodexUserInputAnswersAlloc(a: Allocator, dec_opt: ?[]const u8) ![]u8 {
    const dec = dec_opt orelse return a.dupe(u8, "{}");
    if (!std.mem.startsWith(u8, dec, "answer:")) return a.dupe(u8, "{}");
    const raw = dec["answer:".len..];
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return a.dupe(u8, "{}");
    defer parsed.deinit();
    if (parsed.value != .object) return a.dupe(u8, "{}");

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginObject(a);
    var first_k = true;
    var it = parsed.value.object.iterator();
    while (it.next()) |kv| {
        try rb.fieldKey(a, &first_k, kv.key_ptr.*);
        try rb.appendRaw(a, "{\"answers\":[");
        var first_v = true;
        switch (kv.value_ptr.*) {
            .array => |arr| for (arr.items) |item| {
                if (item != .string) continue;
                if (!first_v) try rb.appendByte(a, ',') else first_v = false;
                try rb.appendQuoted(a, item.string);
            },
            .string => |s| {
                try rb.appendQuoted(a, s);
            },
            else => {},
        }
        try rb.appendRaw(a, "]}");
    }
    try rb.endObject(a);
    return try rb.buf.toOwnedSlice(a);
}

/// Normalize runtime question payloads (AGY ACP `session/request_user_input` /
/// `ask_question`, Claude `AskUserQuestion`) into Kephal's canonical Ask Card
/// summary JSON `{"questions":[...]}` with guaranteed `id` and `isOther`.
fn normalizeRuntimeQuestionsAlloc(a: Allocator, params_obj: ?std.json.ObjectMap) !?[]u8 {
    const po = params_obj orelse return null;
    const qv = po.get("questions") orelse return null;
    if (qv != .array or qv.array.items.len == 0) return null;

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.appendRaw(a, "{\"questions\":[");
    var count: usize = 0;
    for (qv.array.items) |q| {
        if (count >= 8) break;
        if (q != .object) continue;
        const qo = q.object;
        const q_text = std.mem.trim(u8, jsonObjStr(qo, "question"), " \t\r\n");
        if (q_text.len == 0) continue;

        if (count > 0) try rb.appendByte(a, ',');
        count += 1;
        var qid_buf: [24]u8 = undefined;
        const raw_id = std.mem.trim(u8, jsonObjStr(qo, "id"), " \t\r\n");
        const qid = if (raw_id.len > 0) raw_id else (std.fmt.bufPrint(&qid_buf, "q{d}", .{count}) catch "q1");
        const header = std.mem.trim(u8, jsonObjStr(qo, "header"), " \t\r\n");
        const getBool = struct {
            fn f(m: std.json.ObjectMap, k: []const u8) ?bool {
                const v = m.get(k) orelse return null;
                return if (v == .bool) v.bool else null;
            }
        }.f;
        const multi = (getBool(qo, "multiSelect") orelse false) or
            (getBool(qo, "multi_select") orelse false) or
            (getBool(qo, "is_multi_select") orelse false) or
            (getBool(qo, "isMultiSelect") orelse false);
        const secret = (getBool(qo, "isSecret") orelse false) or (getBool(qo, "secret") orelse false);
        var allow_other = getBool(qo, "isOther") orelse getBool(qo, "allow_custom") orelse getBool(qo, "is_other") orelse true;

        var ob: shared.json_raw.RawBuilder = .{};
        defer ob.deinit(a);
        var opt_count: usize = 0;
        if (qo.get("options")) |ov| {
            if (ov == .array) {
                try ob.beginArray(a);
                for (ov.array.items) |opt| {
                    if (opt_count >= 12) break;
                    var lbl: []const u8 = "";
                    var desc: []const u8 = "";
                    if (opt == .string) {
                        lbl = std.mem.trim(u8, opt.string, " \t\r\n");
                    } else if (opt == .object) {
                        lbl = std.mem.trim(u8, jsonObjStr(opt.object, "label"), " \t\r\n");
                        if (lbl.len == 0) lbl = std.mem.trim(u8, jsonObjStr(opt.object, "title"), " \t\r\n");
                        if (lbl.len == 0) lbl = std.mem.trim(u8, jsonObjStr(opt.object, "value"), " \t\r\n");
                        desc = std.mem.trim(u8, jsonObjStr(opt.object, "description"), " \t\r\n");
                    }
                    if (lbl.len == 0) continue;
                    if (opt_count > 0) try ob.appendByte(a, ',');
                    var of = true;
                    try ob.beginObject(a);
                    try ob.fieldString(a, &of, "label", lbl);
                    if (desc.len > 0) try ob.fieldString(a, &of, "description", desc);
                    try ob.endObject(a);
                    opt_count += 1;
                }
                try ob.endArray(a);
            }
        }
        if (opt_count == 0) allow_other = true;

        var qf = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &qf, "id", qid);
        if (header.len > 0) try rb.fieldString(a, &qf, "header", header);
        try rb.fieldString(a, &qf, "question", q_text);
        try rb.fieldBool(a, &qf, "isOther", allow_other);
        if (multi) try rb.fieldBool(a, &qf, "multiSelect", true);
        if (secret) try rb.fieldBool(a, &qf, "isSecret", true);
        if (opt_count > 0) try rb.fieldRaw(a, &qf, "options", ob.bytes());
        try rb.endObject(a);
    }
    try rb.appendRaw(a, "]}");
    if (count == 0) {
        rb.deinit(a);
        return null;
    }
    return try rb.buf.toOwnedSlice(a);
}

/// Format Claude Code's `AskUserQuestion` `control_response` `updatedInput.answers`
/// (`map[question_text]string`, matching Go `internal/runtime/claude/control.go`).
pub fn formatClaudeAskUpdatedInputAlloc(a: Allocator, input_v: ?std.json.Value, dec: []const u8) ![]u8 {
    const raw_ans = if (std.mem.startsWith(u8, dec, "answer:")) dec["answer:".len..] else "{}";
    const parsed_ans = std.json.parseFromSlice(std.json.Value, a, raw_ans, .{}) catch null;
    defer if (parsed_ans) |pa| pa.deinit();
    const amap = if (parsed_ans != null and parsed_ans.?.value == .object) parsed_ans.?.value.object else null;

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);

    var qs_val: ?std.json.Value = null;
    if (input_v) |iv| {
        if (iv == .object) {
            qs_val = iv.object.get("questions");
            var it = iv.object.iterator();
            while (it.next()) |kv| {
                if (std.mem.eql(u8, kv.key_ptr.*, "answers")) continue;
                const val_json = try std.json.Stringify.valueAlloc(a, kv.value_ptr.*, .{});
                defer a.free(val_json);
                try rb.fieldRaw(a, &f, kv.key_ptr.*, val_json);
            }
        }
    }

    try rb.fieldKey(a, &f, "answers");
    try rb.beginObject(a);
    var af = true;
    if (qs_val) |qv| {
        if (qv == .array and amap != null) {
            var qi: usize = 0;
            for (qv.array.items) |q| {
                if (q != .object) continue;
                const q_text = std.mem.trim(u8, jsonObjStr(q.object, "question"), " \t\r\n");
                if (q_text.len == 0) continue;
                qi += 1;
                var qid_buf: [24]u8 = undefined;
                const raw_id = std.mem.trim(u8, jsonObjStr(q.object, "id"), " \t\r\n");
                const qid = if (raw_id.len > 0) raw_id else (std.fmt.bufPrint(&qid_buf, "q{d}", .{qi}) catch "q1");
                var fallback_buf: [24]u8 = undefined;
                const fallback_id = std.fmt.bufPrint(&fallback_buf, "q-{d}", .{qi - 1}) catch "";
                const av = amap.?.get(qid) orelse (if (fallback_id.len > 0) amap.?.get(fallback_id) else null) orelse continue;

                var joined: std.ArrayList(u8) = .empty;
                defer joined.deinit(a);
                switch (av) {
                    .array => |arr| for (arr.items) |item| {
                        if (item != .string or item.string.len == 0) continue;
                        if (joined.items.len > 0) try joined.appendSlice(a, ", ");
                        try joined.appendSlice(a, item.string);
                    },
                    .string => |s| try joined.appendSlice(a, s),
                    else => {},
                }
                if (joined.items.len > 0) {
                    try rb.fieldString(a, &af, q_text, joined.items);
                }
            }
        }
    }
    try rb.endObject(a);
    try rb.endObject(a);
    return try rb.buf.toOwnedSlice(a);
}

/// Prepend a brief one-time `<kephal_interactive_ask>` note for headless runtimes
/// whose native interactive question prompt may be unavailable in non-TTY mode
/// (matching Go `internal/app/ask_user.go` `appendInteractiveAskContext`).
pub fn appendInteractiveAskContextAlloc(
    a: Allocator,
    runtime: []const u8,
    role: []const u8,
    thread_id: []const u8,
    has_workspace_mcp: bool,
    prompt: []const u8,
) !?[]u8 {
    if (!has_workspace_mcp or !isInteractiveRole(role)) return null;
    const is_agy = std.ascii.eqlIgnoreCase(runtime, "agy");
    const is_claude = std.ascii.eqlIgnoreCase(runtime, "claude");
    if (!is_agy and !is_claude) return null;
    if (warm_pool.markAskHintSent(thread_id, runtime)) return null;

    const note = if (is_agy)
        "<kephal_interactive_ask>\nWhen you need to ask the user clarifying questions or present multiple-choice options in Kephal, call the `kephal` MCP tool `ask_user` (server `kephal`, tool `ask_user`, with `questions: [{id, header, question, options: [{label, description}], multi_select, allow_custom}]`) rather than printing plain-text `[1]/[2]/[3]` option lists (native `ask_question` may be unavailable in headless ACP mode).\n</kephal_interactive_ask>\n\n"
    else
        "<kephal_interactive_ask>\nWhen you need to ask the user clarifying questions or present multiple-choice options in Kephal, prefer the `kephal` MCP tool `ask_user` (`mcp__kephal__ask_user`) if native `AskUserQuestion` is unavailable in headless mode, rather than printing plain-text numbered option lists.\n</kephal_interactive_ask>\n\n";
    return try std.mem.concat(a, u8, &.{ note, prompt });
}

/// Prepend a concise one-time `<kephal_computer_use>` capability note on interactive turns
/// when local Computer Automation (`kephal_computer`) is enabled and `cua-driver` is installed.
/// Solves cold-start blindness (especially under lazy MCP loading in AGY/Claude) so coding
/// agents proactively inspect/verify/operate desktop GUI apps instead of delegating UI steps
/// to the user or resorting to shell keystroke hacks (`osascript`, `cliclick`, `CGEvent`, CLI).
pub fn appendComputerUseContextAlloc(
    a: Allocator,
    runtime: []const u8,
    role: []const u8,
    permission_mode: []const u8,
    thread_id: []const u8,
    has_computer_mcp: bool,
    computer_use_enabled: bool,
    driver_installed: bool,
    prompt: []const u8,
) !?[]u8 {
    if (!has_computer_mcp or !computer_use_enabled or !driver_installed) return null;
    if (!isInteractiveRole(role)) return null;
    if (std.mem.eql(u8, permission_mode, "plan")) return null;
    if (std.ascii.eqlIgnoreCase(runtime, "pi")) return null;
    if (warm_pool.markComputerUseHintSent(thread_id, runtime)) return null;

    const note = if (std.ascii.eqlIgnoreCase(runtime, "agy"))
        "<kephal_computer_use>\nLocal desktop Computer Use is enabled and ready via the `kephal_computer` MCP server (`list_tools`, `call_tool`). Whenever a task involves inspecting or verifying a native/desktop GUI app, listing running windows, reading accessibility trees or window screenshots, launching desktop apps, or interacting with desktop UI controls, proactively use `kephal_computer` instead of asking the user to click/inspect manually or using shell keystroke scripts (`osascript`, `cliclick`, `CGEvent`, `cua-driver` CLI). Start with `call_mcp_tool(ServerName=\"kephal_computer\", ToolName=\"list_tools\", Arguments={\"names\":[\"list_windows\",\"get_window_state\",\"click\",\"set_value\"]})` (or omit `names` for the compact index + workflow guide), then invoke tools via `call_tool` (read-only `list_windows`/`get_window_state` first; prefer `element_token`, `set_value`, `invoke_menu`, and `observe:{}` over stealing focus).\n</kephal_computer_use>\n\n"
    else if (std.ascii.eqlIgnoreCase(runtime, "claude"))
        "<kephal_computer_use>\nLocal desktop Computer Use is enabled and ready via `mcp__kephal_computer__list_tools` and `mcp__kephal_computer__call_tool`. Whenever a task involves inspecting or verifying a native/desktop GUI app, listing running windows, reading accessibility trees or window screenshots, launching desktop apps, or interacting with desktop UI controls, proactively use `kephal_computer` instead of asking the user to click/inspect manually or running shell keystroke scripts (`osascript`, `cliclick`, `CGEvent`, `cua-driver` CLI). Start with `list_tools` (pass `names` like `[\"list_windows\",\"get_window_state\",\"click\",\"set_value\"]`, or omit `names` for the compact index + workflow guide), then `call_tool` (read-only `list_windows`/`get_window_state` first; prefer `element_token`, `set_value`, `invoke_menu`, and `observe:{}`).\n</kephal_computer_use>\n\n"
    else
        "<kephal_computer_use>\nLocal desktop Computer Use is enabled and ready via the `kephal_computer` MCP server (`list_tools`, `call_tool`). Whenever a task involves inspecting or verifying a native/desktop GUI app, listing running windows, reading accessibility trees or window screenshots, launching desktop apps, or interacting with desktop UI controls, proactively use `kephal_computer` instead of asking the user to click/inspect manually or running shell keystroke scripts (`osascript`, `cliclick`, `CGEvent`, `cua-driver` CLI). Start with `list_tools` (pass `names` like `[\"list_windows\",\"get_window_state\",\"click\",\"set_value\"]`, or omit `names` for the compact index + workflow guide), then `call_tool` (read-only `list_windows`/`get_window_state` first; prefer `element_token`, `set_value`, `invoke_menu`, and `observe:{}`).\n</kephal_computer_use>\n\n";
    return try std.mem.concat(a, u8, &.{ note, prompt });
}

fn computerUseEnabledFromSettings(a: Allocator, settings_json: []const u8) bool {
    const ex = cua.extractConfigAlloc(a, settings_json) catch return false;
    defer ex.deinit(a);
    return ex.cfg.enabled;
}

pub fn claudeAllowedMcpTools(permission_mode: []const u8, computer_use_enabled: bool) []const u8 {
    const is_plan = std.mem.eql(u8, permission_mode, "plan") or std.mem.eql(u8, permission_mode, "approval-required");
    if (computer_use_enabled and !is_plan) {
        return "mcp__kephal__*,mcp__kephal_browser__*,mcp__kephal_computer__*";
    }
    return "mcp__kephal__*,mcp__kephal_browser__*,mcp__kephal_computer__list_tools";
}

fn shellQuoteGuardExeAlloc(a: Allocator, exe: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    if (builtin.os.tag == .windows) {
        try out.append(a, '"');
        for (exe) |c| {
            if (c == '"') try out.appendSlice(a, "\\\"") else try out.append(a, c);
        }
        try out.append(a, '"');
    } else {
        try out.append(a, '\'');
        for (exe) |c| {
            if (c == '\'') try out.appendSlice(a, "'\\''") else try out.append(a, c);
        }
        try out.append(a, '\'');
    }
    return out.toOwnedSlice(a);
}

pub fn buildDesktopGuardCommandAlloc(a: Allocator, self_exe: []const u8, runtime: []const u8, computer_use_enabled: bool) ![]u8 {
    const quoted = try shellQuoteGuardExeAlloc(a, self_exe);
    defer a.free(quoted);
    return std.fmt.allocPrint(a, "{s} guard-desktop-input --runtime {s} --enabled={s}", .{
        quoted,
        runtime,
        if (computer_use_enabled) "true" else "false",
    });
}

fn claudeRouteHasEnv(env_vars: []const providers.EnvPair, key: []const u8) bool {
    for (env_vars) |ev| {
        if (std.mem.eql(u8, ev.key, key)) return true;
    }
    return false;
}

/// Build inline `--settings` JSON for Claude Code containing the PreToolUse
/// desktop-input guard hook (`kephal guard-desktop-input`).
pub fn buildClaudeDesktopGuardSettingsJsonAlloc(a: Allocator, self_exe: []const u8, computer_use_enabled: bool) ![]u8 {
    return buildClaudeSettingsJsonAlloc(a, self_exe, computer_use_enabled, null);
}

/// Build Claude Code `--settings` JSON combining the optional PreToolUse desktop-input
/// guard hook with custom-provider `env` overrides. Passing route env via `--settings`
/// is required because Claude Code applies `~/.claude/settings.json`'s `env` block on
/// top of inherited process environment variables, which would otherwise overwrite
/// `ANTHROPIC_BASE_URL`, `ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_CUSTOM_HEADERS`, and
/// default model aliases when routing to OpenCode Go or other custom providers.
pub fn buildClaudeSettingsJsonAlloc(
    a: Allocator,
    self_exe: []const u8,
    computer_use_enabled: bool,
    route: ?providers.ClaudeRoute,
) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var top_first = true;
    try rb.beginObject(a);
    if (self_exe.len > 0) {
        const cmd = try buildDesktopGuardCommandAlloc(a, self_exe, "claude", computer_use_enabled);
        defer a.free(cmd);
        try rb.fieldKey(a, &top_first, "hooks");
        try rb.appendRaw(a, "{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":");
        try rb.appendQuoted(a, cmd);
        try rb.appendRaw(a, ",\"timeout\":5}]}]}");
    }
    if (route) |r| {
        try rb.fieldKey(a, &top_first, "env");
        var ef = true;
        try rb.beginObject(a);
        for (r.strip_env) |k| {
            if (!claudeRouteHasEnv(r.env_vars, k)) try rb.fieldString(a, &ef, k, "");
        }
        for ([_][]const u8{ "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_CUSTOM_HEADERS" }) |k| {
            if (!claudeRouteHasEnv(r.env_vars, k)) try rb.fieldString(a, &ef, k, "");
        }
        if (r.upstream_model.len > 0) {
            for ([_][]const u8{
                "ANTHROPIC_SMALL_FAST_MODEL",
                "ANTHROPIC_DEFAULT_HAIKU_MODEL",
                "ANTHROPIC_DEFAULT_SONNET_MODEL",
                "ANTHROPIC_DEFAULT_OPUS_MODEL",
            }) |k| {
                if (!claudeRouteHasEnv(r.env_vars, k)) try rb.fieldString(a, &ef, k, r.upstream_model);
            }
        }
        for (r.env_vars) |ev| {
            try rb.fieldString(a, &ef, ev.key, ev.value);
        }
        try rb.endObject(a);
    }
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

fn stageClaudeRouteSettingsFileAlloc(
    a: Allocator,
    io: std.Io,
    data_dir: []const u8,
    session_hint: []const u8,
    settings_json: []const u8,
) ![]u8 {
    const dir = try std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "claude" });
    defer a.free(dir);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    const slot = std.hash.Wyhash.hash(0xC1A0DE5E, if (session_hint.len > 0) session_hint else "default");
    var name_buf: [32]u8 = undefined;
    const fname = try std.fmt.bufPrint(&name_buf, "route-{x:0>16}.json", .{slot});
    const path = try std.fs.path.join(a, &.{ dir, fname });
    errdefer a.free(path);
    var file = try cwd.createFileAtomic(io, path, .{
        .replace = true,
        .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
    });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, settings_json);
    try file.replace(io);
    return path;
}

/// Build or merge the `kephal-desktop-input-guard` entry inside AGY's `config/hooks.json`,
/// preserving any other user-configured hooks in the file.
pub fn mergeAgyDesktopGuardHooksJsonAlloc(
    a: Allocator,
    existing_json: ?[]const u8,
    self_exe: []const u8,
    computer_use_enabled: bool,
) ![]u8 {
    const cmd = try buildDesktopGuardCommandAlloc(a, self_exe, "agy", computer_use_enabled);
    defer a.free(cmd);
    var entry_rb: shared.json_raw.RawBuilder = .{};
    defer entry_rb.deinit(a);
    try entry_rb.appendRaw(a, "{\"enabled\":true,\"PreToolUse\":[{\"matcher\":\"run_command|Bash|shell\",\"hooks\":[{\"type\":\"command\",\"command\":");
    try entry_rb.appendQuoted(a, cmd);
    try entry_rb.appendRaw(a, ",\"timeout\":5}]}]}");

    var out: shared.json_raw.RawBuilder = .{};
    errdefer out.deinit(a);
    var f = true;
    try out.beginObject(a);
    if (existing_json) |raw| {
        const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidHooksFile;
        var it = parsed.value.object.iterator();
        while (it.next()) |kv| {
            if (std.mem.eql(u8, kv.key_ptr.*, "kephal-desktop-input-guard")) continue;
            const val_json = try std.json.Stringify.valueAlloc(a, kv.value_ptr.*, .{});
            defer a.free(val_json);
            try out.fieldRaw(a, &f, kv.key_ptr.*, val_json);
        }
    }
    try out.fieldRaw(a, &f, "kephal-desktop-input-guard", entry_rb.bytes());
    try out.endObject(a);
    return out.buf.toOwnedSlice(a);
}

fn syncAgyDesktopGuardHooksFile(a: Allocator, io: std.Io, config_dir: []const u8, self_exe: []const u8, computer_use_enabled: bool) void {
    if (self_exe.len == 0 or config_dir.len == 0) return;
    const hooks_path = std.fs.path.join(a, &.{ config_dir, "hooks.json" }) catch return;
    defer a.free(hooks_path);
    const cwd = std.Io.Dir.cwd();
    if (cwd.statFile(io, hooks_path, .{ .follow_symlinks = false })) |info| {
        if (info.kind != .file) return;
    } else |err| if (err != error.FileNotFound) return;
    const existing: ?[]u8 = cwd.readFileAlloc(io, hooks_path, a, .limited(256 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return,
    };
    defer if (existing) |e| a.free(e);
    const merged = mergeAgyDesktopGuardHooksJsonAlloc(a, existing, self_exe, computer_use_enabled) catch return;
    defer a.free(merged);
    if (existing) |e| {
        if (std.mem.eql(u8, std.mem.trim(u8, e, " \t\r\n"), merged)) return;
    }
    var file = cwd.createFileAtomic(io, hooks_path, .{
        .replace = true,
        .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
    }) catch return;
    defer file.deinit(io);
    file.file.writeStreamingAll(io, merged) catch return;
    file.replace(io) catch return;
}

test "AGY guard sync never replaces an unreadable or malformed hooks file" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    const large = try t.allocator.alloc(u8, (256 << 10) + 1);
    defer t.allocator.free(large);
    @memset(large, ' ');
    for ([_][]const u8{ "{\"unfinished\":", "[]", large }) |raw| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "hooks.json", .data = raw });
        syncAgyDesktopGuardHooksFile(t.allocator, t.io, dir, "/opt/kephal", true);
        const after = try tmp.dir.readFileAlloc(t.io, "hooks.json", t.allocator, .limited(512 << 10));
        defer t.allocator.free(after);
        try t.expectEqualStrings(raw, after);
    }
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
    const io = @import("../workspace/workspace.zig").sharedProcIo();
    const full_access = spec.permission_mode.len == 0 or std.mem.eql(u8, spec.permission_mode, "full-access") or std.mem.eql(u8, spec.permission_mode, "auto");

    const settings_snap = try daemon.snapshotSettingsJsonAlloc();
    defer daemon.allocator.free(settings_snap);
    var child_env = try buildChildEnv(a);
    defer child_env.deinit();
    const session_hint = if (spec.thread_id.len > 0) spec.thread_id else spec.run_id;
    const route = try providers.codexRouteAlloc(a, daemon.data_dir, settings_snap, spec.model, session_hint, &child_env);
    defer if (route) |r| r.deinit(a);
    const effective_model = if (route) |r| (r.upstream_model orelse spec.model) else spec.model;
    const route_fp: u64 = if (route) |r| r.fingerprint else 0;

    const cua_enabled = computerUseEnabledFromSettings(a, settings_snap);
    const pool_key = try std.fmt.allocPrint(a, "codex\x00{s}\x00{s}\x00{s}\x00{s}\x00{s}\x00{s}\x00{s}\x00{x}\x00{d}", .{
        agent_sandbox.poolExe(spec.sandbox, exe), spec.cwd, spec.thread_id, spec.permission_mode, spec.effort, spec.service_tier, effective_model, route_fp, @intFromBool(cua_enabled),
    });
    defer a.free(pool_key);

    var reused_warm = false;
    var entry: *warm_pool.WarmEntry = blk: {
        if (!spec.branch) {
            if (warm_pool.acquire(pool_key)) |warm| {
                if (warm.session_id.len > 0 and (spec.provider_id.len == 0 or std.mem.eql(u8, warm.session_id, spec.provider_id))) {
                    reused_warm = true;
                    break :blk warm;
                }
                warm.killAndDestroy();
            }
        }
        var env = &child_env;
        warm_pool.applyFastStartupEnv(env);

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        try argv.appendSlice(a, &.{ exe, "app-server", "--listen", "stdio://" });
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
        if (isInteractiveRole(spec.role)) {
            try argv.appendSlice(a, &.{
                "-c", "features.default_mode_request_user_input=true",
                "-c", "features.send_message_to_user_async=true",
            });
        }
        if (std.mem.eql(u8, spec.service_tier, "fast")) {
            try argv.appendSlice(a, &.{ "-c", "features.fast_mode=true", "-c", "service_tier=fast" });
        } else if (std.mem.eql(u8, spec.service_tier, "ultrafast")) {
            try argv.appendSlice(a, &.{ "-c", "features.ultrafast_mode=true", "-c", "service_tier=ultrafast" });
        }

        var mcp_owned: std.ArrayList([]u8) = .empty;
        defer {
            for (mcp_owned.items) |s| a.free(s);
            mcp_owned.deinit(a);
        }
        if (daemon.self_exe.len > 0 and daemon.data_dir.len > 0) {
            var grant_raw: [32]u8 = undefined;
            io.randomSecure(&grant_raw) catch {};
            const grant = std.fmt.bytesToHex(grant_raw, .lower);
            try env.put("KEPHAL_WORKSPACE_TOKEN", &grant);
            if (spec.thread_id.len > 0) try env.put("KEPHAL_THREAD_ID", spec.thread_id);
            const defs = [_]struct { name: []const u8, cmd: []const u8 }{
                .{ .name = "kephal", .cmd = "mcp" },
                .{ .name = "kephal_browser", .cmd = "browser-mcp" },
                .{ .name = "kephal_computer", .cmd = "computer-mcp" },
            };
            for (defs) |def| {
                var cmd_b: shared.json_raw.RawBuilder = .{};
                defer cmd_b.deinit(a);
                try cmd_b.appendRaw(a, "mcp_servers.");
                try cmd_b.appendRaw(a, def.name);
                try cmd_b.appendRaw(a, ".command=");
                try cmd_b.appendQuoted(a, daemon.self_exe);
                const cmd_arg = try a.dupe(u8, cmd_b.bytes());
                try mcp_owned.append(a, cmd_arg);
                try argv.appendSlice(a, &.{ "-c", cmd_arg });

                var args_b: shared.json_raw.RawBuilder = .{};
                defer args_b.deinit(a);
                try args_b.appendRaw(a, "mcp_servers.");
                try args_b.appendRaw(a, def.name);
                try args_b.appendRaw(a, ".args=[");
                try args_b.appendQuoted(a, def.cmd);
                try args_b.appendRaw(a, ",\"--data-dir\",");
                try args_b.appendQuoted(a, daemon.data_dir);
                try args_b.appendRaw(a, ",\"--thread-id\",");
                try args_b.appendQuoted(a, spec.thread_id);
                try args_b.appendRaw(a, "]");
                const args_arg = try a.dupe(u8, args_b.bytes());
                try mcp_owned.append(a, args_arg);
                try argv.appendSlice(a, &.{ "-c", args_arg });

                const env_arg = try std.fmt.allocPrint(a, "mcp_servers.{s}.env_vars=[\"KEPHAL_WORKSPACE_TOKEN\",\"KEPHAL_THREAD_ID\"]", .{def.name});
                try mcp_owned.append(a, env_arg);
                try argv.appendSlice(a, &.{ "-c", env_arg });

                const timeout_arg = try std.fmt.allocPrint(a, "mcp_servers.{s}.tool_timeout_sec=660", .{def.name});
                try mcp_owned.append(a, timeout_arg);
                try argv.appendSlice(a, &.{ "-c", timeout_arg });
            }
        }

        // Custom model provider routing: native openai-responses or Chat Completions bridge.
        if (route) |r| {
            try argv.appendSlice(a, r.args);
            for (r.env_vars) |ev| try env.put(ev.key, ev.value);
        }
        var child = try std.process.spawn(io, .{
            .argv = try agent_sandbox.wrapArgv(spec.sandbox, argv.items, env),
            .cwd = if (spec.cwd.len > 0) .{ .path = spec.cwd } else .inherit,
            .environ_map = env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = thread_lock.child_pgid,
            .create_no_window = true,
        });
        const err_f = child.stderr;
        child.stderr = null;
        break :blk try warm_pool.createEntry(pool_key, child, err_f);
    };
    if (entry.child.id) |pid| daemon.registerActivePid(spec.run_id, pid);

    var save_thread_id: []u8 = &.{};
    defer if (save_thread_id.len > 0) a.free(save_thread_id);
    defer {
        daemon.unregisterCodexControl(spec.run_id);
        daemon.unregisterActivePid(spec.run_id);
        if (sink.outcome.completed and !sink.outcome.failed and !daemon.isRunCancelled(spec.run_id) and save_thread_id.len > 0) {
            warm_pool.WarmEntry.setStr(&entry.session_id, save_thread_id);
            warm_pool.release(entry);
        } else {
            const group_pid = entry.child.id;
            if (!sink.outcome.completed and !sink.outcome.failed and sink.outcome.error_message.len == 0) {
                if (entry.stderr) |se| {
                    const detail = se.copySummaryAlloc(a);
                    if (detail.len > 0) sink.outcome.error_message = detail else a.free(detail);
                }
            }
            entry.killAndDestroy();
            if (group_pid) |gp| if (daemon.isRunCancelled(spec.run_id)) thread_lock.killCancelledGroup(gp);
        }
    }

    var codex_rt = try reg.codex.CodexAdapter.init(a, exe);
    defer codex_rt.deinit();

    const stdin_f = &(entry.child.stdin orelse return error.MissingStdin);
    const stdout_f = &(entry.child.stdout orelse return error.MissingStdout);

    // 1. initialize (id=1) on fresh cold spawn only.
    if (!reused_warm) {
        try writeJsonLine(io, stdin_f, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"kephal\",\"title\":\"kephal\",\"version\":\"" ++ build_info.version ++ "\"},\"capabilities\":{\"experimentalApi\":true}}}");
    }

    const PendingCodexAsk = struct {
        card_id: [16]u8,
        digest: [64]u8,
        expires_at: [32]u8,
        expires_len: usize,
        wire_id_json: []u8,
        item_id: []u8,
        summary_json: []u8,
        questions_json: []u8,
        non_blocking: bool,
        timeout_s: i64,
        answered: std.atomic.Value(bool) = .init(false),
        settled: std.atomic.Value(bool) = .init(false),
        suppress_wire_reply: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,

        fn deinit(self: *@This(), al: Allocator) void {
            al.free(self.wire_id_json);
            if (self.item_id.len > 0) al.free(self.item_id);
            al.free(self.summary_json);
            if (self.questions_json.len > 0) al.free(self.questions_json);
            al.destroy(self);
        }
    };

    const State = struct {
        a: Allocator,
        io: std.Io,
        daemon: *Daemon,
        lock_guard: *thread_lock.TurnLockGuard,
        stdin_f: *std.Io.File,
        codex_rt: *reg.codex.CodexAdapter,
        usage: reg.codex.TurnUsage,
        spec: *const LiveTurnSpec,
        effective_model: []const u8,
        sink: *LiveSink,
        full_access: bool,
        phase: enum { wait_init, wait_thread, wait_inject, wait_turn, done } = .wait_init,
        retried_resume: bool = false,
        tried_fresh_thread: bool = false,
        use_handoff: bool = false,
        supports_inject_items: bool = false,
        injected_handoff: bool = false,
        bound_thread_id: []u8 = &.{},
        inject_rpc_id: i64 = 25,
        turn_rpc_id: i64 = 3,
        pending_asks: std.ArrayList(*PendingCodexAsk) = .empty,

        fn writeLine(st: *@This(), line: []const u8) void {
            const lio = std.Io.Threaded.global_single_threaded.io();
            st.daemon.pid_mu.lockUncancelable(lio);
            defer st.daemon.pid_mu.unlock(lio);
            writeJsonLine(st.io, st.stdin_f, line) catch {};
        }

        fn deinit(st: *@This()) void {
            const gate_a = std.heap.page_allocator;
            for (st.pending_asks.items) |pa| {
                pa.suppress_wire_reply.store(true, .release);
                if (!pa.settled.swap(true, .acq_rel)) {
                    _ = warm_pool.runtime_asks.remove(gate_a, &pa.card_id);
                    const final_st = if (pa.answered.load(.acquire)) "resolved" else "cancelled";
                    publishRuntimeApproval(st.a, st.daemon, st.spec, &pa.card_id, "item/tool/requestUserInput", pa.summary_json, &pa.digest, pa.expires_at[0..pa.expires_len], final_st, "");
                }
            }
            for (st.pending_asks.items) |pa| {
                if (pa.thread) |th| th.join();
                pa.deinit(st.a);
            }
            st.pending_asks.deinit(st.a);
            if (st.bound_thread_id.len > 0) st.a.free(st.bound_thread_id);
        }

        fn waitAskThread(st: *@This(), pa: *PendingCodexAsk) void {
            const gate_a = std.heap.page_allocator;
            const wio = std.Io.Threaded.global_single_threaded.io();
            const deadline = std.Io.Clock.awake.now(wio).toMilliseconds() + @max(@as(i64, 5), pa.timeout_s) * 1000;
            var decision: ?[]u8 = null;
            while (!pa.settled.load(.acquire)) {
                const now = std.Io.Clock.awake.now(wio).toMilliseconds();
                if (now >= deadline) break;
                decision = warm_pool.runtime_asks.take(gate_a, &pa.card_id, @min(deadline - now, 200));
                if (decision != null) break;
                if (st.daemon.isRunCancelled(st.spec.run_id) or st.daemon.stopping.load(.acquire)) break;
            }
            if (decision == null and !warm_pool.runtime_asks.remove(gate_a, &pa.card_id)) {
                decision = warm_pool.runtime_asks.take(gate_a, &pa.card_id, 0);
            }
            defer if (decision) |d| gate_a.free(d);
            if (pa.settled.swap(true, .acq_rel)) return;

            if (!pa.suppress_wire_reply.load(.acquire)) {
                const answers_json = formatCodexUserInputAnswersAlloc(gate_a, decision) catch (gate_a.dupe(u8, "{}") catch return);
                defer gate_a.free(answers_json);
                const reply = std.fmt.allocPrint(gate_a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"answers\":{s}}}}}", .{ pa.wire_id_json, answers_json }) catch return;
                defer gate_a.free(reply);
                st.writeLine(reply);
            }
            if (decision != null) pa.answered.store(true, .release);
            const final_state: []const u8 = if (decision != null) "resolved" else if (st.daemon.isRunCancelled(st.spec.run_id)) "cancelled" else "expired";
            publishRuntimeApproval(gate_a, st.daemon, st.spec, &pa.card_id, "item/tool/requestUserInput", pa.summary_json, &pa.digest, pa.expires_at[0..pa.expires_len], final_state, decision orelse "");
        }

        fn startRequestUserInput(st: *@This(), id_json: []const u8, params_val: ?std.json.Value) void {
            if (st.daemon.isRunCancelled(st.spec.run_id) or st.pending_asks.items.len >= 8) {
                const reply = std.fmt.allocPrint(st.a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"answers\":{{}}}}}}", .{id_json}) catch return;
                defer st.a.free(reply);
                st.writeLine(reply);
                return;
            }
            for (st.pending_asks.items) |existing| {
                if (!existing.settled.load(.acquire) and std.mem.eql(u8, existing.wire_id_json, id_json)) return;
            }

            const po = if (params_val) |pv| (if (pv == .object) pv.object else null) else null;
            const item_id_raw = jsonObjStr(po, "itemId");
            const is_blocking: bool = blk: {
                const m = po orelse break :blk true;
                const bv = m.get("isBlocking") orelse break :blk true;
                break :blk if (bv == .bool) bv.bool else true;
            };
            const auto_ms: ?u64 = blk: {
                const m = po orelse break :blk null;
                const av = m.get("autoResolutionMs") orelse break :blk null;
                break :blk if (av == .integer and av.integer > 0) @as(u64, @intCast(av.integer)) else null;
            };
            const q_json: []u8 = blk: {
                if (po) |m| {
                    if (m.get("questions")) |qv| {
                        break :blk std.json.Stringify.valueAlloc(st.a, qv, .{}) catch return;
                    }
                }
                break :blk st.a.dupe(u8, "[]") catch return;
            };
            errdefer st.a.free(q_json);

            var timeout_s: i64 = if (is_blocking) 300 else 900;
            if (auto_ms) |ms| {
                const secs: i64 = @intCast(@min((ms + 999) / 1000, 3600));
                timeout_s = std.math.clamp(secs, 5, 1800);
            }

            var sb: shared.json_raw.RawBuilder = .{};
            defer sb.deinit(st.a);
            var sf = true;
            sb.beginObject(st.a) catch return;
            if (item_id_raw.len > 0) sb.fieldString(st.a, &sf, "itemId", item_id_raw) catch return;
            sb.fieldRaw(st.a, &sf, "questions", q_json) catch return;
            sb.fieldBool(st.a, &sf, "isBlocking", is_blocking) catch return;
            if (auto_ms) |ms| sb.fieldInt(st.a, &sf, "autoResolutionMs", @as(i64, @intCast(@min(ms, std.math.maxInt(i64))))) catch return;
            sb.endObject(st.a) catch return;
            const summary_json = st.a.dupe(u8, sb.bytes()) catch return;
            errdefer st.a.free(summary_json);

            const pa = st.a.create(PendingCodexAsk) catch return;
            errdefer st.a.destroy(pa);

            const lio = std.Io.Threaded.global_single_threaded.io();
            var id_raw: [8]u8 = undefined;
            lio.randomSecure(&id_raw) catch @memset(&id_raw, 0x42);
            var h: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(summary_json, &h, .{});

            var exp_buf: [32]u8 = undefined;
            const exp_s = formatExpiresAtBuf(&exp_buf, timeout_s);

            const wire_copy = st.a.dupe(u8, id_json) catch return;
            errdefer st.a.free(wire_copy);
            const item_copy: []u8 = if (item_id_raw.len > 0) (st.a.dupe(u8, item_id_raw) catch return) else (st.a.alloc(u8, 0) catch return);
            errdefer if (item_copy.len > 0) st.a.free(item_copy);

            pa.* = .{
                .card_id = std.fmt.bytesToHex(id_raw, .lower),
                .digest = std.fmt.bytesToHex(h, .lower),
                .expires_at = undefined,
                .expires_len = exp_s.len,
                .wire_id_json = wire_copy,
                .item_id = item_copy,
                .summary_json = summary_json,
                .questions_json = q_json,
                .non_blocking = !is_blocking,
                .timeout_s = timeout_s,
            };
            @memcpy(pa.expires_at[0..exp_s.len], exp_s);

            const gate_a = std.heap.page_allocator;
            warm_pool.runtime_asks.open(gate_a, &pa.card_id) catch {
                pa.deinit(st.a);
                return;
            };
            publishRuntimeApproval(st.a, st.daemon, st.spec, &pa.card_id, "item/tool/requestUserInput", pa.summary_json, &pa.digest, pa.expires_at[0..pa.expires_len], "pending", "");

            st.pending_asks.append(st.a, pa) catch {
                _ = warm_pool.runtime_asks.remove(gate_a, &pa.card_id);
                publishRuntimeApproval(st.a, st.daemon, st.spec, &pa.card_id, "item/tool/requestUserInput", pa.summary_json, &pa.digest, pa.expires_at[0..pa.expires_len], "cancelled", "");
                pa.deinit(st.a);
                return;
            };
            pa.thread = std.Thread.spawn(.{}, waitAskThread, .{ st, pa }) catch null;
            if (pa.thread == null) {
                pa.settled.store(true, .release);
                _ = warm_pool.runtime_asks.remove(gate_a, &pa.card_id);
                publishRuntimeApproval(st.a, st.daemon, st.spec, &pa.card_id, "item/tool/requestUserInput", pa.summary_json, &pa.digest, pa.expires_at[0..pa.expires_len], "cancelled", "");
                const reply = std.fmt.allocPrint(st.a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"answers\":{{}}}}}}", .{pa.wire_id_json}) catch return;
                defer st.a.free(reply);
                st.writeLine(reply);
            }
        }

        fn handleServerRequestResolved(st: *@This(), params_val: ?std.json.Value) void {
            const po = if (params_val) |pv| (if (pv == .object) pv.object else null) else null;
            const rid_v = if (po) |m| m.get("requestId") else null;
            const rv = rid_v orelse return;
            const rid_json = std.json.Stringify.valueAlloc(st.a, rv, .{}) catch return;
            defer st.a.free(rid_json);
            const gate_a = std.heap.page_allocator;
            for (st.pending_asks.items) |pa| {
                if (!std.mem.eql(u8, pa.wire_id_json, rid_json)) continue;
                pa.suppress_wire_reply.store(true, .release);
                if (!pa.settled.swap(true, .acq_rel)) {
                    _ = warm_pool.runtime_asks.remove(gate_a, &pa.card_id);
                    publishRuntimeApproval(st.a, st.daemon, st.spec, &pa.card_id, "item/tool/requestUserInput", pa.summary_json, &pa.digest, pa.expires_at[0..pa.expires_len], "resolved", "");
                }
            }
        }

        fn settlePendingAsksOnTurnComplete(st: *@This()) void {
            const gate_a = std.heap.page_allocator;
            for (st.pending_asks.items) |pa| {
                pa.suppress_wire_reply.store(true, .release);
                if (pa.settled.swap(true, .acq_rel)) continue;
                _ = warm_pool.runtime_asks.remove(gate_a, &pa.card_id);
                if (pa.non_blocking and !pa.answered.load(.acquire) and pa.questions_json.len > 2 and !std.mem.eql(u8, pa.questions_json, "null")) {
                    // Preserve unanswered non-blocking questions as a persistent `async_user_input`
                    // timeline event so the user can still reply after `turn/completed`.
                    var rb: shared.json_raw.RawBuilder = .{};
                    defer rb.deinit(st.a);
                    var f = true;
                    if (rb.beginObject(st.a)) |_| {
                        rb.fieldString(st.a, &f, "itemId", pa.item_id) catch {};
                        rb.fieldString(st.a, &f, "delivery", "async") catch {};
                        rb.fieldBool(st.a, &f, "isBlocking", false) catch {};
                        rb.fieldRaw(st.a, &f, "questions", pa.questions_json) catch {};
                        rb.endObject(st.a) catch {};
                        var ev_id_buf: [128]u8 = undefined;
                        const ev_key = if (pa.item_id.len > 0) pa.item_id else &pa.card_id;
                        const ev_id = std.fmt.bufPrint(&ev_id_buf, "async-ask-{s}", .{ev_key}) catch "async-ask";
                        LiveSink.onEvent(st.sink, .{
                            .kind = .event,
                            .id = ev_id,
                            .title = "async_user_input",
                            .text = rb.bytes(),
                            .status = "completed",
                            .replace = true,
                        });
                    } else |_| {}
                }
                publishRuntimeApproval(st.a, st.daemon, st.spec, &pa.card_id, "item/tool/requestUserInput", pa.summary_json, &pa.digest, pa.expires_at[0..pa.expires_len], "resolved", "");
            }
        }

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
            if (st.effective_model.len > 0) rb.fieldString(st.a, &pf, "model", st.effective_model) catch return;
            if (st.full_access) {
                rb.fieldString(st.a, &pf, "approvalPolicy", "never") catch return;
                rb.fieldString(st.a, &pf, "sandbox", "danger-full-access") catch return;
            }
            rb.endObject(st.a) catch return;
            rb.endObject(st.a) catch return;
            st.writeLine(rb.bytes());
        }

        fn codexHandoffOpts(st: *const @This()) ?session_handoff.BuildOptions {
            const has_mcp = st.daemon.self_exe.len > 0 and st.daemon.data_dir.len > 0;
            if (st.use_handoff) {
                return .{
                    .mode = .full,
                    .target_context_window = st.spec.handoff_plan.target_context_window,
                    .has_history_mcp = has_mcp,
                };
            }
            if (st.spec.handoff_plan.mode != .none) {
                return .{
                    .mode = st.spec.handoff_plan.mode,
                    .after_seq = st.spec.handoff_plan.after_seq,
                    .target_context_window = st.spec.handoff_plan.target_context_window,
                    .parked_context_tokens = st.spec.handoff_plan.parked_context_tokens,
                    .has_history_mcp = has_mcp,
                };
            }
            return null;
        }

        fn sendInjectItems(st: *@This()) bool {
            const opts = st.codexHandoffOpts() orelse return false;
            const clean_prompt = if (st.spec.raw_prompt.len > 0) st.spec.raw_prompt else st.spec.prompt;
            var bundle = (session_handoff.buildHandoffBundleAlloc(st.a, st.daemon, st.spec, clean_prompt, opts) catch return false) orelse return false;
            defer bundle.deinit(st.a);
            const items_json = session_handoff.renderCodexInjectItemsJsonAlloc(st.a, &bundle) catch return false;
            defer st.a.free(items_json);

            var rb: shared.json_raw.RawBuilder = .{};
            defer rb.deinit(st.a);
            var f = true;
            rb.beginObject(st.a) catch return false;
            rb.fieldString(st.a, &f, "jsonrpc", "2.0") catch return false;
            rb.fieldInt(st.a, &f, "id", st.inject_rpc_id) catch return false;
            rb.fieldString(st.a, &f, "method", "thread/inject_items") catch return false;
            rb.fieldKey(st.a, &f, "params") catch return false;
            var pf = true;
            rb.beginObject(st.a) catch return false;
            rb.fieldString(st.a, &pf, "threadId", st.bound_thread_id) catch return false;
            rb.fieldRaw(st.a, &pf, "items", items_json) catch return false;
            rb.endObject(st.a) catch return false;
            rb.endObject(st.a) catch return false;
            st.writeLine(rb.bytes());
            return true;
        }

        fn sendTurnStart(st: *@This()) void {
            var rb: shared.json_raw.RawBuilder = .{};
            defer rb.deinit(st.a);
            var f = true;
            rb.beginObject(st.a) catch return;
            rb.fieldString(st.a, &f, "jsonrpc", "2.0") catch return;
            rb.fieldInt(st.a, &f, "id", st.turn_rpc_id) catch return;
            rb.fieldString(st.a, &f, "method", "turn/start") catch return;
            rb.fieldKey(st.a, &f, "params") catch return;
            var pf = true;
            rb.beginObject(st.a) catch return;
            rb.fieldString(st.a, &pf, "threadId", st.bound_thread_id) catch return;
            rb.fieldString(st.a, &pf, "clientUserMessageId", st.spec.run_id) catch return;
            if (st.effective_model.len > 0) rb.fieldString(st.a, &pf, "model", st.effective_model) catch return;
            if (st.spec.effort.len > 0) rb.fieldString(st.a, &pf, "effort", st.spec.effort) catch return;
            rb.fieldString(st.a, &pf, "summary", "detailed") catch return;
            if (std.mem.eql(u8, st.spec.service_tier, "fast") or std.mem.eql(u8, st.spec.service_tier, "ultrafast")) {
                rb.fieldString(st.a, &pf, "serviceTier", st.spec.service_tier) catch return;
            }
            var handoff_owned: ?[]u8 = null;
            defer if (handoff_owned) |h| st.a.free(h);
            const turn_prompt: []const u8 = if (!st.injected_handoff and std.mem.indexOf(u8, st.spec.prompt, "<session_handoff") == null) blk: {
                if (st.codexHandoffOpts()) |opts| {
                    handoff_owned = session_handoff.buildInlineHandoffAlloc(st.a, st.daemon, st.spec, st.spec.prompt, opts) catch null;
                    break :blk handoff_owned orelse st.spec.prompt;
                }
                break :blk st.spec.prompt;
            } else st.spec.prompt;
            rb.fieldKey(st.a, &pf, "input") catch return;
            reg.codex.CodexAdapter.appendTurnInputArray(st.a, &rb, turn_prompt, st.spec.attachments) catch return;
            rb.endObject(st.a) catch return;
            rb.endObject(st.a) catch return;
            st.writeLine(rb.bytes());
        }

        fn onLine(ptr: *anyopaque, line: []const u8) void {
            const st: *@This() = @ptrCast(@alignCast(ptr));
            if (st.phase == .done) return;
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            if (trimmed.len == 0 or trimmed[0] != '{') return;

            const parsed = std.json.parseFromSlice(std.json.Value, st.a, trimmed, .{}) catch return;
            defer parsed.deinit();
            if (parsed.value != .object) return;
            const obj = parsed.value.object;

            // Server-initiated request (has both method and id):
            // - `item/tool/requestUserInput`: native interactive Ask Card (blocking or async)
            // - `*requestApproval`: auto-approve in full-access/auto, else interactive Approval Card
            // - `mcpServer/elicitation/request`: interactive Ask/Approval Card
            if (obj.get("method")) |mv| {
                if (mv == .string) {
                    if (obj.get("id")) |id_v| {
                        const id_json = std.json.Stringify.valueAlloc(st.a, id_v, .{}) catch return;
                        defer st.a.free(id_json);
                        if (std.mem.eql(u8, mv.string, "item/tool/requestUserInput")) {
                            st.startRequestUserInput(id_json, obj.get("params"));
                            return;
                        }
                        if (std.mem.eql(u8, mv.string, "item/permissions/requestApproval")) {
                            const po = if (obj.get("params")) |pv| (if (pv == .object) pv.object else null) else null;
                            const perms_json = if (po != null and po.?.get("permissions") != null)
                                (std.json.Stringify.valueAlloc(st.a, po.?.get("permissions").?, .{}) catch (st.a.dupe(u8, "{}") catch return))
                            else
                                (st.a.dupe(u8, "{}") catch return);
                            defer st.a.free(perms_json);
                            const dec: []const u8 = if (st.full_access) "accept" else blk: {
                                const params_json = if (obj.get("params")) |pv|
                                    (std.json.Stringify.valueAlloc(st.a, pv, .{}) catch break :blk "decline")
                                else
                                    (st.a.dupe(u8, "{}") catch break :blk "decline");
                                defer st.a.free(params_json);
                                const raw_dec = promptRuntimeCardAlloc(st.a, st.daemon, st.spec, mv.string, params_json, 300) orelse break :blk "decline";
                                defer st.a.free(raw_dec);
                                if (std.mem.eql(u8, raw_dec, "acceptForSession") or std.mem.eql(u8, raw_dec, "allow_always")) break :blk "acceptForSession";
                                if (std.mem.eql(u8, raw_dec, "accept") or std.mem.eql(u8, raw_dec, "allow") or std.mem.eql(u8, raw_dec, "allow_once")) break :blk "accept";
                                break :blk "decline";
                            };
                            const reply = if (std.mem.eql(u8, dec, "accept") or std.mem.eql(u8, dec, "acceptForSession"))
                                (std.fmt.allocPrint(st.a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"permissions\":{s},\"scope\":\"{s}\"}}}}", .{ id_json, perms_json, if (std.mem.eql(u8, dec, "acceptForSession")) "session" else "turn" }) catch return)
                            else
                                (std.fmt.allocPrint(st.a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"permissions\":{{}},\"scope\":\"turn\"}}}}", .{id_json}) catch return);
                            defer st.a.free(reply);
                            st.writeLine(reply);
                            return;
                        }
                        if (std.mem.indexOf(u8, mv.string, "requestApproval") != null) {
                            const dec: []const u8 = if (st.full_access) "accept" else blk: {
                                const params_json = if (obj.get("params")) |pv|
                                    (std.json.Stringify.valueAlloc(st.a, pv, .{}) catch break :blk "decline")
                                else
                                    (st.a.dupe(u8, "{}") catch break :blk "decline");
                                defer st.a.free(params_json);
                                const raw_dec = promptRuntimeCardAlloc(st.a, st.daemon, st.spec, mv.string, params_json, 300) orelse break :blk "decline";
                                defer st.a.free(raw_dec);
                                if (std.mem.eql(u8, raw_dec, "acceptForSession") or std.mem.eql(u8, raw_dec, "allow_always")) break :blk "acceptForSession";
                                if (std.mem.eql(u8, raw_dec, "accept") or std.mem.eql(u8, raw_dec, "allow") or std.mem.eql(u8, raw_dec, "allow_once")) break :blk "accept";
                                break :blk "decline";
                            };
                            const reply = std.fmt.allocPrint(st.a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"decision\":\"{s}\"}}}}", .{ id_json, dec }) catch return;
                            defer st.a.free(reply);
                            st.writeLine(reply);
                            return;
                        }
                        if (std.mem.eql(u8, mv.string, "mcpServer/elicitation/request")) {
                            const params_json = if (obj.get("params")) |pv|
                                (std.json.Stringify.valueAlloc(st.a, pv, .{}) catch return)
                            else
                                (st.a.dupe(u8, "{}") catch return);
                            defer st.a.free(params_json);
                            const dec_opt = promptRuntimeCardAlloc(st.a, st.daemon, st.spec, "item/tool/requestUserInput", params_json, 300);
                            defer if (dec_opt) |d| st.a.free(d);
                            const reply = if (dec_opt) |dec| blk: {
                                if (std.mem.startsWith(u8, dec, "answer:")) {
                                    break :blk std.fmt.allocPrint(st.a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"action\":\"accept\",\"content\":{s}}}}}", .{ id_json, dec["answer:".len..] }) catch return;
                                }
                                break :blk std.fmt.allocPrint(st.a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"action\":\"decline\"}}}}", .{id_json}) catch return;
                            } else (std.fmt.allocPrint(st.a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"action\":\"cancel\"}}}}", .{id_json}) catch return);
                            defer st.a.free(reply);
                            st.writeLine(reply);
                            return;
                        }
                    }

                    const note = st.usage.notification(obj) orelse return;
                    if (st.phase != .wait_turn and !std.mem.eql(u8, note.method, "thread/tokenUsage/updated")) return;
                    if (std.mem.eql(u8, note.method, "serverRequest/resolved")) {
                        st.handleServerRequestResolved(obj.get("params"));
                        return;
                    }

                    if (std.mem.eql(u8, note.method, "turn/completed")) {
                        st.settlePendingAsksOnTurnComplete();
                    }

                    // Capture turn ID from `turn/started` notification so live `turn/steer` & `turn/interrupt` work immediately.
                    if (std.mem.eql(u8, note.method, "turn/started") and note.turn_id.len > 0) {
                        st.daemon.updateCodexTurnId(st.spec.run_id, note.turn_id);
                    }

                    // Capture fatal non-retrying `error` notification message in case stream ends without `turn/completed`.
                    if (std.mem.eql(u8, note.method, "error")) {
                        if (note.params) |params| {
                            const will_retry = if (params.get("willRetry")) |wr| (wr == .bool and wr.bool) else false;
                            if (!will_retry) {
                                if (extractJsonErrorAlloc(st.a, params)) |emsg| {
                                    if (st.sink.outcome.error_message.len > 0) st.a.free(st.sink.outcome.error_message);
                                    st.sink.outcome.error_message = emsg;
                                }
                            }
                        }
                    }

                    const turn_sink: core.TurnSink = .{ .ctx = st.sink, .emit_fn = LiveSink.onEvent };
                    st.codex_rt.handleNotification(note, turn_sink, &st.usage) catch {};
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
                if (obj.get("result")) |rv| {
                    if (rv == .object) {
                        if (rv.object.get("userAgent")) |uav| {
                            if (uav == .string and uav.string.len > 0) st.supports_inject_items = true;
                        }
                    }
                }
                st.writeLine("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
                st.phase = .wait_thread;
                if (st.spec.provider_id.len > 0) {
                    st.sendThreadOpen("thread/resume", 2, true);
                } else {
                    st.tried_fresh_thread = true;
                    st.sendThreadOpen("thread/start", 2, false);
                }
                return;
            }
            if (st.phase == .wait_thread and (jsonIdEquals(id_val, 2) or jsonIdEquals(id_val, 21) or jsonIdEquals(id_val, 20))) {
                if (extractJsonErrorAlloc(st.a, obj)) |emsg| {
                    if (!st.tried_fresh_thread) {
                        st.a.free(emsg);
                        if (!st.retried_resume and st.spec.provider_id.len > 0) {
                            st.retried_resume = true;
                            // Evict any parked Codex warm process holding the native thread writer lock,
                            // then retry `thread/resume` once before falling back to a fresh thread.
                            _ = warm_pool.evictRuntimeThread("codex", st.spec.thread_id, st.spec.provider_id);
                            st.sendThreadOpen("thread/resume", 21, true);
                            return;
                        }
                        st.tried_fresh_thread = true;
                        st.use_handoff = true;
                        st.usage = .{};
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
                st.usage.thread_id = st.bound_thread_id;
                st.daemon.registerCodexControlWithSplit(st.spec.run_id, st.spec.thread_id, st.spec.epoch, st.io, st.stdin_f, st.bound_thread_id, &st.sink.pending_steer_split);
                if (st.supports_inject_items and std.mem.indexOf(u8, st.spec.prompt, "<session_handoff") == null and st.codexHandoffOpts() != null) {
                    if (st.sendInjectItems()) {
                        st.phase = .wait_inject;
                        return;
                    }
                }
                st.phase = .wait_turn;
                st.sendTurnStart();
                return;
            }
            if (st.phase == .wait_inject and jsonIdEquals(id_val, st.inject_rpc_id)) {
                if (extractJsonErrorAlloc(st.a, obj)) |emsg| {
                    // Older Codex CLI returning -32601 or error falls back cleanly to inline handoff.
                    st.a.free(emsg);
                    st.injected_handoff = false;
                } else {
                    st.injected_handoff = true;
                }
                st.phase = .wait_turn;
                st.sendTurnStart();
                return;
            }
            if (st.phase == .wait_turn and jsonIdEquals(id_val, st.turn_rpc_id)) {
                if (extractJsonErrorAlloc(st.a, obj)) |emsg| {
                    st.sink.outcome.failed = true;
                    st.sink.outcome.error_message = emsg;
                    st.phase = .done;
                    return;
                }
                const turn_id = st.usage.startResponse(obj);
                if (turn_id.len > 0) st.daemon.updateCodexTurnId(st.spec.run_id, turn_id);
            }
        }
    };

    var st: State = .{
        .a = a,
        .io = io,
        .daemon = daemon,
        .lock_guard = lock_guard,
        .stdin_f = stdin_f,
        .codex_rt = &codex_rt,
        .usage = .{ .resumed = spec.provider_id.len > 0, .thread_id = spec.provider_id },
        .spec = spec,
        .effective_model = effective_model,
        .sink = sink,
        .full_access = full_access,
    };
    defer st.deinit();

    if (reused_warm) {
        st.bound_thread_id = try a.dupe(u8, entry.session_id);
        st.turn_rpc_id = entry.next_rpc_id;
        entry.next_rpc_id += 1;
        st.usage.resumed = true;
        st.usage.thread_id = st.bound_thread_id;
        st.lock_guard.upgradeSessionLock("codex", st.bound_thread_id, spec.writer_id, spec.thread_id, spec.run_id, spec.epoch) catch {
            sink.outcome.failed = true;
            sink.outcome.error_message = try a.dupe(u8, "Another writer holds the lock for this Codex session; aborting before turn/start");
            return;
        };
        daemon.registerCodexControlWithSplit(spec.run_id, spec.thread_id, spec.epoch, io, stdin_f, st.bound_thread_id, &sink.pending_steer_split);
        st.phase = .wait_turn;
        st.sendTurnStart();
    }

    var scanner: core.NdjsonScanner = .{};
    defer scanner.deinit(a);
    var buf: [8192]u8 = undefined;
    while (st.phase != .done and !daemon.isRunCancelled(spec.run_id)) {
        const n = stdout_f.readStreaming(io, &.{&buf}) catch break;
        if (n == 0) break;
        try scanner.feed(a, buf[0..n], &st, State.onLine);
    }
    daemon.unregisterCodexControl(spec.run_id);
    if (st.bound_thread_id.len > 0) save_thread_id = a.dupe(u8, st.bound_thread_id) catch &.{};
}

fn containsIgnoreCaseAscii(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn isSafeAgySessionId(sid: []const u8) bool {
    if (sid.len == 0 or sid.len > 128) return false;
    for (sid) |ch| {
        if (ch == '/' or ch == '\\' or ch == 0) return false;
    }
    return std.mem.indexOf(u8, sid, "..") == null;
}

fn stripAgyWarningPrefix(raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const warn_utf8 = "\xe2\x9a\xa0"; // ⚠
    if (!std.mem.startsWith(u8, trimmed, warn_utf8)) return null;
    var rest = trimmed[warn_utf8.len..];
    const vs16 = "\xef\xb8\x8f";
    if (std.mem.startsWith(u8, rest, vs16)) rest = rest[vs16.len..];
    const msg = std.mem.trim(u8, rest, " \t\r\n");
    return if (msg.len > 0) msg else null;
}

fn isAgyWarningBanner(msg: []const u8) bool {
    if (msg.len == 0 or msg.len > 1024) return false;
    for ([_][]const u8{
        "quota",
        "429",
        "resource_exhausted",
        "resource exhausted",
        "rate limit",
        "too many requests",
        "capacity exhausted",
        "credits depleted",
        "usage limit",
        "verification required",
        "verify your account",
        "permission denied",
        "permission_denied",
        "forbidden",
        "403",
        "unauthenticated",
        "not logged in",
        "not signed in",
        "invalid_argument",
        "invalid argument",
        "thought signature",
        "thought_signature",
        "signature",
        "failed_precondition",
        "precondition required",
        "not found",
        "not_found",
        "trajectory",
        "failed to load",
        "failed to construct executor",
        "unknown model key",
        "network issue",
        "error connecting",
        "failed to connect",
        "something went wrong",
        "request failed",
        "stream error",
        "model error",
        "server error",
        "context length exceeded",
        "prompt is too long",
    }) |kw| {
        if (containsIgnoreCaseAscii(msg, kw)) return true;
    }
    return false;
}

fn isAgyNonRecoverableAccountOrQuotaError(msg: []const u8) bool {
    for ([_][]const u8{
        "quota",
        "429",
        "resource_exhausted",
        "resource exhausted",
        "rate limit",
        "too many requests",
        "credits depleted",
        "usage limit",
        "verification required",
        "verify your account",
        "not logged in",
        "not signed in",
        "unauthenticated",
        "you are not logged into",
    }) |kw| {
        if (containsIgnoreCaseAscii(msg, kw)) return true;
    }
    return false;
}

fn isAgyRecoverableSessionError(msg: []const u8) bool {
    if (msg.len == 0) return false;
    if (isAgyNonRecoverableAccountOrQuotaError(msg)) return false;
    for ([_][]const u8{
        "invalid_argument",
        "invalid argument",
        "thought",
        "signature",
        "trajectory",
        "session",
        "conversation",
        "not found",
        "not_found",
        "404",
        "400",
        "bad request",
        "failed_precondition",
        "precondition",
        "permission_denied",
        "permission denied",
        "forbidden",
        "403",
        "corrupt",
        "decrypt",
        "mismatch",
        "account",
        "owner",
        "unauthorized",
        "history",
        "failed to load",
        "cannot load",
    }) |kw| {
        if (containsIgnoreCaseAscii(msg, kw)) return true;
    }
    return false;
}

fn ensureSymlinkPath(io: std.Io, target: []const u8, link_path: []const u8) void {
    if (builtin.os.tag == .windows) return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.cwd().readLink(io, link_path, &buf)) |n| {
        if (std.mem.eql(u8, buf[0..n], target)) return;
        std.Io.Dir.cwd().deleteFile(io, link_path) catch return;
    } else |_| {
        // If a real non-symlink file/dir already exists, leave it intact rather than destroying data.
        if (std.Io.Dir.cwd().statFile(io, link_path, .{})) |_| return else |_| {}
    }
    std.Io.Dir.cwd().symLink(io, target, link_path, .{}) catch {};
}

fn removeSymlinkIfExists(io: std.Io, link_path: []const u8) void {
    if (builtin.os.tag == .windows) return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.cwd().readLink(io, link_path, &buf)) |_| {
        std.Io.Dir.cwd().deleteFile(io, link_path) catch {};
    } else |_| {}
}

fn copyFileIfMissing(a: Allocator, io: std.Io, src: []const u8, dst: []const u8) void {
    if (std.Io.Dir.cwd().statFile(io, dst, .{})) |_| return else |_| {}
    const raw = std.Io.Dir.cwd().readFileAlloc(io, src, a, .limited(128 << 20)) catch return;
    defer a.free(raw);
    if (std.fs.path.dirname(dst)) |parent| {
        std.Io.Dir.cwd().createDirPath(io, parent) catch return;
    }
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dst, .data = raw }) catch {};
}

fn copyDirIfMissing(a: Allocator, io: std.Io, src_dir: []const u8, dst_dir: []const u8) void {
    if (std.Io.Dir.cwd().statFile(io, dst_dir, .{})) |_| return else |_| {}
    var dir = std.Io.Dir.cwd().openDir(io, src_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);
    std.Io.Dir.cwd().createDirPath(io, dst_dir) catch return;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const s_child = std.fs.path.join(a, &.{ src_dir, entry.name }) catch continue;
        defer a.free(s_child);
        const d_child = std.fs.path.join(a, &.{ dst_dir, entry.name }) catch continue;
        defer a.free(d_child);
        switch (entry.kind) {
            .directory => copyDirIfMissing(a, io, s_child, d_child),
            .file => copyFileIfMissing(a, io, s_child, d_child),
            else => {},
        }
    }
}

const AgyProfilePaths = struct {
    gemini_dir: []u8,
    brain_dir: []u8,

    fn deinit(self: *AgyProfilePaths, a: Allocator) void {
        a.free(self.gemini_dir);
        a.free(self.brain_dir);
    }
};

/// Prepare Kephal's shared AGY ACP profile (`<data_dir>/runtime-profiles/agy/acp`) whose
/// mutable session dirs (`conversations`, `brain`, `annotations`, `implicit`,
/// `persistent_terminals`) link into `<data_dir>/runtime-profiles/agy/state`, while OAuth
/// credentials & CLI assets link to `~/.gemini/antigravity-cli`.
/// Also imports a missing session `.db` from `~/.gemini/antigravity-cli/conversations/` into
/// `state/` so conversations created either standalone or under Kephal resume seamlessly.
fn prepareAgyProfileDirAlloc(
    a: Allocator,
    io: std.Io,
    data_dir: []const u8,
    env: *const std.process.Environ.Map,
    provider_id: []const u8,
) !?AgyProfilePaths {
    if (builtin.os.tag == .windows) return null;
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return null;
    const home = env.get("HOME") orelse return null;
    if (home.len == 0) return null;

    const gemini_dir = try std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "agy", "acp" });
    errdefer a.free(gemini_dir);
    const config_dir = try std.fs.path.join(a, &.{ gemini_dir, "config" });
    defer a.free(config_dir);
    const app_dir = try std.fs.path.join(a, &.{ gemini_dir, "antigravity-cli" });
    defer a.free(app_dir);
    const state_root = try std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "agy", "state" });
    defer a.free(state_root);

    std.Io.Dir.cwd().createDirPath(io, config_dir) catch return null;
    std.Io.Dir.cwd().createDirPath(io, app_dir) catch return null;
    std.Io.Dir.cwd().createDirPath(io, state_root) catch return null;

    for ([_][]const u8{ "conversations", "brain", "annotations", "implicit", "persistent_terminals" }) |sub| {
        const target = try std.fs.path.join(a, &.{ state_root, sub });
        defer a.free(target);
        std.Io.Dir.cwd().createDirPath(io, target) catch {};
        const link_p = try std.fs.path.join(a, &.{ app_dir, sub });
        defer a.free(link_p);
        ensureSymlinkPath(io, target, link_p);
    }

    const real_app = try std.fs.path.join(a, &.{ home, ".gemini", "antigravity-cli" });
    defer a.free(real_app);
    for ([_][]const u8{ "antigravity-oauth-token", "installation_id", "bin", "builtin" }) |name| {
        const src = try std.fs.path.join(a, &.{ real_app, name });
        defer a.free(src);
        const dst = try std.fs.path.join(a, &.{ app_dir, name });
        defer a.free(dst);
        if (std.Io.Dir.cwd().statFile(io, src, .{})) |_| {
            ensureSymlinkPath(io, src, dst);
        } else |_| {
            if (std.mem.eql(u8, name, "antigravity-oauth-token")) {
                removeSymlinkIfExists(io, dst);
            }
        }
    }

    // Bridge any existing session saved in `~/.gemini/antigravity-cli` into `state/` when missing.
    if (isSafeAgySessionId(provider_id)) {
        const db_name = try std.fmt.allocPrint(a, "{s}.db", .{provider_id});
        defer a.free(db_name);
        const state_db = try std.fs.path.join(a, &.{ state_root, "conversations", db_name });
        defer a.free(state_db);
        const has_in_state = if (std.Io.Dir.cwd().statFile(io, state_db, .{})) |_| true else |_| false;
        if (!has_in_state) {
            const real_db = try std.fs.path.join(a, &.{ real_app, "conversations", db_name });
            defer a.free(real_db);
            if (std.Io.Dir.cwd().statFile(io, real_db, .{})) |_| {
                copyFileIfMissing(a, io, real_db, state_db);
                for ([_][]const u8{ "-wal", "-shm" }) |sfx| {
                    const s_aux = try std.fmt.allocPrint(a, "{s}{s}", .{ real_db, sfx });
                    defer a.free(s_aux);
                    const d_aux = try std.fmt.allocPrint(a, "{s}{s}", .{ state_db, sfx });
                    defer a.free(d_aux);
                    copyFileIfMissing(a, io, s_aux, d_aux);
                }
                const ann_name = try std.fmt.allocPrint(a, "{s}.pbtxt", .{provider_id});
                defer a.free(ann_name);
                const real_ann = try std.fs.path.join(a, &.{ real_app, "annotations", ann_name });
                defer a.free(real_ann);
                const state_ann = try std.fs.path.join(a, &.{ state_root, "annotations", ann_name });
                defer a.free(state_ann);
                copyFileIfMissing(a, io, real_ann, state_ann);

                const real_brain = try std.fs.path.join(a, &.{ real_app, "brain", provider_id });
                defer a.free(real_brain);
                const state_brain = try std.fs.path.join(a, &.{ state_root, "brain", provider_id });
                defer a.free(state_brain);
                copyDirIfMissing(a, io, real_brain, state_brain);
            } else |_| {}
        }
    }

    const brain_dir = try std.fs.path.join(a, &.{ state_root, "brain" });
    return .{ .gemini_dir = gemini_dir, .brain_dir = brain_dir };
}

/// How a turn gets the earlier conversation of its thread.
pub const ContextPlan = enum {
    /// Resume the runtime session that this thread bound on an earlier turn
    /// (claude --resume, codex thread/resume, pi --session, ACP session/resume).
    resume_session,
    /// New session; the runner adds the Kephal history itself (AGY session/new handoff).
    runner_handoff,
    /// New session for a branch; the first prompt carries the copied Kephal history.
    prompt_handoff,
    /// New session with no earlier conversation to carry.
    fresh,
};

/// A branch never holds the session id of its parent (thread.fork drops it), so it can
/// only resume a session that it bound itself.
pub fn contextPlan(runtime: []const u8, provider_id: []const u8, branch: bool) ContextPlan {
    if (provider_id.len > 0) return .resume_session;
    if (std.ascii.eqlIgnoreCase(runtime, "agy")) return .runner_handoff;
    return if (branch) .prompt_handoff else .fresh;
}

/// Expand explicit `【...】` session references without attaching `<session_handoff>`.
pub fn expandLinkedReferencesAlloc(a: Allocator, daemon: *Daemon, spec: *const LiveTurnSpec) !?[]u8 {
    if (spec.user_offset > spec.prompt.len) return null;
    if (std.mem.indexOf(u8, spec.prompt[spec.user_offset..], "【") == null) return null;
    const io = std.Io.Threaded.global_single_threaded.io();
    daemon.actor_mu.lockUncancelable(io);
    defer daemon.actor_mu.unlock(io);
    return try @import("session_context.zig").expandLocked(a, &daemon.store, spec.thread_id, spec.prompt, spec.user_offset);
}

/// Expand explicit references on new and resumed sessions alike. Any fresh
/// non-AGY turn on a thread with existing history (branch OR cross-agent switch)
/// carries a full structured `<session_handoff>`, and any non-AGY switch-back onto
/// a saved native session carries a token-bounded `<session_handoff mode="delta">`
/// covering only updates since that runtime's last synced watermark.
pub fn buildTurnPromptAlloc(a: Allocator, daemon: *Daemon, spec: *const LiveTurnSpec) !?[]u8 {
    const linked = try expandLinkedReferencesAlloc(a, daemon, spec);
    errdefer if (linked) |prompt| a.free(prompt);
    const base_prompt = linked orelse spec.prompt;
    const user_part = if (spec.user_offset <= spec.prompt.len) spec.prompt[spec.user_offset..] else spec.prompt;
    if (session_handoff.isPureControlSlashCommand(user_part)) return linked;

    const has_mcp = daemon.self_exe.len > 0 and daemon.data_dir.len > 0;
    const plan = contextPlan(spec.runtime, spec.provider_id, spec.branch);
    if (plan == .prompt_handoff or plan == .fresh) {
        if (try session_handoff.buildInlineHandoffAlloc(a, daemon, spec, base_prompt, .{
            .mode = .full,
            .target_context_window = spec.handoff_plan.target_context_window,
            .has_history_mcp = has_mcp,
        })) |h| {
            if (linked) |prompt| a.free(prompt);
            return h;
        }
    } else if (plan == .resume_session and !std.ascii.eqlIgnoreCase(spec.runtime, "agy")) {
        const hplan = if (spec.handoff_plan.mode != .none) spec.handoff_plan else session_handoff.resolvePlan(a, daemon, spec);
        if (hplan.mode == .delta or hplan.mode == .full) {
            if (try session_handoff.buildInlineHandoffAlloc(a, daemon, spec, base_prompt, .{
                .mode = hplan.mode,
                .after_seq = hplan.after_seq,
                .target_context_window = hplan.target_context_window,
                .parked_context_tokens = hplan.parked_context_tokens,
                .has_history_mcp = has_mcp,
            })) |h| {
                if (linked) |prompt| a.free(prompt);
                return h;
            }
        }
    }
    return linked;
}

/// Build a structured, token-bounded `<session_handoff>` prompt from Kephal's persisted
/// SQLite timeline (`timeline` + warm `timeline_chunks` + cold `.karc` archives).
pub fn buildSessionHandoffPromptAlloc(
    a: Allocator,
    daemon: *Daemon,
    spec: *const LiveTurnSpec,
    latest_user_prompt: []const u8,
) !?[]u8 {
    return session_handoff.buildInlineHandoffAlloc(a, daemon, spec, latest_user_prompt, .{
        .mode = .full,
        .target_context_window = spec.handoff_plan.target_context_window,
        .has_history_mcp = daemon.self_exe.len > 0 and daemon.data_dir.len > 0,
    });
}

/// Incremental per-turn tail reader for AGY CLI's `<brain>/<session_id>/.system_generated/logs/transcript.jsonl`.
/// AGY ACP mid-turn `usage_update` notifications only carry `{used, size}` (context window occupancy)
/// and defer token/cache spend until `session/prompt` returns. Polling newly appended `PLANNER_RESPONSE`
/// lines provides real-time input, output, and cache-read telemetry during long multi-step turns (and
/// preserves real usage even if a turn is interrupted mid-way).
const AgyTranscriptUsageTail = struct {
    a: Allocator,
    path: []u8 = &.{},
    offset: u64 = 0,
    carry: std.ArrayList(u8) = .empty,
    live_input: i64 = 0,
    live_output: i64 = 0,
    live_cache_read: i64 = 0,
    live_context: i64 = 0,

    const StepUsage = struct {
        type: []const u8 = "",
        input_tokens: i64 = 0,
        cache_read_tokens: i64 = 0,
        output_tokens: i64 = 0,
    };

    fn deinit(self: *AgyTranscriptUsageTail) void {
        if (self.path.len > 0) self.a.free(self.path);
        self.carry.deinit(self.a);
        self.* = .{ .a = self.a };
    }

    fn beginTurn(self: *AgyTranscriptUsageTail, io: std.Io, brain_dir: []const u8, session_id: []const u8) void {
        if (self.path.len > 0) {
            self.a.free(self.path);
            self.path = &.{};
        }
        self.carry.clearRetainingCapacity();
        self.offset = 0;
        self.live_input = 0;
        self.live_output = 0;
        self.live_cache_read = 0;
        self.live_context = 0;
        if (brain_dir.len == 0 or !isSafeAgySessionId(session_id)) return;
        self.path = std.fs.path.join(self.a, &.{ brain_dir, session_id, ".system_generated", "logs", "transcript.jsonl" }) catch return;
        if (std.Io.Dir.cwd().statFile(io, self.path, .{})) |st| {
            self.offset = st.size;
        } else |_| {
            self.offset = 0;
        }
    }

    fn parseLine(self: *AgyTranscriptUsageTail, raw_line: []const u8) bool {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0 or std.mem.indexOf(u8, line, "\"PLANNER_RESPONSE\"") == null) return false;
        if (std.mem.indexOf(u8, line, "\"input_tokens\"") == null and
            std.mem.indexOf(u8, line, "\"cache_read_tokens\"") == null and
            std.mem.indexOf(u8, line, "\"output_tokens\"") == null) return false;
        const parsed = std.json.parseFromSlice(StepUsage, self.a, line, .{ .ignore_unknown_fields = true }) catch return false;
        defer parsed.deinit();
        if (!std.mem.eql(u8, parsed.value.type, "PLANNER_RESPONSE")) return false;
        const inp = @max(0, parsed.value.input_tokens);
        const cr = @max(0, parsed.value.cache_read_tokens);
        const out_t = @max(0, parsed.value.output_tokens);
        if (inp == 0 and cr == 0 and out_t == 0) return false;
        self.live_input +|= inp;
        self.live_cache_read +|= cr;
        self.live_output +|= out_t;
        if (inp +| cr > 0) self.live_context = inp +| cr;
        return true;
    }

    fn poll(self: *AgyTranscriptUsageTail, io: std.Io, include_context: bool) ?core.TurnEvent {
        if (self.path.len == 0) return null;
        const file = std.Io.Dir.cwd().openFile(io, self.path, .{}) catch return null;
        defer file.close(io);
        const st = file.stat(io) catch return null;
        if (st.size < self.offset) {
            self.offset = 0;
            self.carry.clearRetainingCapacity();
        }
        if (st.size <= self.offset) return null;
        const unread = st.size - self.offset;
        const to_read: usize = @intCast(@min(unread, @as(u64, 4 * 1024 * 1024)));
        const chunk = self.a.alloc(u8, to_read) catch return null;
        defer self.a.free(chunk);
        const got = file.readPositionalAll(io, chunk, self.offset) catch return null;
        if (got == 0) return null;
        self.offset += got;

        var updated = false;
        var start: usize = 0;
        const data = chunk[0..got];
        while (start < data.len) {
            if (std.mem.indexOfScalarPos(u8, data, start, '\n')) |nl| {
                const piece = data[start..nl];
                if (self.carry.items.len > 0) {
                    if (self.carry.items.len + piece.len <= 2 * 1024 * 1024) {
                        self.carry.appendSlice(self.a, piece) catch {};
                        if (self.parseLine(self.carry.items)) updated = true;
                    }
                    self.carry.clearRetainingCapacity();
                } else {
                    if (self.parseLine(piece)) updated = true;
                }
                start = nl + 1;
            } else {
                const tail = data[start..];
                if (self.carry.items.len + tail.len <= 2 * 1024 * 1024) {
                    self.carry.appendSlice(self.a, tail) catch {};
                } else {
                    self.carry.clearRetainingCapacity();
                }
                break;
            }
        }
        if (!updated) return null;
        const total = self.live_input +| self.live_cache_read +| self.live_output;
        if (total <= 0) return null;
        return .{
            .kind = .usage,
            .input_tokens = self.live_input,
            .output_tokens = self.live_output,
            .cache_read_tokens = self.live_cache_read,
            .cache_write_tokens = 0,
            .total_tokens = total,
            .cache_known = true,
            .context_tokens = if (include_context) self.live_context else 0,
        };
    }
};

fn resolveAgyBrainDirAlloc(a: Allocator, data_dir: []const u8) ?[]u8 {
    var env = buildChildEnv(a) catch return null;
    defer env.deinit();
    if (env.get("KEPHAL_AGY_BRAIN_DIR")) |ov| {
        if (ov.len > 0) return a.dupe(u8, ov) catch null;
    }
    if (builtin.os.tag != .windows and data_dir.len > 0 and !std.mem.eql(u8, data_dir, ":memory:")) {
        return std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "agy", "state", "brain" }) catch null;
    }
    const home = env.get("USERPROFILE") orelse env.get("HOME") orelse return null;
    if (home.len == 0) return null;
    return std.fs.path.join(a, &.{ home, ".gemini", "antigravity-cli", "brain" }) catch null;
}

/// Drive a live AGY ACP (`agy acp`) turn via standalone fallback ACP JSON-RPC 2.0 handshake.
fn runAgyLive(a: Allocator, daemon: *Daemon, spec: *const LiveTurnSpec, exe: []const u8, sink: *LiveSink) !void {
    const io = @import("../workspace/workspace.zig").sharedProcIo();
    const cua_enabled = blk: {
        if (daemon.snapshotSettingsJsonAlloc()) |settings_snap| {
            defer daemon.allocator.free(settings_snap);
            break :blk computerUseEnabledFromSettings(a, settings_snap);
        } else |_| break :blk false;
    };

    const pool_key = try std.fmt.allocPrint(a, "agy\x00{s}\x00{s}\x00{s}\x00{s}\x00{d}", .{ agent_sandbox.poolExe(spec.sandbox, exe), spec.cwd, spec.thread_id, spec.permission_mode, @intFromBool(cua_enabled) });
    defer a.free(pool_key);

    var reused_warm = false;
    var entry: *warm_pool.WarmEntry = blk: {
        if (!spec.branch) {
            if (warm_pool.acquire(pool_key)) |warm| {
                if (warm.session_id.len > 0 and (spec.provider_id.len == 0 or std.mem.eql(u8, warm.session_id, spec.provider_id))) {
                    reused_warm = true;
                    break :blk warm;
                }
                warm.killAndDestroy();
            }
        }
        var env = try buildChildEnv(a);
        defer env.deinit();
        _ = env.swapRemove("CLAUDECODE");
        _ = env.swapRemove("CODEX_THREAD_ID");
        warm_pool.applyFastStartupEnv(&env);
        try env.put("PYTHONUTF8", "1");
        try env.put("PYTHONIOENCODING", "utf-8");

        var profile = try prepareAgyProfileDirAlloc(a, io, daemon.data_dir, &env, spec.provider_id);
        defer if (profile) |*p| p.deinit(a);
        if (profile) |p| {
            try env.put("KEPHAL_AGY_BRAIN_DIR", p.brain_dir);
            if (std.fs.path.join(a, &.{ p.gemini_dir, "config" })) |cfg_dir| {
                defer a.free(cfg_dir);
                syncAgyDesktopGuardHooksFile(a, io, cfg_dir, daemon.self_exe, cua_enabled);
            } else |_| {}
        }

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        try argv.appendSlice(a, &.{ exe, "acp" });
        if (profile) |p| {
            try argv.appendSlice(a, &.{ "--gemini-dir", p.gemini_dir });
        }
        if (spec.permission_mode.len == 0 or std.mem.eql(u8, spec.permission_mode, "full-access")) {
            try argv.append(a, "--dangerously-skip-permissions");
        }

        var child = try std.process.spawn(io, .{
            .argv = try agent_sandbox.wrapArgv(spec.sandbox, argv.items, &env),
            .cwd = if (spec.cwd.len > 0) .{ .path = spec.cwd } else .inherit,
            .environ_map = &env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = thread_lock.child_pgid,
            .create_no_window = true,
        });
        const err_f = child.stderr;
        child.stderr = null;
        break :blk try warm_pool.createEntry(pool_key, child, err_f);
    };
    if (entry.child.id) |pid| daemon.registerActivePid(spec.run_id, pid);

    var save_session_id: []u8 = &.{};
    defer if (save_session_id.len > 0) a.free(save_session_id);
    defer {
        daemon.unregisterCodexControl(spec.run_id);
        daemon.unregisterActivePid(spec.run_id);
        if (sink.outcome.completed and !sink.outcome.failed and !daemon.isRunCancelled(spec.run_id) and save_session_id.len > 0) {
            warm_pool.WarmEntry.setStr(&entry.session_id, save_session_id);
            warm_pool.WarmEntry.setStr(&entry.active_model, spec.model);
            warm_pool.WarmEntry.setStr(&entry.active_effort, spec.effort);
            warm_pool.release(entry);
        } else {
            const group_pid = entry.child.id;
            if (!sink.outcome.completed and !sink.outcome.failed and sink.outcome.error_message.len == 0) {
                if (entry.stderr) |se| {
                    const detail = se.copySummaryAlloc(a);
                    if (detail.len > 0) sink.outcome.error_message = detail else a.free(detail);
                }
            }
            entry.killAndDestroy();
            if (group_pid) |gp| if (daemon.isRunCancelled(spec.run_id)) thread_lock.killCancelledGroup(gp);
        }
    }

    var acp_rt = try reg.acp.AcpAdapter.init(a, exe);
    defer acp_rt.deinit();

    const stdin_f = &(entry.child.stdin orelse return error.MissingStdin);
    const stdout_f = &(entry.child.stdout orelse return error.MissingStdout);

    if (!reused_warm) {
        try writeJsonLine(io, stdin_f, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{\"fs\":{\"readTextFile\":false,\"writeTextFile\":false},\"terminal\":false},\"clientInfo\":{\"name\":\"kephal\",\"title\":\"Kephal\"}}}");
    }

    const State = struct {
        a: Allocator,
        io: std.Io,
        daemon: *Daemon,
        stdin_f: *std.Io.File,
        acp_rt: *reg.acp.AcpAdapter,
        spec: *const LiveTurnSpec,
        sink: *LiveSink,
        phase: enum { wait_init, wait_session, wait_model, wait_effort, wait_prompt, done } = .wait_init,
        tried_load: bool = false,
        tried_fresh: bool = false,
        use_handoff: bool = false,
        use_delta_handoff: bool = false,
        config_rpc_id: i64 = 3,
        prompt_rpc_id: i64 = 5,
        in_flight: std.atomic.Value(i32) = .init(0),
        session_id: []u8 = &.{},
        held_warning_raw: std.ArrayList(u8) = .empty,
        held_warning_msg: []u8 = &.{},
        mcp_json: []const u8 = "[]",
        brain_dir: []const u8 = "",
        transcript_tail: AgyTranscriptUsageTail,
        steered_input: i64 = 0,
        steered_output: i64 = 0,
        steered_cache_read: i64 = 0,
        steered_cache_write: i64 = 0,
        steered_total: i64 = 0,

        fn deinit(st: *@This()) void {
            st.transcript_tail.deinit();
            if (st.session_id.len > 0) st.a.free(st.session_id);
            st.held_warning_raw.deinit(st.a);
            if (st.held_warning_msg.len > 0) st.a.free(st.held_warning_msg);
        }

        fn pollTranscriptUsage(st: *@This()) void {
            if (st.transcript_tail.poll(st.io, st.sink.usage_context_tokens == 0)) |uev| {
                LiveSink.onEvent(st.sink, uev);
            }
        }

        fn clearHeldWarning(st: *@This()) void {
            st.held_warning_raw.clearRetainingCapacity();
            if (st.held_warning_msg.len > 0) {
                st.a.free(st.held_warning_msg);
                st.held_warning_msg = &.{};
            }
        }

        fn flushHeldWarning(st: *@This()) void {
            if (st.held_warning_raw.items.len == 0) return;
            LiveSink.onEvent(st.sink, .{ .kind = .text_delta, .text = st.held_warning_raw.items });
            st.clearHeldWarning();
        }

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
            rb.fieldRaw(st.a, &pf, "mcpServers", st.mcp_json) catch return;
            rb.endObject(st.a) catch return;
            rb.endObject(st.a) catch return;
            writeJsonLine(st.io, st.stdin_f, rb.bytes()) catch {};
        }

        fn sendConfigOption(st: *@This(), rpc_id: i64, config_id: []const u8, value: []const u8) void {
            var rb: shared.json_raw.RawBuilder = .{};
            defer rb.deinit(st.a);
            var f = true;
            rb.beginObject(st.a) catch return;
            rb.fieldString(st.a, &f, "jsonrpc", "2.0") catch return;
            rb.fieldInt(st.a, &f, "id", rpc_id) catch return;
            rb.fieldString(st.a, &f, "method", "session/set_config_option") catch return;
            rb.fieldKey(st.a, &f, "params") catch return;
            var pf = true;
            rb.beginObject(st.a) catch return;
            rb.fieldString(st.a, &pf, "sessionId", st.session_id) catch return;
            rb.fieldString(st.a, &pf, "configId", config_id) catch return;
            rb.fieldString(st.a, &pf, "value", value) catch return;
            rb.endObject(st.a) catch return;
            rb.endObject(st.a) catch return;
            writeJsonLine(st.io, st.stdin_f, rb.bytes()) catch {};
        }

        fn sendPrompt(st: *@This()) void {
            const base_text = if (std.mem.trim(u8, st.spec.prompt, " \t\r\n").len == 0 and st.spec.attachments.len > 0)
                "Please inspect the attachments."
            else
                st.spec.prompt;
            const full_prompt = core.appendAttachmentPathsAlloc(st.a, base_text, st.spec.attachments) catch return;
            defer st.a.free(full_prompt);
            var handoff_owned: ?[]u8 = null;
            defer if (handoff_owned) |h| st.a.free(h);
            const final_prompt: []const u8 = if ((st.use_handoff or st.use_delta_handoff) and std.mem.indexOf(u8, full_prompt, "<session_handoff") == null) blk: {
                const has_mcp = st.daemon.self_exe.len > 0 and st.daemon.data_dir.len > 0;
                const opts: session_handoff.BuildOptions = if (st.use_handoff) .{
                    .mode = .full,
                    .target_context_window = st.spec.handoff_plan.target_context_window,
                    .has_history_mcp = has_mcp,
                } else .{
                    .mode = .delta,
                    .after_seq = st.spec.handoff_plan.after_seq,
                    .target_context_window = st.spec.handoff_plan.target_context_window,
                    .parked_context_tokens = st.spec.handoff_plan.parked_context_tokens,
                    .has_history_mcp = has_mcp,
                };
                handoff_owned = session_handoff.buildInlineHandoffAlloc(st.a, st.daemon, st.spec, full_prompt, opts) catch null;
                break :blk handoff_owned orelse full_prompt;
            } else full_prompt;
            const req = st.acp_rt.buildPromptRequestAlloc(st.prompt_rpc_id, st.session_id, final_prompt) catch return;
            defer st.a.free(req);
            st.in_flight.store(1, .release);
            st.daemon.registerAgyControl(
                st.spec.run_id,
                st.spec.thread_id,
                st.spec.epoch,
                st.io,
                st.stdin_f,
                st.session_id,
                &st.in_flight,
                &st.sink.pending_steer_split,
            );
            st.transcript_tail.beginTurn(st.io, st.brain_dir, st.session_id);
            st.phase = .wait_prompt;
            writeJsonLine(st.io, st.stdin_f, req) catch {
                st.in_flight.store(0, .release);
            };
        }

        fn startFreshSessionFallback(st: *@This()) void {
            st.clearHeldWarning();
            if (st.session_id.len > 0) {
                st.a.free(st.session_id);
                st.session_id = &.{};
            }
            st.tried_fresh = true;
            st.use_handoff = true;
            st.use_delta_handoff = false;
            st.config_rpc_id = 30;
            st.prompt_rpc_id = 50;
            st.phase = .wait_session;
            st.sendSessionOpen("session/new", 20, false);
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
                            const pv_obj = if (obj.get("params")) |pv| (if (pv == .object) pv.object else null) else null;
                            const opts = if (pv_obj) |po| po.get("options") else null;
                            const tool_obj = if (pv_obj) |po| (if (po.get("toolCall")) |tc| (if (tc == .object) tc.object else null) else null) else null;
                            const pkind = jsonObjStr(tool_obj, "kind");
                            const full_or_auto = st.spec.permission_mode.len == 0 or opencode.autoDecision(st.spec.permission_mode, pkind) != null;
                            const decision: core.ApprovalDecision = if (full_or_auto) .allow_once else blk: {
                                const sum_json = if (pv_obj) |po| (std.json.Stringify.valueAlloc(st.a, std.json.Value{ .object = po }, .{}) catch break :blk .deny) else (st.a.dupe(u8, "{}") catch break :blk .deny);
                                defer st.a.free(sum_json);
                                const raw_dec = promptRuntimeCardAlloc(st.a, st.daemon, st.spec, "session/request_permission", sum_json, 300) orelse break :blk .deny;
                                defer st.a.free(raw_dec);
                                if (std.mem.eql(u8, raw_dec, "allow_always") or std.mem.eql(u8, raw_dec, "acceptForSession")) break :blk .allow_always;
                                if (std.mem.eql(u8, raw_dec, "allow") or std.mem.eql(u8, raw_dec, "allow_once") or std.mem.eql(u8, raw_dec, "accept")) break :blk .allow_once;
                                break :blk .deny;
                            };
                            const picked: []const u8 = blk: {
                                const o = opts orelse break :blk "";
                                if (o != .array) break :blk "";
                                const want: []const []const u8 = switch (decision) {
                                    .allow_once => &.{ "allow_once", "allow_always" },
                                    .allow_always => &.{ "allow_always", "allow_once" },
                                    else => &.{ "reject_once", "reject_always" },
                                };
                                for (want) |wk| {
                                    for (o.array.items) |it| {
                                        if (it != .object) continue;
                                        if (std.mem.eql(u8, jsonObjStr(it.object, "kind"), wk)) {
                                            const oid = jsonObjStr(it.object, "optionId");
                                            if (oid.len > 0) break :blk oid;
                                        }
                                    }
                                }
                                break :blk "";
                            };
                            const opt_id: []const u8 = if (picked.len > 0) picked else if (decision == .deny) "reject_once" else "allow_once";
                            const reply = std.fmt.allocPrint(st.a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"outcome\":{{\"outcome\":\"selected\",\"optionId\":\"{s}\"}}}}}}", .{ id_json, opt_id }) catch return;
                            defer st.a.free(reply);
                            writeJsonLine(st.io, st.stdin_f, reply) catch {};
                            return;
                        }
                    }
                    if (std.mem.eql(u8, mv.string, "session/request_user_input") or
                        std.mem.eql(u8, mv.string, "session/ask_question") or
                        std.mem.eql(u8, mv.string, "ask_question") or
                        std.mem.eql(u8, mv.string, "item/tool/requestUserInput"))
                    {
                        if (obj.get("id")) |id_v| {
                            const id_json = std.json.Stringify.valueAlloc(st.a, id_v, .{}) catch return;
                            defer st.a.free(id_json);
                            const pv_obj = if (obj.get("params")) |pv| (if (pv == .object) pv.object else null) else null;
                            const norm_opt = normalizeRuntimeQuestionsAlloc(st.a, pv_obj) catch null;
                            defer if (norm_opt) |ns| st.a.free(ns);
                            const reply = if (norm_opt) |sum_json| blk: {
                                const dec_opt = promptRuntimeCardAlloc(st.a, st.daemon, st.spec, "item/tool/requestUserInput", sum_json, 600);
                                defer if (dec_opt) |d| st.a.free(d);
                                if (dec_opt != null and std.mem.startsWith(u8, dec_opt.?, "answer:")) {
                                    const answers_json = formatCodexUserInputAnswersAlloc(st.a, dec_opt) catch break :blk (std.fmt.allocPrint(st.a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"answers\":{{}},\"cancelled\":true}}}}", .{id_json}) catch return);
                                    defer st.a.free(answers_json);
                                    break :blk std.fmt.allocPrint(st.a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"answers\":{s}}}}}", .{ id_json, answers_json }) catch return;
                                }
                                break :blk std.fmt.allocPrint(st.a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"answers\":{{}},\"cancelled\":true}}}}", .{id_json}) catch return;
                            } else (std.fmt.allocPrint(st.a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"answers\":{{}},\"cancelled\":true}}}}", .{id_json}) catch return);
                            defer st.a.free(reply);
                            writeJsonLine(st.io, st.stdin_f, reply) catch {};
                            return;
                        }
                    }
                    // Ignore session/update replay notifications while opening/loading a session so
                    // `session/load` history replay is never duplicated into Kephal's live timeline.
                    if (st.phase != .wait_prompt) return;

                    var poll_transcript = false;
                    if (std.mem.eql(u8, mv.string, "session/update")) {
                        if (obj.get("params")) |pv| {
                            if (pv == .object) {
                                if (pv.object.get("update")) |uv| {
                                    if (uv == .object) {
                                        const kind = if (uv.object.get("sessionUpdate")) |kv| (if (kv == .string) kv.string else "") else "";
                                        if (std.mem.eql(u8, kind, "usage_update") or std.mem.eql(u8, kind, "tool_call")) {
                                            poll_transcript = true;
                                        }
                                        if (std.mem.eql(u8, kind, "agent_message_chunk")) {
                                            const txt = if (uv.object.get("content")) |cv|
                                                (if (cv == .object) (if (cv.object.get("text")) |tv| (if (tv == .string) tv.string else "") else "") else "")
                                            else
                                                "";
                                            if (txt.len == 0) return;
                                            if (st.held_warning_raw.items.len > 0 and std.mem.trim(u8, txt, " \t\r\n").len == 0) {
                                                st.held_warning_raw.appendSlice(st.a, txt) catch {};
                                                return;
                                            }
                                            st.flushHeldWarning();
                                            if (stripAgyWarningPrefix(txt)) |wmsg| {
                                                if (isAgyWarningBanner(wmsg)) {
                                                    st.held_warning_raw.appendSlice(st.a, txt) catch {};
                                                    st.held_warning_msg = st.a.dupe(u8, wmsg) catch &.{};
                                                    return;
                                                }
                                            }
                                        } else if (std.mem.eql(u8, kind, "agent_thought_chunk") or
                                            std.mem.eql(u8, kind, "tool_call") or
                                            std.mem.eql(u8, kind, "tool_call_update") or
                                            std.mem.eql(u8, kind, "plan"))
                                        {
                                            st.flushHeldWarning();
                                        }
                                    }
                                }
                            }
                        }
                    }
                    const turn_sink: core.TurnSink = .{ .ctx = st.sink, .emit_fn = LiveSink.onEvent };
                    st.acp_rt.handleAcpLine(trimmed, turn_sink) catch {};
                    if (poll_transcript) st.pollTranscriptUsage();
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
                    st.use_handoff = true;
                    st.sendSessionOpen("session/new", 20, false);
                }
                return;
            }
            if (st.phase == .wait_session and (jsonIdEquals(id_val, 2) or jsonIdEquals(id_val, 21) or jsonIdEquals(id_val, 20))) {
                if (extractJsonErrorAlloc(st.a, obj)) |emsg| {
                    if (jsonIdEquals(id_val, 2) and !st.tried_load and st.spec.provider_id.len > 0) {
                        st.a.free(emsg);
                        st.tried_load = true;
                        st.sendSessionOpen("session/load", 21, true);
                        return;
                    }
                    if (!st.tried_fresh) {
                        st.a.free(emsg);
                        st.startFreshSessionFallback();
                        return;
                    }
                    st.sink.outcome.failed = true;
                    st.sink.outcome.error_message = emsg;
                    st.phase = .done;
                    return;
                }
                if (st.session_id.len > 0) {
                    st.a.free(st.session_id);
                    st.session_id = &.{};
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
                if (st.session_id.len == 0 and !st.tried_fresh and st.spec.provider_id.len > 0) {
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
                    st.phase = .wait_model;
                    st.sendConfigOption(st.config_rpc_id, "model", st.spec.model);
                } else if (st.spec.effort.len > 0) {
                    st.phase = .wait_effort;
                    st.sendConfigOption(st.config_rpc_id + 1, "thought_level", st.spec.effort);
                } else {
                    st.sendPrompt();
                }
                return;
            }
            if (st.phase == .wait_model and jsonIdEquals(id_val, st.config_rpc_id)) {
                if (st.spec.effort.len > 0) {
                    st.phase = .wait_effort;
                    st.sendConfigOption(st.config_rpc_id + 1, "thought_level", st.spec.effort);
                } else {
                    st.sendPrompt();
                }
                return;
            }
            if (st.phase == .wait_effort and jsonIdEquals(id_val, st.config_rpc_id + 1)) {
                st.sendPrompt();
                return;
            }
            if (st.phase == .wait_prompt and isAgyPromptResponseId(id_val, st.prompt_rpc_id)) {
                const is_steer_resp = !jsonIdEquals(id_val, st.prompt_rpc_id);
                const remaining = st.in_flight.fetchSub(1, .acq_rel) - 1;
                var err_msg = extractJsonErrorAlloc(st.a, obj);
                if (err_msg == null and st.held_warning_msg.len > 0) {
                    var stop_reason: []const u8 = "";
                    if (obj.get("result")) |rv| {
                        if (rv == .object) {
                            if (rv.object.get("stopReason")) |sv| {
                                if (sv == .string) stop_reason = sv.string;
                            }
                        }
                    }
                    if (stop_reason.len == 0 or std.mem.eql(u8, stop_reason, "end_turn")) {
                        err_msg = st.a.dupe(u8, st.held_warning_msg) catch null;
                        st.clearHeldWarning();
                    }
                }
                if (remaining > 0) {
                    // Superseded initial prompt (or earlier steer) finished while a newer
                    // steering prompt is still streaming — preserve its reported usage and stay alive!
                    if (err_msg) |emsg| st.a.free(emsg) else {
                        if (obj.get("result")) |rv| if (rv == .object) {
                            if (rv.object.get("usage")) |uv| if (uv == .object) {
                                if (reg.acp.extractUsageEvent(uv.object)) |uev| {
                                    st.steered_input +|= uev.input_tokens;
                                    st.steered_output +|= uev.output_tokens;
                                    st.steered_cache_read +|= uev.cache_read_tokens;
                                    st.steered_cache_write +|= uev.cache_write_tokens;
                                    st.steered_total +|= uev.total_tokens;
                                }
                            };
                        };
                    }
                    return;
                }
                if (err_msg) |emsg| {
                    if (!is_steer_resp and !st.tried_fresh and st.sink.outcome.text_bytes == 0 and st.sink.outcome.tool_events == 0 and isAgyRecoverableSessionError(emsg)) {
                        st.a.free(emsg);
                        st.startFreshSessionFallback();
                        return;
                    }
                    st.pollTranscriptUsage();
                    st.sink.outcome.failed = true;
                    st.sink.outcome.error_message = emsg;
                } else {
                    var got_result_usage = false;
                    if (obj.get("result")) |rv| if (rv == .object) {
                        if (rv.object.get("usage")) |uv| if (uv == .object) {
                            if (reg.acp.extractUsageEvent(uv.object)) |uev_raw| {
                                var uev = uev_raw;
                                uev.input_tokens +|= st.steered_input;
                                uev.output_tokens +|= st.steered_output;
                                uev.cache_read_tokens +|= st.steered_cache_read;
                                uev.cache_write_tokens +|= st.steered_cache_write;
                                uev.total_tokens +|= st.steered_total;
                                LiveSink.onEvent(st.sink, uev);
                                got_result_usage = true;
                            }
                        };
                    };
                    if (!got_result_usage) st.pollTranscriptUsage();
                    st.flushHeldWarning();
                    LiveSink.onEvent(st.sink, .{ .kind = .completed });
                }
                st.phase = .done;
            }
        }
    };

    var agy_grant_raw: [32]u8 = undefined;
    io.randomSecure(&agy_grant_raw) catch {};
    const agy_grant = std.fmt.bytesToHex(agy_grant_raw, .lower);
    const agy_mcp_json: ?[]u8 = if (daemon.self_exe.len > 0 and daemon.data_dir.len > 0)
        try reg.acp.mcpServersJsonAlloc(a, daemon.self_exe, daemon.data_dir, spec.thread_id, &agy_grant)
    else
        null;
    defer if (agy_mcp_json) |mj| a.free(mj);

    const agy_brain_dir = resolveAgyBrainDirAlloc(a, daemon.data_dir);
    defer if (agy_brain_dir) |bd| a.free(bd);

    var st: State = .{
        .a = a,
        .io = io,
        .daemon = daemon,
        .stdin_f = stdin_f,
        .acp_rt = &acp_rt,
        .spec = spec,
        .sink = sink,
        .use_delta_handoff = spec.handoff_plan.mode == .delta and spec.provider_id.len > 0,
        .mcp_json = agy_mcp_json orelse "[]",
        .brain_dir = agy_brain_dir orelse "",
        .transcript_tail = .{ .a = a },
    };
    defer st.deinit();
    if (reused_warm) {
        st.session_id = try a.dupe(u8, entry.session_id);
        st.config_rpc_id = entry.next_rpc_id;
        st.prompt_rpc_id = entry.next_rpc_id + 10;
        entry.next_rpc_id += 20;
        // Skip spawn, initialize, AND the ~2.7s `session/new`!
        const same_model = std.mem.eql(u8, entry.active_model, spec.model);
        const same_effort = std.mem.eql(u8, entry.active_effort, spec.effort);
        if (same_model and same_effort) {
            st.sendPrompt();
        } else if (!same_model and spec.model.len > 0) {
            st.sendConfigOption(st.config_rpc_id, "model", spec.model);
            st.phase = .wait_model;
        } else if (!same_effort and spec.effort.len > 0) {
            st.sendConfigOption(st.config_rpc_id + 1, "reasoning_effort", spec.effort);
            st.phase = .wait_effort;
        } else {
            st.sendPrompt();
        }
    }
    var scanner: core.NdjsonScanner = .{};
    defer scanner.deinit(a);
    var buf: [8192]u8 = undefined;
    while (st.phase != .done and !daemon.isRunCancelled(spec.run_id)) {
        const n = stdout_f.readStreaming(io, &.{&buf}) catch break;
        if (n == 0) break;
        try scanner.feed(a, buf[0..n], &st, State.onLine);
    }
    if (st.phase != .done) st.pollTranscriptUsage();
    if (st.session_id.len > 0) save_session_id = a.dupe(u8, st.session_id) catch &.{};
}

fn opencodeJsonInt(v: ?std.json.Value) i64 {
    const val = v orelse return 0;
    return switch (val) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

/// Minimal HTTP/1.1 request helper against local `opencode serve` (`127.0.0.1:<port>`).
/// Connects directly over loopback TCP so system HTTP proxies never intercept local traffic.
fn opencodeHttpReq(
    a: Allocator,
    io: std.Io,
    port: u16,
    method: []const u8,
    path: []const u8,
    basic: []const u8,
    body: ?[]const u8,
) !struct { status: u16, body: []u8 } {
    const addr = std.Io.net.IpAddress{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(a);
    try req.appendSlice(a, method);
    try req.append(a, ' ');
    try req.appendSlice(a, path);
    try req.appendSlice(a, " HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n");
    try req.appendSlice(a, "Authorization: Basic ");
    try req.appendSlice(a, basic);
    try req.appendSlice(a, "\r\n");
    if (body) |b| {
        var len_buf: [32]u8 = undefined;
        const len_s = try std.fmt.bufPrint(&len_buf, "{d}", .{b.len});
        try req.appendSlice(a, "Content-Type: application/json\r\nContent-Length: ");
        try req.appendSlice(a, len_s);
        try req.appendSlice(a, "\r\n\r\n");
        try req.appendSlice(a, b);
    } else {
        try req.appendSlice(a, "\r\n");
    }

    var wbuf: [4096]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(req.items);
    try w.interface.flush();

    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(a);
    var rbuf: [4096]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var tmp: [4096]u8 = undefined;
    while (true) {
        const n = r.interface.readSliceShort(&tmp) catch break;
        if (n == 0) break;
        try raw.appendSlice(a, tmp[0..n]);
        if (raw.items.len > 4 * 1024 * 1024) break;
    }

    const sep = std.mem.indexOf(u8, raw.items, "\r\n\r\n") orelse return .{ .status = 0, .body = try a.dupe(u8, "") };
    const head = raw.items[0..sep];
    const rest = raw.items[sep + 4 ..];
    var status: u16 = 0;
    if (std.mem.indexOfScalar(u8, head, ' ')) |sp1| {
        const after = head[sp1 + 1 ..];
        if (after.len >= 3) status = std.fmt.parseUnsigned(u16, after[0..3], 10) catch 0;
    }
    if (std.ascii.findIgnoreCase(head, "transfer-encoding: chunked") != null) {
        var dec: std.ArrayList(u8) = .empty;
        errdefer dec.deinit(a);
        var pos: usize = 0;
        while (pos < rest.len) {
            const crlf = std.mem.indexOfPos(u8, rest, pos, "\r\n") orelse break;
            const hex_s = std.mem.trim(u8, rest[pos..crlf], " \t");
            const semi = std.mem.indexOfScalar(u8, hex_s, ';') orelse hex_s.len;
            const sz = std.fmt.parseUnsigned(usize, hex_s[0..semi], 16) catch break;
            pos = crlf + 2;
            if (sz == 0) break;
            const take = @min(sz, rest.len - pos);
            try dec.appendSlice(a, rest[pos .. pos + take]);
            pos += take;
            if (pos + 2 <= rest.len and rest[pos] == '\r' and rest[pos + 1] == '\n') pos += 2;
        }
        return .{ .status = status, .body = try dec.toOwnedSlice(a) };
    }
    return .{ .status = status, .body = try a.dupe(u8, rest) };
}

/// Drive a live OpenCode turn natively over `opencode serve` (HTTP/1.1 + SSE app-server).
fn runOpenCodeLive(a: Allocator, daemon: *Daemon, spec: *const LiveTurnSpec, exe: []const u8, sink: *LiveSink) !void {
    const io = @import("../workspace/workspace.zig").sharedProcIo();

    const settings_snap = try daemon.snapshotSettingsJsonAlloc();
    defer daemon.allocator.free(settings_snap);
    var child_env = try buildChildEnv(a);
    defer child_env.deinit();
    const session_hint = if (spec.thread_id.len > 0) spec.thread_id else spec.run_id;
    const oc_route = try providers.openCodeRouteAlloc(a, daemon.data_dir, settings_snap, spec.model, session_hint, &child_env);
    defer if (oc_route) |r| r.deinit(a);
    const route_fp: u64 = if (oc_route) |r| r.fingerprint else 0;

    const cua_enabled = computerUseEnabledFromSettings(a, settings_snap);
    const pool_key = try std.fmt.allocPrint(a, "opencode2\x00{s}\x00{s}\x00{s}\x00{x}\x00{d}", .{ agent_sandbox.poolExe(spec.sandbox, exe), spec.cwd, spec.thread_id, route_fp, @intFromBool(cua_enabled) });
    defer a.free(pool_key);

    var entry: *warm_pool.WarmEntry = blk: {
        if (warm_pool.acquire(pool_key)) |warm| {
            // Verify the parked server is still reachable via a fast loopback check.
            if (warm.port > 0) {
                if (opencodeHttpReq(a, io, warm.port, "GET", "/api/location", &warm.opencode_basic, null)) |r| {
                    a.free(r.body);
                    if (r.status == 200) break :blk warm;
                } else |_| {}
            }
            warm.killAndDestroy();
        }
        var env = &child_env;
        _ = env.swapRemove("CLAUDECODE");
        _ = env.swapRemove("CODEX_THREAD_ID");
        warm_pool.applyFastStartupEnv(env);
        try opencode.applyProfileEnv(a, io, daemon.data_dir, env);
        if (oc_route) |r| try env.put("OPENCODE_CONFIG_CONTENT", r.config_content);

        try discover.requireOpenCode2(a, exe, env);
        var secret: [16]u8 = undefined;
        try io.randomSecure(&secret);
        const password = std.fmt.bytesToHex(secret, .lower);
        try env.put("OPENCODE_PASSWORD", &password);
        try env.put("OPENCODE_USERNAME", "opencode");
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const argv = try discover.fixedCliArgv(arena.allocator(), exe, &.{ "serve", "--hostname", "127.0.0.1", "--port", "0" }, env);
        var child = try std.process.spawn(io, .{
            .argv = try agent_sandbox.wrapArgv(spec.sandbox, argv, env),
            .cwd = if (spec.cwd.len > 0) .{ .path = spec.cwd } else .inherit,
            .environ_map = env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = thread_lock.child_pgid,
            .create_no_window = true,
        });
        const err_f = child.stderr;
        child.stderr = null;
        const fresh = try warm_pool.createEntry(pool_key, child, err_f);
        errdefer fresh.killAndDestroy();
        _ = std.base64.standard.Encoder.encode(&fresh.opencode_basic, "opencode:" ++ password);

        // Wait for `opencode server listening on http://127.0.0.1:<port>` on stdout.
        var port: ?u16 = null;
        if (fresh.child.stdout) |*out_f| {
            var line_acc: std.ArrayList(u8) = .empty;
            defer line_acc.deinit(a);
            var b: [512]u8 = undefined;
            var reads: usize = 0;
            while (reads < 128 and !daemon.isRunCancelled(spec.run_id)) : (reads += 1) {
                const n = out_f.readStreaming(io, &.{&b}) catch break;
                if (n == 0) break;
                try line_acc.appendSlice(a, b[0..n]);
                if (opencode.parseServePort(line_acc.items)) |p| {
                    port = p;
                    break;
                }
            }
        }
        fresh.port = port orelse {
            sink.outcome.error_message = try a.dupe(u8, "OpenCode 2 server failed to start");
            fresh.killAndDestroy();
            sink.outcome.failed = true;
            return;
        };
        break :blk fresh;
    };

    if (entry.child.id) |pid| daemon.registerActivePid(spec.run_id, pid);
    var keep_warm = false;
    defer {
        daemon.unregisterActivePid(spec.run_id);
        if (keep_warm and sink.outcome.completed and !sink.outcome.failed and !daemon.isRunCancelled(spec.run_id)) {
            warm_pool.release(entry);
        } else {
            const group_pid = entry.child.id;
            if (!sink.outcome.completed and !sink.outcome.failed and sink.outcome.error_message.len == 0) {
                if (entry.stderr) |se| {
                    const detail = se.copySummaryAlloc(a);
                    if (detail.len > 0) sink.outcome.error_message = detail else a.free(detail);
                }
            }
            entry.killAndDestroy();
            if (group_pid) |gp| if (daemon.isRunCancelled(spec.run_id)) thread_lock.killCancelledGroup(gp);
        }
    }

    const srv_port = entry.port;
    const basic = &entry.opencode_basic;

    // 2. Register Kephal's 3 built-in MCP bridges once per thread on this warm server.
    if (daemon.self_exe.len > 0 and daemon.data_dir.len > 0 and !std.mem.eql(u8, entry.mcp_thread_id, spec.thread_id)) {
        var grant_raw: [32]u8 = undefined;
        try io.randomSecure(&grant_raw);
        const grant = std.fmt.bytesToHex(grant_raw, .lower);
        const defs = [_]struct { name: []const u8, cmd: []const u8 }{
            .{ .name = "kephal", .cmd = "mcp" },
            .{ .name = "kephal_browser", .cmd = "browser-mcp" },
            .{ .name = "kephal_computer", .cmd = "computer-mcp" },
        };
        for (defs) |def| {
            const body = try opencode.localMcpPostBodyAlloc(a, daemon.self_exe, def.cmd, daemon.data_dir, spec.thread_id, &grant);
            defer a.free(body);
            const path = try std.fmt.allocPrint(a, "/api/experimental/mcp/{s}", .{def.name});
            defer a.free(path);
            const resp = try opencodeHttpReq(a, io, srv_port, "PUT", path, basic, body);
            defer a.free(resp.body);
            if (resp.status < 200 or resp.status >= 300) return error.OpenCodeMcpRegistrationFailed;
        }
        warm_pool.WarmEntry.setStr(&entry.mcp_thread_id, spec.thread_id);
    }

    // 3. Resume existing session or create a new one via POST /api/session.
    var session_id: []u8 = &.{};
    defer if (session_id.len > 0) a.free(session_id);
    var resumed = false;
    if (spec.provider_id.len > 0 and !spec.branch and validOpenCodeId(spec.provider_id)) {
        const get_path = try std.fmt.allocPrint(a, "/api/session/{s}", .{spec.provider_id});
        defer a.free(get_path);
        if (opencodeHttpReq(a, io, srv_port, "GET", get_path, basic, null)) |resp| {
            defer a.free(resp.body);
            if (resp.status == 200) {
                session_id = try a.dupe(u8, spec.provider_id);
                resumed = true;
            }
        } else |_| {}
    }
    if (!resumed) {
        const resp = try opencodeHttpReq(a, io, srv_port, "POST", "/api/session", basic, "{}");
        defer a.free(resp.body);
        if (resp.status < 200 or resp.status >= 300) {
            sink.outcome.failed = true;
            sink.outcome.error_message = try std.fmt.allocPrint(a, "OpenCode session create failed (HTTP {d})", .{resp.status});
            return;
        }
        var parsed = try std.json.parseFromSlice(std.json.Value, a, resp.body, .{});
        defer parsed.deinit();
        const sid = if (parsed.value == .object) jsonObjStr(ocObject(parsed.value.object, "data"), "id") else "";
        if (!validOpenCodeId(sid)) {
            sink.outcome.failed = true;
            sink.outcome.error_message = try a.dupe(u8, "OpenCode returned an empty session id");
            return;
        }
        session_id = try a.dupe(u8, sid);
        LiveSink.onEvent(sink, .{ .kind = .session_bound, .id = session_id });
    }

    if (oc_route) |r| {
        const eff: ?[]const u8 = r.variant orelse (if (spec.effort.len > 0) spec.effort else null);
        const body = try opencode.modelRefBodyAlloc(a, r.provider_id, r.model_id, eff);
        defer a.free(body);
        const path = try std.fmt.allocPrint(a, "/api/session/{s}/model", .{session_id});
        defer a.free(path);
        const resp = try opencodeHttpReq(a, io, srv_port, "POST", path, basic, body);
        defer a.free(resp.body);
        if (resp.status < 200 or resp.status >= 300) return error.OpenCodeModelSelectionFailed;
    } else if (spec.model.len > 0) {
        const body = try opencode.modelBodyAllocWithEffort(a, spec.model, spec.effort);
        defer a.free(body);
        const path = try std.fmt.allocPrint(a, "/api/session/{s}/model", .{session_id});
        defer a.free(path);
        const resp = try opencodeHttpReq(a, io, srv_port, "POST", path, basic, body);
        defer a.free(resp.body);
        if (resp.status < 200 or resp.status >= 300) return error.OpenCodeModelSelectionFailed;
    }
    // Subscribe before submitting the prompt so that fast replies are not lost.
    const sse_addr = std.Io.net.IpAddress{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = srv_port } };
    const sse_stream = try sse_addr.connect(io, .{ .mode = .stream });
    defer sse_stream.close(io);
    {
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(a);
        try req.appendSlice(a, "GET /api/event HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\nCache-Control: no-cache\r\n");
        try req.appendSlice(a, "Authorization: Basic ");
        try req.appendSlice(a, basic);
        try req.appendSlice(a, "\r\n\r\n");
        var wbuf: [1024]u8 = undefined;
        var w = sse_stream.writer(io, &wbuf);
        try w.interface.writeAll(req.items);
        try w.interface.flush();
    }

    var rbuf: [8192]u8 = undefined;
    var r = sse_stream.reader(io, &rbuf);
    var http: std.http.Reader = .{ .in = &r.interface, .interface = undefined, .state = .ready, .side = .response, .max_head_len = rbuf.len };
    const head = try http.receiveHead();
    if (!std.mem.startsWith(u8, head, "HTTP/1.1 200 ") or std.ascii.findIgnoreCase(head, "text/event-stream") == null) return error.OpenCodeStreamFailed;
    var decoded: [8192]u8 = undefined;
    const events = http.bodyReader(&decoded, if (std.ascii.findIgnoreCase(head, "transfer-encoding: chunked") != null) .chunked else .none, null);
    const base_text = if (std.mem.trim(u8, spec.prompt, " \t\r\n").len == 0 and spec.attachments.len > 0)
        "Please inspect the attachments."
    else
        spec.prompt;
    var files_arena = std.heap.ArenaAllocator.init(a);
    defer files_arena.deinit();
    const temp = files_arena.allocator();
    var images: std.ArrayList(struct { uri: []const u8, name: []const u8 }) = .empty;
    var others: std.ArrayList(core.OwnedAttachment) = .empty;
    for (spec.attachments) |att| {
        const mime = core.imageMimeFor(att.mime_type, att.path, att.name);
        if (mime.len > 0 and att.path.len > 0) {
            if (try readBase64ImageAlloc(a, io, att.path)) |data| {
                defer a.free(data);
                const uri = try std.fmt.allocPrint(temp, "data:{s};base64,{s}", .{ mime, data });
                try images.append(temp, .{ .uri = uri, .name = att.name });
                continue;
            }
        }
        try others.append(temp, att);
    }
    const with_att = try core.appendAttachmentPathsAlloc(a, base_text, others.items);
    defer a.free(with_att);
    var handoff_owned: ?[]u8 = null;
    defer if (handoff_owned) |h| a.free(h);
    const has_full_handoff = std.mem.indexOf(u8, with_att, "<session_handoff") != null and
        std.mem.indexOf(u8, with_att, "mode=\"delta\"") == null;
    const full_prompt: []const u8 = if (!resumed and spec.provider_id.len > 0 and !has_full_handoff) blk: {
        const clean_base = if (spec.raw_prompt.len > 0) spec.raw_prompt else with_att;
        handoff_owned = buildSessionHandoffPromptAlloc(a, daemon, spec, clean_base) catch null;
        break :blk handoff_owned orelse with_att;
    } else with_att;

    const prompt_body = try std.json.Stringify.valueAlloc(a, .{ .text = full_prompt, .files = images.items }, .{});
    defer a.free(prompt_body);
    const prompt_path = try std.fmt.allocPrint(a, "/api/session/{s}/prompt", .{session_id});
    defer a.free(prompt_path);
    {
        const resp = try opencodeHttpReq(a, io, srv_port, "POST", prompt_path, basic, prompt_body);
        defer a.free(resp.body);
        if (resp.status < 200 or resp.status >= 300) {
            sink.outcome.failed = true;
            sink.outcome.error_message = try std.fmt.allocPrint(a, "OpenCode 2 prompt failed (HTTP {d}): {s}", .{ resp.status, resp.body[0..@min(resp.body.len, 200)] });
            return;
        }
    }

    var part_lens: std.StringHashMapUnmanaged(usize) = .empty;
    defer {
        var it = part_lens.keyIterator();
        while (it.next()) |k| a.free(k.*);
        part_lens.deinit(a);
    }
    var oc_turn_in: i64 = 0;
    var oc_turn_out: i64 = 0;
    var oc_turn_cr: i64 = 0;
    var oc_turn_cw: i64 = 0;
    var oc_turn_total: i64 = 0;
    while (true) {
        if (daemon.isRunCancelled(spec.run_id)) {
            const path = try std.fmt.allocPrint(a, "/api/session/{s}/interrupt", .{session_id});
            defer a.free(path);
            if (opencodeHttpReq(a, io, srv_port, "POST", path, basic, "{}")) |resp| a.free(resp.body) else |_| {}
            return;
        }
        var line: std.Io.Writer.Allocating = .init(a);
        defer line.deinit();
        _ = try events.streamDelimiterLimit(&line.writer, '\n', .limited(16 * 1024 * 1024));
        if (events.bufferedLen() == 0) return error.OpenCodeStreamClosed;
        events.toss(1);
        const raw = line.written();
        if (!std.mem.startsWith(u8, raw, "data:")) continue;
        var parsed = try std.json.parseFromSlice(std.json.Value, a, raw[5..], .{ .duplicate_field_behavior = .use_last });
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const ev_type = jsonObjStr(parsed.value.object, "type");
        const props = ocObject(parsed.value.object, "data") orelse continue;
        if (!std.mem.eql(u8, jsonObjStr(props, "sessionID"), session_id)) continue;
        const eq = std.mem.eql;
        if (eq(u8, ev_type, "session.execution.succeeded")) {
            LiveSink.onEvent(sink, .{ .kind = .completed });
            keep_warm = true;
            return;
        }
        if (eq(u8, ev_type, "session.execution.failed") or eq(u8, ev_type, "session.execution.interrupted")) {
            sink.outcome.failed = true;
            const msg = jsonObjStr(ocObject(props, "error"), "message");
            sink.outcome.error_message = try a.dupe(u8, if (msg.len > 0) msg else "OpenCode 2 execution interrupted");
            return;
        }
        const reasoning = std.mem.startsWith(u8, ev_type, "session.reasoning.");
        if (reasoning or std.mem.startsWith(u8, ev_type, "session.text.")) {
            const ending = std.mem.endsWith(u8, ev_type, ".ended");
            const val = jsonObjStr(props, if (ending) "text" else "delta");
            if (val.len > 0) {
                const key = try std.fmt.allocPrint(a, "{s}-{s}-{d}", .{ jsonObjStr(props, "assistantMessageID"), if (reasoning) "r" else "t", opencodeJsonInt(props.get("ordinal")) });
                const slot = part_lens.getOrPut(a, key) catch |err| {
                    a.free(key);
                    return err;
                };
                if (slot.found_existing) a.free(key) else slot.value_ptr.* = 0;
                const offset = if (ending) @min(val.len, slot.value_ptr.*) else 0;
                if (offset < val.len) LiveSink.onEvent(sink, .{ .kind = if (reasoning) .reasoning_delta else .text_delta, .id = slot.key_ptr.*, .text = val[offset..] });
                slot.value_ptr.* += val.len - offset;
            }
            if (ending) LiveSink.onEvent(sink, .{ .kind = if (reasoning) .reasoning_end else .text_end });
        } else if (eq(u8, ev_type, "session.tool.input.started")) {
            LiveSink.onEvent(sink, .{ .kind = .tool_start, .id = jsonObjStr(props, "id"), .title = jsonObjStr(props, "name"), .status = "inProgress" });
            LiveSink.onEvent(sink, .{ .kind = .stream_pause });
        } else if (eq(u8, ev_type, "session.tool.success") or eq(u8, ev_type, "session.tool.failed")) {
            const failed = eq(u8, ev_type, "session.tool.failed");
            var output = jsonObjStr(ocObject(props, "error"), "message");
            if (props.get("content")) |arr| if (arr == .array and !failed) {
                for (arr.array.items) |item| {
                    if (item != .object) continue;
                    output = jsonObjStr(item.object, "text");
                    if (output.len > 0) break;
                }
            };
            LiveSink.onEvent(sink, .{ .kind = .tool_end, .id = jsonObjStr(props, "id"), .text = output, .status = if (failed) "failed" else "completed", .replace = true });
        } else if (eq(u8, ev_type, "session.step.ended")) {
            LiveSink.onEvent(sink, .{ .kind = .stream_pause });
            if (props.get("tokens")) |tv| if (tv == .object) {
                const in_t = opencodeJsonInt(tv.object.get("input"));
                const out_t = opencodeJsonInt(tv.object.get("output")) +| opencodeJsonInt(tv.object.get("reasoning"));
                var cr: i64 = 0;
                var cw: i64 = 0;
                if (tv.object.get("cache")) |cv| if (cv == .object) {
                    cr = opencodeJsonInt(cv.object.get("read"));
                    cw = opencodeJsonInt(cv.object.get("write"));
                };
                const step_total = in_t +| cr +| cw +| out_t;
                oc_turn_in +|= in_t;
                oc_turn_out +|= out_t;
                oc_turn_cr +|= cr;
                oc_turn_cw +|= cw;
                oc_turn_total +|= step_total;
                LiveSink.onEvent(sink, .{
                    .kind = .usage,
                    .input_tokens = oc_turn_in,
                    .output_tokens = oc_turn_out,
                    .cache_read_tokens = oc_turn_cr,
                    .cache_write_tokens = oc_turn_cw,
                    .total_tokens = oc_turn_total,
                    .cache_known = oc_turn_total > 0,
                    .context_tokens = step_total,
                });
            };
        } else if (eq(u8, ev_type, "permission.asked")) {
            const perm_id = jsonObjStr(props, "id");
            if (!validOpenCodeId(perm_id)) return error.InvalidPermissionId;
            const pkind = jsonObjStr(props, "action");
            const message = jsonObjStr(props, "message");
            const resources = try std.json.Stringify.valueAlloc(a, props.get("resources") orelse .null, .{});
            defer a.free(resources);
            const ptitle = try std.fmt.allocPrint(a, "{s} {s} {s}", .{ pkind, message, resources });
            defer a.free(ptitle);
            const decision: core.ApprovalDecision = opencode.autoDecision(spec.permission_mode, pkind) orelse blk: {
                const gate_a = opencode.approvals_allocator;
                const approval_id = std.fmt.allocPrint(a, "oc-{s}-{s}", .{ spec.run_id, perm_id }) catch break :blk .deny;
                defer a.free(approval_id);
                opencode.approvals.register(gate_a, approval_id) catch break :blk .deny;
                var h: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(perm_id, &h, .{});
                const digest = std.fmt.bytesToHex(h, .lower);
                var ts_buf: [32]u8 = undefined;
                const ts = formatIsoNowBuf(&ts_buf);
                // Reserve one timeline slot before the caller can decide. Resolving
                // the card updates that same row, even if more text follows.
                sink.finishReasoningIfOpen();
                sink.finishAssistantIfOpen();
                const seq = sink.allocSeq();
                sink.upsertEntry(approval_id, seq, "approval", ptitle, pkind, "pending", ts, "", null);
                publishOpenCodeApproval(a, daemon, spec, approval_id, "pending", ptitle, pkind, &digest, "", ts);
                const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 5 * 60 * 1000;
                const final_dec: core.ApprovalDecision = while (true) {
                    const result = opencode.approvals.waitSlice(gate_a, approval_id, 250);
                    if (result != .pending) break result;
                    const cancelled = daemon.isRunCancelled(spec.run_id);
                    if (!cancelled and std.Io.Clock.awake.now(io).toMilliseconds() < deadline) continue;
                    opencode.approvals.forget(gate_a, approval_id);
                    break if (cancelled) .deny else .timeout;
                };
                const state = switch (final_dec) {
                    .allow_once, .allow_always => "approved",
                    .timeout => "expired",
                    else => "denied",
                };
                var end_buf: [32]u8 = undefined;
                const ended = formatIsoNowBuf(&end_buf);
                sink.upsertEntry(approval_id, seq, "approval", ptitle, pkind, state, ts, ended, null);
                publishOpenCodeApproval(a, daemon, spec, approval_id, state, ptitle, pkind, &digest, @tagName(final_dec), ended);
                break :blk final_dec;
            };

            const body = try std.json.Stringify.valueAlloc(a, .{ .decision = opencode.permissionResponseStr(decision) }, .{});
            defer a.free(body);
            const path = try std.fmt.allocPrint(a, "/api/session/{s}/permission/{s}/reply", .{ session_id, perm_id });
            defer a.free(path);
            const resp = try opencodeHttpReq(a, io, srv_port, "POST", path, basic, body);
            defer a.free(resp.body);
            if (resp.status < 200 or resp.status >= 300) return error.OpenCodePermissionReplyFailed;
        } else if (eq(u8, ev_type, "todo.updated")) {
            if (props.get("todos")) |tv| if (tv == .array) {
                var pb: shared.json_raw.RawBuilder = .{};
                defer pb.deinit(a);
                if (pb.appendRaw(a, "{\"plan\":[")) |_| {
                    var first_step = true;
                    for (tv.array.items) |item| {
                        if (item != .object) continue;
                        const step_txt = jsonObjStr(item.object, "content");
                        if (step_txt.len == 0) continue;
                        const raw_st = jsonObjStr(item.object, "status");
                        const st_norm = if (eq(u8, raw_st, "in_progress"))
                            "inProgress"
                        else if (eq(u8, raw_st, "completed") or eq(u8, raw_st, "done"))
                            "completed"
                        else
                            "pending";
                        if (!first_step) pb.appendByte(a, ',') catch break else first_step = false;
                        var sf = true;
                        pb.beginObject(a) catch break;
                        pb.fieldString(a, &sf, "step", step_txt) catch break;
                        pb.fieldString(a, &sf, "status", st_norm) catch break;
                        pb.endObject(a) catch break;
                    }
                    pb.appendRaw(a, "]}") catch {};
                    LiveSink.onEvent(sink, .{ .kind = .plan_update, .text = pb.bytes(), .replace = true });
                } else |_| {}
            };
        } else if (eq(u8, ev_type, "question.asked")) {
            const qid = jsonObjStr(props, "id");
            if (qid.len > 0) {
                const sum_json = std.json.Stringify.valueAlloc(a, std.json.Value{ .object = props }, .{}) catch null;
                if (sum_json) |sj| {
                    defer a.free(sj);
                    const dec_opt = promptRuntimeCardAlloc(a, daemon, spec, "item/tool/requestUserInput", sj, 600);
                    defer if (dec_opt) |d| a.free(d);
                    if (dec_opt != null and std.mem.startsWith(u8, dec_opt.?, "answer:")) {
                        const rp = std.fmt.allocPrint(a, "/question/{s}/reply", .{qid}) catch null;
                        const rb = std.fmt.allocPrint(a, "{{\"answers\":{s}}}", .{dec_opt.?["answer:".len..]}) catch null;
                        if (rp != null and rb != null) {
                            if (opencodeHttpReq(a, io, srv_port, "POST", rp.?, basic, rb.?)) |r2| a.free(r2.body) else |_| {}
                        }
                        if (rp) |x| a.free(x);
                        if (rb) |x| a.free(x);
                    } else {
                        const rp = std.fmt.allocPrint(a, "/question/{s}/reject", .{qid}) catch null;
                        if (rp) |x| {
                            defer a.free(x);
                            if (opencodeHttpReq(a, io, srv_port, "POST", x, basic, "{}")) |r2| a.free(r2.body) else |_| {}
                        }
                    }
                }
            }
        }
    }
}

/// Runs one read-only OpenCode turn on a private `opencode serve` (title role and
/// other ephemeral turns). Assistant text goes to `sink` as text_delta events.
/// The turn ends with one completed or failed event. Permission requests and
/// questions are refused. The server process group stops when the turn ends or
/// when `timeout_ms` passes.
pub fn runOpenCodeEphemeral(
    a: Allocator,
    exe: []const u8,
    data_dir: []const u8,
    model: []const u8,
    cwd: []const u8,
    prompt: []const u8,
    timeout_ms: i64,
    sink: core.TurnSink,
) !void {
    const io = @import("../workspace/workspace.zig").sharedProcIo();

    var env = try buildChildEnv(a);
    defer env.deinit();
    _ = env.swapRemove("CLAUDECODE");
    _ = env.swapRemove("CODEX_THREAD_ID");
    warm_pool.applyFastStartupEnv(&env);
    try opencode.applyProfileEnv(a, io, data_dir, &env);
    const settings_snap = Daemon.loadSettingsStateJsonAlloc(a, data_dir) catch null;
    defer if (settings_snap) |s| a.free(s);
    const oc_route = if (settings_snap) |s|
        (providers.openCodeRouteAlloc(a, data_dir, s, model, "", &env) catch null)
    else
        null;
    defer if (oc_route) |r| r.deinit(a);
    if (oc_route) |r| try env.put("OPENCODE_CONFIG_CONTENT", r.config_content);
    var secret: [16]u8 = undefined;
    try io.randomSecure(&secret);
    const password = std.fmt.bytesToHex(secret, .lower);
    try env.put("OPENCODE_PASSWORD", &password);
    try env.put("OPENCODE_USERNAME", "opencode");
    var basic_buf: [std.base64.standard.Encoder.calcSize(9 + password.len)]u8 = undefined;
    const basic = std.base64.standard.Encoder.encode(&basic_buf, "opencode:" ++ password);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const argv = try discover.fixedCliArgv(arena.allocator(), exe, &.{ "serve", "--hostname", "127.0.0.1", "--port", "0" }, &env);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = thread_lock.child_pgid,
        .create_no_window = true,
    });

    // The watchdog stops the server group at the deadline. A blocked read on
    // stdout or on the event stream then ends with EOF.
    const Watch = struct {
        done: std.atomic.Value(bool) = .init(false),
        fired: std.atomic.Value(bool) = .init(false),
        pid: ?std.process.Child.Id,
        timeout_ms: i64,
        fn run(self: *@This()) void {
            const wio = std.Io.Threaded.global_single_threaded.io();
            const deadline = std.Io.Clock.awake.now(wio).toMilliseconds() + self.timeout_ms;
            while (!self.done.load(.acquire)) {
                const now = std.Io.Clock.awake.now(wio).toMilliseconds();
                if (now >= deadline) {
                    self.fired.store(true, .release);
                    if (self.pid) |p| thread_lock.terminateChild(p, true);
                    return;
                }
                wio.sleep(.fromMilliseconds(@min(deadline - now, 50)), .awake) catch return;
            }
        }
    };
    var watch: Watch = .{ .pid = child.id, .timeout_ms = timeout_ms };
    const watch_thread = std.Thread.spawn(.{}, Watch.run, .{&watch}) catch null;
    defer {
        watch.done.store(true, .release);
        if (watch_thread) |t| t.join();
        if (child.id) |p| thread_lock.terminateChild(p, true);
        child.kill(io);
    }

    const Fail = struct {
        fn emit(s: core.TurnSink, w: *Watch, msg: []const u8) void {
            s.emit(.{ .kind = .failed, .text = if (w.fired.load(.acquire)) "OpenCode title turn timed out" else msg });
        }
    };

    // Wait for "opencode server listening on http://127.0.0.1:<port>" on stdout.
    var port: ?u16 = null;
    if (child.stdout) |*out_f| {
        var acc: std.ArrayList(u8) = .empty;
        defer acc.deinit(a);
        var b: [512]u8 = undefined;
        var reads: usize = 0;
        while (reads < 128) : (reads += 1) {
            const n = out_f.readStreaming(io, &.{&b}) catch break;
            if (n == 0) break;
            try acc.appendSlice(a, b[0..n]);
            if (opencode.parseServePort(acc.items)) |p| {
                port = p;
                break;
            }
        }
    }
    const srv_port = port orelse return Fail.emit(sink, &watch, "OpenCode 2 server failed to start");

    var session_id: []u8 = &.{};
    defer if (session_id.len > 0) a.free(session_id);
    {
        const resp = opencodeHttpReq(a, io, srv_port, "POST", "/api/session", basic, "{}") catch
            return Fail.emit(sink, &watch, "OpenCode session create failed");
        defer a.free(resp.body);
        if (resp.status < 200 or resp.status >= 300) return Fail.emit(sink, &watch, "OpenCode session create failed");
        const parsed = std.json.parseFromSlice(std.json.Value, a, resp.body, .{}) catch
            return Fail.emit(sink, &watch, "OpenCode returned an invalid session");
        defer parsed.deinit();
        const sid = if (parsed.value == .object) jsonObjStr(ocObject(parsed.value.object, "data"), "id") else "";
        if (!validOpenCodeId(sid)) return Fail.emit(sink, &watch, "OpenCode returned an empty session id");
        session_id = try a.dupe(u8, sid);
    }
    if (oc_route) |r| {
        const body = try opencode.modelRefBodyAlloc(a, r.provider_id, r.model_id, r.variant);
        defer a.free(body);
        const path = try std.fmt.allocPrint(a, "/api/session/{s}/model", .{session_id});
        defer a.free(path);
        const resp = opencodeHttpReq(a, io, srv_port, "POST", path, basic, body) catch
            return Fail.emit(sink, &watch, "OpenCode model selection failed");
        defer a.free(resp.body);
        if (resp.status < 200 or resp.status >= 300) return Fail.emit(sink, &watch, "OpenCode model selection failed");
    } else if (model.len > 0) {
        const body = try opencode.modelBodyAlloc(a, model);
        defer a.free(body);
        const path = try std.fmt.allocPrint(a, "/api/session/{s}/model", .{session_id});
        defer a.free(path);
        const resp = opencodeHttpReq(a, io, srv_port, "POST", path, basic, body) catch
            return Fail.emit(sink, &watch, "OpenCode model selection failed");
        defer a.free(resp.body);
        if (resp.status < 200 or resp.status >= 300) return Fail.emit(sink, &watch, "OpenCode model selection failed");
    }

    // Subscribe before the prompt so that fast replies are not lost.
    const sse_addr = std.Io.net.IpAddress{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = srv_port } };
    const sse_stream = sse_addr.connect(io, .{ .mode = .stream }) catch
        return Fail.emit(sink, &watch, "OpenCode event stream failed");
    defer sse_stream.close(io);
    {
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(a);
        try req.appendSlice(a, "GET /api/event HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\nCache-Control: no-cache\r\n");
        try req.appendSlice(a, "Authorization: Basic ");
        try req.appendSlice(a, basic);
        try req.appendSlice(a, "\r\n\r\n");
        var wbuf: [1024]u8 = undefined;
        var w = sse_stream.writer(io, &wbuf);
        w.interface.writeAll(req.items) catch return Fail.emit(sink, &watch, "OpenCode event stream failed");
        w.interface.flush() catch return Fail.emit(sink, &watch, "OpenCode event stream failed");
    }
    var rbuf: [8192]u8 = undefined;
    var r = sse_stream.reader(io, &rbuf);
    var http: std.http.Reader = .{ .in = &r.interface, .interface = undefined, .state = .ready, .side = .response, .max_head_len = rbuf.len };
    const head = http.receiveHead() catch return Fail.emit(sink, &watch, "OpenCode event stream failed");
    if (!std.mem.startsWith(u8, head, "HTTP/1.1 200 ") or std.ascii.findIgnoreCase(head, "text/event-stream") == null)
        return Fail.emit(sink, &watch, "OpenCode event stream failed");
    var decoded: [8192]u8 = undefined;
    const events = http.bodyReader(&decoded, if (std.ascii.findIgnoreCase(head, "transfer-encoding: chunked") != null) .chunked else .none, null);

    {
        const text_json = try std.json.Stringify.valueAlloc(a, prompt, .{});
        defer a.free(text_json);
        const prompt_body = try std.fmt.allocPrint(a, "{{\"text\":{s},\"files\":[]}}", .{text_json});
        defer a.free(prompt_body);
        const prompt_path = try std.fmt.allocPrint(a, "/api/session/{s}/prompt", .{session_id});
        defer a.free(prompt_path);
        const resp = opencodeHttpReq(a, io, srv_port, "POST", prompt_path, basic, prompt_body) catch
            return Fail.emit(sink, &watch, "OpenCode 2 prompt failed");
        defer a.free(resp.body);
        if (resp.status < 200 or resp.status >= 300) return Fail.emit(sink, &watch, "OpenCode 2 prompt failed");
    }

    var part_lens: std.StringHashMapUnmanaged(usize) = .empty;
    defer {
        var it = part_lens.keyIterator();
        while (it.next()) |k| a.free(k.*);
        part_lens.deinit(a);
    }
    const eq = std.mem.eql;
    while (true) {
        var line: std.Io.Writer.Allocating = .init(a);
        defer line.deinit();
        _ = events.streamDelimiterLimit(&line.writer, '\n', .limited(16 * 1024 * 1024)) catch
            return Fail.emit(sink, &watch, "OpenCode event stream closed");
        if (events.bufferedLen() == 0) return Fail.emit(sink, &watch, "OpenCode event stream closed");
        events.toss(1);
        const raw = line.written();
        if (!std.mem.startsWith(u8, raw, "data:")) continue;
        const parsed = std.json.parseFromSlice(std.json.Value, a, raw[5..], .{ .duplicate_field_behavior = .use_last }) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const ev_type = jsonObjStr(parsed.value.object, "type");
        const props = ocObject(parsed.value.object, "data") orelse continue;
        if (!eq(u8, jsonObjStr(props, "sessionID"), session_id)) continue;
        if (eq(u8, ev_type, "session.execution.succeeded")) {
            sink.emit(.{ .kind = .completed });
            return;
        }
        if (eq(u8, ev_type, "session.execution.failed") or eq(u8, ev_type, "session.execution.interrupted")) {
            const msg = jsonObjStr(ocObject(props, "error"), "message");
            return Fail.emit(sink, &watch, if (msg.len > 0) msg else "OpenCode 2 execution interrupted");
        }
        if (std.mem.startsWith(u8, ev_type, "session.text.")) {
            const ending = std.mem.endsWith(u8, ev_type, ".ended");
            const val = jsonObjStr(props, if (ending) "text" else "delta");
            if (val.len == 0) continue;
            const key = try std.fmt.allocPrint(a, "t-{s}-{d}", .{ jsonObjStr(props, "assistantMessageID"), opencodeJsonInt(props.get("ordinal")) });
            const slot = part_lens.getOrPut(a, key) catch |err| {
                a.free(key);
                return err;
            };
            if (slot.found_existing) a.free(key) else slot.value_ptr.* = 0;
            const offset = if (ending) @min(val.len, slot.value_ptr.*) else 0;
            if (offset < val.len) sink.emit(.{ .kind = .text_delta, .text = val[offset..] });
            slot.value_ptr.* += val.len - offset;
        } else if (eq(u8, ev_type, "permission.asked")) {
            // The title role is read-only: refuse every tool permission.
            const perm_id = jsonObjStr(props, "id");
            if (!validOpenCodeId(perm_id)) continue;
            const body = try std.json.Stringify.valueAlloc(a, .{ .decision = opencode.permissionResponseStr(.deny) }, .{});
            defer a.free(body);
            const path = try std.fmt.allocPrint(a, "/api/session/{s}/permission/{s}/reply", .{ session_id, perm_id });
            defer a.free(path);
            if (opencodeHttpReq(a, io, srv_port, "POST", path, basic, body)) |resp| a.free(resp.body) else |_| {}
        } else if (eq(u8, ev_type, "question.asked")) {
            const qid = jsonObjStr(props, "id");
            if (!validOpenCodeId(qid)) continue;
            const path = try std.fmt.allocPrint(a, "/question/{s}/reject", .{qid});
            defer a.free(path);
            if (opencodeHttpReq(a, io, srv_port, "POST", path, basic, "{}")) |resp| a.free(resp.body) else |_| {}
        }
    }
}

fn validOpenCodeId(id: []const u8) bool {
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return id.len > 0;
}

fn ocObject(obj: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const v = obj.get(key) orelse return null;
    return if (v == .object) v.object else null;
}

fn jsonObjStr(obj: ?std.json.ObjectMap, key: []const u8) []const u8 {
    const o = obj orelse return "";
    const v = o.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

/// Writes one approval row (protocol.Approval shape) and pushes it to subscribers.
fn publishOpenCodeApproval(
    a: Allocator,
    daemon: *Daemon,
    spec: *const LiveTurnSpec,
    id: []const u8,
    state: []const u8,
    title: []const u8,
    detail: []const u8,
    digest: []const u8,
    decision: []const u8,
    at: []const u8,
) void {
    var rb: shared.json_raw.RawBuilder = .{};
    defer rb.deinit(a);
    var f = true;
    rb.beginObject(a) catch return;
    rb.fieldString(a, &f, "ID", id) catch return;
    rb.fieldString(a, &f, "RunID", spec.run_id) catch return;
    rb.fieldString(a, &f, "ThreadID", spec.thread_id) catch return;
    rb.fieldString(a, &f, "State", state) catch return;
    rb.fieldString(a, &f, "Kind", "permission") catch return;
    rb.fieldString(a, &f, "Title", title) catch return;
    rb.fieldString(a, &f, "Detail", detail) catch return;
    rb.fieldString(a, &f, "Digest", digest) catch return;
    rb.fieldString(a, &f, "Decision", decision) catch return;
    rb.fieldString(a, &f, "At", at) catch return;
    rb.endObject(a) catch return;

    const io = std.Io.Threaded.global_single_threaded.io();
    daemon.actor_mu.lockUncancelable(io);
    defer daemon.actor_mu.unlock(io);
    if (!daemon.isCurrentWriterLocked(spec.thread_id, spec.run_id, spec.epoch)) return;
    daemon.store.upsertApproval(id, spec.run_id, state, rb.bytes()) catch return;
    const kind = if (std.mem.eql(u8, state, "pending")) "ApprovalRequested" else "ApprovalResolved";
    const ev_seq = daemon.store.emitEvent(kind, opencode.runtime_id, spec.thread_id, spec.run_id, @as(i64, @intCast(spec.epoch)), null) catch 0;
    daemon.event_cv.broadcast(io);
    daemon.broadcastDelta(ev_seq, .{ .approvals = true }, spec.thread_id, .approval_upsert, rb.bytes());
}

fn formatExpiresAtBuf(exp_buf: *[32]u8, timeout_s: i64) []const u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const now_s = std.Io.Clock.real.now(io).toSeconds();
    const exp_s = now_s + @max(@as(i64, 5), timeout_s);
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(exp_s, 0)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(exp_buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    }) catch "";
}

fn publishRuntimeApproval(
    al: Allocator,
    d: *Daemon,
    sp: *const LiveTurnSpec,
    card_id: []const u8,
    meth: []const u8,
    sum: []const u8,
    dig: []const u8,
    exp: []const u8,
    state: []const u8,
    dec: []const u8,
) void {
    var rb: shared.json_raw.RawBuilder = .{};
    defer rb.deinit(al);
    var f = true;
    rb.beginObject(al) catch return;
    rb.fieldString(al, &f, "ID", card_id) catch return;
    rb.fieldString(al, &f, "ThreadID", sp.thread_id) catch return;
    rb.fieldString(al, &f, "RunID", sp.run_id) catch return;
    rb.fieldString(al, &f, "InstanceID", "") catch return;
    rb.fieldString(al, &f, "ItemID", card_id[0..@min(card_id.len, 8)]) catch return;
    rb.fieldString(al, &f, "Method", meth) catch return;
    rb.fieldString(al, &f, "Summary", sum) catch return;
    rb.fieldString(al, &f, "Digest", dig) catch return;
    rb.fieldString(al, &f, "State", state) catch return;
    rb.fieldString(al, &f, "Decision", dec) catch return;
    rb.fieldInt(al, &f, "Epoch", @as(i64, @intCast(sp.epoch))) catch return;
    rb.fieldString(al, &f, "ExpiresAt", exp) catch return;
    rb.endObject(al) catch return;

    const lio = std.Io.Threaded.global_single_threaded.io();
    d.actor_mu.lockUncancelable(lio);
    defer d.actor_mu.unlock(lio);
    d.store.upsertApproval(card_id, sp.run_id, state, rb.bytes()) catch return;
    const kind = if (std.mem.eql(u8, state, "pending")) "ApprovalRequested" else "ApprovalResolved";
    const ev_seq = d.store.emitEvent(kind, sp.runtime, sp.thread_id, sp.run_id, @as(i64, @intCast(sp.epoch)), null) catch 0;
    d.event_cv.broadcast(lio);
    d.broadcastDelta(ev_seq, .{ .approvals = true }, sp.thread_id, .approval_upsert, rb.bytes());
}

/// Publish an interactive Ask or Approval card (`protocol.Approval`) to the GUI and
/// wait until the user responds via `approval.decide` or the run is cancelled/expires.
/// Returns the owned raw decision string (e.g. `"answer:{...}"`, `"accept"`, `"decline"`)
/// allocated with `a`, or `null` if cancelled/expired.
fn promptRuntimeCardAlloc(
    a: Allocator,
    daemon: *Daemon,
    spec: *const LiveTurnSpec,
    method: []const u8,
    summary_json: []const u8,
    timeout_s: i64,
) ?[]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    var id_raw: [8]u8 = undefined;
    io.randomSecure(&id_raw) catch @memset(&id_raw, 0x42);
    const id = std.fmt.bytesToHex(id_raw, .lower);

    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(summary_json, &h, .{});
    const digest = std.fmt.bytesToHex(h, .lower);

    var exp_buf: [32]u8 = undefined;
    const expires_at = formatExpiresAtBuf(&exp_buf, @max(@as(i64, 10), timeout_s));

    const gate_a = std.heap.page_allocator;
    warm_pool.runtime_asks.open(gate_a, &id) catch return null;
    publishRuntimeApproval(a, daemon, spec, &id, method, summary_json, &digest, expires_at, "pending", "");

    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + @max(@as(i64, 10), timeout_s) * 1000;
    var decision: ?[]u8 = null;
    while (true) {
        const now = std.Io.Clock.awake.now(io).toMilliseconds();
        if (now >= deadline) break;
        decision = warm_pool.runtime_asks.take(gate_a, &id, @min(deadline - now, 250));
        if (decision != null) break;
        if (daemon.isRunCancelled(spec.run_id) or daemon.stopping.load(.acquire)) break;
    }
    if (decision == null and !warm_pool.runtime_asks.remove(gate_a, &id)) {
        decision = warm_pool.runtime_asks.take(gate_a, &id, 0);
    }
    const final_state: []const u8 = if (decision != null) "resolved" else if (daemon.isRunCancelled(spec.run_id)) "cancelled" else "expired";
    publishRuntimeApproval(a, daemon, spec, &id, method, summary_json, &digest, expires_at, final_state, decision orelse "");
    if (decision) |dec| {
        defer gate_a.free(dec);
        return a.dupe(u8, dec) catch null;
    }
    return null;
}

/// Encode a Claude Code `--input-format stream-json` user message (plain text or
/// base64 image blocks + text with attachment paths). Shared by initial turns and live steering.
pub fn buildClaudeUserMessageAlloc(
    a: Allocator,
    io: std.Io,
    text: []const u8,
    attachments: []const core.OwnedAttachment,
) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    if (attachments.len == 0) {
        try rb.appendRaw(a, "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":");
        try rb.appendQuoted(a, text);
        try rb.appendRaw(a, "}}");
    } else {
        try rb.appendRaw(a, "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[");
        var first_blk = true;
        for (attachments) |att| {
            const mime = core.imageMimeFor(att.mime_type, att.path, att.name);
            if (mime.len == 0 or att.path.len == 0) continue;
            const b64_opt = try readBase64ImageAlloc(a, io, att.path);
            if (b64_opt) |b64| {
                defer a.free(b64);
                if (!first_blk) try rb.appendByte(a, ',') else first_blk = false;
                try rb.appendRaw(a, "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":");
                try rb.appendQuoted(a, mime);
                try rb.appendRaw(a, ",\"data\":");
                try rb.appendQuoted(a, b64);
                try rb.appendRaw(a, "}}");
            }
        }
        const base_text = if (std.mem.trim(u8, text, " \t\r\n").len == 0)
            "Please inspect the attachments."
        else
            text;
        const full_text = try core.appendAttachmentPathsAlloc(a, base_text, attachments);
        defer a.free(full_text);
        if (!first_blk) try rb.appendByte(a, ',');
        try rb.appendRaw(a, "{\"type\":\"text\",\"text\":");
        try rb.appendQuoted(a, full_text);
        try rb.appendRaw(a, "}]}}");
    }
    return rb.buf.toOwnedSlice(a);
}

/// Drive a live Claude Code (`claude -p --input-format stream-json --output-format stream-json`) turn.
fn runClaudeLive(a: Allocator, daemon: *Daemon, spec: *const LiveTurnSpec, exe: []const u8, sink: *LiveSink) !void {
    const io = @import("../workspace/workspace.zig").sharedProcIo();

    const settings_snap = daemon.snapshotSettingsJsonAlloc() catch try a.dupe(u8, "{}");
    defer a.free(settings_snap);
    var probe_env = try buildChildEnv(a);
    defer probe_env.deinit();
    const session_hint = if (spec.thread_id.len > 0) spec.thread_id else spec.run_id;
    const claude_route = try providers.claudeRouteAlloc(a, daemon.data_dir, settings_snap, spec.model, session_hint, &probe_env);
    defer if (claude_route) |r| r.deinit(a);
    const route_fp: u64 = if (claude_route) |r| r.fingerprint else 0;
    const eff_model: []const u8 = if (claude_route) |r| r.upstream_model else spec.model;

    const cua_enabled = computerUseEnabledFromSettings(a, settings_snap);
    const pool_key = try std.fmt.allocPrint(a, "claude\x00{s}\x00{s}\x00{s}\x00{s}\x00{s}\x00{s}\x00{x}\x00{d}", .{ agent_sandbox.poolExe(spec.sandbox, exe), spec.cwd, spec.thread_id, eff_model, spec.effort, spec.permission_mode, route_fp, @intFromBool(cua_enabled) });
    defer a.free(pool_key);

    var entry: *warm_pool.WarmEntry = blk: {
        if (!spec.branch) {
            if (warm_pool.acquire(pool_key)) |warm| break :blk warm;
        }
        var env = try buildChildEnv(a);
        defer env.deinit();
        warm_pool.applyFastStartupEnv(&env);
        if (claude_route) |r| {
            for (r.strip_env) |k| _ = env.swapRemove(k);
            for ([_][]const u8{ "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_CUSTOM_HEADERS" }) |k| {
                if (!claudeRouteHasEnv(r.env_vars, k)) _ = env.swapRemove(k);
            }
            if (r.upstream_model.len > 0) {
                for ([_][]const u8{
                    "ANTHROPIC_SMALL_FAST_MODEL",
                    "ANTHROPIC_DEFAULT_HAIKU_MODEL",
                    "ANTHROPIC_DEFAULT_SONNET_MODEL",
                    "ANTHROPIC_DEFAULT_OPUS_MODEL",
                }) |k| {
                    if (!claudeRouteHasEnv(r.env_vars, k)) try env.put(k, r.upstream_model);
                }
            }
            for (r.env_vars) |ev| try env.put(ev.key, ev.value);
        }

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        try argv.appendSlice(a, &.{ exe, "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages" });
        const claude_full = spec.permission_mode.len == 0 or std.mem.eql(u8, spec.permission_mode, "full-access");
        if (claude_full) {
            try argv.appendSlice(a, &.{ "--permission-mode", "bypassPermissions", "--dangerously-skip-permissions" });
        } else if (std.mem.eql(u8, spec.permission_mode, "accept-edits") or std.mem.eql(u8, spec.permission_mode, "auto-accept-edits")) {
            try argv.appendSlice(a, &.{ "--permission-mode", "acceptEdits" });
        } else if (std.mem.eql(u8, spec.permission_mode, "auto")) {
            try argv.appendSlice(a, &.{ "--permission-mode", "auto" });
        } else if (std.mem.eql(u8, spec.permission_mode, "plan") or std.mem.eql(u8, spec.permission_mode, "approval-required")) {
            try argv.appendSlice(a, &.{ "--permission-mode", "plan" });
        }
        if (spec.provider_id.len > 0) try argv.appendSlice(a, &.{ "--resume", spec.provider_id });
        if (eff_model.len > 0) try argv.appendSlice(a, &.{ "--model", eff_model });
        if (spec.effort.len > 0) try argv.appendSlice(a, &.{ "--effort", spec.effort });
        var claude_mcp_cfg: ?[]u8 = null;
        defer if (claude_mcp_cfg) |cfg| a.free(cfg);
        var claude_settings_arg: ?[]u8 = null;
        defer if (claude_settings_arg) |cfg| a.free(cfg);
        const has_daemon_mcp = daemon.self_exe.len > 0 and daemon.data_dir.len > 0;
        if (has_daemon_mcp) {
            var grant_raw: [32]u8 = undefined;
            io.randomSecure(&grant_raw) catch {};
            const grant = std.fmt.bytesToHex(grant_raw, .lower);
            var rb: shared.json_raw.RawBuilder = .{};
            defer rb.deinit(a);
            try rb.appendRaw(a, "{\"mcpServers\":{");
            const defs = [_]struct { name: []const u8, cmd: []const u8 }{
                .{ .name = "kephal", .cmd = "mcp" },
                .{ .name = "kephal_browser", .cmd = "browser-mcp" },
                .{ .name = "kephal_computer", .cmd = "computer-mcp" },
            };
            var sf = true;
            for (defs) |def| {
                try rb.fieldKey(a, &sf, def.name);
                var df = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &df, "command", daemon.self_exe);
                try rb.fieldKey(a, &df, "args");
                try rb.beginArray(a);
                try rb.appendQuoted(a, def.cmd);
                try rb.appendRaw(a, ",\"--data-dir\",");
                try rb.appendQuoted(a, daemon.data_dir);
                try rb.appendRaw(a, ",\"--thread-id\",");
                try rb.appendQuoted(a, spec.thread_id);
                try rb.endArray(a);
                try rb.fieldKey(a, &df, "env");
                var ef = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &ef, "KEPHAL_WORKSPACE_TOKEN", &grant);
                if (spec.thread_id.len > 0) try rb.fieldString(a, &ef, "KEPHAL_THREAD_ID", spec.thread_id);
                try rb.endObject(a);
                try rb.endObject(a);
            }
            try rb.appendRaw(a, "}}");
            claude_mcp_cfg = try a.dupe(u8, rb.bytes());
            try argv.appendSlice(a, &.{ "--mcp-config", claude_mcp_cfg.? });
            if (!claude_full) try argv.appendSlice(a, &.{ "--allowedTools", claudeAllowedMcpTools(spec.permission_mode, cua_enabled) });
        }
        const guard_exe: []const u8 = if (has_daemon_mcp) daemon.self_exe else "";
        if (claude_route) |r| {
            const merged_json = try buildClaudeSettingsJsonAlloc(a, guard_exe, cua_enabled, r);
            defer a.free(merged_json);
            if (daemon.data_dir.len > 0 and !std.mem.eql(u8, daemon.data_dir, ":memory:")) {
                // Stage route settings in a private 0600 file under `runtime-profiles/claude/`
                // so credentials override `~/.claude/settings.json` `env` without exposing tokens on argv.
                claude_settings_arg = try stageClaudeRouteSettingsFileAlloc(a, io, daemon.data_dir, session_hint, merged_json);
                try argv.appendSlice(a, &.{ "--settings", claude_settings_arg.? });
            } else {
                claude_settings_arg = try a.dupe(u8, merged_json);
                try argv.appendSlice(a, &.{ "--settings", claude_settings_arg.? });
            }
        } else if (guard_exe.len > 0) {
            claude_settings_arg = buildClaudeDesktopGuardSettingsJsonAlloc(a, guard_exe, cua_enabled) catch null;
            if (claude_settings_arg) |guard_json| {
                try argv.appendSlice(a, &.{ "--settings", guard_json });
            }
        }

        var child = try std.process.spawn(io, .{
            .argv = try agent_sandbox.wrapArgv(spec.sandbox, argv.items, &env),
            .cwd = if (spec.cwd.len > 0) .{ .path = spec.cwd } else .inherit,
            .environ_map = &env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = thread_lock.child_pgid,
            .create_no_window = true,
        });
        const err_f = child.stderr;
        child.stderr = null;
        break :blk try warm_pool.createEntry(pool_key, child, err_f);
    };
    if (entry.child.id) |pid| daemon.registerActivePid(spec.run_id, pid);

    defer {
        daemon.unregisterCodexControl(spec.run_id);
        daemon.unregisterActivePid(spec.run_id);
        if (sink.outcome.completed and !sink.outcome.failed and !daemon.isRunCancelled(spec.run_id)) {
            if (sink.outcome.bound_session_id.len != 0 or spec.provider_id.len != 0) {
                entry.idle_ms = warm_pool.claude_resume_idle_ms;
            }
            warm_pool.release(entry);
        } else {
            const group_pid = entry.child.id;
            if (!sink.outcome.completed and !sink.outcome.failed and sink.outcome.error_message.len == 0) {
                if (entry.stderr) |se| {
                    const detail = se.copySummaryAlloc(a);
                    if (detail.len > 0) sink.outcome.error_message = detail else a.free(detail);
                }
            }
            entry.killAndDestroy();
            if (group_pid) |gp| if (daemon.isRunCancelled(spec.run_id)) thread_lock.killCancelledGroup(gp);
        }
    }

    var claude_rt = try reg.claude.ClaudeAdapter.init(a, exe);
    defer claude_rt.deinit();

    var claude_in_flight: std.atomic.Value(i32) = .init(1);
    if (entry.child.stdin) |*in_f| {
        const msg_line = try buildClaudeUserMessageAlloc(a, io, spec.prompt, spec.attachments);
        defer a.free(msg_line);
        // Keep stdin open so the Claude process accepts live mid-turn steering and remains warm for subsequent turns!
        try writeJsonLine(io, in_f, msg_line);
        daemon.registerClaudeControl(
            spec.run_id,
            spec.thread_id,
            spec.epoch,
            io,
            in_f,
            &claude_in_flight,
            &sink.pending_steer_split,
        );
    }

    const full_access = spec.permission_mode.len == 0 or std.mem.eql(u8, spec.permission_mode, "full-access");
    const Ctx = struct {
        a: Allocator,
        io: std.Io,
        daemon: *Daemon,
        spec: *const LiveTurnSpec,
        stdin_f: ?*std.Io.File,
        rt: *reg.claude.ClaudeAdapter,
        sink: *LiveSink,
        full_access: bool,
    };
    var cctx: Ctx = .{
        .a = a,
        .io = io,
        .daemon = daemon,
        .spec = spec,
        .stdin_f = if (entry.child.stdin) |*inf| inf else null,
        .rt = &claude_rt,
        .sink = sink,
        .full_access = full_access,
    };
    var scanner: core.NdjsonScanner = .{};
    defer scanner.deinit(a);
    if (entry.child.stdout) |*out_f| {
        var buf: [8192]u8 = undefined;
        while (!sink.outcome.completed and !sink.outcome.failed and !daemon.isRunCancelled(spec.run_id)) {
            const n = out_f.readStreaming(io, &.{&buf}) catch break;
            if (n == 0) break;
            try scanner.feed(a, buf[0..n], &cctx, struct {
                fn onLine(ptr: *anyopaque, line: []const u8) void {
                    const c: *Ctx = @ptrCast(@alignCast(ptr));
                    const trimmed = std.mem.trim(u8, line, " \t\r\n");
                    if (trimmed.len > 0 and trimmed[0] == '{' and std.mem.indexOf(u8, trimmed, "\"control_request\"") != null) {
                        if (std.json.parseFromSlice(std.json.Value, c.a, trimmed, .{})) |parsed| {
                            defer parsed.deinit();
                            if (parsed.value == .object and std.mem.eql(u8, jsonObjStr(parsed.value.object, "type"), "control_request")) {
                                const req_id = jsonObjStr(parsed.value.object, "request_id");
                                if (req_id.len > 0 and c.stdin_f != null) {
                                    const req_obj = if (parsed.value.object.get("request")) |rv| (if (rv == .object) rv.object else null) else null;
                                    const tool_name = jsonObjStr(req_obj, "tool_name");
                                    const input_v = if (req_obj) |ro| ro.get("input") else null;
                                    if (std.ascii.eqlIgnoreCase(tool_name, "AskUserQuestion")) {
                                        const input_obj = if (input_v != null and input_v.? == .object) input_v.?.object else null;
                                        const norm_sum = (normalizeRuntimeQuestionsAlloc(c.a, input_obj) catch null) orelse (if (input_v) |iv| (std.json.Stringify.valueAlloc(c.a, iv, .{}) catch return) else (c.a.dupe(u8, "{}") catch return));
                                        defer c.a.free(norm_sum);
                                        const dec_opt = promptRuntimeCardAlloc(c.a, c.daemon, c.spec, "item/tool/requestUserInput", norm_sum, 600);
                                        defer if (dec_opt) |d| c.a.free(d);
                                        const reply = if (dec_opt) |dec| blk: {
                                            if (std.mem.startsWith(u8, dec, "answer:")) {
                                                const updated_json = formatClaudeAskUpdatedInputAlloc(c.a, input_v, dec) catch return;
                                                defer c.a.free(updated_json);
                                                break :blk std.fmt.allocPrint(c.a, "{{\"type\":\"control_response\",\"response\":{{\"subtype\":\"success\",\"request_id\":\"{s}\",\"response\":{{\"behavior\":\"allow\",\"updatedInput\":{s}}}}}}}", .{ req_id, updated_json }) catch return;
                                            }
                                            break :blk std.fmt.allocPrint(c.a, "{{\"type\":\"control_response\",\"response\":{{\"subtype\":\"success\",\"request_id\":\"{s}\",\"response\":{{\"behavior\":\"deny\",\"message\":\"User declined\"}}}}}}", .{req_id}) catch return;
                                        } else (std.fmt.allocPrint(c.a, "{{\"type\":\"control_response\",\"response\":{{\"subtype\":\"success\",\"request_id\":\"{s}\",\"response\":{{\"behavior\":\"deny\",\"message\":\"Cancelled\"}}}}}}", .{req_id}) catch return);
                                        defer c.a.free(reply);
                                        const g_io = std.Io.Threaded.global_single_threaded.io();
                                        c.daemon.pid_mu.lockUncancelable(g_io);
                                        defer c.daemon.pid_mu.unlock(g_io);
                                        writeJsonLine(c.io, c.stdin_f.?, reply) catch {};
                                        return;
                                    } else {
                                        const allow = if (c.full_access) true else blk: {
                                            const sum_json = if (req_obj) |ro| (std.json.Stringify.valueAlloc(c.a, std.json.Value{ .object = ro }, .{}) catch break :blk false) else (c.a.dupe(u8, "{}") catch break :blk false);
                                            defer c.a.free(sum_json);
                                            const dec = promptRuntimeCardAlloc(c.a, c.daemon, c.spec, "item/commandExecution/requestApproval", sum_json, 300) orelse break :blk false;
                                            defer c.a.free(dec);
                                            break :blk std.mem.eql(u8, dec, "accept") or std.mem.eql(u8, dec, "acceptForSession") or std.mem.eql(u8, dec, "allow") or std.mem.eql(u8, dec, "allow_once") or std.mem.eql(u8, dec, "allow_always");
                                        };
                                        const reply = if (allow)
                                            (std.fmt.allocPrint(c.a, "{{\"type\":\"control_response\",\"response\":{{\"subtype\":\"success\",\"request_id\":\"{s}\",\"response\":{{\"behavior\":\"allow\"}}}}}}", .{req_id}) catch return)
                                        else
                                            (std.fmt.allocPrint(c.a, "{{\"type\":\"control_response\",\"response\":{{\"subtype\":\"success\",\"request_id\":\"{s}\",\"response\":{{\"behavior\":\"deny\",\"message\":\"Denied\"}}}}}}", .{req_id}) catch return);
                                        defer c.a.free(reply);
                                        const g_io = std.Io.Threaded.global_single_threaded.io();
                                        c.daemon.pid_mu.lockUncancelable(g_io);
                                        defer c.daemon.pid_mu.unlock(g_io);
                                        writeJsonLine(c.io, c.stdin_f.?, reply) catch {};
                                        return;
                                    }
                                }
                            }
                        } else |_| {}
                    }
                    if (trimmed.len > 0 and trimmed[0] == '{' and std.mem.indexOf(u8, trimmed, "\"result\"") != null) {
                        if (std.json.parseFromSlice(std.json.Value, c.a, trimmed, .{})) |parsed| {
                            defer parsed.deinit();
                            if (parsed.value == .object and std.mem.eql(u8, jsonObjStr(parsed.value.object, "type"), "result")) {
                                if (c.daemon.consumeClaudeResult(c.spec.run_id)) {
                                    // Superseded turn finished after a mid-turn steer interrupted it;
                                    // keep reading the live stdout stream for the steered follow-up turn.
                                    c.rt.resetOpenBlocks();
                                    LiveSink.onEvent(c.sink, .{ .kind = .stream_pause });
                                    return;
                                }
                            }
                        } else |_| {}
                    }
                    const ts: core.TurnSink = .{ .ctx = c.sink, .emit_fn = LiveSink.onEvent };
                    c.rt.handleStreamLine(line, ts) catch {};
                }
            }.onLine);
        }
    }
}

/// Drive a live Pi (`pi --mode rpc`) turn with clean extension isolation, `get_state` session binding,
/// native base64 image forwarding, thinking level mapping, UI auto-replies, and stderr diagnostics.
/// Go dim Adapter.Execute. The turn logic lives in dim_live.zig.
fn runDimLive(a: Allocator, daemon: *Daemon, spec: *const LiveTurnSpec, exe: []const u8, sink: *LiveSink) !void {
    var env = try buildChildEnv(a);
    defer env.deinit();
    dim_live.stripEnv(&env);
    const Ctx = struct {
        daemon: *Daemon,
        spec: *const LiveTurnSpec,
        fn cancelled(p: *anyopaque) bool {
            const c: *@This() = @ptrCast(@alignCast(p));
            return c.daemon.isRunCancelled(c.spec.run_id) or c.daemon.stopping.load(.acquire);
        }
        fn ask(p: *anyopaque, al: Allocator, method: []const u8, summary_json: []const u8) ?[]u8 {
            const c: *@This() = @ptrCast(@alignCast(p));
            // Go approvalTTL: question and approval cards expire after 10 minutes.
            return promptRuntimeCardAlloc(al, c.daemon, c.spec, method, summary_json, 600);
        }
    };
    var ctx: Ctx = .{ .daemon = daemon, .spec = spec };
    const settings = daemon.snapshotSettingsJsonAlloc() catch null;
    defer if (settings) |s| daemon.allocator.free(s);
    var inbox: dim_steer.Inbox = .{ .a = a };
    defer inbox.deinit();
    daemon.registerDimControl(spec.run_id, spec.thread_id, spec.epoch, &inbox, &sink.pending_steer_split);
    defer daemon.unregisterCodexControl(spec.run_id);
    dim_live.runTurn(a, .{
        .exe = exe,
        .data_dir = daemon.data_dir,
        .env = &env,
        .cwd = spec.cwd,
        .prompt = spec.prompt,
        .model = spec.model,
        .effort = spec.effort,
        .permission_mode = spec.permission_mode,
        .service_tier = spec.service_tier,
        .session_id = spec.provider_id,
        .self_exe = daemon.self_exe,
        .thread_id = spec.thread_id,
        .run_id = spec.run_id,
        .settings_json = settings orelse "",
        .steer = &inbox,
    }, .{ .ctx = sink, .emit_fn = LiveSink.onEvent }, .{ .ctx = &ctx, .cancelled = Ctx.cancelled, .ask = Ctx.ask });
}

fn runPiLive(a: Allocator, daemon: *Daemon, spec: *const LiveTurnSpec, exe: []const u8, sink: *LiveSink) !void {
    const io = @import("../workspace/workspace.zig").sharedProcIo();
    const thinking = mapEffortToPiThinking(spec.effort);

    const settings_snap = daemon.snapshotSettingsJsonAlloc() catch try a.dupe(u8, "{}");
    defer a.free(settings_snap);
    var probe_env = try buildChildEnv(a);
    defer probe_env.deinit();
    const session_hint = if (spec.thread_id.len > 0) spec.thread_id else spec.run_id;
    const pi_route = try providers.piRouteAlloc(a, daemon.data_dir, settings_snap, spec.model, session_hint, &probe_env);
    defer if (pi_route) |r| r.deinit(a);
    const route_fp: u64 = if (pi_route) |r| r.fingerprint else 0;
    const eff_model: []const u8 = if (pi_route) |r| r.upstream_model else spec.model;

    const pool_key = try std.fmt.allocPrint(a, "pi\x00{s}\x00{s}\x00{s}\x00{s}\x00{s}\x00{x}", .{ agent_sandbox.poolExe(spec.sandbox, exe), spec.cwd, spec.thread_id, eff_model, thinking, route_fp });
    defer a.free(pool_key);

    var reused_warm = false;
    var entry: *warm_pool.WarmEntry = blk: {
        if (!spec.branch) {
            if (warm_pool.acquire(pool_key)) |warm| {
                reused_warm = true;
                break :blk warm;
            }
        }
        var env = try buildChildEnv(a);
        defer env.deinit();
        warm_pool.applyFastStartupEnv(&env);
        try env.put("PYTHONUTF8", "1");
        try env.put("PYTHONIOENCODING", "utf-8");
        if (pi_route) |r| {
            try env.put("PI_CODING_AGENT_DIR", r.agent_dir);
        }

        const launch = try warm_pool.resolvePiDirectLaunchAlloc(a, io, exe, &env);
        defer launch.deinit(a);

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        try argv.append(a, launch.exe);
        if (launch.prefix_arg) |pa| try argv.append(a, pa);
        // Isolate from unmanaged host ~/.pi/agent extensions (which can fail startup when expired/broken),
        // matching Go `pi_materializer.go` clean startup flags while still using Pi's auth.json OAuth logins.
        try argv.appendSlice(a, &.{ "--mode", "rpc", "--no-extensions", "--no-themes", "--no-prompt-templates", "--no-approve" });
        if (pi_route) |r| try argv.appendSlice(a, &.{ "--provider", r.provider_id });
        if (eff_model.len > 0) try argv.appendSlice(a, &.{ "--model", eff_model });
        if (thinking.len > 0) try argv.appendSlice(a, &.{ "--thinking", thinking });
        if (spec.provider_id.len > 0) {
            const usable = if (looksLikeFilePath(spec.provider_id))
                (if (std.Io.Dir.cwd().statFile(io, spec.provider_id, .{})) |_| true else |_| false)
            else
                true;
            if (usable) try argv.appendSlice(a, &.{ "--session", spec.provider_id });
        }

        var child = try std.process.spawn(io, .{
            .argv = try agent_sandbox.wrapArgv(spec.sandbox, argv.items, &env),
            .cwd = if (spec.cwd.len > 0) .{ .path = spec.cwd } else .inherit,
            .environ_map = &env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = thread_lock.child_pgid,
            .create_no_window = true,
        });
        const err_f = child.stderr;
        child.stderr = null;
        break :blk try warm_pool.createEntry(pool_key, child, err_f);
    };
    if (entry.child.id) |pid| daemon.registerActivePid(spec.run_id, pid);

    defer {
        daemon.unregisterCodexControl(spec.run_id);
        daemon.unregisterActivePid(spec.run_id);
        if (sink.outcome.completed and !sink.outcome.failed and !daemon.isRunCancelled(spec.run_id)) {
            warm_pool.release(entry);
        } else {
            const group_pid = entry.child.id;
            if (!sink.outcome.completed and !sink.outcome.failed and sink.outcome.error_message.len == 0) {
                if (entry.stderr) |se| {
                    const detail = se.copySummaryAlloc(a);
                    if (detail.len > 0) sink.outcome.error_message = detail else a.free(detail);
                }
            }
            entry.killAndDestroy();
            if (group_pid) |gp| if (daemon.isRunCancelled(spec.run_id)) thread_lock.killCancelledGroup(gp);
        }
    }

    var pi_rt = try reg.pi.PiAdapter.init(a, exe);
    defer pi_rt.deinit();

    // Prepare prompt payload & base64 images upfront so we send immediately.
    var img_inputs: std.ArrayList(reg.pi.PiImageInput) = .empty;
    defer {
        for (img_inputs.items) |im| a.free(im.base64_data);
        img_inputs.deinit(a);
    }
    var non_images: std.ArrayList(core.OwnedAttachment) = .empty;
    defer non_images.deinit(a);
    for (spec.attachments) |att| {
        const mime = core.imageMimeFor(att.mime_type, att.path, att.name);
        if (mime.len > 0 and att.path.len > 0) {
            if (try readBase64ImageAlloc(a, io, att.path)) |b64| {
                try img_inputs.append(a, .{ .mime_type = mime, .base64_data = b64 });
                continue;
            }
        }
        try non_images.append(a, att);
    }
    const base_msg = if (std.mem.trim(u8, spec.prompt, " \t\r\n").len == 0 and img_inputs.items.len > 0)
        "Please inspect the attached image(s)."
    else
        spec.prompt;
    const prompt_text = try core.appendAttachmentPathsAlloc(a, base_msg, non_images.items);
    defer a.free(prompt_text);
    const req_id_s = try std.fmt.allocPrint(a, "p{d}", .{entry.next_rpc_id});
    defer a.free(req_id_s);
    entry.next_rpc_id += 1;
    const prompt_cmd = try pi_rt.buildPromptCommandWithImagesAlloc(req_id_s, prompt_text, img_inputs.items);
    defer a.free(prompt_cmd);

    const stdin_f = &(entry.child.stdin orelse return error.MissingStdin);
    const stdout_f = &(entry.child.stdout orelse return error.MissingStdout);

    // Warm process already completed `get_state` on turn 1 — send prompt immediately!
    if (reused_warm) {
        daemon.registerPiControl(spec.run_id, spec.thread_id, spec.epoch, io, stdin_f, &sink.pending_steer_split);
        try writeJsonLine(io, stdin_f, prompt_cmd);
    } else {
        try writeJsonLine(io, stdin_f, "{\"id\":\"init-state\",\"type\":\"get_state\"}");
    }

    const full_access = spec.permission_mode.len == 0 or std.mem.eql(u8, spec.permission_mode, "full-access") or std.mem.eql(u8, spec.permission_mode, "auto");
    const Ctx = struct {
        a: Allocator,
        io: std.Io,
        daemon: *Daemon,
        spec: *const LiveTurnSpec,
        stdin_f: *std.Io.File,
        rt: *reg.pi.PiAdapter,
        sink: *LiveSink,
        prompt_cmd: []const u8,
        prompt_sent: bool = false,
        full_access: bool,

        fn onLine(ptr: *anyopaque, line: []const u8) void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            if (trimmed.len == 0 or trimmed[0] != '{') return;

            // Inspect line for `init-state` completion and `extension_ui_request` auto-reply.
            if (std.json.parseFromSlice(std.json.Value, c.a, trimmed, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    const obj = parsed.value.object;
                    const t = if (obj.get("type")) |v| (if (v == .string) v.string else "") else "";
                    if (std.mem.eql(u8, t, "extension_ui_request")) {
                        const req_id = jsonObjStr(obj, "id");
                        const method = jsonObjStr(obj, "method");
                        if (req_id.len > 0 and (std.mem.eql(u8, method, "confirm") or std.mem.eql(u8, method, "select") or std.mem.eql(u8, method, "input") or std.mem.eql(u8, method, "editor"))) {
                            if (std.mem.eql(u8, method, "confirm") and c.full_access) {
                                if (c.rt.buildUiResponseAlloc(req_id, true, "") catch null) |r| {
                                    defer c.a.free(r);
                                    writeJsonLine(c.io, c.stdin_f, r) catch {};
                                }
                                return;
                            }
                            // Convert Pi extension_ui_request into Kephal's native Ask Card (`item/tool/requestUserInput`).
                            const q_text = blk: {
                                const msg = jsonObjStr(obj, "message");
                                if (msg.len > 0) break :blk msg;
                                const ttl = jsonObjStr(obj, "title");
                                if (ttl.len > 0) break :blk ttl;
                                break :blk "Pi asks for input";
                            };
                            var qb: shared.json_raw.RawBuilder = .{};
                            defer qb.deinit(c.a);
                            var built = false;
                            if (qb.appendRaw(c.a, "{\"questions\":[{\"id\":\"q1\",\"question\":")) |_| {
                                qb.appendQuoted(c.a, q_text) catch {};
                                if (std.mem.eql(u8, method, "confirm")) {
                                    qb.appendRaw(c.a, ",\"options\":[{\"label\":\"Confirm\"},{\"label\":\"Cancel\"}]") catch {};
                                } else if (obj.get("options")) |ov| if (ov == .array and ov.array.items.len > 0) {
                                    qb.appendRaw(c.a, ",\"options\":[") catch {};
                                    var first_o = true;
                                    for (ov.array.items) |opt| {
                                        const lbl = switch (opt) {
                                            .string => |s| s,
                                            .object => |mo| jsonObjStr(mo, "label"),
                                            else => "",
                                        };
                                        if (lbl.len == 0) continue;
                                        if (!first_o) qb.appendByte(c.a, ',') catch {} else first_o = false;
                                        qb.appendRaw(c.a, "{\"label\":") catch {};
                                        qb.appendQuoted(c.a, lbl) catch {};
                                        qb.appendByte(c.a, '}') catch {};
                                    }
                                    qb.appendByte(c.a, ']') catch {};
                                };
                                qb.appendRaw(c.a, "}]}") catch {};
                                built = true;
                            } else |_| {}
                            const dec_opt = if (built) promptRuntimeCardAlloc(c.a, c.daemon, c.spec, "item/tool/requestUserInput", qb.bytes(), 600) else null;
                            defer if (dec_opt) |d| c.a.free(d);
                            var chosen_val: ?[]u8 = null;
                            defer if (chosen_val) |cv| c.a.free(cv);
                            if (dec_opt) |dec| {
                                if (std.mem.startsWith(u8, dec, "answer:")) {
                                    if (std.json.parseFromSlice(std.json.Value, c.a, dec["answer:".len..], .{})) |ap| {
                                        defer ap.deinit();
                                        if (ap.value == .object) {
                                            if (ap.value.object.get("q1")) |qv| {
                                                if (qv == .string) chosen_val = c.a.dupe(u8, qv.string) catch null else if (qv == .array and qv.array.items.len > 0 and qv.array.items[0] == .string) chosen_val = c.a.dupe(u8, qv.array.items[0].string) catch null;
                                            }
                                        }
                                    } else |_| {}
                                }
                            }
                            const reply = if (std.mem.eql(u8, method, "confirm"))
                                (c.rt.buildUiResponseAlloc(req_id, if (chosen_val) |cv| std.ascii.eqlIgnoreCase(cv, "Confirm") else false, "") catch null)
                            else if (chosen_val) |cv|
                                (c.rt.buildUiResponseAlloc(req_id, true, cv) catch null)
                            else
                                (std.fmt.allocPrint(c.a, "{{\"type\":\"extension_ui_response\",\"id\":\"{s}\",\"cancelled\":true}}", .{req_id}) catch null);
                            if (reply) |r| {
                                defer c.a.free(r);
                                writeJsonLine(c.io, c.stdin_f, r) catch {};
                            }
                            return;
                        }
                    }
                    const ts: core.TurnSink = .{ .ctx = c.sink, .emit_fn = LiveSink.onEvent };
                    c.rt.handleEventLine(trimmed, ts) catch {};
                    if (!c.prompt_sent and std.mem.eql(u8, t, "response")) {
                        const rid = if (obj.get("id")) |v| (if (v == .string) v.string else "") else "";
                        const ok = if (obj.get("success")) |v| (v == .bool and v.bool) else false;
                        if (std.mem.eql(u8, rid, "init-state") and ok and !c.sink.outcome.failed) {
                            c.prompt_sent = true;
                            c.daemon.registerPiControl(
                                c.spec.run_id,
                                c.spec.thread_id,
                                c.spec.epoch,
                                c.io,
                                c.stdin_f,
                                &c.sink.pending_steer_split,
                            );
                            writeJsonLine(c.io, c.stdin_f, c.prompt_cmd) catch {
                                c.sink.outcome.failed = true;
                                c.sink.outcome.error_message = c.a.dupe(u8, "Failed to write prompt to Pi RPC stdin.") catch &.{};
                            };
                        }
                    }
                    return;
                }
            } else |_| {}

            const ts: core.TurnSink = .{ .ctx = c.sink, .emit_fn = LiveSink.onEvent };
            c.rt.handleEventLine(trimmed, ts) catch {};
        }
    };

    var pctx: Ctx = .{
        .a = a,
        .io = io,
        .daemon = daemon,
        .spec = spec,
        .stdin_f = stdin_f,
        .rt = &pi_rt,
        .sink = sink,
        .prompt_cmd = prompt_cmd,
        .prompt_sent = reused_warm,
        .full_access = full_access,
    };
    var scanner: core.NdjsonScanner = .{};
    defer scanner.deinit(a);
    var buf: [8192]u8 = undefined;
    while (!sink.outcome.completed and !sink.outcome.failed and !daemon.isRunCancelled(spec.run_id)) {
        const n = stdout_f.readStreaming(io, &.{&buf}) catch break;
        if (n == 0) break;
        try scanner.feed(a, buf[0..n], &pctx, Ctx.onLine);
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
        .model = spec.model,
        .epoch = spec.epoch,
        .turn_start_ms = std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds(),
    };
    defer {
        sink.outcome.deinit(a);
        sink.deinit();
    }

    const rt = if (spec.runtime.len > 0) spec.runtime else "codex";

    // Acquire cross-process thread + session lock BEFORE spawning any runtime subprocess.
    var lock_guard: ?thread_lock.TurnLockGuard = null;
    defer {
        // Always release OS cross-process locks BEFORE releasing the thread lease and
        // draining the next queued run — even on early OOM / finalization error paths.
        if (lock_guard) |*g| g.release();
        lock_guard = null;
        daemon.finishThreadLeaseAndDrain(spec.thread_id, spec.run_id, spec.epoch);
    }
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

    if (!sink.outcome.cancelled and !sink.outcome.failed) {
        const exe_opt: ?[]u8 = blk: {
            const io = std.Io.Threaded.global_single_threaded.io();
            daemon.actor_mu.lockUncancelable(io);
            const pcopy = a.dupe(u8, daemon.probe_json) catch "";
            daemon.actor_mu.unlock(io);
            defer if (pcopy.len > 0) a.free(pcopy);
            break :blk resolveRuntimeExeAlloc(a, daemon.data_dir, pcopy, rt) catch a.dupe(u8, rt) catch null;
        };
        if (exe_opt) |exe| {
            defer a.free(exe);

            // OS sandbox of the agent CLI (Go applySandboxToSpec). Backend "none" keeps the host.
            var sb = agent_sandbox.prepare(a, daemon, spec.thread_id, rt, exe, spec.cwd);
            defer sb.deinit();
            if (sb.warning.len > 0) std.log.warn("sandbox: runtime={s} thread={s}: {s}", .{ rt, spec.thread_id, sb.warning });
            spec.sandbox = &sb;
            defer spec.sandbox = null;

            // The expanded prompt is private to this runtime call. Keep the
            // original titled reference for the timeline, retries and Run.Input.
            // Resolve the 4-layer handoff plan (full / delta / auto-downgrade on parked overflow).
            const original = spec.prompt;
            const saved_provider_id = spec.provider_id;
            const hplan = session_handoff.resolvePlan(a, daemon, spec);
            spec.handoff_plan = hplan;
            if (hplan.downgraded_from_parked) {
                spec.provider_id = @constCast("");
            }
            defer spec.provider_id = saved_provider_id;

            var expanded: ?[]u8 = null;
            spec.raw_prompt = original;
            if (std.mem.eql(u8, rt, "codex")) {
                // Codex tries native `thread/inject_items` inside runCodexLive and falls back
                // to inline `<session_handoff>` if unsupported, so only expand `【...】` refs here.
                expanded = expandLinkedReferencesAlloc(a, daemon, spec) catch null;
                if (expanded) |prompt| spec.prompt = prompt;
            } else {
                expanded = buildTurnPromptAlloc(a, daemon, spec) catch null;
                if (expanded) |prompt| spec.prompt = prompt;
            }
            if (contextPlan(rt, spec.provider_id, spec.branch) != .prompt_handoff) {
                if (@import("native_cache.zig").resumePromptAlloc(a, daemon, spec) catch null) |resumed| {
                    if (expanded) |prompt| a.free(prompt);
                    expanded = resumed;
                    spec.prompt = resumed;
                }
            }
            const has_workspace_mcp = daemon.self_exe.len > 0 and daemon.data_dir.len > 0;
            if (appendInteractiveAskContextAlloc(a, rt, spec.role, spec.thread_id, has_workspace_mcp, spec.prompt) catch null) |with_ask| {
                if (expanded) |prompt| a.free(prompt);
                expanded = with_ask;
                spec.prompt = with_ask;
            }
            if (has_workspace_mcp) {
                if (daemon.snapshotSettingsJsonAlloc()) |settings_snap| {
                    defer daemon.allocator.free(settings_snap);
                    if (cua.extractConfigAlloc(a, settings_snap)) |cua_ex| {
                        defer cua_ex.deinit(a);
                        if (cua_ex.cfg.enabled) {
                            const drv_opt = cua.resolveDriverBinaryAlloc(a, cua_ex.cfg.driver_path) catch null;
                            defer if (drv_opt) |dp| a.free(dp);
                            if (appendComputerUseContextAlloc(
                                a,
                                rt,
                                spec.role,
                                spec.permission_mode,
                                spec.thread_id,
                                has_workspace_mcp,
                                cua_ex.cfg.enabled,
                                drv_opt != null,
                                spec.prompt,
                            ) catch null) |with_cua| {
                                if (expanded) |prompt| a.free(prompt);
                                expanded = with_cua;
                                spec.prompt = with_cua;
                            }
                        }
                    } else |_| {}
                } else |_| {}
            }
            defer if (expanded) |prompt| {
                spec.prompt = original;
                a.free(prompt);
            };

            const run_err: ?anyerror = blk: {
                if (sb.err.len > 0) {
                    sink.outcome.error_message = a.dupe(u8, sb.err) catch &.{};
                    break :blk error.SandboxUnavailable;
                }
                if (std.mem.eql(u8, rt, "codex")) {
                    runCodexLive(a, daemon, spec, exe, &sink, &lock_guard.?) catch |err| break :blk err;
                } else if (std.mem.eql(u8, rt, "agy")) {
                    runAgyLive(a, daemon, spec, exe, &sink) catch |err| break :blk err;
                } else if (std.mem.eql(u8, rt, "claude")) {
                    runClaudeLive(a, daemon, spec, exe, &sink) catch |err| break :blk err;
                } else if (std.mem.eql(u8, rt, "pi")) {
                    runPiLive(a, daemon, spec, exe, &sink) catch |err| break :blk err;
                } else if (std.mem.eql(u8, rt, opencode.runtime_id)) {
                    runOpenCodeLive(a, daemon, spec, exe, &sink) catch |err| break :blk err;
                } else if (std.mem.eql(u8, rt, "dim")) {
                    runDimLive(a, daemon, spec, exe, &sink) catch |err| break :blk err;
                } else {
                    sink.outcome.failed = true;
                    sink.outcome.error_message = std.fmt.allocPrint(a, "Runtime '{s}' live runner is not active on this host yet.", .{rt}) catch &.{};
                }
                break :blk null;
            };

            if (daemon.isRunCancelled(spec.run_id)) {
                sink.finishReasoningIfOpen();
                sink.finishAssistantIfOpen();
                sink.finishOpenTools("interrupted");
                sink.outcome.cancelled = true;
                sink.outcome.failed = false;
            } else if (run_err) |err| {
                sink.finishReasoningIfOpen();
                sink.finishAssistantIfOpen();
                sink.finishOpenTools("failed");
                sink.outcome.failed = true;
                if (sink.outcome.error_message.len == 0) {
                    sink.outcome.error_message = std.fmt.allocPrint(a, "Failed to run {s} ({s}): {s}", .{ rt, exe, @errorName(err) }) catch &.{};
                }
            } else if (!sink.outcome.completed and !sink.outcome.failed) {
                if (sink.outcome.text_bytes > 0) {
                    LiveSink.onEvent(&sink, .{ .kind = .completed });
                } else {
                    sink.finishReasoningIfOpen();
                    sink.finishOpenTools("failed");
                    sink.outcome.failed = true;
                    if (sink.outcome.error_message.len == 0) {
                        sink.outcome.error_message = std.fmt.allocPrint(a, "{s} exited before returning a response.", .{rt}) catch &.{};
                    }
                }
            }
        } else {
            sink.outcome.failed = true;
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
        var ts_buf: [32]u8 = undefined;
        const ts = formatIsoNowBuf(&ts_buf);
        sink.upsertEntry(eid, seq, "result", final_state, msg, final_state, ts, ts, null);
    }

    // Persist final Run state + bound ProviderID on thread + emit RunFinished (fenced by writer epoch!).
    // Never early-return from finalization: on OOM while assembling full Run JSON, fall back to a
    // stack-formatted terminal JSON so SQLite, RunFinished events, and queue draining always complete.
    {
        const io = std.Io.Threaded.global_single_threaded.io();
        daemon.actor_mu.lockUncancelable(io);
        defer daemon.actor_mu.unlock(io);

        if (daemon.isCurrentWriterLocked(spec.thread_id, spec.run_id, spec.epoch)) {
            var finished_buf: [32]u8 = undefined;
            const finished_at = formatIsoNowBuf(&finished_buf);

            const effective_bound_sid = if (sink.outcome.bound_session_id.len > 0)
                sink.outcome.bound_session_id
            else if (!spec.handoff_plan.downgraded_from_parked)
                spec.provider_id
            else
                "";
            const persist_bound_session = effective_bound_sid.len > 0 and ((!sink.outcome.failed and !sink.outcome.cancelled) or
                sink.outcome.text_bytes > 0 or
                sink.outcome.tool_events > 0);
            var rrb: shared.json_raw.RawBuilder = .{};
            defer rrb.deinit(a);
            const build_res = (struct {
                fn build(
                    alloc: Allocator,
                    b: *shared.json_raw.RawBuilder,
                    sp: *const LiveTurnSpec,
                    runtime_name: []const u8,
                    bound_sid: []const u8,
                    err_msg: []const u8,
                    state: []const u8,
                    fin_at: []const u8,
                ) !void {
                    var rf = true;
                    try b.beginObject(alloc);
                    try b.fieldString(alloc, &rf, "ID", sp.run_id);
                    try b.fieldString(alloc, &rf, "ThreadID", sp.thread_id);
                    try b.fieldString(alloc, &rf, "Kind", "agent");
                    try b.fieldString(alloc, &rf, "Runtime", runtime_name);
                    if (sp.model.len > 0) try b.fieldString(alloc, &rf, "Model", sp.model);
                    try b.fieldString(alloc, &rf, "Input", sp.prompt);
                    try b.fieldString(alloc, &rf, "ProviderID", bound_sid);
                    try b.fieldString(alloc, &rf, "WriterID", sp.writer_id);
                    try b.fieldString(alloc, &rf, "Detail", err_msg);
                    try b.fieldString(alloc, &rf, "State", state);
                    try b.fieldInt(alloc, &rf, "Epoch", @as(i64, @intCast(sp.epoch)));
                    try b.fieldString(alloc, &rf, "CreatedAt", sp.created_at);
                    try b.fieldString(alloc, &rf, "StartedAt", sp.started_at);
                    try b.fieldString(alloc, &rf, "FinishedAt", fin_at);
                    try b.endObject(alloc);
                }
            }).build(
                a,
                &rrb,
                spec,
                rt,
                if (persist_bound_session) effective_bound_sid else spec.provider_id,
                sink.outcome.error_message,
                final_state,
                finished_at,
            );
            var fallback_buf: [512]u8 = undefined;
            const final_run_json: []const u8 = if (build_res) |_|
                rrb.bytes()
            else |_|
                std.fmt.bufPrint(
                    &fallback_buf,
                    "{{\"ID\":{f},\"ThreadID\":{f},\"Kind\":\"agent\",\"State\":\"{s}\",\"Detail\":\"Internal turn finalization error\",\"FinishedAt\":\"{s}\"}}",
                    .{ std.json.fmt(spec.run_id, .{}), std.json.fmt(spec.thread_id, .{}), final_state, finished_at },
                ) catch "{\"State\":\"failed\",\"Detail\":\"Internal turn finalization error\"}";

            daemon.store.updateRunJson(spec.run_id, final_state, final_run_json) catch {};
            if (sink.usage_has_data) {
                const day_key = if (finished_at.len >= 10) finished_at[0..10] else "";
                daemon.store.upsertRunUsage(
                    spec.run_id,
                    spec.thread_id,
                    rt,
                    spec.model,
                    day_key,
                    sink.usage_total,
                    sink.usage_input,
                    sink.usage_output,
                    sink.usage_cache_read,
                    sink.usage_cache_write,
                    sink.usage_duration_ms,
                    sink.usage_tok_per_sec,
                    sink.usage_json,
                ) catch {};
            }
            if (persist_bound_session) {
                const user_part = if (spec.user_offset <= spec.prompt.len) spec.prompt[spec.user_offset..] else spec.prompt;
                const advance_handoff = !session_handoff.isPureControlSlashCommand(user_part);
                const synced_seq = daemon.store.nextTimelineSeq(spec.thread_id) - 1;
                const ctx_tokens: i64 = if (sink.usage_context_tokens > 0)
                    sink.usage_context_tokens
                else
                    sink.usage_input + sink.usage_cache_read;
                daemon.updateThreadSessionProgressLocked(
                    spec.thread_id,
                    rt,
                    effective_bound_sid,
                    finished_at,
                    synced_seq,
                    ctx_tokens,
                    sink.usage_context_window,
                    advance_handoff,
                );
            }
            const ev_seq = daemon.store.emitEvent("RunFinished", rt, spec.thread_id, spec.run_id, @as(i64, @intCast(spec.epoch)), null) catch 0;
            if (sink.outcome.failed and auth_probe.looksLikeAuthFailure(sink.outcome.error_message)) {
                const target_rt = if (std.mem.startsWith(u8, spec.model, "openai-codex/")) "codex" else rt;
                _ = daemon.store.emitEvent("RuntimeAuthExpired", "auth", target_rt, spec.run_id, 0, null) catch {};
                if (!std.mem.eql(u8, target_rt, rt)) {
                    _ = daemon.store.emitEvent("RuntimeAuthExpired", "auth", rt, spec.run_id, 0, null) catch {};
                }
            }
            daemon.event_cv.broadcast(io);
            daemon.broadcastDelta(ev_seq, .{ .runs = true, .threads = true }, spec.thread_id, .run_upsert, final_run_json);
        }
    }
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
    const io = @import("../workspace/workspace.zig").sharedProcIo();

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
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
        codex_usage: reg.codex.TurnUsage = .{},
        runtime_id: []const u8,
        acp_local: ?*reg.acp.AcpAdapter = null,
        sink: *LiveSink,

        fn onLine(ptr: *anyopaque, line: []const u8) void {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            const ts: core.TurnSink = .{ .ctx = c.sink, .emit_fn = LiveSink.onEvent };
            if (std.mem.eql(u8, c.runtime_id, "codex")) {
                c.runtimes.codex_rt.handleNotificationLine(line, ts, &c.codex_usage) catch {};
            } else if (std.mem.eql(u8, c.runtime_id, "claude")) {
                c.runtimes.claude_rt.handleStreamLine(line, ts) catch {};
            } else if (std.mem.eql(u8, c.runtime_id, "pi")) {
                c.runtimes.pi_rt.handleEventLine(line, ts) catch {};
            } else if (std.mem.eql(u8, c.runtime_id, "agy")) {
                if (c.acp_local) |ar| ar.handleAcpLine(line, ts) catch {};
            }
        }
    };

    var acp_local_opt: ?reg.acp.AcpAdapter = if (std.mem.eql(u8, runtime_id, "agy")) try reg.acp.AcpAdapter.init(a, "agy") else null;
    defer if (acp_local_opt) |*ar| ar.deinit();
    var lctx: LineCtx = .{
        .runtimes = runtimes,
        .runtime_id = runtime_id,
        .acp_local = if (acp_local_opt) |*ar| ar else null,
        .sink = &sink,
    };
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

test "Live subprocess turn execution streams multi-segment Codex events chronologically into SQLite timeline" {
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
        \\{"method":"item/reasoning/summaryTextDelta","params":{"itemId":"r1","delta":"checking"}}
        \\{"method":"item/completed","params":{"item":{"id":"r1","type":"reasoning","summary":["checking"]}}}
        \\{"method":"item/agentMessage/delta","params":{"itemId":"m1","delta":"First segment."}}
        \\{"method":"item/completed","params":{"item":{"id":"m1","type":"agentMessage","text":"First segment."}}}
        \\{"method":"item/started","params":{"item":{"id":"c1","type":"commandExecution","command":"echo ok"}}}
        \\{"method":"item/completed","params":{"item":{"id":"c1","type":"commandExecution","command":"echo ok","aggregatedOutput":"ok\n","exitCode":0,"status":"completed"}}}
        \\{"method":"item/started","params":{"item":{"id":"c2","type":"commandExecution","command":"powershell.exe -Command rg foo {a,b}"}}}
        \\{"method":"item/commandExecution/outputDelta","params":{"itemId":"c2","delta":"����λ�� ��:16 �ַ�: 219\r\n+ rg foo {a,b}\r\n+          ~\r\n�����б���ȱ�ٲ�����\r\n"}}
        \\{"method":"item/commandExecution/outputDelta","params":{"itemId":"c2","delta":"    + CategoryInfo          : ParserError: (:) [], ParentContainsErrorRecordException\r\n    + FullyQualifiedErrorId : MissingArgument\r\n"}}
        \\{"method":"item/completed","params":{"item":{"id":"c2","type":"commandExecution","command":"powershell.exe -Command rg foo {a,b}","exitCode":1,"status":"failed"}}}
        \\{"method":"item/agentMessage/delta","params":{"itemId":"m2","delta":"Second segment after tool!"}}
        \\{"method":"item/completed","params":{"item":{"id":"m2","type":"agentMessage","text":"Second segment after tool!"}}}
        \\{"method":"turn/completed","params":{"turn":{"status":"completed"}}}
        \\
    ;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "events.jsonl", .data = events });
    const cwd = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(cwd);
    // Resolve cat through PATH: hosts such as NixOS have no /bin/cat.
    var env = try discover.Env.initProcess(a);
    defer env.deinit();
    const dirs = try discover.searchDirsAlloc(a, &env);
    defer discover.freeDirs(a, dirs);
    const cat = try discover.resolveInDirsAlloc(a, "cat", dirs, null);
    defer if (cat) |cat_path| a.free(cat_path);
    const argv: []const []const u8 = if (builtin.os.tag == .windows) &.{ "cmd.exe", "/d", "/c", "type events.jsonl" } else &.{ cat orelse return error.CatNotOnPath, "events.jsonl" };
    var outcome = try executeSubprocessTurn(a, d, &rts, "codex", argv, cwd, "", parsed_t.value.ID, "run-live-1");
    defer outcome.deinit(a);
    try std.testing.expect(outcome.completed);
    try std.testing.expectEqual(@as(usize, 40), outcome.text_bytes);
    try std.testing.expectEqual(@as(usize, 8), outcome.reasoning_bytes);

    const tl = try d.store.queryThreadTimelineRaw(parsed_t.value.ID, 0, 20);
    defer a.free(tl);
    const i_first = std.mem.indexOf(u8, tl, "First segment.") orelse return error.MissingFirstSegment;
    const i_tool = std.mem.indexOf(u8, tl, "Shell · echo ok") orelse return error.MissingTool;
    try std.testing.expect(std.mem.indexOf(u8, tl, "所在位置 行:16 字符: 219") != null);
    try std.testing.expect(std.mem.indexOf(u8, tl, "参数列表中缺少参量。") != null);
    try std.testing.expect(std.mem.indexOf(u8, tl, "\u{fffd}") == null);
    const i_second = std.mem.indexOf(u8, tl, "Second segment after tool!") orelse return error.MissingSecondSegment;
    try std.testing.expect(i_first < i_tool);
    try std.testing.expect(i_tool < i_second);
}

test "OpenCode 2 native serve reports an unavailable local test model" {
    try testOpenCodeServe(false);
}

test "OpenCode 2 mock serve streams chunked text, reasoning, tool calls and permission replies" {
    try testOpenCodeServe(true);
}

fn testOpenCodeServe(mock: bool) !void {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = try discover.Env.initProcess(a);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(cwd);
    const exe = if (mock) blk: {
        if (builtin.os.tag != .windows or env.get("KEPHAL_TEST_OPENCODE2_MOCK") == null) return error.SkipZigTest;
        try tmp.dir.writeFile(io, .{ .sub_path = "mock.py", .data = @embedFile("mock_opencode2.py") });
        try tmp.dir.writeFile(io, .{ .sub_path = "opencode2.cmd", .data = "@echo off\r\nset \"OC_TEST_LOG=%~dp0\"\r\nset OC_TEST_ONESHOT=1\r\npython \"%~dp0mock.py\" %*\r\n" });
        break :blk try std.fs.path.join(a, &.{ cwd, "opencode2.cmd" });
    } else try a.dupe(u8, env.get("KEPHAL_TEST_OPENCODE2_EXE") orelse return error.SkipZigTest);
    defer a.free(exe);
    const d = try Daemon.init(a, cwd, "0.2.0-zig", "test", "");
    defer d.deinit();

    const run_id = "oc-test";
    const spec: LiveTurnSpec = .{
        .thread_id = @constCast("oc-test"),
        .run_id = @constCast(run_id),
        .writer_id = &.{},
        .runtime = @constCast("opencode"),
        .model = @constCast("kephal-invalid/fake"),
        .effort = &.{},
        .permission_mode = @constCast("full-access"),
        .service_tier = &.{},
        .provider_id = &.{},
        .cwd = cwd,
        .prompt = @constCast("PROMPT_ONE"),
        .created_at = &.{},
        .started_at = &.{},
    };
    var sink: LiveSink = .{ .a = a, .daemon = d, .thread_id = spec.thread_id, .run_id = run_id, .runtime_id = "opencode" };
    defer sink.deinit();
    defer sink.outcome.deinit(a);

    try runOpenCodeLive(a, d, &spec, exe, &sink);
    if (mock) {
        defer warm_pool.shutdownAll();
        try std.testing.expect(sink.outcome.completed and !sink.outcome.failed);
        try std.testing.expectEqual(@as(usize, "before toolafter tool allowed".len), sink.outcome.text_bytes);
        return;
    }
    try std.testing.expect(sink.outcome.failed);
    try std.testing.expect(std.mem.indexOf(u8, sink.outcome.error_message, "kephal-invalid/fake") != null);
}

test "Pi live turns spawn a child and reuse its RPC pipes on the next prompt" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(cwd);
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "test", "");
    defer d.deinit();

    // A fresh process answers get_state once, then gives each prompt a distinct reply.
    const windows = builtin.os.tag == .windows;
    const name = if (windows) "mock-pi.cmd" else "mock-pi";
    const read = if (windows) "set /p line=\r\n" else "IFS= read -r line\n";
    const init = "{\"id\":\"init-state\",\"type\":\"response\",\"command\":\"get_state\",\"success\":true}";
    const first = "{\"type\":\"agent_end\"}";
    const second = "{\"type\":\"message_update\",\"assistantMessageEvent\":{\"type\":\"text_delta\",\"delta\":\"ok\"}}";
    const script = if (windows)
        "@echo off\r\n" ++ read ++ "echo " ++ init ++ "\r\n" ++ read ++ "echo " ++ first ++ "\r\n" ++
            read ++ "echo " ++ second ++ "\r\necho " ++ first ++ "\r\n"
    else
        "#!/bin/sh\n" ++ read ++ "echo '" ++ init ++ "'\n" ++ read ++ "echo '" ++ first ++ "'\n" ++
            read ++ "echo '" ++ second ++ "'\necho '" ++ first ++ "'\n";
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = script, .flags = .{ .permissions = .executable_file } });
    const exe = try std.fs.path.join(a, &.{ cwd, name });
    defer a.free(exe);

    for ([_][]const u8{ "cold", "warm" }, 0..) |run_id, i| {
        const spec: LiveTurnSpec = .{
            .thread_id = @constCast("pi-test"),
            .run_id = @constCast(run_id),
            .writer_id = &.{},
            .runtime = @constCast("pi"),
            .model = &.{},
            .effort = &.{},
            .permission_mode = &.{},
            .service_tier = &.{},
            .provider_id = &.{},
            .cwd = cwd,
            .prompt = @constCast("Continue."),
            .created_at = &.{},
            .started_at = &.{},
        };
        var sink: LiveSink = .{ .a = a, .daemon = d, .thread_id = spec.thread_id, .run_id = run_id, .runtime_id = "pi" };
        defer sink.deinit();
        defer sink.outcome.deinit(a);
        try runPiLive(a, d, &spec, exe, &sink);
        try std.testing.expect(sink.outcome.completed and !sink.outcome.failed);
        try std.testing.expectEqual(@as(usize, if (i == 0) 0 else 2), sink.outcome.text_bytes);
    }
}

test "AGY warning banner and recoverable session error classification" {
    const quota_msg = stripAgyWarningPrefix("\n\xe2\x9a\xa0 Individual quota reached. Resets in 45h.\n").?;
    try std.testing.expect(isAgyWarningBanner(quota_msg));
    try std.testing.expect(!isAgyRecoverableSessionError(quota_msg));

    const sig_msg = stripAgyWarningPrefix("\n\xe2\x9a\xa0 INVALID_ARGUMENT: invalid thought signature from another account\n").?;
    try std.testing.expect(isAgyWarningBanner(sig_msg));
    try std.testing.expect(isAgyRecoverableSessionError(sig_msg));

    try std.testing.expect(isAgyRecoverableSessionError("trajectory 6613e264 not found"));
    try std.testing.expect(!isAgyRecoverableSessionError("Verification Required (HTTP 403)"));
    try std.testing.expect(stripAgyWarningPrefix("Normal markdown text") == null);
}

test "buildSessionHandoffPromptAlloc formats prior conversation history and excludes current run" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();

    const p = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/handoff-test\",\"Name\":\"Handoff\"}", false);
    defer p.deinit(a);
    const parsed_p = try shared.protocol.parse(shared.protocol.Project, a, p.body);
    defer parsed_p.deinit();

    const tc_params = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"AGY Hist\",\"Runtime\":\"agy\"}}", .{parsed_p.value.ID});
    defer a.free(tc_params);
    const t = try d.dispatchRpc("thread.create", "", tc_params, false);
    defer t.deinit(a);
    const parsed_t = try shared.protocol.parse(shared.protocol.Thread, a, t.body);
    defer parsed_t.deinit();

    const spec: LiveTurnSpec = .{
        .thread_id = @constCast(parsed_t.value.ID),
        .run_id = @constCast("run-2"),
        .writer_id = @constCast("w2"),
        .epoch = 2,
        .runtime = @constCast("agy"),
        .model = @constCast("gemini-4-neon"),
        .effort = @constCast("high"),
        .permission_mode = @constCast("full-access"),
        .service_tier = @constCast(""),
        .provider_id = @constCast("old-agy-sid"),
        .cwd = @constCast("/tmp/handoff-test"),
        .prompt = @constCast("continue from previous turn"),
        .created_at = @constCast(""),
        .started_at = @constCast(""),
    };

    // Turn 1 with empty history returns null
    const empty_h = try buildSessionHandoffPromptAlloc(a, d, &spec, "first question");
    try std.testing.expect(empty_h == null);

    // Populate prior run history (plus a noise quota banner and the current run's input which must be excluded)
    try d.store.upsertTimelineEntry("e1", parsed_t.value.ID, "run-1", 1, "{\"ID\":\"e1\",\"RunID\":\"run-1\",\"Seq\":1,\"Kind\":\"input\",\"Text\":\"Explain the OAuth bug\"}");
    try d.store.upsertTimelineEntry("e2", parsed_t.value.ID, "run-1", 2, "{\"ID\":\"e2\",\"RunID\":\"run-1\",\"Seq\":2,\"Kind\":\"tool\",\"Title\":\"read auth.zig\"}");
    try d.store.upsertTimelineEntry("e3", parsed_t.value.ID, "run-1", 3, "{\"ID\":\"e3\",\"RunID\":\"run-1\",\"Seq\":3,\"Kind\":\"assistant\",\"Text\":\"Found stale auth_url after completion.\"}");
    try d.store.upsertTimelineEntry("e4", parsed_t.value.ID, "run-err", 4, "{\"ID\":\"e4\",\"RunID\":\"run-err\",\"Seq\":4,\"Kind\":\"assistant\",\"Text\":\"\\n\xe2\x9a\xa0 Individual quota reached.\\n\"}");
    try d.store.upsertTimelineEntry("e5", parsed_t.value.ID, "run-2", 5, "{\"ID\":\"e5\",\"RunID\":\"run-2\",\"Seq\":5,\"Kind\":\"input\",\"Text\":\"continue from previous turn\"}");

    const handoff = (try buildSessionHandoffPromptAlloc(a, d, &spec, "continue from previous turn")).?;
    defer a.free(handoff);
    try std.testing.expect(std.mem.indexOf(u8, handoff, "<session_handoff source_agent=\"AGY\" target_agent=\"AGY\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, handoff, "Explain the OAuth bug") != null);
    try std.testing.expect(std.mem.indexOf(u8, handoff, "Found stale auth_url after completion.") != null);
    try std.testing.expect(std.mem.indexOf(u8, handoff, "[Tools: read auth.zig]") != null);
    try std.testing.expect(std.mem.indexOf(u8, handoff, "Individual quota reached") == null);
    try std.testing.expect(std.mem.indexOf(u8, handoff, "<latest_user_message>\ncontinue from previous turn\n</latest_user_message>") != null);
}

test "buildTurnPromptAlloc triggers cross-agent handoff with source_agent, modified files, tool details, and generous budget" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();

    const p = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/handoff-cross\",\"Name\":\"Cross\"}", false);
    defer p.deinit(a);
    const parsed_p = try shared.protocol.parse(shared.protocol.Project, a, p.body);
    defer parsed_p.deinit();

    const tc = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"Cross Agent\",\"Runtime\":\"codex\"}}", .{parsed_p.value.ID});
    defer a.free(tc);
    const t = try d.dispatchRpc("thread.create", "", tc, false);
    defer t.deinit(a);
    const parsed_t = try shared.protocol.parse(shared.protocol.Thread, a, t.body);
    defer parsed_t.deinit();

    // Long recent assistant message (> 3500 bytes, previously truncated at 2400)
    const long_body = try a.alloc(u8, 3600);
    defer a.free(long_body);
    @memset(long_body, 'X');
    const tail_marker = "END_MARKER_42";
    @memcpy(long_body[long_body.len - tail_marker.len ..], tail_marker);
    const e3_json = try std.fmt.allocPrint(
        a,
        "{{\"ID\":\"e3\",\"RunID\":\"run-1\",\"Runtime\":\"codex\",\"Seq\":3,\"Kind\":\"assistant\",\"Text\":\"{s}\"}}",
        .{long_body},
    );
    defer a.free(e3_json);

    try d.store.upsertTimelineEntry("e1", parsed_t.value.ID, "run-1", 1, "{\"ID\":\"e1\",\"RunID\":\"run-1\",\"Runtime\":\"codex\",\"Seq\":1,\"Kind\":\"input\",\"Text\":\"Investigate auth bug\"}");
    try d.store.upsertTimelineEntry("e2", parsed_t.value.ID, "run-1", 2, "{\"ID\":\"e2\",\"RunID\":\"run-1\",\"Runtime\":\"codex\",\"Seq\":2,\"Kind\":\"tool\",\"Title\":\"read auth.zig\",\"OutputTail\":\"token expired at line 88\"}");
    try d.store.upsertTimelineEntry("e3", parsed_t.value.ID, "run-1", 3, e3_json);
    try d.store.upsertTimelineEntry("e4", parsed_t.value.ID, "run-1", 4, "{\"ID\":\"e4\",\"RunID\":\"run-1\",\"Runtime\":\"codex\",\"Seq\":4,\"Kind\":\"changes\",\"Text\":\"{\\\"files\\\":[{\\\"path\\\":\\\"src/auth.zig\\\"}]}\"}");

    // Switching to Claude Code on the same thread (provider_id empty, branch = false):
    // buildTurnPromptAlloc MUST inject rich cross-agent handoff rather than starting blank!
    const spec: LiveTurnSpec = .{
        .run_id = @constCast("run-2"),
        .thread_id = @constCast(parsed_t.value.ID),
        .writer_id = @constCast("w1"),
        .epoch = 2,
        .runtime = @constCast("claude"),
        .model = @constCast("claude-sonnet-4-6"),
        .effort = @constCast(""),
        .permission_mode = @constCast("full-access"),
        .service_tier = @constCast(""),
        .provider_id = @constCast(""),
        .branch = false,
        .cwd = @constCast("/tmp/handoff-cross"),
        .prompt = @constCast("Now write the fix"),
        .created_at = @constCast(""),
        .started_at = @constCast(""),
    };
    const out = (try buildTurnPromptAlloc(a, d, &spec)) orelse return error.MissingCrossAgentHandoff;
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "<session_handoff source_agent=\"Codex\" target_agent=\"Claude Code\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Modified files in session: src/auth.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "token expired at line 88") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, tail_marker) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Now write the fix") != null);
}

test "runAgyLive recovers historical messages via session/load replay suppression and account-switch handoff fallback" {
    if (builtin.os.tag == .windows) return;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(cwd);

    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();

    const p = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/agy-live-test\",\"Name\":\"AgyLive\"}", false);
    defer p.deinit(a);
    const parsed_p = try shared.protocol.parse(shared.protocol.Project, a, p.body);
    defer parsed_p.deinit();

    const tc_params = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"AGY Switch\",\"Runtime\":\"agy\"}}", .{parsed_p.value.ID});
    defer a.free(tc_params);
    const t = try d.dispatchRpc("thread.create", "", tc_params, false);
    defer t.deinit(a);
    const parsed_t = try shared.protocol.parse(shared.protocol.Thread, a, t.body);
    defer parsed_t.deinit();

    // Seed prior turn history in SQLite
    try d.store.upsertTimelineEntry("h1", parsed_t.value.ID, "r0", 1, "{\"ID\":\"h1\",\"RunID\":\"r0\",\"Seq\":1,\"Kind\":\"input\",\"Text\":\"Prior secret context: alpha-42\"}");
    try d.store.upsertTimelineEntry("h2", parsed_t.value.ID, "r0", 2, "{\"ID\":\"h2\",\"RunID\":\"r0\",\"Seq\":2,\"Kind\":\"assistant\",\"Text\":\"Acknowledged alpha-42.\"}");

    // Mock AGY ACP binary:
    // - session/resume succeeds on old-sid
    // - first session/prompt fails with account-switch thought signature error
    // - client recovers with session/new + <session_handoff> containing "alpha-42" -> succeeds!
    const script =
        \\#!/bin/sh
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}'
        \\      ;;
        \\    *'"method":"session/resume"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":2,"error":{"code":-32002,"message":"session not found"}}'
        \\      ;;
        \\    *'"method":"session/load"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"old-sid","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"STALE_REPLAY_MUST_NOT_DUPLICATE"}}}}'
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":21,"result":{"sessionId":"old-sid"}}'
        \\      ;;
        \\    *'"method":"session/new"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":20,"result":{"sessionId":"fresh-sid-after-switch"}}'
        \\      ;;
        \\    *'"method":"session/prompt"'*)
        \\      case "$line" in
        \\        *'"id":5,'*)
        \\          printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"old-sid","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\n⚠ INVALID_ARGUMENT: thought_signature mismatch across account\n"}}}}'
        \\          printf '%s\n' '{"jsonrpc":"2.0","id":5,"result":{"stopReason":"end_turn"}}'
        \\          ;;
        \\        *'"id":50,'*)
        \\          case "$line" in
        \\            *alpha-42*)
        \\              printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fresh-sid-after-switch","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Recovered history alpha-42!"}}}}'
        \\              printf '%s\n' '{"jsonrpc":"2.0","id":50,"result":{"stopReason":"end_turn"}}'
        \\              ;;
        \\            *)
        \\              printf '%s\n' '{"jsonrpc":"2.0","id":50,"error":{"code":-32603,"message":"missing handoff history"}}'
        \\              ;;
        \\          esac
        \\          ;;
        \\      esac
        \\      ;;
        \\  esac
        \\done
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "mock-agy", .data = script });
    const mock_exe = try std.fs.path.join(a, &.{ cwd, "mock-agy" });
    defer a.free(mock_exe);
    const mock_z = try a.dupeSentinel(u8, mock_exe, 0);
    defer a.free(mock_z);
    _ = std.c.chmod(mock_z.ptr, 0o755);

    const spec: LiveTurnSpec = .{
        .thread_id = @constCast(parsed_t.value.ID),
        .run_id = @constCast("run-recover"),
        .writer_id = @constCast("w-rec"),
        .epoch = 1,
        .runtime = @constCast("agy"),
        .model = @constCast(""),
        .effort = @constCast(""),
        .permission_mode = @constCast("full-access"),
        .service_tier = @constCast(""),
        .provider_id = @constCast("old-sid"),
        .cwd = @constCast(cwd),
        .prompt = @constCast("What was the secret code?"),
        .created_at = @constCast(""),
        .started_at = @constCast(""),
    };
    var sink: LiveSink = .{
        .a = a,
        .daemon = d,
        .thread_id = spec.thread_id,
        .run_id = spec.run_id,
        .runtime_id = "agy",
        .epoch = 0,
    };
    defer {
        sink.outcome.deinit(a);
        sink.deinit();
    }

    try runAgyLive(a, d, &spec, mock_exe, &sink);
    try std.testing.expect(sink.outcome.completed);
    try std.testing.expect(!sink.outcome.failed);
    try std.testing.expectEqualStrings("fresh-sid-after-switch", sink.outcome.bound_session_id);

    const tl = try d.store.queryThreadTimelineRaw(parsed_t.value.ID, 0, 20);
    defer a.free(tl);
    try std.testing.expect(std.mem.indexOf(u8, tl, "Recovered history alpha-42!") != null);
    try std.testing.expect(std.mem.indexOf(u8, tl, "STALE_REPLAY_MUST_NOT_DUPLICATE") == null);
    try std.testing.expect(std.mem.indexOf(u8, tl, "thought_signature mismatch") == null);
}

test "runCodexLive evicts warm session and retries thread/resume, falling back to handoff history only if retry still fails" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = @import("../workspace/workspace.zig").sharedProcIo();
    defer warm_pool.shutdownAll();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(cwd);

    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", cwd);
    defer d.deinit();

    const p = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/codex-resume-test\",\"Name\":\"CodexResume\"}", false);
    defer p.deinit(a);
    const parsed_p = try shared.protocol.parse(shared.protocol.Project, a, p.body);
    defer parsed_p.deinit();

    const tc_params = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"Codex Resume\",\"Runtime\":\"codex\"}}", .{parsed_p.value.ID});
    defer a.free(tc_params);
    const t = try d.dispatchRpc("thread.create", "", tc_params, false);
    defer t.deinit(a);
    const parsed_t = try shared.protocol.parse(shared.protocol.Thread, a, t.body);
    defer parsed_t.deinit();

    // Seed prior conversation history in SQLite so handoff fallback has context to carry.
    try d.store.upsertTimelineEntry("c1", parsed_t.value.ID, "r0", 1, "{\"ID\":\"c1\",\"RunID\":\"r0\",\"Seq\":1,\"Kind\":\"input\",\"Text\":\"Prior secret context: codex-beta-99\"}");
    try d.store.upsertTimelineEntry("c2", parsed_t.value.ID, "r0", 2, "{\"ID\":\"c2\",\"RunID\":\"r0\",\"Seq\":2,\"Kind\":\"assistant\",\"Text\":\"Acknowledged codex-beta-99.\"}");

    // Case 1: Parked warm Codex process holds the writer lock -> first thread/resume (id=2) fails,
    // runCodexLive evicts the parked warm entry, retry thread/resume (id=21) recovers the original thread
    // and sends the normal user prompt without handoff.
    {
        const holder = try std.process.spawn(io, .{
            .argv = &.{ "/bin/sh", "-c", "exec sleep 30" },
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        const holder_pid = holder.id orelse return error.MissingPid;
        const stale_key = try std.fmt.allocPrint(a, "codex\x00/old-codex\x00{s}\x00{s}\x00old-mode", .{ cwd, parsed_t.value.ID });
        defer a.free(stale_key);
        const warm = try warm_pool.createEntry(stale_key, holder, null);
        warm_pool.WarmEntry.setStr(&warm.session_id, "codex-orig-44");
        warm_pool.release(warm);

        const script1 = try std.fmt.allocPrint(a,
            \\#!/bin/sh
            \\while IFS= read -r line; do
            \\  case "$line" in
            \\    *'"method":"initialize"'*)
            \\      printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{}}}}'
            \\      ;;
            \\    *'"method":"thread/resume"'*)
            \\      case "$line" in
            \\        *'"id":2,'*)
            \\          if kill -0 {d} 2>/dev/null; then
            \\            printf '%s\n' '{{"jsonrpc":"2.0","id":2,"error":{{"code":-32000,"message":"writer lock held by warm process"}}}}'
            \\          else
            \\            printf '%s\n' '{{"jsonrpc":"2.0","id":2,"result":{{"thread":{{"id":"codex-orig-44"}}}}}}'
            \\          fi
            \\          ;;
            \\        *'"id":21,'*)
            \\          if kill -0 {d} 2>/dev/null; then
            \\            printf '%s\n' '{{"jsonrpc":"2.0","id":21,"error":{{"code":-32000,"message":"warm holder still alive"}}}}'
            \\          else
            \\            printf '%s\n' '{{"jsonrpc":"2.0","id":21,"result":{{"thread":{{"id":"codex-orig-44"}}}}}}'
            \\          fi
            \\          ;;
            \\      esac
            \\      ;;
            \\    *'"method":"turn/start"'*)
            \\      case "$line" in
            \\        *'<session_handoff'*)
            \\          printf '%s\n' '{{"jsonrpc":"2.0","id":3,"error":{{"code":-32603,"message":"unexpected handoff on recovered resume"}}}}'
            \\          ;;
            \\        *)
            \\          printf '%s\n' '{{"jsonrpc":"2.0","id":3,"result":{{"turn":{{"id":"turn-1"}}}}}}'
            \\          printf '%s\n' '{{"jsonrpc":"2.0","method":"item/agentMessage/delta","params":{{"itemId":"m1","delta":"Resumed original codex thread!"}}}}'
            \\          printf '%s\n' '{{"jsonrpc":"2.0","method":"turn/completed","params":{{"turn":{{"id":"turn-1","status":"completed"}}}}}}'
            \\          ;;
            \\      esac
            \\      ;;
            \\  esac
            \\done
            \\
        , .{ holder_pid, holder_pid });
        defer a.free(script1);

        try tmp.dir.writeFile(io, .{ .sub_path = "mock-codex-retry", .data = script1 });
        const mock_exe1 = try std.fs.path.join(a, &.{ cwd, "mock-codex-retry" });
        defer a.free(mock_exe1);
        const mock_z1 = try a.dupeSentinel(u8, mock_exe1, 0);
        defer a.free(mock_z1);
        _ = std.c.chmod(mock_z1.ptr, 0o755);

        const spec1: LiveTurnSpec = .{
            .thread_id = @constCast(parsed_t.value.ID),
            .run_id = @constCast("run-codex-retry"),
            .writer_id = @constCast("w-c1"),
            .epoch = 1,
            .runtime = @constCast("codex"),
            .model = @constCast(""),
            .effort = @constCast(""),
            .permission_mode = @constCast("full-access"),
            .service_tier = @constCast(""),
            .provider_id = @constCast("codex-orig-44"),
            .cwd = @constCast(cwd),
            .prompt = @constCast("Continue original thread"),
            .created_at = @constCast(""),
            .started_at = @constCast(""),
        };
        var guard1 = try thread_lock.TurnLockGuard.tryAcquire(a, d.data_dir, spec1.thread_id, "codex", spec1.provider_id, spec1.writer_id, spec1.run_id, spec1.epoch);
        defer guard1.release();
        var sink1: LiveSink = .{
            .a = a,
            .daemon = d,
            .thread_id = spec1.thread_id,
            .run_id = spec1.run_id,
            .runtime_id = "codex",
            .epoch = 0,
        };
        defer {
            sink1.outcome.deinit(a);
            sink1.deinit();
        }
        try runCodexLive(a, d, &spec1, mock_exe1, &sink1, &guard1);
        try std.testing.expect(sink1.outcome.completed);
        try std.testing.expect(!sink1.outcome.failed);
        try std.testing.expectEqualStrings("codex-orig-44", sink1.outcome.bound_session_id);
        warm_pool.shutdownAll();
    }

    // Case 2: Both thread/resume attempts (id=2 and id=21) fail -> falls back to thread/start (id=20)
    // and carries prior SQLite history in `<session_handoff>` on the first turn.
    {
        const script2 =
            \\#!/bin/sh
            \\while IFS= read -r line; do
            \\  case "$line" in
            \\    *'"method":"initialize"'*)
            \\      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{}}'
            \\      ;;
            \\    *'"method":"thread/resume"'*)
            \\      case "$line" in
            \\        *'"id":2,'*)
            \\          printf '%s\n' '{"jsonrpc":"2.0","id":2,"error":{"code":-32002,"message":"thread not found"}}'
            \\          ;;
            \\        *'"id":21,'*)
            \\          printf '%s\n' '{"jsonrpc":"2.0","id":21,"error":{"code":-32002,"message":"thread still not found"}}'
            \\          ;;
            \\      esac
            \\      ;;
            \\    *'"method":"thread/start"'*)
            \\      printf '%s\n' '{"jsonrpc":"2.0","id":20,"result":{"thread":{"id":"codex-fresh-44"}}}'
            \\      ;;
            \\    *'"method":"turn/start"'*)
            \\      case "$line" in
            \\        *'<session_handoff'*'codex-beta-99'*'What was the secret?'*)
            \\          printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"turn":{"id":"turn-2"}}}'
            \\          printf '%s\n' '{"jsonrpc":"2.0","method":"item/agentMessage/delta","params":{"itemId":"m2","delta":"Carried codex-beta-99 via handoff!"}}'
            \\          printf '%s\n' '{"jsonrpc":"2.0","method":"turn/completed","params":{"turn":{"id":"turn-2","status":"completed"}}}'
            \\          ;;
            \\        *)
            \\          printf '%s\n' '{"jsonrpc":"2.0","id":3,"error":{"code":-32603,"message":"missing handoff context"}}'
            \\          ;;
            \\      esac
            \\      ;;
            \\  esac
            \\done
            \\
        ;
        try tmp.dir.writeFile(io, .{ .sub_path = "mock-codex-handoff", .data = script2 });
        const mock_exe2 = try std.fs.path.join(a, &.{ cwd, "mock-codex-handoff" });
        defer a.free(mock_exe2);
        const mock_z2 = try a.dupeSentinel(u8, mock_exe2, 0);
        defer a.free(mock_z2);
        _ = std.c.chmod(mock_z2.ptr, 0o755);

        const spec2: LiveTurnSpec = .{
            .thread_id = @constCast(parsed_t.value.ID),
            .run_id = @constCast("run-codex-handoff"),
            .writer_id = @constCast("w-c2"),
            .epoch = 2,
            .runtime = @constCast("codex"),
            .model = @constCast(""),
            .effort = @constCast(""),
            .permission_mode = @constCast("full-access"),
            .service_tier = @constCast(""),
            .provider_id = @constCast("codex-missing-44"),
            .cwd = @constCast(cwd),
            .prompt = @constCast("What was the secret?"),
            .created_at = @constCast(""),
            .started_at = @constCast(""),
        };
        var guard2 = try thread_lock.TurnLockGuard.tryAcquire(a, d.data_dir, spec2.thread_id, "codex", spec2.provider_id, spec2.writer_id, spec2.run_id, spec2.epoch);
        defer guard2.release();
        var sink2: LiveSink = .{
            .a = a,
            .daemon = d,
            .thread_id = spec2.thread_id,
            .run_id = spec2.run_id,
            .runtime_id = "codex",
            .epoch = 0,
        };
        defer {
            sink2.outcome.deinit(a);
            sink2.deinit();
        }
        try runCodexLive(a, d, &spec2, mock_exe2, &sink2, &guard2);
        try std.testing.expect(sink2.outcome.completed);
        try std.testing.expect(!sink2.outcome.failed);
        try std.testing.expectEqualStrings("codex-fresh-44", sink2.outcome.bound_session_id);
        warm_pool.shutdownAll();
    }
}

test "run cancel terminates the runtime process group, including grandchildren" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(cwd);

    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();
    const p = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/agy-cancel-test\",\"Name\":\"AgyCancel\"}", false);
    defer p.deinit(a);
    const parsed_p = try shared.protocol.parse(shared.protocol.Project, a, p.body);
    defer parsed_p.deinit();
    const tc_params = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"AGY Cancel\",\"Runtime\":\"agy\"}}", .{parsed_p.value.ID});
    defer a.free(tc_params);
    const t = try d.dispatchRpc("thread.create", "", tc_params, false);
    defer t.deinit(a);
    const parsed_t = try shared.protocol.parse(shared.protocol.Thread, a, t.body);
    defer parsed_t.deinit();

    // Mock AGY binary: on session/prompt it starts a grandchild that holds no
    // pipe of the turn, records the grandchild pid, and then waits for input.
    const pid_path = try std.fs.path.join(a, &.{ cwd, "grandchild.pid" });
    defer a.free(pid_path);
    const script = try std.mem.concat(a, u8, &.{
        \\#!/bin/sh
        \\while IFS= read -r line; do
        \\  rest=${line#*\"id\":}; id=${rest%%[!0-9]*}
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"protocolVersion\":1}}" ;;
        \\    *'"method":"session/new"'*)
        \\      printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"sessionId\":\"cancel-sid\"}}" ;;
        \\    *'"method":"session/prompt"'*)
        \\      sleep 300 </dev/null >/dev/null 2>&1 &
        \\      echo $! > '
        ,
        pid_path,
        \\.tmp'
        \\      mv '
        ,
        pid_path,
        \\.tmp' '
        ,
        pid_path,
        \\'
        \\      ;;
        \\  esac
        \\done
        \\
    });
    defer a.free(script);
    try tmp.dir.writeFile(io, .{ .sub_path = "mock-agy", .data = script });
    const mock_exe = try std.fs.path.join(a, &.{ cwd, "mock-agy" });
    defer a.free(mock_exe);
    const mock_z = try a.dupeSentinel(u8, mock_exe, 0);
    defer a.free(mock_z);
    _ = std.c.chmod(mock_z.ptr, 0o755);

    const spec: LiveTurnSpec = .{
        .thread_id = @constCast(parsed_t.value.ID),
        .run_id = @constCast("run-cancel-tree"),
        .writer_id = @constCast("w-cancel"),
        .epoch = 1,
        .runtime = @constCast("agy"),
        .model = @constCast(""),
        .effort = @constCast(""),
        .permission_mode = @constCast("full-access"),
        .service_tier = @constCast(""),
        .provider_id = @constCast(""),
        .cwd = @constCast(cwd),
        .prompt = @constCast("start a grandchild"),
        .created_at = @constCast(""),
        .started_at = @constCast(""),
    };
    var sink: LiveSink = .{
        .a = a,
        .daemon = d,
        .thread_id = spec.thread_id,
        .run_id = spec.run_id,
        .runtime_id = "agy",
        .epoch = 0,
    };
    defer {
        sink.outcome.deinit(a);
        sink.deinit();
    }
    const Runner = struct {
        fn run(ra: Allocator, rd: *Daemon, rspec: *const LiveTurnSpec, exe: []const u8, rsink: *LiveSink) void {
            runAgyLive(ra, rd, rspec, exe, rsink) catch {};
        }
    };
    const th = try std.Thread.spawn(.{}, Runner.run, .{ a, d, &spec, mock_exe, &sink });

    var gpid: std.c.pid_t = 0;
    var spin: usize = 0;
    while (spin < 1000 and gpid <= 0) : (spin += 1) {
        if (tmp.dir.readFileAlloc(io, "grandchild.pid", a, .limited(64))) |raw| {
            defer a.free(raw);
            gpid = std.fmt.parseInt(std.c.pid_t, std.mem.trim(u8, raw, " \r\n"), 10) catch 0;
        } else |_| {}
        if (gpid <= 0) std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    if (gpid <= 0) {
        d.cancelActiveRun(spec.run_id);
        th.join();
        return error.GrandchildNotStarted;
    }
    try std.testing.expect(std.c.kill(gpid, @fromBackingInt(@intCast(0))) == 0);

    d.cancelActiveRun(spec.run_id);
    th.join();

    var gone = false;
    spin = 0;
    while (spin < 300) : (spin += 1) {
        if (!processAlive(gpid)) {
            gone = true;
            break;
        }
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    if (!gone) _ = std.c.kill(gpid, std.c.SIG.KILL);
    try std.testing.expect(gone);
}

/// True while pid names a process that is not a zombie. A killed grandchild is
/// reparented to init, so it can stay a zombie for a short time.
fn processAlive(pid: std.c.pid_t) bool {
    if (std.c.kill(pid, @fromBackingInt(@intCast(0))) != 0) return false;
    if (builtin.os.tag != .linux) return true;
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/stat", .{pid}) catch return true;
    var stat_buf: [512]u8 = undefined;
    const stat = std.Io.Dir.cwd().readFile(std.testing.io, path, &stat_buf) catch return false;
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return true;
    if (close + 2 >= stat.len) return true;
    const state = stat[close + 2];
    return state != 'Z' and state != 'X';
}

test "codex turn with a custom chat provider reaches the upstream through the daemon proxy" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const http = @import("../net/http.zig");
    const a = std.testing.allocator;
    const io = std.testing.io;

    // Fake Chat Completions upstream. It records the auth headers it gets.
    const Upstream = struct {
        auth_buf: [64]u8 = undefined,
        auth_len: usize = 0,
        saw_proxy_token: bool = false,
        fn handle(ctx: *anyopaque, req: http.HttpRequest, cfd: std.c.fd_t) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const auth = req.header("Authorization") orelse "";
            const n = @min(auth.len, self.auth_buf.len);
            @memcpy(self.auth_buf[0..n], auth[0..n]);
            self.auth_len = n;
            self.saw_proxy_token = req.header(providers.proxy_token_header) != null;
            http.LoopbackServer.writeResponse(std.heap.page_allocator, cfd, 200, "text/event-stream", "data: {\"choices\":[{\"delta\":{\"content\":\"hello from upstream\"}}]}\n\ndata: [DONE]\n\n");
        }
    };
    var upstream: Upstream = .{};
    const up_srv = try http.LoopbackServer.start(a, &upstream, Upstream.handle);
    defer up_srv.stop();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(cwd);

    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
    defer d.deinit();
    defer providers.stopSharedProxy();
    const settings = try std.fmt.allocPrint(a, "{{\"settings\":{{\"model_providers\":[{{\"id\":\"fake\",\"api\":\"openai-completions\",\"base_url\":\"http://127.0.0.1:{d}/v1\",\"api_key\":\"sk-upstream\",\"enabled\":true,\"models\":[{{\"id\":\"fake-chat\",\"enabled\":true}}]}}]}}}}", .{up_srv.port});
    d.allocator.free(d.settings_json);
    d.settings_json = settings;

    // Mock Codex: record argv, read the initialize request, then exit.
    const args_path = try std.fs.path.join(a, &.{ cwd, "codex-args.txt" });
    defer a.free(args_path);
    const script = try std.fmt.allocPrint(a, "#!/bin/sh\nprintf '%s\\n' \"$@\" > '{s}'\nread -r line\nexit 0\n", .{args_path});
    defer a.free(script);
    try tmp.dir.writeFile(io, .{ .sub_path = "mock-codex", .data = script });
    const mock_exe = try std.fs.path.join(a, &.{ cwd, "mock-codex" });
    defer a.free(mock_exe);
    const mock_z = try a.dupeSentinel(u8, mock_exe, 0);
    defer a.free(mock_z);
    _ = std.c.chmod(mock_z.ptr, 0o755);

    const spec: LiveTurnSpec = .{
        .thread_id = @constCast("t-proxy"),
        .run_id = @constCast("run-proxy"),
        .writer_id = @constCast("w-proxy"),
        .epoch = 1,
        .runtime = @constCast("codex"),
        .model = @constCast("fake-chat"),
        .effort = @constCast(""),
        .permission_mode = @constCast("full-access"),
        .service_tier = @constCast(""),
        .provider_id = @constCast(""),
        .cwd = @constCast(cwd),
        .prompt = @constCast("hi"),
        .created_at = @constCast(""),
        .started_at = @constCast(""),
    };
    var sink: LiveSink = .{ .a = a, .daemon = d, .thread_id = spec.thread_id, .run_id = spec.run_id, .runtime_id = "codex", .epoch = 0 };
    defer {
        sink.outcome.deinit(a);
        sink.deinit();
    }
    var guard: thread_lock.TurnLockGuard = .{ .allocator = a, .lock_dir = &.{} };
    defer guard.release();
    runCodexLive(a, d, &spec, mock_exe, &sink, &guard) catch {};

    // The daemon pointed Codex at its proxy.
    const args = try tmp.dir.readFileAlloc(io, "codex-args.txt", a, .limited(1 << 16));
    defer a.free(args);
    const url_key = "model_providers.kephal-fake.base_url=\"";
    const url_at = (std.mem.indexOf(u8, args, url_key) orelse return error.NoProxyRoute) + url_key.len;
    const url_end = std.mem.indexOfScalarPos(u8, args, url_at, '"') orelse return error.NoProxyRoute;
    const tok_key = "\" = \"";
    const tok_at = (std.mem.indexOf(u8, args, tok_key) orelse return error.NoProxyToken) + tok_key.len;
    const tok_end = std.mem.indexOfScalarPos(u8, args, tok_at, '"') orelse return error.NoProxyToken;
    try std.testing.expect(std.mem.indexOf(u8, args, "model_provider=\"kephal-fake\"") != null);

    // A Codex Responses request to that URL reaches the upstream with the key swapped in.
    const req_url = try std.fmt.allocPrint(a, "{s}/responses", .{args[url_at..url_end]});
    defer a.free(req_url);
    var resp = try http.fetch(a, .{
        .method = "POST",
        .url = req_url,
        .headers = &.{.{ .name = providers.proxy_token_header, .value = args[tok_at..tok_end] }},
        .body = "{\"model\":\"fake-chat\",\"input\":\"hi\",\"stream\":true}",
        .timeout_ms = 5000,
    });
    defer resp.deinit(a);
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "hello from upstream") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "response.completed") != null);
    try std.testing.expectEqualStrings("Bearer sk-upstream", upstream.auth_buf[0..upstream.auth_len]);
    try std.testing.expect(!upstream.saw_proxy_token);
}

test "LiveSink reports Codex turn output over turn time, not the shorter visible spans" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-rate-test");
    defer d.deinit();
    var sink: LiveSink = .{
        .a = a,
        .daemon = d,
        .thread_id = "t",
        .run_id = "r",
        .runtime_id = "codex",
        .model = "test",
        .epoch = 0,
        .usage_duration_ms = 753936,
        .stream_active_ms = 14247,
    };
    defer {
        sink.outcome.deinit(a);
        sink.deinit();
    }
    LiveSink.onEvent(&sink, .{ .kind = .usage, .output_tokens = 31806 });
    try std.testing.expectApproxEqAbs(@as(f64, 42.2), sink.usage_tok_per_sec, 0.02);
    try std.testing.expect(std.mem.indexOf(u8, sink.usage_json, "\"usage_scope\":\"turn\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.usage_json, "\"tok_per_sec\":42.2") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.usage_json, "stream_duration_ms") == null);
}

test "LiveSink merges partial usage_update and prompt result usage into snake_case JSON and persists run_usage" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-usage-test");
    defer d.deinit();

    const p = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/usage-proj\",\"Name\":\"Usage\"}", false);
    defer p.deinit(a);
    const parsed_p = try shared.protocol.parse(shared.protocol.Project, a, p.body);
    defer parsed_p.deinit();

    const t_req = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Runtime\":\"agy\",\"Model\":\"gemini-4-neon\"}}", .{parsed_p.value.ID});
    defer a.free(t_req);
    const t = try d.dispatchRpc("thread.create", "", t_req, false);
    defer t.deinit(a);
    const parsed_t = try shared.protocol.parse(shared.protocol.Thread, a, t.body);
    defer parsed_t.deinit();
    const tid = parsed_t.value.ID;

    var sink: LiveSink = .{
        .a = a,
        .daemon = d,
        .thread_id = tid,
        .run_id = "run-u1",
        .runtime_id = "agy",
        .model = "gemini-4-neon",
        .epoch = 0,
    };
    defer {
        sink.outcome.deinit(a);
        sink.deinit();
    }

    // 1. Mid-turn usage_update sets context_tokens & context_window.
    LiveSink.onEvent(&sink, .{ .kind = .usage, .context_tokens = 9844, .context_window = 1_048_576 });
    // 2. Final session/prompt result.usage supplies spend without wiping context_tokens/context_window.
    const prompt_usage_parsed = try std.json.parseFromSlice(std.json.Value, a, "{\"inputTokens\":9823,\"outputTokens\":21,\"cachedReadTokens\":5000,\"cachedWriteTokens\":100,\"totalTokens\":9844}", .{});
    defer prompt_usage_parsed.deinit();
    const ev = reg.acp.extractUsageEvent(prompt_usage_parsed.value.object).?;
    LiveSink.onEvent(&sink, ev);

    try std.testing.expect(sink.usage_has_data);
    try std.testing.expectEqual(@as(i64, 9844), sink.usage_context_tokens);
    try std.testing.expectEqual(@as(i64, 1_048_576), sink.usage_context_window);
    try std.testing.expect(std.mem.indexOf(u8, sink.usage_json, "\"context_tokens\":9844") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.usage_json, "\"context_window\":1048576") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.usage_json, "\"output_tokens\":21") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.usage_json, "\"cache_read_tokens\":5000") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.usage_json, "\"cache_known\":true") != null);

    // 3. Persist into run_usage and verify tail snapshot fallback carries context when timeline has no usage row.
    try d.store.upsertRun("run-u1", tid, "completed", 1, "{\"ID\":\"run-u1\"}", "{\"ID\":\"run-u1\"}");
    try d.store.upsertRunUsage("run-u1", tid, "agy", "gemini-4-neon", "2026-12-11", sink.usage_total, sink.usage_input, sink.usage_output, sink.usage_cache_read, sink.usage_cache_write, 1000, 21.0, sink.usage_json);
    const page = try d.store.queryThreadTimelinePageAlloc(tid, 0, 0, 20);
    defer a.free(page.entries_json);
    const parsed_page = try shared.protocol.parse([]shared.protocol.Entry, a, page.entries_json);
    defer parsed_page.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed_page.value.len);
    try std.testing.expectEqualStrings("usage", parsed_page.value[0].Kind);
    try std.testing.expect(std.mem.indexOf(u8, parsed_page.value[0].Text, "\"context_tokens\":9844") != null);

    // 4. Even if a thread's visible timeline window has no usage entry (e.g. >240 tool rows after last usage),
    // `queryThreadTimelinePageAlloc` carries forward the latest `run_usage` record without shifting `view[0].seq`.
    const t2_req = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Runtime\":\"agy\",\"Model\":\"gemini-4-neon\"}}", .{parsed_p.value.ID});
    defer a.free(t2_req);
    const t2 = try d.dispatchRpc("thread.create", "", t2_req, false);
    defer t2.deinit(a);
    const parsed_t2 = try shared.protocol.parse(shared.protocol.Thread, a, t2.body);
    defer parsed_t2.deinit();
    const tid2 = parsed_t2.value.ID;
    try d.store.upsertRun("run-u2", tid2, "completed", 1, "{\"ID\":\"run-u2\"}", "{\"ID\":\"run-u2\"}");
    try d.store.upsertTimelineEntry("e-in", tid2, "run-u2", 42, "{\"Seq\":42,\"ID\":\"e-in\",\"RunID\":\"run-u2\",\"Kind\":\"input\",\"Text\":\"hi\"}");
    try d.store.upsertRunUsage("run-u2", tid2, "agy", "gemini-4-neon", "2026-12-11", 9844, 4723, 21, 5000, 100, 1000, 21.0, sink.usage_json);
    const page2 = try d.store.queryThreadTimelinePageAlloc(tid2, 0, 0, 20);
    defer a.free(page2.entries_json);
    const parsed_page2 = try shared.protocol.parse([]shared.protocol.Entry, a, page2.entries_json);
    defer parsed_page2.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed_page2.value.len);
    try std.testing.expectEqualStrings("e-in", parsed_page2.value[0].ID);
    try std.testing.expectEqual(@as(i64, 42), parsed_page2.value[0].Seq);
    try std.testing.expectEqualStrings("usage", parsed_page2.value[1].Kind);
    try std.testing.expect(std.mem.indexOf(u8, parsed_page2.value[1].Text, "\"context_tokens\":9844") != null);

    // 5. Even when the visible tail page already contains the active run's usage entry,
    // missing historical `run_usage` rows are still carried forward without duplicating the visible run.
    try d.store.upsertRun("run-u3-live", tid2, "running", 2, "{\"ID\":\"run-u3-live\"}", "{\"ID\":\"run-u3-live\"}");
    try d.store.upsertTimelineEntry("run-u3-live-usage", tid2, "run-u3-live", 43, "{\"Seq\":43,\"ID\":\"run-u3-live-usage\",\"RunID\":\"run-u3-live\",\"Kind\":\"usage\",\"Text\":\"{\\\"total_tokens\\\":0,\\\"cache_known\\\":false,\\\"context_tokens\\\":350000}\"}");
    const page3 = try d.store.queryThreadTimelinePageAlloc(tid2, 0, 0, 20);
    defer a.free(page3.entries_json);
    const parsed_page3 = try shared.protocol.parse([]shared.protocol.Entry, a, page3.entries_json);
    defer parsed_page3.deinit();
    try std.testing.expectEqual(@as(usize, 3), parsed_page3.value.len);
    try std.testing.expectEqualStrings("e-in", parsed_page3.value[0].ID);
    try std.testing.expectEqualStrings("run-u2-usage-ctx", parsed_page3.value[1].ID);
    try std.testing.expectEqualStrings("run-u3-live-usage", parsed_page3.value[2].ID);
}

test "AgyTranscriptUsageTail streams per-step input/cache/output only for the active turn" {
    const a = std.testing.allocator;
    const io = @import("../workspace/workspace.zig").sharedProcIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const brain_root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(brain_root);
    const sid = "11111111-2222-3333-4444-555555555555";
    const logs_dir = try std.fs.path.join(a, &.{ brain_root, sid, ".system_generated", "logs" });
    defer a.free(logs_dir);
    try std.Io.Dir.cwd().createDirPath(io, logs_dir);
    const transcript_path = try std.fs.path.join(a, &.{ logs_dir, "transcript.jsonl" });
    defer a.free(transcript_path);

    // Seed prior turn history before beginTurn(): must NOT be counted in the new turn!
    const prior_turn =
        "{\"type\":\"USER_INPUT\",\"content\":\"old\"}\n" ++
        "{\"type\":\"PLANNER_RESPONSE\",\"input_tokens\":99999,\"cache_read_tokens\":888888,\"output_tokens\":7777}\n";
    {
        const f = try std.Io.Dir.cwd().createFile(io, transcript_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, prior_turn);
    }

    var tail: AgyTranscriptUsageTail = .{ .a = a };
    defer tail.deinit();
    tail.beginTurn(io, brain_root, sid);
    try std.testing.expectEqual(@as(?core.TurnEvent, null), tail.poll(io, false));

    // Append step 1 + a TOOL_RESULT + partial line for step 2.
    const step1 =
        "{\"type\":\"USER_INPUT\",\"content\":\"new\"}\n" ++
        "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-4-neon\",\"input_tokens\":5000,\"cache_read_tokens\":340000,\"output_tokens\":450,\"thinking\":\"long text\"}\n" ++
        "{\"type\":\"TOOL_RESULT\",\"content\":\"ignored\"}\n" ++
        "{\"type\":\"PLANNER_RESPONSE\",\"input_tokens\":2500,";
    {
        const f = try std.Io.Dir.cwd().openFile(io, transcript_path, .{ .mode = .read_write });
        defer f.close(io);
        const st = try f.stat(io);
        try f.writePositionalAll(io, step1, st.size);
    }
    const ev1 = tail.poll(io, false).?;
    try std.testing.expectEqual(@as(i64, 5000), ev1.input_tokens);
    try std.testing.expectEqual(@as(i64, 340000), ev1.cache_read_tokens);
    try std.testing.expectEqual(@as(i64, 450), ev1.output_tokens);
    try std.testing.expectEqual(@as(i64, 345450), ev1.total_tokens);
    try std.testing.expect(ev1.cache_known);
    try std.testing.expectEqual(@as(i64, 0), ev1.context_tokens);

    // Complete step 2 line and verify cumulative totals + carry reassembly.
    const step2_rest = "\"cache_read_tokens\":345000,\"output_tokens\":300}\n";
    {
        const f = try std.Io.Dir.cwd().openFile(io, transcript_path, .{ .mode = .read_write });
        defer f.close(io);
        const st = try f.stat(io);
        try f.writePositionalAll(io, step2_rest, st.size);
    }
    const ev2 = tail.poll(io, true).?;
    try std.testing.expectEqual(@as(i64, 7500), ev2.input_tokens);
    try std.testing.expectEqual(@as(i64, 685000), ev2.cache_read_tokens);
    try std.testing.expectEqual(@as(i64, 750), ev2.output_tokens);
    try std.testing.expectEqual(@as(i64, 693250), ev2.total_tokens);
    try std.testing.expectEqual(@as(i64, 347500), ev2.context_tokens);
    try std.testing.expect(ev2.cache_known);
}

test "LiveSink counts thinking streaming duration and cumulative Pi output across multi-step turns" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-pi-rate-test");
    defer d.deinit();
    var sink: LiveSink = .{
        .a = a,
        .daemon = d,
        .thread_id = "t",
        .run_id = "r",
        .runtime_id = "pi",
        .model = "gemini-4-neon",
        .epoch = 0,
        .usage_duration_ms = 690_000, // 11m30s wall clock including tool runs
    };
    defer {
        sink.outcome.deinit(a);
        sink.deinit();
    }
    var adapter = try reg.pi.PiAdapter.init(a, "pi");
    defer adapter.deinit();
    const ts: core.TurnSink = .{ .ctx = &sink, .emit_fn = LiveSink.onEvent };

    // Step 1: 15s of thinking + toolcall streaming produced 1500 output tokens (including thinking).
    sink.stream_active_ms = 15_000;
    try adapter.handleEventLine("{\"type\":\"agent_start\"}", ts);
    try adapter.handleEventLine("{\"type\":\"message_start\",\"message\":{\"role\":\"assistant\"}}", ts);
    try adapter.handleEventLine("{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\",\"stopReason\":\"toolUse\",\"usage\":{\"input\":2000,\"cacheRead\":196500,\"cacheWrite\":0,\"output\":1500,\"reasoning\":1400,\"totalTokens\":200000}}}", ts);
    try std.testing.expectApproxEqAbs(@as(f64, 100.0), sink.usage_tok_per_sec, 0.1);

    // Step 2: 1s trailing toolcall produced 81 output tokens after a long tool wait.
    // Cumulative output = 1581 over 16s active streaming = 98.8 tok/s (not 81 / 16s or 0.4 tok/s).
    sink.stream_active_ms = 16_000;
    try adapter.handleEventLine("{\"type\":\"message_start\",\"message\":{\"role\":\"assistant\"}}", ts);
    try adapter.handleEventLine("{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\",\"stopReason\":\"stop\",\"usage\":{\"input\":3200,\"cacheRead\":217619,\"cacheWrite\":0,\"output\":81,\"reasoning\":40,\"totalTokens\":220900}}}", ts);
    try std.testing.expectEqual(@as(i64, 1581), sink.usage_output);
    try std.testing.expectEqual(@as(i64, 220900), sink.usage_context_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 1581.0 / 16.0), sink.usage_tok_per_sec, 0.1);
}

test "ask helpers format Codex nested answers, Claude question-text answers, and one-time prompt hint" {
    const a = std.testing.allocator;

    // 1. Codex ToolRequestUserInputResponse requires {"<qid>":{"answers":[...]}}.
    const codex_ans = try formatCodexUserInputAnswersAlloc(a, "answer:{\"q1\":[\"A\",\"B\"]}");
    defer a.free(codex_ans);
    try std.testing.expectEqualStrings("{\"q1\":{\"answers\":[\"A\",\"B\"]}}", codex_ans);
    const codex_decline = try formatCodexUserInputAnswersAlloc(a, "decline");
    defer a.free(codex_decline);
    try std.testing.expectEqualStrings("{}", codex_decline);

    // 2. Claude AskUserQuestion updatedInput maps question text -> joined string.
    const claude_in = try std.json.parseFromSlice(std.json.Value, a, "{\"questions\":[{\"id\":\"q1\",\"question\":\"Deploy target?\",\"options\":[{\"label\":\"Prod\"},{\"label\":\"Staging\"}]}]}", .{});
    defer claude_in.deinit();
    const claude_updated = try formatClaudeAskUpdatedInputAlloc(a, claude_in.value, "answer:{\"q1\":[\"Prod\",\"Staging\"]}");
    defer a.free(claude_updated);
    const parsed_cu = try std.json.parseFromSlice(std.json.Value, a, claude_updated, .{});
    defer parsed_cu.deinit();
    try std.testing.expectEqualStrings("Prod, Staging", parsed_cu.value.object.get("answers").?.object.get("Deploy target?").?.string);
    try std.testing.expect(parsed_cu.value.object.get("questions") != null);

    // 3. One-time <kephal_interactive_ask> guidance fires once for interactive agy/claude only.
    const agy_first = (try appendInteractiveAskContextAlloc(a, "agy", "", "ask-hint-test-t1", true, "hello")).?;
    defer a.free(agy_first);
    try std.testing.expect(std.mem.indexOf(u8, agy_first, "<kephal_interactive_ask>") != null);
    try std.testing.expect(std.mem.endsWith(u8, agy_first, "hello"));

    try std.testing.expectEqual(@as(?[]u8, null), try appendInteractiveAskContextAlloc(a, "agy", "", "ask-hint-test-t1", true, "hello again"));
    try std.testing.expectEqual(@as(?[]u8, null), try appendInteractiveAskContextAlloc(a, "codex", "", "ask-hint-test-t2", true, "hello"));
    try std.testing.expectEqual(@as(?[]u8, null), try appendInteractiveAskContextAlloc(a, "claude", "subagent", "ask-hint-test-t3", true, "hello"));
}

test "runCodexLive enables ask flags, replies nested answers, handles non-blocking async asks and serverRequest/resolved" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(cwd);

    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", cwd);
    defer d.deinit();
    const router = @import("../core/router.zig");
    const subs = try router.Subsystems.init(a, "0.2.0-zig", cwd, cwd, &d.store);
    defer subs.deinit();
    subs.attach(d);

    const p = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/codex-ask-proj\",\"Name\":\"CodexAsk\"}", false);
    defer p.deinit(a);
    const parsed_p = try shared.protocol.parse(shared.protocol.Project, a, p.body);
    defer parsed_p.deinit();
    const t_req = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Runtime\":\"codex\",\"Title\":\"Ask\"}}", .{parsed_p.value.ID});
    defer a.free(t_req);
    const t = try d.dispatchRpc("thread.create", "", t_req, false);
    defer t.deinit(a);
    const parsed_t = try shared.protocol.parse(shared.protocol.Thread, a, t.body);
    defer parsed_t.deinit();
    const tid = parsed_t.value.ID;

    const args_path = try std.fs.path.join(a, &.{ cwd, "codex-ask-args.txt" });
    defer a.free(args_path);
    const reply_path = try std.fs.path.join(a, &.{ cwd, "codex-ask-reply.txt" });
    defer a.free(reply_path);

    const script = try std.fmt.allocPrint(
        a,
        \\#!/bin/sh
        \\printf '%s\n' "$@" > '{s}'
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      echo '{{"jsonrpc":"2.0","id":1,"result":{{}}}}'
        \\      ;;
        \\    *'"method":"thread/start"'*)
        \\      echo '{{"jsonrpc":"2.0","id":2,"result":{{"thread":{{"id":"ct-ask-1"}}}}}}'
        \\      ;;
        \\    *'"method":"turn/start"'*)
        \\      echo '{{"jsonrpc":"2.0","id":3,"result":{{"turn":{{"id":"turn-ask-1"}}}}}}'
        \\      echo '{{"method":"turn/started","params":{{"threadId":"ct-ask-1","turn":{{"id":"turn-ask-1"}}}}}}'
        \\      echo '{{"jsonrpc":"2.0","id":71,"method":"item/tool/requestUserInput","params":{{"itemId":"blk-1","isBlocking":true,"questions":[{{"id":"q1","question":"Pick one","options":[{{"label":"A"}},{{"label":"B"}}]}}]}}}}'
        \\      ;;
        \\    *'"id":71'*)
        \\      printf '%s\n' "$line" > '{s}'
        \\      echo '{{"jsonrpc":"2.0","id":72,"method":"item/tool/requestUserInput","params":{{"itemId":"nb-resolved","isBlocking":false,"questions":[{{"id":"q2","question":"Temp?"}}]}}}}'
        \\      echo '{{"method":"turn/started","params":{{"threadId":"child","turn":{{"id":"child-turn"}}}}}}'
        \\      echo '{{"method":"error","params":{{"threadId":"child","turnId":"child-turn","error":{{"message":"child failed"}},"willRetry":false}}}}'
        \\      echo '{{"method":"turn/completed","params":{{"threadId":"child","turn":{{"id":"child-turn","status":"completed"}}}}}}'
        \\      echo '{{"method":"turn/completed","params":{{"threadId":"ct-ask-1","turn":{{"id":"stale","status":"completed"}}}}}}'
        \\      echo '{{"method":"serverRequest/resolved","params":{{"requestId":72}}}}'
        \\      echo '{{"jsonrpc":"2.0","id":73,"method":"item/tool/requestUserInput","params":{{"itemId":"nb-persist","isBlocking":false,"questions":[{{"id":"q3","question":"Keep cache?","options":[{{"label":"Yes"}},{{"label":"No"}}]}}]}}}}'
        \\      echo '{{"method":"item/completed","params":{{"item":{{"id":"msg-1","type":"agentMessage","text":"Done!"}}}}}}'
        \\      echo '{{"method":"turn/completed","params":{{"threadId":"ct-ask-1","turn":{{"id":"turn-ask-1","status":"completed"}}}}}}'
        \\      exit 0
        \\      ;;
        \\  esac
        \\done
        \\
    ,
        .{ args_path, reply_path },
    );
    defer a.free(script);
    try tmp.dir.writeFile(io, .{ .sub_path = "mock-codex-ask", .data = script });
    const mock_exe = try std.fs.path.join(a, &.{ cwd, "mock-codex-ask" });
    defer a.free(mock_exe);
    const mock_z = try a.dupeSentinel(u8, mock_exe, 0);
    defer a.free(mock_z);
    _ = std.c.chmod(mock_z.ptr, 0o755);

    const Answerer = struct {
        daemon: *Daemon,
        thread_id: []const u8,
        stop: std.atomic.Value(bool) = .init(false),
        answered: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            const alloc = std.heap.page_allocator;
            const lio = std.Io.Threaded.global_single_threaded.io();
            var tries: usize = 0;
            while (tries < 1000 and !self.stop.load(.acquire)) : (tries += 1) {
                var card_id: ?[]u8 = null;
                {
                    self.daemon.actor_mu.lockUncancelable(lio);
                    defer self.daemon.actor_mu.unlock(lio);
                    if (self.daemon.store.cachedApprovals()) |raw| {
                        if (std.json.parseFromSlice(std.json.Value, alloc, raw, .{})) |parsed| {
                            defer parsed.deinit();
                            if (parsed.value == .array) {
                                for (parsed.value.array.items) |row| {
                                    if (row != .object) continue;
                                    const th_id = if (row.object.get("ThreadID")) |tv| (if (tv == .string) tv.string else "") else "";
                                    if (!std.mem.eql(u8, th_id, self.thread_id)) continue;
                                    const sum = if (row.object.get("Summary")) |sv| (if (sv == .string) sv.string else "") else "";
                                    if (std.mem.indexOf(u8, sum, "\"blk-1\"") != null) {
                                        if (row.object.get("ID")) |iv| if (iv == .string) {
                                            card_id = alloc.dupe(u8, iv.string) catch null;
                                            break;
                                        };
                                    }
                                }
                            }
                        } else |_| {}
                    } else |_| {}
                }
                if (card_id) |cid| {
                    defer alloc.free(cid);
                    const req = std.fmt.allocPrint(alloc, "{{\"ID\":\"{s}\",\"Decision\":\"answer:{{\\\"q1\\\":[\\\"B\\\"]}}\"}}", .{cid}) catch return;
                    defer alloc.free(req);
                    if (self.daemon.dispatchRpc("approval.decide", "", req, false)) |res| {
                        res.deinit(self.daemon.allocator);
                        self.answered.store(true, .release);
                        return;
                    } else |_| {}
                }
                lio.sleep(.fromMilliseconds(10), .awake) catch {};
            }
        }
    };

    var ans: Answerer = .{ .daemon = d, .thread_id = tid };
    const th = try std.Thread.spawn(.{}, Answerer.run, .{&ans});
    defer {
        ans.stop.store(true, .release);
        th.join();
    }

    const spec: LiveTurnSpec = .{
        .thread_id = @constCast(tid),
        .run_id = @constCast("run-codex-ask"),
        .writer_id = @constCast("w-codex-ask"),
        .epoch = 1,
        .runtime = @constCast("codex"),
        .model = @constCast(""),
        .effort = @constCast(""),
        .permission_mode = @constCast("full-access"),
        .service_tier = @constCast(""),
        .provider_id = @constCast(""),
        .cwd = @constCast(cwd),
        .prompt = @constCast("hi"),
        .created_at = @constCast(""),
        .started_at = @constCast(""),
    };
    try d.store.upsertRun(spec.run_id, tid, "running", 1, "{\"ID\":\"run-codex-ask\",\"State\":\"running\"}", "{\"ID\":\"run-codex-ask\",\"State\":\"running\"}");
    var sink: LiveSink = .{ .a = a, .daemon = d, .thread_id = spec.thread_id, .run_id = spec.run_id, .runtime_id = "codex", .epoch = 0 };
    defer {
        sink.outcome.deinit(a);
        sink.deinit();
    }
    var guard: thread_lock.TurnLockGuard = .{ .allocator = a, .lock_dir = &.{} };
    defer guard.release();

    try runCodexLive(a, d, &spec, mock_exe, &sink, &guard);
    try std.testing.expect(ans.answered.load(.acquire));
    try std.testing.expect(sink.outcome.completed and !sink.outcome.failed);
    try std.testing.expectEqualStrings("", sink.outcome.error_message);

    // 1. Codex was launched with both interactive ask and async ask feature flags.
    const args_txt = try tmp.dir.readFileAlloc(io, "codex-ask-args.txt", a, .limited(1 << 16));
    defer a.free(args_txt);
    try std.testing.expect(std.mem.indexOf(u8, args_txt, "features.default_mode_request_user_input=true") != null);
    try std.testing.expect(std.mem.indexOf(u8, args_txt, "features.send_message_to_user_async=true") != null);

    // 2. Blocking requestUserInput reply used nested {"answers":{"q1":{"answers":["B"]}}} format.
    const reply_txt = try tmp.dir.readFileAlloc(io, "codex-ask-reply.txt", a, .limited(1 << 16));
    defer a.free(reply_txt);
    try std.testing.expect(std.mem.indexOf(u8, reply_txt, "\"answers\":{\"q1\":{\"answers\":[\"B\"]}}") != null);

    // 3. Unanswered non-blocking requestUserInput was converted to persistent async_user_input event on turn/completed.
    const page = try d.store.queryThreadTimelinePageAlloc(tid, 0, 0, 50);
    defer a.free(page.entries_json);
    try std.testing.expect(std.mem.indexOf(u8, page.entries_json, "\"Kind\":\"event\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, page.entries_json, "\"Title\":\"async_user_input\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, page.entries_json, "nb-persist") != null);
    try std.testing.expect(std.mem.indexOf(u8, page.entries_json, "nb-resolved") == null);
    try std.testing.expect(std.mem.indexOf(u8, page.entries_json, "Keep cache?") != null);

    // 4. All approvals (blocking, serverRequest/resolved, and non-blocking on turn/completed) were settled.
    {
        const lio = std.Io.Threaded.global_single_threaded.io();
        d.actor_mu.lockUncancelable(lio);
        defer d.actor_mu.unlock(lio);
        const pending = try d.store.cachedApprovals();
        try std.testing.expectEqualStrings("[]", pending);
    }
}

test "runAgyLive handles session/ask_question server request and replies with nested answers" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(cwd);

    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", cwd);
    defer d.deinit();
    const router = @import("../core/router.zig");
    const subs = try router.Subsystems.init(a, "0.2.0-zig", cwd, cwd, &d.store);
    defer subs.deinit();
    subs.attach(d);

    const p = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/agy-ask-proj\",\"Name\":\"AgyAsk\"}", false);
    defer p.deinit(a);
    const parsed_p = try shared.protocol.parse(shared.protocol.Project, a, p.body);
    defer parsed_p.deinit();
    const t_req = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Runtime\":\"agy\",\"Title\":\"AgyAsk\"}}", .{parsed_p.value.ID});
    defer a.free(t_req);
    const t = try d.dispatchRpc("thread.create", "", t_req, false);
    defer t.deinit(a);
    const parsed_t = try shared.protocol.parse(shared.protocol.Thread, a, t.body);
    defer parsed_t.deinit();
    const tid = parsed_t.value.ID;

    const reply_path = try std.fs.path.join(a, &.{ cwd, "agy-ask-reply.txt" });
    defer a.free(reply_path);
    const script = try std.fmt.allocPrint(
        a,
        \\#!/bin/sh
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      echo '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":1}}}}'
        \\      ;;
        \\    *'"method":"session/new"'*)
        \\      echo '{{"jsonrpc":"2.0","id":20,"result":{{"sessionId":"agy-s-ask"}}}}'
        \\      ;;
        \\    *'"method":"session/prompt"'*)
        \\      echo '{{"jsonrpc":"2.0","id":88,"method":"session/ask_question","params":{{"questions":[{{"question":"Target?","options":["A","B"]}}]}}}}'
        \\      ;;
        \\    *'"id":88'*)
        \\      printf '%s\n' "$line" > '{s}'
        \\      echo '{{"jsonrpc":"2.0","id":5,"result":{{"stopReason":"end_turn"}}}}'
        \\      exit 0
        \\      ;;
        \\  esac
        \\done
        \\
    ,
        .{reply_path},
    );
    defer a.free(script);
    try tmp.dir.writeFile(io, .{ .sub_path = "mock-agy-ask", .data = script });
    const mock_exe = try std.fs.path.join(a, &.{ cwd, "mock-agy-ask" });
    defer a.free(mock_exe);
    const mock_z = try a.dupeSentinel(u8, mock_exe, 0);
    defer a.free(mock_z);
    _ = std.c.chmod(mock_z.ptr, 0o755);

    const Answerer = struct {
        daemon: *Daemon,
        thread_id: []const u8,
        stop: std.atomic.Value(bool) = .init(false),
        answered: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            const alloc = std.heap.page_allocator;
            const lio = std.Io.Threaded.global_single_threaded.io();
            var tries: usize = 0;
            while (tries < 1000 and !self.stop.load(.acquire)) : (tries += 1) {
                var card_id: ?[]u8 = null;
                {
                    self.daemon.actor_mu.lockUncancelable(lio);
                    defer self.daemon.actor_mu.unlock(lio);
                    if (self.daemon.store.cachedApprovals()) |raw| {
                        if (std.json.parseFromSlice(std.json.Value, alloc, raw, .{})) |parsed| {
                            defer parsed.deinit();
                            if (parsed.value == .array) {
                                for (parsed.value.array.items) |row| {
                                    if (row != .object) continue;
                                    const th_id = if (row.object.get("ThreadID")) |tv| (if (tv == .string) tv.string else "") else "";
                                    if (!std.mem.eql(u8, th_id, self.thread_id)) continue;
                                    if (row.object.get("ID")) |iv| if (iv == .string) {
                                        card_id = alloc.dupe(u8, iv.string) catch null;
                                        break;
                                    };
                                }
                            }
                        } else |_| {}
                    } else |_| {}
                }
                if (card_id) |cid| {
                    defer alloc.free(cid);
                    const req = std.fmt.allocPrint(alloc, "{{\"ID\":\"{s}\",\"Decision\":\"answer:{{\\\"q1\\\":[\\\"A\\\"]}}\"}}", .{cid}) catch return;
                    defer alloc.free(req);
                    if (self.daemon.dispatchRpc("approval.decide", "", req, false)) |res| {
                        res.deinit(self.daemon.allocator);
                        self.answered.store(true, .release);
                        return;
                    } else |_| {}
                }
                lio.sleep(.fromMilliseconds(10), .awake) catch {};
            }
        }
    };

    var ans: Answerer = .{ .daemon = d, .thread_id = tid };
    const th = try std.Thread.spawn(.{}, Answerer.run, .{&ans});
    defer {
        ans.stop.store(true, .release);
        th.join();
    }

    const spec: LiveTurnSpec = .{
        .thread_id = @constCast(tid),
        .run_id = @constCast("run-agy-ask"),
        .writer_id = @constCast("w-agy-ask"),
        .epoch = 1,
        .runtime = @constCast("agy"),
        .model = @constCast(""),
        .effort = @constCast(""),
        .permission_mode = @constCast("full-access"),
        .service_tier = @constCast(""),
        .provider_id = @constCast(""),
        .cwd = @constCast(cwd),
        .prompt = @constCast("hi"),
        .created_at = @constCast(""),
        .started_at = @constCast(""),
    };
    try d.store.upsertRun(spec.run_id, tid, "running", 1, "{\"ID\":\"run-agy-ask\",\"State\":\"running\"}", "{\"ID\":\"run-agy-ask\",\"State\":\"running\"}");
    var sink: LiveSink = .{ .a = a, .daemon = d, .thread_id = spec.thread_id, .run_id = spec.run_id, .runtime_id = "agy", .epoch = 0 };
    defer {
        sink.outcome.deinit(a);
        sink.deinit();
    }

    try runAgyLive(a, d, &spec, mock_exe, &sink);
    try std.testing.expect(ans.answered.load(.acquire));

    const reply_txt = try tmp.dir.readFileAlloc(io, "agy-ask-reply.txt", a, .limited(1 << 16));
    defer a.free(reply_txt);
    try std.testing.expect(std.mem.indexOf(u8, reply_txt, "\"id\":88") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply_txt, "\"answers\":{\"q1\":{\"answers\":[\"A\"]}}") != null);
}

test "CUA proactive guidance, Claude allowlists, and desktop-input guard hooks" {
    const a = std.testing.allocator;
    warm_pool.resetComputerUseHints();
    defer warm_pool.resetComputerUseHints();

    // 1. One-time <kephal_computer_use> guidance fires once per (thread, runtime) when enabled + installed.
    const agy_first = (try appendComputerUseContextAlloc(a, "agy", "", "full-access", "cua-hint-t1", true, true, true, "check the app")).?;
    defer a.free(agy_first);
    try std.testing.expect(std.mem.indexOf(u8, agy_first, "<kephal_computer_use>") != null);
    try std.testing.expect(std.mem.indexOf(u8, agy_first, "kephal_computer") != null);
    try std.testing.expect(std.mem.endsWith(u8, agy_first, "check the app"));

    // Second call on same (thread, runtime) returns null until resetComputerUseHints().
    try std.testing.expectEqual(@as(?[]u8, null), try appendComputerUseContextAlloc(a, "agy", "", "full-access", "cua-hint-t1", true, true, true, "next turn"));
    warm_pool.resetComputerUseHints();
    const agy_after_reset = (try appendComputerUseContextAlloc(a, "agy", "", "full-access", "cua-hint-t1", true, true, true, "after enable")).?;
    defer a.free(agy_after_reset);
    try std.testing.expect(std.mem.indexOf(u8, agy_after_reset, "<kephal_computer_use>") != null);

    // Skipped when disabled, driver missing, subagent, plan mode, or pi runtime.
    try std.testing.expectEqual(@as(?[]u8, null), try appendComputerUseContextAlloc(a, "codex", "", "full-access", "cua-hint-t2", true, false, true, "hi"));
    try std.testing.expectEqual(@as(?[]u8, null), try appendComputerUseContextAlloc(a, "codex", "", "full-access", "cua-hint-t3", true, true, false, "hi"));
    try std.testing.expectEqual(@as(?[]u8, null), try appendComputerUseContextAlloc(a, "claude", "subagent", "full-access", "cua-hint-t4", true, true, true, "hi"));
    try std.testing.expectEqual(@as(?[]u8, null), try appendComputerUseContextAlloc(a, "claude", "", "plan", "cua-hint-t5", true, true, true, "hi"));
    try std.testing.expectEqual(@as(?[]u8, null), try appendComputerUseContextAlloc(a, "pi", "", "full-access", "cua-hint-t6", true, true, true, "hi"));

    // 2. Claude non-full-access allowlist includes kephal_computer when enabled & not plan.
    try std.testing.expectEqualStrings("mcp__kephal__*,mcp__kephal_browser__*,mcp__kephal_computer__*", claudeAllowedMcpTools("accept-edits", true));
    try std.testing.expectEqualStrings("mcp__kephal__*,mcp__kephal_browser__*,mcp__kephal_computer__list_tools", claudeAllowedMcpTools("plan", true));
    try std.testing.expectEqualStrings("mcp__kephal__*,mcp__kephal_browser__*,mcp__kephal_computer__list_tools", claudeAllowedMcpTools("accept-edits", false));

    // 3. Claude inline --settings guard hook JSON is valid and calls guard-desktop-input.
    const claude_cfg = try buildClaudeDesktopGuardSettingsJsonAlloc(a, "/opt/kephal", true);
    defer a.free(claude_cfg);
    const cp = try std.json.parseFromSlice(std.json.Value, a, claude_cfg, .{});
    defer cp.deinit();
    const pre_arr = cp.value.object.get("hooks").?.object.get("PreToolUse").?.array.items;
    try std.testing.expectEqualStrings("Bash", pre_arr[0].object.get("matcher").?.string);
    const c_cmd = pre_arr[0].object.get("hooks").?.array.items[0].object.get("command").?.string;
    try std.testing.expect(std.mem.indexOf(u8, c_cmd, "guard-desktop-input --runtime claude --enabled=true") != null);
    try std.testing.expect(cp.value.object.get("env") == null);

    // 3b. Claude custom-provider --settings merges guard hooks + route env overrides (precedence over ~/.claude/settings.json)
    // and stages cleanly in a private file under runtime-profiles/claude/.
    const sample_env = [_]providers.EnvPair{
        .{ .key = "ANTHROPIC_BASE_URL", .value = "https://opencode.ai/inference/go/anthropic" },
        .{ .key = "ANTHROPIC_AUTH_TOKEN", .value = "tok-go" },
        .{ .key = "ANTHROPIC_CUSTOM_HEADERS", .value = "x-opencode-org-id: org-1\nx-opencode-session: ses_thr-1" },
    };
    const sample_strip = [_][]const u8{ "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX" };
    const route_cfg = try buildClaudeSettingsJsonAlloc(a, "/opt/kephal", true, .{
        .env_vars = &sample_env,
        .strip_env = &sample_strip,
        .upstream_model = "deepseek-v4.1-flash",
    });
    defer a.free(route_cfg);
    const rp = try std.json.parseFromSlice(std.json.Value, a, route_cfg, .{});
    defer rp.deinit();
    try std.testing.expect(rp.value.object.get("hooks") != null);
    const renv = rp.value.object.get("env").?.object;
    try std.testing.expectEqualStrings("https://opencode.ai/inference/go/anthropic", renv.get("ANTHROPIC_BASE_URL").?.string);
    try std.testing.expectEqualStrings("tok-go", renv.get("ANTHROPIC_AUTH_TOKEN").?.string);
    try std.testing.expectEqualStrings("", renv.get("ANTHROPIC_API_KEY").?.string);
    try std.testing.expectEqualStrings("", renv.get("CLAUDE_CODE_USE_BEDROCK").?.string);
    try std.testing.expectEqualStrings("deepseek-v4.1-flash", renv.get("ANTHROPIC_SMALL_FAST_MODEL").?.string);
    try std.testing.expectEqualStrings("deepseek-v4.1-flash", renv.get("ANTHROPIC_DEFAULT_HAIKU_MODEL").?.string);
    try std.testing.expectEqualStrings("x-opencode-org-id: org-1\nx-opencode-session: ses_thr-1", renv.get("ANTHROPIC_CUSTOM_HEADERS").?.string);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(tmp_root);
    const f1 = try stageClaudeRouteSettingsFileAlloc(a, std.testing.io, tmp_root, "thr-1", route_cfg);
    defer a.free(f1);
    const f2 = try stageClaudeRouteSettingsFileAlloc(a, std.testing.io, tmp_root, "thr-2", route_cfg);
    defer a.free(f2);
    try std.testing.expect(!std.mem.eql(u8, f1, f2));
    const read_back = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, f1, a, .limited(64 * 1024));
    defer a.free(read_back);
    try std.testing.expectEqualStrings(route_cfg, read_back);

    // 4. AGY hooks.json merge preserves existing user hooks while updating kephal-desktop-input-guard.
    const merged_agy = try mergeAgyDesktopGuardHooksJsonAlloc(a, "{\"user-hook\":{\"enabled\":true}}", "/opt/kephal", false);
    defer a.free(merged_agy);
    const ap = try std.json.parseFromSlice(std.json.Value, a, merged_agy, .{});
    defer ap.deinit();
    try std.testing.expect(ap.value.object.get("user-hook") != null);
    const guard_entry = ap.value.object.get("kephal-desktop-input-guard").?.object;
    try std.testing.expect(guard_entry.get("enabled").?.bool);
    const a_cmd = guard_entry.get("PreToolUse").?.array.items[0].object.get("hooks").?.array.items[0].object.get("command").?.string;
    try std.testing.expect(std.mem.indexOf(u8, a_cmd, "guard-desktop-input --runtime agy --enabled=false") != null);
}

test "cross-agent A -> B -> A switch-back injects delta handoff and auto-downgrades overfull parked session" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-delta-test");
    defer d.deinit();

    const p = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/delta-ws\",\"Name\":\"DeltaWS\"}", false);
    defer p.deinit(a);
    const parsed_p = try shared.protocol.parse(shared.protocol.Project, a, p.body);
    defer parsed_p.deinit();

    const tc = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"Delta Switch\",\"Runtime\":\"claude\"}}", .{parsed_p.value.ID});
    defer a.free(tc);
    const t = try d.dispatchRpc("thread.create", "", tc, false);
    defer t.deinit(a);
    const parsed_t = try shared.protocol.parse(shared.protocol.Thread, a, t.body);
    defer parsed_t.deinit();
    const tid = parsed_t.value.ID;

    // 1. Claude runs turn 1 (seq 1..2) and saves session + watermark seq=2 + 40k parked tokens.
    try d.store.upsertTimelineEntry("d1", tid, "r1", 1, "{\"ID\":\"d1\",\"RunID\":\"r1\",\"Runtime\":\"claude\",\"Seq\":1,\"Kind\":\"input\",\"Text\":\"CLAUDE_OLD_SECRET_1\"}");
    try d.store.upsertTimelineEntry("d2", tid, "r1", 2, "{\"ID\":\"d2\",\"RunID\":\"r1\",\"Runtime\":\"claude\",\"Seq\":2,\"Kind\":\"assistant\",\"Text\":\"CLAUDE_OLD_ANSWER_1\"}");
    {
        const io = std.Io.Threaded.global_single_threaded.io();
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        d.updateThreadSessionProgressLocked(tid, "claude", "claude-sid-A", "2026-12-19T10:00:00Z", 2, 40_000, 200_000, true);
    }

    // 2. User switches to Pi via thread.config and Pi executes turn 2 (seq 3..4).
    const sw_pi = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Runtime\":\"pi\"}}", .{tid});
    defer a.free(sw_pi);
    const r_sw1 = try d.dispatchRpc("thread.config", "", sw_pi, false);
    defer r_sw1.deinit(a);

    try d.store.upsertTimelineEntry("d3", tid, "r2", 3, "{\"ID\":\"d3\",\"RunID\":\"r2\",\"Runtime\":\"pi\",\"Seq\":3,\"Kind\":\"input\",\"Text\":\"PI_WORK_INPUT_2\"}");
    try d.store.upsertTimelineEntry("d4", tid, "r2", 4, "{\"ID\":\"d4\",\"RunID\":\"r2\",\"Runtime\":\"pi\",\"Seq\":4,\"Kind\":\"assistant\",\"Text\":\"PI_WORK_PATCHED_AUTH\"}");
    {
        const io = std.Io.Threaded.global_single_threaded.io();
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        d.updateThreadSessionProgressLocked(tid, "pi", "pi-sid-B", "2026-12-19T10:01:00Z", 4, 20_000, 200_000, true);
    }

    // 3. User switches back to Claude (has saved claude-sid-A, seq=2, 40k tokens out of 200k window):
    //    resolvePlan MUST pick .delta with after_seq=2, and buildTurnPromptAlloc MUST include Pi's delta
    //    while omitting Claude's already-known seq 1..2!
    const sw_cl = try std.fmt.allocPrint(a, "{{\"ThreadID\":\"{s}\",\"Runtime\":\"claude\",\"Model\":\"claude-sonnet-4-6\"}}", .{tid});
    defer a.free(sw_cl);
    const r_sw2 = try d.dispatchRpc("thread.config", "", sw_cl, false);
    defer r_sw2.deinit(a);

    const spec_back: LiveTurnSpec = .{
        .run_id = @constCast("r3"),
        .thread_id = @constCast(tid),
        .writer_id = @constCast("w3"),
        .epoch = 3,
        .runtime = @constCast("claude"),
        .model = @constCast("claude-sonnet-4-6"),
        .effort = @constCast(""),
        .permission_mode = @constCast("full-access"),
        .service_tier = @constCast(""),
        .provider_id = @constCast("claude-sid-A"),
        .cwd = @constCast("/tmp/delta-ws"),
        .prompt = @constCast("Review Pi's auth patch"),
        .created_at = @constCast(""),
        .started_at = @constCast(""),
    };
    const plan_delta = session_handoff.resolvePlan(a, d, &spec_back);
    try std.testing.expectEqual(session_handoff.Mode.delta, plan_delta.mode);
    try std.testing.expectEqual(@as(i64, 2), plan_delta.after_seq);
    try std.testing.expect(!plan_delta.downgraded_from_parked);

    const delta_prompt = (try buildTurnPromptAlloc(a, d, &spec_back)) orelse return error.MissingDeltaPrompt;
    defer a.free(delta_prompt);
    try std.testing.expect(std.mem.indexOf(u8, delta_prompt, "mode=\"delta\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, delta_prompt, "PI_WORK_PATCHED_AUTH") != null);
    try std.testing.expect(std.mem.indexOf(u8, delta_prompt, "CLAUDE_OLD_SECRET_1") == null);

    // 4. Pure control slash command (/compact) must NOT trigger handoff!
    var spec_ctrl = spec_back;
    spec_ctrl.prompt = @constCast("/compact");
    try std.testing.expectEqual(session_handoff.Mode.none, session_handoff.resolvePlan(a, d, &spec_ctrl).mode);
    try std.testing.expect((try buildTurnPromptAlloc(a, d, &spec_ctrl)) == null);

    // 5. If Claude's parked session was nearly full (130k of 200k -> usable 140k - 130k = 10k < 24k):
    //    resolvePlan MUST auto-downgrade to fresh + full!
    {
        const io = std.Io.Threaded.global_single_threaded.io();
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        d.updateThreadSessionProgressLocked(tid, "claude", "claude-sid-A", "2026-12-19T10:02:00Z", 2, 130_000, 200_000, false);
    }
    const plan_down = session_handoff.resolvePlan(a, d, &spec_back);
    try std.testing.expectEqual(session_handoff.Mode.full, plan_down.mode);
    try std.testing.expect(plan_down.downgraded_from_parked);
}

test {
    _ = session_handoff;
}
