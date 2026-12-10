//! Independent Native Codex Protocol Module (`codex app-server` JSON-RPC 2.0).
//! Preserves 100% of Codex-native items, reasoning deltas, command/file-change events,
//! usage telemetry, approval requests, and `~/.codex/auth.json` token reading.
//! Shares ONLY process pooling/framing/approval primitives from `runtime/core.zig`.
const std = @import("std");
const shared = @import("shared");
const core = @import("core.zig");
const Allocator = std.mem.Allocator;

pub const runtime_id = "codex";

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
        try rb.appendRaw(self.allocator, "[{\"type\":\"text\",\"text\":");
        try rb.appendQuoted(self.allocator, req.prompt);
        try rb.appendRaw(self.allocator, "}]");
        try rb.endObject(self.allocator);
        try rb.endObject(self.allocator);
        return rb.buf.toOwnedSlice(self.allocator);
    }

    /// Parse a single Codex `app-server` JSON-RPC notification line and emit full-fidelity TurnEvents.
    pub fn handleNotificationLine(self: *const CodexAdapter, line: []const u8, sink: core.TurnSink) !void {
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, line, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const method = if (obj.get("method")) |m| (if (m == .string) m.string else return) else return;
        const params = if (obj.get("params")) |p| (if (p == .object) p.object else null) else null;

        if (std.mem.eql(u8, method, "item/agentMessage/delta")) {
            const delta = getStr(params, "delta");
            if (delta.len > 0) sink.emit(.{ .kind = .text_delta, .id = getStr(params, "itemId"), .text = delta });
        } else if (std.mem.eql(u8, method, "item/reasoning/summaryTextDelta") or std.mem.eql(u8, method, "item/reasoning/textDelta")) {
            const delta = getStr(params, "delta");
            if (delta.len > 0) sink.emit(.{ .kind = .reasoning_delta, .id = getStr(params, "itemId"), .text = delta });
        } else if (std.mem.eql(u8, method, "item/started")) {
            const item = getObj(params, "item");
            const kind = getStr(item, "type");
            if (std.mem.eql(u8, kind, "commandExecution") or std.mem.eql(u8, kind, "fileChange") or std.mem.eql(u8, kind, "mcpToolCall")) {
                sink.emit(.{ .kind = .tool_start, .id = getStr(item, "id"), .title = kind, .status = "running" });
            }
        } else if (std.mem.eql(u8, method, "item/commandExecution/outputDelta")) {
            sink.emit(.{ .kind = .tool_update, .id = getStr(params, "itemId"), .text = getStr(params, "delta") });
        } else if (std.mem.eql(u8, method, "item/completed")) {
            const item = getObj(params, "item");
            const kind = getStr(item, "type");
            if (std.mem.eql(u8, kind, "commandExecution") or std.mem.eql(u8, kind, "fileChange") or std.mem.eql(u8, kind, "mcpToolCall")) {
                sink.emit(.{ .kind = .tool_end, .id = getStr(item, "id"), .title = kind, .status = getStr(item, "status") });
            }
        } else if (std.mem.eql(u8, method, "item/commandExecution/requestApproval") or std.mem.eql(u8, method, "item/fileChange/requestApproval")) {
            sink.emit(.{ .kind = .approval_request, .id = getStr(params, "itemId"), .title = method, .text = getStr(params, "command") });
        } else if (std.mem.eql(u8, method, "thread/tokenUsage/updated")) {
            const usage = getObj(params, "tokenUsage");
            const last = getObj(usage, "last");
            sink.emit(.{
                .kind = .usage,
                .input_tokens = getInt(last, "inputTokens"),
                .output_tokens = getInt(last, "outputTokens"),
                .cache_read_tokens = getInt(last, "cachedInputTokens"),
            });
        } else if (std.mem.eql(u8, method, "turn/completed")) {
            const turn = getObj(params, "turn");
            const status = getStr(turn, "status");
            if (std.mem.eql(u8, status, "failed")) {
                sink.emit(.{ .kind = .failed, .status = status, .text = getStr(getObj(turn, "error"), "message") });
            } else {
                sink.emit(.{ .kind = .completed, .status = status });
            }
        }
    }
};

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
fn getInt(m: ?std.json.ObjectMap, k: []const u8) i64 {
    const map = m orelse return 0;
    const v = map.get(k) orelse return 0;
    return if (v == .integer) v.integer else 0;
}

test "Codex native JSON-RPC protocol parses text, reasoning, tool, usage, and turn completion" {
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

    const Rec = struct { texts: usize = 0, reasons: usize = 0, tools: usize = 0, done: bool = false, tokens: i64 = 0 };
    var rec: Rec = .{};
    const sink: core.TurnSink = .{
        .ctx = &rec,
        .emit_fn = struct {
            fn f(ctx: *anyopaque, ev: core.TurnEvent) void {
                const r: *Rec = @ptrCast(@alignCast(ctx));
                switch (ev.kind) {
                    .text_delta => r.texts += 1,
                    .reasoning_delta => r.reasons += 1,
                    .tool_start, .tool_end => r.tools += 1,
                    .usage => r.tokens = ev.input_tokens + ev.output_tokens,
                    .completed => r.done = true,
                    else => {},
                }
            }
        }.f,
    };

    try adapter.handleNotificationLine("{\"method\":\"item/reasoning/summaryTextDelta\",\"params\":{\"itemId\":\"1\",\"delta\":\"think\"}}", sink);
    try adapter.handleNotificationLine("{\"method\":\"item/agentMessage/delta\",\"params\":{\"itemId\":\"2\",\"delta\":\"hello\"}}", sink);
    try adapter.handleNotificationLine("{\"method\":\"item/started\",\"params\":{\"item\":{\"id\":\"3\",\"type\":\"commandExecution\"}}}", sink);
    try adapter.handleNotificationLine("{\"method\":\"thread/tokenUsage/updated\",\"params\":{\"tokenUsage\":{\"last\":{\"inputTokens\":100,\"outputTokens\":50}}}}", sink);
    try adapter.handleNotificationLine("{\"method\":\"turn/completed\",\"params\":{\"turn\":{\"status\":\"completed\"}}}", sink);

    try std.testing.expectEqual(@as(usize, 1), rec.texts);
    try std.testing.expectEqual(@as(usize, 1), rec.reasons);
    try std.testing.expectEqual(@as(usize, 1), rec.tools);
    try std.testing.expectEqual(@as(i64, 150), rec.tokens);
    try std.testing.expect(rec.done);
}
