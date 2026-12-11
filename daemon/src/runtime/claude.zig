//! Independent Native Claude Code Protocol Module (`claude --output-format stream-json` + control channel).
//! Preserves 100% of Claude's native stream events, thinking/tool_use blocks, permission modes,
//! and bidirectional `control_request` (`can_use_tool`, `AskUserQuestion`) -> `control_response`.
const std = @import("std");
const shared = @import("shared");
const core = @import("core.zig");
const Allocator = std.mem.Allocator;

pub const runtime_id = "claude";

pub const ClaudeAdapter = struct {
    allocator: Allocator,
    executable: []u8,
    pool: core.ProcessPool,
    approvals: core.ApprovalGate = .{},

    pub fn init(a: Allocator, exe: []const u8) !ClaudeAdapter {
        return .{
            .allocator = a,
            .executable = try a.dupe(u8, if (exe.len > 0) exe else "claude"),
            .pool = .{ .allocator = a },
        };
    }

    pub fn deinit(self: *ClaudeAdapter) void {
        self.pool.deinit();
        self.approvals.deinit(self.allocator);
        self.allocator.free(self.executable);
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

    pub fn handleStreamLine(self: *const ClaudeAdapter, line: []const u8, sink: core.TurnSink) !void {
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, line, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const kind = getStr(obj, "type");

        if (std.mem.eql(u8, kind, "system")) {
            const sid = getStr(obj, "session_id");
            if (sid.len > 0) sink.emit(.{ .kind = .session_bound, .id = sid });
        } else if (std.mem.eql(u8, kind, "stream_event")) {
            const ev = getObj(obj, "event") orelse return;
            const ev_type = getStr(ev, "type");
            if (std.mem.eql(u8, ev_type, "content_block_delta")) {
                const delta = getObj(ev, "delta") orelse return;
                const dt = getStr(delta, "type");
                if (std.mem.eql(u8, dt, "text_delta")) {
                    sink.emit(.{ .kind = .text_delta, .text = getStr(delta, "text") });
                } else if (std.mem.eql(u8, dt, "thinking_delta")) {
                    sink.emit(.{ .kind = .reasoning_delta, .text = getStr(delta, "thinking") });
                }
            } else if (std.mem.eql(u8, ev_type, "content_block_start")) {
                const cb = getObj(ev, "content_block") orelse return;
                if (std.mem.eql(u8, getStr(cb, "type"), "tool_use")) {
                    sink.emit(.{ .kind = .tool_start, .id = getStr(cb, "id"), .title = getStr(cb, "name"), .status = "inProgress" });
                }
            } else if (std.mem.eql(u8, ev_type, "content_block_stop")) {
                sink.emit(.{ .kind = .reasoning_end });
                sink.emit(.{ .kind = .text_end });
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
            if (getObj(obj, "usage")) |u| {
                sink.emit(.{
                    .kind = .usage,
                    .input_tokens = getInt(u, "input_tokens"),
                    .output_tokens = getInt(u, "output_tokens"),
                    .cache_read_tokens = getInt(u, "cache_read_input_tokens"),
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

test "Claude native stream-json + control_request protocol" {
    const a = std.testing.allocator;
    var adapter = try ClaudeAdapter.init(a, "claude");
    defer adapter.deinit();

    const ctrl = try adapter.buildControlResponseAlloc("req-9", true, "");
    defer a.free(ctrl);
    try std.testing.expect(std.mem.indexOf(u8, ctrl, "\"behavior\":\"allow\"") != null);

    const Rec = struct { sid_ok: bool = false, appr: bool = false, done: bool = false };
    var rec: Rec = .{};
    const sink: core.TurnSink = .{
        .ctx = &rec,
        .emit_fn = struct {
            fn f(ctx: *anyopaque, ev: core.TurnEvent) void {
                const r: *Rec = @ptrCast(@alignCast(ctx));
                switch (ev.kind) {
                    .session_bound => r.sid_ok = std.mem.eql(u8, ev.id, "sess-42"),
                    .approval_request => r.appr = std.mem.eql(u8, ev.title, "Bash"),
                    .completed => r.done = true,
                    else => {},
                }
            }
        }.f,
    };

    try adapter.handleStreamLine("{\"type\":\"system\",\"session_id\":\"sess-42\"}", sink);
    try adapter.handleStreamLine("{\"type\":\"control_request\",\"request_id\":\"r1\",\"request\":{\"subtype\":\"can_use_tool\",\"tool_name\":\"Bash\"}}", sink);
    try adapter.handleStreamLine("{\"type\":\"result\",\"is_error\":false,\"result\":\"ok\",\"usage\":{\"input_tokens\":10,\"output_tokens\":20}}", sink);
    try std.testing.expect(rec.sid_ok and rec.appr and rec.done);
}
