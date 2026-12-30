//! Correlate OpenCode tool events for one turn. A session announcement
//! without a call ID is useful only when exactly one task can own it.
const std = @import("std");
const core = @import("core.zig");
const ChildSteps = @import("child_steps.zig");
const A = std.mem.Allocator;
const Str = []const u8;
const Obj = std.json.ObjectMap;
const field = @import("shared").fields.string;
const Self = @This();

a: A,
session: Str,
sink: core.TurnSink,
active: std.StringHashMapUnmanaged(Tool) = .empty,

const Tool = struct {
    id: Str,
    name: Str,
    input: std.ArrayList(u8) = .empty,
    child: Str = "",
    progress: ChildSteps = .{},

    fn deinit(t: *Tool, a: A) void {
        a.free(t.id);
        a.free(t.name);
        a.free(t.child);
        t.input.deinit(a);
        t.progress.deinit(a);
    }

    fn isTask(t: *const Tool) bool {
        for ([_]Str{ "task", "agent", "subagent" }) |name|
            if (std.ascii.eqlIgnoreCase(t.name, name)) return true;
        return false;
    }

    fn setInput(t: *Tool, a: A, data: Obj) !bool {
        const input = data.get("input") orelse data.get("args") orelse return false;
        if (input == .null) return false;
        const raw = if (input == .string) input.string else try std.json.Stringify.valueAlloc(a, input, .{});
        defer if (input != .string) a.free(raw);
        if (raw.len == 0 or same(raw, "{}") or same(raw, t.input.items)) return false;
        try t.input.ensureTotalCapacity(a, raw.len);
        t.input.clearRetainingCapacity();
        t.input.appendSliceAssumeCapacity(raw);
        return true;
    }

    fn payload(t: *const Tool, a: A) ![]u8 {
        return t.progress.encode(a, std.mem.trim(u8, t.input.items, " \t\r\n"), .{ .child_thread_id = t.child });
    }
};

fn same(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}

fn object(data: Obj, key: Str) ?Obj {
    const value = data.get(key) orelse return null;
    return if (value == .object) value.object else null;
}

fn first(data: Obj, keys: []const Str) Str {
    for (keys) |key| {
        const value = field(data, key);
        if (value.len != 0) return value;
    }
    return "";
}

fn childId(data: Obj) Str {
    const id = first(data, &.{ "childSessionID", "childSessionId", "child_session_id" });
    if (id.len != 0) return id;
    const meta = object(data, "metadata") orelse return "";
    return first(meta, &.{ "childSessionID", "childSessionId", "child_session_id", "sessionId", "sessionID" });
}

fn result(data: Obj, failed: bool) Str {
    if (failed) return field(object(data, "error") orelse return "", "message");
    const content = data.get("content") orelse return "";
    if (content == .string) return content.string;
    if (content == .array) for (content.array.items) |part| {
        if (part != .object) continue;
        const text = field(part.object, "text");
        if (text.len > 0) return text;
    };
    return "";
}

pub fn deinit(self: *Self) void {
    var it = self.active.valueIterator();
    while (it.next()) |t| t.deinit(self.a);
    self.active.deinit(self.a);
}

fn owner(self: *Self, child: Str) ?*Tool {
    if (child.len == 0) return null;
    var it = self.active.valueIterator();
    while (it.next()) |t| if (same(t.child, child)) return t;
    return null;
}

fn bind(self: *Self, t: *Tool, child: Str) !bool {
    if (!t.isTask() or child.len == 0 or same(child, self.session) or self.owner(child) != null) return false;
    const owned = try self.a.dupe(u8, child);
    self.a.free(t.child);
    t.child = owned;
    // An authoritative update may replace an inferred child. Never carry
    // over progress that belonged to a different provider session.
    t.progress.deinit(self.a);
    return true;
}

fn announce(self: *Self, child: Str, data: Obj, created: bool) !void {
    if (child.len == 0 or self.owner(child) != null) return;
    const id = first(data, &.{ "toolCallID", "toolCallId", "tool_call_id", "callID", "callId", "call_id" });
    var candidate: ?*Tool = null;
    if (id.len > 0) {
        candidate = self.active.getPtr(id);
    } else if (created) {
        var it = self.active.valueIterator();
        while (it.next()) |t| {
            if (!t.isTask() or t.child.len != 0) continue;
            if (candidate != null) return;
            candidate = t;
        }
    }
    const t = candidate orelse return;
    if (try self.bind(t, child)) try self.update(t, true);
}

fn update(self: *Self, t: *const Tool, background: bool) !void {
    const payload = try t.payload(self.a);
    defer self.a.free(payload);
    self.sink.emit(.{ .kind = .tool_update, .id = t.id, .title = t.name, .text = payload, .status = "inProgress", .replace = true, .background = background });
}

fn progress(self: *Self, t: *Tool, event: Str, data: Obj) !void {
    const changed = if (same(event, "session.tool.input.started"))
        try t.progress.beginTool(self.a, field(data, "id"), field(data, "name"), data.get("input"))
    else if (same(event, "session.tool.success") or same(event, "session.tool.failed")) blk: {
        const failed = same(event, "session.tool.failed");
        break :blk try t.progress.finishTool(self.a, field(data, "id"), result(data, failed), failed);
    } else if (same(event, "session.reasoning.ended") or same(event, "session.text.ended"))
        try t.progress.addText(self.a, if (same(event, "session.reasoning.ended")) .reasoning else .assistant, field(data, "text"), .message)
    else
        false;
    if (changed) try self.update(t, true);
}

fn start(self: *Self, id: Str, data: Obj) !void {
    if (self.active.getPtr(id)) |t| {
        if (try t.setInput(self.a, data)) try self.update(t, false);
        return;
    }
    const tool = blk: {
        const key = try self.a.dupe(u8, id);
        errdefer self.a.free(key);
        const name = try self.a.dupe(u8, field(data, "name"));
        errdefer self.a.free(name);
        const gop = try self.active.getOrPut(self.a, key);
        gop.value_ptr.* = .{ .id = key, .name = name };
        break :blk gop.value_ptr;
    };
    _ = try tool.setInput(self.a, data);
    _ = try self.bind(tool, childId(data));
    const payload = try tool.payload(self.a);
    defer self.a.free(payload);
    self.sink.emit(.{ .kind = .tool_start, .id = id, .title = tool.name, .text = payload, .status = "inProgress", .replace = payload.len > 0 });
    self.sink.emit(.{ .kind = .stream_pause });
}

fn finish(self: *Self, id: Str, data: Obj, failed: bool) !void {
    const output = result(data, failed);
    var combined: std.ArrayList(u8) = .empty;
    defer combined.deinit(self.a);
    if (self.active.fetchRemove(id)) |kv| {
        var t = kv.value;
        defer t.deinit(self.a);
        _ = try t.setInput(self.a, data);
        const cid = childId(data);
        if (!same(cid, t.child)) _ = try self.bind(&t, cid);
        const payload = try t.payload(self.a);
        defer self.a.free(payload);
        if (payload.len > 0) {
            try combined.appendSlice(self.a, payload);
            if (output.len > 0) {
                try combined.append(self.a, '\n');
                try combined.appendSlice(self.a, output);
            }
        }
    }
    self.sink.emit(.{ .kind = .tool_end, .id = id, .text = if (combined.items.len > 0) combined.items else output, .status = if (failed) "failed" else "completed", .replace = true });
}

/// Return true when the event is tool-related or outside the parent session.
/// Callers handle only the remaining parent text, usage and lifecycle events.
pub fn consume(self: *Self, event: Str, data: Obj) !bool {
    if (same(event, "session.created") or same(event, "session.updated")) {
        const info = object(data, "info") orelse object(data, "session") orelse data;
        if (same(first(info, &.{ "parentID", "parentId", "parent_id" }), self.session))
            try self.announce(field(info, "id"), info, same(event, "session.created"));
        return true;
    }
    const session = first(data, &.{ "sessionID", "sessionId", "session_id" });
    if (!same(session, self.session)) {
        if (self.owner(session)) |t| try self.progress(t, event, data);
        return true;
    }
    if (same(event, "job.started") or same(event, "job.updated")) {
        try self.announce(childId(data), data, same(event, "job.started"));
        return true;
    }
    if (!std.mem.startsWith(u8, event, "session.tool.")) return false;
    const id = field(data, "id");
    if (id.len == 0) return true;
    if (same(event, "session.tool.input.started")) {
        try self.start(id, data);
    } else if (same(event, "session.tool.success") or same(event, "session.tool.failed")) {
        try self.finish(id, data, same(event, "session.tool.failed"));
    } else if (self.active.getPtr(id)) |t| {
        if (same(event, "session.tool.input.delta")) {
            const delta = first(data, &.{ "delta", "partial" });
            if (t.input.items.len + delta.len <= 64 * 1024) try t.input.appendSlice(self.a, delta);
        } else if (same(event, "session.tool.running") or same(event, "session.tool.updated")) {
            const changed = try t.setInput(self.a, data);
            if (try self.bind(t, childId(data)) or changed) try self.update(t, false);
        }
    }
    return true;
}

test "OpenCode concurrent tasks only receive their own steps and ignore late child replies" {
    const t = std.testing;
    const Record = struct {
        count: usize = 0,
        id: [64]u8 = undefined,
        body: [4096]u8 = undefined,
        event: core.TurnEvent = .{ .kind = .stream_pause },

        fn emit(ctx: *anyopaque, event: core.TurnEvent) void {
            const rec: *@This() = @ptrCast(@alignCast(ctx));
            if (event.kind == .stream_pause) return;
            rec.count += 1;
            rec.event = event;
            rec.event.id = std.fmt.bufPrint(&rec.id, "{s}", .{event.id}) catch unreachable;
            rec.event.text = std.fmt.bufPrint(&rec.body, "{s}", .{event.text}) catch unreachable;
        }

        fn send(tools: *Self, event: Str, data: Str) !void {
            const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, data, .{});
            defer parsed.deinit();
            try t.expect(try tools.consume(event, parsed.value.object));
        }
    };
    var rec: Record = .{};
    var tools: Self = .{ .a = t.allocator, .session = "root", .sink = .{ .ctx = &rec, .emit_fn = Record.emit } };
    defer tools.deinit();
    const send = Record.send;
    try send(&tools, "session.tool.input.started",
        \\{"sessionID":"root","id":"a","name":"task","input":{"prompt":"A"}}
    );
    try send(&tools, "session.tool.input.started",
        \\{"sessionID":"root","id":"b","name":"task","input":{"prompt":"B"}}
    );
    try send(&tools, "session.created",
        \\{"info":{"parentID":"root","id":"child-a"}}
    );
    try send(&tools, "session.text.ended",
        \\{"sessionID":"child-a","text":"unbound"}
    );
    try t.expectEqual(2, rec.count);
    try send(&tools, "job.started",
        \\{"sessionID":"root","callID":"a","childSessionID":"child-a"}
    );
    try t.expectEqualStrings("a", rec.event.id);
    try send(&tools, "session.created",
        \\{"parentID":"root","id":"child-b"}
    );
    try t.expectEqualStrings("b", rec.event.id);
    try send(&tools, "session.text.ended",
        \\{"sessionID":"child-a","text":"response from A"}
    );
    try t.expectEqualStrings("a", rec.event.id);
    try t.expect(rec.event.background);
    try t.expect(std.mem.indexOf(u8, rec.event.text, "response from A") != null);
    try send(&tools, "session.tool.input.started",
        \\{"sessionID":"child-b","id":"step","name":"read"}
    );
    try send(&tools, "session.tool.failed",
        \\{"sessionID":"child-b","id":"step","error":{"message":"missing"}}
    );
    try t.expectEqualStrings("b", rec.event.id);
    try t.expect(std.mem.indexOf(u8, rec.event.text, "missing") != null);
    try t.expect(std.mem.indexOf(u8, rec.event.text, "response from A") == null);
    try send(&tools, "session.tool.success",
        \\{"sessionID":"root","id":"a","content":"done"}
    );
    try t.expect(rec.event.kind == .tool_end);
    try t.expect(std.mem.endsWith(u8, rec.event.text, "\ndone"));
    try t.expect(std.mem.indexOf(u8, rec.event.text, "response from A") != null);
    const count = rec.count;
    try send(&tools, "session.text.ended",
        \\{"sessionID":"child-a","text":"late"}
    );
    try t.expectEqual(count, rec.count);
    const parent = try std.json.parseFromSlice(std.json.Value, t.allocator, "{\"sessionID\":\"root\"}", .{});
    defer parent.deinit();
    try t.expect(!try tools.consume("session.execution.succeeded", parent.value.object));
}
