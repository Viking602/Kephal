//! Independent Native Pi Protocol Module (`pi --mode rpc` LF-delimited JSONL).
//! Preserves 100% of Pi's native commands (`get_state`, `prompt` with base64 `images`, `steer`, `abort`),
//! session events (`agent_start`, `message_start/update/end`, `tool_execution_*`, `agent_end`, `agent_settled`),
//! RPC `response` error/session handling, and interactive `extension_ui_request`.
const std = @import("std");
const shared = @import("shared");
const core = @import("core.zig");
const Allocator = std.mem.Allocator;

pub const runtime_id = "pi";

pub const PiImageInput = struct {
    mime_type: []const u8,
    base64_data: []const u8,
};

pub const PiAdapter = struct {
    allocator: Allocator,
    executable: []u8,
    pool: core.ProcessPool,
    approvals: core.ApprovalGate = .{},
    msg_has_text_delta: bool = false,
    msg_has_thinking_delta: bool = false,
    wait_for_settled: bool = false,
    last_stop_reason: []u8 = &.{},
    last_error_msg: []u8 = &.{},
    context_window: i64 = 0,
    turn_usage: UsageBucket = .{},
    msg_usage: UsageBucket = .{},
    tool_inputs: std.StringHashMapUnmanaged([]u8) = .empty,

    pub const UsageBucket = struct {
        input: i64 = 0,
        output: i64 = 0,
        cache_read: i64 = 0,
        cache_write: i64 = 0,
        total: i64 = 0,

        fn hasData(self: UsageBucket) bool {
            return self.input > 0 or self.output > 0 or self.cache_read > 0 or self.cache_write > 0 or self.total > 0;
        }

        fn add(self: *UsageBucket, other: UsageBucket) void {
            self.input +|= other.input;
            self.output +|= other.output;
            self.cache_read +|= other.cache_read;
            self.cache_write +|= other.cache_write;
            self.total +|= other.total;
        }

        fn plus(self: UsageBucket, other: UsageBucket) UsageBucket {
            var res = self;
            res.add(other);
            return res;
        }
    };

    pub fn resetTurnUsage(self: *PiAdapter) void {
        self.turn_usage = .{};
        self.msg_usage = .{};
    }

    pub fn init(a: Allocator, exe: []const u8) !PiAdapter {
        return .{
            .allocator = a,
            .executable = try a.dupe(u8, if (exe.len > 0) exe else "pi"),
            .pool = .{ .allocator = a },
        };
    }

    pub fn deinit(self: *PiAdapter) void {
        self.pool.deinit();
        self.approvals.deinit(self.allocator);
        if (self.last_stop_reason.len > 0) self.allocator.free(self.last_stop_reason);
        if (self.last_error_msg.len > 0) self.allocator.free(self.last_error_msg);
        var it = self.tool_inputs.iterator();
        while (it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            self.allocator.free(kv.value_ptr.*);
        }
        self.tool_inputs.deinit(self.allocator);
        self.allocator.free(self.executable);
    }

    fn setStopReason(self: *PiAdapter, reason: []const u8) void {
        if (reason.len == 0) return;
        if (self.last_stop_reason.len > 0) self.allocator.free(self.last_stop_reason);
        self.last_stop_reason = self.allocator.dupe(u8, reason) catch &.{};
    }

    fn setErrorMsg(self: *PiAdapter, msg: []const u8) void {
        const trimmed = std.mem.trim(u8, msg, " \t\r\n");
        if (trimmed.len == 0) return;
        if (self.last_error_msg.len > 0) self.allocator.free(self.last_error_msg);
        self.last_error_msg = self.allocator.dupe(u8, trimmed) catch &.{};
    }

    fn saveToolInput(self: *PiAdapter, id: []const u8, input_json: []const u8) void {
        if (id.len == 0 or input_json.len == 0) return;
        if (self.tool_inputs.getPtr(id)) |slot| {
            self.allocator.free(slot.*);
            slot.* = self.allocator.dupe(u8, input_json) catch &.{};
            return;
        }
        const k = self.allocator.dupe(u8, id) catch return;
        const v = self.allocator.dupe(u8, input_json) catch {
            self.allocator.free(k);
            return;
        };
        self.tool_inputs.put(self.allocator, k, v) catch {
            self.allocator.free(k);
            self.allocator.free(v);
        };
    }

    pub fn buildPromptCommandAlloc(self: *const PiAdapter, id: []const u8, message: []const u8) ![]u8 {
        return self.buildPromptCommandWithImagesAlloc(id, message, &.{});
    }

    pub fn buildPromptCommandWithImagesAlloc(
        self: *const PiAdapter,
        id: []const u8,
        message: []const u8,
        images: []const PiImageInput,
    ) ![]u8 {
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(self.allocator);
        var f = true;
        try rb.beginObject(self.allocator);
        try rb.fieldString(self.allocator, &f, "id", id);
        try rb.fieldString(self.allocator, &f, "type", "prompt");
        try rb.fieldString(self.allocator, &f, "streamingBehavior", "followUp");
        try rb.fieldString(self.allocator, &f, "message", message);
        if (images.len > 0) {
            try rb.fieldKey(self.allocator, &f, "images");
            try rb.beginArray(self.allocator);
            var first_img = true;
            for (images) |img| {
                if (!first_img) try rb.appendByte(self.allocator, ',') else first_img = false;
                var imf = true;
                try rb.beginObject(self.allocator);
                try rb.fieldString(self.allocator, &imf, "type", "image");
                try rb.fieldString(self.allocator, &imf, "data", img.base64_data);
                try rb.fieldString(self.allocator, &imf, "mimeType", img.mime_type);
                try rb.endObject(self.allocator);
            }
            try rb.endArray(self.allocator);
        }
        try rb.endObject(self.allocator);
        return rb.buf.toOwnedSlice(self.allocator);
    }

    pub fn buildSteerCommandWithImagesAlloc(
        a: Allocator,
        id: []const u8,
        message: []const u8,
        images: []const PiImageInput,
    ) ![]u8 {
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "id", id);
        try rb.fieldString(a, &f, "type", "steer");
        try rb.fieldString(a, &f, "message", message);
        if (images.len > 0) {
            try rb.fieldKey(a, &f, "images");
            try rb.beginArray(a);
            var first_img = true;
            for (images) |img| {
                if (!first_img) try rb.appendByte(a, ',') else first_img = false;
                var imf = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &imf, "type", "image");
                try rb.fieldString(a, &imf, "data", img.base64_data);
                try rb.fieldString(a, &imf, "mimeType", img.mime_type);
                try rb.endObject(a);
            }
            try rb.endArray(a);
        }
        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
    }

    pub fn buildUiResponseAlloc(self: *const PiAdapter, id: []const u8, confirmed: bool, value: []const u8) ![]u8 {
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(self.allocator);
        var f = true;
        try rb.beginObject(self.allocator);
        try rb.fieldString(self.allocator, &f, "type", "extension_ui_response");
        try rb.fieldString(self.allocator, &f, "id", id);
        try rb.fieldBool(self.allocator, &f, "confirmed", confirmed);
        if (value.len > 0) try rb.fieldString(self.allocator, &f, "value", value);
        try rb.endObject(self.allocator);
        return rb.buf.toOwnedSlice(self.allocator);
    }

    pub fn handleEventLine(self: *PiAdapter, line: []const u8, sink: core.TurnSink) !void {
        const a = self.allocator;
        const parsed = try std.json.parseFromSlice(std.json.Value, a, line, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const kind = getStr(obj, "type");

        if (std.mem.eql(u8, kind, "response")) {
            const cmd = getStr(obj, "command");
            const ok = if (obj.get("success")) |v| (v == .bool and v.bool) else false;
            if (!ok) {
                // A declined mid-turn steer or cleanup abort must never fail the active run.
                if (std.mem.eql(u8, cmd, "steer") or std.mem.eql(u8, cmd, "clear_queue") or std.mem.eql(u8, cmd, "abort")) return;
                const emsg = getStr(obj, "error");
                const full = if (emsg.len > 0)
                    std.fmt.allocPrint(a, "Pi RPC {s} failed: {s}", .{ if (cmd.len > 0) cmd else "command", emsg }) catch null
                else
                    null;
                defer if (full) |s| a.free(s);
                sink.emit(.{ .kind = .failed, .text = full orelse (if (emsg.len > 0) emsg else "Pi RPC request failed.") });
                return;
            }
            if (std.mem.eql(u8, cmd, "get_state")) {
                if (getObj(obj, "data")) |data| {
                    const sfile = getStr(data, "sessionFile");
                    const sid = getStr(data, "sessionId");
                    const ref = if (sfile.len > 0) sfile else sid;
                    if (ref.len > 0) sink.emit(.{ .kind = .session_bound, .id = ref });
                    if (getObj(data, "model")) |mobj| {
                        const cw = getInt(mobj, "contextWindow");
                        if (cw > 0) self.context_window = cw;
                    }
                }
            } else if (std.mem.eql(u8, cmd, "prompt")) {
                self.resetTurnUsage();
                if (getObj(obj, "data")) |data| {
                    const disp = getStr(data, "disposition");
                    // Pi versions reporting prompt dispositions also emit agent_settled
                    // after retries, compaction and queued follow-ups have drained.
                    self.wait_for_settled = std.mem.eql(u8, disp, "started") or std.mem.eql(u8, disp, "queued");
                    if (std.ascii.eqlIgnoreCase(disp, "handled")) {
                        sink.emit(.{ .kind = .completed });
                    }
                }
            }
            return;
        }

        if (std.mem.eql(u8, kind, "agent_start")) {
            self.resetTurnUsage();
            return;
        }

        if (std.mem.eql(u8, kind, "message_start")) {
            if (getObj(obj, "message")) |msg| {
                if (std.mem.eql(u8, getStr(msg, "role"), "assistant")) {
                    if (self.msg_usage.hasData()) {
                        self.turn_usage.add(self.msg_usage);
                        self.msg_usage = .{};
                    }
                    self.msg_has_text_delta = false;
                    self.msg_has_thinking_delta = false;
                }
            }
            return;
        }

        if (std.mem.eql(u8, kind, "message_update")) {
            if (getObj(obj, "assistantMessageEvent")) |ev| {
                const et = getStr(ev, "type");
                if (std.mem.eql(u8, et, "thinking_start") or std.mem.eql(u8, et, "text_start")) {
                    sink.emit(.{ .kind = .stream_activity });
                } else if (std.mem.eql(u8, et, "text_delta")) {
                    const d = getStr(ev, "delta");
                    if (d.len > 0) {
                        self.msg_has_text_delta = true;
                        sink.emit(.{ .kind = .text_delta, .text = d });
                    }
                } else if (std.mem.eql(u8, et, "thinking_delta")) {
                    const d = getStr(ev, "delta");
                    if (d.len > 0) {
                        self.msg_has_thinking_delta = true;
                        sink.emit(.{ .kind = .reasoning_delta, .text = d });
                    }
                } else if (std.mem.eql(u8, et, "text_end")) {
                    const content = getStr(ev, "content");
                    sink.emit(.{ .kind = .text_end, .text = if (!self.msg_has_text_delta) content else "" });
                    if (content.len > 0) self.msg_has_text_delta = true;
                } else if (std.mem.eql(u8, et, "thinking_end")) {
                    const content = getStr(ev, "content");
                    sink.emit(.{ .kind = .reasoning_end, .text = if (!self.msg_has_thinking_delta) content else "" });
                    if (content.len > 0) self.msg_has_thinking_delta = true;
                } else if (std.mem.eql(u8, et, "toolcall_start")) {
                    const tid = getStr(ev, "id");
                    const tname = getStr(ev, "toolName");
                    if (tid.len > 0 and tname.len > 0) {
                        sink.emit(.{ .kind = .tool_start, .id = tid, .title = tname, .status = "inProgress" });
                    }
                    sink.emit(.{ .kind = .stream_activity });
                } else if (std.mem.eql(u8, et, "toolcall_delta")) {
                    sink.emit(.{ .kind = .stream_activity });
                } else if (std.mem.eql(u8, et, "toolcall_end")) {
                    sink.emit(.{ .kind = .stream_activity });
                    if (getObj(ev, "toolCall")) |tc| {
                        const tid = getStr(tc, "id");
                        const tname = getStr(tc, "name");
                        if (tid.len > 0) {
                            const args_s = stringifyCompactAlloc(a, tc.get("arguments")) catch &.{};
                            defer if (args_s.len > 0) a.free(args_s);
                            self.saveToolInput(tid, args_s);
                            sink.emit(.{
                                .kind = .tool_update,
                                .id = tid,
                                .title = tname,
                                .text = args_s,
                                .status = "inProgress",
                                .replace = args_s.len > 0,
                            });
                        }
                    }
                } else if (std.mem.eql(u8, et, "error")) {
                    self.setStopReason(getStr(ev, "reason"));
                    if (getObj(ev, "error")) |eobj| {
                        self.setErrorMsg(getStr(eobj, "errorMessage"));
                    }
                }
            }
            if (getObj(obj, "usage")) |u| self.recordPiUsage(u, false, sink);
            return;
        }

        if (std.mem.eql(u8, kind, "message_end")) {
            const msg = getObj(obj, "message") orelse return;
            if (!std.mem.eql(u8, getStr(msg, "role"), "assistant")) return;
            if (msg.get("content")) |cv| {
                if (cv == .array) {
                    for (cv.array.items) |blk| {
                        if (blk != .object) continue;
                        const bt = getStr(blk.object, "type");
                        if (std.mem.eql(u8, bt, "thinking") and !self.msg_has_thinking_delta) {
                            const th = getStr(blk.object, "thinking");
                            if (th.len > 0) {
                                self.msg_has_thinking_delta = true;
                                sink.emit(.{ .kind = .reasoning_end, .text = th });
                            }
                        } else if (std.mem.eql(u8, bt, "text") and !self.msg_has_text_delta) {
                            const tx = getStr(blk.object, "text");
                            if (tx.len > 0) {
                                self.msg_has_text_delta = true;
                                sink.emit(.{ .kind = .text_end, .text = tx });
                            }
                        }
                    }
                }
            }
            sink.emit(.{ .kind = .reasoning_end });
            sink.emit(.{ .kind = .text_end });
            sink.emit(.{ .kind = .stream_pause });
            self.setStopReason(getStr(msg, "stopReason"));
            self.setErrorMsg(getStr(msg, "errorMessage"));
            if (getObj(msg, "usage")) |u| self.recordPiUsage(u, true, sink);
            return;
        }

        if (std.mem.eql(u8, kind, "tool_execution_start")) {
            sink.emit(.{ .kind = .stream_pause });
            const tid = getStr(obj, "toolCallId");
            const tname = getStr(obj, "toolName");
            const args_s = stringifyCompactAlloc(a, obj.get("args")) catch &.{};
            defer if (args_s.len > 0) a.free(args_s);
            self.saveToolInput(tid, args_s);
            sink.emit(.{
                .kind = .tool_start,
                .id = tid,
                .title = tname,
                .text = args_s,
                .status = "inProgress",
                .replace = args_s.len > 0,
            });
        } else if (std.mem.eql(u8, kind, "tool_execution_update")) {
            const tid = getStr(obj, "toolCallId");
            const tname = getStr(obj, "toolName");
            if (self.tool_inputs.get(tid) == null) {
                const args_s = stringifyCompactAlloc(a, obj.get("args")) catch &.{};
                defer if (args_s.len > 0) a.free(args_s);
                self.saveToolInput(tid, args_s);
            }
            const out_txt = extractToolResultAlloc(a, obj.get("partialResult")) catch &.{};
            defer if (out_txt.len > 0) a.free(out_txt);
            const combined = combineToolBodyAlloc(a, self.tool_inputs.get(tid) orelse "", out_txt) catch &.{};
            defer if (combined.len > 0) a.free(combined);
            sink.emit(.{
                .kind = .tool_update,
                .id = tid,
                .title = tname,
                .text = combined,
                .status = "inProgress",
                .replace = combined.len > 0,
            });
        } else if (std.mem.eql(u8, kind, "tool_execution_end")) {
            const tid = getStr(obj, "toolCallId");
            const tname = getStr(obj, "toolName");
            const is_err = if (obj.get("isError")) |v| (v == .bool and v.bool) else false;
            const out_txt = extractToolResultAlloc(a, obj.get("result")) catch &.{};
            defer if (out_txt.len > 0) a.free(out_txt);
            const combined = combineToolBodyAlloc(a, self.tool_inputs.get(tid) orelse "", out_txt) catch &.{};
            defer if (combined.len > 0) a.free(combined);
            sink.emit(.{
                .kind = .tool_end,
                .id = tid,
                .title = tname,
                .text = combined,
                .status = if (is_err) "failed" else "completed",
                .replace = combined.len > 0,
                .exit_code = if (is_err) @as(i32, 1) else @as(i32, 0),
            });
        } else if (std.mem.eql(u8, kind, "extension_ui_request")) {
            sink.emit(.{ .kind = .approval_request, .id = getStr(obj, "id"), .title = getStr(obj, "method"), .text = getStr(obj, "message") });
        } else if (std.mem.eql(u8, kind, "auto_retry_end")) {
            const ok = if (obj.get("success")) |v| (v == .bool and v.bool) else true;
            if (!ok) self.setErrorMsg(getStr(obj, "finalError"));
        } else if (std.mem.eql(u8, kind, "agent_end") or std.mem.eql(u8, kind, "agent_settled")) {
            const will_retry = if (obj.get("willRetry")) |v| (v == .bool and v.bool) else false;
            // Older RPC versions only send agent_end.
            if (std.mem.eql(u8, kind, "agent_end") and (self.wait_for_settled or will_retry)) return;
            const is_err = std.mem.eql(u8, self.last_stop_reason, "error") or
                (self.last_error_msg.len > 0 and !std.mem.eql(u8, self.last_stop_reason, "stop") and !std.mem.eql(u8, self.last_stop_reason, "toolUse"));
            if (is_err) {
                sink.emit(.{ .kind = .failed, .text = if (self.last_error_msg.len > 0) self.last_error_msg else "Pi stopped with an error." });
            } else {
                sink.emit(.{ .kind = .completed });
            }
        }
    }
    fn recordPiUsage(self: *PiAdapter, u: std.json.ObjectMap, final_msg: bool, sink: core.TurnSink) void {
        const in_tok = getInt(u, "input");
        const raw_out = getInt(u, "output");
        const reason_tok = getInt(u, "reasoning");
        const cr = getInt(u, "cacheRead");
        const cw = getInt(u, "cacheWrite");
        const raw_tot = getInt(u, "totalTokens");
        // Pi-ai providers generally include reasoning tokens inside `output`; only add
        // `reasoning` separately when `totalTokens` proves `output` excluded it.
        const out_tok = if (raw_out > 0 and reason_tok > 0 and raw_tot > 0 and (in_tok +| cr +| cw +| raw_out +| reason_tok) <= raw_tot)
            raw_out +| reason_tok
        else
            @max(raw_out, reason_tok);
        const sum = in_tok +| cr +| cw +| out_tok;
        const tot = if (raw_tot > 0) @max(raw_tot, sum) else sum;
        const win = blk: {
            const w1 = getInt(u, "contextWindow");
            if (w1 > 0) break :blk w1;
            const w2 = getInt(u, "context_window");
            if (w2 > 0) break :blk w2;
            break :blk self.context_window;
        };
        const step = UsageBucket{
            .input = in_tok,
            .output = out_tok,
            .cache_read = cr,
            .cache_write = cw,
            .total = tot,
        };
        const cumulative = if (final_msg) blk: {
            self.msg_usage = .{};
            self.turn_usage.add(step);
            break :blk self.turn_usage;
        } else blk: {
            self.msg_usage = step;
            break :blk self.turn_usage.plus(self.msg_usage);
        };
        if (cumulative.hasData() or tot > 0 or win > 0) {
            sink.emit(.{
                .kind = .usage,
                .input_tokens = cumulative.input,
                .output_tokens = cumulative.output,
                .cache_read_tokens = cumulative.cache_read,
                .cache_write_tokens = cumulative.cache_write,
                .total_tokens = cumulative.total,
                .cache_known = cumulative.total > 0,
                .context_tokens = tot,
                .context_window = win,
            });
        }
    }
};

fn stringifyCompactAlloc(a: Allocator, val_opt: ?std.json.Value) ![]u8 {
    const v = val_opt orelse return &.{};
    if (v == .null) return &.{};
    const s = try std.json.Stringify.valueAlloc(a, v, .{});
    if (s.len == 0 or std.mem.eql(u8, s, "null") or std.mem.eql(u8, s, "{}")) {
        a.free(s);
        return &.{};
    }
    return s;
}

fn extractToolResultAlloc(a: Allocator, val_opt: ?std.json.Value) ![]u8 {
    const v = val_opt orelse return &.{};
    if (v == .null) return &.{};
    if (v == .string) return a.dupe(u8, v.string);
    if (v == .object) {
        if (v.object.get("content")) |cv| {
            if (cv == .array) {
                var out: std.ArrayList(u8) = .empty;
                errdefer out.deinit(a);
                for (cv.array.items) |it| {
                    if (it == .object) {
                        const txt = getStr(it.object, "text");
                        if (txt.len > 0) {
                            if (out.items.len > 0) try out.append(a, '\n');
                            try out.appendSlice(a, txt);
                        }
                    }
                }
                if (out.items.len > 0) return out.toOwnedSlice(a);
                out.deinit(a);
            }
        }
        if (getObj(v.object, "details")) |det| {
            const diff = getStr(det, "diff");
            if (diff.len > 0) return a.dupe(u8, diff);
        }
    }
    return stringifyCompactAlloc(a, v);
}

fn combineToolBodyAlloc(a: Allocator, input_json: []const u8, output_txt: []const u8) ![]u8 {
    if (input_json.len > 0 and output_txt.len > 0) {
        return std.fmt.allocPrint(a, "{s}\n{s}", .{ input_json, output_txt });
    }
    if (input_json.len > 0) return a.dupe(u8, input_json);
    if (output_txt.len > 0) return a.dupe(u8, output_txt);
    return &.{};
}

fn getObj(m: std.json.ObjectMap, k: []const u8) ?std.json.ObjectMap {
    const v = m.get(k) orelse return null;
    return if (v == .object) v.object else null;
}
fn getStr(m: std.json.ObjectMap, k: []const u8) []const u8 {
    const v = m.get(k) orelse return "";
    return if (v == .string) v.string else "";
}
fn getInt(m: std.json.ObjectMap, k: []const u8) i64 {
    const v = m.get(k) orelse return 0;
    return if (v == .integer) v.integer else 0;
}

test "Pi native JSONL RPC protocol handles get_state, message_update, tools, UI request, errors, and agent_end" {
    const a = std.testing.allocator;
    var adapter = try PiAdapter.init(a, "pi");
    defer adapter.deinit();

    const cmd = try adapter.buildPromptCommandWithImagesAlloc("p1", "hello pi", &.{
        .{ .mime_type = "image/png", .base64_data = "AAAA" },
    });
    defer a.free(cmd);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "\"type\":\"prompt\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "\"streamingBehavior\":\"followUp\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "\"images\":[{\"type\":\"image\",\"data\":\"AAAA\",\"mimeType\":\"image/png\"}]") != null);

    const Rec = struct { sid_ok: bool = false, text_n: usize = 0, tool_ok: bool = false, ui_req: bool = false, done: bool = false };
    var rec: Rec = .{};
    const sink: core.TurnSink = .{
        .ctx = &rec,
        .emit_fn = struct {
            fn f(ctx: *anyopaque, ev: core.TurnEvent) void {
                const r: *Rec = @ptrCast(@alignCast(ctx));
                switch (ev.kind) {
                    .session_bound => r.sid_ok = std.mem.eql(u8, ev.id, "/tmp/pi-sess.jsonl"),
                    .text_delta => r.text_n += 1,
                    .tool_end => r.tool_ok = std.mem.indexOf(u8, ev.text, "ok output") != null,
                    .approval_request => r.ui_req = std.mem.eql(u8, ev.title, "confirm"),
                    .completed => r.done = true,
                    else => {},
                }
            }
        }.f,
    };

    try adapter.handleEventLine("{\"id\":\"init\",\"type\":\"response\",\"command\":\"get_state\",\"success\":true,\"data\":{\"sessionFile\":\"/tmp/pi-sess.jsonl\",\"sessionId\":\"s1\"}}", sink);
    try adapter.handleEventLine("{\"type\":\"message_update\",\"assistantMessageEvent\":{\"type\":\"text_delta\",\"delta\":\"hi\"}}", sink);
    try adapter.handleEventLine("{\"type\":\"tool_execution_start\",\"toolCallId\":\"tc1\",\"toolName\":\"bash\",\"args\":{\"command\":\"ls\"}}", sink);
    try adapter.handleEventLine("{\"type\":\"tool_execution_end\",\"toolCallId\":\"tc1\",\"toolName\":\"bash\",\"isError\":false,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ok output\"}]}}", sink);
    try adapter.handleEventLine("{\"type\":\"extension_ui_request\",\"id\":\"u1\",\"method\":\"confirm\",\"message\":\"Proceed?\"}", sink);
    try adapter.handleEventLine("{\"type\":\"agent_end\",\"willRetry\":true}", sink);
    try std.testing.expect(!rec.done);
    try adapter.handleEventLine("{\"type\":\"agent_end\",\"willRetry\":false}", sink);
    try std.testing.expect(rec.sid_ok and rec.tool_ok and rec.ui_req and rec.done);
    try std.testing.expectEqual(@as(usize, 1), rec.text_n);
}

test "Pi prompts wait for settled across intermediate agent ends unless handled" {
    const a = std.testing.allocator;
    var adapter = try PiAdapter.init(a, "pi");
    defer adapter.deinit();
    const cmd = try adapter.buildPromptCommandAlloc("p2", "?");
    defer a.free(cmd);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "\"streamingBehavior\":\"followUp\"") != null);

    var completed: usize = 0;
    const sink: core.TurnSink = .{
        .ctx = &completed,
        .emit_fn = struct {
            fn emit(ctx: *anyopaque, ev: core.TurnEvent) void {
                const count: *usize = @ptrCast(@alignCast(ctx));
                if (ev.kind == .completed) count.* += 1;
            }
        }.emit,
    };
    const response = "{\"type\":\"response\",\"command\":\"prompt\",\"success\":true,\"data\":{\"disposition\":\"";
    inline for (.{ "started", "queued" }) |disposition| {
        completed = 0;
        try adapter.handleEventLine(response ++ disposition ++ "\"}}", sink);
        try adapter.handleEventLine("{\"type\":\"agent_end\",\"willRetry\":false}", sink);
        try std.testing.expectEqual(0, completed);
        try adapter.handleEventLine("{\"type\":\"agent_settled\"}", sink);
        try std.testing.expectEqual(1, completed);
    }
    completed = 0;
    try adapter.handleEventLine(response ++ "handled\"}}", sink);
    try std.testing.expectEqual(1, completed);
}

test "Pi accumulates output and thinking tokens across multi-step tool calls while keeping latest context" {
    const a = std.testing.allocator;
    var adapter = try PiAdapter.init(a, "pi");
    defer adapter.deinit();

    const Rec = struct {
        stream_activities: usize = 0,
        stream_pauses: usize = 0,
        last_usage: ?core.TurnEvent = null,
    };
    var rec: Rec = .{};
    const sink: core.TurnSink = .{
        .ctx = &rec,
        .emit_fn = struct {
            fn f(ctx: *anyopaque, ev: core.TurnEvent) void {
                const r: *Rec = @ptrCast(@alignCast(ctx));
                switch (ev.kind) {
                    .stream_activity => r.stream_activities += 1,
                    .stream_pause => r.stream_pauses += 1,
                    .usage => r.last_usage = ev,
                    else => {},
                }
            }
        }.f,
    };

    // Step 1: thinking + toolcall -> 1500 output tokens (already includes 1400 reasoning), 200k context.
    try adapter.handleEventLine("{\"type\":\"agent_start\"}", sink);
    try adapter.handleEventLine("{\"type\":\"message_start\",\"message\":{\"role\":\"assistant\"}}", sink);
    try adapter.handleEventLine("{\"type\":\"message_update\",\"assistantMessageEvent\":{\"type\":\"thinking_start\"}}", sink);
    try adapter.handleEventLine("{\"type\":\"message_update\",\"assistantMessageEvent\":{\"type\":\"thinking_delta\",\"delta\":\"analyzing...\"}}", sink);
    try adapter.handleEventLine("{\"type\":\"message_update\",\"assistantMessageEvent\":{\"type\":\"thinking_end\",\"content\":\"analyzing...\"}}", sink);
    try adapter.handleEventLine("{\"type\":\"message_update\",\"assistantMessageEvent\":{\"type\":\"toolcall_start\",\"id\":\"tc1\",\"toolName\":\"bash\"}}", sink);
    try adapter.handleEventLine("{\"type\":\"message_update\",\"assistantMessageEvent\":{\"type\":\"toolcall_delta\",\"delta\":\"{\\\"cmd\\\":\\\"ls\\\"}\"}}", sink);
    try adapter.handleEventLine("{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\",\"stopReason\":\"toolUse\",\"usage\":{\"input\":2000,\"cacheRead\":196500,\"cacheWrite\":0,\"output\":1500,\"reasoning\":1400,\"totalTokens\":200000}}}", sink);
    try adapter.handleEventLine("{\"type\":\"tool_execution_start\",\"toolCallId\":\"tc1\",\"toolName\":\"bash\",\"args\":{\"cmd\":\"ls\"}}", sink);

    const usage1 = rec.last_usage.?;
    try std.testing.expectEqual(@as(i64, 1500), usage1.output_tokens);
    try std.testing.expectEqual(@as(i64, 200000), usage1.context_tokens);
    try std.testing.expect(rec.stream_activities >= 3);
    try std.testing.expect(rec.stream_pauses >= 2);

    // Step 2: short trailing step -> 81 output tokens, 220.9k context.
    // Cumulative output must be 1500 + 81 = 1581 (never overwritten to 81!), while context stays latest 220900.
    try adapter.handleEventLine("{\"type\":\"message_start\",\"message\":{\"role\":\"assistant\"}}", sink);
    try adapter.handleEventLine("{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\",\"stopReason\":\"stop\",\"usage\":{\"input\":3200,\"cacheRead\":217619,\"cacheWrite\":0,\"output\":81,\"reasoning\":40,\"totalTokens\":220900}}}", sink);

    const usage2 = rec.last_usage.?;
    try std.testing.expectEqual(@as(i64, 1581), usage2.output_tokens);
    try std.testing.expectEqual(@as(i64, 5200), usage2.input_tokens);
    try std.testing.expectEqual(@as(i64, 414119), usage2.cache_read_tokens);
    try std.testing.expectEqual(@as(i64, 420900), usage2.total_tokens);
    try std.testing.expectEqual(@as(i64, 220900), usage2.context_tokens);

    // Separate reasoning field excluded from output (sum fits totalTokens): must add output + reasoning.
    try adapter.handleEventLine("{\"type\":\"agent_start\"}", sink);
    try adapter.handleEventLine("{\"type\":\"message_start\",\"message\":{\"role\":\"assistant\"}}", sink);
    try adapter.handleEventLine("{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\",\"stopReason\":\"stop\",\"usage\":{\"input\":1000,\"cacheRead\":0,\"cacheWrite\":0,\"output\":80,\"reasoning\":500,\"totalTokens\":1580}}}", sink);
    const usage3 = rec.last_usage.?;
    try std.testing.expectEqual(@as(i64, 580), usage3.output_tokens);
    try std.testing.expectEqual(@as(i64, 1580), usage3.context_tokens);
}
