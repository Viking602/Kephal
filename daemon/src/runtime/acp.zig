//! Standalone ACP adapter for AGY.
const std = @import("std");
const shared = @import("shared");
const core = @import("core.zig");
const Allocator = std.mem.Allocator;

pub const runtime_id = "agy";

const ToolState = struct {
    name: []u8 = &.{},
    title: []u8 = &.{},
    kind: []u8 = &.{},
    status: []u8 = &.{},
    input: []u8 = &.{},
    output: []u8 = &.{},
    err_text: []u8 = &.{},
    exit_code: ?i32 = null,
    is_plan: bool = false,
    invocation_seen: bool = false,

    fn deinit(self: *ToolState, a: Allocator) void {
        if (self.name.len > 0) a.free(self.name);
        if (self.title.len > 0) a.free(self.title);
        if (self.kind.len > 0) a.free(self.kind);
        if (self.status.len > 0) a.free(self.status);
        if (self.input.len > 0) a.free(self.input);
        if (self.output.len > 0) a.free(self.output);
        if (self.err_text.len > 0) a.free(self.err_text);
        self.* = .{};
    }

    fn replaceField(a: Allocator, slot: *[]u8, val: []const u8) void {
        const trimmed = std.mem.trim(u8, val, " \t\r\n");
        if (trimmed.len == 0) return;
        const copy = a.dupe(u8, trimmed) catch return;
        if (slot.*.len > 0) a.free(slot.*);
        slot.* = copy;
    }

    fn replaceOwned(a: Allocator, slot: *[]u8, owned: []u8) void {
        if (owned.len == 0) return;
        if (slot.*.len > 0) a.free(slot.*);
        slot.* = owned;
    }
};

pub const AcpAdapter = struct {
    allocator: Allocator,
    executable: []u8,
    pool: core.ProcessPool,
    approvals: core.ApprovalGate = .{},
    tools: std.StringHashMapUnmanaged(ToolState) = .empty,
    // The tools map owns the IDs and the latest arguments. The transcript
    // supplies child IDs in launch order, excluding rejected launches.
    pending_invocations: std.ArrayList([]const u8) = .empty,

    pub fn init(a: Allocator, exe: []const u8) !AcpAdapter {
        return .{
            .allocator = a,
            .executable = try a.dupe(u8, if (exe.len > 0) exe else "agy"),
            .pool = .{ .allocator = a },
        };
    }

    pub fn deinit(self: *AcpAdapter) void {
        self.resetTurnState();
        self.pending_invocations.deinit(self.allocator);
        self.tools.deinit(self.allocator);
        self.pool.deinit();
        self.approvals.deinit(self.allocator);
        self.allocator.free(self.executable);
    }

    pub fn resetTurnState(self: *AcpAdapter) void {
        self.pending_invocations.clearRetainingCapacity();
        var it = self.tools.iterator();
        while (it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            kv.value_ptr.deinit(self.allocator);
        }
        self.tools.clearRetainingCapacity();
    }

    pub fn awaitingChild(self: *const AcpAdapter) bool {
        return self.pending_invocations.items.len > 0;
    }

    /// Both slices are valid until the next tool update or turn reset.
    pub fn takeInvocation(self: *AcpAdapter) ?struct { tool_id: []const u8, input_json: []const u8 } {
        if (!self.awaitingChild()) return null;
        const id = self.pending_invocations.orderedRemove(0);
        return .{ .tool_id = id, .input_json = self.tools.get(id).?.input };
    }

    fn trackInvocation(self: *AcpAdapter, id: []const u8, tool: *ToolState, status: []const u8) void {
        if (!tool.invocation_seen and !std.ascii.eqlIgnoreCase(tool.name, "invoke_subagent")) return;
        if (std.mem.eql(u8, status, "failed") or std.mem.eql(u8, status, "interrupted")) {
            for (self.pending_invocations.items, 0..) |pending, i| {
                if (std.mem.eql(u8, pending, id)) {
                    _ = self.pending_invocations.orderedRemove(i);
                    break;
                }
            }
        } else if (!tool.invocation_seen) {
            self.pending_invocations.append(self.allocator, id) catch return;
        }
        tool.invocation_seen = true;
    }

    pub fn buildPromptRequestAlloc(self: *const AcpAdapter, id: i64, session_id: []const u8, prompt: []const u8) ![]u8 {
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(self.allocator);
        var f = true;
        try rb.beginObject(self.allocator);
        try rb.fieldString(self.allocator, &f, "jsonrpc", "2.0");
        try rb.fieldInt(self.allocator, &f, "id", id);
        try rb.fieldString(self.allocator, &f, "method", "session/prompt");
        try rb.fieldKey(self.allocator, &f, "params");
        var pf = true;
        try rb.beginObject(self.allocator);
        try rb.fieldString(self.allocator, &pf, "sessionId", session_id);
        try rb.fieldKey(self.allocator, &pf, "prompt");
        try rb.appendRaw(self.allocator, "[{\"type\":\"text\",\"text\":");
        try rb.appendQuoted(self.allocator, prompt);
        try rb.appendRaw(self.allocator, "}]");
        try rb.endObject(self.allocator);
        try rb.endObject(self.allocator);
        return rb.buf.toOwnedSlice(self.allocator);
    }

    /// Parse ACP `session/update` and `session/request_permission` messages with full AGY fidelity.
    pub fn handleAcpLine(self: *AcpAdapter, line: []const u8, sink: core.TurnSink) !void {
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, line, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const method = getStr(obj, "method");
        const params = getObj(obj, "params") orelse return;

        if (std.mem.eql(u8, method, "session/update")) {
            const upd = getObj(params, "update") orelse return;
            const kind = getStr(upd, "sessionUpdate");
            if (std.mem.eql(u8, kind, "agent_message_chunk")) {
                const content = getObj(upd, "content") orelse return;
                sink.emit(.{ .kind = .text_delta, .text = getStr(content, "text") });
            } else if (std.mem.eql(u8, kind, "agent_thought_chunk")) {
                const content = getObj(upd, "content") orelse return;
                sink.emit(.{ .kind = .reasoning_delta, .text = getStr(content, "text") });
            } else if (std.mem.eql(u8, kind, "tool_call") or std.mem.eql(u8, kind, "tool_call_update")) {
                self.handleToolUpdate(upd, sink);
            } else if (std.mem.eql(u8, kind, "plan")) {
                self.handlePlanUpdate(upd, sink);
            } else if (std.mem.eql(u8, kind, "usage_update")) {
                if (extractUsageEvent(upd)) |uev| sink.emit(uev);
                if (getObj(upd, "usage")) |uobj| {
                    if (extractUsageEvent(uobj)) |uev| sink.emit(uev);
                }
                if (getObj(upd, "usageMetadata")) |mobj| {
                    if (extractUsageEvent(mobj)) |uev| sink.emit(uev);
                }
                if (getObj(upd, "_meta")) |meta| {
                    if (extractUsageEvent(meta)) |uev| sink.emit(uev);
                    if (getObj(meta, "usage")) |mu| {
                        if (extractUsageEvent(mu)) |uev| sink.emit(uev);
                    }
                }
            }
        } else if (std.mem.eql(u8, method, "session/request_permission")) {
            const tc = getObj(params, "toolCall");
            sink.emit(.{
                .kind = .approval_request,
                .id = if (tc) |t| getStr(t, "toolCallId") else "",
                .title = if (tc) |t| firstNonEmpty(getStr(t, "name"), getStr(t, "title")) else "permission",
            });
        }
    }

    fn handlePlanUpdate(self: *AcpAdapter, upd: std.json.ObjectMap, sink: core.TurnSink) void {
        const a = self.allocator;
        const plan_val = upd.get("entries") orelse upd.get("steps") orelse upd.get("plan") orelse return;
        if (plan_val != .array or plan_val.array.items.len == 0) return;
        const plan_json = buildPlanJsonAlloc(a, plan_val.array.items) catch return;
        defer a.free(plan_json);
        sink.emit(.{
            .kind = .plan_update,
            .id = "agy-plan",
            .title = "Plan",
            .text = plan_json,
            .status = inferPlanStatus(plan_val.array.items),
            .replace = true,
        });
    }

    fn handleToolUpdate(self: *AcpAdapter, upd: std.json.ObjectMap, sink: core.TurnSink) void {
        const a = self.allocator;
        const raw_id = std.mem.trim(u8, getStr(upd, "toolCallId"), " \t\r\n");
        if (raw_id.len == 0) return;

        const gop = self.tools.getOrPut(a, raw_id) catch return;
        const existed = gop.found_existing;
        if (!existed) {
            const key_dup = a.dupe(u8, raw_id) catch {
                _ = self.tools.remove(raw_id);
                return;
            };
            gop.key_ptr.* = key_dup;
            gop.value_ptr.* = .{};
        }
        const st = gop.value_ptr;

        // Extract name from top-level `name` or `_meta.{toolName,name}` when present.
        var name_str = getStr(upd, "name");
        if (name_str.len == 0) {
            if (getObj(upd, "_meta")) |meta| {
                name_str = firstNonEmpty(getStr(meta, "toolName"), getStr(meta, "name"));
            }
        }
        ToolState.replaceField(a, &st.name, name_str);
        ToolState.replaceField(a, &st.title, getStr(upd, "title"));
        ToolState.replaceField(a, &st.kind, getStr(upd, "kind"));
        ToolState.replaceField(a, &st.status, getStr(upd, "status"));

        // Merge tool arguments (`rawInput`, fallback `args`, fallback ACP `locations`).
        if (upd.get("rawInput")) |ri| {
            if (compactJsonValueAlloc(a, ri) catch null) |compact| {
                if (compact.len > 0) ToolState.replaceOwned(a, &st.input, compact);
            }
        } else if (st.input.len == 0) {
            if (upd.get("args")) |av| {
                if (compactJsonValueAlloc(a, av) catch null) |compact| {
                    if (compact.len > 0) ToolState.replaceOwned(a, &st.input, compact);
                }
            }
        }
        if (st.input.len == 0) {
            if (locationsJsonAlloc(a, upd.get("locations"))) |loc_json| {
                if (loc_json.len > 0) ToolState.replaceOwned(a, &st.input, loc_json);
            }
        }

        // Decode `rawOutput` (`output`/`stdout`/`result`/`content`/`text`, `error`/`stderr`, `exit_code`/`exitCode`).
        if (upd.get("rawOutput")) |ro| {
            const dec = decodeRawOutputAlloc(a, ro);
            if (dec.output.len > 0) ToolState.replaceOwned(a, &st.output, dec.output);
            if (dec.err_text.len > 0) ToolState.replaceOwned(a, &st.err_text, dec.err_text);
            if (dec.exit_code) |ec| st.exit_code = ec;
        }

        // Decode ACP `content` blocks (text blocks and unified diff blocks).
        if (upd.get("content")) |cv| {
            const dec = decodeToolContentAlloc(a, cv);
            if (dec.text.len > 0) {
                if (st.output.len == 0) {
                    ToolState.replaceOwned(a, &st.output, dec.text);
                } else if (dec.has_diff and std.mem.indexOf(u8, st.output, "\n@@ ") == null) {
                    const merged = std.fmt.allocPrint(a, "{s}\n{s}", .{ st.output, dec.text }) catch null;
                    a.free(dec.text);
                    if (merged) |m| ToolState.replaceOwned(a, &st.output, m);
                } else {
                    a.free(dec.text);
                }
            }
        }

        // Route plan-tool updates (e.g. `update_steps`) into the top plan card rather than tool rows.
        const candidate_name = firstNonEmpty(st.name, st.title);
        if (st.is_plan or isPlanToolName(candidate_name)) {
            st.is_plan = true;
            if (extractPlanFromInputAlloc(a, upd.get("rawInput") orelse upd.get("args"))) |plan_info| {
                defer a.free(plan_info.json);
                sink.emit(.{
                    .kind = .plan_update,
                    .id = "agy-plan",
                    .title = "Plan",
                    .text = plan_info.json,
                    .status = plan_info.status,
                    .replace = true,
                });
            }
            return;
        }

        const emit_title = formatToolTitleAlloc(a, st) catch return;
        defer a.free(emit_title);
        const body = formatToolBodyAlloc(a, st) catch return;
        defer a.free(body);

        const mapped_status = normalizeToolStatus(st.status, st.exit_code);
        self.trackInvocation(gop.key_ptr.*, st, mapped_status);
        const is_done = std.mem.eql(u8, mapped_status, "completed") or
            std.mem.eql(u8, mapped_status, "failed") or
            std.mem.eql(u8, mapped_status, "interrupted");

        sink.emit(.{
            .kind = if (is_done) .tool_end else if (existed) .tool_update else .tool_start,
            .id = gop.key_ptr.*,
            .title = emit_title,
            .text = body,
            .status = mapped_status,
            .replace = true,
            .exit_code = st.exit_code,
        });
    }
};

fn normalizeToolStatus(raw: []const u8, exit_code: ?i32) []const u8 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(s, "completed")) {
        if (exit_code) |ec| {
            if (ec != 0) return "failed";
        }
        return "completed";
    }
    if (std.ascii.eqlIgnoreCase(s, "failed") or std.ascii.eqlIgnoreCase(s, "error")) return "failed";
    if (std.ascii.eqlIgnoreCase(s, "cancelled") or std.ascii.eqlIgnoreCase(s, "canceled")) return "interrupted";
    return "inProgress";
}

fn canonicalKindTitle(kind: []const u8) []const u8 {
    const k = std.mem.trim(u8, kind, " \t\r\n");
    if (k.len == 0) return "";
    if (std.ascii.eqlIgnoreCase(k, "read")) return "read";
    if (std.ascii.eqlIgnoreCase(k, "edit") or std.ascii.eqlIgnoreCase(k, "move")) return "edit";
    if (std.ascii.eqlIgnoreCase(k, "delete")) return "delete_file";
    if (std.ascii.eqlIgnoreCase(k, "execute")) return "shell";
    if (std.ascii.eqlIgnoreCase(k, "search")) return "search";
    if (std.ascii.eqlIgnoreCase(k, "fetch")) return "fetch_url";
    if (std.ascii.eqlIgnoreCase(k, "think")) return "thinking";
    return "";
}

fn firstLine(s: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    const end = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
    return std.mem.trim(u8, trimmed[0..end], " \t\r\n");
}

fn formatToolTitleAlloc(a: Allocator, st: *const ToolState) ![]u8 {
    const hint = firstLine(st.title);
    if (st.name.len > 0) {
        if (st.input.len == 0 and hint.len > 0 and !std.ascii.eqlIgnoreCase(hint, st.name)) {
            return std.fmt.allocPrint(a, "{s} · {s}", .{ st.name, hint });
        }
        return a.dupe(u8, st.name);
    }
    // Keep a bare ACP kind verbatim. An empty title lets the executor retain the row name.
    if (hint.len == 0) return a.dupe(u8, st.kind);
    const prefix = canonicalKindTitle(st.kind);
    if (prefix.len > 0 and !std.ascii.eqlIgnoreCase(hint, prefix)) {
        return std.fmt.allocPrint(a, "{s} · {s}", .{ prefix, hint });
    }
    return a.dupe(u8, hint);
}

fn formatToolBodyAlloc(a: Allocator, st: *const ToolState) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    if (st.input.len > 0) {
        try out.appendSlice(a, st.input);
    }
    if (st.output.len > 0) {
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, st.output);
    }
    if (st.err_text.len > 0 and std.mem.indexOf(u8, st.output, st.err_text) == null) {
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, st.err_text);
    }
    return out.toOwnedSlice(a);
}

fn compactJsonValueAlloc(a: Allocator, v: std.json.Value) ![]u8 {
    if (v == .null) return &.{};
    if (v == .object and v.object.count() == 0) return &.{};
    const s = try std.json.Stringify.valueAlloc(a, v, .{});
    if (std.mem.eql(u8, s, "null") or std.mem.eql(u8, s, "{}")) {
        a.free(s);
        return &.{};
    }
    return s;
}

fn locationsJsonAlloc(a: Allocator, opt_val: ?std.json.Value) ?[]u8 {
    const val = opt_val orelse return null;
    if (val != .array or val.array.items.len == 0) return null;
    for (val.array.items) |item| {
        if (item != .object) continue;
        const path = std.mem.trim(u8, getStr(item.object, "path"), " \t\r\n");
        if (path.len == 0) continue;
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        rb.beginObject(a) catch return null;
        rb.fieldString(a, &f, "path", path) catch return null;
        if (item.object.get("line")) |lv| {
            if (lv == .integer and lv.integer > 0) {
                rb.fieldInt(a, &f, "line", lv.integer) catch return null;
            }
        }
        rb.endObject(a) catch return null;
        return rb.buf.toOwnedSlice(a) catch null;
    }
    return null;
}

const DecodedRawOutput = struct {
    output: []u8 = &.{},
    err_text: []u8 = &.{},
    exit_code: ?i32 = null,
};

fn valueToTextAlloc(a: Allocator, v: std.json.Value) []u8 {
    return switch (v) {
        .string => |s| if (s.len > 0) (a.dupe(u8, s) catch @as([]u8, &.{})) else @as([]u8, &.{}),
        .null => @as([]u8, &.{}),
        else => compactJsonValueAlloc(a, v) catch @as([]u8, &.{}),
    };
}

fn decodeRawOutputAlloc(a: Allocator, val: std.json.Value) DecodedRawOutput {
    if (val == .null) return .{};
    if (val == .string) {
        return .{ .output = if (val.string.len > 0) (a.dupe(u8, val.string) catch @as([]u8, &.{})) else @as([]u8, &.{}) };
    }
    if (val == .object) {
        const m = val.object;
        var res: DecodedRawOutput = .{};
        var known = false;
        for ([_][]const u8{ "output", "stdout", "result", "content", "text" }) |k| {
            if (m.get(k)) |v| {
                known = true;
                const txt = valueToTextAlloc(a, v);
                if (txt.len > 0) {
                    res.output = txt;
                    break;
                }
            }
        }
        for ([_][]const u8{ "error", "stderr" }) |k| {
            if (m.get(k)) |v| {
                known = true;
                const txt = valueToTextAlloc(a, v);
                if (txt.len > 0) {
                    res.err_text = txt;
                    break;
                }
            }
        }
        for ([_][]const u8{ "exit_code", "exitCode" }) |k| {
            if (m.get(k)) |v| {
                if (v == .integer) {
                    known = true;
                    res.exit_code = @intCast(std.math.clamp(v.integer, std.math.minInt(i32), std.math.maxInt(i32)));
                }
                break;
            }
        }
        if (!known) {
            res.output = compactJsonValueAlloc(a, val) catch @as([]u8, &.{});
        }
        return res;
    }
    return .{ .output = compactJsonValueAlloc(a, val) catch @as([]u8, &.{}) };
}

const DecodedContent = struct {
    text: []u8 = &.{},
    has_diff: bool = false,
};

fn decodeContentItem(a: Allocator, item: std.json.Value, out: *std.ArrayList(u8), has_diff: *bool) void {
    if (item != .object) return;
    const obj = item.object;
    const ctype = getStr(obj, "type");
    if (std.mem.eql(u8, ctype, "content")) {
        const txt = blk: {
            if (getObj(obj, "content")) |inner| {
                const direct = getStr(inner, "text");
                if (direct.len > 0) break :blk direct;
                if (getObj(inner, "resource")) |res| {
                    break :blk firstNonEmpty(getStr(res, "text"), getStr(res, "uri"));
                }
            }
            break :blk getStr(obj, "text");
        };
        if (txt.len > 0) {
            if (out.items.len > 0) out.append(a, '\n') catch {};
            out.appendSlice(a, txt) catch {};
        }
    } else if (std.mem.eql(u8, ctype, "text")) {
        const txt = getStr(obj, "text");
        if (txt.len > 0) {
            if (out.items.len > 0) out.append(a, '\n') catch {};
            out.appendSlice(a, txt) catch {};
        }
    } else if (std.mem.eql(u8, ctype, "resource")) {
        const txt = if (getObj(obj, "resource")) |res|
            firstNonEmpty(getStr(res, "text"), getStr(res, "uri"))
        else
            firstNonEmpty(getStr(obj, "text"), getStr(obj, "uri"));
        if (txt.len > 0) {
            if (out.items.len > 0) out.append(a, '\n') catch {};
            out.appendSlice(a, txt) catch {};
        }
    } else if (std.mem.eql(u8, ctype, "diff")) {
        const path = getStr(obj, "path");
        const old_txt = getStr(obj, "oldText");
        const new_txt = getStr(obj, "newText");
        const diff_txt = simpleUnifiedDiffAlloc(a, path, old_txt, new_txt) catch return;
        defer a.free(diff_txt);
        if (diff_txt.len > 0) {
            if (out.items.len > 0) out.append(a, '\n') catch {};
            out.appendSlice(a, diff_txt) catch {};
            has_diff.* = true;
        }
    }
}

fn decodeToolContentAlloc(a: Allocator, val: std.json.Value) DecodedContent {
    if (val == .null) return .{};
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var has_diff = false;
    if (val == .array) {
        for (val.array.items) |item| decodeContentItem(a, item, &out, &has_diff);
    } else if (val == .object) {
        decodeContentItem(a, val, &out, &has_diff);
    }
    return .{
        .text = out.toOwnedSlice(a) catch @as([]u8, &.{}),
        .has_diff = has_diff,
    };
}

fn splitLinesAlloc(a: Allocator, s: []const u8) ![]const []const u8 {
    if (s.len == 0) return &.{};
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(a);
    const trimmed = if (s[s.len - 1] == '\n') s[0 .. s.len - 1] else s;
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    while (it.next()) |line| {
        try list.append(a, std.mem.trimEnd(u8, line, "\r"));
    }
    return list.toOwnedSlice(a);
}

fn simpleUnifiedDiffAlloc(a: Allocator, path: []const u8, old_text: []const u8, new_text: []const u8) ![]u8 {
    if (std.mem.eql(u8, old_text, new_text)) return &.{};
    const old_lines = try splitLinesAlloc(a, old_text);
    defer if (old_lines.len > 0) a.free(old_lines);
    const new_lines = try splitLinesAlloc(a, new_text);
    defer if (new_lines.len > 0) a.free(new_lines);

    var pre: usize = 0;
    while (pre < old_lines.len and pre < new_lines.len and std.mem.eql(u8, old_lines[pre], new_lines[pre])) : (pre += 1) {}
    var suf: usize = 0;
    while (suf < old_lines.len - pre and suf < new_lines.len - pre and
        std.mem.eql(u8, old_lines[old_lines.len - 1 - suf], new_lines[new_lines.len - 1 - suf])) : (suf += 1)
    {}

    const old_mid = old_lines[pre .. old_lines.len - suf];
    const new_mid = new_lines[pre .. new_lines.len - suf];

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const display_path = if (path.len > 0) path else "file";
    if (old_text.len == 0) {
        try out.print(a, "--- /dev/null\n+++ b/{s}\n@@ -{d},{d} +{d},{d} @@\n", .{
            display_path, pre + 1, old_mid.len, pre + 1, new_mid.len,
        });
    } else {
        try out.print(a, "--- a/{s}\n+++ b/{s}\n@@ -{d},{d} +{d},{d} @@\n", .{
            display_path, display_path, pre + 1, old_mid.len, pre + 1, new_mid.len,
        });
    }
    for (old_mid) |l| {
        try out.append(a, '-');
        try out.appendSlice(a, l);
        try out.append(a, '\n');
    }
    for (new_mid) |l| {
        try out.append(a, '+');
        try out.appendSlice(a, l);
        try out.append(a, '\n');
    }
    if (out.items.len > 0 and out.items[out.items.len - 1] == '\n') {
        out.items.len -= 1;
    }
    return out.toOwnedSlice(a);
}

fn isPlanToolName(name: []const u8) bool {
    const n = std.mem.trim(u8, name, " \t\r\n");
    return std.ascii.eqlIgnoreCase(n, "update_steps") or
        std.ascii.eqlIgnoreCase(n, "update_plan") or
        std.ascii.eqlIgnoreCase(n, "todo_write") or
        std.ascii.eqlIgnoreCase(n, "write_todos");
}

fn inferPlanStatus(items: []const std.json.Value) []const u8 {
    var all_done = items.len > 0;
    for (items) |it| {
        if (it != .object) continue;
        const st = getStr(it.object, "status");
        if (!std.ascii.eqlIgnoreCase(st, "completed") and
            !std.ascii.eqlIgnoreCase(st, "done") and
            !std.ascii.eqlIgnoreCase(st, "skipped") and
            !std.ascii.eqlIgnoreCase(st, "failed"))
        {
            all_done = false;
            break;
        }
    }
    return if (all_done) "completed" else "inProgress";
}

fn buildPlanJsonAlloc(a: Allocator, items: []const std.json.Value) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.appendRaw(a, "{\"steps\":[");
    var first = true;
    for (items) |it| {
        if (it != .object) continue;
        const text = firstNonEmpty(
            firstNonEmpty(getStr(it.object, "title"), getStr(it.object, "step")),
            firstNonEmpty(getStr(it.object, "content"), getStr(it.object, "text")),
        );
        if (text.len == 0) continue;
        if (!first) try rb.appendRaw(a, ",");
        first = false;
        const raw_st = getStr(it.object, "status");
        const st: []const u8 = if (std.ascii.eqlIgnoreCase(raw_st, "done") or std.ascii.eqlIgnoreCase(raw_st, "completed"))
            "completed"
        else if (std.ascii.eqlIgnoreCase(raw_st, "in_progress") or std.ascii.eqlIgnoreCase(raw_st, "inProgress"))
            "inProgress"
        else if (std.ascii.eqlIgnoreCase(raw_st, "failed"))
            "failed"
        else if (std.ascii.eqlIgnoreCase(raw_st, "skipped"))
            "skipped"
        else
            "pending";
        var sf = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &sf, "step", text);
        try rb.fieldString(a, &sf, "status", st);
        try rb.endObject(a);
    }
    try rb.appendRaw(a, "]}");
    return rb.buf.toOwnedSlice(a);
}

fn extractPlanFromInputAlloc(a: Allocator, opt_val: ?std.json.Value) ?struct { json: []u8, status: []const u8 } {
    const val = opt_val orelse return null;
    if (val != .object) return null;
    const arr = val.object.get("steps") orelse val.object.get("plan") orelse val.object.get("todos") orelse val.object.get("entries") orelse return null;
    if (arr != .array or arr.array.items.len == 0) return null;
    const json = buildPlanJsonAlloc(a, arr.array.items) catch return null;
    return .{ .json = json, .status = inferPlanStatus(arr.array.items) };
}

fn firstNonEmpty(a_s: []const u8, b_s: []const u8) []const u8 {
    if (std.mem.trim(u8, a_s, " \t\r\n").len > 0) return a_s;
    return b_s;
}

fn getObj(m: std.json.ObjectMap, k: []const u8) ?std.json.ObjectMap {
    const v = m.get(k) orelse return null;
    return if (v == .object) v.object else null;
}
const getStr = @import("shared").fields.string;
fn getIntAny(m: std.json.ObjectMap, keys: []const []const u8) i64 {
    for (keys) |k| {
        const v = getInt(m, k);
        if (v > 0) return v;
    }
    return 0;
}

/// Extract a normalized `.usage` TurnEvent from an ACP `usage_update` or `session/prompt` `result.usage` object.
pub fn extractUsageEvent(u: std.json.ObjectMap) ?core.TurnEvent {
    const raw_in = getIntAny(u, &.{ "inputTokens", "input_tokens", "promptTokens", "prompt_tokens", "promptTokenCount" });
    const raw_out = getIntAny(u, &.{ "outputTokens", "output_tokens", "completionTokens", "completion_tokens", "candidatesTokenCount" });
    const thought = getIntAny(u, &.{ "thoughtTokens", "thought_tokens", "reasoningTokens", "reasoning_tokens", "thoughtsTokenCount" });
    const cache_read = getIntAny(u, &.{ "cachedReadTokens", "cacheReadTokens", "cache_read_tokens", "cachedInputTokens", "cached_input_tokens", "cache_read_input_tokens", "cachedContentTokenCount" });
    const cache_write = getIntAny(u, &.{ "cachedWriteTokens", "cacheWriteTokens", "cache_write_tokens", "cache_creation_input_tokens" });
    const raw_total = getIntAny(u, &.{ "totalTokens", "total_tokens", "totalTokenCount" });
    const ctx_tok = getIntAny(u, &.{ "used", "contextTokens", "context_tokens" });
    const ctx_win = getIntAny(u, &.{ "size", "contextWindow", "context_window", "maxContextTokens", "max_context_tokens" });

    // Some providers include cached tokens inside `inputTokens` or report thought tokens separately from `outputTokens`.
    var uncached_in = raw_in;
    var out_tok = if (raw_out > 0 and thought > 0 and raw_total > 0 and (raw_in +| raw_out +| thought) <= raw_total)
        raw_out +| thought
    else
        @max(raw_out, thought);
    if (cache_read > 0 and raw_total > 0 and (raw_in + cache_read + cache_write + out_tok) > raw_total and uncached_in >= cache_read) {
        uncached_in -= cache_read;
    }
    if (cache_write > 0 and raw_total > 0 and (uncached_in + cache_read + cache_write + out_tok) > raw_total and uncached_in >= cache_write) {
        uncached_in -= cache_write;
    }
    if (raw_out > 0 and thought > 0 and out_tok == @max(raw_out, thought) and raw_total > 0 and (uncached_in +| cache_read +| cache_write +| raw_out +| thought) <= raw_total) {
        out_tok = raw_out +| thought;
    }
    const sum_tok = uncached_in + cache_read + cache_write + out_tok;
    const total = if (raw_total > 0) @max(raw_total, sum_tok) else sum_tok;
    const has_tokens = total > 0 or uncached_in > 0 or out_tok > 0 or cache_read > 0 or cache_write > 0;
    if (!has_tokens and ctx_tok == 0 and ctx_win == 0) return null;

    return .{
        .kind = .usage,
        .input_tokens = uncached_in,
        .output_tokens = out_tok,
        .cache_read_tokens = cache_read,
        .cache_write_tokens = cache_write,
        .total_tokens = total,
        .cache_known = has_tokens,
        .context_tokens = ctx_tok,
        .context_window = ctx_win,
    };
}

fn getInt(m: std.json.ObjectMap, k: []const u8) i64 {
    const v = m.get(k) orelse return 0;
    return switch (v) {
        .integer => |n| n,
        .float => |fl| @intFromFloat(fl),
        else => 0,
    };
}

test "Standalone fallback ACP protocol handles AGY thought, message, tool details, diffs, plan, usage, and permission updates" {
    const a = std.testing.allocator;
    var adapter = try AcpAdapter.init(a, "agy");
    defer adapter.deinit();

    const p = try adapter.buildPromptRequestAlloc(3, "acp-s1", "audit");
    defer a.free(p);
    try std.testing.expect(std.mem.indexOf(u8, p, "\"method\":\"session/prompt\"") != null);

    const Rec = struct {
        a: Allocator,
        thoughts: usize = 0,
        msgs: usize = 0,
        tools: usize = 0,
        perms: usize = 0,
        plans: usize = 0,
        ctx_tokens: i64 = 0,
        ctx_window: i64 = 0,
        last_title: []u8 = &.{},
        last_text: []u8 = &.{},
        last_status: []u8 = &.{},
        last_exit: ?i32 = null,
        last_replace: bool = false,
        fn deinit(self: *@This()) void {
            if (self.last_title.len > 0) self.a.free(self.last_title);
            if (self.last_text.len > 0) self.a.free(self.last_text);
            if (self.last_status.len > 0) self.a.free(self.last_status);
        }
        fn save(self: *@This(), ev: core.TurnEvent) void {
            if (self.last_title.len > 0) self.a.free(self.last_title);
            if (self.last_text.len > 0) self.a.free(self.last_text);
            if (self.last_status.len > 0) self.a.free(self.last_status);
            self.last_title = self.a.dupe(u8, ev.title) catch &.{};
            self.last_text = self.a.dupe(u8, ev.text) catch &.{};
            self.last_status = self.a.dupe(u8, ev.status) catch &.{};
            self.last_exit = ev.exit_code;
            self.last_replace = ev.replace;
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
                    .reasoning_delta => r.thoughts += 1,
                    .text_delta => r.msgs += 1,
                    .tool_start, .tool_update, .tool_end => {
                        r.tools += 1;
                        r.save(ev);
                    },
                    .plan_update => {
                        r.plans += 1;
                        r.save(ev);
                    },
                    .usage => {
                        r.ctx_tokens = ev.context_tokens;
                        r.ctx_window = ev.context_window;
                    },
                    .approval_request => r.perms += 1,
                    else => {},
                }
            }
        }.f,
    };

    try adapter.handleAcpLine("{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"text\":\"hmm\"}}}}", sink);
    try adapter.handleAcpLine("{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"text\":\"ans\"}}}}", sink);
    // 1. Named AGY tool with rawInput -> tool_call_update with rawOutput + exit_code merges input & output.
    try adapter.handleAcpLine("{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"c1\",\"name\":\"run_command\",\"kind\":\"execute\",\"title\":\"git status\",\"status\":\"in_progress\",\"rawInput\":{\"CommandLine\":\"git status\"}}}}", sink);
    try std.testing.expectEqualStrings("run_command", rec.last_title);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_text, "\"CommandLine\":\"git status\"") != null);
    try std.testing.expectEqualStrings("inProgress", rec.last_status);

    try adapter.handleAcpLine("{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"c1\",\"status\":\"completed\",\"rawOutput\":{\"output\":\"clean\\n\",\"exit_code\":0}}}}", sink);
    try std.testing.expectEqualStrings("run_command", rec.last_title);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_text, "\"CommandLine\":\"git status\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_text, "clean") != null);
    try std.testing.expectEqual(@as(?i32, 0), rec.last_exit);
    try std.testing.expectEqualStrings("completed", rec.last_status);
    try std.testing.expect(rec.last_replace);

    // 2. Unnamed ACP tool (e.g. kind="read" + title="File /D:/app.zig" + locations) preserves kind prefix & path.
    try adapter.handleAcpLine("{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"c2\",\"kind\":\"read\",\"title\":\"File /D:/app.zig\",\"status\":\"in_progress\",\"locations\":[{\"path\":\"D:/app.zig\",\"line\":12}]}}}", sink);
    try std.testing.expectEqualStrings("read · File /D:/app.zig", rec.last_title);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_text, "\"path\":\"D:/app.zig\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_text, "\"line\":12") != null);

    // 3. Edit diff content produces unified diff hunks.
    try adapter.handleAcpLine("{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"c3\",\"name\":\"edit_file\",\"kind\":\"edit\",\"title\":\"Edit main.zig\",\"status\":\"completed\",\"rawInput\":{\"Path\":\"src/main.zig\"},\"content\":[{\"type\":\"diff\",\"path\":\"src/main.zig\",\"oldText\":\"a\\nold\\nb\",\"newText\":\"a\\nnew\\nextra\\nb\"}]}}}", sink);
    try std.testing.expectEqualStrings("edit_file", rec.last_title);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_text, "--- a/src/main.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_text, "-old") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_text, "+new") != null);

    // 4. Non-zero exit code turns completed into failed.
    try adapter.handleAcpLine("{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"c4\",\"name\":\"run_command\",\"status\":\"completed\",\"rawOutput\":{\"output\":\"boom\",\"exit_code\":1}}}}", sink);
    try std.testing.expectEqualStrings("failed", rec.last_status);
    try std.testing.expectEqual(@as(?i32, 1), rec.last_exit);

    // 5. Plan tool and usage_update route to plan_update and usage events.
    try adapter.handleAcpLine("{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"p1\",\"name\":\"update_steps\",\"status\":\"in_progress\",\"rawInput\":{\"steps\":[{\"title\":\"Fix ACP\",\"status\":\"in_progress\"}]}}}}", sink);
    try std.testing.expectEqual(@as(usize, 1), rec.plans);
    try std.testing.expect(std.mem.indexOf(u8, rec.last_text, "Fix ACP") != null);

    try adapter.handleAcpLine("{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"usage_update\",\"used\":12000,\"size\":200000}}}", sink);
    try std.testing.expectEqual(@as(i64, 12000), rec.ctx_tokens);
    try std.testing.expectEqual(@as(i64, 200000), rec.ctx_window);

    try adapter.handleAcpLine("{\"method\":\"session/request_permission\",\"params\":{\"toolCall\":{\"toolCallId\":\"c5\",\"title\":\"run_cmd\"}}}", sink);
    try std.testing.expectEqual(@as(usize, 1), rec.thoughts);
    try std.testing.expectEqual(@as(usize, 1), rec.msgs);
    try std.testing.expectEqual(@as(usize, 5), rec.tools);
    try std.testing.expectEqual(@as(usize, 1), rec.perms);
}

test "ACP matches only viable invocations to transcript children and keeps the latest arguments" {
    const t = std.testing;
    var adapter = try AcpAdapter.init(t.allocator, "agy");
    defer adapter.deinit();
    const sink = core.TurnSink{ .ctx = &adapter, .emit_fn = struct {
        fn ignore(_: *anyopaque, _: core.TurnEvent) void {}
    }.ignore };
    const updates = [_][]const u8{
        \\{"sessionUpdate":"tool_call","toolCallId":"a","name":"invoke_subagent","rawInput":{"prompt":"old"}}
        ,
        \\{"sessionUpdate":"tool_call","toolCallId":"b","_meta":{"toolName":"invoke_subagent"}}
        ,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"a","status":"failed"}
        ,
        \\{"sessionUpdate":"tool_call","toolCallId":"c","name":"invoke_subagent","status":"cancelled"}
        ,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"b","rawInput":{"prompt":"new"},"status":"completed"}
        ,
    };
    for (updates) |update| {
        const line = try std.mem.concat(t.allocator, u8, &.{ "{\"method\":\"session/update\",\"params\":{\"update\":", update, "}}" });
        defer t.allocator.free(line);
        try adapter.handleAcpLine(line, sink);
    }
    const next = adapter.takeInvocation().?;
    try t.expectEqualStrings("b", next.tool_id);
    try t.expectEqualStrings("{\"prompt\":\"new\"}", next.input_json);
    try t.expect(!adapter.awaitingChild());
    try adapter.handleAcpLine(
        \\{"method":"session/update","params":{"update":{"sessionUpdate":"tool_call_update","toolCallId":"b","status":"completed"}}}
    , sink);
    try t.expect(adapter.takeInvocation() == null);
}

test "ACP tool rows keep a name from name or kind and carry rawInput as the entry text" {
    const a = std.testing.allocator;
    var adapter = try AcpAdapter.init(a, "agy");
    defer adapter.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const Seen = struct { kind: core.TurnEventKind, title: []const u8, text: []const u8, replace: bool };
    const Rec = struct {
        arena: std.mem.Allocator,
        seen: std.ArrayList(Seen) = .empty,
    };
    var rec: Rec = .{ .arena = arena.allocator() };
    const sink: core.TurnSink = .{
        .ctx = &rec,
        .emit_fn = struct {
            fn f(ctx: *anyopaque, ev: core.TurnEvent) void {
                const r: *Rec = @ptrCast(@alignCast(ctx));
                const title = r.arena.dupe(u8, ev.title) catch return;
                const text = r.arena.dupe(u8, ev.text) catch return;
                r.seen.append(r.arena, .{ .kind = ev.kind, .title = title, .text = text, .replace = ev.replace }) catch return;
            }
        }.f,
    };
    try adapter.handleAcpLine("{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"t1\",\"name\":\"grep_search\",\"kind\":\"search\",\"status\":\"pending\",\"rawInput\":{\"query\":\"needle\"}}}}", sink);
    try adapter.handleAcpLine("{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"t2\",\"title\":\"\",\"kind\":\"execute\",\"status\":\"pending\"}}}", sink);
    try adapter.handleAcpLine("{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"t3\",\"status\":\"completed\"}}}", sink);
    try adapter.handleAcpLine("{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"t4\",\"title\":\"Read main.zig\",\"status\":\"in_progress\",\"rawInput\":{\"path\":\"main.zig\"}}}}", sink);
    const seen = rec.seen.items;
    try std.testing.expectEqual(@as(usize, 4), seen.len);
    // A name in the "name" field wins over the kind; rawInput becomes the argument text.
    try std.testing.expectEqual(core.TurnEventKind.tool_start, seen[0].kind);
    try std.testing.expectEqualStrings("grep_search", seen[0].title);
    try std.testing.expectEqualStrings("{\"query\":\"needle\"}", seen[0].text);
    try std.testing.expect(seen[0].replace);
    // An empty title falls back to the kind.
    try std.testing.expectEqualStrings("execute", seen[1].title);
    try std.testing.expectEqualStrings("", seen[1].text);
    // No name at all: the title stays empty so the executor stores its "tool" marker.
    try std.testing.expectEqual(core.TurnEventKind.tool_end, seen[2].kind);
    try std.testing.expectEqualStrings("", seen[2].title);
    // The title wins when present; a late rawInput still reaches the entry.
    try std.testing.expectEqualStrings("Read main.zig", seen[3].title);
    try std.testing.expectEqualStrings("{\"path\":\"main.zig\"}", seen[3].text);
}

test "ACP usage_update extracts Gemini usageMetadata and _meta cache counters" {
    const a = std.testing.allocator;
    var adapter = try AcpAdapter.init(a, "agy");
    defer adapter.deinit();
    const Rec = struct {
        in_tok: i64 = 0,
        out_tok: i64 = 0,
        cr_tok: i64 = 0,
        ctx_tok: i64 = 0,
        cache_known: bool = false,
    };
    var rec: Rec = .{};
    const sink: core.TurnSink = .{
        .ctx = &rec,
        .emit_fn = struct {
            fn f(ctx: *anyopaque, ev: core.TurnEvent) void {
                const r: *Rec = @ptrCast(@alignCast(ctx));
                if (ev.kind != .usage) return;
                if (ev.input_tokens > 0) r.in_tok = ev.input_tokens;
                if (ev.output_tokens > 0) r.out_tok = ev.output_tokens;
                if (ev.cache_read_tokens > 0) r.cr_tok = ev.cache_read_tokens;
                if (ev.context_tokens > 0) r.ctx_tok = ev.context_tokens;
                if (ev.cache_known) r.cache_known = true;
            }
        }.f,
    };
    try adapter.handleAcpLine(
        "{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"usage_update\",\"used\":350000,\"size\":1048576,\"_meta\":{\"usage\":{\"promptTokenCount\":350000,\"cachedContentTokenCount\":340000,\"candidatesTokenCount\":1200,\"totalTokenCount\":351200}}}}}",
        sink,
    );
    try std.testing.expectEqual(@as(i64, 350000), rec.ctx_tok);
    try std.testing.expectEqual(@as(i64, 10000), rec.in_tok);
    try std.testing.expectEqual(@as(i64, 340000), rec.cr_tok);
    try std.testing.expectEqual(@as(i64, 1200), rec.out_tok);
    try std.testing.expect(rec.cache_known);
}

/// The ACP `mcpServers` array for session/new: the three Kephal MCP bridges as stdio servers.
/// The grant goes in the server environment, not in argv, so it does not show in a process list.
pub fn mcpServersJsonAlloc(a: Allocator, self_exe: []const u8, data_dir: []const u8, thread_id: []const u8, grant: []const u8, binding: []const u8) ![]u8 {
    const EnvVar = struct { name: []const u8, value: []const u8 };
    const Server = struct { name: []const u8, command: []const u8, args: []const []const u8, env: []const EnvVar };
    const env = [_]EnvVar{ .{ .name = "KEPHAL_WORKSPACE_TOKEN", .value = grant }, .{ .name = "KEPHAL_WORKSPACE_BINDING", .value = binding } };
    const servers = [_]Server{
        .{ .name = "kephal", .command = self_exe, .args = &.{ "mcp", "--data-dir", data_dir, "--thread-id", thread_id }, .env = &env },
        .{ .name = "kephal_browser", .command = self_exe, .args = &.{ "browser-mcp", "--data-dir", data_dir, "--thread-id", thread_id }, .env = &env },
        .{ .name = "kephal_computer", .command = self_exe, .args = &.{ "computer-mcp", "--data-dir", data_dir, "--thread-id", thread_id }, .env = &env },
    };
    return std.json.Stringify.valueAlloc(a, servers, .{});
}
