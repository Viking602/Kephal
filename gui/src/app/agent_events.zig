//! Identify the operation that produced a timeline row. A command, its
//! arguments and stdout can all contain agent names without invoking one.
const std = @import("std");
const Str = []const u8;

pub const Event = enum { none, delegate, peer, control, wait, status };

pub const agySpawnBody = @import("shared").agy_transcript.spawnBody;

// Runtimes differ in case, underscore and hyphen spelling (filePath/File_Path).
pub fn nameIs(s: Str, expected: Str) bool {
    if (std.mem.startsWith(u8, s, "_") != std.mem.startsWith(u8, expected, "_")) return false;
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < s.len and (s[i] == '_' or s[i] == '-')) i += 1;
        while (j < expected.len and (expected[j] == '_' or expected[j] == '-')) j += 1;
        if (i == s.len or j == expected.len) return i == s.len and j == expected.len;
        if (std.ascii.toLower(s[i]) != std.ascii.toLower(expected[j])) return false;
        i += 1;
        j += 1;
    }
}

pub fn oneOf(s: Str, names: []const Str) bool {
    for (names) |name| if (nameIs(s, name)) return true;
    return false;
}

pub fn leaf(raw: Str) Str {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.lastIndexOf(u8, s, " / ")) |i| {
        if (std.mem.indexOfAny(u8, s[0..i], " \t\r\n/\\") != null) return s;
        s = s[i + 3 ..];
    }
    if (std.mem.indexOfAny(u8, s, " \t\r\n/\\") != null) return s;
    if (std.mem.lastIndexOfScalar(u8, s, '.')) |i| s = s[i + 1 ..];
    if (std.mem.lastIndexOf(u8, s, "__")) |i| s = s[i + 2 ..];
    if (std.ascii.startsWithIgnoreCase(s, "mcp_kephal_")) s = s["mcp_kephal_".len..];
    return s;
}

pub fn isWrapper(name: Str) bool {
    return oneOf(name, &.{ "call_mcp_tool", "call_tool", "tool", "mcp", "" });
}

// Count changes also run in the store, outside the view's frame arena.
// Borrow just the top-level tool name and skip arguments without building a
// JSON tree. A second JSON document after the call belongs to its result.
fn wrappedName(text: Str) !Str {
    var bytes: [512]u8 = undefined;
    var stack = std.heap.FixedBufferAllocator.init(&bytes);
    var scanner = std.json.Scanner.initCompleteInput(stack.allocator(), text);
    defer scanner.deinit();
    if (try scanner.next() != .object_begin) return "";
    var name: Str = "";
    var tool: Str = "";
    while (true) {
        const key = switch (try scanner.next()) {
            .string => |key| key,
            .object_end => return if (tool.len > 0) tool else name,
            else => return "",
        };
        const kind = try scanner.peekNextTokenType();
        switch (kind) {
            .array_end, .object_end, .end_of_document => return "",
            else => {},
        }
        if (kind == .string and oneOf(key, &.{ "toolName", "tool", "name" })) {
            const value = switch (try scanner.next()) {
                .string => |value| value,
                else => return "",
            };
            if (value.len == 0) continue;
            if (nameIs(key, "toolName")) return value;
            if (nameIs(key, "tool")) tool = value else name = value;
        } else try scanner.skipValue();
    }
}

pub fn operation(title: Str, text: Str) Str {
    var raw = std.mem.trim(u8, title, " \r\n\t");
    if (std.mem.indexOf(u8, raw, " · ")) |i| raw = raw[0..i];
    var args = std.mem.trim(u8, text, " \r\n\t");
    if (std.mem.indexOf(u8, raw, " {")) |i| {
        if (args.len == 0) args = raw[i + 1 ..];
        raw = raw[0..i];
    }
    const name = leaf(raw);
    if (!isWrapper(name)) return name;
    if (std.ascii.startsWithIgnoreCase(args, "arguments:")) args = args["arguments:".len..];
    return leaf(wrappedName(args) catch "");
}

fn activityEvent(text: Str) Event {
    const Activity = struct { kind: enum { started, interacted, completed, interrupted }, agentThreadId: Str };
    var bytes: [512]u8 = undefined;
    var stack = std.heap.FixedBufferAllocator.init(&bytes);
    const activity = std.json.parseFromSliceLeaky(Activity, stack.allocator(), text, .{ .ignore_unknown_fields = true }) catch return .none;
    if (activity.agentThreadId.len == 0) return .none;
    return switch (activity.kind) {
        .started => .delegate,
        .interacted => .control,
        .completed, .interrupted => .status,
    };
}

fn swarmEvent(text: Str) Event {
    const Swarm = struct { action: Str = "" };
    var bytes: [512]u8 = undefined;
    var stack = std.heap.FixedBufferAllocator.init(&bytes);
    // ACP appends output to the call. Read exactly one argument object,
    // leaving both plain output and any subsequent JSON untouched.
    var scanner = std.json.Scanner.initCompleteInput(stack.allocator(), text);
    defer scanner.deinit();
    const sw = std.json.innerParse(Swarm, stack.allocator(), &scanner, .{
        .ignore_unknown_fields = true,
        .max_value_len = text.len,
        .allocate = .alloc_if_needed,
    }) catch return .control;
    if (nameIs(sw.action, "add")) return .delegate;
    return .control;
}

pub fn classify(kind: Str, title: Str, text: Str) Event {
    if (std.mem.eql(u8, kind, "subagent")) return .delegate;
    if (std.mem.eql(u8, kind, "peer") or std.mem.eql(u8, kind, "handoff")) return .peer;
    if (!std.mem.eql(u8, kind, "tool") and !std.mem.eql(u8, kind, "trace")) return .none;
    // The operation is already explicit. A command or its output can
    // mention an agent, but cannot turn a shell step into an agent event.
    if (std.mem.startsWith(u8, title, "Shell · ")) return .none;
    const op = operation(title, text);
    if (nameIs(op, "subAgentActivity")) return activityEvent(text);
    if (nameIs(op, "swarm")) return swarmEvent(text);
    const collab = std.ascii.startsWithIgnoreCase(op, "collab:");
    const name = if (collab) op["collab:".len..] else op;
    if (oneOf(name, &.{ "agent", "task", "spawn_agent", "delegate_task", "subagent", "subagent_start", "invoke_subagent", "run_subagent", "spawn_subagent", "run_workflow" })) return .delegate;
    if (oneOf(name, &.{ "send_message", "message_send" })) return .peer;
    if (oneOf(name, &.{ "wait", "wait_agent", "subagent_wait" })) return .wait;
    if (nameIs(name, "subagent_status")) return .status;
    if (collab or oneOf(name, &.{ "list_agents", "subagent_cancel", "subagent_close", "subagent_followup", "close_agent", "resume_agent", "manage_subagents", "define_subagent", "send_input", "taskoutput" })) return .control;
    return .none;
}

test "Codex native activities only count the start of an identified child" {
    const expect = std.testing.expectEqual;
    try expect(Event.delegate, classify("tool", "subAgentActivity", "{\"type\":\"subAgentActivity\",\"model\":null,\"kind\":\"started\",\"agentThreadId\":\"c\",\"agentPath\":\"/root/ui\"}"));
    try expect(Event.control, classify("tool", "subAgentActivity", "{\"kind\":\"interacted\",\"agentThreadId\":\"c\"}"));
    try expect(Event.status, classify("tool", "subAgentActivity", "{\"kind\":\"completed\",\"agentThreadId\":\"c\"}"));
    try expect(Event.status, classify("tool", "subAgentActivity", "{\"kind\":\"interrupted\",\"agentThreadId\":\"c\"}"));
    try expect(Event.none, classify("tool", "subAgentActivity", "{\"kind\":\"started\"}"));
    try expect(Event.none, classify("tool", "subAgentActivity", "{\"arguments\":{\"kind\":\"started\",\"agentThreadId\":\"c\"}}"));
}

test "only tool identities can delegate, never command text, output, argument names or control calls" {
    const expect = std.testing.expectEqual;
    for ([_]Str{ "Agent", "Task", "collab:spawnAgent", "spawn_agent", "invoke_subagent", "mcp__kephal__delegate_task", "kephal / delegate_task", "kephal.delegate_task" }) |title|
        try expect(Event.delegate, classify("tool", title, ""));
    for ([_]Str{ "Shell · rg subagent", "Shell · ls /tmp/subagent.zig", "Shell · cat mcp__kephal__delegate_task", "File subagent_card.zig", "read_subagent_notes", "git grep send_message", "git show main / subagent" }) |title|
        try expect(Event.none, classify("tool", title, "{\"ToolName\":\"delegate_task\"}"));
    try expect(Event.none, classify("assistant", "spawn_agent", ""));
    try expect(Event.control, classify("tool", "call_mcp_tool", "{\"Arguments\":{\"ToolName\":\"delegate_task\"},\"ToolName\":\"list_agents\"}"));
    try expect(Event.none, classify("tool", "call_mcp_tool", "{\"Arguments\":{\"name\":\"delegate_task\"}}"));
    try expect(Event.delegate, classify("tool", "call_tool", "{\"name\":\"kephal.delegate_task\"}\n{\"result\":true}"));
    try expect(Event.wait, classify("tool", "tool", "{\"toolName\":\"subagent_wait\"}"));
    try expect(Event.status, classify("tool", "mcp__kephal__subagent_status", ""));
    try expect(Event.control, classify("tool", "mcp__kephal__subagent_close", ""));
    try expect(Event.control, classify("tool", "manage_subagents", "{\"Action\":\"kill\",\"ConversationIds\":[\"c1\"]}"));
    try expect(Event.delegate, classify("tool", "swarm", "{\"action\":\"add\",\"name\":\"worker\",\"brief\":\"Check\"}"));
    try expect(Event.delegate, classify("tool", "swarm", "{\"action\":\"add\",\"brief\":\"nested } brace\"}\nstarted"));
    try expect(Event.delegate, classify("tool", "swarm", "{\"action\":\"add\"}\n{\"action\":\"kill\"}"));
    try expect(Event.control, classify("tool", "swarm", "{\"action\":\"kill\"}\n{\"action\":\"add\"}"));
    try expect(Event.control, classify("tool", "swarm", "{\"action\":\nnot-json"));
    try expect(Event.control, classify("tool", "swarm", "{\"action\":\"kill\",\"name\":\"worker\"}"));
    try expect(Event.delegate, classify("tool", "run_workflow", "{\"Description\":\"Audit\"}"));
    try expect(Event.control, classify("tool", "define_subagent", "{\"Name\":\"reviewer\"}"));
    try expect(Event.control, classify("tool", "resume_agent", "{\"id\":\"c1\"}"));
    try expect(Event.none, classify("tool", "call_mcp_tool", "{\"Arguments\":"));
}
