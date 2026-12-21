//! DAG workflow data shapes.
//!
//! The JSON field names are the contract with the Zig GUI
//! (gui/src/app/protocol.zig: DagWorkflow, DAGNode, DAGEdge, NodePlugin).
//! Fields that only the GUI uses are kept as opaque JSON values so that a
//! save/load round trip does not lose them.
const std = @import("std");
const shared = @import("shared");

pub const Value = std.json.Value;

pub const Edge = struct {
    from: []const u8 = "",
    fromPort: []const u8 = "",
    to: []const u8 = "",
    toPort: []const u8 = "",
    label: []const u8 = "",
    backEdge: bool = false,
};

pub const Node = struct {
    id: []const u8 = "",
    plugin_id: []const u8 = "",
    x: f64 = 0,
    y: f64 = 0,
    title: []const u8 = "",
    kind: []const u8 = "",
    runner: []const u8 = "",
    sandbox: []const u8 = "",
    sandbox_cfg: ?Value = null,
    outputs: ?[]const []const u8 = null,
    join: []const u8 = "",
    max_loops: i64 = 0,
    /// Hard limit of one attempt: the turn or process is stopped.
    timeout_sec: i64 = 0,
    /// Agent and judge nodes: after this many seconds the run asks the waiting
    /// caller to confirm (possible_timeout); the turn keeps running.
    /// 0 = the workflow value, else 1800; negative = off.
    agent_soft_timeout_sec: i64 = 0,
    desc: []const u8 = "",
    prompt: []const u8 = "",
    prop_values: ?Value = null,
    model: []const u8 = "",
    effort: []const u8 = "",
    extra: ?Value = null,
    /// Set only inside a run snapshot: the plugin command and script that
    /// the run resolved at start, so a resume after restart runs the same code.
    command: ?[]const []const u8 = null,
    script_name: ?[]const u8 = null,
    script_body: ?[]const u8 = null,
};

pub const Workflow = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    description: []const u8 = "",
    properties: ?Value = null,
    human_timeout_sec: i64 = 0,
    /// Default agent_soft_timeout_sec of the agent nodes (0 = 1800, negative = off).
    agent_soft_timeout_sec: i64 = 0,
    success_ports: ?[]const []const u8 = null,
    nodes: ?[]const Node = null,
    edges: ?[]const Edge = null,
};

pub const Runner = struct {
    kind: []const u8 = "",
    runtime: []const u8 = "",
    command: ?[]const []const u8 = null,
    min_confidence: f64 = 0,
    model: []const u8 = "",
    effort: []const u8 = "",
};

pub const Plugin = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    version: []const u8 = "",
    category: []const u8 = "",
    description: []const u8 = "",
    inputs: ?[]const []const u8 = null,
    outputs: ?[]const []const u8 = null,
    properties: ?Value = null,
    sandbox: ?Value = null,
    runner: Runner = .{},
    script_name: []const u8 = "",
    script_body: []const u8 = "",
    extra: ?Value = null,
    builtin: bool = false,
};

/// How the engine executes a node. The GUI writes kind and runner as free
/// text; this is the one place that maps them (same rule as
/// gui/src/views/studio/dag_canvas.zig fn kind).
pub const Exec = enum { agent, shell, judge, human };

pub fn isJevRunner(raw: []const u8) bool {
    const r = std.mem.trim(u8, raw, " \t\r\n");
    const eq = std.ascii.eqlIgnoreCase;
    return eq(r, "jev") or eq(r, "systemone") or eq(r, "jev-systemone") or
        eq(r, "mude-1.0") or eq(r, "openjev-9b") or eq(r, "openjev");
}

pub fn resolveRunner(n: Node, lead_agent: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(n.kind, "jev")) return "jev";
    if (n.runner.len > 0 and !std.ascii.eqlIgnoreCase(n.runner, "agent")) return n.runner;
    return if (lead_agent.len > 0) lead_agent else "codex";
}

pub fn execOf(n: Node) Exec {
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(n.kind, "human_gate") or eq(n.kind, "gate") or eq(n.kind, "human") or eq(n.runner, "human")) return .human;
    if (eq(n.kind, "shell") or eq(n.kind, "exec") or eq(n.runner, "shell") or eq(n.runner, "exec")) return .shell;
    if (eq(n.kind, "judge") or eq(n.kind, "evaluator") or eq(n.kind, "jev") or isJevRunner(n.runner)) return .judge;
    return .agent;
}

pub fn outputsOf(n: Node) []const []const u8 {
    return n.outputs orelse &.{};
}

pub const stringify_options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };

pub fn parseWorkflow(a: std.mem.Allocator, raw: []const u8) !std.json.Parsed(Workflow) {
    return shared.protocol.parse(Workflow, a, raw);
}

pub fn parsePlugin(a: std.mem.Allocator, raw: []const u8) !std.json.Parsed(Plugin) {
    return shared.protocol.parse(Plugin, a, raw);
}

/// A file-system and log-safe id check. Ids come from the GUI and from agents.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 200) return false;
    for (id) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

test "execOf follows the GUI kind rule" {
    try std.testing.expectEqual(Exec.human, execOf(.{ .kind = "human_gate" }));
    try std.testing.expectEqual(Exec.human, execOf(.{ .kind = "agent", .runner = "human" }));
    try std.testing.expectEqual(Exec.shell, execOf(.{ .kind = "shell", .runner = "shell" }));
    try std.testing.expectEqual(Exec.judge, execOf(.{ .kind = "judge", .runner = "claude" }));
    try std.testing.expectEqual(Exec.judge, execOf(.{ .kind = "jev", .runner = "jev" }));
    try std.testing.expectEqual(Exec.judge, execOf(.{ .kind = "agent", .runner = "mude-1.0" }));
    try std.testing.expectEqualStrings("jev", resolveRunner(.{ .kind = "jev" }, "codex"));
    try std.testing.expectEqualStrings("jev", resolveRunner(.{ .kind = "jev", .runner = "agent" }, "claude"));
    try std.testing.expectEqualStrings("claude", resolveRunner(.{ .kind = "judge" }, "claude"));
    try std.testing.expect(isJevRunner("jev") and isJevRunner("openjev-9b") and !isJevRunner("claude"));
    try std.testing.expectEqual(Exec.agent, execOf(.{ .kind = "agent", .runner = "codex" }));
}

test "workflow JSON round trip keeps GUI-only fields" {
    const a = std.testing.allocator;
    const raw =
        \\{"id":"w","name":"W","nodes":[{"id":"a","kind":"shell","prompt":"echo hi","x":3,"prop_values":{"k":"v"},"outputs":["next"]}],"edges":[{"from":"a","fromPort":"next","to":"b","backEdge":false}],"unknown":1}
    ;
    const p = try parseWorkflow(a, raw);
    defer p.deinit();
    const out = try std.json.Stringify.valueAlloc(a, p.value, stringify_options);
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"prop_values\":{\"k\":\"v\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"fromPort\":\"next\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"command\"") == null);
}
