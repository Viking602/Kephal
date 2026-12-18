//! Only a completed provider turn can produce actionable calls. Deltas are
//! accumulated privately, never forwarded to the dispatcher.
const std = @import("std");
const llm = @import("../llm.zig");
const Wire = @import("../models.zig").Wire;
const Allocator = std.mem.Allocator;
const V = std.json.Value;
const Str = []const u8;
const max_text = 512 * 1024;
const max_args = 32 * 1024;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn get(v: V, key: Str) V {
    if (v != .object) return .null;
    return v.object.get(key) orelse .null;
}
fn str(v: V, key: Str) Str {
    const value = get(v, key);
    return if (value == .string) value.string else "";
}
fn array(v: V, key: Str) ![]const V {
    const value = get(v, key);
    if (value != .array) return error.InvalidModelResponse;
    return value.array.items;
}
fn indexOf(v: V) !usize {
    const index = get(v, "index");
    if (index != .integer or index.integer < 0 or index.integer > 4096) return error.InvalidModelResponse;
    return @intCast(index.integer);
}

const Partial = struct {
    index: usize,
    id: Str,
    name: llm.Name,
    signature: Str = "",
    arguments: std.ArrayList(u8) = .empty,

    fn append(p: *Partial, ar: Allocator, data: Str) !void {
        if (p.arguments.items.len + data.len > max_args) return error.InvalidBotCall;
        try p.arguments.appendSlice(ar, data);
    }
};

const Turn = struct {
    ar: Allocator,
    tools: bool,
    text: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(llm.Call) = .empty,
    parts: std.ArrayList(Partial) = .empty,
    end: bool = false,
    reason: bool = false,
    block: ?usize = null,
    deltas: std.ArrayList(u8) = .empty,

    fn append(t: *Turn, value: Str) !void {
        if (t.text.items.len + value.len > max_text) return error.BotAnswerTooLong;
        try t.text.appendSlice(t.ar, value);
    }

    fn begin(t: *Turn, index: usize, id: Str, name: Str, optional_id: bool) !*Partial {
        if (!t.tools) return error.UnexpectedBotTool;
        const tool = std.meta.stringToEnum(llm.Name, name) orelse return error.UnexpectedBotTool;
        if ((!optional_id and id.len == 0) or id.len > 512 or t.parts.items.len >= llm.max_calls) return error.InvalidBotCall;
        for (t.parts.items) |part| {
            if (index == part.index or (id.len != 0 and eq(id, part.id))) return error.DuplicateBotCall;
        }
        const part = try t.parts.addOne(t.ar);
        part.* = .{ .index = index, .id = try t.ar.dupe(u8, id), .name = tool };
        return part;
    }

    fn finish(t: *Turn) !llm.Result {
        if (!t.end or t.block != null) return error.IncompleteBotReply;
        for (t.parts.items) |p| {
            var call = try llm.Call.parse(t.ar, p.name, p.id, p.arguments.items);
            call.signature = p.signature;
            try t.calls.append(t.ar, call);
        }
        const text = std.mem.trim(u8, t.text.items, " \t\r\n");
        if (text.len == 0 and t.calls.items.len == 0) return error.EmptyBotReply;
        return .{ .text = text, .calls = t.calls.items };
    }

    fn responseItem(t: *Turn, item: V) !void {
        const kind = str(item, "type");
        const status = str(item, "status");
        if (status.len > 0 and !eq(status, "completed")) return error.IncompleteBotReply;
        if (eq(kind, "function_call")) {
            const p = try t.begin(t.parts.items.len, str(item, "call_id"), str(item, "name"), false);
            try p.append(t.ar, str(item, "arguments"));
        } else if (eq(kind, "message")) {
            for (try array(item, "content")) |block| {
                if (eq(str(block, "type"), "refusal")) return error.BotModelRefusal;
                if (eq(str(block, "type"), "output_text")) try t.append(str(block, "text"));
            }
        } else if (!eq(kind, "reasoning") and !eq(kind, "compaction")) return error.UnexpectedBotTool;
    }

    fn responses(t: *Turn, event: V, sse: bool) !void {
        const kind = str(event, "type");
        if (eq(kind, "response.failed") or eq(kind, "response.incomplete") or eq(kind, "response.cancelled")) return error.IncompleteBotReply;
        if (sse and eq(kind, "response.output_item.done")) return t.responseItem(get(event, "item"));
        if (sse and eq(kind, "response.output_text.delta")) {
            const chunk = str(event, "delta");
            if (t.deltas.items.len + chunk.len > max_text) return error.BotAnswerTooLong;
            try t.deltas.appendSlice(t.ar, chunk);
        }
        if (sse and !eq(kind, "response.completed")) return;
        const response = if (sse) get(event, "response") else event;
        const status = str(response, "status");
        if (response != .object or get(response, "error") != .null or !eq(status, "completed")) return error.IncompleteBotReply;
        // Some Codex-compatible streams carry output only in item.done. A populated
        // terminal output is authoritative and must not be appended a second time.
        if (get(response, "output") != .null) {
            const items = try array(response, "output");
            if (items.len > 0) {
                t.text.clearRetainingCapacity();
                t.parts.clearRetainingCapacity();
                for (items) |item| try t.responseItem(item);
            }
        }
        if (t.text.items.len == 0) t.text = t.deltas;
        t.end = true;
    }

    fn completeReason(t: *Turn, value: Str, with_tools: Str, plain: Str) !void {
        if (t.reason or !eq(value, if (t.parts.items.len > 0) with_tools else plain)) return error.IncompleteBotReply;
        t.reason = true;
    }

    fn chat(t: *Turn, root: V, sse: bool) !void {
        const choices = try array(root, "choices");
        if (choices.len == 0 and sse) return; // Usage-only event.
        if (choices.len != 1 or t.reason) return error.InvalidModelResponse;
        const c = choices[0];
        if (get(c, "index") != .null and try indexOf(c) != 0) return error.InvalidModelResponse;
        const m = get(c, if (sse) "delta" else "message");
        const role = str(m, "role");
        if ((role.len > 0 and !eq(role, "assistant")) or get(m, "refusal") != .null) return error.BotModelRefusal;
        if (get(m, "function_call") != .null) return error.UnexpectedBotTool;
        try t.append(str(m, "content"));
        if (get(m, "tool_calls") != .null) for (try array(m, "tool_calls"), 0..) |call, pos| {
            const idx = if (sse) try indexOf(call) else pos;
            const f = get(call, "function");
            const id = str(call, "id");
            const name = str(f, "name");
            const kind = str(call, "type");
            if (kind.len > 0 and !eq(kind, "function")) return error.UnexpectedBotTool;
            const p = for (t.parts.items) |*existing| {
                if (existing.index == idx) {
                    if ((name.len > 0 and !eq(name, @tagName(existing.name))) or (id.len > 0 and !eq(existing.id, id))) return error.InvalidBotCall;
                    break existing;
                }
            } else try t.begin(idx, id, name, false);
            try p.append(t.ar, str(f, "arguments"));
        };
        if (get(c, "finish_reason") != .null) {
            try t.completeReason(str(c, "finish_reason"), "tool_calls", "stop");
            if (!sse) t.end = true;
        }
    }

    fn anthropicBlock(t: *Turn, b: V, index: usize) !void {
        const kind = str(b, "type");
        if (eq(kind, "text")) return t.append(str(b, "text"));
        if (eq(kind, "thinking") or eq(kind, "redacted_thinking")) return;
        if (!eq(kind, "tool_use")) return error.UnexpectedBotTool;
        const p = try t.begin(index, str(b, "id"), str(b, "name"), false);
        const args = get(b, "input");
        if (args == .object and args.object.count() > 0) try p.append(t.ar, try std.json.Stringify.valueAlloc(t.ar, args, .{}));
    }

    fn anthropic(t: *Turn, root: V, sse: bool) !void {
        if (!sse) {
            if (!eq(str(root, "role"), "assistant")) return error.InvalidModelResponse;
            for (try array(root, "content"), 0..) |b, idx| try t.anthropicBlock(b, idx);
            try t.completeReason(str(root, "stop_reason"), "tool_use", "end_turn");
            t.end = true;
            return;
        }
        const kind = str(root, "type");
        const delta = get(root, "delta");
        if (eq(kind, "content_block_start")) {
            if (t.block != null or t.reason) return error.InvalidModelResponse;
            t.block = try indexOf(root);
            try t.anthropicBlock(get(root, "content_block"), t.block.?);
        } else if (eq(kind, "content_block_delta")) {
            if (t.block == null or t.block.? != try indexOf(root)) return error.InvalidModelResponse;
            if (eq(str(delta, "type"), "text_delta")) try t.append(str(delta, "text"));
            if (eq(str(delta, "type"), "input_json_delta")) {
                const p = t.parts.getLastOrNull() orelse return error.InvalidBotCall;
                if (p.index != t.block.?) return error.InvalidBotCall;
                try t.parts.items[t.parts.items.len - 1].append(t.ar, str(delta, "partial_json"));
            }
        } else if (eq(kind, "content_block_stop")) {
            if (t.block == null or t.block.? != try indexOf(root)) return error.InvalidModelResponse;
            t.block = null;
        } else if (eq(kind, "message_delta") and get(delta, "stop_reason") != .null) {
            try t.completeReason(str(delta, "stop_reason"), "tool_use", "end_turn");
        } else if (eq(kind, "message_stop")) t.end = t.reason;
    }

    fn google(t: *Turn, root: V) !void {
        if (str(get(root, "promptFeedback"), "blockReason").len != 0) return error.BotModelRefusal;
        const candidates = try array(root, "candidates");
        if (candidates.len != 1) return error.InvalidModelResponse;
        const candidate = candidates[0];
        const content = get(candidate, "content");
        if (get(content, "parts") != .null) for (try array(content, "parts")) |part| {
            const thought = get(part, "thought");
            if (thought == .bool and thought.bool) continue;
            if (get(part, "functionCall") != .null) {
                const f = get(part, "functionCall");
                const p = try t.begin(t.parts.items.len, str(f, "id"), str(f, "name"), true);
                p.signature = try t.ar.dupe(u8, str(part, "thoughtSignature"));
                const args = get(f, "args");
                if (args != .object) return error.InvalidBotCall;
                try p.append(t.ar, try std.json.Stringify.valueAlloc(t.ar, args, .{}));
            } else if (get(part, "text") != .null) {
                try t.append(str(part, "text"));
            } else return error.UnexpectedBotTool;
        };
        if (get(candidate, "finishReason") != .null) {
            if (!eq(str(candidate, "finishReason"), "STOP")) return error.IncompleteBotReply;
            t.end = true;
        }
    }

    fn consume(t: *Turn, ar: Allocator, wire: Wire, data: Str, sse: bool) !void {
        if (sse and eq(data, "[DONE]")) {
            if (wire == .completions) t.end = t.reason;
            if (!t.end) return error.IncompleteBotReply;
            return;
        }
        if (t.end) return error.InvalidModelResponse;
        const event = std.json.parseFromSliceLeaky(V, ar, data, .{}) catch return error.InvalidModelResponse;
        if (event != .object or get(event, "error") != .null or eq(str(event, "type"), "error")) return error.BotProviderFailure;
        switch (wire) {
            .responses => try t.responses(event, sse),
            .completions => try t.chat(event, sse),
            .anthropic => try t.anthropic(event, sse),
            .google => try t.google(event),
        }
    }
};

// Decoding a complete record may publish text. Only finish() can return tool calls.
pub const Stream = struct {
    wire: Wire,
    turn: Turn,
    observer: ?llm.Observer,
    scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    line: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    cr: bool = false,

    pub fn init(ar: Allocator, wire: Wire, tools: bool, observer: ?llm.Observer) Stream {
        return .{ .wire = wire, .turn = .{ .ar = ar, .tools = tools }, .observer = observer };
    }

    pub fn deinit(s: *Stream) void {
        s.scratch.deinit();
    }

    fn endLine(s: *Stream) !void {
        const line = s.line.items;
        defer s.line.clearRetainingCapacity();
        if (line.len == 0) {
            if (s.data.items.len == 0) return;
            const t = &s.turn;
            const old = t.text.items.len + t.deltas.items.len;
            try t.consume(s.scratch.allocator(), s.wire, s.data.items, true);
            s.data.clearRetainingCapacity();
            _ = s.scratch.reset(.retain_capacity);
            if (s.observer) |obs| {
                if (!t.end and old != t.text.items.len + t.deltas.items.len)
                    obs.on_text(obs.ctx, if (t.deltas.items.len > 0) t.deltas.items else t.text.items);
            }
        } else if (std.mem.startsWith(u8, line, "data:")) {
            const value = if (line.len > 5 and line[5] == ' ') line[6..] else line[5..];
            if (s.data.items.len > 0) try s.data.append(s.turn.ar, '\n');
            try s.data.appendSlice(s.turn.ar, value);
        } else if (std.mem.startsWith(u8, line, "event:") and eq(std.mem.trim(u8, line[6..], " "), "error")) return error.BotProviderFailure;
    }

    pub fn feed(s: *Stream, chunk: Str) !void {
        var raw = chunk;
        while (raw.len != 0) {
            if (s.cr) {
                s.cr = false;
                if (raw[0] == '\n') raw = raw[1..];
            }
            const eol = std.mem.indexOfAny(u8, raw, "\r\n") orelse return s.line.appendSlice(s.turn.ar, raw);
            try s.line.appendSlice(s.turn.ar, raw[0..eol]);
            try s.endLine();
            s.cr = raw[eol] == '\r';
            raw = raw[eol + 1 ..];
        }
    }

    pub fn finish(s: *Stream) !llm.Result {
        if (s.line.items.len != 0 or s.data.items.len != 0) return error.IncompleteBotReply;
        return s.turn.finish();
    }
};

pub fn decode(ar: Allocator, wire: Wire, body: Str, sse: bool, tools: bool) !llm.Result {
    var stream = Stream.init(ar, wire, tools, null);
    defer stream.deinit();
    if (sse) try stream.feed(body) else try stream.turn.consume(stream.scratch.allocator(), wire, body, false);
    return stream.finish();
}

test "bot: text streams at complete SSE records even across split CRLF and UTF8" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Probe = struct {
        count: usize = 0,
        fn onText(ptr: *anyopaque, bytes: Str) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (eq(bytes, "你好")) self.count += 1;
        }
    };
    var probe: Probe = .{};
    var stream = Stream.init(arena.allocator(), .completions, false, .{ .ctx = &probe, .on_text = Probe.onText });
    defer stream.deinit();
    const sse = "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\r\n\r\n";
    for (sse, 0..) |_, i| try stream.feed(sse[i..][0..1]);
    try std.testing.expectEqual(1, probe.count);
    try std.testing.expectError(error.IncompleteBotReply, stream.finish());
    try stream.feed("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n");
    try std.testing.expectEqualStrings("你好", (try stream.finish()).text);
}

test "bot: text responses from all providers and filtered private thinking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const cases = [_]struct { Wire, Str }{
        .{
            .responses,
            \\{"status":"completed","output":[{"type":"reasoning"},{"type":"message","content":[{"type":"output_text","text":"答复"}]}]}
        },
        .{
            .completions,
            \\{"choices":[{"message":{"role":"assistant","content":"答复"},"finish_reason":"stop"}]}
        },
        .{
            .anthropic,
            \\{"role":"assistant","content":[{"type":"thinking","thinking":"private"},{"type":"text","text":"答复"}],"stop_reason":"end_turn"}
        },
        .{
            .google,
            \\{"candidates":[{"content":{"role":"model","parts":[{"text":"private","thought":true},{"text":"答复"}]},"finishReason":"STOP"}]}
        },
    };
    for (cases) |c| {
        const output = try decode(ar, c[0], c[1], false, false);
        try std.testing.expectEqualStrings("答复", output.text);
        try std.testing.expectEqual(0, output.calls.len);
    }
}

test "bot: multiple calls in a single turn survive native stream assembly exactly once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const responses =
        \\data: {"type":"response.output_item.done","item":{"type":"function_call","call_id":"one","name":"dispatch","arguments":"{\"project_id\":\"a\",\"thread_id\":\"\",\"agent\":\"pi\",\"task\":\"第一步\"}"}}
        \\
        \\data: {"type":"response.completed","response":{"status":"completed","output":[
        \\data: {"type":"function_call","call_id":"one","name":"dispatch","arguments":"{\"project_id\":\"a\",\"thread_id\":\"\",\"agent\":\"pi\",\"task\":\"第一步\"}"},
        \\data: {"type":"function_call","call_id":"two","name":"dispatch","arguments":"{\"project_id\":\"b\",\"thread_id\":\"t\",\"agent\":\"dim\",\"task\":\"复核\"}"}]}}
    ;
    const chat =
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"one","type":"function","function":{"name":"dispatch","arguments":"{\"project_id\":\"a\","}}]}}]}
        \\
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"two","type":"function","function":{"name":"dispatch","arguments":"{\"project_id\":\"b\",\"thread_id\":\"t\",\"agent\":\"dim\",\"task\":\"复核\"}"}}]}}]}
        \\
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"thread_id\":\"\",\"agent\":\"pi\",\"task\":\"第一步\"}"}}]},"finish_reason":"tool_calls"}]}
        \\
        \\data: [DONE]
    ;
    const messages =
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"one","name":"dispatch","input":{}}}
        \\
        \\data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"project_id\":\"a\",\"thread_id\":\"\","}}
        \\
        \\data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"\"agent\":\"pi\",\"task\":\"第一步\"}"}}
        \\
        \\data: {"type":"content_block_stop","index":0}
        \\
        \\data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"two","name":"dispatch","input":{"project_id":"b","thread_id":"t","agent":"dim","task":"复核"}}}
        \\
        \\data: {"type":"content_block_stop","index":1}
        \\
        \\data: {"type":"message_delta","delta":{"stop_reason":"tool_use"}}
        \\
        \\data: {"type":"message_stop"}
    ;
    const google =
        \\data: {"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":"dispatch","args":{"project_id":"a","thread_id":"","agent":"pi","task":"第一步"}}}]}}]}
        \\
        \\data: {"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":"dispatch","args":{"project_id":"b","thread_id":"t","agent":"dim","task":"复核"}}}]},"finishReason":"STOP"}]}
    ;
    const wires = [_]Wire{ .responses, .completions, .anthropic, .google };
    const streams = [_]Str{ responses ++ "\r\n\r\n", chat ++ "\n\n", messages ++ "\n\n", google ++ "\n\n" };
    for (wires, streams) |wire, body| {
        const output = try decode(ar, wire, body, true, true);
        try std.testing.expectEqual(2, output.calls.len);
        try std.testing.expectEqualStrings("第一步", output.calls[0].task);
        try std.testing.expectEqualStrings("b", output.calls[1].project_id);
        try std.testing.expectEqualStrings("dim", output.calls[1].agent);
        try std.testing.expectEqualStrings("t", output.calls[1].thread_id);
        try std.testing.expectError(error.IncompleteBotReply, decode(ar, wire, body[0 .. body.len - 2], true, true));
        try std.testing.expectError(error.UnexpectedBotTool, decode(ar, wire, body, true, false));
    }
}

test "bot: provider errors, malformed tools and ambiguous IDs do not authorize partial work" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const call =
        \\{"type":"function_call","name":"dispatch","call_id":"one","arguments":"{\"project_id\":\"p\",\"thread_id\":\"t\",\"agent\":\"pi\",\"task\":\"test\"}"}
    ;
    const completed = "{\"status\":\"completed\",\"output\":[" ++ call ++ "]}";
    const malformed = try std.mem.replaceOwned(u8, ar, completed, "\\\"task\\\"", "\\\"admin\\\":true,\\\"task\\\"");
    try std.testing.expectError(error.InvalidBotCall, decode(ar, .responses, malformed, false, true));
    const missing_thread = try std.mem.replaceOwned(u8, ar, completed, "\\\"thread_id\\\":\\\"t\\\",", "");
    try std.testing.expectError(error.InvalidBotCall, decode(ar, .responses, missing_thread, false, true));
    const bytes = try std.mem.replaceOwned(u8, ar, completed, "\\\"pi\\\"", "[112,105]");
    try std.testing.expectError(error.InvalidBotCall, decode(ar, .responses, bytes, false, true));
    try std.testing.expectError(error.UnexpectedBotTool, decode(ar, .responses, try std.mem.replaceOwned(u8, ar, completed, "dispatch", "cmd"), false, true));
    try std.testing.expectError(error.DuplicateBotCall, decode(ar, .responses, "{\"status\":\"completed\",\"output\":[" ++ call ++ "," ++ call ++ "]}", false, true));
    try std.testing.expectError(error.BotProviderFailure, decode(ar, .completions, "{\"error\":{\"message\":\"failed\"}}", false, true));
    try std.testing.expectError(error.IncompleteBotReply, decode(ar, .google, "{\"candidates\":[{\"finishReason\":\"SAFETY\"}]}", false, true));
    try std.testing.expectError(error.IncompleteBotReply, decode(ar, .responses, "data: {\"type\":\"response.incomplete\"}\n\n", true, true));
    const stream = "data: {\"type\":\"response.output_item.done\",\"item\":" ++ call ++ "}\n\n";
    try std.testing.expectError(error.IncompleteBotReply, decode(ar, .responses, stream, true, true));
    const result = try decode(ar, .responses, stream ++ "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n", true, true);
    try std.testing.expectEqual(1, result.calls.len);
}
