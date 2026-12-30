//! Bounded preview embedded in a native child tool. Providers supply events,
//! and this module owns matching, UTF-8 limits and the shared card format.
const std = @import("std");
const A = std.mem.Allocator;
const Str = []const u8;
const Self = @This();
const max_steps = 64;
pub const max_text = 2048;
const max_arguments = 1024;

pub const TextKind = enum { assistant, reasoning };
pub const Metadata = struct {
    agent_id: Str = "",
    child_thread_id: Str = "",
    running: bool = false,
};

const Step = struct {
    kind: Str,
    id: Str = "",
    name: Str = "",
    arguments: Str = "",
    text: std.ArrayList(u8) = .empty,
    text_clipped: bool = false,
    output: Str = "",
    status: Str = "completed",

    fn deinit(step: *Step, a: A) void {
        a.free(step.id);
        a.free(step.name);
        a.free(step.arguments);
        step.text.deinit(a);
        a.free(step.output);
    }

    pub fn jsonStringify(step: Step, out: *std.json.Stringify) !void {
        try out.beginObject();
        inline for (.{ "kind", "id", "name" }) |key| {
            const value = @field(step, key);
            if (value.len > 0) {
                try out.objectField(key);
                try out.write(value);
            }
        }
        if (step.arguments.len > 0) {
            try out.objectField("arguments");
            try out.beginWriteRaw();
            try out.writer.writeAll(step.arguments);
            out.endWriteRaw();
        }
        if (step.text.items.len > 0) {
            try out.objectField("text");
            try out.write(step.text.items);
        }
        if (step.output.len > 0) {
            try out.objectField("output");
            try out.write(step.output);
        }
        try out.objectField("status");
        try out.write(step.status);
        try out.endObject();
    }
};

steps: std.ArrayList(Step) = .empty,
total: usize = 0,
previous_delta: ?TextKind = null,

pub fn bounded(raw: Str, limit: usize) Str {
    if (raw.len <= limit) return raw;
    var end = limit;
    while (end > 0 and raw[end] & 0xc0 == 0x80) end -= 1;
    return raw[0..end];
}

pub fn deinit(self: *Self, a: A) void {
    for (self.steps.items) |*step| step.deinit(a);
    self.steps.deinit(a);
    self.* = .{};
}

/// Whole messages remain separate. A streaming provider may split words
/// or whitespace across events, so deltas are joined before truncation.
pub fn addText(self: *Self, a: A, kind: TextKind, value: Str, mode: enum { message, delta }) !bool {
    const text = if (mode == .delta) value else std.mem.trim(u8, value, " \t\r\n");
    if (text.len == 0) return false;
    if (mode == .delta and self.previous_delta == kind) {
        if (self.total > max_steps) return false;
        const last = &self.steps.items[self.steps.items.len - 1];
        if (last.text_clipped) return false;
        const extra = bounded(text, max_text - last.text.items.len);
        try last.text.appendSlice(a, extra);
        // Once a code point does not fit, later bytes must not fill its gap.
        last.text_clipped = extra.len < text.len;
        return extra.len != 0;
    }
    if (self.steps.items.len < max_steps) {
        var step = Step{ .kind = @tagName(kind), .text_clipped = text.len > max_text };
        errdefer step.deinit(a);
        try step.text.appendSlice(a, bounded(text, max_text));
        try self.steps.append(a, step);
    }
    self.previous_delta = if (mode == .delta) kind else null;
    self.total += 1;
    return true;
}

fn find(self: *Self, id: Str) ?*Step {
    if (id.len == 0) return null;
    for (self.steps.items) |*step| if (std.mem.eql(u8, id, step.id)) return step;
    return null;
}

pub fn beginTool(self: *Self, a: A, id: Str, name: Str, input: ?std.json.Value) !bool {
    if (name.len == 0 or self.find(id) != null) return false;
    if (self.steps.items.len < max_steps) {
        var step = Step{ .kind = "tool", .status = "inProgress" };
        errdefer step.deinit(a);
        step.id = try a.dupe(u8, id);
        step.name = try a.dupe(u8, name);
        if (input) |value| if (value != .null) {
            // An oversized argument must not leave an incomplete JSON token.
            var buf: [max_arguments]u8 = undefined;
            var writer = std.Io.Writer.fixed(&buf);
            if (std.json.Stringify.value(value, .{}, &writer)) |_| {
                step.arguments = try a.dupe(u8, writer.buffered());
            } else |_| {}
        };
        try self.steps.append(a, step);
    }
    self.previous_delta = null;
    self.total += 1;
    return true;
}

pub fn finishTool(self: *Self, a: A, id: Str, output: Str, failed: bool) !bool {
    const step = self.find(id) orelse return false;
    const next_status: Str = if (failed) "failed" else "completed";
    const clipped = bounded(output, max_text);
    const changed = clipped.len > 0 and !std.mem.eql(u8, clipped, step.output);
    if (!changed and std.mem.eql(u8, next_status, step.status)) return false;
    if (changed) {
        const owned = try a.dupe(u8, clipped);
        a.free(step.output);
        step.output = owned;
    }
    step.status = next_status;
    return true;
}

pub fn encode(self: *const Self, a: A, input: Str, meta: Metadata) ![]u8 {
    if (self.total == 0 and meta.agent_id.len == 0 and meta.child_thread_id.len == 0 and !meta.running)
        return a.dupe(u8, input);
    // A provider may still be streaming the parent arguments. Never splice
    // partial JSON or let user-supplied fields replace child metadata.
    var base = std.json.parseFromSlice(std.json.Value, a, input, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
    defer if (base) |*parsed| parsed.deinit();
    var result = std.Io.Writer.Allocating.init(a);
    defer result.deinit();
    var out = std.json.Stringify{ .writer = &result.writer };
    try out.beginObject();
    if (base) |parsed| if (parsed.value == .object) {
        var it = parsed.value.object.iterator();
        while (it.next()) |kv| {
            const key = kv.key_ptr.*;
            if (std.mem.eql(u8, key, "_steps") or std.mem.eql(u8, key, "_stepCount") or
                std.mem.eql(u8, key, "agentId") or std.mem.eql(u8, key, "childThreadId") or
                (meta.running and std.mem.eql(u8, key, "state"))) continue;
            try out.objectField(key);
            try out.write(kv.value_ptr.*);
        }
    };
    if (meta.agent_id.len > 0) {
        try out.objectField("agentId");
        try out.write(meta.agent_id);
    }
    if (meta.child_thread_id.len > 0) {
        try out.objectField("childThreadId");
        try out.write(meta.child_thread_id);
    }
    if (meta.running) {
        try out.objectField("state");
        try out.write("running");
    }
    if (self.total > 0) {
        try out.objectField("_stepCount");
        try out.write(self.total);
        try out.objectField("_steps");
        try out.write(self.steps.items);
    }
    try out.endObject();
    return result.toOwnedSlice();
}

test "child progress merges deltas, matches tool IDs and keeps trusted metadata unique" {
    const t = std.testing;
    const a = t.allocator;
    var progress: Self = .{};
    defer progress.deinit(a);
    try t.expect(try progress.addText(a, .reasoning, "Reading ", .delta));
    try t.expect(try progress.addText(a, .reasoning, "source", .delta));
    try t.expect(try progress.beginTool(a, "a", "read", .{ .string = "src" }));
    try t.expect(!try progress.beginTool(a, "a", "read", null));
    try t.expect(!try progress.finishTool(a, "unknown", "unrelated", false));
    try t.expect(try progress.finishTool(a, "a", "missing", true));
    try t.expect(!try progress.finishTool(a, "a", "missing", true));
    const payload = try progress.encode(a,
        \\{"prompt":"inspect","agentId":"stale","_steps":[{}],"_stepCount":42}
    , .{ .agent_id = "verified", .running = true });
    defer a.free(payload);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, payload, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try t.expectEqualStrings("verified", obj.get("agentId").?.string);
    try t.expectEqualStrings("inspect", obj.get("prompt").?.string);
    try t.expectEqualStrings("running", obj.get("state").?.string);
    try t.expectEqual(2, obj.get("_stepCount").?.integer);
    const rows = obj.get("_steps").?.array.items;
    try t.expectEqualStrings("Reading source", rows[0].object.get("text").?.string);
    try t.expectEqualStrings("src", rows[1].object.get("arguments").?.string);
    try t.expectEqualStrings("failed", rows[1].object.get("status").?.string);
    try t.expectEqualStrings("missing", rows[1].object.get("output").?.string);
}

test "a clipped delta keeps a valid UTF-8 prefix across later chunks" {
    const t = std.testing;
    const a = t.allocator;
    var progress: Self = .{};
    defer progress.deinit(a);
    const prefix: [max_text - 1]u8 = @splat('x');
    try t.expect(try progress.addText(a, .assistant, &prefix, .delta));
    try t.expect(!try progress.addText(a, .assistant, "读", .delta));
    try t.expect(!try progress.addText(a, .assistant, "z", .delta));
    const payload = try progress.encode(a, "{}", .{});
    defer a.free(payload);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, payload, .{});
    defer parsed.deinit();
    const rows = parsed.value.object.get("_steps").?.array.items;
    try t.expectEqualStrings(&prefix, rows[0].object.get("text").?.string);
}

test "child progress bounds retained data and always emits valid JSON for partial parent input" {
    const t = std.testing;
    const a = t.allocator;
    var progress: Self = .{};
    defer progress.deinit(a);
    const big = try a.alloc(u8, 3072);
    defer a.free(big);
    for (0..1024) |i| @memcpy(big[i * 3 ..][0..3], "读");
    _ = try progress.beginTool(a, "id", "tool", .{ .string = big });
    _ = try progress.finishTool(a, "id", big, false);
    for (0..100) |_| _ = try progress.addText(a, .assistant, "result", .message);
    const payload = try progress.encode(a, "{\"prompt\":{bad}", .{ .child_thread_id = "child" });
    defer a.free(payload);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, payload, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try t.expectEqual(101, obj.get("_stepCount").?.integer);
    const rows = obj.get("_steps").?.array.items;
    try t.expectEqual(64, rows.len);
    try t.expect(rows[0].object.get("arguments") == null);
    try t.expectEqual(2046, rows[0].object.get("output").?.string.len);
}
