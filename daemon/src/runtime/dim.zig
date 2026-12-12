//! Independent Native Dim Protocol Module (Dim daemon JSON-RPC 2.0 wire v3/v4).
//! Preserves Dim's native UUIDv4 `submissionId` / MCP `bindingId`, `BlockStreamState`
//! offset/commit progress reconciliation, approval handling, and Unix/Windows daemon socket transport.
const std = @import("std");
const shared = @import("shared");
const core = @import("core.zig");
const Allocator = std.mem.Allocator;

pub const runtime_id = "dim";
pub const protocol_version_min: u32 = 3;
pub const protocol_version_max: u32 = 4;

/// Tracks Dim's incremental block progress offsets without duplicating emitted text.
pub const BlockStreamState = struct {
    committed_bytes: usize = 0,
    emitted_bytes: usize = 0,

    pub fn applyProgress(self: *BlockStreamState, offset: usize, text: []const u8) []const u8 {
        if (offset >= self.emitted_bytes) {
            self.emitted_bytes = offset + text.len;
            return text;
        }
        const overlap = self.emitted_bytes - offset;
        if (overlap >= text.len) return "";
        self.emitted_bytes = offset + text.len;
        return text[overlap..];
    }

    pub fn commit(self: *BlockStreamState, total_len: usize) void {
        self.committed_bytes = @max(self.committed_bytes, total_len);
        self.emitted_bytes = @max(self.emitted_bytes, total_len);
    }
};

pub const DimAdapter = struct {
    allocator: Allocator,
    executable: []u8,
    approvals: core.ApprovalGate = .{},

    pub fn init(a: Allocator, exe: []const u8) !DimAdapter {
        return .{
            .allocator = a,
            .executable = try a.dupe(u8, if (exe.len > 0) exe else "dim"),
        };
    }

    pub fn deinit(self: *DimAdapter) void {
        self.approvals.deinit(self.allocator);
        self.allocator.free(self.executable);
    }

    pub fn buildTurnSubmitAlloc(self: *const DimAdapter, rpc_id: i64, session_id: []const u8, req: core.TurnRequest) ![]u8 {
        const sub_id = core.newUuidV4();
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(self.allocator);
        var f = true;
        try rb.beginObject(self.allocator);
        try rb.fieldString(self.allocator, &f, "jsonrpc", "2.0");
        try rb.fieldInt(self.allocator, &f, "id", rpc_id);
        try rb.fieldString(self.allocator, &f, "method", "turn/submit");
        try rb.fieldKey(self.allocator, &f, "params");
        var pf = true;
        try rb.beginObject(self.allocator);
        try rb.fieldString(self.allocator, &pf, "sessionId", session_id);
        try rb.fieldString(self.allocator, &pf, "submissionId", &sub_id);
        try rb.fieldString(self.allocator, &pf, "prompt", req.prompt);
        if (req.model.len > 0) try rb.fieldString(self.allocator, &pf, "model", req.model);
        try rb.endObject(self.allocator);
        try rb.endObject(self.allocator);
        return rb.buf.toOwnedSlice(self.allocator);
    }

    pub fn handleWireNotification(self: *const DimAdapter, line: []const u8, text_state: *BlockStreamState, sink: core.TurnSink) !void {
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, line, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const method = getStr(obj, "method");
        const params = getObj(obj, "params") orelse return;

        if (std.mem.eql(u8, method, "turn/blockDelta")) {
            const kind = getStr(params, "kind");
            const offset: usize = @intCast(@max(0, getInt(params, "offset")));
            const chunk = getStr(params, "text");
            if (std.mem.eql(u8, kind, "reasoning")) {
                if (chunk.len > 0) sink.emit(.{ .kind = .reasoning_delta, .text = chunk });
            } else {
                const fresh = text_state.applyProgress(offset, chunk);
                if (fresh.len > 0) sink.emit(.{ .kind = .text_delta, .text = fresh });
            }
        } else if (std.mem.eql(u8, method, "turn/toolStarted")) {
            const inp = stringifyCompactAlloc(self.allocator, params.get("args") orelse params.get("input") orelse params.get("arguments")) catch &.{};
            defer if (inp.len > 0) self.allocator.free(inp);
            sink.emit(.{
                .kind = .tool_start,
                .id = getStr(params, "callId"),
                .title = getStr(params, "name"),
                .text = inp,
                .status = "running",
                .replace = inp.len > 0,
            });
        } else if (std.mem.eql(u8, method, "turn/toolCompleted")) {
            const raw_out = extractDimToolOutputAlloc(self.allocator, params) catch &.{};
            defer if (raw_out.len > 0) self.allocator.free(raw_out);
            const inp = stringifyCompactAlloc(self.allocator, params.get("args") orelse params.get("input") orelse params.get("arguments")) catch &.{};
            defer if (inp.len > 0) self.allocator.free(inp);
            const exit_code = getOptI32(params, "exitCode") orelse getOptI32(params, "exit_code") orelse blk: {
                if (getObj(params, "result")) |ro| break :blk getOptI32(ro, "exitCode") orelse getOptI32(ro, "exit_code");
                break :blk null;
            };
            const body = if (inp.len > 0 and raw_out.len > 0)
                std.fmt.allocPrint(self.allocator, "{s}\n{s}", .{ inp, raw_out }) catch &.{}
            else if (inp.len > 0)
                self.allocator.dupe(u8, inp) catch &.{}
            else if (raw_out.len > 0)
                std.fmt.allocPrint(self.allocator, "\n{s}", .{raw_out}) catch &.{}
            else
                @as([]u8, &.{});
            defer if (body.len > 0) self.allocator.free(body);
            sink.emit(.{
                .kind = .tool_end,
                .id = getStr(params, "callId"),
                .title = getStr(params, "name"),
                .text = body,
                .status = getStr(params, "status"),
                .replace = inp.len > 0,
                .exit_code = exit_code,
            });
        } else if (std.mem.eql(u8, method, "turn/approvalRequested")) {
            sink.emit(.{ .kind = .approval_request, .id = getStr(params, "approvalId"), .title = getStr(params, "tool"), .text = getStr(params, "summary") });
        } else if (std.mem.eql(u8, method, "turn/usage") or std.mem.eql(u8, method, "session/usage")) {
            emitDimUsage(params, sink);
        } else if (std.mem.eql(u8, method, "turn/completed")) {
            if (getObj(params, "usage")) |u| emitDimUsage(u, sink);
            sink.emit(.{ .kind = .completed, .status = getStr(params, "status") });
        }
    }
};

fn emitDimUsage(params: std.json.ObjectMap, sink: core.TurnSink) void {
    const u = getObj(params, "usage") orelse params;
    const inp = getIntAny(u, &.{ "inputTokens", "input_tokens" });
    const out_t = getIntAny(u, &.{ "outputTokens", "output_tokens" });
    const cr = getIntAny(u, &.{ "cacheReadTokens", "cache_read_tokens", "cachedInputTokens" });
    const cw = getIntAny(u, &.{ "cacheWriteTokens", "cache_write_tokens" });
    const raw_tot = getIntAny(u, &.{ "totalTokens", "total_tokens" });
    const tot = if (raw_tot > 0) raw_tot else inp + cr + cw + out_t;
    const ctx = getIntAny(u, &.{ "contextTokens", "context_tokens", "used" });
    const win = getIntAny(u, &.{ "contextWindow", "context_window", "size" });
    if (tot > 0 or ctx > 0 or win > 0) {
        sink.emit(.{
            .kind = .usage,
            .input_tokens = inp,
            .output_tokens = out_t,
            .cache_read_tokens = cr,
            .cache_write_tokens = cw,
            .total_tokens = tot,
            .cache_known = tot > 0,
            .context_tokens = if (ctx > 0) ctx else tot,
            .context_window = win,
        });
    }
}

fn stringifyCompactAlloc(a: Allocator, opt_v: ?std.json.Value) ![]u8 {
    const v = opt_v orelse return &.{};
    if (v == .null) return &.{};
    if (v == .object and v.object.count() == 0) return &.{};
    const s = try std.json.Stringify.valueAlloc(a, v, .{});
    if (std.mem.eql(u8, s, "null") or std.mem.eql(u8, s, "{}")) {
        a.free(s);
        return &.{};
    }
    return s;
}

fn valueToTextAlloc(a: Allocator, v: std.json.Value) ![]u8 {
    return switch (v) {
        .null => &.{},
        .string => |s| if (s.len > 0) try a.dupe(u8, s) else &.{},
        else => stringifyCompactAlloc(a, v),
    };
}

fn extractDimToolOutputAlloc(a: Allocator, params: std.json.ObjectMap) ![]u8 {
    for ([_][]const u8{ "output", "stdout", "text", "result", "error", "stderr" }) |k| {
        if (params.get(k)) |v| {
            if (v == .object) {
                for ([_][]const u8{ "output", "stdout", "text", "content", "result", "error", "stderr" }) |nk| {
                    if (v.object.get(nk)) |nv| {
                        const s = try valueToTextAlloc(a, nv);
                        if (s.len > 0) return s;
                    }
                }
            }
            const s = try valueToTextAlloc(a, v);
            if (s.len > 0) return s;
        }
    }
    return &.{};
}

fn getOptI32(m: std.json.ObjectMap, k: []const u8) ?i32 {
    const v = m.get(k) orelse return null;
    if (v == .integer) return @intCast(std.math.clamp(v.integer, std.math.minInt(i32), std.math.maxInt(i32)));
    return null;
}

fn getIntAny(m: std.json.ObjectMap, keys: []const []const u8) i64 {
    for (keys) |k| {
        const v = getInt(m, k);
        if (v > 0) return v;
    }
    return 0;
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

test "Dim native wire protocol UUIDv4 submission and deduplicated BlockStreamState" {
    const a = std.testing.allocator;
    var adapter = try DimAdapter.init(a, "dim");
    defer adapter.deinit();

    const submit = try adapter.buildTurnSubmitAlloc(1, "s1", .{ .thread_id = "t", .run_id = "r", .prompt = "hi", .cwd = "/tmp" });
    defer a.free(submit);
    try std.testing.expect(std.mem.indexOf(u8, submit, "\"submissionId\":\"") != null);

    var bs: BlockStreamState = .{};
    try std.testing.expectEqualStrings("hello", bs.applyProgress(0, "hello"));
    try std.testing.expectEqualStrings(" world", bs.applyProgress(2, "llo world"));
    try std.testing.expectEqualStrings("", bs.applyProgress(0, "hello"));

    const Rec = struct {
        a: Allocator,
        started_text: []u8 = &.{},
        ended_text: []u8 = &.{},
        exit_code: ?i32 = null,
        fn deinit(self: *@This()) void {
            if (self.started_text.len > 0) self.a.free(self.started_text);
            if (self.ended_text.len > 0) self.a.free(self.ended_text);
        }
    };
    var rec: Rec = .{ .a = a };
    defer rec.deinit();
    const sink: core.TurnSink = .{
        .ctx = &rec,
        .emit_fn = struct {
            fn f(ctx: *anyopaque, ev: core.TurnEvent) void {
                const r: *Rec = @ptrCast(@alignCast(ctx));
                if (ev.kind == .tool_start) {
                    r.started_text = r.a.dupe(u8, ev.text) catch &.{};
                } else if (ev.kind == .tool_end) {
                    r.ended_text = r.a.dupe(u8, ev.text) catch &.{};
                    r.exit_code = ev.exit_code;
                }
            }
        }.f,
    };
    try adapter.handleWireNotification("{\"method\":\"turn/toolStarted\",\"params\":{\"callId\":\"c1\",\"name\":\"shell\",\"args\":{\"cmd\":\"ls\"}}}", &bs, sink);
    try adapter.handleWireNotification("{\"method\":\"turn/toolCompleted\",\"params\":{\"callId\":\"c1\",\"name\":\"shell\",\"status\":\"completed\",\"result\":{\"output\":\"a.zig\\n\",\"exitCode\":0}}}", &bs, sink);
    try std.testing.expect(std.mem.indexOf(u8, rec.started_text, "\"cmd\":\"ls\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rec.ended_text, "a.zig") != null);
    try std.testing.expectEqual(@as(?i32, 0), rec.exit_code);
}
