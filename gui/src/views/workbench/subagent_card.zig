//! The subagent directory and the selected child's conversation.
const std = @import("std");
const b = @import("mod.zig");
const t = @import("tool_classify.zig");
const rect = b.rect;
const A = std.mem.Allocator;
const V = std.json.Value;
const Editor = b.core.editor_core.EditorCore;

pub const Status = enum { running, waiting, completed, failed, interrupted };

pub const ChildStep = struct {
    entry: b.p.Entry,
    tool: t.ToolInfo,
};

pub const SubagentData = struct {
    runtime: []const u8,
    name: []const u8 = "",
    role: []const u8,
    model: []const u8,
    effort: []const u8,
    status: Status,
    step_count: usize,
    steps: []const ChildStep,
    prompt: []const u8,
    summary: []const u8,
    started_at: []const u8 = "",
    ended_at: []const u8 = "",
    agent_id: []const u8 = "",
    closed: bool = false,
    thread_id: []const u8 = "",
    run_id: []const u8 = "",
};

fn runtimeFrom(e: b.p.Entry, model: []const u8) []const u8 {
    const operation = b.p.agent_events.operation(e.Title, e.Text);
    if (b.contains(model, "claude") or b.contains(model, "sonnet") or b.contains(model, "opus") or b.contains(model, "haiku")) return "claude";
    if (b.contains(model, "gpt") or b.contains(model, "codex") or std.ascii.startsWithIgnoreCase(operation, "collab:") or t.oneOf(operation, &.{ "spawn_agent", "subAgentActivity" })) return "codex";
    if (t.oneOf(operation, &.{ "invoke_subagent", "swarm", "run_workflow" })) return "agy";
    if (b.contains(model, "gemini")) return "gemini";
    if (e.Runtime.len > 0) {
        const canonical = b.p.canonicalRuntimeId(e.Runtime);
        if (canonical.len > 0) return canonical;
    }
    if (t.oneOf(e.Title, &.{ "agent", "task" })) return "claude";
    if (t.oneOf(e.Title, &.{ "codex", "agy", "dim", "pi", "opencode", "claude", "research" })) return e.Title;
    return "";
}

/// True when `e` represents a native runtime subagent whose local conversation
/// transcript can be queried through the daemon `history` RPC (Codex, AGY, Claude, OpenCode).
pub fn isNativeHistoryEntry(e: b.p.Entry) bool {
    const op = b.p.agent_events.operation(e.Title, e.Text);
    return t.oneOf(op, &.{
        "subAgentActivity",
        "collab:spawnAgent",
        "spawn_agent",
        "invoke_subagent",
        "swarm",
        "run_workflow",
        "agent",
        "task",
    });
}

fn statusOf(status: []const u8, live: bool) Status {
    if (b.contains(status, "fail") or b.contains(status, "error") or b.contains(status, "declin")) return .failed;
    if (t.oneOf(status, &.{ "interrupted", "cancelled", "canceled", "shutdown", "stopped", "aborted" })) return .interrupted;
    if (std.ascii.startsWithIgnoreCase(status, "completed") or t.oneOf(status, &.{ "done", "complete", "success", "succeeded", "finished" })) return .completed;
    if (live) {
        if (t.oneOf(status, &.{ "queued", "ready", "pending", "blocked", "waiting", "human_wait", "awaiting_human", "needs_reconcile" })) return .waiting;
        return .running;
    }
    if (t.oneOf(status, &.{ "running", "in_progress", "pendingInit", "streaming", "active" })) return .interrupted;
    return .completed;
}

fn output(v: V, depth: usize) []const u8 {
    if (depth > 8) return "";
    return switch (v) {
        .string => v.string,
        .object => output(t.field(v, &.{ "summary", "final_summary", "output", "result", "response", "message", "text", "content", "error", "detail" }), depth + 1),
        .array => for (v.array.items) |part| {
            const s = output(part, depth + 1);
            if (s.len > 0) break s;
        } else "",
        else => "",
    };
}

fn childStep(a: A, item: V) !ChildStep {
    const kind = t.string(item, &.{ "kind", "type" });
    const name = t.string(item, &.{ "tool", "name", "title" });
    const thinking = t.oneOf(kind, &.{ "reasoning", "thinking", "thought" }) or t.oneOf(name, &.{ "reasoning", "thinking", "think" });
    const message = t.oneOf(kind, &.{ "assistant", "message", "reply" });
    const target = if (item == .string) item.string else t.string(item, &.{ "target", "text", "description", "content", "summary" });
    const args = t.field(item, &.{ "arguments", "input", "args" });
    const args_raw = if (args == .null) "" else if (args == .string) args.string else try std.json.Stringify.valueAlloc(a, args, .{});
    const code = t.field(item, &.{"exitCode"});
    const entry = b.p.Entry{
        .ID = t.string(item, &.{ "id", "toolCallId", "callId" }),
        .Kind = if (thinking) "reasoning" else if (message) "assistant" else "tool",
        .Title = name,
        .Text = if (thinking or message) b.fallback(target, args_raw) else b.fallback(args_raw, t.string(item, &.{"text"})),
        .OutputHead = output(t.field(item, &.{ "outputHead", "output", "result", "response", "error" }), 0),
        .OutputTail = t.string(item, &.{"outputTail"}),
        .Status = t.string(item, &.{ "status", "state" }),
        .StartedAt = t.string(item, &.{"startedAt"}),
        .EndedAt = t.string(item, &.{ "endedAt", "finishedAt" }),
        .ExitCode = if (code == .integer) code.integer else null,
    };
    var semantic = try t.classifyIn(a, entry);
    semantic.target = b.fallback(semantic.target, t.preview(target));
    return .{ .entry = entry, .tool = semantic };
}

/// Some providers wrap the child state inside the tool's result. The outer
/// completion acknowledges the spawn and need not mean the child is finished.
fn agentResult(a: A, value: V, depth: usize) !V {
    if (depth > 5) return .null;
    const err = t.field(value, &.{"isError"});
    const ok = t.field(value, &.{"ok"});
    if ((err == .bool and err.bool) or (ok == .bool and !ok.bool)) return .null;
    const children = t.field(value, &.{"subagents"});
    const closed = t.field(value, &.{"closed"});
    if ((children == .array and children.array.items.len != 0) or closed == .array or
        (closed == .bool and t.string(value, &.{"threadId"}).len != 0)) return value;
    switch (value) {
        .string => if (std.mem.startsWith(u8, std.mem.trimStart(u8, value.string, " \r\n\t"), "{"))
            return agentResult(a, (try t.payload(a, value.string)).root, depth + 1),
        .array => for (value.array.items) |part| {
            const result = try agentResult(a, part, depth + 1);
            if (result != .null) return result;
        },
        // Codex can send structuredContent: null alongside the actual MCP
        // result in content[].text. Stop only when we have child records.
        .object => for ([_][]const u8{ "structuredContent", "result", "content", "contentItems", "output", "text" }) |name| {
            const part = t.field(value, &.{name});
            if (part == .null) continue;
            const result = try agentResult(a, part, depth + 1);
            if (result != .null) return result;
        },
        else => {},
    }
    return .null;
}

fn childRecords(a: A, result: V) ![]const V {
    const children = t.field(result, &.{"subagents"});
    if (children == .array) return children.array.items;
    if (t.field(result, &.{"closed"}) == .bool) return a.dupe(V, &.{result});
    return &.{};
}

fn childRecord(a: A, value: V) !V {
    const children = try childRecords(a, try agentResult(a, value, 0));
    if (children.len == 1) return children[0];
    const states = t.field(value, &.{"agentsStates"});
    if (states == .object and states.object.count() == 1) return states.object.values()[0];
    return t.field(value, &.{"subagent"});
}

fn usableName(raw: []const u8) []const u8 {
    const name = t.firstLine(raw);
    if (t.oneOf(name, &.{ "agent", "task", "spawn_agent", "subagent", "invoke_subagent", "delegate_task", "call_mcp_tool", "子智能体" })) return "";
    // When no explicit title was supplied Kephal prefixes the first line of
    // the assignment. Keep the useful part visible in a narrow dock.
    for ([_][]const u8{ "Subagent: ", "子智能体：" }) |prefix|
        if (std.ascii.startsWithIgnoreCase(name, prefix)) return t.firstLine(name[prefix.len..]);
    return name;
}

fn personalName(value: V) []const u8 {
    return usableName(t.string(value, &.{ "agentNickname", "nickname", "agentName", "subagentName", "displayName", "workerName" }));
}

fn receiverInfo(root: V, id: []const u8) V {
    const receivers = t.field(root, &.{ "receiverAgents", "receivers" });
    if (receivers == .array) {
        if (id.len == 0 and receivers.array.items.len == 1) return receivers.array.items[0];
        for (receivers.array.items) |receiver| {
            if (id.len > 0 and b.same(id, t.string(receiver, &.{ "threadId", "id" }))) return receiver;
        }
        return .null;
    }
    return t.field(root, &.{ "receiverAgent", "receiver", "agentInfo" });
}

/// The result borrows the entry and its parsing arena. live describes the enclosing run.
pub fn parseSubagent(a: A, e: b.p.Entry, live: bool) !SubagentData {
    return parseAgent(a, e, live, true);
}

pub fn parseAgent(a: A, e: b.p.Entry, live: bool, include_steps: bool) !SubagentData {
    const doc = try t.payload(a, if (e.Text.len == 0 and std.mem.indexOf(u8, e.Title, " {") != null)
        e.Title[std.mem.indexOf(u8, e.Title, " {").? + 1 ..]
    else
        e.Text);
    const args = doc.args;
    const target = t.field(args, &.{"target"});
    const op = b.p.agent_events.operation(e.Title, e.Text);
    const is_agy_spawn = t.oneOf(op, &.{ "invoke_subagent", "swarm", "run_workflow" });
    const raw_result = b.fallback(e.OutputTail, b.fallback(doc.trailing, e.OutputHead));
    const body = if (is_agy_spawn) b.p.agent_events.agySpawnBody(raw_result) orelse raw_result else raw_result;
    const raw_root = if (body.len > 0) (try t.payload(a, body)).root else V.null;
    var child = try childRecord(a, doc.root);
    if (child == .null) child = try childRecord(a, args);
    if (child == .null and raw_root != .null) child = try childRecord(a, raw_root);
    const mentions = e.Delegations orelse &.{};
    const mention = if (mentions.len == 1) mentions[0] else b.p.AgentMention{};
    const model = b.fallback(t.string(args, &.{ "modelName", "model" }), b.fallback(t.string(target, &.{"model"}), mention.model));
    const runtime = b.fallback(t.string(args, &.{ "executorAgent", "runtime", "agent_runtime", "executor", "provider", "agent", "runner" }), b.fallback(t.string(target, &.{ "executorAgent", "provider", "driverKind" }), mention.agent));
    const effort = b.fallback(t.string(args, &.{ "effort", "reasoningEffort" }), b.fallback(t.string(t.field(target, &.{"options"}), &.{"effort"}), mention.effort));
    const prompt_fields: []const []const u8 = &.{ "prompt", "task", "brief", "message", "request" };
    const prompt = b.fallback(t.string(args, prompt_fields), b.fallback(t.string(doc.root, prompt_fields), if (doc.root == .null and b.same(e.Kind, "subagent")) e.Text else ""));
    const recipient = receiverInfo(doc.root, "");
    // The receiver's nickname is distinct from the tool name, task or role.
    // In particular, a wrapper's "name" can be "delegate_task".
    const name = for ([_]V{ recipient, child, raw_root, args, doc.root, target }) |record| {
        const nick = personalName(record);
        if (nick.len > 0) break nick;
    } else for ([_]V{ recipient, child, args, raw_root }) |record| {
        const nick = usableName(t.string(record, &.{"name"}));
        if (nick.len > 0) break nick;
    } else "";
    const role = b.fallback(t.string(args, &.{ "task_name", "title" }), b.fallback(
        t.shortPath(t.string(args, &.{"agentPath"})),
        t.string(args, &.{ "role", "description", "agentRole", "agent_type", "TypeName", "subagent_type" }),
    ));
    var steps: std.ArrayList(ChildStep) = .empty;
    const step_fields: []const []const u8 = &.{ "_steps", "childSteps", "recent_steps", "steps" };
    var list = t.field(args, step_fields);
    if (list != .array) list = t.field(doc.root, step_fields);
    if (list != .array) list = t.field(child, step_fields);
    const available = if (list == .array) list.array.items.len else 0;
    if (include_steps and available > 0) {
        try steps.ensureTotalCapacity(a, available);
        for (list.array.items) |item| steps.appendAssumeCapacity(try childStep(a, item));
    }
    const is_spawn_ack = raw_root != .null and t.string(raw_root, &.{ "conversationId", "logAbsoluteUri" }).len > 0 and output(raw_root, 0).len == 0;
    var summary = output(child, 0);
    if (summary.len == 0) summary = output(t.field(args, &.{ "final_summary", "summary" }), 0);
    // A background spawn can have an empty Output. Its enclosing JSON is
    // an acknowledgement and must never appear as an assistant message.
    if (summary.len == 0 and child == .null and !is_spawn_ack) {
        summary = output(t.field(args, &.{ "output", "result", "response" }), 0);
        if (summary.len == 0) summary = output(t.field(doc.root, &.{ "result", "output", "error", "contentItems" }), 0);
        if (summary.len == 0) summary = if (raw_root == .null) try t.outputText(a, raw_result) else output(raw_root, 0);
    }
    if (summary.len == 0 and doc.root == .null and !b.same(e.Kind, "subagent")) summary = e.Text;
    const states = t.field(doc.root, &.{"agentsStates"});
    const receivers = t.field(doc.root, &.{"receiverThreadIds"});
    const receiver = if (receivers == .array and receivers.array.items.len >= 1 and receivers.array.items[0] == .string)
        receivers.array.items[0].string
    else if (states == .object and states.object.count() == 1)
        states.object.keys()[0]
    else
        t.string(recipient, &.{ "threadId", "id" });
    const child_state = b.fallback(t.string(child, &.{ "state", "status" }), t.string(args, &.{ "state", "status" }));
    const state = b.fallback(child_state, e.Status);
    const actual_model = b.fallback(t.string(child, &.{"model"}), b.fallback(model, t.string(doc.root, &.{"model"})));
    const named = b.fallback(role, b.fallback(t.string(recipient, &.{ "agentRole", "role" }), t.string(child, &.{ "agentRole", "role", "title" })));
    const activity = t.nameIs(e.Title, "subAgentActivity");
    const native_spawn = std.ascii.startsWithIgnoreCase(e.Title, "collab:") or activity or is_agy_spawn;
    const closed = t.field(child, &.{"closed"});
    const resolved_agent_id = b.fallback(
        t.string(child, &.{ "id", "agentId", "agent_id" }),
        b.fallback(
            t.string(raw_root, &.{ "agentId", "agent_id", "conversationId" }),
            t.string(args, &.{ "agentId", "agent_id", "conversationId" }),
        ),
    );
    const resolved_thread_id = b.fallback(
        t.string(child, &.{ "threadId", "childThreadId", "workerThreadId" }),
        b.fallback(
            t.string(args, &.{ "agentThreadId", "childThreadId", "workerThreadId", "threadId", "conversationId", "agentId", "agent_id" }),
            b.fallback(
                t.string(doc.root, &.{ "childThreadId", "workerThreadId", "threadId", "conversationId", "agentId", "agent_id" }),
                b.fallback(t.string(raw_root, &.{ "childThreadId", "workerThreadId", "threadId", "conversationId", "agentId", "agent_id" }), receiver),
            ),
        ),
    );
    const async_active = live and ((is_agy_spawn and resolved_thread_id.len > 0 and summary.len == 0) or
        (native_spawn and receiver.len > 0 and child_state.len == 0 and summary.len == 0) or
        t.oneOf(child_state, &.{ "running", "in_progress", "async_launched", "active" }));
    return .{
        .agent_id = resolved_agent_id,
        .closed = closed == .bool and closed.bool,
        .runtime = b.fallback(t.string(child, &.{ "agent", "runtime" }), b.fallback(runtime, runtimeFrom(e, actual_model))),
        .name = name,
        .role = b.fallback(named, if (t.nameIs(e.Kind, "subagent") and !t.nameIs(e.Title, "subagent")) e.Title else t.preview(prompt)),
        .model = actual_model,
        .effort = b.fallback(t.string(child, &.{"effort"}), b.fallback(effort, t.string(doc.root, &.{"reasoningEffort"}))),
        .status = if ((e.ExitCode orelse 0) != 0 or statusOf(e.Status, true) == .failed)
            .failed
        else if (activity)
            // The tool ends when creation is acknowledged, before the child finishes.
            statusOf("running", live)
        else if (async_active)
            .running
        else
            statusOf(state, live and (e.EndedAt.len == 0 or child_state.len > 0)),
        .step_count = @max(available, t.number(args, &.{ "_stepCount", "step_count", "childCount" })),
        .steps = steps.items,
        .prompt = prompt,
        .summary = summary,
        .started_at = b.fallback(t.string(child, &.{"startedAt"}), e.StartedAt),
        .ended_at = b.fallback(t.string(child, &.{ "endedAt", "finishedAt" }), if (native_spawn or child_state.len > 0) "" else e.EndedAt),
        .thread_id = resolved_thread_id,
        .run_id = b.fallback(t.string(child, &.{"runId"}), t.string(raw_root, &.{"runId"})),
    };
}

// Index wait results and status reports once per changed timeline. Keep row numbers, not
// parsed strings that could outlive the snapshot or the frame's scratch arena.
pub const Reports = struct {
    const Source = struct { index: usize, closed: bool = false };
    sources: std.AutoHashMapUnmanaged(u64, Source) = .empty,
    signature: u64 = 0,

    fn key(run: []const u8, id: []const u8) u64 {
        return b.keyId(b.keyId(b.id("child.report"), run), id);
    }

    fn resultFor(a: A, row: b.p.Entry) !V {
        const doc = try t.payload(a, row.Text);
        const raw = b.fallback(row.OutputTail, b.fallback(doc.trailing, row.OutputHead));
        return agentResult(a, if (raw.len == 0) doc.root else (try t.payload(a, raw)).root, 0);
    }

    // A close or follow-up can be in a later parent run. Kephal closes by
    // agent ID, whereas native providers typically address a child thread.
    fn mark(self: *Reports, a: A, id: []const u8, index: usize, closed: bool) !void {
        if (id.len == 0) return;
        try self.sources.put(a, b.keyId(b.id("child.closed"), id), .{ .index = index, .closed = closed });
    }

    fn closeIds(self: *Reports, a: A, ids: V, index: usize) !void {
        if (ids != .array) return;
        for (ids.array.items) |id| {
            if (id == .string) try self.mark(a, id.string, index, true);
        }
    }

    fn reopenIds(self: *Reports, a: A, ids: V, index: usize) !void {
        if (ids != .array) return;
        for (ids.array.items) |id| {
            if (id == .string) try self.mark(a, id.string, index, false);
        }
    }

    fn nativeClose(self: *Reports, a: A, temp: A, row: b.p.Entry, op: []const u8, i: usize) !void {
        if (statusOf(row.Status, true) != .completed) return;
        const doc = try t.payload(temp, row.Text);
        if (t.nameIs(op, "manage_subagents")) {
            if (t.nameIs(t.string(doc.args, &.{"action"}), "kill"))
                try self.closeIds(a, t.field(doc.args, &.{"conversationIds"}), i);
        } else if (t.nameIs(op, "swarm")) {
            if (t.nameIs(t.string(doc.args, &.{"action"}), "kill"))
                try self.mark(a, t.string(doc.args, &.{"name"}), i, true);
        } else if (t.nameIs(op, "collab:closeAgent")) {
            try self.closeIds(a, t.field(doc.root, &.{"receiverThreadIds"}), i);
        } else if (t.oneOf(op, &.{ "collab:resumeAgent", "resume_agent", "collab:sendInput", "send_input" })) {
            try self.reopenIds(a, t.field(doc.root, &.{"receiverThreadIds"}), i);
            try self.mark(a, t.string(doc.args, &.{ "agentId", "target", "id" }), i, false);
        } else {
            try self.mark(a, t.string(doc.args, &.{ "agentId", "target", "id" }), i, true);
        }
    }

    pub fn update(self: *Reports, a: A, temp: A, entries: []const b.p.Entry, start: usize) !void {
        if (start == 0) self.sources.clearRetainingCapacity() else {
            var it = self.sources.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.index >= start) self.sources.removeByPtr(kv.key_ptr);
            }
        }
        var sig: u64 = 0;
        for (entries[start..], start..) |row, i| {
            const event = row.agentEvent();
            if (event != .wait and event != .status and event != .control) continue;
            const op = b.p.agent_events.operation(row.Title, row.Text);
            if (event == .control and !t.oneOf(op, &.{ "subagent_close", "subagent_cancel", "subagent_followup", "close_agent", "collab:closeAgent", "collab:resumeAgent", "resume_agent", "collab:sendInput", "send_input", "manage_subagents", "swarm", "taskoutput" })) continue;
            sig = b.keyId(b.keyId(b.keyId(b.keyId(sig, row.Status), row.Text), row.OutputHead), row.OutputTail);
            if (event == .control and ((row.ExitCode orelse 0) != 0 or statusOf(row.Status, true) == .failed)) continue;
            if (event == .control and t.oneOf(op, &.{ "close_agent", "collab:closeAgent", "collab:resumeAgent", "resume_agent", "collab:sendInput", "send_input", "manage_subagents", "swarm" })) {
                try self.nativeClose(a, temp, row, op, i);
                continue;
            }
            if (t.nameIs(op, "taskoutput")) {
                const doc = try t.payload(temp, row.Text);
                const id = t.string(doc.args, &.{ "task_id", "taskId", "agent_id", "agentId", "id" });
                if (id.len > 0) try self.sources.put(a, key(row.RunID, id), .{ .index = i });
                sig = b.keyId(sig, row.EndedAt);
                continue;
            }
            if (t.nameIs(row.Title, "subAgentActivity")) {
                const id = t.string((try t.payload(temp, row.Text)).root, &.{"agentThreadId"});
                if (id.len > 0) try self.sources.put(a, key(row.RunID, id), .{ .index = i });
                sig = b.keyId(sig, row.EndedAt);
                continue;
            }
            if (event == .status or event == .control or t.nameIs(op, "subagent_wait")) {
                const result = try resultFor(temp, row);
                // A batch close can succeed for just a subset of requested IDs.
                try self.closeIds(a, t.field(result, &.{"closed"}), i);
                for (try childRecords(temp, result)) |child| {
                    const id = t.string(child, &.{"threadId"});
                    const closed = t.field(child, &.{"closed"});
                    if (closed == .bool) {
                        try self.mark(a, id, i, closed.bool);
                        try self.mark(a, t.string(child, &.{"id"}), i, closed.bool);
                    }
                    if (id.len > 0 and !t.nameIs(op, "subagent_followup")) try self.sources.put(a, key(row.RunID, id), .{ .index = i });
                }
                continue;
            }
            const states = t.field((try t.payload(temp, row.Text)).root, &.{"agentsStates"});
            if (states != .object) continue;
            for (states.object.keys(), states.object.values()) |id, state| {
                if (id.len == 0 or t.string(state, &.{"status"}).len == 0) continue;
                try self.sources.put(a, key(row.RunID, id), .{ .index = i });
            }
        }
        self.signature = sig;
    }

    fn applyTaskOutput(a: A, row: b.p.Entry, doc: t.Payload, live: bool, data: *SubagentData) !void {
        const raw = t.trim(b.fallback(row.OutputTail, b.fallback(doc.trailing, row.OutputHead)));
        const result = (try t.payload(a, raw)).root;
        const task = t.field(result, &.{"task"});
        const state_fields = &.{ "status", "state" };
        const retrieval = t.string(result, &.{"retrieval_status"});
        const pending = t.oneOf(retrieval, &.{ "not_ready", "timeout", "timed_out", "pending", "running" });
        const state = b.fallback(t.string(task, state_fields), if (pending) "" else t.string(result, state_fields));
        const block = t.field(doc.args, &.{"block"});
        const blocking = block == .null or (block == .bool and block.bool);

        // The query can finish before its target. Older blocking calls return
        // only the final text, whereas a poll needs an explicit child state.
        const plain_reply = result == .null and raw.len > 0 and raw[0] != '{' and raw[0] != '[' and
            !t.oneOf(raw, &.{ "not_ready", "timeout", "running", "pending" });
        const status = if (blocking and plain_reply and statusOf(row.Status, true) == .completed)
            .completed
        else
            statusOf(state, true);
        const txt = if (result == .null) try t.outputText(a, raw) else b.fallback(output(task, 0), output(result, 0));
        data.summary = b.fallback(txt, data.summary);
        if (status == .running or status == .waiting) {
            // A stale poll cannot restart an archived conversation.
            if (live) {
                data.status = status;
                data.ended_at = "";
            }
            return;
        }
        data.status = status;
        data.ended_at = b.fallback(t.string(task, &.{ "endedAt", "finishedAt" }), b.fallback(row.EndedAt, data.ended_at));
    }

    pub fn resolve(self: *const Reports, a: A, entries: []const b.p.Entry, run: []const u8, live: bool, data: *SubagentData) !void {
        var latest: ?Source = null;
        for ([_][]const u8{ data.agent_id, data.thread_id, data.name }) |id| {
            if (id.len == 0) continue;
            const source = self.sources.get(b.keyId(b.id("child.closed"), id)) orelse continue;
            if (latest == null or latest.?.index < source.index) latest = source;
        }
        if (latest) |source| data.closed = source.closed;
        if (data.thread_id.len == 0 or data.status == .failed) return;
        const src = self.sources.get(key(run, data.thread_id)) orelse
            (if (data.agent_id.len > 0) self.sources.get(key(run, data.agent_id)) else @as(?Source, null)) orelse
            return;
        const index = src.index;
        if (index >= entries.len) return;
        const row = entries[index];
        const doc = try t.payload(a, row.Text);
        const root = doc.root;
        if (t.nameIs(row.Title, "subAgentActivity")) {
            data.status = statusOf(t.string(root, &.{"kind"}), live);
            data.summary = b.fallback(output(root, 0), data.summary);
            data.ended_at = b.fallback(row.EndedAt, row.StartedAt);
            return;
        }
        if (t.nameIs(b.p.agent_events.operation(row.Title, row.Text), "taskoutput")) {
            return applyTaskOutput(a, row, doc, live, data);
        }
        const states = t.field(root, &.{"agentsStates"});
        const state = if (states == .object) states.object.get(data.thread_id) orelse return else blk: {
            for (try childRecords(a, try resultFor(a, row))) |record| {
                if (b.same(t.string(record, &.{"threadId"}), data.thread_id)) break :blk record;
            }
            return;
        };
        data.status = statusOf(t.string(state, &.{ "status", "state" }), live);
        const recipient = receiverInfo(root, data.thread_id);
        data.name = b.fallback(personalName(state), b.fallback(personalName(recipient), data.name));
        data.summary = b.fallback(output(state, 0), data.summary);
        data.ended_at = b.fallback(t.string(state, &.{ "endedAt", "finishedAt" }), data.ended_at);
    }
};

// A background delegation's acknowledgement can still say "running" when
// replayed days later. Only the matching child run owns its state and clock.
fn resolveChildRun(data: *SubagentData, runs: []const b.p.Run) void {
    if (data.thread_id.len == 0 or data.run_id.len == 0) return;
    for (runs) |run| {
        if (!b.same(run.ID, data.run_id) or !b.same(run.ThreadID, data.thread_id)) continue;
        if (run.State.len > 0) data.status = statusOf(run.State, run.FinishedAt.len == 0);
        data.started_at = b.fallback(run.StartedAt, b.fallback(run.CreatedAt, data.started_at));
        data.ended_at = b.fallback(run.FinishedAt, data.ended_at);
        return;
    }
}

pub fn conversation(f: *b.Frame, a: A, e: b.p.Entry, live: bool, detailed: bool) !SubagentData {
    var data = try parseAgent(a, e, live, detailed);
    try f.s.timeline.agent_reports.resolve(a, f.store.timeline, e.RunID, live, &data);
    resolveChildRun(&data, f.snap.Runs orelse &.{});
    if (childThread(f, data.thread_id)) |th| {
        data.closed = th.SubagentClosed orelse data.closed;
        data.name = b.fallback(data.name, usableName(th.Title));
        data.runtime = b.fallback(th.Runtime, data.runtime);
        data.model = b.fallback(data.model, th.Model);
        data.effort = b.fallback(data.effort, th.Effort);
        if (activeChildRun(f, th.ID) != null) data.status = .running;
    }
    return data;
}

pub fn isClosed(threads: []const b.p.Thread, id: []const u8, fallback: bool) bool {
    if (id.len != 0) for (threads) |th| {
        if (b.same(th.ID, id)) return th.SubagentClosed orelse fallback;
    };
    return fallback;
}

pub fn childThread(f: *const b.Frame, id: []const u8) ?b.p.Thread {
    if (id.len == 0 or b.same(id, f.store.active_thread)) return null;
    for (f.snap.Threads orelse &.{}) |th| {
        if (b.same(th.ID, id)) return th;
    }
    return null;
}

fn activeChildRun(f: *const b.Frame, thread_id: []const u8) ?b.p.Run {
    if (thread_id.len == 0) return null;
    for (f.store.active_runs) |run| {
        if (b.same(run.ThreadID, thread_id)) return run;
    }
    return null;
}

fn workerData(f: *const b.Frame, task: b.p.Task) SubagentData {
    const worker = childThread(f, task.WorkerThreadID);
    var data = SubagentData{
        .runtime = if (worker) |th| th.Runtime else "",
        .name = if (worker) |th| usableName(th.Title) else "",
        .role = task.Title,
        .model = if (worker) |th| th.Model else "",
        .effort = if (worker) |th| th.Effort else "",
        .status = if (activeTask(task)) .running else statusOf(task.State, t.oneOf(task.State, &.{ "queued", "ready", "blocked", "waiting", "pending", "human_wait" })),
        .prompt = b.fallback(task.Request, task.Contract),
        .summary = task.Detail,
        .step_count = 0,
        .steps = &.{},
        .thread_id = task.WorkerThreadID,
        .run_id = task.WorkerRunID,
    };
    for (f.snap.Runs orelse &.{}) |run| {
        if (run.ID.len > 0 and b.same(run.ID, data.run_id) and b.same(run.ThreadID, data.thread_id)) {
            data.started_at = run.StartedAt;
            data.ended_at = run.FinishedAt;
            data.prompt = b.fallback(data.prompt, run.Input);
            data.summary = b.fallback(run.Detail, data.summary);
            data.status = statusOf(run.State, run.FinishedAt.len == 0);
            break;
        }
    }
    return data;
}

pub const BrandList = struct {
    ids: [3]b.p.RuntimeBrand = @splat(.unknown),
    len: u8 = 0,

    pub fn add(list: *BrandList, brand: b.p.RuntimeBrand, unique: bool) void {
        if (unique) for (list.ids[0..list.len]) |other| {
            if (other == brand) return;
        };
        if (list.len == list.ids.len) return;
        list.ids[list.len] = brand;
        list.len += 1;
    }
};

test "compact brands preserve alias deduplication, duplicates in avatars and the unknown icon" {
    var brands: BrandList = .{};
    for ([_][]const u8{ "openai", "Codex", "other", "OC", "pi" }) |name|
        brands.add(b.p.RuntimeBrand.parse(name), true);
    try std.testing.expectEqualSlices(b.p.RuntimeBrand, &.{ .codex, .unknown, .opencode }, brands.ids[0..brands.len]);
    try std.testing.expectEqualStrings("", brands.ids[1].id());
    var avatars: BrandList = .{};
    avatars.add(.agy, false);
    avatars.add(.agy, false);
    try std.testing.expectEqualSlices(b.p.RuntimeBrand, &.{ .agy, .agy }, avatars.ids[0..avatars.len]);
}

pub fn paintBrand(c: *b.C, runtime: []const u8, area: b.R) !void {
    if (area.intersect(c.layer.clip).isEmpty()) return;
    if (runtime.len == 0) return b.live_shimmer.paintGlyph(c, .bot, area, c.palette.icon_muted);
    const before = c.scene.items.items.len;
    try c.runtimeBrand(runtime, area, null);
    if (c.scene.items.items.len > before) c.scene.items.items[c.scene.items.items.len - 1].i.rect = c.pixels(area);
}

pub fn paintSubagentAvatar(f: *b.Frame, slot: b.R, runtime: []const u8, moving: bool) !void {
    const c = f.c;
    if (slot.intersect(c.layer.clip).isEmpty()) return;
    const center = b.live_shimmer.centered;
    const outer: f32 = if (slot.w >= 28) @min(16, slot.w / 2) else 8.7;
    const radius = outer - 0.8;
    try c.box(center(slot, 2 * radius), radius, c.palette.panel_opaque);
    try paintBrand(c, runtime, center(slot, outer * 1.1));
    const ink = c.palette.marker;
    try c.border(center(slot, radius * 2), radius, @splat(0), b.ui.theme.withAlpha(ink, 0.20), 1.4);
    const turn: f32 = if (moving and !c.paused() and !c.scheduler.reduce_motion and !c.instant_transition) blk: {
        c.animateSubtle();
        break :blk @floatCast(@mod(b.live_shimmer.indicatorTime(f, c.workbench_time), 0.9) / 0.9);
    } else 0;
    const cx = slot.x + slot.w / 2;
    const cy = slot.y + slot.h / 2;
    const angle = turn * 2 * std.math.pi;
    try c.scene.conicBorder(c.pixels(center(slot, outer * 2)), outer * c.scale, 1.6 * c.scale, angle, &.{
        .{ .at = 0, .color = ink },           .{ .at = 0.275, .color = ink },
        .{ .at = 0.275, .color = @splat(0) }, .{ .at = 1, .color = @splat(0) },
    });
    for ([_]f32{ angle, angle + 0.55 * std.math.pi }) |a| {
        try c.box(rect(cx + radius * @sin(a) - 0.8, cy - radius * @cos(a) - 0.8, 1.6, 1.6), 0.8, ink);
    }
}

pub const Identity = struct {
    runtime: []const u8,
    title: []const u8,
    model: []const u8,
    status: Status,
    closed: bool = false,
};

pub fn identity(a: A, data: SubagentData, s: *const b.WorkbenchState) !Identity {
    const effort = if (data.effort.len != 0) @import("model_catalog.zig").effortLabel(s, data.effort) else "";
    return .{
        .runtime = data.runtime,
        .title = b.fallback(data.name, data.role),
        .model = if (data.model.len > 0 and data.effort.len > 0)
            try std.fmt.allocPrint(a, "{s} · {s}", .{ data.model, effort })
        else
            b.fallback(data.model, effort),
        .status = data.status,
        .closed = data.closed,
    };
}

pub const DrawerState = struct {
    open: bool = false,
    /// Floating Liquid Glass status & progress modal opened by clicking a subagent
    /// node in the sidebar tree (or a delegation row in chat).
    modal_open: bool = false,
    modal_history: bool = false,
    modal_key: u64 = 0,
    modal_parent_buf: [160]u8 = undefined,
    modal_parent_len: usize = 0,
    modal_child_buf: [160]u8 = undefined,
    modal_child_len: usize = 0,
    modal_native_run_buf: [160]u8 = undefined,
    modal_native_run_len: usize = 0,
    modal_label_buf: [192]u8 = undefined,
    modal_label_len: usize = 0,
    modal_runtime_buf: [48]u8 = undefined,
    modal_runtime_len: usize = 0,
    modal_model_buf: [128]u8 = undefined,
    modal_model_len: usize = 0,
    modal_effort_buf: [32]u8 = undefined,
    modal_effort_len: usize = 0,
    modal_parent_title_buf: [160]u8 = undefined,
    modal_parent_title_len: usize = 0,
    modal_scroll_y: f32 = 0,
    modal_content_h: f32 = 0,
    modal_following_bottom: bool = true,
    modal_last_key: u64 = 0,
    /// Zero means the directory, including when only one child exists.
    selected_key: u64 = 0,
    highlighted_key: u64 = 0,
    reveal_row: bool = false,
    list_scroll_y: f32 = 0,
    list_drag_offset: f32 = 0,
    preferred_run_hash: u64 = 0,
    width: f32 = 432,
    scroll_y: f32 = 0,
    content_h: f32 = 0,
    following_bottom: bool = true,
    last_selected_key: u64 = 0,
    slide_serial: ?u64 = null,
    slide: f32 = 0,
    followup_input: Editor,
    draft_thread: u64 = 0,
    drafts: std.AutoHashMapUnmanaged(u64, []u8) = .empty,
    stats_generation: ?u64 = null,
    cached_stats: Stats = .{},
    /// Live child-thread timeline loaded by Desktop (`history` RPC) when viewing a real child thread.
    child_thread_id: []const u8 = "",
    child_entries: []const b.p.Entry = &.{},
    /// Owned copy of the child thread ID currently desired by the open Side Chat panel (observed by Desktop).
    wanted_child_thread_buf: [160]u8 = undefined,
    wanted_child_thread_len: usize = 0,
    native_run_buf: [160]u8 = undefined,
    native_run_len: usize = 0,
    native_running: bool = false,
    child_unavailable: bool = false,

    pub fn wantedNativeRun(self: *const DrawerState) []const u8 {
        return self.native_run_buf[0..self.native_run_len];
    }

    pub fn wantedChildThread(self: *const DrawerState) []const u8 {
        return self.wanted_child_thread_buf[0..self.wanted_child_thread_len];
    }

    pub fn modalParentThread(self: *const DrawerState) []const u8 {
        return self.modal_parent_buf[0..self.modal_parent_len];
    }

    pub fn modalChildThread(self: *const DrawerState) []const u8 {
        return self.modal_child_buf[0..self.modal_child_len];
    }

    pub fn modalNativeRun(self: *const DrawerState) []const u8 {
        return self.modal_native_run_buf[0..self.modal_native_run_len];
    }

    pub fn isInspecting(self: *const DrawerState, key: u64, child_thread_id: []const u8) bool {
        if (!self.modal_open) return false;
        if (key != 0 and self.modal_key == key) return true;
        return child_thread_id.len > 0 and b.same(self.modalChildThread(), child_thread_id);
    }

    pub fn closeModal(self: *DrawerState) void {
        self.modal_open = false;
        if (!self.open) self.setWantedChildThread("");
    }

    fn copyBuf(dst: []u8, len_out: *usize, src: []const u8) void {
        const n = @min(src.len, dst.len);
        if (n > 0) @memcpy(dst[0..n], src[0..n]);
        len_out.* = n;
    }

    pub fn setWantedChildThread(self: *DrawerState, id: []const u8) void {
        self.native_run_len = 0;
        self.native_running = false;
        const n = if (id.len <= self.wanted_child_thread_buf.len) id.len else 0;
        if (n > 0) @memcpy(self.wanted_child_thread_buf[0..n], id[0..n]);
        self.wanted_child_thread_len = n;
    }

    pub fn init(a: A) !DrawerState {
        return .{
            .followup_input = try Editor.init(a, .{ .multiline = true }),
        };
    }

    pub fn deinit(self: *DrawerState, a: A) void {
        self.clearDrafts(a);
        self.followup_input.deinit();
        self.open = false;
        self.selected_key = 0;
        self.child_thread_id = "";
        self.child_entries = &.{};
        self.wanted_child_thread_len = 0;
    }

    fn clearDrafts(self: *DrawerState, a: A) void {
        var it = self.drafts.valueIterator();
        while (it.next()) |value| a.free(value.*);
        self.drafts.deinit(a);
        self.drafts = .empty;
        self.draft_thread = 0;
    }

    fn bindDraft(self: *DrawerState, a: A, id: []const u8) !void {
        const key = b.keyId(b.id("subagent.draft"), id);
        if (key == self.draft_thread) return;
        if (self.draft_thread != 0 and self.followup_input.text().len > 0) {
            const text = try a.dupe(u8, self.followup_input.text());
            errdefer a.free(text);
            if (try self.drafts.fetchPut(a, self.draft_thread, text)) |old| a.free(old.value);
        }
        const text = self.drafts.get(key) orelse "";
        try self.followup_input.setText(text);
        self.followup_input.setSelection(text.len, text.len);
        if (self.drafts.fetchRemove(key)) |old| a.free(old.value);
        self.draft_thread = key;
    }

    fn showList(self: *DrawerState) void {
        if (self.selected_key != 0) self.highlighted_key = self.selected_key;
        self.selected_key = 0;
        self.setWantedChildThread("");
    }

    pub fn setOpen(self: *DrawerState, open: bool) void {
        if (!open) {
            if (self.selected_key != 0) self.highlighted_key = self.selected_key;
            self.selected_key = 0;
            if (!self.modal_open) self.setWantedChildThread("");
            self.highlighted_key = 0;
            self.preferred_run_hash = 0;
            self.reveal_row = false;
            self.list_scroll_y = 0;
        }
        self.open = open;
    }

    pub fn resetForThreadSwitch(self: *DrawerState) void {
        self.modal_open = false;
        self.modal_history = false;
        self.modal_key = 0;
        self.modal_parent_len = 0;
        self.modal_child_len = 0;
        self.modal_native_run_len = 0;
        self.modal_scroll_y = 0;
        self.modal_content_h = 0;
        self.modal_last_key = 0;
        self.modal_following_bottom = true;
        self.setOpen(false);
        self.stats_generation = null;
        self.clearDrafts(self.followup_input.allocator);
        self.scroll_y = 0;
        self.content_h = 0;
        self.last_selected_key = 0;
        self.following_bottom = true;
        self.child_thread_id = "";
        self.child_entries = &.{};
        self.wanted_child_thread_len = 0;
        self.followup_input.setText("") catch {};
    }

    // Both navigation bars and the workspace request this on animation frames.
    // Cache only values, never slices borrowed from a replaceable snapshot.
    pub fn stats(self: *DrawerState, store: *const b.Store) Stats {
        if (self.stats_generation != store.generation) {
            self.cached_stats = statsForStore(store);
            self.stats_generation = store.generation;
        }
        return self.cached_stats;
    }
};

pub fn focusItem(f: *b.Frame, key: u64) void {
    const d = &f.s.subagent_drawer;
    d.open = true;
    d.showList();
    d.highlighted_key = key;
    d.reveal_row = true;
    d.preferred_run_hash = 0;
}

pub fn toggleForRun(f: *b.Frame, run_id: []const u8) void {
    const d = &f.s.subagent_drawer;
    const rh = if (run_id.len > 0) b.keyId(b.id("side.run"), run_id) else 0;
    if (d.open and d.selected_key == 0 and (rh == 0 or d.preferred_run_hash == rh or countForThread(f) <= 1)) {
        d.setOpen(false);
        return;
    }
    d.open = true;
    d.showList();
    d.preferred_run_hash = rh;
    d.highlighted_key = 0;
    d.reveal_row = true;
}

pub fn activeTask(task: b.p.Task) bool {
    return t.oneOf(task.State, &.{ "implementing", "verifying", "reviewing", "running", "in_progress", "active" });
}

pub fn taskInThread(task: b.p.Task, id: []const u8) bool {
    return id.len != 0 and !b.same(task.WorkerThreadID, id) and (b.same(task.SourceThreadID, id) or b.same(task.TargetThreadID, id));
}

/// The same worker can arrive through the task board and a tool result.
pub fn listedByDelegation(a: A, entries: []const b.p.Entry, worker: []const u8) bool {
    if (worker.len == 0) return false;
    for (entries) |e| {
        if (std.mem.indexOf(u8, e.Text, worker) == null and std.mem.indexOf(u8, e.OutputHead, worker) == null and
            std.mem.indexOf(u8, e.OutputTail, worker) == null and std.mem.indexOf(u8, e.Title, worker) == null) continue;
        if (!e.isSubagentEntry()) continue;
        const data = parseAgent(a, e, false, false) catch continue;
        if (b.same(data.thread_id, worker)) return true;
    }
    return false;
}

pub fn hasRunningChild(f: *const b.Frame, run: b.p.Run, entries: []const b.p.Entry) bool {
    var reports = Reports{};
    const a = f.c.temp();
    reports.update(a, a, entries, 0) catch {};
    for (entries) |child| {
        if (!b.same(child.RunID, run.ID) or !child.isSubagentEntry()) continue;
        var data = parseAgent(a, child, true, false) catch continue;
        reports.resolve(a, entries, run.ID, true, &data) catch continue;
        if (isClosed(f.snap.Threads orelse &.{}, data.thread_id, data.closed)) continue;
        resolveChildRun(&data, f.snap.Runs orelse &.{});
        if (data.status == .running) return true;
    }
    for (f.snap.Tasks orelse &.{}) |task| {
        if (taskInThread(task, run.ThreadID) and activeTask(task) and !isClosed(f.snap.Threads orelse &.{}, task.WorkerThreadID, false) and
            !listedByDelegation(a, entries, task.WorkerThreadID)) return true;
    }
    return false;
}

pub const Stats = struct {
    count: usize = 0,
    running: bool = false,
};

pub fn statsForStore(store: *const b.Store) Stats {
    const snap: b.p.Snapshot = if (store.snapshot) |sn| sn.value else .{};
    const tid = store.active_thread;
    var result = Stats{};
    var scratch = std.heap.ArenaAllocator.init(store.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    // The store indexes peer messages too. Those belong to the parent
    // conversation and cannot be opened as a separate child.
    if (store.timeline_agent_count != 0) {
        var reports = Reports{};
        reports.update(a, a, store.timeline, 0) catch {};
        for (store.timeline) |e| {
            if (!e.isSubagentEntry()) continue;
            const live = for (store.active_runs) |run| {
                if (b.same(run.ThreadID, tid) and (e.RunID.len == 0 or b.same(e.RunID, run.ID))) break true;
            } else false;
            var data = parseAgent(a, e, live, false) catch continue;
            reports.resolve(a, store.timeline, e.RunID, live, &data) catch {};
            if (isClosed(snap.Threads orelse &.{}, data.thread_id, data.closed)) continue;
            result.count += 1;
            if (result.running) continue;
            resolveChildRun(&data, snap.Runs orelse &.{});
            if (data.status == .running) result.running = true;
            if (data.thread_id.len > 0) for (store.active_runs) |run| {
                if (b.same(data.thread_id, run.ThreadID)) result.running = true;
            };
        }
    }
    for (snap.Tasks orelse &.{}) |task| {
        if (!taskInThread(task, tid)) continue;
        if (isClosed(snap.Threads orelse &.{}, task.WorkerThreadID, false) or listedByDelegation(a, store.timeline, task.WorkerThreadID)) continue;
        if (activeTask(task)) result.running = true;
        result.count += 1;
    }
    return result;
}

pub fn countForThread(f: *const b.Frame) usize {
    return f.s.subagent_drawer.stats(f.store).count;
}

fn jumpToEntry(f: *b.Frame, entry_index: usize) void {
    const s = &f.s.timeline;
    const history_offset: usize = @intFromBool(s.history_slot);
    for (s.segments.items, 0..) |seg, si| {
        if (entry_index >= seg.start and entry_index < seg.end) {
            s.list.following_bottom = false;
            s.list.scrollTo(@max(0, s.list.rowOffset(si + history_offset) - 24));
            s.navigator.triggerFlash(seg.key, f.c.workbench_time);
            f.c.requestFrame();
            return;
        }
    }
}

const SideItem = struct {
    key: u64,
    data: SubagentData,
    label: []const u8 = "",
    suffix: []const u8 = "",
    entry_index: ?usize = null,
    parent_run_id: []const u8 = "",
};

// Native runtime agents (Codex, AGY, Claude, OpenCode) have a provider child ID
// without a persisted Kephal thread. They are read-only here; never send follow-ups
// against a provider ID.
fn wantConversation(f: *const b.Frame, item: SideItem) void {
    const d = &f.s.subagent_drawer;
    const id = item.data.thread_id;
    if (childThread(f, id)) |th| return d.setWantedChildThread(th.ID);
    if (id.len == 0 or b.same(id, f.store.active_thread) or item.parent_run_id.len == 0 or item.parent_run_id.len > d.native_run_buf.len) return;
    const e = f.store.timeline[item.entry_index orelse return];
    if (!isNativeHistoryEntry(e)) return;
    d.setWantedChildThread(id);
    @memcpy(d.native_run_buf[0..item.parent_run_id.len], item.parent_run_id);
    d.native_run_len = item.parent_run_id.len;
    d.native_running = inProgress(item.data);
}

fn collectItems(f: *b.Frame, a: A) ![]const SideItem {
    return collectItemsIncluding(f, a, null);
}

// Only the original delegation row can request a closed child's transcript.
fn collectItemsIncluding(f: *b.Frame, a: A, history_key: ?u64) ![]const SideItem {
    var list: std.ArrayList(SideItem) = .empty;
    var seen_threads: std.StringHashMapUnmanaged(void) = .empty;
    const tid = f.store.active_thread;

    // Only a delegation can own a conversation. A peer message, a list of
    // runtimes or a wait result must never create a second child.
    for (f.store.timeline, 0..) |e, ei| {
        if (!e.isSubagentEntry()) continue;
        const live_entry = b.chat.activeEntry(f, e, ei);
        const key = b.w.childId(b.id("subagent.drawer.item"), b.chat.entryKey(tid, e));
        const data = try conversation(f, a, e, live_entry, f.s.subagent_drawer.selected_key == key or history_key == key);
        if (data.thread_id.len > 0) {
            try seen_threads.put(a, data.thread_id, {});
        }
        if (data.closed and history_key != key) continue;
        try list.append(a, .{
            .key = key,
            .data = data,
            .entry_index = ei,
            .parent_run_id = e.RunID,
        });
    }

    // 2. Task workers linked to this thread (deduplicated against timeline subagents).
    for (f.snap.Tasks orelse &.{}) |task| {
        if (!taskInThread(task, tid)) continue;
        if (task.WorkerThreadID.len > 0 and seen_threads.contains(task.WorkerThreadID)) continue;
        if (isClosed(f.snap.Threads orelse &.{}, task.WorkerThreadID, false)) continue;
        var data = workerData(f, task);
        if (data.thread_id.len > 0 and activeChildRun(f, data.thread_id) != null) data.status = .running;
        const key = b.keyId(b.keyId(b.id("subagent.worker"), tid), b.fallback(task.ID, task.WorkerThreadID));
        try list.append(a, .{
            .key = key,
            .data = data,
        });
    }

    // Assign labels in timeline order so a live status change never renames
    // a child. Only duplicate names and unnamed agents need an ordinal.
    var counts: std.StringHashMapUnmanaged(usize) = .empty;
    for (list.items) |*item| {
        const data = item.data;
        item.label = b.fallback(usableName(data.name), b.fallback(usableName(data.role), t.preview(data.prompt)));
        if (item.label.len == 0)
            item.label = b.chat.assistantName(b.p.canonicalRuntimeId(b.fallback(data.runtime, f.thread.Runtime))) orelse f.s.tr("Agent", "智能体");
        const slot = try counts.getOrPut(a, item.label);
        if (!slot.found_existing) slot.value_ptr.* = 0;
        slot.value_ptr.* += 1;
    }
    var ordinal: std.StringHashMapUnmanaged(usize) = .empty;
    for (list.items) |*item| {
        if (counts.get(item.label).? < 2) continue;
        const slot = try ordinal.getOrPut(a, item.label);
        if (!slot.found_existing) slot.value_ptr.* = 0;
        slot.value_ptr.* += 1;
        item.suffix = try std.fmt.allocPrint(a, " · {d}", .{slot.value_ptr.*});
    }
    return list.items;
}

fn selectedIndex(items: []const SideItem, d: *DrawerState) ?usize {
    if (d.selected_key == 0) return null;
    for (items, 0..) |item, i| {
        if (item.key == d.selected_key) return i;
    }
    // A removed child must never redirect a pending follow-up to another one.
    d.showList();
    return null;
}

fn inProgress(data: SubagentData) bool {
    return data.status == .running or data.status == .waiting;
}

fn runtimeLabel(f: *b.Frame, data: SubagentData) ![]const u8 {
    const runtime = b.fallback(data.runtime, f.thread.Runtime);
    const label = b.chat.assistantName(b.p.canonicalRuntimeId(runtime)) orelse runtime;
    if (data.model.len == 0) return label;
    const model = try b.app.model_name.resolveDisplayName(f.c.temp(), "", data.model);
    const detail = if (data.effort.len == 0) model else try std.fmt.allocPrint(f.c.temp(), "{s} · {s}", .{ model, @import("model_catalog.zig").effortLabel(f.s, data.effort) });
    if (label.len == 0 or b.same(label, model)) return detail;
    return std.fmt.allocPrint(f.c.temp(), "{s} · {s}", .{ label, detail });
}

fn paintName(c: *b.C, area: b.R, item: SideItem) !void {
    if (area.isEmpty()) return;
    const suffix_w = if (item.suffix.len > 0) try b.textWidth(c, item.suffix, 13.5, .semibold) else 0;
    const name_w = @max(0, area.w - suffix_w);
    try c.labelStyled(rect(area.x, area.y, name_w, area.h), item.label, .{ .px = 13.5, .weight = .semibold, .color = c.palette.text, .ellipsis = true });
    if (item.suffix.len > 0) {
        const offset = @min(name_w, try b.textWidth(c, item.label, 13.5, .semibold));
        try c.labelWeight(rect(area.x + offset, area.y, area.w - offset, area.h), item.suffix, 13.5, .semibold, c.palette.text, false);
    }
}

fn rowId(key: u64) u64 {
    return b.w.childId(b.id("subagent.list.row"), key);
}

fn paintDirectoryRow(f: *b.Frame, item: SideItem, row: b.R, highlighted: bool) !void {
    const c = f.c;
    const p = c.palette;
    const d = &f.s.subagent_drawer;
    const data = item.data;
    const hit = try c.control(rowId(item.key), row, true);
    const hover = hit.hovered or (hit.focused and c.focus_visible);
    if (highlighted or hover) {
        try c.box(row, 10, if (highlighted) b.ui.theme.withAlpha(p.run_accent, if (p.dark) 0.13 else 0.075) else p.surface_hover);
    }
    const compact = row.w < 360;
    const inset: f32 = if (compact) 9 else 14;
    const side: f32 = if (compact) 29 else 34;
    const icon = rect(row.x + inset, row.y + 11, side, side);
    const runtime = b.fallback(data.runtime, f.thread.Runtime);
    const show_icon = row.w >= 220;
    if (show_icon and data.status == .running) {
        try paintSubagentAvatar(f, icon, runtime, !c.paused());
    } else if (show_icon) {
        try c.border(icon, 10, b.ui.glass.glassControlBg(p, false), p.border_subtle, 1);
        try paintBrand(c, runtime, b.live_shimmer.centered(icon, if (compact) 16 else 18));
    }
    const x = if (show_icon) icon.right() + (if (compact) @as(f32, 9) else 12) else row.x + inset;
    const end = row.right() - inset;
    const state = statusMeta(f, data.status);
    const sw = 2 + try b.textWidth(c, state.label, 11.5, .medium);
    const sx = end - sw;
    const baseline = row.y + 19;
    try c.box(rect(sx - 11, baseline - 3, 6, 6), 3, state.color);
    try c.labelWeight(rect(sx, baseline - 9, sw, 18), state.label, 11.5, .medium, if (data.status == .completed) p.text_muted else state.color, false);
    const title_w = @max(0, sx - x - 21);
    try paintName(c, rect(x, baseline - 10, title_w, 20), item);
    const summary = t.preview(b.fallback(data.prompt, b.fallback(data.summary, data.role)));
    const meta = try runtimeLabel(f, data);
    const show_summary = summary.len > 0 and !b.same(summary, item.label);
    if (show_summary) try c.labelStyled(rect(x, row.y + 31, @max(0, end - x - 23), 18), summary, .{ .px = 12, .color = p.text_muted, .ellipsis = true });
    const sub = if (!show_summary and data.role.len > 0 and !b.same(data.role, item.label))
        try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ data.role, meta })
    else
        meta;
    try c.labelStyled(rect(x, row.y + (if (show_summary) @as(f32, 52) else 34), @max(0, end - x - 23), 16), sub, .{ .px = 11, .color = p.text_subtle, .ellipsis = true });
    try c.icon(.chevron_right, rect(end - 13, row.y + 35, 13, 13), if (hover) p.accent else p.icon_muted);
    if (hit.clicked) {
        d.selected_key = item.key;
        d.highlighted_key = item.key;
        d.last_selected_key = 0;
        wantConversation(f, item);
        c.requestFrame();
    }
}

fn paintDirectory(f: *b.Frame, pane: b.R, items: []const SideItem) !void {
    const c = f.c;
    const d = &f.s.subagent_drawer;
    if (c.layout.focused == b.id("subagent.side.input")) c.layout.focused = null;
    if (pane.isEmpty()) return;
    const old_clip = c.layer.clip;
    c.layer.clip = old_clip.intersect(pane);
    defer c.layer.clip = old_clip;
    try c.scene.pushClip(c.pixels(pane), 0);
    defer c.scene.popClip() catch unreachable;
    if (items.len == 0) {
        const loading = f.store.timeline_pending;
        const closed = !loading and f.store.timeline_agent_count > 0 and for (f.store.timeline) |entry| {
            if (entry.isSubagentEntry()) break true;
        } else false;
        const title = if (loading)
            f.s.tr("Loading subagents…", "正在加载子智能体…")
        else if (closed)
            f.s.tr("All subagents closed", "子智能体均已关闭")
        else
            f.s.tr("No subagents yet", "当前会话暂无子智能体");
        const hint = if (loading)
            ""
        else if (closed)
            f.s.tr("Open the original call in the conversation to view its history.", "可在主对话的原调用记录中查看详情。")
        else
            f.s.tr("Delegated tasks will appear here.", "委派任务后，可以在这里查看子智能体的对话。");
        _ = try b.w.emptyState(c, pane, .sparkles, title, hint, "");
        return;
    }
    const section_h: f32 = 34;
    const stride: f32 = 80;
    const id = b.id("subagent.list.scroll");
    const prev_wheel = c.layer.wheel;
    c.layer.wheel = id;
    defer c.layer.wheel = prev_wheel;
    try c.region(id, pane, false, .default);
    var live: usize = 0;
    for (items) |it| live += @intFromBool(inProgress(it.data));
    // Stable partition, newest first within each section. No sorting of the
    // timeline or mutation of selection when a child finishes.
    const order = try c.temp().alloc(usize, items.len);
    var write = [2]usize{ 0, live };
    var reverse = items.len;
    while (reverse > 0) {
        reverse -= 1;
        const group = @intFromBool(!inProgress(items[reverse].data));
        order[write[group]] = reverse;
        write[group] += 1;
    }
    const split = live > 0 and live < items.len;
    const content_h = b.num(items.len) * stride + (if (split) 2 * section_h else section_h) + 14;
    const limit = @max(0, content_h - pane.h);
    // Off-screen rows have no hit region. Move focus in the full visual
    // order and reveal the destination before registering this frame's rows.
    for (c.events.items) |ev| {
        if (ev.input != .key) continue;
        const key = ev.input.key;
        if (key.mods.alt or key.mods.ctrl or key.mods.super) continue;
        for (order, 0..) |index, n| {
            if (ev.target != rowId(items[index].key)) continue;
            const page: usize = @intFromFloat(@max(1, @floor(pane.h / stride) - 1));
            const dest = switch (key.code) {
                .home => 0,
                .end => order.len - 1,
                .up => n -| 1,
                .down => @min(n + 1, order.len - 1),
                .page_up => n -| page,
                .page_down => @min(n + page, order.len - 1),
                else => break,
            };
            d.highlighted_key = items[order[dest]].key;
            c.layout.focused = rowId(d.highlighted_key);
            d.reveal_row = true;
            break;
        }
    }
    if (d.reveal_row) {
        for (order, 0..) |index, n| {
            const it = items[index];
            if (d.highlighted_key != 0) {
                if (d.highlighted_key != it.key) continue;
            } else if (d.preferred_run_hash == 0 or b.keyId(b.id("side.run"), it.parent_run_id) != d.preferred_run_hash) continue;
            d.highlighted_key = it.key;
            const top = b.num(n) * stride + (if (split and n >= live) 2 * section_h else section_h) + 5;
            if (top < d.list_scroll_y or top + stride > d.list_scroll_y + pane.h)
                d.list_scroll_y = std.math.clamp(top - section_h, 0, limit);
            break;
        }
        d.reveal_row = false;
    }
    const scroll = try c.smoothScroll(id, &d.list_scroll_y, limit, .{});
    const width = @min(pane.w, 780);
    const left = pane.x + (pane.w - width) / 2;
    var y = pane.y + 5 - scroll.snapped;
    for (order, 0..) |index, n| {
        if (y >= pane.bottom()) break;
        if (n == 0 or n == live) {
            const active = n < live;
            const text = if (active) f.s.tr("In progress", "进行中") else f.s.tr("Finished", "已结束");
            if (y + section_h > pane.y) {
                const title = try std.fmt.allocPrint(c.temp(), "{s}  {d}", .{ text, if (active) live else items.len - live });
                try c.labelWeight(rect(left + 20, y + 1, width - 40, section_h), title, 12, .semibold, if (active) c.palette.run_accent else c.palette.text_muted, false);
            }
            y += section_h;
        }
        const row = rect(left + 8, y, width - 16, stride - 3);
        if (!row.intersect(c.layer.clip).isEmpty()) {
            const it = items[index];
            try paintDirectoryRow(f, it, row, it.key == d.highlighted_key);
            if (n + 1 < items.len and n + 1 != live)
                try c.divider(rect(left + 60, row.bottom() + 1, @max(0, width - 80), 0.5));
        }
        y += stride;
    }
    if (limit > 0 and pane.h > 40) {
        const rail = pane.h - 12;
        const thumb_h = std.math.clamp(rail * pane.h / content_h, @min(24, rail), rail);
        const top = pane.y + 6;
        const y_thumb = top + (rail - thumb_h) * d.list_scroll_y / limit;
        const grip = b.id("subagent.list.thumb");
        try c.region(grip, rect(pane.right() - 10, top, 10, rail), false, .default);
        for (c.events.items) |ev| {
            if (ev.target != grip) continue;
            const mouse_y = switch (ev.input) {
                .down => |pt| blk: {
                    d.list_drag_offset = if (pt.y >= y_thumb and pt.y <= y_thumb + thumb_h) pt.y - y_thumb else thumb_h / 2;
                    break :blk pt.y;
                },
                .move => |pt| if (ev.dragging) pt.y else continue,
                else => continue,
            };
            d.list_scroll_y = std.math.clamp((mouse_y - top - d.list_drag_offset) / (rail - thumb_h), 0, 1) * limit;
            c.requestFrame();
        }
        const over = c.pressed == grip or c.hovered == grip;
        const size: f32 = if (over) 6 else 3;
        try c.box(rect(pane.right() - 5 - size / 2, y_thumb, size, thumb_h), size / 2, b.ui.theme.withAlpha(c.palette.text_subtle, if (over) 0.85 else 0.45));
    }
}

/// Converts a SubagentData record (or live child-thread timeline) into a clean
/// chronological `[]const b.p.Entry` slice for `chat.paintSideConversation`.
fn resolveSideEntries(f: *const b.Frame, a: A, item: SideItem) ![]const b.p.Entry {
    const d = &f.s.subagent_drawer;
    // 1. Live child-thread timeline loaded directly from daemon (`history` RPC).
    if (item.data.thread_id.len > 0 and !b.same(item.data.thread_id, f.store.active_thread)) {
        if (b.same(d.child_thread_id, item.data.thread_id) and d.child_entries.len > 0) {
            return d.child_entries;
        }
        if (f.snap.ExtraTimelines) |others| {
            if (others.map.get(item.data.thread_id)) |hist| {
                if (hist.Entries) |ents| if (ents.len > 0) return ents;
            }
        }
    }

    // 2. Normalize inline native subagent (prompt + steps + final summary).
    var out: std.ArrayList(b.p.Entry) = .empty;
    if (item.data.prompt.len > 0) {
        try out.append(a, .{
            .ID = "prompt",
            .Kind = "user",
            .Text = item.data.prompt,
            .StartedAt = item.data.started_at,
        });
    }
    const steps = if (item.data.steps.len == 0 and item.data.step_count > 0 and item.entry_index != null)
        (try parseSubagent(a, f.store.timeline[item.entry_index.?], item.data.status == .running)).steps
    else
        item.data.steps;
    for (steps) |step| {
        try out.append(a, step.entry);
    }
    if (item.data.summary.len > 0) {
        const dup_last = if (out.getLastOrNull()) |last|
            b.same(last.Kind, "assistant") and b.same(last.Text, item.data.summary)
        else
            false;
        if (!dup_last) {
            try out.append(a, .{
                .ID = "reply",
                .Kind = "assistant",
                .Text = item.data.summary,
                .Status = switch (item.data.status) {
                    .running => "running",
                    .failed => "failed",
                    .interrupted => "interrupted",
                    else => "completed",
                },
                .StartedAt = item.data.started_at,
                .EndedAt = item.data.ended_at,
            });
        }
    }
    return out.items;
}

const DrawerLayout = struct {
    panel: b.R,
    conversation: b.R,
    bottom: bool,
};

fn drawerLayout(stage: b.R, island_height: f32, preferred_w: f32, progress: f32) DrawerLayout {
    const min_conv: f32 = 440;
    const available = stage.w - min_conv - 10;
    if (available >= 340) {
        const width = std.math.clamp(preferred_w, 340, @min(620, available));
        return .{
            .panel = rect(stage.right() - width * progress, stage.y, width, stage.h),
            .conversation = rect(stage.x, stage.y, stage.w - (width + 10) * progress, stage.h),
            .bottom = false,
        };
    }
    const height = std.math.clamp(island_height * 0.44, 220, @max(220, @min(420, island_height - 260)));
    return .{
        .panel = rect(stage.x, stage.bottom() - height * progress, stage.w, height),
        .conversation = rect(stage.x, stage.y, stage.w, @max(0, stage.h - height * progress)),
        .bottom = true,
    };
}

fn drawerProgress(f: *b.Frame) !f32 {
    const c = f.c;
    const d = &f.s.subagent_drawer;
    if (d.slide_serial == c.serial) return d.slide;
    if (d.open and c.layout.focus_trap == null and c.layout.focused != b.id("subagent.side.input")) {
        for (c.events.items) |ev| {
            if (ev.input == .key and ev.input.key.code == .escape) {
                d.open = false;
                c.requestFrame();
                break;
            }
        }
    }
    d.slide = try c.tween(b.id("subagent.drawer.slide"), if (d.open) 1.0 else 0.0, if (d.open) 0.220 else 0.175, .softEase);
    d.slide_serial = c.serial;
    return d.slide;
}

pub fn conversationRect(f: *b.Frame, stage: b.R) !b.R {
    return drawerLayout(stage, f.s.stage_rect.h, f.s.subagent_drawer.width, try drawerProgress(f)).conversation;
}

fn statusMeta(f: *const b.Frame, st: Status) struct { label: []const u8, color: b.w.Color } {
    const p = f.c.palette;
    return switch (st) {
        .running => .{ .label = f.s.tr("Running", "运行中"), .color = p.run_accent },
        .waiting => .{ .label = f.s.tr("Waiting", "等待中"), .color = p.wait_accent },
        .completed => .{ .label = f.s.tr("Completed", "已完成"), .color = p.ok_text },
        .failed => .{ .label = f.s.tr("Failed", "失败"), .color = p.fail_accent },
        .interrupted => .{ .label = f.s.tr("Interrupted", "已中断"), .color = p.text_subtle },
    };
}

// textArea already applies 8 points of padding on each side. Measure and
// paint the same inner width so CJK input doesn't wrap into a clipped line.
const composer_editor = b.w.EditorOptions{ .borderless = true, .font = .{ .px = 13 }, .auto_grow_lines = 4 };

fn composerTextRect(box: b.R) b.R {
    return rect(box.x + 6, box.y + 4, @max(40, box.w - 42), @max(0, box.h - 8));
}

fn paintFollowupComposer(f: *b.Frame, box: b.R, child: b.p.Thread, active_run: ?b.p.Run) !void {
    const c = f.c;
    const d = &f.s.subagent_drawer;
    const p = c.palette;
    const input_id = b.id("subagent.side.input");
    const focused = c.layout.focused == input_id;

    // Enter (without Shift) sends; Shift+Enter inserts a newline; Escape unfocuses.
    const routed = c.events.items;
    defer c.events.items = routed;
    var send_now = false;
    var needs_filter = false;
    for (routed) |ev| {
        if (ev.target == input_id and ev.input == .key) {
            const k = ev.input.key;
            if (k.code == .enter and !k.mods.shift and !k.mods.alt and !k.mods.ctrl and !k.mods.super) {
                send_now = true;
                needs_filter = true;
            } else if (k.code == .escape) {
                c.layout.focused = null;
                needs_filter = true;
            }
        }
    }
    if (needs_filter) {
        var filtered: std.ArrayList(@TypeOf(routed[0])) = .empty;
        for (routed) |ev| {
            if (ev.target == input_id and ev.input == .key) {
                const k = ev.input.key;
                if ((k.code == .enter and !k.mods.shift and !k.mods.alt and !k.mods.ctrl and !k.mods.super) or k.code == .escape) continue;
            }
            try filtered.append(c.temp(), ev);
        }
        c.events.items = filtered.items;
    }

    const bg = if (p.dark) b.ui.theme.mix(p.panel_opaque, p.text, 0.055) else b.ui.theme.withAlpha(b.ui.theme.hex(0xffffff), 0.88);
    const bd = if (focused) b.ui.theme.withAlpha(p.accent, 0.72) else b.ui.glass.glassCardBorder(p);
    try c.border(box, 14, bg, bd, if (focused) 1.25 else 1);

    const btn_size: f32 = 28;
    const btn_r = rect(box.right() - btn_size - 7, box.bottom() - btn_size - 7, btn_size, btn_size);
    const text_r = composerTextRect(box);
    var options = composer_editor;
    options.placeholder = if (text_r.w < 165) f.s.tr("Message…", "继续提问…") else f.s.tr("Message subagent…", "向子智能体继续提问…");
    _ = try b.w.textArea(c, input_id, text_r, &d.followup_input, options);

    const trimmed = std.mem.trim(u8, d.followup_input.text(), " \t\r\n");
    const can_send = trimmed.len > 0;
    const btn_id = b.id("subagent.side.send");
    const btn_hit = try c.control(btn_id, btn_r, active_run != null or can_send);
    if (active_run) |run| {
        const stop_bg = if (btn_hit.hovered) b.ui.theme.withAlpha(p.fail_accent, 0.22) else b.ui.theme.withAlpha(p.fail_accent, 0.14);
        try c.border(btn_r, btn_size / 2, stop_bg, b.ui.theme.withAlpha(p.fail_accent, 0.45), 1);
        try c.icon(.square, b.live_shimmer.centered(btn_r, 11), p.fail_accent);
        if (btn_hit.hovered) try b.w.tooltip(c, btn_r, f.s.tr("Stop subagent", "停止子智能体"));
        if (btn_hit.clicked) {
            try f.emit(.{ .cancel_run = .{ .RunID = run.ID } });
            c.requestFrame();
        }
    } else {
        const send_bg = if (can_send)
            (if (btn_hit.hovered) b.ui.theme.mix(p.accent_fill, p.text, 0.10) else p.accent_fill)
        else
            b.ui.theme.withAlpha(p.text, if (p.dark) 0.08 else 0.06);
        try c.box(btn_r, btn_size / 2, send_bg);
        const ic_col = if (can_send) p.accent_fg else p.text_subtle;
        try c.icon(.arrow_up, b.live_shimmer.centered(btn_r, 14), ic_col);
        if (btn_hit.clicked) send_now = true;
    }

    if (send_now and can_send and active_run == null) {
        const msg = try c.temp().dupe(u8, trimmed);
        try d.followup_input.setText("");
        d.following_bottom = true;
        try f.emit(.{ .send_subagent_followup = .{ .thread_id = child.ID, .text = msg } });
        c.requestFrame();
    }
}

/// Paints the ChatGPT-style subagent conversation panel directly inside the Right
/// Workspace Pane (no floating overlay, no duplicate outer glass frame or close button).
pub fn paintPanel(f: *b.Frame, panel: b.R) !void {
    const c = f.c;
    const d = &f.s.subagent_drawer;
    if (!d.modal_open) d.setWantedChildThread("");
    if (panel.isEmpty()) return;

    const prev_clip = c.layer.clip;
    const prev_wheel = c.layer.wheel;
    c.layer.clip = prev_clip.intersect(panel);
    defer {
        c.layer.clip = prev_clip;
        c.layer.wheel = prev_wheel;
    }
    try c.scene.pushClip(c.pixels(panel), 0);
    defer c.scene.popClip() catch unreachable;

    try paintPanelBody(f, panel, false);
}

pub fn paintDrawer(f: *b.Frame, stage: b.R) !void {
    const c = f.c;
    const d = &f.s.subagent_drawer;
    d.setWantedChildThread("");
    const slide = try drawerProgress(f);
    if (!d.open and slide <= 0.005) return;
    if (stage.isEmpty()) return;
    const layout = drawerLayout(stage, f.s.stage_rect.h, d.width, slide);
    const panel = layout.panel;
    const p = c.palette;

    // Interactive left-edge resize handle when docked side-by-side.
    if (!layout.bottom and d.open and slide >= 0.99) {
        const split_id = b.id("subagent.side.split");
        const hit_r = rect(panel.x - 5, panel.y + 12, 10, @max(0, panel.h - 24));
        try c.region(split_id, hit_r, false, .resize_horizontal);
        for (c.events.items) |ev| {
            if (ev.target == split_id and ev.input == .move and c.pressed == split_id) {
                const max_w = @max(@as(f32, 340), @min(620, stage.w - 440 - 10));
                d.width = std.math.clamp(stage.right() - ev.input.move.x, 340, max_w);
                c.requestFrame();
            }
        }
        const dragging = c.pressed == split_id;
        const hovering = c.hovered == split_id;
        if (dragging or hovering) {
            const gh: f32 = @min(44, panel.h * 0.16);
            try c.box(rect(panel.x - 2, panel.y + (panel.h - gh) / 2, 3, gh), 1.5, if (dragging) p.accent else p.text_subtle);
        }
    }

    try c.pushOverlay(null, false);
    defer c.popOverlay();
    c.layer.interactive = d.open;

    try c.scene.pushClip(c.pixels(stage), 13 * c.scale);
    defer c.scene.popClip() catch unreachable;

    const panel_first_item = c.scene.items.items.len;
    const panel_first_clip = c.scene.clips.items.len;
    defer {
        const panel_op = std.math.clamp(slide * 1.15, 0.0, 1.0);
        if (panel_op < 0.999) {
            c.scene.applyPoseAndOpacity(panel_first_item, panel_first_clip, 0, 0, 1, 1, 0, 0, panel_op);
        }
    }

    try c.region(b.id("subagent.drawer.bg"), panel, false, .default);
    if (layout.bottom) {
        try b.ui.glass.paintOverlayGlass(c, panel, 14, .popover);
    } else {
        try b.ui.glass.paintIslandGlass(c, panel, 14, .right_island);
    }
    try c.scene.pushClip(c.pixels(panel.inset(.all(1))), if (layout.bottom) 0 else 13 * c.scale);
    defer c.scene.popClip() catch unreachable;

    try paintPanelBody(f, panel, true);
}

fn paintPanelBody(f: *b.Frame, panel: b.R, show_close: bool) !void {
    const c = f.c;
    const d = &f.s.subagent_drawer;
    const p = c.palette;
    const items = try collectItems(f, c.temp());
    const active_idx = selectedIndex(items, d);
    if (active_idx == null) {
        if (show_close) {
            const close = rect(panel.right() - 39, panel.y + 8, 28, 28);
            try c.labelWeight(rect(panel.x + 18, panel.y + 8, @max(0, panel.w - 64), 28), f.s.tr("Subagents", "子智能体"), 14, .semibold, p.text, false);
            if ((try b.w.iconButton(c, b.id("subagent.drawer.close"), close, .x, .{ .tooltip = f.s.tr("Close", "关闭") })).clicked) {
                d.setOpen(false);
                try f.emit(.{ .set_subagents_pane = false });
                c.requestFrame();
            }
        }
        try paintDirectory(f, if (show_close) panel.inset(.{ .top = 42 }) else panel, items);
        return;
    }
    // ── Header Bar (52px) ────────────────────────────────────────────────────
    const hdr_h: f32 = 52;
    const head = rect(panel.x + 14, panel.y, @max(0, panel.w - 28), hdr_h);
    var actions_left = head.right();

    // Close button (standalone drawer mode only; right workspace pane provides its own tab/pane chrome).
    if (show_close) {
        const close_r = rect(actions_left - 26, head.y + (hdr_h - 26) / 2, 26, 26);
        if ((try b.w.iconButton(c, b.id("subagent.drawer.close"), close_r, .x, .{ .tooltip = f.s.tr("Close", "关闭") })).clicked) {
            d.setOpen(false);
            try f.emit(.{ .set_subagents_pane = false });
            c.requestFrame();
            return;
        }
        actions_left = close_r.x - 4;
    }

    if (active_idx) |ai| {
        const active = items[ai];
        // The header is not registered until the frame after activation.
        if (d.last_selected_key != active.key and c.focus_visible) c.layout.focused = b.id("subagent.side.back");
        const back = rect(head.x - 6, head.y + 10, 32, 32);
        if ((try b.w.iconButton(c, b.id("subagent.side.back"), back, .arrow_left, .{ .tooltip = f.s.tr("Back to subagents", "返回子智能体列表") })).clicked) {
            d.showList();
            if (c.focus_visible) {
                c.layout.focused = rowId(active.key);
                d.reveal_row = true;
            }
            c.requestFrame();
            return paintDirectory(f, if (show_close) panel.inset(.{ .top = 42 }) else panel, items);
        }
        const child_th = childThread(f, active.data.thread_id);
        const child_run = if (child_th) |th| activeChildRun(f, th.ID) else null;
        if (d.open or !show_close) wantConversation(f, active);

        // Open in main view button (when backed by a real child thread)
        if (child_th) |th| {
            const open_r = rect(actions_left - 26, head.y + (hdr_h - 26) / 2, 26, 26);
            if ((try b.w.iconButton(c, b.id("subagent.side.open_main"), open_r, .external_link, .{
                .tooltip = f.s.tr("Open in main view", "在主窗口打开完整会话"),
            })).clicked) {
                try f.emit(.{ .select_thread = .{ .project = th.ProjectID, .thread = th.ID } });
                d.setOpen(false);
                try f.emit(.{ .set_subagents_pane = false });
                c.requestFrame();
            }
            actions_left = open_r.x - 4;
        }

        // Locate in main chat button (when backed by a timeline entry)
        if (active.entry_index) |ei| {
            const loc_r = rect(actions_left - 26, head.y + (hdr_h - 26) / 2, 26, 26);
            if ((try b.w.iconButton(c, b.id("subagent.side.jump"), loc_r, .locate_fixed, .{
                .tooltip = f.s.tr("Jump to main chat", "定位到主会话"),
            })).clicked) {
                jumpToEntry(f, ei);
            }
            actions_left = loc_r.x - 4;
        }

        // Left avatar + title + status/model subtitle
        const rt = b.fallback(active.data.runtime, f.thread.Runtime);
        const is_running = active.data.status == .running or child_run != null;
        const avatar_r = rect(back.right() + 6, head.y + (hdr_h - 28) / 2, 28, 28);
        const show_avatar = panel.w >= 248;
        if (show_avatar and is_running) {
            try paintSubagentAvatar(f, avatar_r, rt, !c.scheduler.reduce_motion);
        } else if (show_avatar) {
            try c.border(avatar_r, 9, b.ui.glass.glassControlBg(p, false), p.border_subtle, 1);
            try paintBrand(c, rt, b.live_shimmer.centered(avatar_r, 15));
        }

        const text_x = if (show_avatar) avatar_r.right() + 10 else back.right() + 2;
        const text_w = @max(0, actions_left - text_x - 6);
        try paintName(c, rect(text_x, head.y + 8, text_w, 19), active);

        const sm = statusMeta(f, if (is_running) .running else active.data.status);
        const dot_y = head.y + 34;
        try c.box(rect(text_x, dot_y, 6, 6), 3, sm.color);
        const model_label = try runtimeLabel(f, active.data);
        const sub = if (model_label.len == 0) sm.label else try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ sm.label, model_label });
        try c.labelStyled(rect(text_x + 11, head.y + 28, @max(0, text_w - 11), 17), sub, .{
            .px = 11.5,
            .color = p.text_muted,
            .ellipsis = true,
        });

        var y = head.bottom();
        try c.divider(rect(panel.x + 12, y, @max(0, panel.w - 24), 1));
        y += 1;

        // Reserve space at the bottom for the follow-up composer when backed by a live child thread.
        const has_composer = child_th != null;
        if (child_th) |th| try d.bindDraft(f.s.allocator, th.ID);
        const composer_h: f32 = if (has_composer) blk: {
            const inner_w = composerTextRect(panel.inset(.{ .left = 12, .right = 12 })).w - 16;
            const mh = b.w.measureEditorHeight(c, &d.followup_input, composer_editor, inner_w, 1, 4);
            break :blk @max(@as(f32, 44), mh + 24);
        } else 0;
        const composer_gap: f32 = if (has_composer) composer_h + 18 else 36;

        const body = rect(panel.x, y, panel.w, @max(0, panel.bottom() - y - composer_gap));

        // Reset scroll when switching to a different subagent.
        if (d.last_selected_key != active.key) {
            d.last_selected_key = active.key;
            d.scroll_y = 0;
            d.content_h = 0;
            if (c.smooth_scrolls.getPtr(b.id("subagent.drawer.scroll"))) |sc| sc.reset(0);
            d.following_bottom = true;
        }

        if (!body.isEmpty()) {
            const scroll_id = b.id("subagent.drawer.scroll");
            const previous_wheel = c.layer.wheel;
            c.layer.wheel = scroll_id;
            defer c.layer.wheel = previous_wheel;
            try c.region(scroll_id, body, false, .default);
            const prev_max: f32 = @max(0, d.content_h - body.h);
            const max_opt: ?f32 = if (d.content_h > 0) prev_max else null;
            const sres = try c.smoothScroll(scroll_id, &d.scroll_y, max_opt, .{});
            const painted_scroll = sres.snapped;
            if (sres.had_trackpad or sres.had_wheel or sres.active) {
                const target = c.smooth_scrolls.get(scroll_id).?.target_y;
                d.following_bottom = target >= prev_max - 0.5 and d.scroll_y >= prev_max - 0.5;
            }

            try c.scene.pushClip(c.pixels(body), 0);
            defer c.scene.popClip() catch unreachable;
            const old_clip = c.layer.clip;
            c.layer.clip = old_clip.intersect(body);
            defer c.layer.clip = old_clip;
            const first_item = c.scene.items.items.len;
            const first_clip = c.scene.clips.items.len;

            const pad_x: f32 = @max(16, (body.w - 780) / 2);
            const content_w = @max(40, body.w - pad_x * 2);
            const start_y = body.y + 12 - painted_scroll;

            const side_entries = try resolveSideEntries(f, c.temp(), active);
            const empty_hint = if (d.native_run_len == 0) "" else if (!f.store.connected)
                f.s.tr("Reconnect to load this subagent’s conversation.", "重新连接后可加载子智能体对话。")
            else if (d.child_unavailable and b.same(d.child_thread_id, active.data.thread_id))
                f.s.tr("The local subagent conversation is unavailable.", "本地子智能体会话记录不可用。")
            else if (!b.same(d.child_thread_id, active.data.thread_id))
                f.s.tr("Loading subagent conversation…", "正在加载子智能体对话…")
            else
                "";
            const conv_h = try b.chat.paintSideConversation(f, active.key, rect(body.x + pad_x, start_y, content_w, 0), .{
                .entries = side_entries,
                .empty_hint = empty_hint,
                .runtime = rt,
                .running = is_running,
                .started_at = active.data.started_at,
                .ended_at = active.data.ended_at,
                .step_count_hint = active.data.step_count,
                .child_run = child_run,
            });

            const total_h = conv_h + 24;
            d.content_h = total_h;
            const max_scroll = @max(@as(f32, 0), total_h - body.h);
            if (d.following_bottom and max_scroll > d.scroll_y + 1) {
                d.scroll_y = max_scroll;
                c.requestFrame();
            } else if (d.scroll_y > max_scroll) {
                const dy = (painted_scroll - max_scroll) * c.scale;
                if (@abs(dy) > 0.01) c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy, 1, 1, 0, 0, 1);
                d.scroll_y = max_scroll;
                c.requestFrame();
            }

            // Floating jump-to-bottom pill when scrolled up.
            if (max_scroll - d.scroll_y > 48) {
                const jb = rect(body.right() - 40, body.bottom() - 40, 28, 28);
                const jhit = try c.control(b.id("subagent.side.bottom"), jb, true);
                try c.border(jb, 14, if (jhit.hovered) p.surface_hover else p.panel_opaque, b.ui.glass.glassCardBorder(p), 1);
                try c.icon(.chevron_down, b.live_shimmer.centered(jb, 14), if (jhit.hovered) p.text else p.text_muted);
                if (jhit.clicked) {
                    d.scroll_y = max_scroll;
                    d.following_bottom = true;
                    c.requestFrame();
                }
            }
        }

        if (child_th) |th| {
            const comp_r = rect(panel.x + 12, panel.bottom() - composer_h - 10, @max(40, panel.w - 24), composer_h);
            try paintFollowupComposer(f, comp_r, th, child_run);
        } else {
            const note = f.s.tr("Read-only · No linked chat", "只读记录 · 未关联独立会话");
            try c.label(rect(panel.x + 12, panel.bottom() - 34, panel.w - 24, 26), note, 11.5, p.text_subtle, true);
        }
    }
}

/// Opens the live Subagent Status & Progress Modal directly for a sidebar tree node
/// (works for both active and non-active parent sessions without switching threads).
pub fn openModalForNode(f: *b.Frame, node: b.sidebar_subagent_tree.Node) void {
    const d = &f.s.subagent_drawer;
    const changing = d.modal_key != node.key or !b.same(d.modalChildThread(), node.child_thread_id);
    d.modal_open = true;
    d.modal_history = node.closed;
    d.modal_key = node.key;
    DrawerState.copyBuf(&d.modal_parent_buf, &d.modal_parent_len, node.parent_thread_id);
    DrawerState.copyBuf(&d.modal_child_buf, &d.modal_child_len, node.child_thread_id);
    DrawerState.copyBuf(&d.modal_native_run_buf, &d.modal_native_run_len, node.native_run_id);
    DrawerState.copyBuf(&d.modal_label_buf, &d.modal_label_len, node.label);
    DrawerState.copyBuf(&d.modal_runtime_buf, &d.modal_runtime_len, node.runtime);
    DrawerState.copyBuf(&d.modal_model_buf, &d.modal_model_len, node.model);
    DrawerState.copyBuf(&d.modal_effort_buf, &d.modal_effort_len, node.effort);
    DrawerState.copyBuf(&d.modal_parent_title_buf, &d.modal_parent_title_len, node.parent_title);
    if (changing) {
        d.modal_scroll_y = 0;
        d.modal_content_h = 0;
        d.modal_following_bottom = true;
        d.modal_last_key = 0;
    }
    armModalWantedThread(f, node.child_thread_id, node.native_run_id, !node.closed and (node.status == .running or node.status == .waiting));
}

/// Opens the live Subagent Status & Progress Modal for a delegation item key in the active chat.
pub fn openModalForKey(f: *b.Frame, key: u64) void {
    if (f.s.side.subagent_tree.findNode(key, "")) |node| {
        openModalForNode(f, node);
        return;
    }
    const items = collectItemsIncluding(f, f.c.temp(), key) catch return;
    for (items) |it| {
        if (it.key != key) continue;
        const is_native = if (it.entry_index) |ei| isNativeHistoryEntry(f.store.timeline[ei]) else false;
        openModalForNode(f, .{
            .key = it.key,
            .parent_thread_id = f.store.active_thread,
            .parent_title = b.fallback(f.thread.Title, f.s.tr("New thread", "新会话")),
            .child_thread_id = it.data.thread_id,
            .closed = it.data.closed,
            .native_run_id = if (is_native and childThread(f, it.data.thread_id) == null) it.parent_run_id else "",
            .entry_index = it.entry_index,
            .runtime = b.fallback(it.data.runtime, f.thread.Runtime),
            .label = it.label,
            .role = it.data.role,
            .model = it.data.model,
            .effort = it.data.effort,
            .prompt = it.data.prompt,
            .summary = it.data.summary,
            .started_at = it.data.started_at,
            .ended_at = it.data.ended_at,
            .run_id = it.data.run_id,
            .step_count = it.data.step_count,
            .status = it.data.status,
        });
        return;
    }
}

fn findThreadAny(f: *const b.Frame, id: []const u8) ?b.p.Thread {
    if (id.len == 0) return null;
    for (f.snap.Threads orelse &.{}) |th| {
        if (b.same(th.ID, id)) return th;
    }
    return null;
}

fn armModalWantedThread(f: *const b.Frame, child_id: []const u8, native_run_id: []const u8, running: bool) void {
    const d = &f.s.subagent_drawer;
    if (child_id.len == 0 or b.same(child_id, f.store.active_thread)) {
        d.setWantedChildThread("");
        return;
    }
    if (findThreadAny(f, child_id) != null) {
        d.setWantedChildThread(child_id);
        return;
    }
    if (native_run_id.len > 0 and native_run_id.len <= d.native_run_buf.len) {
        d.setWantedChildThread(child_id);
        @memcpy(d.native_run_buf[0..native_run_id.len], native_run_id);
        d.native_run_len = native_run_id.len;
        d.native_running = running;
    } else {
        d.setWantedChildThread("");
    }
}

fn formatModalDuration(f: *const b.Frame, started_at: []const u8, ended_at: []const u8, running: bool) ![]const u8 {
    const start_sec = b.sidebar.parseIsoUnix(started_at) orelse return "";
    const end_sec: i64 = if (running)
        f.s.now_unix
    else if (ended_at.len >= 10)
        (b.sidebar.parseIsoUnix(ended_at) orelse f.s.now_unix)
    else
        return "";
    if (end_sec <= 0 or end_sec < start_sec) return "";
    const secs: u64 = @intCast(end_sec - start_sec);
    const en = f.s.language == .en;
    if (secs < 60) return if (en)
        std.fmt.allocPrint(f.c.temp(), "{d}s", .{secs})
    else
        std.fmt.allocPrint(f.c.temp(), "{d} 秒", .{secs});
    const mins = secs / 60;
    const rem = secs % 60;
    if (mins < 60) return if (en)
        std.fmt.allocPrint(f.c.temp(), "{d}m {d:0>2}s", .{ mins, rem })
    else
        std.fmt.allocPrint(f.c.temp(), "{d} 分 {d:0>2} 秒", .{ mins, rem });
    return if (en)
        std.fmt.allocPrint(f.c.temp(), "{d}h {d:0>2}m", .{ mins / 60, mins % 60 })
    else
        std.fmt.allocPrint(f.c.temp(), "{d} 小时 {d:0>2} 分", .{ mins / 60, mins % 60 });
}

fn countConversationSteps(entries: []const b.p.Entry) usize {
    var count: usize = 0;
    for (entries) |e| {
        if (b.same(e.Kind, "tool") or b.same(e.Kind, "subagent") or b.same(e.Kind, "reasoning") or b.same(e.Kind, "thinking")) {
            count += 1;
        }
    }
    return count;
}

fn latestProgressPhrase(f: *const b.Frame, entries: []const b.p.Entry, status: Status, summary: []const u8) ![]const u8 {
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const e = entries[i];
        if (status == .running) {
            if (b.same(e.Kind, "tool") or b.same(e.Kind, "subagent")) {
                const info = t.classifyIn(f.c.temp(), e) catch continue;
                const verb = if (f.s.language == .en) info.verb_en else info.verb_zh;
                const detail = if (verb.len > 0 and info.target.len > 0)
                    try std.fmt.allocPrint(f.c.temp(), "{s} {s}", .{ verb, t.firstLine(info.target) })
                else
                    b.fallback(t.firstLine(info.target), b.fallback(verb, e.Title));
                if (detail.len > 0) {
                    return if (f.s.language == .en)
                        std.fmt.allocPrint(f.c.temp(), "Working · {s}", .{detail})
                    else
                        std.fmt.allocPrint(f.c.temp(), "正在执行 · {s}", .{detail});
                }
            } else if (b.same(e.Kind, "reasoning") or b.same(e.Kind, "thinking")) {
                return f.s.tr("Thinking through the next step…", "正在思考下一步…");
            }
        }
    }
    return switch (status) {
        .running => f.s.tr("Subagent is running live…", "子代理正在实时执行…"),
        .waiting => f.s.tr("Waiting for input or sub-task…", "等待输入或子任务返回…"),
        .completed => f.s.tr("Completed cleanly · slot released", "已完成 · 运行槽位已释放"),
        .failed => blk: {
            const detail = t.firstLine(summary);
            break :blk if (detail.len > 0) detail else f.s.tr("Subagent execution failed", "子代理执行失败");
        },
        .interrupted => f.s.tr("Stopped before completion", "已停止执行"),
    };
}

const modal_id = b.id("subagent.live.modal");

/// Paints the floating Liquid Glass modal window showing real-time status, progress,
/// step stream, and follow-up controls for the clicked subagent.
pub fn paintModal(f: *b.Frame, viewport: b.R) !void {
    const c = f.c;
    const d = &f.s.subagent_drawer;
    const margin_x: f32 = if (viewport.w < 540) 14 else 32;
    const margin_y: f32 = if (viewport.h < 460) 14 else 34;
    const mw = std.math.clamp(viewport.w - margin_x * 2, @min(380, @max(0, viewport.w - 20)), 780);
    const mh = std.math.clamp(viewport.h - margin_y * 2, @min(340, @max(0, viewport.h - 20)), 660);
    const modal_r = rect(viewport.x + (viewport.w - mw) * 0.5, viewport.y + (viewport.h - mh) * 0.5, mw, mh);

    const res = try b.w.glassModal(c, viewport, modal_r, .{
        .id = modal_id,
        .open = &d.modal_open,
        .radius = 14,
        .motion = .dialog,
        .dialog_material = true,
        .dismiss_outside = true,
        .content = paintModalContent,
    });
    if (res.dismissed or (!d.modal_open and !d.open)) {
        if (!d.open) d.setWantedChildThread("");
    }
}

fn paintModalContent(c: *b.C, panel: b.R) !void {
    const f = b.Frame.get(c);
    const d = &f.s.subagent_drawer;
    const p = c.palette;
    if (panel.isEmpty()) return;

    // Resolve live node from sidebar tree (works across ALL sessions!) and active-chat SideItem if present.
    const live_node = f.s.side.subagent_tree.findNode(d.modal_key, d.modalChildThread());
    const active_items = if (b.same(d.modalParentThread(), f.store.active_thread) or d.modalParentThread().len == 0)
        (collectItemsIncluding(f, c.temp(), d.modal_key) catch &.{})
    else
        &.{};
    var matched_side: ?SideItem = null;
    for (active_items) |it| {
        if (it.key == d.modal_key or (d.modalChildThread().len > 0 and b.same(it.data.thread_id, d.modalChildThread()))) {
            matched_side = it;
            break;
        }
    }

    const child_id = if (live_node) |n|
        b.fallback(n.child_thread_id, d.modalChildThread())
    else if (matched_side) |si|
        b.fallback(si.data.thread_id, d.modalChildThread())
    else
        d.modalChildThread();
    const native_run = if (live_node) |n|
        b.fallback(n.native_run_id, d.modalNativeRun())
    else
        d.modalNativeRun();
    const closed = isClosed(f.snap.Threads orelse &.{}, child_id, if (matched_side) |si| si.data.closed else d.modal_history);
    if (closed and !d.modal_history and d.modal_open) {
        d.closeModal();
        c.requestFrame();
        return;
    }
    const child_th = if (closed) null else findThreadAny(f, child_id);
    const child_run = if (child_th) |th| activeChildRun(f, th.ID) else null;

    var data = SubagentData{
        .runtime = if (live_node) |n| b.fallback(n.runtime, d.modal_runtime_buf[0..d.modal_runtime_len]) else if (matched_side) |si| si.data.runtime else d.modal_runtime_buf[0..d.modal_runtime_len],
        .name = if (live_node) |n| b.fallback(n.label, d.modal_label_buf[0..d.modal_label_len]) else if (matched_side) |si| si.label else d.modal_label_buf[0..d.modal_label_len],
        .role = if (live_node) |n| n.role else if (matched_side) |si| si.data.role else "",
        .model = if (live_node) |n| b.fallback(n.model, d.modal_model_buf[0..d.modal_model_len]) else if (matched_side) |si| si.data.model else d.modal_model_buf[0..d.modal_model_len],
        .effort = if (live_node) |n| b.fallback(n.effort, d.modal_effort_buf[0..d.modal_effort_len]) else if (matched_side) |si| si.data.effort else d.modal_effort_buf[0..d.modal_effort_len],
        .status = if (child_run != null) .running else if (matched_side) |si| si.data.status else if (live_node) |n| n.status else .completed,
        .step_count = if (matched_side) |si| si.data.step_count else if (live_node) |n| n.step_count else 0,
        .steps = if (matched_side) |si| si.data.steps else &.{},
        .prompt = if (matched_side) |si| si.data.prompt else if (live_node) |n| n.prompt else "",
        .summary = if (matched_side) |si| si.data.summary else if (live_node) |n| n.summary else "",
        .started_at = if (child_run) |run| b.fallback(run.StartedAt, run.CreatedAt) else if (matched_side) |si| si.data.started_at else if (live_node) |n| n.started_at else "",
        .ended_at = if (child_run != null) "" else if (matched_side) |si| si.data.ended_at else if (live_node) |n| n.ended_at else "",
        .thread_id = child_id,
        .run_id = if (child_run) |run| run.ID else if (live_node) |n| n.run_id else "",
    };
    if (child_th) |th| {
        if (th.Runtime.len > 0) data.runtime = th.Runtime;
        if (th.Model.len > 0) data.model = th.Model;
        if (th.Effort.len > 0) data.effort = th.Effort;
        if (data.name.len == 0) data.name = usableName(th.Title);
    }

    if (closed and inProgress(data)) data.status = .interrupted;
    const rt = b.fallback(data.runtime, f.thread.Runtime);
    const is_running = data.status == .running or child_run != null;
    if (d.modal_open) armModalWantedThread(f, child_id, native_run, is_running or data.status == .waiting);

    const synthetic_item = SideItem{
        .key = if (d.modal_key != 0) d.modal_key else b.id("subagent.modal.anon"),
        .data = data,
        .label = b.fallback(data.name, b.chat.assistantName(b.p.canonicalRuntimeId(rt)) orelse f.s.tr("Subagent", "子代理")),
        .entry_index = if (matched_side) |si| si.entry_index else if (live_node) |n| n.entry_index else null,
        .parent_run_id = native_run,
    };

    try c.scene.pushClip(c.pixels(panel.inset(.all(1))), 13 * c.scale);
    defer c.scene.popClip() catch unreachable;

    // ── Header Bar (58 DIP) ──────────────────────────────────────────────────
    const hdr_h: f32 = 58;
    const head = rect(panel.x + 18, panel.y, @max(0, panel.w - 36), hdr_h);
    var actions_left = head.right();

    // Trailing 28×28 hover-only icon-only Close button (matching Atelier Settings chrome, no "Esc" label).
    const close_r = rect(actions_left - 28, head.y + (hdr_h - 28) * 0.5, 28, 28);
    {
        const cid = b.id("subagent.modal.close");
        const hit = try c.control(cid, close_r, true);
        const press = try b.w.ButtonPress.begin(c, cid, hit);
        defer press.apply(c, close_r);
        press.trackPointer(c, close_r);
        try b.ui.glass.paintHoverLiquidButton(c, close_r, b.w.ControlMetrics.radius(close_r.h), .subtle, hit.hovered, hit.pressed, hit.focused, false, false, press.hover, press.lean(c, close_r), std.math.clamp(press.amount, 0, 1), press.light);
        try c.icon(.x, b.live_shimmer.centered(close_r, 15), if (hit.hovered or hit.pressed) p.text else p.text_muted);
        if (hit.hovered) try b.w.tooltip(c, close_r, f.s.tr("Close", "关闭"));
        if (hit.clicked) {
            d.closeModal();
            c.requestFrame();
            return;
        }
    }
    actions_left = close_r.x - 6;

    // Open in main view button when backed by a persisted child thread.
    if (child_th) |th| {
        const open_r = rect(actions_left - 28, head.y + (hdr_h - 28) * 0.5, 28, 28);
        const oid = b.id("subagent.modal.open_main");
        const hit = try c.control(oid, open_r, true);
        const press = try b.w.ButtonPress.begin(c, oid, hit);
        defer press.apply(c, open_r);
        press.trackPointer(c, open_r);
        try b.ui.glass.paintHoverLiquidButton(c, open_r, b.w.ControlMetrics.radius(open_r.h), .subtle, hit.hovered, hit.pressed, hit.focused, false, false, press.hover, press.lean(c, open_r), std.math.clamp(press.amount, 0, 1), press.light);
        try c.icon(.external_link, b.live_shimmer.centered(open_r, 14), if (hit.hovered or hit.pressed) p.text else p.text_muted);
        if (hit.hovered) try b.w.tooltip(c, open_r, f.s.tr("Open as full session", "作为完整会话打开"));
        if (hit.clicked) {
            try f.emit(.{ .select_thread = .{ .project = th.ProjectID, .thread = th.ID } });
            d.closeModal();
            c.requestFrame();
            return;
        }
        actions_left = open_r.x - 6;
    }

    // Locate in parent chat when viewing the active thread's subagent.
    if (synthetic_item.entry_index) |ei| {
        if (b.same(d.modalParentThread(), f.store.active_thread) or d.modalParentThread().len == 0) {
            const loc_r = rect(actions_left - 28, head.y + (hdr_h - 28) * 0.5, 28, 28);
            const lid = b.id("subagent.modal.jump");
            const hit = try c.control(lid, loc_r, true);
            const press = try b.w.ButtonPress.begin(c, lid, hit);
            defer press.apply(c, loc_r);
            press.trackPointer(c, loc_r);
            try b.ui.glass.paintHoverLiquidButton(c, loc_r, b.w.ControlMetrics.radius(loc_r.h), .subtle, hit.hovered, hit.pressed, hit.focused, false, false, press.hover, press.lean(c, loc_r), std.math.clamp(press.amount, 0, 1), press.light);
            try c.icon(.locate_fixed, b.live_shimmer.centered(loc_r, 14), if (hit.hovered or hit.pressed) p.text else p.text_muted);
            if (hit.hovered) try b.w.tooltip(c, loc_r, f.s.tr("Locate in parent session", "定位到主会话"));
            if (hit.clicked) {
                jumpToEntry(f, ei);
                d.closeModal();
                c.requestFrame();
                return;
            }
            actions_left = loc_r.x - 6;
        }
    }

    // Stop button when a live child run is active.
    if (child_run) |run| {
        const stop_lbl = f.s.tr("Stop", "停止");
        const sw = 28 + try b.textWidth(c, stop_lbl, 12, .medium);
        const stop_r = rect(actions_left - sw, head.y + (hdr_h - 28) * 0.5, sw, 28);
        const sid = b.id("subagent.modal.stop");
        const hit = try c.control(sid, stop_r, true);
        const bg = if (hit.hovered) b.ui.theme.withAlpha(p.fail_accent, 0.22) else b.ui.theme.withAlpha(p.fail_accent, 0.13);
        try c.border(stop_r, 8, bg, b.ui.theme.withAlpha(p.fail_accent, 0.42), 1);
        try c.icon(.square, rect(stop_r.x + 9, stop_r.y + 9, 10, 10), p.fail_accent);
        try c.labelWeight(rect(stop_r.x + 22, stop_r.y, sw - 28, stop_r.h), stop_lbl, 12, .medium, p.fail_accent, false);
        if (hit.clicked) {
            try f.emit(.{ .cancel_run = .{ .RunID = run.ID } });
            c.requestFrame();
        }
        actions_left = stop_r.x - 8;
    }

    // Left avatar + title + inline status pill + model/parent subtitle.
    const avatar_r = rect(head.x, head.y + (hdr_h - 32) * 0.5, 32, 32);
    if (is_running) {
        try paintSubagentAvatar(f, avatar_r, rt, !c.scheduler.reduce_motion);
    } else {
        try c.border(avatar_r, 10, b.ui.glass.glassControlBg(p, false), p.border_subtle, 1);
        try paintBrand(c, rt, b.live_shimmer.centered(avatar_r, 17));
    }

    const sm = statusMeta(f, if (is_running) .running else data.status);
    const pill_w = 22 + try b.textWidth(c, sm.label, 11, .medium);
    const text_x = avatar_r.right() + 12;
    const text_avail = @max(0, actions_left - text_x - 8);
    const title_max_w = @max(40, text_avail - pill_w - 8);
    const title_nat_w = try b.textWidth(c, synthetic_item.label, 14.5, .semibold);
    const title_w = @min(title_max_w, title_nat_w + 2);
    try c.labelStyled(rect(text_x, head.y + 10, title_w, 20), synthetic_item.label, .{
        .px = 14.5,
        .weight = .semibold,
        .color = p.text,
        .ellipsis = true,
    });
    if (text_x + title_w + 8 + pill_w <= actions_left) {
        const pill_r = rect(text_x + title_w + 8, head.y + 10, pill_w, 20);
        try c.border(
            pill_r,
            10,
            b.ui.theme.withAlpha(sm.color, if (p.dark) 0.16 else 0.11),
            b.ui.theme.withAlpha(sm.color, if (p.dark) 0.36 else 0.28),
            1,
        );
        try c.box(rect(pill_r.x + 7, pill_r.y + 7, 6, 6), 3, sm.color);
        try c.labelWeight(rect(pill_r.x + 16, pill_r.y, pill_w - 20, pill_r.h), sm.label, 11, .medium, sm.color, false);
    }

    const model_label = try runtimeLabel(f, data);
    const parent_title = if (live_node) |n| n.parent_title else d.modal_parent_title_buf[0..d.modal_parent_title_len];
    const sub_line = if (model_label.len > 0 and parent_title.len > 0)
        try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ model_label, parent_title })
    else
        b.fallback(model_label, parent_title);
    if (sub_line.len > 0) {
        try c.labelStyled(rect(text_x, head.y + 32, text_avail, 17), sub_line, .{
            .px = 11.5,
            .color = p.text_muted,
            .ellipsis = true,
        });
    }

    var y = head.bottom();
    try c.divider(rect(panel.x + 14, y, @max(0, panel.w - 28), 1));
    y += 1;

    // Resolve live entries first so the real-time status & progress strip shows accurate step count and active phase.
    const side_entries = try resolveSideEntries(f, c.temp(), synthetic_item);
    const step_count = @max(data.step_count, countConversationSteps(side_entries));

    // ── Real-Time Status & Progress Strip (36 DIP) ───────────────────────────
    const strip_h: f32 = 36;
    const strip = rect(panel.x + 1, y, @max(0, panel.w - 2), strip_h);
    try c.box(strip, 0, b.ui.theme.withAlpha(p.text, if (p.dark) 0.025 else 0.018));

    const dur_str = try formatModalDuration(f, data.started_at, data.ended_at, is_running);
    if (is_running and f.store.connected) c.scheduleRefresh(1.0);
    const step_str = if (step_count > 0)
        (if (f.s.language == .en)
            try std.fmt.allocPrint(c.temp(), "{d} step{s}", .{ step_count, if (step_count == 1) "" else "s" })
        else
            try std.fmt.allocPrint(c.temp(), "{d} 步", .{step_count}))
    else
        "";
    var metrics_right = strip.right() - 18;
    if (dur_str.len > 0) {
        const dw = try b.tnumWidth(c, dur_str, 11.5, .medium);
        try b.composer.drawTnumLabel(c, rect(metrics_right - dw - 2, strip.y, dw + 2, strip_h - 2), dur_str, 11.5, .medium, false, if (is_running) p.run_accent else p.text_muted);
        metrics_right -= dw + 14;
    }
    if (step_str.len > 0) {
        const sw = try b.tnumWidth(c, step_str, 11.5, .medium);
        const badge_r = rect(metrics_right - sw - 14, strip.y + 7, sw + 14, 20);
        try c.border(badge_r, 6, b.ui.theme.withAlpha(p.text, if (p.dark) 0.06 else 0.045), b.ui.theme.withAlpha(p.border_subtle, 0.7), 1);
        try b.composer.drawTnumLabel(c, badge_r, step_str, 11, .medium, true, p.text_muted);
        metrics_right = badge_r.x - 10;
    }

    const phase_dot_x = strip.x + 22;
    const phase_dot_y = strip.y + (strip_h - 2) * 0.5;
    try b.live_shimmer.paintPulseDot(f, phase_dot_x, phase_dot_y, 3.25, sm.color, is_running and f.store.connected);
    const phase_text = try latestProgressPhrase(f, side_entries, if (is_running) .running else data.status, data.summary);
    try c.labelStyled(rect(phase_dot_x + 11, strip.y, @max(0, metrics_right - (phase_dot_x + 11)), strip_h - 2), phase_text, .{
        .px = 12,
        .weight = .medium,
        .color = if (is_running or data.status == .failed) p.text else p.text_muted,
        .ellipsis = true,
    });

    // 2px bottom progress accent rail (indeterminate crystal glide while running; settled hairline when done).
    const rail_r = rect(strip.x, strip.bottom() - 2, strip.w, 2);
    try c.box(rail_r, 0, b.ui.theme.withAlpha(p.border_subtle, 0.55));
    if (is_running and f.store.connected) {
        if (c.scheduler.reduce_motion or c.paused()) {
            try c.box(rail_r, 0, b.ui.theme.withAlpha(p.run_accent, 0.55));
        } else {
            c.animateSubtle();
            const cycle: f32 = @floatCast(@mod(b.live_shimmer.indicatorTime(f, c.workbench_time), 1.45) / 1.45);
            const seg_w = rail_r.w * 0.34;
            const travel = rail_r.w + seg_w;
            const seg_x = rail_r.x - seg_w + travel * cycle;
            const vis_x = @max(rail_r.x, seg_x);
            const vis_r = @min(rail_r.right(), seg_x + seg_w);
            if (vis_r > vis_x) {
                try c.box(rect(vis_x, rail_r.y, vis_r - vis_x, rail_r.h), 1, p.run_accent);
            }
        }
    } else if (data.status == .completed) {
        try c.box(rail_r, 0, b.ui.theme.withAlpha(p.ok_text, 0.50));
    } else if (data.status == .failed) {
        try c.box(rail_r, 0, b.ui.theme.withAlpha(p.fail_accent, 0.65));
    } else if (data.status == .waiting) {
        try c.box(rect(rail_r.x, rail_r.y, rail_r.w * 0.5, rail_r.h), 0, b.ui.theme.withAlpha(p.wait_accent, 0.55));
    }
    y = strip.bottom();

    // ── Bottom Composer / Footer Space ───────────────────────────────────────
    const has_composer = child_th != null;
    if (child_th) |th| try d.bindDraft(f.s.allocator, th.ID);
    const composer_h: f32 = if (has_composer) blk: {
        const inner_w = composerTextRect(panel.inset(.{ .left = 14, .right = 14 })).w - 16;
        const mh = b.w.measureEditorHeight(c, &d.followup_input, composer_editor, inner_w, 1, 4);
        break :blk @max(@as(f32, 44), mh + 24);
    } else 0;
    const footer_gap: f32 = if (has_composer) composer_h + 20 else 36;

    // ── Live Scrollable Transcript & Steps Body ──────────────────────────────
    const body = rect(panel.x, y, panel.w, @max(0, panel.bottom() - y - footer_gap));
    if (d.modal_last_key != synthetic_item.key) {
        d.modal_last_key = synthetic_item.key;
        d.modal_scroll_y = 0;
        d.modal_content_h = 0;
        if (c.smooth_scrolls.getPtr(b.id("subagent.modal.scroll"))) |sc| sc.reset(0);
        d.modal_following_bottom = true;
    }

    if (!body.isEmpty()) {
        const scroll_id = b.id("subagent.modal.scroll");
        const previous_wheel = c.layer.wheel;
        c.layer.wheel = scroll_id;
        defer c.layer.wheel = previous_wheel;
        try c.region(scroll_id, body, false, .default);
        const prev_max: f32 = @max(0, d.modal_content_h - body.h);
        const max_opt: ?f32 = if (d.modal_content_h > 0) prev_max else null;
        const sres = try c.smoothScroll(scroll_id, &d.modal_scroll_y, max_opt, .{});
        const painted_scroll = sres.snapped;
        if (sres.had_trackpad or sres.had_wheel or sres.active) {
            const target = c.smooth_scrolls.get(scroll_id).?.target_y;
            d.modal_following_bottom = target >= prev_max - 0.5 and d.modal_scroll_y >= prev_max - 0.5;
        }

        try c.scene.pushClip(c.pixels(body), 0);
        defer c.scene.popClip() catch unreachable;
        const old_clip = c.layer.clip;
        c.layer.clip = old_clip.intersect(body);
        defer c.layer.clip = old_clip;
        const first_item = c.scene.items.items.len;
        const first_clip = c.scene.clips.items.len;

        const pad_x: f32 = 20;
        const content_w = @max(40, body.w - pad_x * 2);
        const start_y = body.y + 14 - painted_scroll;
        const waiting_history = child_id.len > 0 and !b.same(d.child_thread_id, child_id) and (child_th != null or native_run.len > 0 or d.wantedChildThread().len > 0);
        const empty_hint = if (!f.store.connected and side_entries.len == 0)
            f.s.tr("Reconnect to load live subagent activity.", "重新连接后可加载子代理实时活动。")
        else if (d.child_unavailable and b.same(d.child_thread_id, child_id))
            f.s.tr("The local runtime conversation is unavailable.", "本地运行时子会话记录不可用。")
        else if (waiting_history and side_entries.len == 0)
            f.s.tr("Loading real-time subagent progress…", "正在加载子代理实时进度…")
        else if (side_entries.len == 0)
            f.s.tr("No detailed steps recorded yet.", "暂未记录详细执行步骤。")
        else
            "";
        const conv_h = try b.chat.paintSideConversation(f, b.w.childId(b.id("subagent.modal.conv"), synthetic_item.key), rect(body.x + pad_x, start_y, content_w, 0), .{
            .entries = side_entries,
            .empty_hint = empty_hint,
            .runtime = rt,
            .running = is_running,
            .started_at = data.started_at,
            .ended_at = data.ended_at,
            .step_count_hint = step_count,
            .child_run = child_run,
        });

        const total_h = conv_h + 24;
        d.modal_content_h = total_h;
        const max_scroll = @max(@as(f32, 0), total_h - body.h);
        if (d.modal_following_bottom and max_scroll > d.modal_scroll_y + 1) {
            d.modal_scroll_y = max_scroll;
            c.requestFrame();
        } else if (d.modal_scroll_y > max_scroll) {
            const dy = (painted_scroll - max_scroll) * c.scale;
            if (@abs(dy) > 0.01) c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy, 1, 1, 0, 0, 1);
            d.modal_scroll_y = max_scroll;
            c.requestFrame();
        }

        if (max_scroll - d.modal_scroll_y > 48) {
            const jb = rect(body.right() - 42, body.bottom() - 40, 28, 28);
            const jhit = try c.control(b.id("subagent.modal.bottom"), jb, true);
            try b.ui.glass.paintFloatingGlass(c, jb, 14, jhit.hovered);
            try c.icon(.chevron_down, b.live_shimmer.centered(jb, 14), if (jhit.hovered) p.text else p.text_muted);
            if (jhit.clicked) {
                d.modal_scroll_y = max_scroll;
                d.modal_following_bottom = true;
                c.requestFrame();
            }
        }
    }

    if (child_th) |th| {
        const comp_r = rect(panel.x + 14, panel.bottom() - composer_h - 10, @max(40, panel.w - 28), composer_h);
        try paintFollowupComposer(f, comp_r, th, child_run);
    } else {
        try c.divider(rect(panel.x + 14, panel.bottom() - 36, @max(0, panel.w - 28), 1));
        const note = if (closed)
            f.s.tr("Closed · Read-only history", "已关闭 · 只读记录")
        else if (is_running)
            f.s.tr("Live monitor · Main agent will close this subagent slot upon completion", "实时监控中 · 完成后将由主代理主动关闭此子代理以释放槽位")
        else
            f.s.tr("Read-only snapshot · Runtime slot released", "只读记录 · 运行槽位已释放");
        try c.label(rect(panel.x + 18, panel.bottom() - 34, @max(0, panel.w - 36), 30), note, 11.5, p.text_subtle, true);
    }
}

fn drawAgentTestChat(c: *b.C, area: b.R) !void {
    const f = b.Frame.get(c);
    f.snap = f.store.snapshot.?.value;
    f.run = null;
    try b.sidebar.prepare(f);
    try f.s.compose.bind(f);
    const anchor = try b.chat.prepare(f);
    try b.chat.paint(f, area, 8, false, anchor);
    if (f.s.subagent_drawer.open) try paintPanel(f, area);
}

test "the chat count, workspace and agent list agree on wrapped tools, shell commands and child reports" {
    const testing = std.testing;
    const a = testing.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    try store.select("project", "parent");
    store.connected = true;
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(a, 920, 660, true);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    const start =
        \\{"CutoffSeq":4,"Threads":[{"ID":"parent","ProjectID":"project","Runtime":"agy"}],"Runs":[{"ID":"run","ThreadID":"parent","State":"running"}],"Timeline":[
        \\{"ID":"q","RunID":"run","Seq":1,"Kind":"input","Text":"Review"},
        \\{"ID":"t1","RunID":"run","Seq":2,"Kind":"tool","Title":"call_mcp_tool","Text":"{\"Arguments\":{},\"ServerName\":\"kephal\",\"ToolName\":\"list_agents\"}","Status":"completed"},
        \\{"ID":"t2","RunID":"run","Seq":3,"Kind":"tool","Title":"Shell · /bin/zsh -lc 'cat subagent_card.zig'","OutputHead":"fn parseSubagent() {}","Status":"completed"},
        \\{"ID":"t3","RunID":"run","Seq":4,"Kind":"tool","Title":"Shell · rg 'delegate_task|spawn_agent|send_message'","Text":"{\"name\":\"delegate_task\"}","Status":"completed"}]}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, start), "parent");
    var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    tester.setView(drawAgentTestChat, &f);
    try tester.frame();
    try testing.expectEqual(0, work.timeline.live_agents.total);
    try testing.expectEqual(0, countForThread(&f));
    try testing.expectEqual(0, (try collectItems(&f, tester.ctx.temp())).len);
    try testing.expectEqual(t.ToolCategory.mcp, (try t.classifyIn(tester.ctx.temp(), store.timeline[1])).category);
    const delta =
        \\{"CutoffSeq":5,"Threads":[{"ID":"parent","ProjectID":"project","Runtime":"agy"}],"Runs":[{"ID":"run","ThreadID":"parent","State":"running"}],"Tasks":[
        \\{"ID":"also-a-task","SourceThreadID":"parent","WorkerThreadID":"child","State":"running"},{"ID":"self","SourceThreadID":"parent","WorkerThreadID":"parent","State":"running"}],"TimelineDelta":true,"Timeline":[
        \\{"ID":"t4","RunID":"run","Seq":5,"Kind":"tool","Title":"call_mcp_tool","Text":"{\"Arguments\":{\"title\":\"Review\",\"prompt\":\"Inspect the UI\",\"agent\":\"codex\"},\"ServerName\":\"kephal\",\"ToolName\":\"delegate_task\"}","OutputHead":"{\"Subagents\":[{\"ThreadID\":\"child\",\"Agent\":\"codex\",\"State\":\"running\"}]}","Status":"completed"}]}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, delta), "parent");
    try tester.frame();
    try testing.expectEqual(1, work.timeline.live_agents.total);
    try testing.expectEqual(1, countForThread(&f));
    const items = try collectItems(&f, tester.ctx.temp());
    try testing.expectEqual(1, items.len);
    try testing.expectEqualStrings("child", items[0].data.thread_id);
    try testing.expectEqualStrings("Inspect the UI", items[0].data.prompt);
    try testing.expectEqual(Status.running, items[0].data.status);
    try testing.expect(work.subagent_drawer.stats(&store).running);
    const report =
        \\{"CutoffSeq":6,"Threads":[{"ID":"parent","ProjectID":"project","Runtime":"agy"}],"Runs":[{"ID":"run","ThreadID":"parent","State":"running"}],"TimelineDelta":true,"Timeline":[
        \\{"ID":"t5","RunID":"run","Seq":6,"Kind":"tool","Title":"call_mcp_tool","Text":"{\"arguments\":{\"ids\":[]},\"tool_name\":\"subagent_wait\"}","OutputHead":"{\"Subagents\":[{\"ThreadID\":\"child\",\"AgentNickname\":\"Kite\",\"State\":\"completed\",\"Output\":\"Reviewed\"}]}","Status":"completed"}]}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, report), "parent");
    try tester.frame();
    try testing.expectEqual(1, work.timeline.live_agents.total);
    try testing.expectEqual(0, work.timeline.live_agents.running);
    const completed = try collectItems(&f, tester.ctx.temp());
    try testing.expectEqual(1, completed.len);
    try testing.expectEqual(Status.completed, completed[0].data.status);
    try testing.expectEqualStrings("Reviewed", completed[0].data.summary);
    try testing.expectEqualStrings("Kite", completed[0].label);
    try testing.expect(!work.subagent_drawer.stats(&store).running);
}

test "MCP text results link a background delegation to its child and later reports" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = [_]b.p.Entry{
        .{ .Kind = "tool", .Title = "kephal / delegate_task", .RunID = "parent-run", .Status = "completed", .Text =
        \\{"title":"Inspect sidebar","agent":"codex","prompt":"Check the tree","background":true}
        \\{"content":[{"type":"text","text":"{\"Subagents\":[{\"ID\":\"agent\",\"ThreadID\":\"child\",\"RunID\":\"child-run\",\"State\":\"running\",\"Output\":\"\"}],\"Done\":false}"}],"structuredContent":null}
        },
        .{ .Kind = "tool", .Title = "kephal / subagent_status", .RunID = "parent-run", .OutputHead =
        \\{"structuredContent":{},"content":[{"type":"text","text":"{\"Subagents\":[{\"ThreadID\":\"other\",\"Output\":\"Unrelated\"},{\"ThreadID\":\"child\",\"State\":\"completed\",\"Output\":\"Checked\"}]}"}]}
        },
    };
    var data = try parseAgent(a, entries[0], true, false);
    try testing.expectEqualStrings("child", data.thread_id);
    try testing.expectEqualStrings("child-run", data.run_id);
    try testing.expectEqual(Status.running, data.status);
    try testing.expectEqualStrings("", data.summary);
    const wrapped = try parseAgent(a, .{ .Kind = "tool", .Title = "delegate_task", .Text =
        \\{"arguments":{"prompt":"Inspect"},"result":{"structuredContent":null,"content":[{"text":"{\"Subagents\":[{\"ThreadID\":\"child\",\"State\":\"running\",\"Output\":\"\"}]}"}]}}
    }, true, false);
    try testing.expectEqualStrings("child", wrapped.thread_id);
    try testing.expectEqualStrings("", wrapped.summary);
    var reports = Reports{};
    try reports.update(a, a, &entries, 0);
    try reports.resolve(a, &entries, "parent-run", true, &data);
    try testing.expectEqual(Status.completed, data.status);
    try testing.expectEqualStrings("Checked", data.summary);
}

test "only acknowledged closures hide a child and a follow-up can reopen it across parent runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const events = [_]b.p.Entry{
        .{ .Kind = "tool", .Title = "kephal / subagent_close", .Status = "completed", .RunID = "later", .Text =
        \\{"ids":["a","b"]}
        \\{"structuredContent":null,"content":[{"text":"{\"ok\":true,\"Closed\":[\"a\"]}"}]}
        },
        .{ .Kind = "tool", .Title = "subagent_close", .Status = "failed", .OutputHead = "{\"Closed\":[\"b\"]}" },
        .{ .Kind = "tool", .Title = "subagent_close", .Status = "completed", .Text = "{\"id\":\"b\"}", .OutputHead = "{\"ok\":true,\"Closed\":[]}" },
        .{ .Kind = "tool", .Title = "subagent_followup", .OutputHead = "{\"ID\":\"a\",\"ThreadID\":\"one\",\"Closed\":false,\"State\":\"running\"}" },
        .{ .Kind = "tool", .Title = "subagent_wait", .OutputHead = "{\"Subagents\":[{\"ThreadID\":\"one\",\"Closed\":true,\"State\":\"completed\"}]}" },
    };
    var reports = Reports{};
    var data = try parseAgent(a, .{ .Kind = "tool", .Title = "delegate_task", .OutputHead = "{\"Subagents\":[{\"ID\":\"a\",\"ThreadID\":\"one\"}]}" }, false, false);
    var other = try parseAgent(a, .{ .Kind = "tool", .Title = "delegate_task", .OutputHead = "{\"Subagents\":[{\"ID\":\"b\",\"ThreadID\":\"two\"}]}" }, false, false);
    try reports.update(a, a, events[0..3], 0);
    try reports.resolve(a, &events, "first", false, &data);
    try reports.resolve(a, &events, "first", false, &other);
    try std.testing.expect(data.closed and !other.closed);
    try reports.update(a, a, events[0..4], 3);
    try reports.resolve(a, &events, "first", false, &data);
    try std.testing.expect(!data.closed);
    try reports.update(a, a, &events, 4);
    try reports.resolve(a, &events, "first", false, &data);
    try std.testing.expect(data.closed);
}

test "native child close actions require a successful result and an exact recipient" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = [_]b.p.Entry{
        .{ .Kind = "tool", .Title = "collab:closeAgent", .Text = "{\"receiverThreadIds\":[\"c1\"]}", .Status = "completed" },
        .{ .Kind = "tool", .Title = "close_agent", .Text = "{\"id\":\"c2\"}", .Status = "completed" },
        .{ .Kind = "tool", .Title = "manage_subagents", .Text = "{\"Action\":\"kill\",\"ConversationIds\":[\"c3\"]}", .Status = "completed" },
        .{ .Kind = "tool", .Title = "close_agent", .Text = "{\"id\":\"c4\"}", .Status = "running" },
        .{ .Kind = "tool", .Title = "close_agent", .Text = "{\"id\":\"c4\"}", .Status = "failed" },
    };
    var reports = Reports{};
    try reports.update(a, a, &entries, 0);
    for ([_][]const u8{ "c1", "c2", "c3", "c4" }, 0..) |id, i| {
        var data = try parseAgent(a, .{ .Kind = "tool", .Title = "spawn_agent" }, false, false);
        data.thread_id = id;
        try reports.resolve(a, &entries, "first", false, &data);
        try std.testing.expectEqual(i < 3, data.closed);
    }
}

test "a persisted child finishes without a wait report and opens its conversation" {
    const testing = std.testing;
    const a = testing.allocator;
    var store = try b.Store.init(a, "child-run");
    defer store.deinit();
    try store.select("p", "parent");
    store.connected = true;
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(a, 920, 660, true);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    tester.setView(drawAgentTestChat, &f);
    const header =
        \\{"Threads":[{"ID":"parent","ProjectID":"p"},{"ID":"child","ParentThreadID":"parent","ProjectID":"p","Role":"subagent-readonly","Title":"Inspect"}],
        \\"Runs":[{"ID":"r","ThreadID":"parent","State":"running"},
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, header ++
        \\{"ID":"cr","ThreadID":"child","State":"running"}],"CutoffSeq":2,"Timeline":[
        \\{"ID":"q","RunID":"r","Seq":1,"Kind":"input","Text":"Check"},
        \\{"ID":"d","RunID":"r","Seq":2,"Kind":"tool","Title":"kephal / delegate_task","Status":"completed","Text":"{\"agent\":\"codex\",\"prompt\":\"Inspect\"}","OutputHead":"{\"Subagents\":[{\"ID\":\"a\",\"ThreadID\":\"child\",\"RunID\":\"cr\",\"State\":\"running\"}]}"}]}
    ), "parent");
    try tester.frame();
    try testing.expectEqual(1, work.timeline.live_agents.running);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, header ++
        \\{"ID":"other","ThreadID":"child","State":"failed"},
        \\{"ID":"cr","ThreadID":"child","State":"completed","StartedAt":"2026-12-26T06:21:00Z","FinishedAt":"2026-12-26T06:21:25Z"}],
        \\"CutoffSeq":3,"TimelineDelta":true,"Timeline":[]}
    ), "parent");
    try tester.frame();
    try testing.expectEqual(0, work.timeline.live_agents.running);
    try testing.expect(!work.subagent_drawer.stats(&store).running);
    const items = try collectItems(&f, tester.ctx.temp());
    try testing.expectEqual(1, items.len);
    try testing.expectEqual(Status.completed, items[0].data.status);
    try testing.expectEqualStrings("2026-12-26T06:21:25Z", items[0].data.ended_at);
    openModalForKey(&f, items[0].key);
    try testing.expectEqualStrings("child", work.subagent_drawer.wantedChildThread());
    work.subagent_drawer.child_thread_id = "child";
    work.subagent_drawer.child_entries = &.{.{ .Kind = "assistant", .Text = "Checked" }};
    try testing.expectEqualStrings("Checked", (try resolveSideEntries(&f, tester.ctx.temp(), items[0]))[0].Text);
    const key = items[0].key;
    work.subagent_drawer.closeModal();
    work.subagent_drawer.selected_key = key;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, header ++
        \\{"ID":"cr","ThreadID":"child","State":"completed"}],"CutoffSeq":4,"TimelineDelta":true,"Timeline":[
        \\{"ID":"x","RunID":"r","Seq":4,"Kind":"tool","Title":"kephal / subagent_close","Status":"completed","OutputHead":"{\"ok\":true,\"Closed\":[\"a\"]}"}]}
    ), "parent");
    try tester.frame();
    try testing.expectEqual(0, work.timeline.live_agents.total);
    try testing.expectEqual(0, work.subagent_drawer.stats(&store).count);
    const visible = try collectItems(&f, tester.ctx.temp());
    try testing.expectEqual(0, visible.len);
    try testing.expect(selectedIndex(visible, &work.subagent_drawer) == null);
    try testing.expectEqual(0, work.subagent_drawer.selected_key);
    try testing.expect(work.side.subagent_tree.findNode(key, "child") == null);
    openModalForKey(&f, key);
    try testing.expect(work.subagent_drawer.modal_history);
    try testing.expectEqualStrings("child", work.subagent_drawer.wantedChildThread());
    const history = try collectItemsIncluding(&f, tester.ctx.temp(), key);
    try testing.expectEqual(1, history.len);
    try testing.expectEqualStrings("Checked", (try resolveSideEntries(&f, tester.ctx.temp(), history[0]))[0].Text);
}

test "Codex child state follows native activity by run and agent thread, not the outer tool status" {
    const testing = std.testing;
    const a = testing.allocator;
    var store = try b.Store.init(a, "activity");
    defer store.deinit();
    try store.select("p", "parent");
    store.connected = true;
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(a, 920, 660, true);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    tester.setView(drawAgentTestChat, &f);
    const header =
        \\{"Threads":[{"ID":"parent","ProjectID":"p","Runtime":"codex"}],"Runs":[{"ID":"r","ThreadID":"parent","State":"running"}],
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, header ++
        \\"CutoffSeq":5,"Timeline":[
        \\{"ID":"old","RunID":"old","Seq":1,"Kind":"tool","Title":"subAgentActivity","Text":"{\"kind\":\"completed\",\"agentThreadId\":\"ui\"}"},
        \\{"ID":"q","RunID":"r","Seq":2,"Kind":"input","Text":"Check both"},
        \\{"ID":"a","RunID":"r","Seq":3,"Kind":"tool","Title":"subAgentActivity","Status":"completed","EndedAt":"2026-12-17T00:00:01Z","Text":"{\"type\":\"subAgentActivity\",\"kind\":\"started\",\"agentThreadId\":\"ui\",\"agentPath\":\"/root/ui\",\"model\":\"gpt-6.3-astra\",\"reasoningEffort\":\"xhigh\"}"},
        \\{"ID":"b","RunID":"r","Seq":4,"Kind":"tool","Title":"subAgentActivity","Status":"completed","EndedAt":"2026-12-17T00:00:02Z","Text":"{\"kind\":\"started\",\"agentThreadId\":\"queue\",\"agentPath\":\"/root/queue\"}"},
        \\{"ID":"c","RunID":"r","Seq":5,"Kind":"tool","Title":"subAgentActivity","Status":"completed","Text":"{\"kind\":\"interacted\",\"agentThreadId\":\"ui\"}"}]}
    ), "parent");
    try tester.frame();
    try testing.expectEqual(2, countForThread(&f));
    try testing.expectEqual(2, work.timeline.live_agents.running);
    try testing.expect(hasRunningChild(&f, f.run.?, store.timeline));
    try testing.expect(b.chat.hiddenEntry(store.timeline[4]));
    const running = try collectItems(&f, tester.ctx.temp());
    try testing.expectEqual(2, running.len);
    try testing.expectEqualStrings("ui", running[0].label);
    try testing.expectEqualStrings("ui", running[0].data.thread_id);
    try testing.expectEqualStrings("gpt-6.3-astra", running[0].data.model);
    try testing.expectEqualStrings("", running[0].data.ended_at);
    const queue_key = running[1].key;
    work.subagent_drawer.setOpen(true);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, header ++
        \\"CutoffSeq":6,"TimelineDelta":true,"Timeline":[
        \\{"ID":"d","RunID":"r","Seq":6,"Kind":"tool","Title":"subAgentActivity","Status":"completed","EndedAt":"2026-12-17T00:01:00Z","Text":"{\"kind\":\"completed\",\"agentThreadId\":\"ui\"}"}]}
    ), "parent");
    try tester.frame();
    try testing.expectEqual(1, work.timeline.live_agents.running);
    try testing.expect(work.subagent_drawer.stats(&store).running);
    const queue_row = for (tester.ctx.layout.hitRegions()) |hit| {
        if (hit.id == rowId(queue_key)) break hit.rect.intersect(hit.clip);
    } else return error.MissingQueueRow;
    try tester.click(queue_row.x + queue_row.w / 2, queue_row.y + queue_row.h / 2);
    try tester.frame();
    try testing.expectEqual(queue_key, work.subagent_drawer.selected_key);
    try testing.expectEqualStrings("queue", work.subagent_drawer.wantedChildThread());
    try testing.expectEqualStrings("r", work.subagent_drawer.wantedNativeRun());
    try testing.expect(work.subagent_drawer.native_running);
    try testing.expect(childThread(&f, "queue") == null);
    work.subagent_drawer.child_thread_id = "queue";
    work.subagent_drawer.child_entries = &.{.{ .Kind = "assistant", .Text = "Child reply" }};
    const selected = try collectItems(&f, tester.ctx.temp());
    try testing.expectEqual(0, (try resolveSideEntries(&f, tester.ctx.temp(), selected[0])).len);
    try testing.expectEqualStrings("Child reply", (try resolveSideEntries(&f, tester.ctx.temp(), selected[1]))[0].Text);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, header ++
        \\"CutoffSeq":7,"TimelineDelta":true,"Timeline":[
        \\{"ID":"e","RunID":"r","Seq":7,"Kind":"tool","Title":"subAgentActivity","Status":"completed","Text":"{\"kind\":\"interrupted\",\"agentThreadId\":\"queue\"}"}]}
    ), "parent");
    try tester.frame();
    const done = try collectItems(&f, tester.ctx.temp());
    try testing.expectEqual(2, done.len);
    try testing.expectEqual(Status.completed, done[0].data.status);
    try testing.expectEqualStrings("2026-12-17T00:01:00Z", done[0].data.ended_at);
    try testing.expectEqual(Status.interrupted, done[1].data.status);
    try testing.expect(!work.subagent_drawer.native_running);
    try testing.expectEqual(queue_key, work.subagent_drawer.selected_key);
    try testing.expectEqual(0, work.timeline.live_agents.running);
    try testing.expect(!work.subagent_drawer.stats(&store).running);
    try testing.expect(!hasRunningChild(&f, f.run.?, store.timeline));
    try testing.expect(b.chat.hiddenEntry(store.timeline[6]));

    // The new turn starts with a pending close. Only the successful tail edit
    // removes both agents, including the count on the previous collapsed turn.
    const next =
        \\{"Threads":[{"ID":"parent","ProjectID":"p","Runtime":"codex"}],"Runs":[{"ID":"next","ThreadID":"parent","State":"running"}],"TimelineDelta":true,
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, next ++
        \\"CutoffSeq":9,"Timeline":[{"ID":"q2","RunID":"next","Seq":8,"Kind":"input","Text":"Close both"},
        \\{"ID":"x","RunID":"next","Seq":9,"Kind":"tool","Title":"collab:closeAgent","Status":"running","Text":"{\"receiverThreadIds\":[\"ui\",\"queue\"]}"}]}
    ), "parent");
    try tester.frame();
    try testing.expectEqual(2, countForThread(&f));
    try testing.expect(for (work.timeline.segments.items) |seg| {
        if (seg.subagents.total == 2) break true;
    } else false);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, next ++
        \\"CutoffSeq":10,"Timeline":[{"ID":"x","RunID":"next","Seq":10,"Kind":"tool","Title":"collab:closeAgent","Status":"completed","Text":"{\"receiverThreadIds\":[\"ui\",\"queue\"]}"}]}
    ), "parent");
    try tester.frame();
    try testing.expectEqual(0, countForThread(&f));
    try testing.expectEqual(0, work.subagent_drawer.selected_key);
    try testing.expectEqualStrings("", work.subagent_drawer.wantedChildThread());
    for (work.timeline.segments.items) |seg| try testing.expectEqual(0, seg.subagents.total);
}

test "agent names come from the right receiver, wrapped arguments, native result and late reports" {
    const expect = std.testing.expectEqualStrings;
    var work = try b.WorkbenchState.init(std.testing.allocator);
    defer work.deinit();
    work.language = .zh_CN;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { title: []const u8, args: []const u8, result: []const u8 = "", want: []const u8 }{
        .{ .title = "collab:spawnAgent", .args =
        \\{"receiverAgents":[{"agentNickname":"Ada","threadId":"peer"}],"name":"spawn_agent","prompt":"Review changes"}
        , .want = "Ada" },
        .{ .title = "call_mcp_tool", .args =
        \\{"name":"delegate_task","Arguments":{"agent_name":"青岚","title":"Check changes"}}
        , .want = "青岚" },
        .{ .title = "spawn_agent", .args = "{\"task_name\":\"review\"}", .result =
        \\{"agent_id":"123","nickname":"Lucy"}
        , .want = "Lucy" },
        .{ .title = "Agent", .args = "{\"name\":\"layout-reviewer\",\"description\":\"Window size\"}", .want = "layout-reviewer" },
        .{ .title = "Agent", .args = "{\"agentPath\":\"/root/style-reviewer\"}", .want = "style-reviewer" },
    };
    for (cases) |case| {
        const data = try parseAgent(a, .{ .Kind = "tool", .Title = case.title, .Text = case.args, .OutputHead = case.result }, true, false);
        try expect(case.want, (try identity(a, data, &work)).title);
    }
    var child = try parseAgent(a, .{ .Kind = "subagent", .Text =
        \\{"model":"gpt-6.3-astra","effort":"persistent","nickname":"Ada"}
    }, true, false);
    try expect("gpt-6.3-astra · 持续", (try identity(a, child, &work)).model);
    child.effort = "";
    try expect("gpt-6.3-astra", (try identity(a, child, &work)).model);
    var info = try parseAgent(a, .{ .Kind = "tool", .Title = "collab:spawnAgent", .Text =
        \\{"receiverThreadIds":["mine"],"prompt":"Follow the job"}
    }, true, false);
    const entries = [_]b.p.Entry{.{ .Kind = "tool", .Title = "collab:wait", .RunID = "run", .Text =
        \\{"receiverAgents":[{"threadId":"other","agentNickname":"Lin"},{"threadId":"mine","agentNickname":"Noor"}],"agentsStates":{"other":{"status":"completed"},"mine":{"status":"completed","message":"Done"}}}
    }};
    var reports = Reports{};
    try reports.update(a, a, &entries, 0);
    try reports.resolve(a, &entries, "run", true, &info);
    try expect("Noor", info.name);
    try expect("Done", info.summary);
}

test "drafts belong to the child thread and removing a selection never opens another child" {
    const a = std.testing.allocator;
    var d = try DrawerState.init(a);
    defer d.deinit(a);
    d.setOpen(true);
    d.selected_key = 11;
    d.setWantedChildThread("first");
    try d.bindDraft(a, "first");
    try d.followup_input.setText("请补上回归测试");
    try std.testing.expectEqual(null, selectedIndex(&.{}, &d));
    try std.testing.expectEqualStrings("", d.wantedChildThread());
    try d.bindDraft(a, "second");
    try std.testing.expectEqualStrings("", d.followup_input.text());
    try d.followup_input.setText("Check the build");
    try d.bindDraft(a, "first");
    try std.testing.expectEqualStrings("请补上回归测试", d.followup_input.text());
    try d.followup_input.setText("");
    try d.bindDraft(a, "second");
    try std.testing.expectEqualStrings("Check the build", d.followup_input.text());
    try d.bindDraft(a, "first");
    try std.testing.expectEqualStrings("", d.followup_input.text());
    d.resetForThreadSwitch();
    try d.bindDraft(a, "second");
    try std.testing.expectEqualStrings("", d.followup_input.text());
}

test "vertical directory keeps duplicate names distinct and navigates offscreen rows at narrow and wide widths" {
    const testing = std.testing;
    const View = struct {
        fn draw(c: *b.C, area: b.R) !void {
            const f = b.Frame.get(c);
            try paintPanel(f, area);
        }
        fn hit(c: *b.C, id: u64) !b.R {
            for (c.layout.hitRegions()) |region| {
                if (region.id == id) return region.rect.intersect(region.clip);
            }
            return error.MissingRegion;
        }
    };
    const a = testing.allocator;
    var store = try b.Store.init(a, "directory");
    defer store.deinit();
    try store.select("p", "parent");
    var rows: [12]b.p.Entry = undefined;
    for (&rows, 0..) |*row, i| row.* = .{
        .Seq = @intCast(i + 1),
        .Kind = "tool",
        .Title = "Agent",
        .RunID = "run",
        .Text = "{\"name\":\"Mira\",\"prompt\":\"Test narrow windows\",\"model\":\"gpt-5.4\"}",
        .Status = if (i == 4) "running" else "completed",
    };
    store.timeline = &rows;
    for ([_]u32{ 206, 340, 460, 1040 }) |width| {
        var work = try b.WorkbenchState.init(a);
        defer work.deinit();
        work.subagent_drawer.setOpen(true);
        const tester = try b.ui.tester.Tester.init(a, width, 380, true);
        defer tester.deinit();
        const c = tester.ctx;
        c.scheduler.reduce_motion = true;
        var frame = b.Frame{ .c = c, .s = &work, .store = &store, .snap = .{}, .run = .{ .ID = "run", .ThreadID = "parent", .State = "running" } };
        tester.setView(View.draw, &frame);
        try tester.frame();
        const items = try collectItems(&frame, c.temp());
        try testing.expectEqualStrings("Mira", items[4].label);
        try testing.expectEqualStrings(" · 5", items[4].suffix);
        try testing.expectEqualStrings(" · 12", items[11].suffix);
        const first = rowId(items[4].key);
        const second = rowId(items[11].key);
        const last_key = items[0].key;
        const last = rowId(last_key);
        const top = try View.hit(c, first);
        const next = try View.hit(c, second);
        try testing.expect(top.x == next.x and top.bottom() <= next.y);
        try testing.expect(top.x >= 0 and top.right() <= b.num(width) and top.w <= 780);
        try testing.expectError(error.MissingRegion, View.hit(c, last));
        const d = &work.subagent_drawer;
        try tester.wheel(top.x + 30, top.y + 18, 100);
        try tester.frame();
        try testing.expect(d.list_scroll_y > 0);
        try tester.trackpad(top.x + 30, top.y + 18, -200);
        try tester.frame();
        try testing.expectEqual(0, d.list_scroll_y);
        c.layout.focused = first;
        try tester.keyDown(.down, .{});
        try tester.frame();
        try testing.expectEqual(@as(?u64, second), c.layout.focused);
        try tester.keyDown(.end, .{});
        try tester.frame();
        try testing.expectEqual(@as(?u64, last), c.layout.focused);
        try testing.expect((try View.hit(c, last)).h > 70);
        const offset = d.list_scroll_y;
        try testing.expect(offset > 500);
        try tester.keyDown(.enter, .{});
        try tester.frame();
        try tester.frame();
        try testing.expectEqual(last_key, d.selected_key);
        try testing.expectEqual(@as(?u64, b.id("subagent.side.back")), c.layout.focused);
        try tester.keyDown(.enter, .{});
        try tester.frame();
        try tester.frame();
        try testing.expectEqual(0, d.selected_key);
        try testing.expectEqual(offset, d.list_scroll_y);
        try testing.expectEqual(@as(?u64, last), c.layout.focused);
        const grip = try View.hit(c, b.id("subagent.list.thumb"));
        try tester.click(grip.x + grip.w / 2, grip.y + 1);
        try tester.frame();
        try tester.frame();
        try testing.expectEqual(0, d.list_scroll_y);
    }
}

test "subagent side chat reserves conversation space and adapts width smoothly" {
    const narrow = rect(20, 40, 780, 760);
    const slide = drawerLayout(narrow, 800, 432, 0.5);
    try std.testing.expect(slide.bottom);
    try std.testing.expectEqual(narrow.w, slide.panel.w);
    try std.testing.expectEqual(slide.panel.y, slide.conversation.bottom());

    const wide = rect(0, 0, 1200, 720);
    const dock = drawerLayout(wide, 720, 432, 1.0);
    try std.testing.expect(!dock.bottom);
    try std.testing.expectEqual(@as(f32, 432), dock.panel.w);
    try std.testing.expectEqual(@as(f32, 1200 - 442), dock.conversation.w);

    // Clamps panel width so main conversation always retains >= 440px.
    const mid = rect(0, 0, 820, 720);
    const clamped = drawerLayout(mid, 720, 500, 1.0);
    try std.testing.expect(!clamped.bottom);
    try std.testing.expectEqual(@as(f32, 370), clamped.panel.w);
    try std.testing.expectEqual(@as(f32, 440), clamped.conversation.w);
}

test "subagent runtime detection and inline-to-chat entry normalization preserve thinking, tools, and reply" {
    const testing = std.testing;
    try testing.expectEqualStrings("opencode", runtimeFrom(.{ .Title = "opencode" }, ""));
    try testing.expectEqualStrings("claude", runtimeFrom(.{ .Title = "Agent" }, "claude-sonnet-4-6"));
    try testing.expectEqualStrings("codex", runtimeFrom(.{ .Title = "collab:spawn_agent" }, ""));

    var store = try b.Store.init(testing.allocator, "side-chat-test");
    defer store.deinit();
    var work = try b.WorkbenchState.init(testing.allocator);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(testing.allocator, 1200, 720, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;

    const raw_json =
        \\{"role":"Codebase Researcher","model":"claude-sonnet-4-6","prompt":"Inspect auth flow",
        \\"_steps":[
        \\  {"kind":"reasoning","text":"Checking login handlers first"},
        \\  {"kind":"tool","name":"Read","arguments":{"file_path":"src/auth.zig"},"status":"completed","output":"fn login() {}"}
        \\],"summary":"Auth flow verified."}
    ;
    const entries = [_]b.p.Entry{
        .{ .Seq = 1, .ID = "sub-1", .RunID = "r1", .Kind = "tool", .Title = "Agent", .Text = raw_json, .Status = "completed" },
    };
    store.timeline = &entries;
    var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{}, .thread = .{ .ID = "t1", .Runtime = "claude" } };

    const items = try collectItems(&f, tester.ctx.temp());
    try testing.expectEqual(@as(usize, 1), items.len);
    const normalized = try resolveSideEntries(&f, tester.ctx.temp(), items[0]);
    try testing.expectEqual(@as(usize, 4), normalized.len);
    try testing.expectEqualStrings("user", normalized[0].Kind);
    try testing.expectEqualStrings("Inspect auth flow", normalized[0].Text);
    try testing.expectEqualStrings("reasoning", normalized[1].Kind);
    try testing.expectEqualStrings("tool", normalized[2].Kind);
    try testing.expectEqualStrings("assistant", normalized[3].Kind);
    try testing.expectEqualStrings("Auth flow verified.", normalized[3].Text);
}

test "agent list opens first, selects a child, sends a follow-up and returns to the list" {
    const testing = std.testing;
    const View = struct {
        fn draw(c: *b.C, area: b.R) !void {
            const f = b.Frame.get(c);
            f.s.stage_rect = area;
            try paintDrawer(f, area);
        }
        fn region(tester: *b.ui.tester.Tester, key: u64) !b.R {
            for (tester.ctx.layout.hitRegions()) |hit| {
                if (hit.id == key) return hit.rect.intersect(hit.clip);
            }
            return error.MissingRegion;
        }
    };

    var store = try b.Store.init(testing.allocator, "side-chat-e2e");
    defer store.deinit();
    try store.select("proj1", "parent-th");

    var work = try b.WorkbenchState.init(testing.allocator);
    defer work.deinit();
    work.language = .en;
    work.auto_fold = false;

    const tester = try b.ui.tester.Tester.init(testing.allocator, 1200, 720, true);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;

    const inline_json =
        \\{"role":"Explore Agent","model":"claude-sonnet-4-6","prompt":"Check router",
        \\"_steps":[{"kind":"reasoning","text":"Scanning routes"},{"kind":"tool","name":"Read","arguments":{"file_path":"router.zig"},"status":"completed","output":"pub fn route() {}"}],
        \\"summary":"Router looks clean."}
    ;
    const child_json =
        \\{"role":"Backend Fixer","model":"gpt-5.4","threadId":"child-th-1","prompt":"Fix auth bug","summary":"Initial patch applied."}
    ;
    const parent_entries = [_]b.p.Entry{
        .{ .Seq = 1, .ID = "e-inline", .RunID = "r1", .Kind = "tool", .Title = "Agent", .Text = inline_json, .Status = "completed" },
        .{ .Seq = 2, .ID = "e-child", .RunID = "r1", .Kind = "tool", .Title = "delegate_task", .Text = child_json, .Status = "completed" },
    };
    const threads = [_]b.p.Thread{
        .{ .ID = "parent-th", .ProjectID = "proj1", .Runtime = "claude", .Title = "Main" },
        .{ .ID = "child-th-1", .ProjectID = "proj1", .Runtime = "codex", .Title = "Backend Fixer" },
    };
    const child_timeline = [_]b.p.Entry{
        .{ .Seq = 1, .ID = "ce-1", .RunID = "cr1", .Kind = "input", .Text = "Fix auth bug" },
        .{ .Seq = 2, .ID = "ce-2", .RunID = "cr1", .Kind = "reasoning", .Text = "Inspecting token validator" },
        .{ .Seq = 3, .ID = "ce-3", .RunID = "cr1", .Kind = "tool", .Title = "Read", .Text = "{\"file_path\":\"auth.zig\"}", .OutputHead = "fn verify() bool", .Status = "completed" },
        .{ .Seq = 4, .ID = "ce-4", .RunID = "cr1", .Kind = "assistant", .Text = "Fixed the token expiry check.", .Status = "completed" },
    };

    store.timeline = &parent_entries;
    work.subagent_drawer.open = true;
    work.subagent_drawer.child_thread_id = "child-th-1";
    work.subagent_drawer.child_entries = &child_timeline;

    const snap = b.p.Snapshot{ .Threads = &threads };
    var frame = b.Frame{
        .c = tester.ctx,
        .s = &work,
        .store = &store,
        .snap = snap,
        .thread = threads[0],
    };
    tester.setView(View.draw, &frame);

    try tester.frame();
    const inline_key = b.w.childId(b.id("subagent.drawer.item"), b.chat.entryKey("parent-th", parent_entries[0]));
    const child_key = b.w.childId(b.id("subagent.drawer.item"), b.chat.entryKey("parent-th", parent_entries[1]));
    const first = try View.region(tester, b.w.childId(b.id("subagent.list.row"), child_key));
    const second = try View.region(tester, b.w.childId(b.id("subagent.list.row"), inline_key));
    try testing.expect(first.bottom() <= second.y);
    try testing.expectEqual(0, work.subagent_drawer.selected_key);
    try testing.expectEqualStrings("", work.subagent_drawer.wantedChildThread());
    try testing.expectError(error.MissingRegion, View.region(tester, b.id("subagent.side.input")));
    try tester.click(first.x + first.w / 2, first.y + first.h / 2);
    try tester.frame();
    try tester.frame();
    try testing.expectEqualStrings("child-th-1", work.subagent_drawer.wantedChildThread());
    _ = try View.region(tester, b.id("subagent.side.open_main"));
    _ = try View.region(tester, b.id("subagent.side.input"));
    const send_r = try View.region(tester, b.id("subagent.side.send"));

    // Type a follow-up and click send -> emits send_subagent_followup and clears input.
    try work.subagent_drawer.followup_input.setText("Please add a unit test too.");
    tester.ctx.requestFrame();
    try tester.frame();
    try tester.click(send_r.x + send_r.w / 2, send_r.y + send_r.h / 2);
    try tester.frame();
    try testing.expectEqualStrings("", work.subagent_drawer.followup_input.text());
    var sent_followup = false;
    for (frame.actions.items) |act| {
        if (act == .send_subagent_followup) {
            try testing.expectEqualStrings("child-th-1", act.send_subagent_followup.thread_id);
            try testing.expectEqualStrings("Please add a unit test too.", act.send_subagent_followup.text);
            sent_followup = true;
        }
    }
    try testing.expect(sent_followup);

    const back = try View.region(tester, b.id("subagent.side.back"));
    try tester.click(back.x + back.w / 2, back.y + back.h / 2);
    try tester.frame();
    try tester.frame();
    try testing.expectEqual(0, work.subagent_drawer.selected_key);
    try testing.expectEqualStrings("", work.subagent_drawer.wantedChildThread());
    const row = try View.region(tester, b.w.childId(b.id("subagent.list.row"), inline_key));
    try tester.click(row.x + row.w / 2, row.y + row.h / 2);
    try tester.frame();
    try tester.frame();
    try testing.expectEqual(inline_key, work.subagent_drawer.selected_key);
    try testing.expectEqualStrings("", work.subagent_drawer.wantedChildThread());
    try testing.expectError(error.MissingRegion, View.region(tester, b.id("subagent.side.input")));
    work.subagent_drawer.setOpen(false);
    work.subagent_drawer.setOpen(true);
    store.timeline = parent_entries[0..1];
    try tester.frame();
    _ = try View.region(tester, b.w.childId(b.id("subagent.list.row"), inline_key));
    try testing.expectEqual(0, work.subagent_drawer.selected_key);
}

test "AGY invoke_subagent parses embedded conversationId, tracks async completion, kills cleanly, and requests native history" {
    const testing = std.testing;
    const a = testing.allocator;
    var store = try b.Store.init(a, "agy-native");
    defer store.deinit();
    try store.select("p", "parent");
    store.connected = true;
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(a, 920, 660, true);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    tester.setView(drawAgentTestChat, &f);

    const header =
        \\{"Threads":[{"ID":"parent","ProjectID":"p","Runtime":"agy"}],"Runs":[{"ID":"r1","ThreadID":"parent","State":"running"}],
    ;
    const spawn_text =
        \\{"Prompt":"Audit settings","Role":"Settings Auditor","TypeName":"research"}
        \\Created At: 2026-12-29T22:37:20+08:00
        \\Created the following subagent:
        \\{"conversationId":"155f0218-9066-4eda-93b6-2f79d5518ee6","logAbsoluteUri":"file:///tmp/t.jsonl"}
    ;
    const snap1 = try std.fmt.allocPrint(a,
        \\{s}"CutoffSeq":2,"Timeline":[
        \\{{"ID":"q","RunID":"r1","Seq":1,"Kind":"input","Text":"Audit"}},
        \\{{"ID":"inv","RunID":"r1","Seq":2,"Kind":"tool","Runtime":"agy","Title":"invoke_subagent","Status":"completed","EndedAt":"2026-12-29T14:37:23Z","Text":{f}}}
        \\]}}
    , .{ header, std.json.fmt(spawn_text, .{}) });
    defer a.free(snap1);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, snap1), "parent");
    try tester.frame();

    const live_items = try collectItems(&f, tester.ctx.temp());
    try testing.expectEqual(@as(usize, 1), live_items.len);
    try testing.expectEqualStrings("agy", live_items[0].data.runtime);
    try testing.expectEqualStrings("155f0218-9066-4eda-93b6-2f79d5518ee6", live_items[0].data.thread_id);
    try testing.expectEqual(Status.running, live_items[0].data.status);
    try testing.expectEqualStrings("", live_items[0].data.summary);

    // Opening the AGY child arms native_run + wantedChildThread for agy_history.
    openModalForKey(&f, live_items[0].key);
    try testing.expectEqualStrings("155f0218-9066-4eda-93b6-2f79d5518ee6", work.subagent_drawer.wantedChildThread());
    try testing.expectEqualStrings("r1", work.subagent_drawer.wantedNativeRun());
    try testing.expect(work.subagent_drawer.native_running);

    // Completion subAgentActivity transitions status to completed and sets summary.
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, header ++
        \\"CutoffSeq":3,"TimelineDelta":true,"Timeline":[
        \\{"ID":"done","RunID":"r1","Seq":3,"Kind":"tool","Runtime":"agy","Title":"subAgentActivity","Status":"completed","EndedAt":"2026-12-29T14:40:00Z","Text":"{\"type\":\"subAgentActivity\",\"runtime\":\"agy\",\"kind\":\"completed\",\"agentThreadId\":\"155f0218-9066-4eda-93b6-2f79d5518ee6\",\"message\":\"Settings verified.\"}"}]}
    ), "parent");
    try tester.frame();
    const done_items = try collectItems(&f, tester.ctx.temp());
    try testing.expectEqual(@as(usize, 1), done_items.len);
    try testing.expectEqual(Status.completed, done_items[0].data.status);
    try testing.expectEqualStrings("Settings verified.", done_items[0].data.summary);

    // manage_subagents kill matches conversationId and closes the child cleanly.
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, header ++
        \\"CutoffSeq":4,"TimelineDelta":true,"Timeline":[
        \\{"ID":"kill","RunID":"r1","Seq":4,"Kind":"tool","Runtime":"agy","Title":"manage_subagents","Status":"completed","Text":"{\"Action\":\"kill\",\"ConversationIds\":[\"155f0218-9066-4eda-93b6-2f79d5518ee6\"]}"}]}
    ), "parent");
    try tester.frame();
    try testing.expectEqual(@as(usize, 0), (try collectItems(&f, tester.ctx.temp())).len);
}

test "subagent replies keep prose containing JSON and unmatched opening braces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const braces = try a.alloc(u8, 16384);
    for (braces, 0..) |*byte, i| byte.* = if (i % 2 == 0) ' ' else '{';
    for ([_][]const u8{
        "Audit complete.\n{\"enabled\":true}\nNo changes required.",
        "Example:\nCreated the following subagent:\n{\"conversationId\":\"example\"}",
        try std.mem.concat(a, u8, &.{ "prefix", braces }),
    }) |reply| {
        const result = try parseAgent(a, .{
            .Kind = "tool",
            .Title = "invoke_subagent",
            .Text = "{\"Prompt\":\"audit\"}",
            .OutputTail = reply,
            .Status = "completed",
        }, true, false);
        try std.testing.expectEqualStrings(reply, result.summary);
        try std.testing.expectEqualStrings("", result.thread_id);
    }
}

test "completed TaskOutput polls do not finish a running Claude agent" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var entries = [_]b.p.Entry{
        .{ .Kind = "tool", .RunID = "r", .Title = "Agent", .Status = "completed", .Text = "{\"agentId\":\"worker\",\"state\":\"running\"}" },
        .{ .Kind = "tool", .RunID = "r", .Title = "TaskOutput", .Status = "completed", .EndedAt = "poll end", .Text = "{\"task_id\":\"worker\",\"block\":false}" },
    };
    var reports = Reports{};
    var data = try parseAgent(a, entries[0], true, false);
    for ([_][]const u8{
        "",
        "partial log",
        "{\"status\":\"running\"}",
        "{\"retrieval_status\":\"timeout\"}",
        "{\"retrieval_status\":\"not_ready\",\"status\":\"success\"}",
        "{\"status\":\"completed\",\"task\":{\"status\":\"running\",\"output\":\"working\"}}",
    }) |reply| {
        entries[1].OutputTail = reply;
        try reports.update(a, a, &entries, 0);
        try reports.resolve(a, &entries, "r", true, &data);
        try testing.expectEqual(Status.running, data.status);
        try testing.expectEqualStrings("", data.ended_at);
    }
    try testing.expectEqualStrings("working", data.summary);
    var archived = try parseAgent(a, entries[0], false, false);
    try reports.resolve(a, &entries, "r", false, &archived);
    try testing.expectEqual(Status.interrupted, archived.status);
    try testing.expectEqualStrings("", archived.ended_at);
    entries[1].OutputTail =
        \\{"retrieval_status":"success","task":{"status":"completed","output":"report","finishedAt":"child end"}}
    ;
    try reports.update(a, a, &entries, 1);
    try reports.resolve(a, &entries, "r", true, &data);
    try testing.expectEqual(Status.completed, data.status);
    try testing.expectEqualStrings("child end", data.ended_at);
    try testing.expectEqualStrings("report", data.summary);
}

test "OpenCode task keeps opencode runtime, Claude TaskOutput resolves async Agent, and Codex resumeAgent reopens closed child" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. OpenCode `task` must not be misattributed to Claude.
    const oc = try parseAgent(a, .{
        .Kind = "tool",
        .Runtime = "opencode",
        .Title = "task",
        .Text = "{\"prompt\":\"Check router\",\"childThreadId\":\"ses_child_1\"}",
        .Status = "running",
    }, true, false);
    try testing.expectEqualStrings("opencode", oc.runtime);
    try testing.expectEqualStrings("ses_child_1", oc.thread_id);
    try testing.expect(isNativeHistoryEntry(.{ .Kind = "tool", .Runtime = "opencode", .Title = "task" }));

    // 2. Claude async Agent stays running until TaskOutput resolves it.
    const claude_entries = [_]b.p.Entry{
        .{ .Kind = "tool", .RunID = "rc", .Runtime = "claude", .Title = "Agent", .Status = "completed", .EndedAt = "2026-12-29T10:00:05Z", .Text = "{\"description\":\"Audit\",\"agentId\":\"a9f21b\",\"state\":\"running\"}\nAgent launched." },
        .{ .Kind = "tool", .RunID = "rc", .Runtime = "claude", .Title = "TaskOutput", .Status = "completed", .EndedAt = "2026-12-29T10:01:00Z", .Text = "{\"task_id\":\"a9f21b\"}\nAudit report ready." },
    };
    var cl = try parseAgent(a, claude_entries[0], true, false);
    try testing.expectEqual(Status.running, cl.status);
    try testing.expectEqualStrings("a9f21b", cl.thread_id);
    var reports = Reports{};
    try reports.update(a, a, &claude_entries, 0);
    try reports.resolve(a, &claude_entries, "rc", true, &cl);
    try testing.expectEqual(Status.completed, cl.status);
    try testing.expectEqualStrings("Audit report ready.", cl.summary);

    // 3. Codex collab:resumeAgent reopens a previously closed native subagent.
    const codex_entries = [_]b.p.Entry{
        .{ .Kind = "tool", .Title = "collab:closeAgent", .Status = "completed", .Text = "{\"receiverThreadIds\":[\"cx1\"]}" },
        .{ .Kind = "tool", .Title = "collab:resumeAgent", .Status = "completed", .Text = "{\"receiverThreadIds\":[\"cx1\"]}" },
    };
    var cx_reports = Reports{};
    var cx = try parseAgent(a, .{ .Kind = "tool", .Title = "collab:spawnAgent", .Text = "{\"receiverThreadIds\":[\"cx1\"]}" }, true, false);
    try cx_reports.update(a, a, codex_entries[0..1], 0);
    try cx_reports.resolve(a, codex_entries[0..1], "r", true, &cx);
    try testing.expect(cx.closed);
    try cx_reports.update(a, a, &codex_entries, 1);
    try cx_reports.resolve(a, &codex_entries, "r", true, &cx);
    try testing.expect(!cx.closed);
}
