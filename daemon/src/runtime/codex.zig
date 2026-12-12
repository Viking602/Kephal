//! Independent Native Codex Protocol Module (`codex app-server` JSON-RPC 2.0).
//! Preserves 100% of Codex-native items, reasoning deltas, command/file-change events,
//! MCP/web/subagent tools, plan updates, usage telemetry, approval requests, and localImage inputs.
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

    /// Append a Codex `input` JSON array containing text + `localImage` items for image attachments
    /// and path annotations for non-image files (matching Go `buildCodexTurnInputs`).
    pub fn appendTurnInputArray(
        a: Allocator,
        rb: *shared.json_raw.RawBuilder,
        prompt: []const u8,
        attachments: []const core.OwnedAttachment,
    ) !void {
        var non_images: std.ArrayList(core.OwnedAttachment) = .empty;
        defer non_images.deinit(a);
        var image_paths: std.ArrayList([]const u8) = .empty;
        defer image_paths.deinit(a);

        for (attachments) |att| {
            const p = std.mem.trim(u8, att.path, " \t\r\n");
            if (p.len == 0) continue;
            if (core.imageMimeFor(att.mime_type, p, att.name).len > 0) {
                try image_paths.append(a, p);
            } else {
                try non_images.append(a, att);
            }
        }

        const with_files = try core.appendAttachmentPathsAlloc(a, prompt, non_images.items);
        defer a.free(with_files);
        const body = if (std.mem.trim(u8, with_files, " \t\r\n").len == 0 and image_paths.items.len > 0)
            "Please inspect the attached image(s)."
        else
            with_files;

        try rb.beginArray(a);
        var first = true;
        if (std.mem.trim(u8, body, " \t\r\n").len > 0) {
            if (!first) try rb.appendByte(a, ',') else first = false;
            try rb.appendRaw(a, "{\"type\":\"text\",\"text\":");
            try rb.appendQuoted(a, body);
            try rb.appendByte(a, '}');
        }
        for (image_paths.items) |img_path| {
            if (!first) try rb.appendByte(a, ',') else first = false;
            try rb.appendRaw(a, "{\"type\":\"localImage\",\"path\":");
            try rb.appendQuoted(a, img_path);
            try rb.appendByte(a, '}');
        }
        try rb.endArray(a);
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
        try appendTurnInputArray(self.allocator, &rb, req.prompt, &.{});
        try rb.endObject(self.allocator);
        try rb.endObject(self.allocator);
        return rb.buf.toOwnedSlice(self.allocator);
    }

    /// Parse a single Codex `app-server` JSON-RPC notification line and emit full-fidelity TurnEvents.
    pub fn handleNotificationLine(self: *const CodexAdapter, line: []const u8, sink: core.TurnSink) !void {
        const a = self.allocator;
        const parsed = try std.json.parseFromSlice(std.json.Value, a, line, .{});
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
        } else if (std.mem.eql(u8, method, "item/reasoning/summaryPartAdded")) {
            const idx = getInt(params, "summaryIndex");
            const iid = getStr(params, "itemId");
            if (iid.len > 0 and idx > 0) {
                sink.emit(.{ .kind = .reasoning_delta, .id = iid, .text = "\n\n" });
            }
        } else if (std.mem.eql(u8, method, "item/plan/delta")) {
            const delta = getStr(params, "delta");
            const iid = getStr(params, "itemId");
            if (iid.len > 0 and delta.len > 0) {
                sink.emit(.{ .kind = .plan_update, .id = iid, .title = "Plan", .text = delta, .status = "inProgress", .replace = false });
            }
        } else if (std.mem.eql(u8, method, "turn/plan/updated")) {
            if (params) |pm| {
                const raw = std.json.Stringify.valueAlloc(a, std.json.Value{ .object = pm }, .{}) catch return;
                defer a.free(raw);
                sink.emit(.{ .kind = .plan_update, .id = "turn-plan", .title = "Plan", .text = raw, .status = "inProgress", .replace = true });
            }
        } else if (std.mem.eql(u8, method, "item/commandExecution/outputDelta") or std.mem.eql(u8, method, "item/fileChange/outputDelta")) {
            const delta = getStr(params, "delta");
            const iid = getStr(params, "itemId");
            if (iid.len > 0 and delta.len > 0) {
                sink.emit(.{ .kind = .tool_update, .id = iid, .text = delta, .status = "inProgress", .replace = false });
            }
        } else if (std.mem.eql(u8, method, "item/commandExecution/terminalInteraction")) {
            const iid = getStr(params, "itemId");
            const stdin_txt = std.mem.trim(u8, getStr(params, "stdin"), " \t\r\n");
            if (iid.len > 0 and stdin_txt.len > 0) {
                const msg = std.fmt.allocPrint(a, "\n> {s}\n", .{stdin_txt}) catch return;
                defer a.free(msg);
                sink.emit(.{ .kind = .tool_update, .id = iid, .text = msg, .status = "inProgress", .replace = false });
            }
        } else if (std.mem.eql(u8, method, "item/mcpToolCall/progress")) {
            const iid = getStr(params, "itemId");
            const msg_txt = std.mem.trim(u8, getStr(params, "message"), " \t\r\n");
            if (iid.len > 0 and msg_txt.len > 0) {
                const msg = std.fmt.allocPrint(a, "\n{s}", .{msg_txt}) catch return;
                defer a.free(msg);
                sink.emit(.{ .kind = .tool_update, .id = iid, .text = msg, .status = "inProgress", .replace = false });
            }
        } else if (std.mem.eql(u8, method, "item/fileChange/patchUpdated")) {
            const iid = getStr(params, "itemId");
            if (iid.len > 0) {
                const formatted = formatFileChangesAlloc(a, if (params) |pm| pm.get("changes") else null) catch return;
                defer a.free(formatted);
                if (formatted.len > 0) {
                    sink.emit(.{ .kind = .tool_update, .id = iid, .title = "File changes", .text = formatted, .status = "inProgress", .replace = true });
                }
            }
        } else if (std.mem.eql(u8, method, "item/started") or std.mem.eql(u8, method, "item/completed")) {
            const done = std.mem.eql(u8, method, "item/completed");
            const item = getObj(params, "item") orelse return;
            const iid = getStr(item, "id");
            const kind = getStr(item, "type");
            if (iid.len == 0) return;

            if (std.mem.eql(u8, kind, "agentMessage")) {
                if (done) {
                    sink.emit(.{ .kind = .text_end, .id = iid, .text = getStr(item, "text"), .status = "completed" });
                }
                return;
            }
            if (std.mem.eql(u8, kind, "reasoning")) {
                if (done) {
                    const summary = extractReasoningTextAlloc(a, item) catch &.{};
                    defer if (summary.len > 0) a.free(summary);
                    sink.emit(.{ .kind = .reasoning_end, .id = iid, .text = summary, .status = "completed" });
                }
                return;
            }
            if (std.mem.eql(u8, kind, "plan")) {
                const txt = getStr(item, "text");
                sink.emit(.{
                    .kind = .plan_update,
                    .id = iid,
                    .title = "Plan",
                    .text = txt,
                    .status = if (done) "completed" else "inProgress",
                    .replace = txt.len > 0,
                });
                return;
            }

            const raw_status = getStr(item, "status");
            const ev_kind: core.TurnEventKind = if (done) .tool_end else .tool_start;
            const status: []const u8 = if (raw_status.len > 0)
                raw_status
            else if (done)
                "completed"
            else
                "inProgress";

            if (std.mem.eql(u8, kind, "commandExecution")) {
                const cmd = std.mem.trim(u8, getStr(item, "command"), " \t\r\n");
                const title_buf = if (cmd.len > 0)
                    std.fmt.allocPrint(a, "Shell · {s}", .{cmd}) catch null
                else
                    null;
                defer if (title_buf) |tb| a.free(tb);
                const title: []const u8 = title_buf orelse "Shell";
                const out = getStr(item, "aggregatedOutput");
                const exit_code = getOptI32(item, "exitCode");
                sink.emit(.{
                    .kind = ev_kind,
                    .id = iid,
                    .title = title,
                    .text = out,
                    .status = status,
                    .replace = out.len > 0,
                    .exit_code = exit_code,
                });
            } else if (std.mem.eql(u8, kind, "fileChange")) {
                const diff_txt = formatFileChangesAlloc(a, item.get("changes")) catch &.{};
                defer if (diff_txt.len > 0) a.free(diff_txt);
                sink.emit(.{
                    .kind = ev_kind,
                    .id = iid,
                    .title = "File changes",
                    .text = diff_txt,
                    .status = status,
                    .replace = diff_txt.len > 0,
                });
            } else if (std.mem.eql(u8, kind, "mcpToolCall")) {
                const srv = getStr(item, "server");
                const tool = getStr(item, "tool");
                const title_buf = if (srv.len > 0 and tool.len > 0)
                    std.fmt.allocPrint(a, "{s} / {s}", .{ srv, tool }) catch null
                else
                    null;
                defer if (title_buf) |tb| a.free(tb);
                const title: []const u8 = title_buf orelse (if (tool.len > 0) tool else if (srv.len > 0) srv else "MCP");
                const body = joinRawJsonPartsAlloc(a, &.{ item.get("arguments"), item.get("result"), item.get("error") }) catch &.{};
                defer if (body.len > 0) a.free(body);
                sink.emit(.{
                    .kind = ev_kind,
                    .id = iid,
                    .title = title,
                    .text = body,
                    .status = status,
                    .replace = body.len > 0,
                });
            } else if (std.mem.eql(u8, kind, "webSearch")) {
                const q = getStr(item, "query");
                const body = if (q.len > 0)
                    a.dupe(u8, q) catch &.{}
                else
                    joinRawJsonPartsAlloc(a, &.{ item.get("action"), item.get("results") }) catch &.{};
                defer if (body.len > 0) a.free(body);
                sink.emit(.{
                    .kind = ev_kind,
                    .id = iid,
                    .title = "Web search",
                    .text = body,
                    .status = status,
                    .replace = body.len > 0,
                });
            } else if (std.mem.eql(u8, kind, "dynamicToolCall") or
                std.mem.eql(u8, kind, "functionCallOutput") or
                std.mem.eql(u8, kind, "imageView") or
                std.mem.eql(u8, kind, "imageGeneration") or
                std.mem.eql(u8, kind, "collabAgentToolCall") or
                std.mem.eql(u8, kind, "subAgentActivity"))
            {
                const tool_name = getStr(item, "tool");
                const name = getStr(item, "name");
                const path_s = getStr(item, "path");
                const title_buf = if (std.mem.eql(u8, kind, "collabAgentToolCall"))
                    std.fmt.allocPrint(a, "collab:{s}", .{if (tool_name.len > 0) tool_name else "spawnAgent"}) catch null
                else if (std.mem.eql(u8, kind, "imageView") and path_s.len > 0)
                    std.fmt.allocPrint(a, "Image · {s}", .{path_s}) catch null
                else
                    null;
                defer if (title_buf) |tb| a.free(tb);
                const title: []const u8 = title_buf orelse (if (tool_name.len > 0) tool_name else if (name.len > 0) name else kind);
                const body = joinRawJsonPartsAlloc(a, &.{ item.get("arguments"), item.get("output"), item.get("contentItems"), item.get("result"), item.get("error") }) catch &.{};
                defer if (body.len > 0) a.free(body);
                sink.emit(.{
                    .kind = ev_kind,
                    .id = iid,
                    .title = title,
                    .text = if (body.len > 0) body else path_s,
                    .status = status,
                    .replace = body.len > 0 or path_s.len > 0,
                });
            }
        } else if (std.mem.eql(u8, method, "item/commandExecution/requestApproval") or std.mem.eql(u8, method, "item/fileChange/requestApproval")) {
            sink.emit(.{ .kind = .approval_request, .id = getStr(params, "itemId"), .title = method, .text = getStr(params, "command") });
        } else if (std.mem.eql(u8, method, "thread/tokenUsage/updated")) {
            const usage = getObj(params, "tokenUsage");
            const last = getObj(usage, "last");
            const total = getObj(usage, "total");
            // Cumulative turn spend comes from `total` (fallback `last`), while exact
            // live context-window occupancy comes from the latest request (`last`).
            const spend = total orelse last;
            const in_tok = getInt(spend, "inputTokens");
            const cached_tok = getInt(spend, "cachedInputTokens");
            const cache_write = getInt(spend, "cacheCreationInputTokens");
            const out_tok = @max(getInt(spend, "outputTokens"), getInt(spend, "reasoningOutputTokens"));
            const uncached_in = if (in_tok >= cached_tok) in_tok - cached_tok else 0;
            const raw_tot = getInt(spend, "totalTokens");
            const tot_tok = if (raw_tot > 0) raw_tot else uncached_in + cached_tok + cache_write + out_tok;

            const ctx_bucket = last orelse total;
            const last_tot = getInt(ctx_bucket, "totalTokens");
            const last_in = getInt(ctx_bucket, "inputTokens");
            const last_out = @max(getInt(ctx_bucket, "outputTokens"), getInt(ctx_bucket, "reasoningOutputTokens"));
            const ctx_tok = if (last_tot > 0) last_tot else last_in + last_out;

            sink.emit(.{
                .kind = .usage,
                .input_tokens = uncached_in,
                .output_tokens = out_tok,
                .cache_read_tokens = cached_tok,
                .cache_write_tokens = cache_write,
                .total_tokens = tot_tok,
                .cache_known = tot_tok > 0 or uncached_in > 0 or cached_tok > 0 or cache_write > 0,
                .context_tokens = ctx_tok,
                .context_window = getInt(usage, "modelContextWindow"),
            });
        } else if (std.mem.eql(u8, method, "turn/completed")) {
            const turn = getObj(params, "turn");
            const status = getStr(turn, "status");
            if (std.mem.eql(u8, status, "failed")) {
                const emsg = getStr(getObj(turn, "error"), "message");
                sink.emit(.{ .kind = .failed, .status = status, .text = if (emsg.len > 0) emsg else "Codex reported a failed turn." });
            } else if (std.mem.eql(u8, status, "interrupted")) {
                sink.emit(.{ .kind = .failed, .status = status, .text = "Codex confirmed interruption." });
            } else {
                sink.emit(.{ .kind = .completed, .status = status });
            }
        }
    }
};

fn formatFileChangesAlloc(a: Allocator, val_opt: ?std.json.Value) ![]u8 {
    const val = val_opt orelse return &.{};
    if (val != .array or val.array.items.len == 0) return &.{};
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (val.array.items) |ch| {
        if (ch != .object) continue;
        const path = getStr(ch.object, "path");
        const diff = getStr(ch.object, "diff");
        if (path.len == 0 and diff.len == 0) continue;
        if (out.items.len > 0) try out.appendSlice(a, "\n\n");
        if (path.len > 0) {
            try out.print(a, "--- a/{s}\n+++ b/{s}\n", .{ path, path });
        }
        if (diff.len > 0) try out.appendSlice(a, diff);
    }
    return out.toOwnedSlice(a);
}

fn extractReasoningTextAlloc(a: Allocator, item: std.json.ObjectMap) ![]u8 {
    if (item.get("summary")) |sv| {
        if (sv == .array and sv.array.items.len > 0) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(a);
            for (sv.array.items) |part| {
                if (part == .string) {
                    const t = std.mem.trim(u8, part.string, " \t\r\n");
                    if (t.len == 0) continue;
                    if (out.items.len > 0) try out.appendSlice(a, "\n\n");
                    try out.appendSlice(a, t);
                }
            }
            if (out.items.len > 0) return out.toOwnedSlice(a);
            out.deinit(a);
        }
    }
    if (item.get("content")) |cv| {
        if (cv == .array and cv.array.items.len > 0) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(a);
            for (cv.array.items) |part| {
                const s: []const u8 = if (part == .string)
                    part.string
                else if (part == .object)
                    getStr(part.object, "text")
                else
                    "";
                const t = std.mem.trim(u8, s, " \t\r\n");
                if (t.len == 0) continue;
                if (out.items.len > 0) try out.appendSlice(a, "\n\n");
                try out.appendSlice(a, t);
            }
            if (out.items.len > 0) return out.toOwnedSlice(a);
            out.deinit(a);
        } else if (cv == .string and cv.string.len > 0) {
            return a.dupe(u8, cv.string);
        }
    }
    const txt = getStr(item, "text");
    if (txt.len > 0) return a.dupe(u8, txt);
    return &.{};
}

fn joinRawJsonPartsAlloc(a: Allocator, parts: []const ?std.json.Value) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (parts) |opt| {
        const v = opt orelse continue;
        if (v == .null) continue;
        const s: []u8 = if (v == .string)
            try a.dupe(u8, std.mem.trim(u8, v.string, " \t\r\n"))
        else
            try std.json.Stringify.valueAlloc(a, v, .{});
        defer a.free(s);
        if (s.len == 0 or std.mem.eql(u8, s, "null") or std.mem.eql(u8, s, "{}") or std.mem.eql(u8, s, "[]")) continue;
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, s);
    }
    return out.toOwnedSlice(a);
}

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
fn getOptI32(m: ?std.json.ObjectMap, k: []const u8) ?i32 {
    const map = m orelse return null;
    const v = map.get(k) orelse return null;
    return if (v == .integer) @intCast(std.math.clamp(v.integer, std.math.minInt(i32), std.math.maxInt(i32))) else null;
}

test "Codex native JSON-RPC protocol parses text, reasoning, tool details, usage, and turn completion" {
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

    const Rec = struct {
        texts: usize = 0,
        text_ends: usize = 0,
        reasons: usize = 0,
        tools: usize = 0,
        shell_title_ok: bool = false,
        shell_out_ok: bool = false,
        exit_ok: bool = false,
        done: bool = false,
        tokens: i64 = 0,
    };
    var rec: Rec = .{};
    const sink: core.TurnSink = .{
        .ctx = &rec,
        .emit_fn = struct {
            fn f(ctx: *anyopaque, ev: core.TurnEvent) void {
                const r: *Rec = @ptrCast(@alignCast(ctx));
                switch (ev.kind) {
                    .text_delta => r.texts += 1,
                    .text_end => r.text_ends += 1,
                    .reasoning_delta => r.reasons += 1,
                    .tool_start => {
                        r.tools += 1;
                        if (std.mem.eql(u8, ev.title, "Shell · ls -la")) r.shell_title_ok = true;
                    },
                    .tool_end => {
                        r.tools += 1;
                        if (std.mem.indexOf(u8, ev.text, "README.md") != null) r.shell_out_ok = true;
                        if (ev.exit_code != null and ev.exit_code.? == 0) r.exit_ok = true;
                    },
                    .usage => r.tokens = ev.input_tokens + ev.cache_read_tokens + ev.output_tokens,
                    .completed => r.done = true,
                    else => {},
                }
            }
        }.f,
    };

    try adapter.handleNotificationLine("{\"method\":\"item/reasoning/summaryTextDelta\",\"params\":{\"itemId\":\"1\",\"delta\":\"think\"}}", sink);
    try adapter.handleNotificationLine("{\"method\":\"item/agentMessage/delta\",\"params\":{\"itemId\":\"2\",\"delta\":\"hello\"}}", sink);
    try adapter.handleNotificationLine("{\"method\":\"item/completed\",\"params\":{\"item\":{\"id\":\"2\",\"type\":\"agentMessage\",\"text\":\"hello\"}}}", sink);
    try adapter.handleNotificationLine("{\"method\":\"item/started\",\"params\":{\"item\":{\"id\":\"3\",\"type\":\"commandExecution\",\"command\":\"ls -la\"}}}", sink);
    try adapter.handleNotificationLine("{\"method\":\"item/completed\",\"params\":{\"item\":{\"id\":\"3\",\"type\":\"commandExecution\",\"command\":\"ls -la\",\"aggregatedOutput\":\"README.md\\n\",\"exitCode\":0,\"status\":\"completed\"}}}", sink);
    try adapter.handleNotificationLine("{\"method\":\"thread/tokenUsage/updated\",\"params\":{\"tokenUsage\":{\"last\":{\"inputTokens\":100,\"cachedInputTokens\":20,\"outputTokens\":50}}}}", sink);
    try adapter.handleNotificationLine("{\"method\":\"turn/completed\",\"params\":{\"turn\":{\"status\":\"completed\"}}}", sink);

    try std.testing.expectEqual(@as(usize, 1), rec.texts);
    try std.testing.expectEqual(@as(usize, 1), rec.text_ends);
    try std.testing.expectEqual(@as(usize, 1), rec.reasons);
    try std.testing.expectEqual(@as(usize, 2), rec.tools);
    try std.testing.expect(rec.shell_title_ok and rec.shell_out_ok and rec.exit_ok);
    try std.testing.expectEqual(@as(i64, 150), rec.tokens);
    try std.testing.expect(rec.done);
}
