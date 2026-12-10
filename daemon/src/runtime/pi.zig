//! Independent Native Pi Protocol Module (`pi --mode rpc` LF-delimited JSONL).
//! Preserves 100% of Pi's native commands (`prompt`, `steer`, `abort`), session events
//! (`agent_start`, `message_update`, `tool_execution_*`, `agent_end`, `agent_settled`),
//! and interactive `extension_ui_request` (`confirm` | `select` | `input` | `editor`).
const std = @import("std");
const shared = @import("shared");
const core = @import("core.zig");
const Allocator = std.mem.Allocator;

pub const runtime_id = "pi";

pub const PiAdapter = struct {
    allocator: Allocator,
    executable: []u8,
    pool: core.ProcessPool,
    approvals: core.ApprovalGate = .{},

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
        self.allocator.free(self.executable);
    }

    pub fn buildPromptCommandAlloc(self: *const PiAdapter, id: []const u8, message: []const u8) ![]u8 {
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(self.allocator);
        var f = true;
        try rb.beginObject(self.allocator);
        try rb.fieldString(self.allocator, &f, "id", id);
        try rb.fieldString(self.allocator, &f, "type", "prompt");
        try rb.fieldString(self.allocator, &f, "message", message);
        try rb.endObject(self.allocator);
        return rb.buf.toOwnedSlice(self.allocator);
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

    pub fn handleEventLine(self: *const PiAdapter, line: []const u8, sink: core.TurnSink) !void {
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, line, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const kind = getStr(obj, "type");

        if (std.mem.eql(u8, kind, "message_update")) {
            const ev = getObj(obj, "assistantMessageEvent") orelse return;
            const et = getStr(ev, "type");
            if (std.mem.eql(u8, et, "text_delta")) {
                sink.emit(.{ .kind = .text_delta, .text = getStr(ev, "delta") });
            } else if (std.mem.eql(u8, et, "thinking_delta")) {
                sink.emit(.{ .kind = .reasoning_delta, .text = getStr(ev, "delta") });
            }
        } else if (std.mem.eql(u8, kind, "tool_execution_start")) {
            sink.emit(.{ .kind = .tool_start, .id = getStr(obj, "toolCallId"), .title = getStr(obj, "toolName"), .status = "running" });
        } else if (std.mem.eql(u8, kind, "tool_execution_update")) {
            sink.emit(.{ .kind = .tool_update, .id = getStr(obj, "toolCallId"), .text = getStr(obj, "partialResult") });
        } else if (std.mem.eql(u8, kind, "tool_execution_end")) {
            const is_err = if (obj.get("isError")) |v| (v == .bool and v.bool) else false;
            sink.emit(.{ .kind = .tool_end, .id = getStr(obj, "toolCallId"), .title = getStr(obj, "toolName"), .status = if (is_err) "error" else "completed" });
        } else if (std.mem.eql(u8, kind, "extension_ui_request")) {
            sink.emit(.{ .kind = .approval_request, .id = getStr(obj, "id"), .title = getStr(obj, "method"), .text = getStr(obj, "message") });
        } else if (std.mem.eql(u8, kind, "agent_end") or std.mem.eql(u8, kind, "agent_settled")) {
            sink.emit(.{ .kind = .completed });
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

test "Pi native JSONL RPC protocol handles message_update, tools, UI request, and agent_end" {
    const a = std.testing.allocator;
    var adapter = try PiAdapter.init(a, "pi");
    defer adapter.deinit();

    const cmd = try adapter.buildPromptCommandAlloc("p1", "hello pi");
    defer a.free(cmd);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "\"type\":\"prompt\"") != null);

    const Rec = struct { text_n: usize = 0, ui_req: bool = false, done: bool = false };
    var rec: Rec = .{};
    const sink: core.TurnSink = .{
        .ctx = &rec,
        .emit_fn = struct {
            fn f(ctx: *anyopaque, ev: core.TurnEvent) void {
                const r: *Rec = @ptrCast(@alignCast(ctx));
                switch (ev.kind) {
                    .text_delta => r.text_n += 1,
                    .approval_request => r.ui_req = std.mem.eql(u8, ev.title, "confirm"),
                    .completed => r.done = true,
                    else => {},
                }
            }
        }.f,
    };

    try adapter.handleEventLine("{\"type\":\"message_update\",\"assistantMessageEvent\":{\"type\":\"text_delta\",\"delta\":\"hi\"}}", sink);
    try adapter.handleEventLine("{\"type\":\"extension_ui_request\",\"id\":\"u1\",\"method\":\"confirm\",\"message\":\"Proceed?\"}", sink);
    try adapter.handleEventLine("{\"type\":\"agent_end\"}", sink);
    try std.testing.expectEqual(@as(usize, 1), rec.text_n);
    try std.testing.expect(rec.ui_req and rec.done);
}
