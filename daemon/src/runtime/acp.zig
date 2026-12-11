//! Standalone Fallback ACP Protocol Module (`agy acp`).
//! Architectural Policy: ACP is ALWAYS a standalone fallback protocol in Kephal and MUST NOT
//! constrain or flatten native protocols (`codex`, `claude`, `pi`, `dim`).
//! Currently serves `agy` solely because ACP provides the highest data fidelity for AGY
//! (including reasoning/thought chunks, subagent progress, permissions, and catalog checks).
const std = @import("std");
const shared = @import("shared");
const core = @import("core.zig");
const Allocator = std.mem.Allocator;

pub const runtime_id = "agy";

pub const AcpAdapter = struct {
    allocator: Allocator,
    executable: []u8,
    pool: core.ProcessPool,
    approvals: core.ApprovalGate = .{},

    pub fn init(a: Allocator, exe: []const u8) !AcpAdapter {
        return .{
            .allocator = a,
            .executable = try a.dupe(u8, if (exe.len > 0) exe else "agy"),
            .pool = .{ .allocator = a },
        };
    }

    pub fn deinit(self: *AcpAdapter) void {
        self.pool.deinit();
        self.approvals.deinit(self.allocator);
        self.allocator.free(self.executable);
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
    pub fn handleAcpLine(self: *const AcpAdapter, line: []const u8, sink: core.TurnSink) !void {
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
                const status = getStr(upd, "status");
                const is_done = std.mem.eql(u8, status, "completed") or std.mem.eql(u8, status, "failed");
                const ev_kind: core.TurnEventKind = if (std.mem.eql(u8, kind, "tool_call")) .tool_start else if (is_done) .tool_end else .tool_update;
                // The arguments are the only tool text this adapter sends, so a later rawInput replaces an earlier one.
                const args = rawInputAlloc(self.allocator, upd) catch "";
                defer if (args.len > 0) self.allocator.free(args);
                sink.emit(.{ .kind = ev_kind, .id = getStr(upd, "toolCallId"), .title = toolTitle(upd), .text = args, .status = status, .replace = args.len > 0 });
            }
        } else if (std.mem.eql(u8, method, "session/request_permission")) {
            const tc = getObj(params, "toolCall");
            sink.emit(.{
                .kind = .approval_request,
                .id = if (tc) |t| getStr(t, "toolCallId") else "",
                .title = if (tc) |t| getStr(t, "title") else "permission",
            });
        }
    }
};

/// The tool name for a row: the ACP title, else a name or kind field. Empty means the runtime sent no name.
fn toolTitle(upd: std.json.ObjectMap) []const u8 {
    for ([_][]const u8{ "title", "name", "kind" }) |field| {
        const value = std.mem.trim(u8, getStr(upd, field), " \t\r\n");
        if (value.len > 0) return value;
    }
    return "";
}

/// Compact JSON of a non-empty rawInput object, or "" when the update has none.
fn rawInputAlloc(a: Allocator, upd: std.json.ObjectMap) ![]const u8 {
    const raw = upd.get("rawInput") orelse return "";
    if (raw != .object or raw.object.count() == 0) return "";
    return std.json.Stringify.valueAlloc(a, raw, .{});
}

fn getObj(m: std.json.ObjectMap, k: []const u8) ?std.json.ObjectMap {
    const v = m.get(k) orelse return null;
    return if (v == .object) v.object else null;
}
fn getStr(m: std.json.ObjectMap, k: []const u8) []const u8 {
    const v = m.get(k) orelse return "";
    return if (v == .string) v.string else "";
}

test "Standalone fallback ACP protocol handles AGY thought, message, tool, and permission updates" {
    const a = std.testing.allocator;
    var adapter = try AcpAdapter.init(a, "agy");
    defer adapter.deinit();

    const p = try adapter.buildPromptRequestAlloc(3, "acp-s1", "audit");
    defer a.free(p);
    try std.testing.expect(std.mem.indexOf(u8, p, "\"method\":\"session/prompt\"") != null);

    const Rec = struct { thoughts: usize = 0, msgs: usize = 0, tools: usize = 0, perms: usize = 0 };
    var rec: Rec = .{};
    const sink: core.TurnSink = .{
        .ctx = &rec,
        .emit_fn = struct {
            fn f(ctx: *anyopaque, ev: core.TurnEvent) void {
                const r: *Rec = @ptrCast(@alignCast(ctx));
                switch (ev.kind) {
                    .reasoning_delta => r.thoughts += 1,
                    .text_delta => r.msgs += 1,
                    .tool_start, .tool_end => r.tools += 1,
                    .approval_request => r.perms += 1,
                    else => {},
                }
            }
        }.f,
    };

    try adapter.handleAcpLine("{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"text\":\"hmm\"}}}}", sink);
    try adapter.handleAcpLine("{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"text\":\"ans\"}}}}", sink);
    try adapter.handleAcpLine("{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"c1\",\"title\":\"read_file\",\"status\":\"in_progress\"}}}", sink);
    try adapter.handleAcpLine("{\"method\":\"session/request_permission\",\"params\":{\"toolCall\":{\"toolCallId\":\"c2\",\"title\":\"run_cmd\"}}}", sink);
    try std.testing.expectEqual(@as(usize, 1), rec.thoughts);
    try std.testing.expectEqual(@as(usize, 1), rec.msgs);
    try std.testing.expectEqual(@as(usize, 1), rec.tools);
    try std.testing.expectEqual(@as(usize, 1), rec.perms);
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
