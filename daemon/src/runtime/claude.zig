//! Independent Native Claude Code Protocol Module (`claude --output-format stream-json` + control channel).
//! Preserves 100% of Claude's native stream events, thinking/tool_use blocks, permission modes,
//! and bidirectional `control_request` (`can_use_tool`, `AskUserQuestion`) -> `control_response`.
const std = @import("std");
const ChildSteps = @import("child_steps.zig");
const shared = @import("shared");
const core = @import("core.zig");
const Allocator = std.mem.Allocator;

pub const runtime_id = "claude";

pub const ClaudeAdapter = struct {
    allocator: Allocator,
    executable: []u8,
    pool: core.ProcessPool,
    approvals: core.ApprovalGate = .{},
    last_context_tokens: i64 = 0,
    context_window: i64 = 0,
    turn_usage: UsageBucket = .{},
    cur_msg_usage: UsageBucket = .{},
    cur_msg_id: []u8 = &.{},
    /// Open tool_use content blocks of the current message, by block index.
    blocks: std.AutoHashMapUnmanaged(i64, ToolBlock) = .empty,
    /// Complete tool input JSON by tool_use id, kept until the tool_result arrives.
    tool_inputs: std.StringHashMapUnmanaged([]u8) = .empty,
    /// Subagent step timelines & metadata keyed by parent `tool_use_id`.
    subagents: std.StringHashMapUnmanaged(SubagentState) = .empty,

    const SubagentState = struct {
        agent_id: []u8 = &.{},
        progress: ChildSteps = .{},

        fn deinit(self: *SubagentState, a: Allocator) void {
            a.free(self.agent_id);
            self.progress.deinit(a);
            self.* = .{};
        }
    };

    const UsageBucket = struct {
        input: i64 = 0,
        output: i64 = 0,
        cache_read: i64 = 0,
        cache_write: i64 = 0,
        fn hasData(self: UsageBucket) bool {
            return self.input > 0 or self.output > 0 or self.cache_read > 0 or self.cache_write > 0;
        }
        fn total(self: UsageBucket) i64 {
            return self.input +| self.cache_read +| self.cache_write +| self.output;
        }
        fn add(self: *UsageBucket, other: UsageBucket) void {
            self.input +|= other.input;
            self.output +|= other.output;
            self.cache_read +|= other.cache_read;
            self.cache_write +|= other.cache_write;
        }
        fn plus(self: UsageBucket, other: UsageBucket) UsageBucket {
            var res = self;
            res.add(other);
            return res;
        }
    };

    const ToolBlock = struct {
        id: []u8,
        input: std.ArrayList(u8) = .empty,
        emitted: usize = 0,
    };

    pub fn init(a: Allocator, exe: []const u8) !ClaudeAdapter {
        return .{
            .allocator = a,
            .executable = try a.dupe(u8, if (exe.len > 0) exe else "claude"),
            .pool = .{ .allocator = a },
        };
    }

    pub fn deinit(self: *ClaudeAdapter) void {
        self.resetTurnState();
        self.blocks.deinit(self.allocator);
        self.tool_inputs.deinit(self.allocator);
        self.subagents.deinit(self.allocator);
        self.pool.deinit();
        self.approvals.deinit(self.allocator);
        self.allocator.free(self.executable);
    }

    pub fn resetTurnState(self: *ClaudeAdapter) void {
        self.last_context_tokens = 0;
        self.context_window = 0;
        self.turn_usage = .{};
        self.resetOpenBlocks();
    }

    /// Flush per-message stream/tool state when an in-flight turn is superseded by a
    /// mid-turn steer, preserving cumulative turn usage and discovered context window.
    pub fn resetOpenBlocks(self: *ClaudeAdapter) void {
        if (self.cur_msg_usage.hasData()) {
            self.turn_usage.add(self.cur_msg_usage);
            self.cur_msg_usage = .{};
        }
        if (self.cur_msg_id.len > 0) {
            self.allocator.free(self.cur_msg_id);
            self.cur_msg_id = &.{};
        }
        var bit = self.blocks.valueIterator();
        while (bit.next()) |blk| self.freeBlock(blk);
        self.blocks.clearRetainingCapacity();
        var iit = self.tool_inputs.iterator();
        while (iit.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            self.allocator.free(kv.value_ptr.*);
        }
        self.tool_inputs.clearRetainingCapacity();
        var sit = self.subagents.iterator();
        while (sit.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            kv.value_ptr.deinit(self.allocator);
        }
        self.subagents.clearRetainingCapacity();
    }

    fn freeBlock(self: *ClaudeAdapter, blk: *ToolBlock) void {
        self.allocator.free(blk.id);
        blk.input.deinit(self.allocator);
    }

    /// True when a stream block or a stored input already opened this tool row.
    fn knownTool(self: *ClaudeAdapter, id: []const u8) bool {
        if (self.tool_inputs.contains(id)) return true;
        var it = self.blocks.valueIterator();
        while (it.next()) |blk| if (std.mem.eql(u8, blk.id, id)) return true;
        return false;
    }

    /// Store the complete input JSON of a tool. The tool_result reads it back.
    fn saveToolInput(self: *ClaudeAdapter, id: []const u8, input: []u8) void {
        if (self.tool_inputs.getPtr(id)) |slot| {
            self.allocator.free(slot.*);
            slot.* = input;
            return;
        }
        const k = self.allocator.dupe(u8, id) catch {
            self.allocator.free(input);
            return;
        };
        self.tool_inputs.put(self.allocator, k, input) catch {
            self.allocator.free(k);
            self.allocator.free(input);
        };
    }

    pub fn permissionFlag(mode: core.PermissionMode) []const u8 {
        return switch (mode) {
            .plan => "plan",
            .accept_edits => "acceptEdits",
            .auto => "auto",
            .full_access => "bypassPermissions",
            .supervised => "default",
        };
    }

    pub fn buildControlResponseAlloc(self: *const ClaudeAdapter, request_id: []const u8, allow: bool, message: []const u8) ![]u8 {
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(self.allocator);
        var f = true;
        try rb.beginObject(self.allocator);
        try rb.fieldString(self.allocator, &f, "type", "control_response");
        try rb.fieldKey(self.allocator, &f, "response");
        var rf = true;
        try rb.beginObject(self.allocator);
        try rb.fieldString(self.allocator, &rf, "subtype", "success");
        try rb.fieldString(self.allocator, &rf, "request_id", request_id);
        try rb.fieldKey(self.allocator, &rf, "response");
        var bf = true;
        try rb.beginObject(self.allocator);
        try rb.fieldString(self.allocator, &bf, "behavior", if (allow) "allow" else "deny");
        if (!allow and message.len > 0) try rb.fieldString(self.allocator, &bf, "message", message);
        try rb.endObject(self.allocator);
        try rb.endObject(self.allocator);
        try rb.endObject(self.allocator);
        return rb.buf.toOwnedSlice(self.allocator);
    }

    fn openBlock(self: *ClaudeAdapter, index: i64, id: []const u8) !void {
        const id_dup = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_dup);
        const gop = try self.blocks.getOrPut(self.allocator, index);
        if (gop.found_existing) self.freeBlock(gop.value_ptr);
        gop.value_ptr.* = .{ .id = id_dup };
    }

    /// A complete tool_use block. Without partial messages this is the only place the tool appears.
    fn toolUseBlock(self: *ClaudeAdapter, item: std.json.ObjectMap, sink: core.TurnSink) !void {
        const id = getStr(item, "id");
        if (id.len == 0) return;
        const known = self.knownTool(id);
        const value = item.get("input") orelse .null;
        if (known) {
            // Fill an empty stream placeholder without overwriting streamed JSON or starting a second row.
            const saved = self.tool_inputs.get(id) orelse return;
            if (!std.mem.eql(u8, saved, "{}") or value == .null or (value == .object and value.object.count() == 0)) return;
        }
        const input = if (value != .null) try std.json.Stringify.valueAlloc(self.allocator, value, .{}) else try self.allocator.dupe(u8, "{}");
        sink.emit(.{ .kind = if (known) .tool_update else .tool_start, .id = id, .title = getStr(item, "name"), .text = input, .status = "inProgress", .replace = true });
        self.saveToolInput(id, input);
    }

    fn getOrPutSubagent(self: *ClaudeAdapter, parent_id: []const u8) !*SubagentState {
        if (self.subagents.getPtr(parent_id)) |state| return state;
        const key = try self.allocator.dupe(u8, parent_id);
        errdefer self.allocator.free(key);
        const gop = try self.subagents.getOrPut(self.allocator, key);
        gop.value_ptr.* = .{};
        return gop.value_ptr;
    }

    fn buildAugmentedToolJsonAlloc(
        self: *const ClaudeAdapter,
        base_input: []const u8,
        sub: ?*const SubagentState,
        agent_id_override: []const u8,
        async_launched: bool,
    ) ![]u8 {
        const state = sub orelse &SubagentState{};
        return state.progress.encode(self.allocator, base_input, .{
            .agent_id = if (agent_id_override.len > 0) agent_id_override else state.agent_id,
            .running = async_launched,
        });
    }

    fn recordSubagentMessage(self: *ClaudeAdapter, parent_id: []const u8, kind: []const u8, obj: std.json.ObjectMap, sink: core.TurnSink) !void {
        // Never open an orphan tool row if the parent tool_use was never started on this turn.
        if (!self.knownTool(parent_id)) return;
        const msg = getObj(obj, "message") orelse return;
        const content = msg.get("content") orelse return;
        if (content != .array) return;
        const a = self.allocator;
        const sub = try self.getOrPutSubagent(parent_id);
        var changed = false;

        for (content.array.items) |item| {
            if (item != .object) continue;
            const bt = getStr(item.object, "type");
            if (std.mem.eql(u8, kind, "assistant")) {
                if (std.mem.eql(u8, bt, "thinking")) {
                    changed = try sub.progress.addText(a, .reasoning, getStr(item.object, "thinking"), .message) or changed;
                } else if (std.mem.eql(u8, bt, "text")) {
                    changed = try sub.progress.addText(a, .assistant, getStr(item.object, "text"), .message) or changed;
                } else if (std.mem.eql(u8, bt, "tool_use")) {
                    changed = try sub.progress.beginTool(a, getStr(item.object, "id"), getStr(item.object, "name"), item.object.get("input")) or changed;
                }
            } else if (std.mem.eql(u8, kind, "user") and std.mem.eql(u8, bt, "tool_result")) {
                const out = try toolResultTextAlloc(a, item.object.get("content"));
                defer a.free(out);
                const failed = if (item.object.get("is_error")) |v| (v == .bool and v.bool) else false;
                changed = try sub.progress.finishTool(a, getStr(item.object, "tool_use_id"), out, failed) or changed;
            }
        }
        if (!changed) return;
        const base = self.tool_inputs.get(parent_id) orelse "{}";
        const merged = try self.buildAugmentedToolJsonAlloc(base, sub, "", false);
        defer a.free(merged);
        sink.emit(.{
            .kind = .tool_update,
            .id = parent_id,
            .text = merged,
            .status = "inProgress",
            .replace = true,
            .background = true,
        });
    }

    /// A tool_result block ends the row. The entry text is "<input JSON>\n<output>".
    fn toolResultBlock(self: *ClaudeAdapter, item: std.json.ObjectMap, tool_use_result: ?std.json.ObjectMap, sink: core.TurnSink) !void {
        const id = getStr(item, "tool_use_id");
        if (id.len == 0) return;
        const output = try toolResultTextAlloc(self.allocator, item.get("content"));
        defer self.allocator.free(output);
        const saved = self.tool_inputs.fetchRemove(id);
        defer if (saved) |kv| {
            self.allocator.free(kv.key);
            self.allocator.free(kv.value);
        };
        var sub_kv = self.subagents.fetchRemove(id);
        defer if (sub_kv) |*kv| {
            self.allocator.free(kv.key);
            kv.value.deinit(self.allocator);
        };
        const res_agent_id = if (tool_use_result) |r| blk: {
            const a1 = getStr(r, "agentId");
            if (a1.len > 0) break :blk a1;
            const a2 = getStr(r, "agent_id");
            if (a2.len > 0) break :blk a2;
            break :blk getStr(r, "task_id");
        } else "";
        const res_async = if (tool_use_result) |r| blk: {
            const st = getStr(r, "status");
            const is_a = if (r.get("isAsync")) |v| (v == .bool and v.bool) else false;
            break :blk is_a or std.mem.eql(u8, st, "async_launched");
        } else false;

        const raw_input: []const u8 = if (saved) |kv| kv.value else "";
        const input_owned = if (sub_kv != null or res_agent_id.len > 0 or res_async)
            try self.buildAugmentedToolJsonAlloc(raw_input, if (sub_kv) |*kv| &kv.value else null, res_agent_id, res_async)
        else
            null;
        defer if (input_owned) |io| self.allocator.free(io);
        const input: []const u8 = input_owned orelse raw_input;

        const body = if (input.len > 0 and output.len > 0)
            try std.fmt.allocPrint(self.allocator, "{s}\n{s}", .{ input, output })
        else
            try self.allocator.dupe(u8, if (input.len > 0) input else output);
        defer self.allocator.free(body);
        const is_err = if (item.get("is_error")) |v| (v == .bool and v.bool) else false;
        sink.emit(.{
            .kind = .tool_end,
            .id = id,
            .text = body,
            .status = if (is_err) "failed" else "completed",
            .exit_code = if (is_err) @as(i32, 1) else @as(i32, 0),
            .replace = body.len > 0,
        });
    }

    fn beginMessage(self: *ClaudeAdapter, msg_id: []const u8) void {
        if (msg_id.len > 0 and self.cur_msg_id.len > 0 and std.mem.eql(u8, msg_id, self.cur_msg_id)) return;
        if (self.cur_msg_usage.hasData()) {
            self.turn_usage.add(self.cur_msg_usage);
            self.cur_msg_usage = .{};
        }
        if (self.cur_msg_id.len > 0) {
            self.allocator.free(self.cur_msg_id);
            self.cur_msg_id = &.{};
        }
        if (msg_id.len > 0) self.cur_msg_id = self.allocator.dupe(u8, msg_id) catch &.{};
    }

    fn noteMessageUsage(self: *ClaudeAdapter, msg_id: []const u8, u: std.json.ObjectMap, sink: core.TurnSink) void {
        if (msg_id.len > 0) self.beginMessage(msg_id);
        const inp = getInt(u, "input_tokens");
        const cr = getInt(u, "cache_read_input_tokens");
        const cw = getInt(u, "cache_creation_input_tokens");
        const out_t = getInt(u, "output_tokens");
        self.cur_msg_usage.input = @max(self.cur_msg_usage.input, inp);
        self.cur_msg_usage.cache_read = @max(self.cur_msg_usage.cache_read, cr);
        self.cur_msg_usage.cache_write = @max(self.cur_msg_usage.cache_write, cw);
        self.cur_msg_usage.output = @max(self.cur_msg_usage.output, out_t);
        const ctx = self.cur_msg_usage.total();
        if (ctx > 0) self.last_context_tokens = ctx;
        const cum = self.turn_usage.plus(self.cur_msg_usage);
        if (cum.total() > 0 or ctx > 0 or self.context_window > 0) {
            sink.emit(.{
                .kind = .usage,
                .input_tokens = cum.input,
                .output_tokens = cum.output,
                .cache_read_tokens = cum.cache_read,
                .cache_write_tokens = cum.cache_write,
                .total_tokens = cum.total(),
                .cache_known = cum.total() > 0,
                .context_tokens = self.last_context_tokens,
                .context_window = self.context_window,
            });
        }
    }

    pub fn handleStreamLine(self: *ClaudeAdapter, line: []const u8, sink: core.TurnSink) !void {
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, line, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const kind = getStr(obj, "type");

        if (std.mem.eql(u8, kind, "system")) {
            const sid = getStr(obj, "session_id");
            if (sid.len > 0) sink.emit(.{ .kind = .session_bound, .id = sid });
            const subtype = getStr(obj, "subtype");
            if (std.mem.eql(u8, subtype, "task_started")) {
                const parent_id = getStr(obj, "tool_use_id");
                const tid = blk: {
                    const a1 = getStr(obj, "task_id");
                    if (a1.len > 0) break :blk a1;
                    break :blk getStr(obj, "agent_id");
                };
                if (parent_id.len > 0 and tid.len > 0 and self.knownTool(parent_id)) {
                    const sub = try self.getOrPutSubagent(parent_id);
                    const owned_id = try self.allocator.dupe(u8, tid);
                    self.allocator.free(sub.agent_id);
                    sub.agent_id = owned_id;
                    const base = self.tool_inputs.get(parent_id) orelse "{}";
                    const merged = try self.buildAugmentedToolJsonAlloc(base, sub, tid, false);
                    defer self.allocator.free(merged);
                    sink.emit(.{ .kind = .tool_update, .id = parent_id, .text = merged, .status = "inProgress", .replace = true, .background = true });
                }
            } else if (std.mem.eql(u8, subtype, "task_notification")) {
                const tid = blk: {
                    const a1 = getStr(obj, "task_id");
                    if (a1.len > 0) break :blk a1;
                    break :blk getStr(obj, "agent_id");
                };
                if (tid.len > 0) {
                    const raw_st = getStr(obj, "status");
                    const act_kind: []const u8 = if (std.mem.eql(u8, raw_st, "stopped") or std.mem.eql(u8, raw_st, "cancelled") or std.mem.eql(u8, raw_st, "interrupted"))
                        "interrupted"
                    else
                        "completed";
                    const summary = blk: {
                        const s1 = getStr(obj, "summary");
                        if (s1.len > 0) break :blk s1;
                        break :blk getStr(obj, "output");
                    };
                    var rb: shared.json_raw.RawBuilder = .{};
                    defer rb.deinit(self.allocator);
                    var f = true;
                    try rb.beginObject(self.allocator);
                    try rb.fieldString(self.allocator, &f, "type", "subAgentActivity");
                    try rb.fieldString(self.allocator, &f, "runtime", "claude");
                    try rb.fieldString(self.allocator, &f, "kind", act_kind);
                    try rb.fieldString(self.allocator, &f, "agentThreadId", tid);
                    if (summary.len > 0) try rb.fieldString(self.allocator, &f, "message", clipUtf8(summary, 4096));
                    try rb.endObject(self.allocator);
                    const eid = try std.fmt.allocPrint(self.allocator, "claude-task-done-{s}", .{tid});
                    defer self.allocator.free(eid);
                    sink.emit(.{ .kind = .tool_end, .id = eid, .title = "subAgentActivity", .text = rb.bytes(), .status = "completed", .replace = true, .background = true });
                }
            }
        } else if (std.mem.eql(u8, kind, "stream_event")) {
            // Never let a subagent's partial stream deltas bleed into the parent's main timeline.
            if (getStr(obj, "parent_tool_use_id").len > 0) return;
            const ev = getObj(obj, "event") orelse return;
            const ev_type = getStr(ev, "type");
            if (std.mem.eql(u8, ev_type, "message_start")) {
                if (getObj(ev, "message")) |msg| {
                    const mid = getStr(msg, "id");
                    self.beginMessage(mid);
                    if (getObj(msg, "usage")) |u| self.noteMessageUsage(mid, u, sink);
                }
            } else if (std.mem.eql(u8, ev_type, "message_delta")) {
                if (getObj(ev, "usage")) |u| self.noteMessageUsage("", u, sink);
            } else if (std.mem.eql(u8, ev_type, "message_stop")) {
                sink.emit(.{ .kind = .stream_pause });
            } else if (std.mem.eql(u8, ev_type, "content_block_delta")) {
                const delta = getObj(ev, "delta") orelse return;
                const dt = getStr(delta, "type");
                if (std.mem.eql(u8, dt, "text_delta")) {
                    sink.emit(.{ .kind = .text_delta, .text = getStr(delta, "text") });
                } else if (std.mem.eql(u8, dt, "thinking_delta")) {
                    sink.emit(.{ .kind = .reasoning_delta, .text = getStr(delta, "thinking") });
                } else if (std.mem.eql(u8, dt, "input_json_delta")) {
                    sink.emit(.{ .kind = .stream_activity });
                    const blk = self.blocks.getPtr(getInt(ev, "index")) orelse return;
                    try blk.input.appendSlice(self.allocator, getStr(delta, "partial_json"));
                    // Show the partial input early, then only when it doubles, so a long input is not copied per chunk.
                    const grown = blk.input.items.len - blk.emitted;
                    if (grown >= @max(@as(usize, 48), blk.emitted)) {
                        blk.emitted = blk.input.items.len;
                        sink.emit(.{ .kind = .tool_update, .id = blk.id, .text = blk.input.items, .status = "inProgress", .replace = true });
                    }
                }
            } else if (std.mem.eql(u8, ev_type, "content_block_start")) {
                const cb = getObj(ev, "content_block") orelse return;
                const cbt = getStr(cb, "type");
                if (std.mem.eql(u8, cbt, "thinking") or std.mem.eql(u8, cbt, "text")) {
                    sink.emit(.{ .kind = .stream_activity });
                } else if (std.mem.eql(u8, cbt, "tool_use")) {
                    const id = getStr(cb, "id");
                    if (id.len == 0) return;
                    try self.openBlock(getInt(ev, "index"), id);
                    // Some runtimes send complete input here and never stream any deltas.
                    const value = cb.get("input") orelse .null;
                    const input = if (value == .null or (value == .object and value.object.count() == 0))
                        null
                    else
                        try std.json.Stringify.valueAlloc(self.allocator, value, .{});
                    sink.emit(.{ .kind = .tool_start, .id = id, .title = getStr(cb, "name"), .text = input orelse "", .status = "inProgress", .replace = input != null });
                    sink.emit(.{ .kind = .stream_activity });
                    if (input) |json| self.saveToolInput(id, json);
                }
            } else if (std.mem.eql(u8, ev_type, "content_block_stop")) {
                if (self.blocks.fetchRemove(getInt(ev, "index"))) |kv| {
                    sink.emit(.{ .kind = .stream_activity });
                    var blk = kv.value;
                    defer self.freeBlock(&blk);
                    if (blk.input.items.len == 0 and self.tool_inputs.contains(blk.id)) return;
                    // A tool with no input still stores an object, so its output never reads as arguments.
                    const input = if (blk.input.items.len > 0) try self.allocator.dupe(u8, blk.input.items) else try self.allocator.dupe(u8, "{}");
                    sink.emit(.{ .kind = .tool_update, .id = blk.id, .text = input, .status = "inProgress", .replace = true });
                    self.saveToolInput(blk.id, input);
                } else {
                    sink.emit(.{ .kind = .reasoning_end });
                    sink.emit(.{ .kind = .text_end });
                }
            }
        } else if (std.mem.eql(u8, kind, "assistant") or std.mem.eql(u8, kind, "user")) {
            // Aggregate subagent inner messages onto the parent Agent/Task tool row's `_steps`.
            const parent_id = getStr(obj, "parent_tool_use_id");
            if (parent_id.len > 0) {
                try self.recordSubagentMessage(parent_id, kind, obj, sink);
                return;
            }
            if (std.mem.eql(u8, kind, "user")) sink.emit(.{ .kind = .stream_pause });
            const msg = getObj(obj, "message") orelse return;
            if (std.mem.eql(u8, kind, "assistant")) {
                if (getObj(msg, "usage")) |u| self.noteMessageUsage(getStr(msg, "id"), u, sink);
            }
            const content = msg.get("content") orelse return;
            if (content != .array) return;
            const tool_use_result = getObj(obj, "tool_use_result");
            for (content.array.items) |item| {
                if (item != .object) continue;
                const block_type = getStr(item.object, "type");
                if (std.mem.eql(u8, block_type, "tool_use")) {
                    try self.toolUseBlock(item.object, sink);
                } else if (std.mem.eql(u8, block_type, "tool_result")) {
                    try self.toolResultBlock(item.object, tool_use_result, sink);
                }
            }
        } else if (std.mem.eql(u8, kind, "control_request")) {
            const req_id = getStr(obj, "request_id");
            const req = getObj(obj, "request") orelse return;
            sink.emit(.{
                .kind = .approval_request,
                .id = req_id,
                .title = getStr(req, "tool_name"),
                .status = getStr(req, "subtype"),
            });
        } else if (std.mem.eql(u8, kind, "result")) {
            var agg_in: i64 = 0;
            var agg_out: i64 = 0;
            var agg_cr: i64 = 0;
            var agg_cw: i64 = 0;
            if (getObj(obj, "modelUsage")) |mu_map| {
                var it = mu_map.iterator();
                while (it.next()) |kv| {
                    if (kv.value_ptr.* != .object) continue;
                    const mu = kv.value_ptr.object;
                    const cw_v = getInt(mu, "contextWindow");
                    if (cw_v > self.context_window) self.context_window = cw_v;
                    agg_in += getInt(mu, "inputTokens");
                    agg_out += getInt(mu, "outputTokens");
                    agg_cr += getInt(mu, "cacheReadInputTokens");
                    agg_cw += getInt(mu, "cacheCreationInputTokens");
                }
            }
            var inp: i64 = 0;
            var out_t: i64 = 0;
            var cr: i64 = 0;
            var cw: i64 = 0;
            if (getObj(obj, "usage")) |u| {
                inp = getInt(u, "input_tokens");
                out_t = getInt(u, "output_tokens");
                cr = getInt(u, "cache_read_input_tokens");
                cw = getInt(u, "cache_creation_input_tokens");
            }
            if (inp == 0 and out_t == 0 and cr == 0 and cw == 0) {
                inp = agg_in;
                out_t = agg_out;
                cr = agg_cr;
                cw = agg_cw;
            }
            const total = inp + cr + cw + out_t;
            if (total > 0 or self.last_context_tokens > 0 or self.context_window > 0) {
                sink.emit(.{
                    .kind = .usage,
                    .input_tokens = inp,
                    .output_tokens = out_t,
                    .cache_read_tokens = cr,
                    .cache_write_tokens = cw,
                    .total_tokens = total,
                    .cache_known = total > 0,
                    .context_tokens = if (self.last_context_tokens > 0) self.last_context_tokens else total,
                    .context_window = self.context_window,
                });
            }
            const is_err = if (obj.get("is_error")) |v| (v == .bool and v.bool) else false;
            if (is_err) {
                sink.emit(.{ .kind = .failed, .text = getStr(obj, "result") });
            } else {
                sink.emit(.{ .kind = .completed, .text = getStr(obj, "result") });
            }
        }
    }
};

/// Join string and text blocks, preserving structured results when there is no text.
fn toolResultTextAlloc(a: Allocator, content: ?std.json.Value) ![]u8 {
    const v = content orelse return a.dupe(u8, "");
    switch (v) {
        .string => |s| return a.dupe(u8, s),
        .array => |arr| {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(a);
            for (arr.items) |it| {
                const txt = switch (it) {
                    .string => |text| text,
                    .object => |obj| getStr(obj, "text"),
                    else => continue,
                };
                if (txt.len == 0) continue;
                if (out.items.len > 0) try out.append(a, '\n');
                try out.appendSlice(a, txt);
            }
            if (out.items.len == 0 and arr.items.len > 0) return std.json.Stringify.valueAlloc(a, v, .{});
            return out.toOwnedSlice(a);
        },
        .null => return a.dupe(u8, ""),
        else => return std.json.Stringify.valueAlloc(a, v, .{}),
    }
}

const clipUtf8 = ChildSteps.bounded;

fn getObj(m: std.json.ObjectMap, k: []const u8) ?std.json.ObjectMap {
    const v = m.get(k) orelse return null;
    return if (v == .object) v.object else null;
}
const getStr = @import("shared").fields.string;
fn getInt(m: std.json.ObjectMap, k: []const u8) i64 {
    const v = m.get(k) orelse return 0;
    return if (v == .integer) v.integer else 0;
}

test "Claude native stream-json + control_request protocol" {
    const a = std.testing.allocator;
    var adapter = try ClaudeAdapter.init(a, "claude");
    defer adapter.deinit();

    const ctrl = try adapter.buildControlResponseAlloc("req-9", true, "");
    defer a.free(ctrl);
    try std.testing.expect(std.mem.indexOf(u8, ctrl, "\"behavior\":\"allow\"") != null);

    const Rec = struct {
        a: Allocator,
        sid_ok: bool = false,
        appr: bool = false,
        done: bool = false,
        ctx_tokens: i64 = 0,
        ctx_window: i64 = 0,
        cache_write: i64 = 0,
        tool_end_ok: bool = false,
        last_tool_text: []u8 = &.{},
        fn deinit(self: *@This()) void {
            if (self.last_tool_text.len > 0) self.a.free(self.last_tool_text);
        }
    };
    var rec: Rec = .{ .a = a };
    defer rec.deinit();
    const sink: core.TurnSink = .{
        .ctx = &rec,
        .emit_fn = struct {
            fn f(ctx: *anyopaque, ev: core.TurnEvent) void {
                const r: *Rec = @ptrCast(@alignCast(ctx));
                switch (ev.kind) {
                    .session_bound => r.sid_ok = std.mem.eql(u8, ev.id, "sess-42"),
                    .approval_request => r.appr = std.mem.eql(u8, ev.title, "Bash"),
                    .tool_end => {
                        if (r.last_tool_text.len > 0) r.a.free(r.last_tool_text);
                        r.last_tool_text = r.a.dupe(u8, ev.text) catch &.{};
                        r.tool_end_ok = std.mem.eql(u8, ev.id, "tu_1") and std.mem.eql(u8, ev.status, "completed");
                    },
                    .usage => {
                        if (ev.context_tokens > 0) r.ctx_tokens = ev.context_tokens;
                        if (ev.context_window > 0) r.ctx_window = ev.context_window;
                        if (ev.cache_write_tokens > 0) r.cache_write = ev.cache_write_tokens;
                    },
                    .completed => r.done = true,
                    else => {},
                }
            }
        }.f,
    };

    try adapter.handleStreamLine("{\"type\":\"system\",\"session_id\":\"sess-42\"}", sink);
    try adapter.handleStreamLine("{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"Bash\"}}}", sink);
    try adapter.handleStreamLine("{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\":\\\"echo hi\\\"}\"}}}", sink);
    try adapter.handleStreamLine("{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_stop\",\"index\":0}}", sink);
    try adapter.handleStreamLine("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"tu_1\",\"content\":[{\"type\":\"text\",\"text\":\"hi\\n\"}]}]}}", sink);
    try std.testing.expect(rec.tool_end_ok);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_tool_text, "\"command\":\"echo hi\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_tool_text, "hi") != null);
    try adapter.handleStreamLine("{\"type\":\"assistant\",\"message\":{\"usage\":{\"input_tokens\":1000,\"cache_read_input_tokens\":5000,\"cache_creation_input_tokens\":200,\"output_tokens\":80}}}", sink);
    try std.testing.expectEqual(@as(i64, 6280), rec.ctx_tokens);
    try adapter.handleStreamLine("{\"type\":\"control_request\",\"request_id\":\"r1\",\"request\":{\"subtype\":\"can_use_tool\",\"tool_name\":\"Bash\"}}", sink);
    try adapter.handleStreamLine("{\"type\":\"result\",\"is_error\":false,\"result\":\"ok\",\"usage\":{\"input_tokens\":1200,\"output_tokens\":120,\"cache_read_input_tokens\":5000,\"cache_creation_input_tokens\":200},\"modelUsage\":{\"claude-opus-5-5\":{\"contextWindow\":1000000}}}", sink);
    try std.testing.expect(rec.sid_ok and rec.appr and rec.done);
    try std.testing.expectEqual(@as(i64, 6280), rec.ctx_tokens);
    try std.testing.expectEqual(@as(i64, 1_000_000), rec.ctx_window);
    try std.testing.expectEqual(@as(i64, 200), rec.cache_write);
}

/// Test sink that stores tool rows the way the executor does: text appends, or replaces when `replace` is set.
const ToolRows = struct {
    arena: std.mem.Allocator,
    rows: std.StringArrayHashMapUnmanaged(Row) = .empty,

    const Row = struct { title: []const u8 = "", text: std.ArrayList(u8) = .empty, status: []const u8 = "", ended: bool = false };

    fn sink(self: *ToolRows) core.TurnSink {
        return .{ .ctx = self, .emit_fn = onEvent };
    }

    fn onEvent(ctx: *anyopaque, ev: core.TurnEvent) void {
        const self: *ToolRows = @ptrCast(@alignCast(ctx));
        switch (ev.kind) {
            .tool_start, .tool_update, .tool_end => {},
            else => return,
        }
        const gop = self.rows.getOrPut(self.arena, self.arena.dupe(u8, ev.id) catch return) catch return;
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const row = gop.value_ptr;
        if (ev.title.len > 0) row.title = self.arena.dupe(u8, ev.title) catch return;
        if (ev.text.len > 0) {
            if (ev.replace) row.text.clearRetainingCapacity();
            row.text.appendSlice(self.arena, ev.text) catch return;
        }
        if (ev.status.len > 0) row.status = self.arena.dupe(u8, ev.status) catch return;
        if (ev.kind == .tool_end) row.ended = true;
    }
};

test "Claude tool rows carry the streamed input, the tool_result output and an end state" {
    const a = std.testing.allocator;
    var adapter = try ClaudeAdapter.init(a, "claude");
    defer adapter.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var rec: ToolRows = .{ .arena = arena.allocator() };

    // Real `claude -p --output-format stream-json --verbose --include-partial-messages` lines.
    const wire =
        \\{"type":"system","subtype":"init","session_id":"s1","tools":["Read","Bash","LS"]}
        \\{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","content":[]}},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_read","name":"Read","input":{}}},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":""}},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"file_path\": \"/repo/src/ma"}},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"in.zig\"}"}},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_stop","index":1},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"assistant","message":{"id":"msg_1","type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_read","name":"Read","input":{"file_path":"/repo/src/main.zig"}}]},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_bash","name":"Bash","input":{}}},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"command\": \"zig build test\", \"description\": \"Run tests\"}"}},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_stop","index":2},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_start","index":3,"content_block":{"type":"tool_use","id":"toolu_ls","name":"LS","input":{}}},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_stop","index":3},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_read","type":"tool_result","content":"     1\tconst std = @import(\"std\");"}]},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_bash","is_error":true,"content":[{"type":"text","text":"Exit code 1"},{"type":"text","text":"error: test failed"}]}]},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_ls","content":"- /repo/"}]},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_child","content":"inner"}]},"session_id":"s1","parent_tool_use_id":"toolu_task"}
    ;
    var it = std.mem.splitScalar(u8, wire, '\n');
    while (it.next()) |line| try adapter.handleStreamLine(line, rec.sink());

    // A subagent's inner tool_result does not open a row of its own.
    try std.testing.expectEqual(@as(usize, 3), rec.rows.count());

    // The stored text is "<input JSON>\n<output>", the same form as the Pi adapter.
    const read = rec.rows.get("toolu_read").?;
    try std.testing.expectEqualStrings("Read", read.title);
    try std.testing.expectEqualStrings("{\"file_path\": \"/repo/src/main.zig\"}\n     1\tconst std = @import(\"std\");", read.text.items);
    try std.testing.expectEqualStrings("completed", read.status);
    try std.testing.expect(read.ended);

    const bash = rec.rows.get("toolu_bash").?;
    try std.testing.expectEqualStrings("{\"command\": \"zig build test\", \"description\": \"Run tests\"}\nExit code 1\nerror: test failed", bash.text.items);
    try std.testing.expectEqualStrings("failed", bash.status);
    try std.testing.expect(bash.ended);

    // A tool with no input still stores an input object, so the output never reads as arguments.
    const ls = rec.rows.get("toolu_ls").?;
    try std.testing.expectEqualStrings("{}\n- /repo/", ls.text.items);
    try std.testing.expectEqualStrings("completed", ls.status);
}

test "Claude keeps tool arguments supplied only at block start or in the final assistant message" {
    const a = std.testing.allocator;
    var adapter = try ClaudeAdapter.init(a, "claude");
    defer adapter.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var rec: ToolRows = .{ .arena = arena.allocator() };
    const wire =
        \\{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"early","name":"Read","input":{"path":"a"}}}}
        \\{"type":"stream_event","event":{"type":"content_block_stop","index":0}}
        \\{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"late","name":"Read","input":{}}}}
        \\{"type":"stream_event","event":{"type":"content_block_stop","index":1}}
        \\{"type":"assistant","message":{"content":[{"type":"tool_use","id":"late","name":"Read","input":{"path":"b"}}]}}
        \\{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"early","content":["one","two"]},{"type":"tool_result","tool_use_id":"late","content":"three"}]}}
    ;
    var it = std.mem.splitScalar(u8, wire, '\n');
    while (it.next()) |line| try adapter.handleStreamLine(line, rec.sink());
    try std.testing.expectEqualStrings("{\"path\":\"a\"}\none\ntwo", rec.rows.get("early").?.text.items);
    try std.testing.expectEqualStrings("{\"path\":\"b\"}\nthree", rec.rows.get("late").?.text.items);
    try std.testing.expectEqual(@as(usize, 0), adapter.tool_inputs.count());
}

test "Claude aggregates parent_tool_use_id child steps, agentId, async launch, and task_notification" {
    const a = std.testing.allocator;
    var adapter = try ClaudeAdapter.init(a, "claude");
    defer adapter.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var rec: ToolRows = .{ .arena = arena.allocator() };

    const wire =
        \\{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu_agent","name":"Agent","input":{"description":"Audit UI","prompt":"Inspect views"}}]}}
        \\{"type":"stream_event","parent_tool_use_id":"tu_agent","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"must not leak"}}}
        \\{"type":"system","subtype":"task_started","tool_use_id":"tu_agent","task_id":"a9f21b"}
        \\{"type":"assistant","parent_tool_use_id":"tu_agent","message":{"content":[{"type":"thinking","thinking":"Inspecting files"},{"type":"tool_use","id":"c_read","name":"Read","input":{"file_path":"ui.zig"}}]}}
        \\{"type":"user","parent_tool_use_id":"tu_agent","message":{"content":[{"type":"tool_result","tool_use_id":"c_read","content":"pub fn paint() {}"}]}}
        \\{"type":"user","tool_use_result":{"agentId":"a9f21b","status":"async_launched"},"message":{"content":[{"type":"tool_result","tool_use_id":"tu_agent","content":"Agent launched in background."}]}}
        \\{"type":"system","subtype":"task_notification","task_id":"a9f21b","status":"completed","summary":"UI audit complete."}
    ;
    var it = std.mem.splitScalar(u8, wire, '\n');
    while (it.next()) |line| try adapter.handleStreamLine(line, rec.sink());

    const row = rec.rows.get("tu_agent") orelse return error.MissingAgentRow;
    try std.testing.expect(std.mem.indexOf(u8, row.text.items, "\"agentId\":\"a9f21b\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, row.text.items, "\"state\":\"running\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, row.text.items, "\"_stepCount\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, row.text.items, "\"name\":\"Read\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, row.text.items, "pub fn paint() {}") != null);
    const done_row = rec.rows.get("claude-task-done-a9f21b") orelse return error.MissingTaskNotification;
    try std.testing.expectEqualStrings("subAgentActivity", done_row.title);
    try std.testing.expect(std.mem.indexOf(u8, done_row.text.items, "\"kind\":\"completed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, done_row.text.items, "\"agentThreadId\":\"a9f21b\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, done_row.text.items, "UI audit complete.") != null);
}
