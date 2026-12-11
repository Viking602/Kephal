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
    /// Open tool_use content blocks of the current message, by block index.
    blocks: std.AutoHashMapUnmanaged(i64, ToolBlock) = .empty,
    /// Complete tool input JSON by tool_use id, kept until the tool_result arrives.
    tool_inputs: std.StringHashMapUnmanaged([]u8) = .empty,

    const ToolBlock = struct {
        id: []u8,
        input: std.ArrayList(u8) = .empty,
        emitted: usize = 0,
    };

    pub fn init(a: Allocator, exe: []const u8) !ClaudeAdapter {
        return .{
            .allocator = a,
            .executable = try a.dupe(u8, if (exe.len > 0) exe else "claude"),
            .pool = .{ .allocator = a },
        };
    }

    pub fn deinit(self: *ClaudeAdapter) void {
        var bit = self.blocks.valueIterator();
        while (bit.next()) |blk| self.freeBlock(blk);
        self.blocks.deinit(self.allocator);
        var iit = self.tool_inputs.iterator();
        while (iit.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            self.allocator.free(kv.value_ptr.*);
        }
        self.tool_inputs.deinit(self.allocator);
        self.pool.deinit();
        self.approvals.deinit(self.allocator);
        self.allocator.free(self.executable);
    }

    fn freeBlock(self: *ClaudeAdapter, blk: *ToolBlock) void {
        self.allocator.free(blk.id);
        blk.input.deinit(self.allocator);
    }

    /// True when a stream block or a stored input already opened this tool row.
    fn knownTool(self: *ClaudeAdapter, id: []const u8) bool {
        if (self.tool_inputs.contains(id)) return true;
        var it = self.blocks.valueIterator();
        while (it.next()) |blk| if (std.mem.eql(u8, blk.id, id)) return true;
        return false;
    }

    /// Store the complete input JSON of a tool. The tool_result reads it back.
    fn saveToolInput(self: *ClaudeAdapter, id: []const u8, input: []u8) void {
        if (self.tool_inputs.getPtr(id)) |slot| {
            self.allocator.free(slot.*);
            slot.* = input;
            return;
        }
        const k = self.allocator.dupe(u8, id) catch {
            self.allocator.free(input);
            return;
        };
        self.tool_inputs.put(self.allocator, k, input) catch {
            self.allocator.free(k);
            self.allocator.free(input);
        };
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

    fn openBlock(self: *ClaudeAdapter, index: i64, id: []const u8) !void {
        const id_dup = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_dup);
        const gop = try self.blocks.getOrPut(self.allocator, index);
        if (gop.found_existing) self.freeBlock(gop.value_ptr);
        gop.value_ptr.* = .{ .id = id_dup };
    }

    /// A complete tool_use block. Without partial messages this is the only place the tool appears.
    fn toolUseBlock(self: *ClaudeAdapter, item: std.json.ObjectMap, sink: core.TurnSink) !void {
        const id = getStr(item, "id");
        if (id.len == 0 or self.knownTool(id)) return;
        const input = if (item.get("input")) |v| try std.json.Stringify.valueAlloc(self.allocator, v, .{}) else try self.allocator.dupe(u8, "{}");
        sink.emit(.{ .kind = .tool_start, .id = id, .title = getStr(item, "name"), .text = input, .status = "inProgress", .replace = true });
        self.saveToolInput(id, input);
    }

    /// A tool_result block ends the row. The entry text is "<input JSON>\n<output>".
    fn toolResultBlock(self: *ClaudeAdapter, item: std.json.ObjectMap, sink: core.TurnSink) !void {
        const id = getStr(item, "tool_use_id");
        if (id.len == 0) return;
        const output = try toolResultTextAlloc(self.allocator, item.get("content"));
        defer self.allocator.free(output);
        const saved = self.tool_inputs.fetchRemove(id);
        defer if (saved) |kv| {
            self.allocator.free(kv.key);
            self.allocator.free(kv.value);
        };
        const input: []const u8 = if (saved) |kv| kv.value else "";
        const body = if (input.len > 0 and output.len > 0)
            try std.fmt.allocPrint(self.allocator, "{s}\n{s}", .{ input, output })
        else
            try self.allocator.dupe(u8, if (input.len > 0) input else output);
        defer self.allocator.free(body);
        const is_err = if (item.get("is_error")) |v| (v == .bool and v.bool) else false;
        sink.emit(.{
            .kind = .tool_end,
            .id = id,
            .text = body,
            .status = if (is_err) "failed" else "completed",
            .exit_code = if (is_err) @as(i32, 1) else @as(i32, 0),
            .replace = body.len > 0,
        });
    }

    pub fn handleStreamLine(self: *ClaudeAdapter, line: []const u8, sink: core.TurnSink) !void {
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
                } else if (std.mem.eql(u8, dt, "input_json_delta")) {
                    const blk = self.blocks.getPtr(getInt(ev, "index")) orelse return;
                    try blk.input.appendSlice(self.allocator, getStr(delta, "partial_json"));
                    // Show the partial input early, then only when it doubles, so a long input is not copied per chunk.
                    const grown = blk.input.items.len - blk.emitted;
                    if (grown >= @max(@as(usize, 48), blk.emitted)) {
                        blk.emitted = blk.input.items.len;
                        sink.emit(.{ .kind = .tool_update, .id = blk.id, .text = blk.input.items, .status = "inProgress", .replace = true });
                    }
                }
            } else if (std.mem.eql(u8, ev_type, "content_block_start")) {
                const cb = getObj(ev, "content_block") orelse return;
                if (std.mem.eql(u8, getStr(cb, "type"), "tool_use")) {
                    const id = getStr(cb, "id");
                    sink.emit(.{ .kind = .tool_start, .id = id, .title = getStr(cb, "name"), .status = "inProgress" });
                    if (id.len > 0) try self.openBlock(getInt(ev, "index"), id);
                }
            } else if (std.mem.eql(u8, ev_type, "content_block_stop")) {
                if (self.blocks.fetchRemove(getInt(ev, "index"))) |kv| {
                    var blk = kv.value;
                    defer self.freeBlock(&blk);
                    // A tool with no input still stores an object, so its output never reads as arguments.
                    const input = if (blk.input.items.len > 0) try self.allocator.dupe(u8, blk.input.items) else try self.allocator.dupe(u8, "{}");
                    sink.emit(.{ .kind = .tool_update, .id = blk.id, .text = input, .status = "inProgress", .replace = true });
                    self.saveToolInput(blk.id, input);
                }
                sink.emit(.{ .kind = .reasoning_end });
                sink.emit(.{ .kind = .text_end });
            }
        } else if (std.mem.eql(u8, kind, "assistant") or std.mem.eql(u8, kind, "user")) {
            // Messages of a subagent carry its parent tool id. The author shows only top-level tool rows.
            if (getStr(obj, "parent_tool_use_id").len > 0) return;
            const msg = getObj(obj, "message") orelse return;
            const content = msg.get("content") orelse return;
            if (content != .array) return;
            for (content.array.items) |item| {
                if (item != .object) continue;
                const block_type = getStr(item.object, "type");
                if (std.mem.eql(u8, block_type, "tool_use")) {
                    try self.toolUseBlock(item.object, sink);
                } else if (std.mem.eql(u8, block_type, "tool_result")) {
                    try self.toolResultBlock(item.object, sink);
                }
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

/// tool_result content is a string or an array of blocks. Text blocks join with newlines; other blocks are skipped.
fn toolResultTextAlloc(a: Allocator, content: ?std.json.Value) ![]u8 {
    const v = content orelse return a.dupe(u8, "");
    switch (v) {
        .string => |s| return a.dupe(u8, s),
        .array => |arr| {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(a);
            for (arr.items) |it| {
                if (it != .object or !std.mem.eql(u8, getStr(it.object, "type"), "text")) continue;
                const txt = getStr(it.object, "text");
                if (txt.len == 0) continue;
                if (out.items.len > 0) try out.append(a, '\n');
                try out.appendSlice(a, txt);
            }
            return out.toOwnedSlice(a);
        },
        .null => return a.dupe(u8, ""),
        else => return std.json.Stringify.valueAlloc(a, v, .{}),
    }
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

/// Test sink that stores tool rows the way the executor does: text appends, or replaces when `replace` is set.
const ToolRows = struct {
    arena: std.mem.Allocator,
    rows: std.StringArrayHashMapUnmanaged(Row) = .empty,

    const Row = struct { title: []const u8 = "", text: std.ArrayList(u8) = .empty, status: []const u8 = "", ended: bool = false };

    fn sink(self: *ToolRows) core.TurnSink {
        return .{ .ctx = self, .emit_fn = onEvent };
    }

    fn onEvent(ctx: *anyopaque, ev: core.TurnEvent) void {
        const self: *ToolRows = @ptrCast(@alignCast(ctx));
        switch (ev.kind) {
            .tool_start, .tool_update, .tool_end => {},
            else => return,
        }
        const gop = self.rows.getOrPut(self.arena, self.arena.dupe(u8, ev.id) catch return) catch return;
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const row = gop.value_ptr;
        if (ev.title.len > 0) row.title = self.arena.dupe(u8, ev.title) catch return;
        if (ev.text.len > 0) {
            if (ev.replace) row.text.clearRetainingCapacity();
            row.text.appendSlice(self.arena, ev.text) catch return;
        }
        if (ev.status.len > 0) row.status = self.arena.dupe(u8, ev.status) catch return;
        if (ev.kind == .tool_end) row.ended = true;
    }
};

test "Claude tool rows carry the streamed input, the tool_result output and an end state" {
    const a = std.testing.allocator;
    var adapter = try ClaudeAdapter.init(a, "claude");
    defer adapter.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var rec: ToolRows = .{ .arena = arena.allocator() };

    // Real `claude -p --output-format stream-json --verbose --include-partial-messages` lines.
    const wire =
        \\{"type":"system","subtype":"init","session_id":"s1","tools":["Read","Bash","LS"]}
        \\{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","content":[]}},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_read","name":"Read","input":{}}},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":""}},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"file_path\": \"/repo/src/ma"}},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"in.zig\"}"}},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_stop","index":1},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"assistant","message":{"id":"msg_1","type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_read","name":"Read","input":{"file_path":"/repo/src/main.zig"}}]},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_bash","name":"Bash","input":{}}},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"command\": \"zig build test\", \"description\": \"Run tests\"}"}},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_stop","index":2},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_start","index":3,"content_block":{"type":"tool_use","id":"toolu_ls","name":"LS","input":{}}},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"stream_event","event":{"type":"content_block_stop","index":3},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_read","type":"tool_result","content":"     1\tconst std = @import(\"std\");"}]},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_bash","is_error":true,"content":[{"type":"text","text":"Exit code 1"},{"type":"text","text":"error: test failed"}]}]},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_ls","content":"- /repo/"}]},"session_id":"s1","parent_tool_use_id":null}
        \\{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_child","content":"inner"}]},"session_id":"s1","parent_tool_use_id":"toolu_task"}
    ;
    var it = std.mem.splitScalar(u8, wire, '\n');
    while (it.next()) |line| try adapter.handleStreamLine(line, rec.sink());

    // A subagent's inner tool_result does not open a row of its own.
    try std.testing.expectEqual(@as(usize, 3), rec.rows.count());

    // The stored text is "<input JSON>\n<output>", the same form as the Pi adapter.
    const read = rec.rows.get("toolu_read").?;
    try std.testing.expectEqualStrings("Read", read.title);
    try std.testing.expectEqualStrings("{\"file_path\": \"/repo/src/main.zig\"}\n     1\tconst std = @import(\"std\");", read.text.items);
    try std.testing.expectEqualStrings("completed", read.status);
    try std.testing.expect(read.ended);

    const bash = rec.rows.get("toolu_bash").?;
    try std.testing.expectEqualStrings("{\"command\": \"zig build test\", \"description\": \"Run tests\"}\nExit code 1\nerror: test failed", bash.text.items);
    try std.testing.expectEqualStrings("failed", bash.status);
    try std.testing.expect(bash.ended);

    // A tool with no input still stores an input object, so the output never reads as arguments.
    const ls = rec.rows.get("toolu_ls").?;
    try std.testing.expectEqualStrings("{}\n- /repo/", ls.text.items);
    try std.testing.expectEqualStrings("completed", ls.status);
}
