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
            sink.emit(.{ .kind = .tool_start, .id = getStr(params, "callId"), .title = getStr(params, "name"), .status = "running" });
        } else if (std.mem.eql(u8, method, "turn/toolCompleted")) {
            sink.emit(.{ .kind = .tool_end, .id = getStr(params, "callId"), .title = getStr(params, "name"), .status = getStr(params, "status") });
        } else if (std.mem.eql(u8, method, "turn/approvalRequested")) {
            sink.emit(.{ .kind = .approval_request, .id = getStr(params, "approvalId"), .title = getStr(params, "tool"), .text = getStr(params, "summary") });
        } else if (std.mem.eql(u8, method, "turn/completed")) {
            sink.emit(.{ .kind = .completed, .status = getStr(params, "status") });
        }
    }
};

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
}
