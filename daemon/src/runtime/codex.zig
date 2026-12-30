//! Independent Native Codex Protocol Module (`codex app-server` JSON-RPC 2.0).
//! Preserves 100% of Codex-native items, reasoning deltas, command/file-change events,
//! MCP/web/subagent tools, plan updates, usage telemetry, approval requests, and localImage inputs.
//! Shares ONLY process pooling/framing/approval primitives from `runtime/core.zig`.
const std = @import("std");
const shared = @import("shared");
const core = @import("core.zig");
const Allocator = std.mem.Allocator;

pub const runtime_id = "codex";

const Tokens = struct {
    input: i64 = 0,
    read: i64 = 0,
    write: i64 = 0,
    output: i64 = 0,
    total: i64 = 0,

    fn parse(bucket: ?std.json.ObjectMap) Tokens {
        const read = @max(0, getInt(bucket, "cachedInputTokens"));
        // app-server includes both cache buckets in inputTokens. The legacy
        // cacheCreationInputTokens counter was reported separately.
        const included_write = @max(0, getInt(bucket, "cacheWriteInputTokens"));
        const cached = read +| included_write;
        const input = @max(cached, getInt(bucket, "inputTokens")) - cached;
        const write = if (included_write > 0) included_write else @max(0, getInt(bucket, "cacheCreationInputTokens"));
        const output = @max(0, getInt(bucket, "outputTokens"), getInt(bucket, "reasoningOutputTokens"));
        return .{
            .input = input,
            .read = read,
            .write = write,
            .output = output,
            .total = @max(getInt(bucket, "totalTokens"), input +| read +| write +| output),
        };
    }

    fn add(self: *Tokens, step: Tokens) void {
        inline for (@typeInfo(Tokens).@"struct".field_names) |name| @field(self, name) +|= @field(step, name);
    }

    fn delta(self: Tokens, previous: Tokens, last: Tokens) Tokens {
        // A reset (e.g. compaction) invalidates the previous baseline.
        if (self.total < previous.total or self.output < previous.output) return last;
        var result: Tokens = .{};
        inline for (@typeInfo(Tokens).@"struct".field_names) |name| {
            const current = @field(self, name);
            const prior = @field(previous, name);
            @field(result, name) = if (current >= prior and current > 0) current - prior else @field(last, name);
        }
        return result;
    }
};

pub const Notification = struct {
    method: []const u8,
    params: ?std.json.ObjectMap,
    turn_id: []const u8,

    /// The app-server exposes willRetry separately, but the count is only
    /// available in the message ("Reconnecting... 1/5"). Never forward raw
    /// provider diagnostics or assume a fixed retry budget.
    pub fn retry(self: Notification) ?shared.protocol.RunRetry {
        if (!std.mem.eql(u8, self.method, "error")) return null;
        const params = self.params orelse return null;
        const flag = params.get("willRetry") orelse return null;
        if (flag != .bool or !flag.bool) return null;
        const msg = std.mem.trim(u8, getStr(getObj(params, "error"), "message"), " \t\r\n");
        const start = std.mem.lastIndexOfScalar(u8, msg, ' ') orelse return .{};
        const counts = std.mem.trim(u8, msg[start + 1 ..], "()");
        const slash = std.mem.indexOfScalar(u8, counts, '/') orelse return .{};
        const attempt = std.fmt.parseInt(u32, counts[0..slash], 10) catch return .{};
        const limit = std.fmt.parseInt(u32, counts[slash + 1 ..], 10) catch return .{};
        if (attempt == 0 or attempt > limit) return .{};
        return .{ .Attempt = attempt, .Limit = limit };
    }

    /// A steer acknowledgement, usage report, or previously dispatched
    /// background command finishing says nothing about the model connection.
    pub fn resumesResponse(self: Notification) bool {
        const method = self.method;
        if (std.mem.eql(u8, method, "turn/completed") or std.mem.eql(u8, method, "turn/plan/updated")) return true;
        if (std.mem.eql(u8, method, "item/started") or std.mem.eql(u8, method, "item/completed")) {
            const kind = getStr(getObj(self.params, "item"), "type");
            if (std.mem.eql(u8, kind, "agentMessage") or std.mem.eql(u8, kind, "reasoning") or std.mem.eql(u8, kind, "plan")) return true;
            return std.mem.eql(u8, method, "item/started") and kind.len > 0 and
                !std.mem.eql(u8, kind, "userMessage") and !std.mem.eql(u8, kind, "subAgentActivity");
        }
        return std.mem.eql(u8, method, "item/agentMessage/delta") or
            std.mem.startsWith(u8, method, "item/reasoning/") or std.mem.eql(u8, method, "item/plan/delta");
    }
};

fn agentPhase(item: ?std.json.ObjectMap) ?shared.protocol.AssistantPhase {
    if (std.mem.eql(u8, getStr(item, "delivery"), "async")) return .commentary;
    return std.meta.stringToEnum(shared.protocol.AssistantPhase, getStr(item, "phase"));
}

/// One tracker per turn, never shared by concurrent users of the adapter.
pub const TurnUsage = struct {
    thread_id: []const u8 = "",
    turn_key: ?u64 = null,
    resumed: bool = false,
    previous: ?Tokens = null,
    spend: Tokens = .{},
    active_agent_msg_id: [128]u8 = undefined,
    active_agent_msg_id_len: usize = 0,
    active_agent_phase: ?shared.protocol.AssistantPhase = null,
    active_reasoning_id: [128]u8 = undefined,
    active_reasoning_id_len: usize = 0,

    pub fn started(self: *TurnUsage, id: []const u8) void {
        if (id.len > 0) self.turn_key = std.hash.Wyhash.hash(0, id);
    }

    fn setActiveAgentMsgId(self: *TurnUsage, id: []const u8) void {
        const n = @min(id.len, self.active_agent_msg_id.len);
        if (n > 0) @memcpy(self.active_agent_msg_id[0..n], id[0..n]);
        self.active_agent_msg_id_len = n;
    }

    fn activeAgentMsgId(self: *const TurnUsage) []const u8 {
        return self.active_agent_msg_id[0..self.active_agent_msg_id_len];
    }

    fn setActiveReasoningId(self: *TurnUsage, id: []const u8) void {
        const n = @min(id.len, self.active_reasoning_id.len);
        if (n > 0) @memcpy(self.active_reasoning_id[0..n], id[0..n]);
        self.active_reasoning_id_len = n;
    }

    fn activeReasoningId(self: *const TurnUsage) []const u8 {
        return self.active_reasoning_id[0..self.active_reasoning_id_len];
    }

    pub fn startResponse(self: *TurnUsage, obj: std.json.ObjectMap) []const u8 {
        const id = getStr(getObj(getObj(obj, "result"), "turn"), "id");
        self.started(id);
        return id;
    }

    // One app-server streams multiple threads. Only the envelope identifies the
    // sender; a parent subAgentActivity item names its child inside the item.
    pub fn notification(self: *const TurnUsage, obj: std.json.ObjectMap) ?Notification {
        const method = getStr(obj, "method");
        if (method.len == 0) return null;
        const params = getObj(obj, "params");
        const thread = getStr(params, "threadId");
        if (thread.len > 0 and self.thread_id.len > 0 and !std.mem.eql(u8, thread, self.thread_id)) return null;
        const nested = getStr(getObj(params, "turn"), "id");
        const id = if (nested.len > 0) nested else getStr(params, "turnId");
        if (self.turn_key) |key| {
            if (id.len > 0 and std.hash.Wyhash.hash(0, id) != key) return null;
        } else if (self.resumed and id.len > 0 and !std.mem.eql(u8, method, "turn/started") and
            !std.mem.eql(u8, method, "thread/tokenUsage/updated")) return null;
        return .{ .method = method, .params = params, .turn_id = id };
    }

    fn sample(self: *TurnUsage, params: ?std.json.ObjectMap) ?core.TurnEvent {
        const usage = getObj(params, "tokenUsage") orelse return null;
        const total = Tokens.parse(getObj(usage, "total"));
        const last = Tokens.parse(getObj(usage, "last"));
        // thread/resume can replay the preceding turn before turn/start is acknowledged.
        // Even its "last" belongs to history. Only retain the cumulative baseline.
        if (self.resumed and self.turn_key == null) {
            if (total.total > 0) self.previous = total;
            return null;
        }
        var step = last;
        if (total.total > 0) {
            if (self.previous) |previous| {
                if (std.meta.eql(total, previous)) return null;
                step = total.delta(previous, last);
            } else if (!self.resumed and self.spend.total == 0 and last.total == 0) {
                step = total;
            }
            self.previous = total;
        } else if (last.total > 0) {
            // A last-only report was counted directly. Don't count it again
            // when the next cumulative sample arrives.
            self.previous = null;
        }
        self.spend.add(step);
        const window = getInt(usage, "modelContextWindow");
        if (step.total == 0 and last.total == 0 and window <= 0) return null;
        return .{
            .kind = .usage,
            .input_tokens = self.spend.input,
            .output_tokens = self.spend.output,
            .cache_read_tokens = self.spend.read,
            .cache_write_tokens = self.spend.write,
            .total_tokens = self.spend.total,
            .cache_known = self.spend.total > 0,
            .context_tokens = last.total,
            .context_window = window,
        };
    }
};

pub const CodexAdapter = struct {
    allocator: Allocator,
    executable: []u8,
    pool: core.ProcessPool,
    approvals: core.ApprovalGate = .{},

    pub fn init(a: Allocator, exe: []const u8) !CodexAdapter {
        return .{
            .allocator = a,
            .executable = try a.dupe(u8, if (exe.len > 0) exe else "codex"),
            .pool = .{ .allocator = a },
        };
    }

    pub fn deinit(self: *CodexAdapter) void {
        self.pool.deinit();
        self.approvals.deinit(self.allocator);
        self.allocator.free(self.executable);
    }

    /// Append a Codex `input` JSON array containing text + `localImage` items for image attachments
    /// and path annotations for non-image files (matching Go `buildCodexTurnInputs`).
    pub fn appendTurnInputArray(
        a: Allocator,
        rb: *shared.json_raw.RawBuilder,
        prompt: []const u8,
        attachments: []const core.OwnedAttachment,
    ) !void {
        var non_images: std.ArrayList(core.OwnedAttachment) = .empty;
        defer non_images.deinit(a);
        var image_paths: std.ArrayList([]const u8) = .empty;
        defer image_paths.deinit(a);

        for (attachments) |att| {
            const p = std.mem.trim(u8, att.path, " \t\r\n");
            if (p.len == 0) continue;
            if (core.imageMimeFor(att.mime_type, p, att.name).len > 0) {
                try image_paths.append(a, p);
            } else {
                try non_images.append(a, att);
            }
        }

        const with_files = try core.appendAttachmentPathsAlloc(a, prompt, non_images.items);
        defer a.free(with_files);
        const body = if (std.mem.trim(u8, with_files, " \t\r\n").len == 0 and image_paths.items.len > 0)
            "Please inspect the attached image(s)."
        else
            with_files;

        try rb.beginArray(a);
        var first = true;
        if (std.mem.trim(u8, body, " \t\r\n").len > 0) {
            if (!first) try rb.appendByte(a, ',') else first = false;
            try rb.appendRaw(a, "{\"type\":\"text\",\"text\":");
            try rb.appendQuoted(a, body);
            try rb.appendByte(a, '}');
        }
        for (image_paths.items) |img_path| {
            if (!first) try rb.appendByte(a, ',') else first = false;
            try rb.appendRaw(a, "{\"type\":\"localImage\",\"path\":");
            try rb.appendQuoted(a, img_path);
            try rb.appendByte(a, '}');
        }
        try rb.endArray(a);
    }

    /// Encode a Codex native `turn/start` JSON-RPC 2.0 request.
    pub fn buildTurnStartRequestAlloc(self: *const CodexAdapter, id: i64, thread_session: []const u8, req: core.TurnRequest) ![]u8 {
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(self.allocator);
        var f = true;
        try rb.beginObject(self.allocator);
        try rb.fieldString(self.allocator, &f, "jsonrpc", "2.0");
        try rb.fieldInt(self.allocator, &f, "id", id);
        try rb.fieldString(self.allocator, &f, "method", "turn/start");
        try rb.fieldKey(self.allocator, &f, "params");
        var pf = true;
        try rb.beginObject(self.allocator);
        try rb.fieldString(self.allocator, &pf, "threadId", thread_session);
        if (req.model.len > 0) try rb.fieldString(self.allocator, &pf, "model", req.model);
        if (req.effort.len > 0) try rb.fieldString(self.allocator, &pf, "effort", req.effort);
        try rb.fieldKey(self.allocator, &pf, "input");
        try appendTurnInputArray(self.allocator, &rb, req.prompt, &.{});
        try rb.endObject(self.allocator);
        try rb.endObject(self.allocator);
        return rb.buf.toOwnedSlice(self.allocator);
    }

    /// Parse a single Codex `app-server` JSON-RPC notification line and emit full-fidelity TurnEvents.
    pub fn handleNotificationLine(self: *const CodexAdapter, line: []const u8, sink: core.TurnSink, tracker: *TurnUsage) !void {
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, line, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return;
        try self.handleNotification(tracker.notification(parsed.value.object) orelse return, sink, tracker);
    }

    pub fn handleNotification(self: *const CodexAdapter, note: Notification, sink: core.TurnSink, tracker: *TurnUsage) !void {
        const a = self.allocator;
        const method = note.method;
        const params = note.params;

        if (std.mem.eql(u8, method, "turn/started")) {
            tracker.started(note.turn_id);
        } else if (std.mem.eql(u8, method, "item/agentMessage/delta")) {
            const delta = getStr(params, "delta");
            const raw_iid = getItemId(params);
            const iid = if (raw_iid.len > 0) raw_iid else tracker.activeAgentMsgId();
            const same_item = std.mem.eql(u8, tracker.activeAgentMsgId(), iid);
            const phase = agentPhase(params) orelse if (same_item) tracker.active_agent_phase else null;
            if (phase != null and iid.len > 0) {
                if (!same_item) tracker.setActiveAgentMsgId(iid);
                tracker.active_agent_phase = phase;
            }
            if (delta.len > 0) sink.emit(.{ .kind = .text_delta, .id = iid, .text = delta, .phase = phase });
        } else if (std.mem.eql(u8, method, "item/reasoning/summaryTextDelta") or std.mem.eql(u8, method, "item/reasoning/textDelta")) {
            const delta = getStr(params, "delta");
            const raw_iid = getItemId(params);
            const iid = if (raw_iid.len > 0) raw_iid else tracker.activeReasoningId();
            if (delta.len > 0) sink.emit(.{ .kind = .reasoning_delta, .id = iid, .text = delta });
        } else if (std.mem.eql(u8, method, "item/reasoning/summaryPartAdded")) {
            const idx = getInt(params, "summaryIndex");
            const raw_iid = getItemId(params);
            const iid = if (raw_iid.len > 0) raw_iid else tracker.activeReasoningId();
            if (iid.len > 0 and idx > 0) {
                sink.emit(.{ .kind = .reasoning_delta, .id = iid, .text = "\n\n" });
            }
        } else if (std.mem.eql(u8, method, "item/plan/delta")) {
            const delta = getStr(params, "delta");
            const iid = getItemId(params);
            if (iid.len > 0 and delta.len > 0) {
                sink.emit(.{ .kind = .plan_update, .id = iid, .title = "Plan", .text = delta, .status = "inProgress", .replace = false });
            }
        } else if (std.mem.eql(u8, method, "turn/plan/updated")) {
            if (params) |pm| {
                const raw = std.json.Stringify.valueAlloc(a, std.json.Value{ .object = pm }, .{}) catch return;
                defer a.free(raw);
                sink.emit(.{ .kind = .plan_update, .id = "turn-plan", .title = "Plan", .text = raw, .status = "inProgress", .replace = true });
            }
        } else if (std.mem.eql(u8, method, "item/commandExecution/outputDelta") or std.mem.eql(u8, method, "item/fileChange/outputDelta")) {
            const delta = getStr(params, "delta");
            const iid = getItemId(params);
            if (iid.len > 0 and delta.len > 0) {
                sink.emit(.{ .kind = .tool_update, .id = iid, .text = delta, .status = "inProgress", .replace = false });
            }
        } else if (std.mem.eql(u8, method, "item/commandExecution/terminalInteraction")) {
            const iid = getItemId(params);
            const stdin_txt = std.mem.trim(u8, getStr(params, "stdin"), " \t\r\n");
            if (iid.len > 0 and stdin_txt.len > 0) {
                const msg = std.fmt.allocPrint(a, "\n> {s}\n", .{stdin_txt}) catch return;
                defer a.free(msg);
                sink.emit(.{ .kind = .tool_update, .id = iid, .text = msg, .status = "inProgress", .replace = false });
            }
        } else if (std.mem.eql(u8, method, "item/mcpToolCall/progress")) {
            const iid = getItemId(params);
            const msg_txt = std.mem.trim(u8, getStr(params, "message"), " \t\r\n");
            if (iid.len > 0 and msg_txt.len > 0) {
                const msg = std.fmt.allocPrint(a, "\n{s}", .{msg_txt}) catch return;
                defer a.free(msg);
                sink.emit(.{ .kind = .tool_update, .id = iid, .text = msg, .status = "inProgress", .replace = false });
            }
        } else if (std.mem.eql(u8, method, "item/fileChange/patchUpdated")) {
            const iid = getItemId(params);
            if (iid.len > 0) {
                const formatted = formatFileChangesAlloc(a, if (params) |pm| pm.get("changes") else null) catch return;
                defer a.free(formatted);
                if (formatted.len > 0) {
                    sink.emit(.{ .kind = .tool_update, .id = iid, .title = "File changes", .text = formatted, .status = "inProgress", .replace = true });
                }
            }
        } else if (std.mem.eql(u8, method, "item/started") or std.mem.eql(u8, method, "item/completed")) {
            const done = std.mem.eql(u8, method, "item/completed");
            const item = getObj(params, "item") orelse return;
            const iid = getStr(item, "id");
            const kind = getStr(item, "type");
            if (iid.len == 0) return;

            if (std.mem.eql(u8, kind, "contextCompaction")) {
                // The two notifications share an item ID. Update one timeline
                // event without counting compaction as a tool or a message.
                sink.emit(.{
                    .kind = .event,
                    .id = iid,
                    .title = "compaction",
                    .status = if (done) "completed" else "inProgress",
                });
                return;
            }
            if (std.mem.eql(u8, kind, "agentMessage")) {
                const async_payload = buildAsyncAgentQuestionsAlloc(a, iid, item) catch null;
                defer if (async_payload) |p| a.free(p);
                const same_item = std.mem.eql(u8, tracker.activeAgentMsgId(), iid);
                // A question card can omit delivery. Its accompanying text is
                // still an update, even if the user answers after this turn.
                const phase: ?shared.protocol.AssistantPhase = if (async_payload != null)
                    .commentary
                else
                    agentPhase(item) orelse if (done and same_item) tracker.active_agent_phase else null;
                if (!done) {
                    tracker.setActiveAgentMsgId(iid);
                    tracker.active_agent_phase = phase;
                } else if (same_item) {
                    tracker.setActiveAgentMsgId("");
                    tracker.active_agent_phase = null;
                }
                const msg_text = getStr(item, "text");
                if (async_payload) |payload| {
                    if (done and std.mem.trim(u8, msg_text, " \t\r\n").len > 0) {
                        sink.emit(.{ .kind = .text_end, .id = iid, .text = msg_text, .status = "completed", .phase = phase });
                    }
                    var ev_id_buf: [128]u8 = undefined;
                    const ev_id = std.fmt.bufPrint(&ev_id_buf, "async-ask-{s}", .{iid}) catch "async-ask";
                    sink.emit(.{
                        .kind = .event,
                        .id = ev_id,
                        .title = "async_user_input",
                        .text = payload,
                        .status = if (done) "completed" else "inProgress",
                        .replace = true,
                    });
                    return;
                }
                if (done) {
                    sink.emit(.{ .kind = .text_end, .id = iid, .text = msg_text, .status = "completed", .phase = phase });
                }
                return;
            }
            if (std.mem.eql(u8, kind, "reasoning")) {
                if (!done) {
                    tracker.setActiveReasoningId(iid);
                } else {
                    if (std.mem.eql(u8, tracker.activeReasoningId(), iid)) {
                        tracker.setActiveReasoningId("");
                    }
                    const summary = extractReasoningTextAlloc(a, item) catch &.{};
                    defer if (summary.len > 0) a.free(summary);
                    sink.emit(.{ .kind = .reasoning_end, .id = iid, .text = summary, .status = "completed" });
                }
                return;
            }
            if (std.mem.eql(u8, kind, "plan")) {
                const txt = getStr(item, "text");
                sink.emit(.{
                    .kind = .plan_update,
                    .id = iid,
                    .title = "Plan",
                    .text = txt,
                    .status = if (done) "completed" else "inProgress",
                    .replace = txt.len > 0,
                });
                return;
            }

            const raw_status = getStr(item, "status");
            const ev_kind: core.TurnEventKind = if (done) .tool_end else .tool_start;
            const status: []const u8 = if (raw_status.len > 0)
                raw_status
            else if (done)
                "completed"
            else
                "inProgress";

            if (std.mem.eql(u8, kind, "commandExecution")) {
                const cmd = std.mem.trim(u8, getStr(item, "command"), " \t\r\n");
                const title_buf = if (cmd.len > 0)
                    std.fmt.allocPrint(a, "Shell · {s}", .{cmd}) catch null
                else
                    null;
                defer if (title_buf) |tb| a.free(tb);
                const title: []const u8 = title_buf orelse "Shell";
                const out = getStr(item, "aggregatedOutput");
                const exit_code = getOptI32(item, "exitCode");
                sink.emit(.{
                    .kind = ev_kind,
                    .id = iid,
                    .title = title,
                    .text = out,
                    .status = status,
                    .replace = out.len > 0,
                    .exit_code = exit_code,
                });
            } else if (std.mem.eql(u8, kind, "fileChange")) {
                const diff_txt = formatFileChangesAlloc(a, item.get("changes")) catch &.{};
                defer if (diff_txt.len > 0) a.free(diff_txt);
                sink.emit(.{
                    .kind = ev_kind,
                    .id = iid,
                    .title = "File changes",
                    .text = diff_txt,
                    .status = status,
                    .replace = diff_txt.len > 0,
                });
            } else if (std.mem.eql(u8, kind, "mcpToolCall")) {
                const srv = getStr(item, "server");
                const tool = getStr(item, "tool");
                const title_buf = if (srv.len > 0 and tool.len > 0)
                    std.fmt.allocPrint(a, "{s} / {s}", .{ srv, tool }) catch null
                else
                    null;
                defer if (title_buf) |tb| a.free(tb);
                const title: []const u8 = title_buf orelse (if (tool.len > 0) tool else if (srv.len > 0) srv else "MCP");
                const body = joinRawJsonPartsAlloc(a, &.{ item.get("arguments"), item.get("result"), item.get("error") }) catch &.{};
                defer if (body.len > 0) a.free(body);
                sink.emit(.{
                    .kind = ev_kind,
                    .id = iid,
                    .title = title,
                    .text = body,
                    .status = status,
                    .replace = body.len > 0,
                });
            } else if (std.mem.eql(u8, kind, "webSearch")) {
                const q = getStr(item, "query");
                const body = if (q.len > 0)
                    a.dupe(u8, q) catch &.{}
                else
                    joinRawJsonPartsAlloc(a, &.{ item.get("action"), item.get("results") }) catch &.{};
                defer if (body.len > 0) a.free(body);
                sink.emit(.{
                    .kind = ev_kind,
                    .id = iid,
                    .title = "Web search",
                    .text = body,
                    .status = status,
                    .replace = body.len > 0,
                });
            } else if (std.mem.eql(u8, kind, "dynamicToolCall") or
                std.mem.eql(u8, kind, "functionCallOutput") or
                std.mem.eql(u8, kind, "imageView") or
                std.mem.eql(u8, kind, "imageGeneration") or
                std.mem.eql(u8, kind, "collabAgentToolCall") or
                std.mem.eql(u8, kind, "subAgentActivity"))
            {
                const tool_name = getStr(item, "tool");
                const name = getStr(item, "name");
                const path_s = getStr(item, "path");
                const title_buf = if (std.mem.eql(u8, kind, "collabAgentToolCall"))
                    std.fmt.allocPrint(a, "collab:{s}", .{if (tool_name.len > 0) tool_name else "spawnAgent"}) catch null
                else if (std.mem.eql(u8, kind, "imageView") and path_s.len > 0)
                    std.fmt.allocPrint(a, "Image · {s}", .{path_s}) catch null
                else
                    null;
                defer if (title_buf) |tb| a.free(tb);
                const title: []const u8 = title_buf orelse (if (tool_name.len > 0) tool_name else if (name.len > 0) name else kind);
                // Collaboration items keep the task, receiver IDs and per-agent
                // states beside the arguments. Wait results use those IDs to
                // finish the original delegation, including after a replay.
                const body = if (std.mem.eql(u8, kind, "collabAgentToolCall") or std.mem.eql(u8, kind, "subAgentActivity"))
                    try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = item }, .{})
                else
                    joinRawJsonPartsAlloc(a, &.{ item.get("arguments"), item.get("output"), item.get("contentItems"), item.get("result"), item.get("error") }) catch &.{};
                defer if (body.len > 0) a.free(body);
                sink.emit(.{
                    .kind = ev_kind,
                    .id = iid,
                    .title = title,
                    .text = if (body.len > 0) body else path_s,
                    .status = status,
                    .replace = body.len > 0 or path_s.len > 0,
                    .background = std.mem.eql(u8, kind, "subAgentActivity"),
                });
            }
        } else if (std.mem.eql(u8, method, "item/commandExecution/requestApproval") or std.mem.eql(u8, method, "item/fileChange/requestApproval")) {
            sink.emit(.{ .kind = .approval_request, .id = getItemId(params), .title = method, .text = getStr(params, "command") });
        } else if (std.mem.eql(u8, method, "thread/tokenUsage/updated")) {
            if (tracker.sample(params)) |ev| sink.emit(ev);
        } else if (std.mem.eql(u8, method, "turn/completed")) {
            const turn = getObj(params, "turn");
            const status = getStr(turn, "status");
            if (std.mem.eql(u8, status, "failed")) {
                const emsg = getStr(getObj(turn, "error"), "message");
                sink.emit(.{ .kind = .failed, .status = status, .text = if (emsg.len > 0) emsg else "Codex reported a failed turn." });
            } else if (std.mem.eql(u8, status, "interrupted")) {
                sink.emit(.{ .kind = .failed, .status = status, .text = "Codex confirmed interruption." });
            } else {
                sink.emit(.{ .kind = .completed, .status = status });
            }
        }
    }
};

/// Build Kephal's `async_user_input` event JSON from a Codex `agentMessage` item carrying
/// `questions` (Codex `send_message_to_user_async` / `request_user_input_async`, matching Go
/// `internal/runtime/codex/events.go` `emitAsyncAgentQuestions`). Returns null when the item
/// has no valid questions.
fn buildAsyncAgentQuestionsAlloc(a: Allocator, iid: []const u8, item: std.json.ObjectMap) !?[]u8 {
    const qv = item.get("questions") orelse return null;
    if (qv != .array or qv.array.items.len == 0) return null;

    var qrb: shared.json_raw.RawBuilder = .{};
    defer qrb.deinit(a);
    try qrb.beginArray(a);
    var count: usize = 0;
    for (qv.array.items) |q| {
        if (q != .object) continue;
        const qo = q.object;
        const raw_title = std.mem.trim(u8, getStr(qo, "title"), " \t\r\n");
        const title = if (raw_title.len > 0) raw_title else std.mem.trim(u8, getStr(qo, "question"), " \t\r\n");
        if (title.len == 0) continue;

        if (count > 0) try qrb.appendByte(a, ',');
        count += 1;
        var qid_buf: [24]u8 = undefined;
        const raw_id = std.mem.trim(u8, getStr(qo, "id"), " \t\r\n");
        const qid = if (raw_id.len > 0) raw_id else (std.fmt.bufPrint(&qid_buf, "q{d}", .{count}) catch "q1");
        const header = std.mem.trim(u8, getStr(qo, "header"), " \t\r\n");

        var qf = true;
        try qrb.beginObject(a);
        try qrb.fieldString(a, &qf, "id", qid);
        if (header.len > 0) try qrb.fieldString(a, &qf, "header", header);
        try qrb.fieldString(a, &qf, "question", title);
        try qrb.fieldBool(a, &qf, "isOther", true);
        if (qo.get("options")) |ov| {
            if (ov == .array and ov.array.items.len > 0) {
                var ob: shared.json_raw.RawBuilder = .{};
                defer ob.deinit(a);
                try ob.beginArray(a);
                var oc: usize = 0;
                for (ov.array.items) |opt| {
                    var lbl: []const u8 = "";
                    var desc: []const u8 = "";
                    if (opt == .string) {
                        lbl = std.mem.trim(u8, opt.string, " \t\r\n");
                    } else if (opt == .object) {
                        lbl = std.mem.trim(u8, getStr(opt.object, "label"), " \t\r\n");
                        if (lbl.len == 0) lbl = std.mem.trim(u8, getStr(opt.object, "title"), " \t\r\n");
                        desc = std.mem.trim(u8, getStr(opt.object, "description"), " \t\r\n");
                    }
                    if (lbl.len == 0) continue;
                    if (oc > 0) try ob.appendByte(a, ',');
                    var of = true;
                    try ob.beginObject(a);
                    try ob.fieldString(a, &of, "label", lbl);
                    if (desc.len > 0) try ob.fieldString(a, &of, "description", desc);
                    try ob.endObject(a);
                    oc += 1;
                }
                try ob.endArray(a);
                if (oc > 0) try qrb.fieldRaw(a, &qf, "options", ob.bytes());
            }
        }
        try qrb.endObject(a);
    }
    try qrb.endArray(a);
    if (count == 0) return null;

    const raw_delivery = std.mem.trim(u8, getStr(item, "delivery"), " \t\r\n");
    const delivery = if (raw_delivery.len > 0) raw_delivery else "async";
    const text_trim = std.mem.trim(u8, getStr(item, "text"), " \t\r\n");

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "itemId", iid);
    try rb.fieldString(a, &f, "delivery", delivery);
    try rb.fieldBool(a, &f, "isBlocking", false);
    if (text_trim.len > 0) try rb.fieldString(a, &f, "text", text_trim);
    try rb.fieldRaw(a, &f, "questions", qrb.bytes());
    try rb.endObject(a);
    return try rb.buf.toOwnedSlice(a);
}

fn formatFileChangesAlloc(a: Allocator, val_opt: ?std.json.Value) ![]u8 {
    const val = val_opt orelse return &.{};
    if (val != .array or val.array.items.len == 0) return &.{};
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (val.array.items) |ch| {
        if (ch != .object) continue;
        const path = getStr(ch.object, "path");
        const diff = getStr(ch.object, "diff");
        if (path.len == 0 and diff.len == 0) continue;
        if (out.items.len > 0) try out.appendSlice(a, "\n\n");
        if (path.len > 0) {
            try out.print(a, "--- a/{s}\n+++ b/{s}\n", .{ path, path });
        }
        if (diff.len > 0) try out.appendSlice(a, diff);
    }
    return out.toOwnedSlice(a);
}

fn extractReasoningTextAlloc(a: Allocator, item: std.json.ObjectMap) ![]u8 {
    if (item.get("summary")) |sv| {
        if (sv == .array and sv.array.items.len > 0) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(a);
            for (sv.array.items) |part| {
                if (part == .string) {
                    const t = std.mem.trim(u8, part.string, " \t\r\n");
                    if (t.len == 0) continue;
                    if (out.items.len > 0) try out.appendSlice(a, "\n\n");
                    try out.appendSlice(a, t);
                }
            }
            if (out.items.len > 0) return out.toOwnedSlice(a);
            out.deinit(a);
        }
    }
    if (item.get("content")) |cv| {
        if (cv == .array and cv.array.items.len > 0) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(a);
            for (cv.array.items) |part| {
                const s: []const u8 = if (part == .string)
                    part.string
                else if (part == .object)
                    getStr(part.object, "text")
                else
                    "";
                const t = std.mem.trim(u8, s, " \t\r\n");
                if (t.len == 0) continue;
                if (out.items.len > 0) try out.appendSlice(a, "\n\n");
                try out.appendSlice(a, t);
            }
            if (out.items.len > 0) return out.toOwnedSlice(a);
            out.deinit(a);
        } else if (cv == .string and cv.string.len > 0) {
            return a.dupe(u8, cv.string);
        }
    }
    const txt = getStr(item, "text");
    if (txt.len > 0) return a.dupe(u8, txt);
    return &.{};
}

fn joinRawJsonPartsAlloc(a: Allocator, parts: []const ?std.json.Value) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (parts) |opt| {
        const v = opt orelse continue;
        if (v == .null) continue;
        const s: []u8 = if (v == .string)
            try a.dupe(u8, std.mem.trim(u8, v.string, " \t\r\n"))
        else
            try std.json.Stringify.valueAlloc(a, v, .{});
        defer a.free(s);
        if (s.len == 0 or std.mem.eql(u8, s, "null") or std.mem.eql(u8, s, "{}") or std.mem.eql(u8, s, "[]")) continue;
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, s);
    }
    return out.toOwnedSlice(a);
}

fn getObj(m: ?std.json.ObjectMap, k: []const u8) ?std.json.ObjectMap {
    const map = m orelse return null;
    const v = map.get(k) orelse return null;
    return if (v == .object) v.object else null;
}
fn getStr(m: ?std.json.ObjectMap, k: []const u8) []const u8 {
    const map = m orelse return "";
    const v = map.get(k) orelse return "";
    return if (v == .string) v.string else "";
}
fn getItemId(m: ?std.json.ObjectMap) []const u8 {
    const camel = getStr(m, "itemId");
    if (camel.len > 0) return camel;
    const snake = getStr(m, "item_id");
    if (snake.len > 0) return snake;
    return getStr(getObj(m, "item"), "id");
}
fn getInt(m: ?std.json.ObjectMap, k: []const u8) i64 {
    const map = m orelse return 0;
    const v = map.get(k) orelse return 0;
    return if (v == .integer) v.integer else 0;
}
fn getOptI32(m: ?std.json.ObjectMap, k: []const u8) ?i32 {
    const map = m orelse return null;
    const v = map.get(k) orelse return null;
    return if (v == .integer) @intCast(std.math.clamp(v.integer, std.math.minInt(i32), std.math.maxInt(i32))) else null;
}

test "Codex app-server splits cached reads and writes once across consecutive tool steps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tracker: TurnUsage = .{};
    const first = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"tokenUsage":{"total":{"totalTokens":1032,"inputTokens":1000,"cachedInputTokens":700,"cacheWriteInputTokens":0,"outputTokens":32,"reasoningOutputTokens":11}}}
    , .{});
    try std.testing.expectEqual(300, tracker.sample(first.object).?.input_tokens);
    const second = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"tokenUsage":{"total":{"totalTokens":2136,"inputTokens":2100,"cachedInputTokens":1650,"cacheWriteInputTokens":10,"outputTokens":36,"reasoningOutputTokens":11},"last":{"totalTokens":1104,"inputTokens":1100,"cachedInputTokens":950,"cacheWriteInputTokens":10,"outputTokens":4}}}
    , .{});
    const result = tracker.sample(second.object).?;
    try std.testing.expectEqual(440, result.input_tokens);
    try std.testing.expectEqual(1650, result.cache_read_tokens);
    try std.testing.expectEqual(10, result.cache_write_tokens);
    try std.testing.expectEqual(36, result.output_tokens);
    try std.testing.expectEqual(2136, result.total_tokens);
    try std.testing.expectEqual(1104, result.context_tokens);
    try std.testing.expect(tracker.sample(second.object) == null);
    const legacy = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"inputTokens":100,"cachedInputTokens":60,"cacheCreationInputTokens":15}
    , .{});
    try std.testing.expectEqual(Tokens{ .input = 40, .read = 60, .write = 15, .total = 115 }, Tokens.parse(legacy.object));
}

test "Codex native JSON-RPC protocol parses text, reasoning, tool details, usage, and turn completion" {
    const a = std.testing.allocator;
    var adapter = try CodexAdapter.init(a, "codex");
    defer adapter.deinit();

    const req = try adapter.buildTurnStartRequestAlloc(7, "thr-9", .{
        .thread_id = "t1",
        .run_id = "r1",
        .prompt = "fix bug",
        .cwd = "/repo",
        .model = "gpt-5.4",
        .effort = "high",
    });
    defer a.free(req);
    try std.testing.expect(std.mem.indexOf(u8, req, "\"method\":\"turn/start\"") != null);

    const Rec = struct {
        texts: usize = 0,
        text_ends: usize = 0,
        reasons: usize = 0,
        tools: usize = 0,
        shell_title_ok: bool = false,
        shell_out_ok: bool = false,
        exit_ok: bool = false,
        done: bool = false,
        tokens: i64 = 0,
    };
    var rec: Rec = .{};
    const sink: core.TurnSink = .{
        .ctx = &rec,
        .emit_fn = struct {
            fn f(ctx: *anyopaque, ev: core.TurnEvent) void {
                const r: *Rec = @ptrCast(@alignCast(ctx));
                switch (ev.kind) {
                    .text_delta => r.texts += 1,
                    .text_end => r.text_ends += 1,
                    .reasoning_delta => r.reasons += 1,
                    .tool_start => {
                        r.tools += 1;
                        if (std.mem.eql(u8, ev.title, "Shell · ls -la")) r.shell_title_ok = true;
                    },
                    .tool_end => {
                        r.tools += 1;
                        if (std.mem.indexOf(u8, ev.text, "README.md") != null) r.shell_out_ok = true;
                        if (ev.exit_code != null and ev.exit_code.? == 0) r.exit_ok = true;
                    },
                    .usage => r.tokens = ev.input_tokens + ev.cache_read_tokens + ev.output_tokens,
                    .completed => r.done = true,
                    else => {},
                }
            }
        }.f,
    };

    var tracker: TurnUsage = .{};
    try adapter.handleNotificationLine("{\"method\":\"item/reasoning/summaryTextDelta\",\"params\":{\"itemId\":\"1\",\"delta\":\"think\"}}", sink, &tracker);
    try adapter.handleNotificationLine("{\"method\":\"item/agentMessage/delta\",\"params\":{\"itemId\":\"2\",\"delta\":\"hello\"}}", sink, &tracker);
    try adapter.handleNotificationLine("{\"method\":\"item/completed\",\"params\":{\"item\":{\"id\":\"2\",\"type\":\"agentMessage\",\"text\":\"hello\"}}}", sink, &tracker);
    try adapter.handleNotificationLine("{\"method\":\"item/started\",\"params\":{\"item\":{\"id\":\"3\",\"type\":\"commandExecution\",\"command\":\"ls -la\"}}}", sink, &tracker);
    try adapter.handleNotificationLine("{\"method\":\"item/completed\",\"params\":{\"item\":{\"id\":\"3\",\"type\":\"commandExecution\",\"command\":\"ls -la\",\"aggregatedOutput\":\"README.md\\n\",\"exitCode\":0,\"status\":\"completed\"}}}", sink, &tracker);
    try adapter.handleNotificationLine("{\"method\":\"thread/tokenUsage/updated\",\"params\":{\"tokenUsage\":{\"last\":{\"inputTokens\":100,\"cachedInputTokens\":20,\"outputTokens\":50}}}}", sink, &tracker);
    try adapter.handleNotificationLine("{\"method\":\"turn/completed\",\"params\":{\"turn\":{\"status\":\"completed\"}}}", sink, &tracker);

    try std.testing.expectEqual(@as(usize, 1), rec.texts);
    try std.testing.expectEqual(@as(usize, 1), rec.text_ends);
    try std.testing.expectEqual(@as(usize, 1), rec.reasons);
    try std.testing.expectEqual(@as(usize, 2), rec.tools);
    try std.testing.expect(rec.shell_title_ok and rec.shell_out_ok and rec.exit_ok);
    try std.testing.expectEqual(@as(i64, 150), rec.tokens);
    try std.testing.expect(rec.done);
}

test "Codex ignores child and stale notifications but keeps parent activity until its own completion" {
    var adapter = try CodexAdapter.init(std.testing.allocator, "codex");
    defer adapter.deinit();
    var tracker = TurnUsage{ .thread_id = "parent", .resumed = true };
    const Recorder = struct {
        events: usize = 0,
        last: core.TurnEventKind = .completed,
        fn emit(ctx: *anyopaque, ev: core.TurnEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.events += 1;
            self.last = ev.kind;
        }
    };
    var rec = Recorder{};
    const sink = core.TurnSink{ .ctx = &rec, .emit_fn = Recorder.emit };
    const previous =
        \\{"method":"turn/completed","params":{"threadId":"parent","turn":{"id":"old","status":"completed"}}}
    ;
    try adapter.handleNotificationLine(previous, sink, &tracker);
    try adapter.handleNotificationLine(
        \\{"method":"turn/started","params":{"threadId":"parent","turn":{"id":"main"}}}
    , sink, &tracker);
    try adapter.handleNotificationLine(previous, sink, &tracker);
    const noise =
        \\{"method":"turn/started","params":{"threadId":"child","turn":{"id":"other"}}}
        \\{"method":"turn/started","params":{"threadId":"parent","turn":{"id":"old"}}}
        \\{"method":"item/agentMessage/delta","params":{"threadId":"child","turnId":"main","delta":"foreign"}}
        \\{"method":"item/reasoning/textDelta","params":{"threadId":"parent","turnId":"old","delta":"stale"}}
        \\{"method":"item/completed","params":{"threadId":"child","item":{"type":"agentMessage","id":"m","text":"child result"}}}
        \\{"method":"turn/completed","params":{"threadId":"child","turn":{"id":"other","status":"completed"}}}
        \\{"method":"turn/completed","params":{"threadId":"child","turn":{"status":"failed"}}}
        \\{"method":"turn/completed","params":{"threadId":"parent","turn":{"id":"old","status":"interrupted"}}}
    ;
    var lines = std.mem.tokenizeScalar(u8, noise, '\n');
    while (lines.next()) |line| try adapter.handleNotificationLine(line, sink, &tracker);
    try std.testing.expectEqual(0, rec.events);
    try adapter.handleNotificationLine(
        \\{"method":"item/completed","params":{"threadId":"parent","turnId":"main","item":{"type":"subAgentActivity","kind":"completed","agentThreadId":"child","agentPath":"/root/ui","id":"report"}}}
    , sink, &tracker);
    try std.testing.expectEqual(.tool_end, rec.last);
    try adapter.handleNotificationLine(
        \\{"method":"item/agentMessage/delta","params":{"threadId":"parent","turnId":"main","delta":"still running"}}
    , sink, &tracker);
    try std.testing.expectEqual(.text_delta, rec.last);
    try adapter.handleNotificationLine(
        \\{"method":"turn/completed","params":{"threadId":"parent","turn":{"id":"main","status":"completed"}}}
    , sink, &tracker);
    try std.testing.expectEqual(.completed, rec.last);
    try std.testing.expectEqual(3, rec.events);
}

test "Codex context compaction updates a single event on the owning turn" {
    var adapter = try CodexAdapter.init(std.testing.allocator, "codex");
    defer adapter.deinit();
    var tracker = TurnUsage{ .thread_id = "parent", .resumed = true };
    tracker.started("turn");
    const Recorder = struct {
        count: usize = 0,
        valid: bool = true,
        fn emit(ctx: *anyopaque, ev: core.TurnEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.valid = self.valid and ev.kind == .event and std.mem.eql(u8, ev.id, "ctx-1") and
                std.mem.eql(u8, ev.title, "compaction") and
                std.mem.eql(u8, ev.status, if (self.count == 0) "inProgress" else "completed");
            self.count += 1;
        }
    };
    var rec = Recorder{};
    const sink = core.TurnSink{ .ctx = &rec, .emit_fn = Recorder.emit };
    const events =
        \\{"method":"item/started","params":{"threadId":"parent","turnId":"turn","item":{"type":"contextCompaction","id":"ctx-1"}}}
        \\{"method":"item/completed","params":{"threadId":"child","turnId":"turn","item":{"type":"contextCompaction","id":"ctx-1"}}}
        \\{"method":"item/completed","params":{"threadId":"parent","turnId":"older","item":{"type":"contextCompaction","id":"ctx-1"}}}
        \\{"method":"item/completed","params":{"threadId":"parent","turnId":"turn","item":{"type":"contextCompaction","id":"ctx-1"}}}
    ;
    var lines = std.mem.tokenizeScalar(u8, events, '\n');
    while (lines.next()) |line| try adapter.handleNotificationLine(line, sink, &tracker);
    try std.testing.expectEqual(2, rec.count);
    try std.testing.expect(rec.valid);
}

test "Codex collaboration keeps the receiver, prompt and wait result across tool boundaries" {
    var adapter = try CodexAdapter.init(std.testing.allocator, "codex");
    defer adapter.deinit();
    var tracker: TurnUsage = .{};
    const Recorder = struct {
        spawn: bool = false,
        wait: bool = false,

        fn emit(ctx: *anyopaque, ev: core.TurnEvent) void {
            const r: *@This() = @ptrCast(@alignCast(ctx));
            if (ev.kind != .tool_end or !ev.replace) return;
            const parsed = std.json.parseFromSlice(std.json.Value, std.testing.allocator, ev.text, .{}) catch return;
            defer parsed.deinit();
            const item = parsed.value.object;
            if (std.mem.eql(u8, ev.title, "collab:spawnAgent")) {
                const ids = item.get("receiverThreadIds") orelse return;
                r.spawn = std.mem.eql(u8, getStr(item, "prompt"), "Review docs") and std.mem.eql(u8, ids.array.items[0].string, "child");
            } else if (std.mem.eql(u8, ev.title, "collab:wait")) {
                const state = getObj(getObj(item, "agentsStates"), "child");
                r.wait = std.mem.eql(u8, getStr(state, "message"), "OK");
            }
        }
    };
    var rec: Recorder = .{};
    const sink = core.TurnSink{ .ctx = &rec, .emit_fn = Recorder.emit };
    try adapter.handleNotificationLine(
        \\{"method":"item/completed","params":{"item":{"id":"s","type":"collabAgentToolCall","tool":"spawnAgent","receiverThreadIds":["child"],"prompt":"Review docs","status":"completed"}}}
    , sink, &tracker);
    try adapter.handleNotificationLine(
        \\{"method":"item/completed","params":{"item":{"id":"w","type":"collabAgentToolCall","tool":"wait","agentsStates":{"child":{"status":"completed","message":"OK"}}}}}
    , sink, &tracker);
    try std.testing.expect(rec.spawn and rec.wait);
}

test "Codex resume replay, duplicates and other turns do not inflate this turn's output" {
    var adapter = try CodexAdapter.init(std.testing.allocator, "codex");
    defer adapter.deinit();
    const Recorder = struct {
        n: usize = 0,
        usage: core.TurnEvent = .{ .kind = .usage },

        fn record(ctx: *anyopaque, ev: core.TurnEvent) void {
            const r: *@This() = @ptrCast(@alignCast(ctx));
            if (ev.kind != .usage) return;
            r.usage = ev;
            r.n += 1;
        }
    };
    var r: Recorder = .{};
    const sink = core.TurnSink{ .ctx = &r, .emit_fn = Recorder.record };
    var tracker: TurnUsage = .{ .resumed = true, .thread_id = "t" };
    const old =
        \\{"method":"thread/tokenUsage/updated","params":{"threadId":"t","turnId":"old","tokenUsage":{"total":{"inputTokens":57761597,"cachedInputTokens":57017472,"outputTokens":149352},"last":{"outputTokens":93}}}}
    ;
    try adapter.handleNotificationLine(old, sink, &tracker);
    try adapter.handleNotificationLine(
        \\{"method":"turn/started","params":{"threadId":"t","turn":{"id":"new"}}}
    , sink, &tracker);
    try adapter.handleNotificationLine(old, sink, &tracker);
    try adapter.handleNotificationLine(
        \\{"method":"thread/tokenUsage/updated","params":{"threadId":"another","turnId":"new","tokenUsage":{"total":{"outputTokens":999999},"last":{"outputTokens":10}}}}
    , sink, &tracker);
    try std.testing.expectEqual(0, r.n);
    const next =
        \\{"method":"thread/tokenUsage/updated","params":{"threadId":"t","turnId":"new","tokenUsage":{"total":{"inputTokens":57762597,"cachedInputTokens":57018272,"outputTokens":150758},"last":{"inputTokens":500,"outputTokens":700},"modelContextWindow":272000}}}
    ;
    try adapter.handleNotificationLine(next, sink, &tracker);
    try adapter.handleNotificationLine(next, sink, &tracker);
    try std.testing.expectEqual(1, r.n);
    try std.testing.expectEqual(1406, r.usage.output_tokens);
    try std.testing.expectEqual(200, r.usage.input_tokens);
    try std.testing.expectEqual(800, r.usage.cache_read_tokens);
    try std.testing.expectEqual(2406, r.usage.total_tokens);
    try std.testing.expectEqual(1200, r.usage.context_tokens);
    try std.testing.expectEqual(272000, r.usage.context_window);
    try adapter.handleNotificationLine(
        \\{"method":"thread/tokenUsage/updated","params":{"turnId":"new","tokenUsage":{"total":{"inputTokens":57762697,"cachedInputTokens":57018272,"outputTokens":150800},"last":{"inputTokens":100,"outputTokens":42}}}}
    , sink, &tracker);
    try std.testing.expectEqual(1448, r.usage.output_tokens);
    try std.testing.expectEqual(142, r.usage.context_tokens);
}

test "Codex without a resume baseline counts only last, survives resets and handles partial reports" {
    const Fixture = struct {
        fn sample(t: *TurnUsage, raw: []const u8) !?core.TurnEvent {
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, raw, .{});
            defer parsed.deinit();
            return t.sample(parsed.value.object);
        }
    };
    var tracker = TurnUsage{ .resumed = true };
    tracker.started("new");
    const first = (try Fixture.sample(&tracker,
        \\{"tokenUsage":{"total":{"outputTokens":149352},"last":{"inputTokens":200,"cachedInputTokens":130,"outputTokens":25}}}
    )).?;
    try std.testing.expectEqual(25, first.output_tokens);
    try std.testing.expectEqual(70, first.input_tokens);
    const reset = (try Fixture.sample(&tracker,
        \\{"tokenUsage":{"total":{"outputTokens":4},"last":{"outputTokens":4,"reasoningOutputTokens":2}}}
    )).?;
    try std.testing.expectEqual(29, reset.output_tokens);
    const partial = (try Fixture.sample(&tracker,
        \\{"tokenUsage":{"last":{"outputTokens":3}}}
    )).?;
    try std.testing.expectEqual(32, partial.output_tokens);
    const resumed = (try Fixture.sample(&tracker,
        \\{"tokenUsage":{"total":{"outputTokens":13},"last":{"outputTokens":6}}}
    )).?;
    try std.testing.expectEqual(38, resumed.output_tokens);
    var no_last = TurnUsage{ .resumed = true };
    no_last.started("new");
    const total_only =
        \\{"tokenUsage":{"total":{"outputTokens":134754}}}
    ;
    try std.testing.expect(try Fixture.sample(&no_last, total_only) == null);
    try std.testing.expectEqual(10, (try Fixture.sample(&no_last,
        \\{"tokenUsage":{"total":{"outputTokens":134764}}}
    )).?.output_tokens);
    var fresh: TurnUsage = .{};
    try std.testing.expectEqual(134754, (try Fixture.sample(&fresh, total_only)).?.output_tokens);
}

test "Codex agentMessage with async delivery and questions emits async_user_input event" {
    const a = std.testing.allocator;
    var adapter = try CodexAdapter.init(a, "codex");
    defer adapter.deinit();
    var tracker: TurnUsage = .{};
    const Recorder = struct {
        a: Allocator,
        text_ends: usize = 0,
        last_phase: ?shared.protocol.AssistantPhase = null,
        event_count: usize = 0,
        last_id: []u8 = &.{},
        last_title: []u8 = &.{},
        last_status: []u8 = &.{},
        last_text: []u8 = &.{},
        last_replace: bool = false,

        fn deinit(self: *@This()) void {
            if (self.last_id.len > 0) self.a.free(self.last_id);
            if (self.last_title.len > 0) self.a.free(self.last_title);
            if (self.last_status.len > 0) self.a.free(self.last_status);
            if (self.last_text.len > 0) self.a.free(self.last_text);
        }

        fn emit(ctx: *anyopaque, ev: core.TurnEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (ev.kind == .text_end) {
                self.text_ends += 1;
                self.last_phase = ev.phase;
            } else if (ev.kind == .event) {
                self.event_count += 1;
                if (self.last_id.len > 0) self.a.free(self.last_id);
                if (self.last_title.len > 0) self.a.free(self.last_title);
                if (self.last_status.len > 0) self.a.free(self.last_status);
                if (self.last_text.len > 0) self.a.free(self.last_text);
                self.last_id = self.a.dupe(u8, ev.id) catch &.{};
                self.last_title = self.a.dupe(u8, ev.title) catch &.{};
                self.last_status = self.a.dupe(u8, ev.status) catch &.{};
                self.last_text = self.a.dupe(u8, ev.text) catch &.{};
                self.last_replace = ev.replace;
            }
        }
    };
    var rec: Recorder = .{ .a = a };
    defer rec.deinit();
    const sink = core.TurnSink{ .ctx = &rec, .emit_fn = Recorder.emit };

    try adapter.handleNotificationLine(
        \\{"method":"item/started","params":{"item":{"id":"m1","type":"agentMessage","delivery":"async","text":"Running tests...","questions":[{"title":"Keep cache?","options":["Yes","No"]}]}}}
    , sink, &tracker);
    try std.testing.expectEqual(@as(usize, 0), rec.text_ends);
    try std.testing.expectEqual(@as(usize, 1), rec.event_count);
    try std.testing.expectEqualStrings("async-ask-m1", rec.last_id);
    try std.testing.expectEqualStrings("async_user_input", rec.last_title);
    try std.testing.expectEqualStrings("inProgress", rec.last_status);
    try std.testing.expect(rec.last_replace);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_text, "\"isBlocking\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_text, "\"delivery\":\"async\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_text, "\"itemId\":\"m1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_text, "\"question\":\"Keep cache?\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_text, "\"isOther\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_text, "\"label\":\"Yes\"") != null);

    // Completed with non-empty text emits both text_end and completed async_user_input event.
    try adapter.handleNotificationLine(
        \\{"method":"item/completed","params":{"item":{"id":"m1","type":"agentMessage","delivery":"async","text":"Running tests...","questions":[{"title":"Keep cache?","options":["Yes","No"]}]}}}
    , sink, &tracker);
    try std.testing.expectEqual(@as(usize, 1), rec.text_ends);
    try std.testing.expectEqual(@as(usize, 2), rec.event_count);
    try std.testing.expectEqualStrings("completed", rec.last_status);

    // Completed with empty text emits only async_user_input event (no blank assistant bubble).
    try adapter.handleNotificationLine(
        \\{"method":"item/completed","params":{"item":{"id":"m2","type":"agentMessage","delivery":"async","text":"   ","questions":[{"title":"Next step?"}]}}}
    , sink, &tracker);
    try std.testing.expectEqual(@as(usize, 1), rec.text_ends);
    try std.testing.expectEqual(@as(usize, 3), rec.event_count);
    try std.testing.expectEqualStrings("async-ask-m2", rec.last_id);
    try adapter.handleNotificationLine(
        \\{"method":"item/completed","params":{"item":{"id":"m3","type":"agentMessage","text":"Checking.","questions":[{"title":"Next step?"}]}}}
    , sink, &tracker);
    try std.testing.expectEqual(@as(usize, 2), rec.text_ends);
    try std.testing.expect(rec.last_phase == .commentary);
}

test "Codex inherits active agentMessage itemId on deltas and marks subAgentActivity background" {
    const a = std.testing.allocator;
    var adapter = try CodexAdapter.init(a, "codex");
    defer adapter.deinit();
    var tracker: TurnUsage = .{ .thread_id = "parent" };

    const Rec = struct {
        delta_ids_ok: bool = true,
        subagent_bg: bool = false,
        fn onEv(ctx: *anyopaque, ev: core.TurnEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (ev.kind == .text_delta) {
                if (!std.mem.eql(u8, ev.id, "msg-42")) self.delta_ids_ok = false;
            }
            if (ev.kind == .tool_end and std.mem.eql(u8, ev.id, "sub-1")) {
                self.subagent_bg = ev.background;
            }
        }
    };
    var rec: Rec = .{};
    const sink: core.TurnSink = .{ .ctx = &rec, .emit_fn = Rec.onEv };

    try adapter.handleNotificationLine(
        \\{"method":"turn/started","params":{"threadId":"parent","turn":{"id":"t1"}}}
    , sink, &tracker);
    try adapter.handleNotificationLine(
        \\{"method":"item/started","params":{"threadId":"parent","turnId":"t1","item":{"id":"msg-42","type":"agentMessage"}}}
    , sink, &tracker);
    try adapter.handleNotificationLine(
        \\{"method":"item/agentMessage/delta","params":{"threadId":"parent","turnId":"t1","delta":"吞吐约为 2.4"}}
    , sink, &tracker);
    try adapter.handleNotificationLine(
        \\{"method":"item/completed","params":{"threadId":"parent","turnId":"t1","item":{"id":"sub-1","type":"subAgentActivity","kind":"completed","agentThreadId":"child"}}}
    , sink, &tracker);
    try adapter.handleNotificationLine(
        \\{"method":"item/agentMessage/delta","params":{"threadId":"parent","turnId":"t1","item_id":"msg-42","delta":" 到 2.7 倍。"}}
    , sink, &tracker);
    try adapter.handleNotificationLine(
        \\{"method":"item/completed","params":{"threadId":"parent","turnId":"t1","item":{"id":"msg-42","type":"agentMessage","text":"吞吐约为 2.4 到 2.7 倍。"}}}
    , sink, &tracker);

    try std.testing.expect(rec.delta_ids_ok);
    try std.testing.expect(rec.subagent_bg);
}

test "Codex keeps each message phase through deltas and completion without affecting the next reply" {
    var adapter = try CodexAdapter.init(std.testing.allocator, "codex");
    defer adapter.deinit();
    var tracker: TurnUsage = .{};
    const Capture = struct {
        phases: [11]?shared.protocol.AssistantPhase = @splat(null),
        count: usize = 0,
        fn receive(ctx: *anyopaque, ev: core.TurnEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (ev.kind != .text_delta and ev.kind != .text_end) return;
            self.phases[self.count] = ev.phase;
            self.count += 1;
        }
    };
    var capture: Capture = .{};
    const sink: core.TurnSink = .{ .ctx = &capture, .emit_fn = Capture.receive };
    const lines =
        \\{"method":"item/started","params":{"item":{"id":"p","type":"agentMessage","phase":"commentary"}}}
        \\{"method":"item/agentMessage/delta","params":{"delta":"Running tests."}}
        \\{"method":"item/completed","params":{"item":{"id":"p","type":"agentMessage","text":"Running tests."}}}
        \\{"method":"item/completed","params":{"item":{"id":"p2","type":"agentMessage","phase":"commentary","text":"Still working."}}}
        \\{"method":"item/agentMessage/delta","params":{"itemId":"p3","phase":"commentary","delta":"Checking."}}
        \\{"method":"item/completed","params":{"item":{"id":"p3","type":"agentMessage","text":"Checking."}}}
        \\{"method":"item/agentMessage/delta","params":{"itemId":"f","delta":"All passed."}}
        \\{"method":"item/completed","params":{"item":{"id":"f","type":"agentMessage","phase":"final_answer","text":"All passed."}}}
        \\{"method":"item/started","params":{"item":{"id":"f2","type":"agentMessage","phase":"final_answer"}}}
        \\{"method":"item/agentMessage/delta","params":{"delta":"Details."}}
        \\{"method":"item/completed","params":{"item":{"id":"f2","type":"agentMessage","text":"Details."}}}
        \\{"method":"item/completed","params":{"item":{"id":"p4","type":"agentMessage","delivery":"async","text":"Checking."}}}
        \\{"method":"item/completed","params":{"item":{"id":"other","type":"agentMessage","phase":"unrecognized","text":"Other."}}}
    ;
    var it = std.mem.tokenizeScalar(u8, lines, '\n');
    while (it.next()) |line| try adapter.handleNotificationLine(line, sink, &tracker);
    try std.testing.expectEqualSlices(?shared.protocol.AssistantPhase, &.{
        .commentary, .commentary,   .commentary,   .commentary,   .commentary,
        null,        .final_answer, .final_answer, .final_answer, .commentary,
        null,
    }, capture.phases[0..capture.count]);
}
