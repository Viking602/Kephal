//! `kephal mcp --external`: the MCP server for headless DAG workflow
//! orchestration that needs no session token (Go internal/tools/mcp_external.go
//! and mcp_tasks.go). It reads MCP JSON-RPC 2.0 messages from stdin, one per
//! line, and writes replies and notifications to stdout. Every action is a
//! dag.* RPC to the daemon over the local IPC (core/rpc/dag.zig), the same as
//! `kephal flow`. The OS-user-scoped IPC socket is the trust boundary.
//!
//! Tools: flow_list, flow_run, flow_wait, flow_status, flow_resolve,
//! flow_cancel, and one dynamic tool per trusted project package whose
//! FLOW.md or NODE.md front matter has `mcp_tool: true`.
//! When the client opts into the io.modelcontextprotocol/tasks extension,
//! flow_run, flow_resolve and the dynamic tools return a task handle, and
//! tasks/get, tasks/cancel and tasks/update read the run state.
const std = @import("std");
const shared = @import("shared");
const cli = @import("../cli/registry.zig");
const args = @import("../cli/args.zig");
const res = @import("../cli/dag_result.zig");
const model = @import("../dag/model.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const instructions =
    \\Kephal headless DAG workflow orchestration tools:
    \\- Use flow_list to discover available workflows and single-node plugins.
    \\- Use flow_run to start a workflow or node; it returns immediately with status="started" and run_id.
    \\- Use flow_wait to wait for completion (defaults to 50s with periodic progress updates), flow_status to inspect current state, flow_resolve to submit human gate decisions, and flow_cancel to stop a run.
;

/// The official MCP Tasks extension identifier (SEP-2663 / ext-tasks).
pub const tasks_extension = "io.modelcontextprotocol/tasks";
const client_info_meta = "io.modelcontextprotocol/clientInfo";
const client_caps_meta = "io.modelcontextprotocol/clientCapabilities";
const task_poll_interval_ms = 5000;
const max_dynamic_name_len = 64;
const max_dynamic_desc_len = 300;
/// One dag.run.wait call waits at most this long, so a wait stays responsive.
const max_wait_chunk_ms = 25_000;
const daemon_timeout_ms: u32 = 600_000;
const supported_protocols = [_][]const u8{ "2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25" };
pub const latest_protocol = "2025-06-18";

pub const Options = struct {
    data_dir: []const u8,
    /// Default working directory of runs and of the package scan. "" is the process cwd.
    cwd: []const u8 = "",
    caller_pane_id: []const u8 = "",
    caller_thread_id: []const u8 = "",
    /// flow_wait waits this long when the call gives no wait_timeout_sec (Go 50s).
    wait_timeout_ms: i64 = 50_000,
    /// flow_wait sends a progress notification this often (Go 10s).
    progress_interval_ms: i64 = 10_000,
    /// Receives start-up warnings. Null writes them to the process stderr.
    log: ?*std.Io.Writer = null,
};

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn nowMs() i64 {
    return std.Io.Clock.awake.now(io()).toMilliseconds();
}

fn nowSec() i64 {
    return std.Io.Clock.real.now(io()).toSeconds();
}

// -- tool tables ---------------------------------------------------------------

const FieldKind = enum { string, integer, string_map };
const Field = struct {
    name: []const u8,
    kind: FieldKind = .string,
    required: bool = false,
    desc: []const u8,
};
const StaticTool = struct {
    name: []const u8,
    desc: []const u8,
    read_only: bool = false,
    fields: []const Field,
    run: *const fn (c: *Call) anyerror![]const u8,
};

const static_tools = [_]StaticTool{
    .{ .name = "flow_list", .read_only = true, .run = flowList, .desc = "List visible trusted workflows (flows) and reusable node plugins (nodes) with concise one-line summaries.", .fields = &.{
        .{ .name = "cwd", .desc = "Optional workspace directory to discover project-level flows and nodes" },
    } },
    .{ .name = "flow_run", .run = flowRun, .desc = "Start a DAG workflow or single node plugin and immediately return status=\"started\" with run_id. Follow up with flow_wait(run_id).", .fields = &.{
        .{ .name = "id", .required = true, .desc = "Workflow or node plugin ID or package path" },
        .{ .name = "goal", .required = true, .desc = "Goal or task description for the workflow or node" },
        .{ .name = "props", .kind = .string_map, .desc = "Optional key-value properties for workflow parameters" },
        .{ .name = "cwd", .desc = "Optional working directory (defaults to MCP server cwd)" },
    } },
    .{ .name = "flow_wait", .read_only = true, .run = flowWait, .desc = "Wait for a DAG run to reach completion or human gate handoff (default 50s with periodic progress notifications).", .fields = &.{
        .{ .name = "run_id", .required = true, .desc = "DAG run ID returned by flow_run or flow_resolve" },
        .{ .name = "wait_timeout_sec", .kind = .integer, .desc = "Maximum seconds to wait before returning current state (default 50)" },
    } },
    .{ .name = "flow_resolve", .run = flowResolve, .desc = "Submit a human gate port decision for a waiting_human DAG run and immediately return status=\"started\" with run_id.", .fields = &.{
        .{ .name = "run_id", .required = true, .desc = "DAG run ID waiting on a human gate" },
        .{ .name = "port", .required = true, .desc = "Selected output port for the human gate" },
        .{ .name = "node_id", .desc = "Optional waiting human node ID (auto-selected if only one)" },
        .{ .name = "note", .desc = "Optional operator note for the decision" },
    } },
    .{ .name = "flow_status", .read_only = true, .run = flowStatus, .desc = "Fetch the current snapshot and summary block for a DAG run.", .fields = &.{
        .{ .name = "run_id", .required = true, .desc = "DAG run ID to inspect" },
    } },
    .{ .name = "flow_cancel", .run = flowCancel, .desc = "Cancel an active or waiting_human DAG run.", .fields = &.{
        .{ .name = "run_id", .required = true, .desc = "DAG run ID to cancel" },
        .{ .name = "reason", .desc = "Optional cancellation reason" },
    } },
};

fn findStatic(name: []const u8) ?*const StaticTool {
    for (&static_tools) |*t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
}

/// The input schema of a static tool, in the shape that the Go SDK infers
/// from the input struct.
fn staticSchema(w: *std.Io.Writer, t: *const StaticTool) !void {
    try w.writeAll("{\"type\":\"object\",\"properties\":{");
    for (t.fields, 0..) |f, i| {
        if (i > 0) try w.writeByte(',');
        try jsonString(w, f.name);
        try w.writeAll(":{\"type\":");
        try w.writeAll(switch (f.kind) {
            .string => "\"string\"",
            .integer => "\"integer\"",
            .string_map => "\"object\",\"additionalProperties\":{\"type\":\"string\"}",
        });
        try w.writeAll(",\"description\":");
        try jsonString(w, f.desc);
        try w.writeByte('}');
    }
    try w.writeByte('}');
    var first = true;
    for (t.fields) |f| if (f.required) {
        try w.writeAll(if (first) ",\"required\":[" else ",");
        first = false;
        try jsonString(w, f.name);
    };
    if (!first) try w.writeByte(']');
    try w.writeAll(",\"additionalProperties\":false}");
}

/// A trusted project package that asks to be an MCP tool.
const DynamicTool = struct {
    name: []const u8,
    desc: []const u8,
    schema: []const u8,
    /// "flow" or "node".
    kind: []const u8,
    /// The absolute package path; dag.run.start resolves it in any cwd.
    target: []const u8,
    /// The declared property names. Empty: every extra argument is a property.
    prop_keys: []const []const u8,
};

// -- output --------------------------------------------------------------------

/// Serializes whole lines to one writer from several request threads.
pub const Sink = struct {
    w: *std.Io.Writer,
    mu: std.Io.Mutex = .init,

    pub fn line(s: *Sink, bytes: []const u8) void {
        s.mu.lockUncancelable(io());
        defer s.mu.unlock(io());
        s.w.writeAll(bytes) catch {};
        s.w.writeByte('\n') catch {};
        s.w.flush() catch {};
    }
};

// -- server --------------------------------------------------------------------

pub const Server = struct {
    a: Allocator,
    opts: Options,
    /// Lives as long as the server: dynamic tools and the client identity.
    arena: std.heap.ArenaAllocator,
    dynamic: std.ArrayList(DynamicTool) = .empty,
    /// clientInfo.name from initialize.
    client_name: []const u8 = "",
    /// The client declared the tasks extension at initialize.
    client_tasks: bool = false,
    /// Receives progress notifications. Null drops them.
    sink: ?*Sink = null,
    in_flight: std.atomic.Value(u32) = .init(0),

    pub fn init(a: Allocator, opts: Options) Server {
        return .{ .a = a, .opts = opts, .arena = .init(a) };
    }

    pub fn deinit(s: *Server) void {
        s.arena.deinit();
    }

    fn warn(s: *Server, comptime fmt: []const u8, fmt_args: anytype) void {
        if (s.opts.log) |w| {
            w.print(fmt, fmt_args) catch {};
            w.flush() catch {};
            return;
        }
        var buf: [1024]u8 = undefined;
        var w = std.Io.File.stderr().writerStreaming(io(), &buf);
        w.interface.print(fmt, fmt_args) catch {};
        w.interface.flush() catch {};
    }

    /// Registers one tool per trusted project package (in the default cwd)
    /// whose contract has `mcp_tool: true`. A daemon error only skips the
    /// dynamic tools, like Go.
    pub fn loadDynamicTools(s: *Server) void {
        var tmp = std.heap.ArenaAllocator.init(s.a);
        defer tmp.deinit();
        var c: Call = .{ .s = s, .a = tmp.allocator() };
        s.loadDynamicToolsInner(&c) catch |e| {
            const msg = if (e == error.Tool) c.err else @errorName(e);
            s.warn("kephal mcp: failed to load catalog for dynamic tools: {s}\n", .{msg});
        };
    }

    fn loadDynamicToolsInner(s: *Server, c: *Call) !void {
        const cwd = try resolveCwd(c.a, "", s.opts.cwd);
        _ = try c.rpcRaw("dag.catalog", "{}");
        const pkgs = try projectPackages(c, cwd);
        const pa = s.arena.allocator();
        for ([_][]const u8{ "flow", "node" }) |kind| {
            for (pkgs) |p| {
                if (!std.mem.eql(u8, p.kind, kind) or !p.trusted() or !p.mcp_tool) continue;
                const target_id = std.mem.trim(u8, p.id, " \t\r\n");
                const name = try std.fmt.allocPrint(pa, "{s}_{s}", .{ kind, target_id });
                if (!validDynamicName(name)) {
                    s.warn("kephal mcp: skipping dynamic tool \"{s}\": name must match [A-Za-z0-9_-] and be <= {d} chars\n", .{ name, max_dynamic_name_len });
                    continue;
                }
                if (s.toolExists(name)) {
                    s.warn("kephal mcp: skipping dynamic tool \"{s}\": collides with existing tool name\n", .{name});
                    continue;
                }
                const desc = try truncateRunes(pa, firstNonEmpty(&.{ p.summary, p.description, p.name, name }), max_dynamic_desc_len);
                var keys: std.ArrayList([]const u8) = .empty;
                const schema = try dynamicSchema(pa, p.properties, &keys);
                try s.dynamic.append(pa, .{
                    .name = name,
                    .desc = desc,
                    .schema = schema,
                    .kind = kind,
                    .target = try pa.dupe(u8, p.path),
                    .prop_keys = keys.items,
                });
            }
        }
    }

    fn toolExists(s: *const Server, name: []const u8) bool {
        if (findStatic(name) != null) return true;
        return s.findDynamic(name) != null;
    }

    fn findDynamic(s: *const Server, name: []const u8) ?*const DynamicTool {
        for (s.dynamic.items) |*t| if (std.mem.eql(u8, t.name, name)) return t;
        return null;
    }

    /// Handles one JSON-RPC line. Returns the reply line (owned by s.a), or
    /// null for a notification.
    pub fn handleLine(s: *Server, line: []const u8) !?[]u8 {
        var arena = std.heap.ArenaAllocator.init(s.a);
        defer arena.deinit();
        const ar = arena.allocator();
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) return null;
        const root = std.json.parseFromSliceLeaky(Value, ar, trimmed, .{}) catch
            return try s.a.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"parse error\"}}");
        if (root != .object) return null;
        const method = strOf(root.object, "method");
        // Notifications have no id; a client reply has no method.
        const id = root.object.get("id") orelse return null;
        if (method.len == 0) return null;
        var c: Call = .{ .s = s, .a = ar, .params = objOf(root.object, "params") };
        c.meta = if (c.params) |p| objOf(p, "_meta") else null;

        var out: std.Io.Writer.Allocating = .init(s.a);
        defer out.deinit();
        const w = &out.writer;
        try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try std.json.Stringify.value(id, .{}, w);
        if (s.dispatch(&c, method)) |result| {
            try w.writeAll(",\"result\":");
            try w.writeAll(result);
        } else |e| {
            const code: i64, const msg: []const u8 = switch (e) {
                error.MethodNotFound => .{ -32601, "method not found" },
                error.InvalidArgs => .{ -32602, c.err },
                error.Rpc, error.Tool => .{ 0, c.err },
                else => .{ -32603, @errorName(e) },
            };
            try w.print(",\"error\":{{\"code\":{d},\"message\":", .{code});
            try jsonString(w, msg);
            try w.writeByte('}');
        }
        try w.writeByte('}');
        return try out.toOwnedSlice();
    }

    fn dispatch(s: *Server, c: *Call, method: []const u8) anyerror![]const u8 {
        if (std.mem.eql(u8, method, "initialize")) return s.initialize(c);
        if (std.mem.eql(u8, method, "ping")) return "{}";
        if (std.mem.eql(u8, method, "tools/list")) return s.toolsList(c.a);
        if (std.mem.eql(u8, method, "tools/call")) return s.toolsCall(c);
        if (std.mem.eql(u8, method, "tasks/get")) return taskGet(c);
        if (std.mem.eql(u8, method, "tasks/cancel")) return taskCancel(c);
        if (std.mem.eql(u8, method, "tasks/update")) return taskUpdate(c);
        return error.MethodNotFound;
    }

    fn initialize(s: *Server, c: *Call) ![]const u8 {
        var version: []const u8 = latest_protocol;
        if (c.params) |p| {
            const want = strOf(p, "protocolVersion");
            for (supported_protocols) |v| if (std.mem.eql(u8, v, want)) {
                version = v;
            };
            if (objOf(p, "clientInfo")) |ci| s.client_name = try s.arena.allocator().dupe(u8, strOf(ci, "name"));
            if (objOf(p, "capabilities")) |caps| {
                if (objOf(caps, "extensions")) |ext| s.client_tasks = ext.get(tasks_extension) != null;
            }
        }
        var out: std.Io.Writer.Allocating = .init(c.a);
        const w = &out.writer;
        try w.writeAll("{\"protocolVersion\":");
        try jsonString(w, version);
        try w.writeAll(",\"capabilities\":{\"extensions\":{\"" ++ tasks_extension ++ "\":{}},\"tools\":{}}");
        try w.writeAll(",\"serverInfo\":{\"name\":\"kephal-dag\",\"version\":\"0.1.0\"},\"instructions\":");
        try jsonString(w, instructions);
        try w.writeByte('}');
        return out.written();
    }

    /// Every tool sorted by name, as the Go SDK lists them.
    fn toolsList(s: *Server, a: Allocator) ![]const u8 {
        const Entry = struct { name: []const u8, static: ?*const StaticTool, dynamic: ?*const DynamicTool };
        var all: std.ArrayList(Entry) = .empty;
        for (&static_tools) |*t| try all.append(a, .{ .name = t.name, .static = t, .dynamic = null });
        for (s.dynamic.items) |*t| try all.append(a, .{ .name = t.name, .static = null, .dynamic = t });
        std.mem.sort(Entry, all.items, {}, struct {
            fn lt(_: void, x: Entry, y: Entry) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);
        var out: std.Io.Writer.Allocating = .init(a);
        const w = &out.writer;
        try w.writeAll("{\"tools\":[");
        for (all.items, 0..) |e, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeAll("{\"name\":");
            try jsonString(w, e.name);
            try w.writeAll(",\"description\":");
            if (e.static) |t| {
                try jsonString(w, t.desc);
                try w.writeAll(",\"inputSchema\":");
                try staticSchema(w, t);
                if (t.read_only) try w.writeAll(",\"annotations\":{\"readOnlyHint\":true}");
            } else if (e.dynamic) |t| {
                try jsonString(w, t.desc);
                try w.writeAll(",\"inputSchema\":");
                try w.writeAll(t.schema);
            }
            try w.writeByte('}');
        }
        try w.writeAll("]}");
        return out.written();
    }

    fn toolsCall(s: *Server, c: *Call) ![]const u8 {
        const p = c.params orelse return c.invalid("tool name is required", .{});
        const name = std.mem.trim(u8, strOf(p, "name"), " \t\r\n");
        const raw_args = p.get("arguments");
        c.args = if (raw_args) |v| (if (v == .object) v.object else null) else null;
        const static = findStatic(name);
        const dynamic = s.findDynamic(name);
        if (static == null and dynamic == null) return c.invalid("unknown tool \"{s}\"", .{name});
        if (c.clientSupportsTasks()) {
            if (std.mem.eql(u8, name, "flow_run")) return taskFlowRun(c, raw_args);
            if (std.mem.eql(u8, name, "flow_resolve")) return taskFlowResolve(c, raw_args);
            if (dynamic) |d| return taskDynamic(c, d, raw_args);
        }
        if (static) |t| {
            try validateArgs(c, t, raw_args);
            return t.run(c) catch |e| switch (e) {
                error.Tool => return textResult(c.a, c.err, true),
                else => return e,
            };
        }
        return dynamicCall(c, dynamic.?, raw_args);
    }
};

// -- one request ---------------------------------------------------------------

const Call = struct {
    s: *Server,
    /// The request arena.
    a: Allocator,
    params: ?ObjectMap = null,
    meta: ?ObjectMap = null,
    args: ?ObjectMap = null,
    /// The text of the last error.
    err: []const u8 = "",
    /// The message of the last daemon error reply ("" for other errors).
    daemon_msg: []const u8 = "",

    fn fail(c: *Call, comptime fmt: []const u8, fmt_args: anytype) error{Tool} {
        c.err = std.fmt.allocPrint(c.a, fmt, fmt_args) catch "out of memory";
        return error.Tool;
    }

    fn rpcFail(c: *Call, comptime fmt: []const u8, fmt_args: anytype) error{Rpc} {
        c.err = std.fmt.allocPrint(c.a, fmt, fmt_args) catch "out of memory";
        return error.Rpc;
    }

    fn invalid(c: *Call, comptime fmt: []const u8, fmt_args: anytype) error{InvalidArgs} {
        c.err = std.fmt.allocPrint(c.a, fmt, fmt_args) catch "out of memory";
        return error.InvalidArgs;
    }

    fn arg(c: *const Call, key: []const u8) []const u8 {
        const m = c.args orelse return "";
        return strOf(m, key);
    }

    fn rpc(c: *Call, method: []const u8, params: anytype) ![]const u8 {
        const body = try std.json.Stringify.valueAlloc(c.a, params, .{ .emit_null_optional_fields = false });
        return c.rpcRaw(method, body);
    }

    /// One daemon RPC over a fresh v2 connection. A daemon error sets c.err
    /// and returns error.Tool.
    fn rpcRaw(c: *Call, method: []const u8, body: []const u8) ![]const u8 {
        c.daemon_msg = "";
        var cl = shared.transport.V2Client.connect(c.a, c.s.opts.data_dir) catch |e|
            return c.fail("daemon call {s} failed: {s}", .{ method, @errorName(e) });
        defer cl.close();
        const reply = cl.call(method, "", body, daemon_timeout_ms) catch |e|
            return c.fail("daemon call {s} failed: {s}", .{ method, @errorName(e) });
        if (reply.is_error) {
            const msg = if (shared.frame.V2Error.decode(reply.body)) |e| e.message else |_| reply.body;
            c.daemon_msg = msg;
            return c.fail("{s}: {s}{s}", .{ method, msg, args.explain(msg) });
        }
        return reply.body;
    }

    /// Go clientSupportsTasks: the per-call _meta decides first, then the
    /// capabilities of initialize.
    fn clientSupportsTasks(c: *const Call) bool {
        if (c.meta) |m| {
            if (m.get(tasks_extension) != null) return true;
            if (objOf(m, client_caps_meta)) |cc| {
                if (objOf(cc, "extensions")) |ext| return ext.get(tasks_extension) != null;
                return false;
            }
        }
        return c.s.client_tasks;
    }

    fn callerAgent(c: *const Call) []const u8 {
        var name: []const u8 = "";
        if (c.meta) |m| if (objOf(m, client_info_meta)) |ci| {
            const n = strOf(ci, "name");
            if (std.mem.trim(u8, n, " \t\r\n").len > 0) name = n;
        };
        if (name.len == 0) name = c.s.client_name;
        return callerAgentOf(name);
    }

    fn progressToken(c: *const Call) ?Value {
        const m = c.meta orelse return null;
        const v = m.get("progressToken") orelse return null;
        return if (v == .null) null else v;
    }
};

/// Go inferMCPCallerAgentFromMetaAndSession: the runtime that drives the MCP client.
pub fn callerAgentOf(name: []const u8) []const u8 {
    const t = std.mem.trim(u8, name, " \t\r\n");
    var buf: [256]u8 = undefined;
    const n = @min(t.len, buf.len);
    const low = std.ascii.lowerString(buf[0..n], t[0..n]);
    if (std.mem.indexOf(u8, low, "claude") != null) return "claude";
    if (std.mem.indexOf(u8, low, "codex") != null) return "codex";
    if (std.mem.indexOf(u8, low, "antigravity") != null or std.mem.eql(u8, low, "agy")) return "agy";
    if (std.mem.eql(u8, low, "pi") or std.mem.startsWith(u8, low, "pi-") or std.mem.startsWith(u8, low, "pi_")) return "pi";
    if (std.mem.indexOf(u8, low, "dim") != null) return "dim";
    return t;
}

/// The argument check that the Go SDK does against the inferred schema.
fn validateArgs(c: *Call, t: *const StaticTool, raw: ?Value) !void {
    if (raw) |v| switch (v) {
        .null => {},
        .object => |m| {
            var it = m.iterator();
            while (it.next()) |kv| {
                const f = for (t.fields) |f| {
                    if (std.mem.eql(u8, f.name, kv.key_ptr.*)) break f;
                } else return c.invalid("validating \"arguments\": unexpected additional property \"{s}\"", .{kv.key_ptr.*});
                const val = kv.value_ptr.*;
                const ok = switch (f.kind) {
                    .string => val == .string,
                    .integer => val == .integer or (val == .float and @floor(val.float) == val.float),
                    .string_map => blk: {
                        if (val != .object) break :blk false;
                        var pit = val.object.iterator();
                        while (pit.next()) |pv| if (pv.value_ptr.* != .string) break :blk false;
                        break :blk true;
                    },
                };
                if (!ok) return c.invalid("validating \"arguments\": property \"{s}\" has the wrong type", .{f.name});
            }
        },
        else => return c.invalid("validating \"arguments\": arguments must be an object", .{}),
    };
    for (t.fields) |f| if (f.required) {
        const present = if (raw) |v| (v == .object and v.object.get(f.name) != null) else false;
        if (!present) return c.invalid("validating \"arguments\": missing property \"{s}\"", .{f.name});
    };
}

// -- tools ---------------------------------------------------------------------

fn flowList(c: *Call) ![]const u8 {
    const cwd = try resolveCwd(c.a, c.arg("cwd"), c.s.opts.cwd);
    const Meta = struct { id: []const u8 = "", name: []const u8 = "", builtin: bool = false };
    const Cat = struct { workflows: []const Meta = &.{}, nodes: []const model.Plugin = &.{} };
    const raw = try c.rpcRaw("dag.catalog", "{}");
    const cat = std.json.parseFromSliceLeaky(Cat, c.a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return c.fail("dag.catalog: invalid reply", .{});
    const pkgs = try projectPackages(c, cwd);
    var out: std.Io.Writer.Allocating = .init(c.a);
    const w = &out.writer;
    try w.writeAll("Flows:\n");
    for (cat.workflows) |f|
        try w.print("- {s} ({s}): {s}\n", .{ f.id, if (f.builtin) "builtin" else "catalog", oneLine(f.name) });
    for (pkgs) |p| if (std.mem.eql(u8, p.kind, "flow") and p.trusted()) {
        try w.print("- {s} (project): {s}\n", .{ p.id, oneLine(firstNonEmpty(&.{ p.summary, p.description, p.name })) });
    };
    try w.writeAll("Nodes:\n");
    for (cat.nodes) |n|
        try w.print("- {s} ({s}): {s}\n", .{ n.id, if (n.builtin) "builtin" else "catalog", oneLine(firstNonEmpty(&.{ n.description, n.name })) });
    for (pkgs) |p| if (std.mem.eql(u8, p.kind, "node") and p.trusted()) {
        try w.print("- {s} (project): {s}\n", .{ p.id, oneLine(firstNonEmpty(&.{ p.summary, p.description, p.name })) });
    };
    var header = false;
    for (pkgs) |p| if (!p.trusted()) {
        if (!header) try w.writeAll("Untrusted (skipped; run `kephal flow trust <dir>` interactively):\n");
        header = true;
        try w.print("- {s} {s} ({s})\n", .{ p.kind, p.id, if (p.dir.len > 0) p.dir else p.path });
    };
    return textResult(c.a, out.written(), false);
}

fn startedText(c: *Call, snap_raw: []const u8) ![]const u8 {
    const snap = try parseSnap(c, snap_raw);
    return textResult(c.a, try std.fmt.allocPrint(c.a, "status: started\nrun_id: {s}\n", .{snap.run.id}), false);
}

fn flowRun(c: *Call) ![]const u8 {
    const id = std.mem.trim(u8, c.arg("id"), " \t\r\n");
    if (id.len == 0) return c.fail("id is required", .{});
    const props = if (c.args) |m| objOf(m, "props") else null;
    const snap = try startTarget(c, "", id, c.arg("goal"), props, c.arg("cwd"), c.callerAgent());
    return startedText(c, snap);
}

fn flowWait(c: *Call) ![]const u8 {
    const run_id = std.mem.trim(u8, c.arg("run_id"), " \t\r\n");
    if (run_id.len == 0) return c.fail("run_id is required", .{});
    var wait_ms = c.s.opts.wait_timeout_ms;
    if (c.args) |m| if (m.get("wait_timeout_sec")) |v| {
        const sec: i64 = switch (v) {
            .integer => |n| n,
            .float => |f| @intFromFloat(f),
            else => 0,
        };
        if (sec > 0) wait_ms = sec *| 1000;
    };
    const deadline = nowMs() +| wait_ms;
    const token = c.progressToken();
    var last: ?[]const u8 = null;
    while (true) {
        const rem = deadline - nowMs();
        if (rem <= 0) {
            const raw = last orelse try c.rpc("dag.run.get", .{ .run_id = run_id });
            return finalResult(c, raw);
        }
        const chunk = std.math.clamp(@min(c.s.opts.progress_interval_ms, rem), 50, max_wait_chunk_ms);
        const raw = try c.rpc("dag.run.wait", .{ .run_id = run_id, .wait_ms = chunk });
        last = raw;
        const snap = try parseSnap(c, raw);
        const st = snap.run.state;
        if (isTerminal(st)) return finalResult(c, raw);
        if (std.mem.eql(u8, st, "waiting_human") and !parseExtra(c.a, raw).timed_out) return finalResult(c, raw);
        if (token) |tok| if (c.s.sink) |sink| {
            const p = try summarizeProgress(c.a, snap);
            var out: std.Io.Writer.Allocating = .init(c.a);
            const w = &out.writer;
            try w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":");
            try std.json.Stringify.value(tok, .{}, w);
            try w.writeAll(",\"message\":");
            try jsonString(w, p.msg);
            try w.print(",\"progress\":{d},\"total\":100}}}}", .{p.pct});
            sink.line(out.written());
        };
        if (nowMs() >= deadline) return finalResult(c, raw);
    }
}

fn resolveRpc(c: *Call, run_id: []const u8, port: []const u8) ![]const u8 {
    return c.rpc("dag.run.resolve", .{
        .run_id = run_id,
        .node_id = std.mem.trim(u8, c.arg("node_id"), " \t\r\n"),
        .port = port,
        .note = c.arg("note"),
    });
}

fn flowResolve(c: *Call) ![]const u8 {
    const run_id = std.mem.trim(u8, c.arg("run_id"), " \t\r\n");
    const port = std.mem.trim(u8, c.arg("port"), " \t\r\n");
    if (run_id.len == 0 or port.len == 0) return c.fail("run_id and port are required", .{});
    return startedText(c, try resolveRpc(c, run_id, port));
}

fn flowStatus(c: *Call) ![]const u8 {
    const run_id = std.mem.trim(u8, c.arg("run_id"), " \t\r\n");
    if (run_id.len == 0) return c.fail("run_id is required", .{});
    const raw = try c.rpc("dag.run.get", .{ .run_id = run_id });
    return textResult(c.a, try formatSnap(c, raw), false);
}

fn flowCancel(c: *Call) ![]const u8 {
    const run_id = std.mem.trim(u8, c.arg("run_id"), " \t\r\n");
    if (run_id.len == 0) return c.fail("run_id is required", .{});
    const raw = try c.rpc("dag.run.cancel", .{ .run_id = run_id, .reason = c.arg("reason") });
    const snap = try parseSnap(c, raw);
    return textResult(c.a, try std.fmt.allocPrint(c.a, "status: cancelled\nrun_id: {s}\n", .{snap.run.id}), false);
}

/// Starts the run of a dynamic tool. Returns the snapshot, or null after it
/// stored a tool error text in c.err.
fn startDynamic(c: *Call, d: *const DynamicTool, raw_args: ?Value) !?[]const u8 {
    const in = parseDynamicArgs(c.a, raw_args, d.prop_keys) catch |e| switch (e) {
        error.InvalidArguments => {
            c.err = "invalid tool arguments: arguments must be an object";
            return null;
        },
        else => return e,
    };
    return startTarget(c, d.kind, d.target, in.goal, in.props, in.cwd, c.callerAgent()) catch |e| switch (e) {
        error.Tool => return null,
        else => return e,
    };
}

fn dynamicCall(c: *Call, d: *const DynamicTool, raw_args: ?Value) ![]const u8 {
    const snap = try startDynamic(c, d, raw_args) orelse return textResult(c.a, c.err, true);
    return startedText(c, snap);
}

/// Go startExternalDAGTarget: with no kind, the catalog decides between flow
/// and node; a flow that the daemon cannot find is tried once as a node.
fn startTarget(c: *Call, kind_in: []const u8, target: []const u8, goal: []const u8, props: ?ObjectMap, cwd: []const u8, caller_agent: []const u8) ![]const u8 {
    const eff_cwd = try resolveCwd(c.a, cwd, c.s.opts.cwd);
    const kind = if (kind_in.len > 0) kind_in else inferKind(c, target, eff_cwd);
    if (startOnce(c, kind, target, goal, props, eff_cwd, caller_agent)) |snap| return snap else |e| {
        if (e != error.Tool or !std.mem.eql(u8, kind, "flow") or !isNotFound(c.daemon_msg)) return e;
        const first_err = c.err;
        return startOnce(c, "node", target, goal, props, eff_cwd, caller_agent) catch |e2| {
            if (e2 == error.Tool) c.err = first_err;
            return e2;
        };
    }
}

fn startOnce(c: *Call, kind: []const u8, target: []const u8, goal: []const u8, props: ?ObjectMap, cwd: []const u8, caller_agent: []const u8) ![]const u8 {
    return c.rpc("dag.run.start", .{
        .kind = kind,
        .target = std.mem.trim(u8, target, " \t\r\n"),
        .goal = goal,
        .props = if (props) |p| @as(?Value, .{ .object = p }) else null,
        .cwd = cwd,
        .depth = args.nextDepth(),
        .caller_kind = "mcp",
        .caller_pane_id = std.mem.trim(u8, c.s.opts.caller_pane_id, " \t\r\n"),
        .caller_thread_id = std.mem.trim(u8, c.s.opts.caller_thread_id, " \t\r\n"),
        .lead_agent = std.mem.trim(u8, caller_agent, " \t\r\n"),
    });
}

fn inferKind(c: *Call, target: []const u8, cwd: []const u8) []const u8 {
    const Id = struct { id: []const u8 = "" };
    const Cat = struct { workflows: []const Id = &.{}, nodes: []const Id = &.{} };
    const raw = c.rpcRaw("dag.catalog", "{}") catch return "flow";
    const cat = std.json.parseFromSliceLeaky(Cat, c.a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return "flow";
    for (cat.workflows) |f| if (std.mem.eql(u8, f.id, target)) return "flow";
    for (cat.nodes) |n| if (std.mem.eql(u8, n.id, target)) return "node";
    const pkgs = projectPackages(c, cwd) catch return "flow";
    for (pkgs) |p| if (std.mem.eql(u8, p.id, target)) return p.kind;
    return "flow";
}

fn isNotFound(msg: []const u8) bool {
    var buf: [256]u8 = undefined;
    const n = @min(msg.len, buf.len);
    const low = std.ascii.lowerString(buf[0..n], msg[0..n]);
    return std.mem.indexOf(u8, low, "not found") != null or std.mem.indexOf(u8, low, "notfound") != null;
}

const DynamicArgs = struct { goal: []const u8 = "", cwd: []const u8 = "", props: ?ObjectMap = null };

/// Go parseDynamicToolArguments: goal and cwd are fixed; "props" merges in;
/// other keys are properties when they are declared (or when none are).
fn parseDynamicArgs(a: Allocator, raw: ?Value, prop_keys: []const []const u8) !DynamicArgs {
    const v = raw orelse return .{};
    if (v == .null) return .{};
    if (v != .object) return error.InvalidArguments;
    var out: DynamicArgs = .{};
    var props: ObjectMap = .empty;
    if (objOf(v.object, "props")) |rp| {
        var it = rp.iterator();
        while (it.next()) |kv| try props.put(a, kv.key_ptr.*, .{ .string = try sprint(a, kv.value_ptr.*) });
    }
    var it = v.object.iterator();
    while (it.next()) |kv| {
        const k = kv.key_ptr.*;
        const val = kv.value_ptr.*;
        if (std.mem.eql(u8, k, "goal")) {
            if (val == .string) out.goal = val.string else if (val != .null) out.goal = try sprint(a, val);
        } else if (std.mem.eql(u8, k, "cwd")) {
            if (val == .string) out.cwd = val.string;
        } else if (std.mem.eql(u8, k, "props")) {
            continue;
        } else if (val != .null) {
            const allowed = prop_keys.len == 0 or for (prop_keys) |pk| {
                if (std.mem.eql(u8, pk, k)) break true;
            } else false;
            if (allowed) try props.put(a, k, .{ .string = try sprint(a, val) });
        }
    }
    if (props.count() > 0) out.props = props;
    return out;
}

/// Go fmt.Sprint of a decoded JSON value.
fn sprint(a: Allocator, v: Value) ![]const u8 {
    return switch (v) {
        .string => |s| s,
        .null => "<nil>",
        .bool => |b| if (b) "true" else "false",
        .integer => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
        .float => |f| try std.fmt.allocPrint(a, "{d}", .{f}),
        .number_string => |s| s,
        else => try std.json.Stringify.valueAlloc(a, v, .{}),
    };
}

// -- tasks extension -----------------------------------------------------------

/// The arguments of a task call. Go decodes them without the schema check.
fn taskArgs(c: *Call, comptime what: []const u8, raw: ?Value) bool {
    const v = raw orelse return true;
    switch (v) {
        .null => return true,
        .object => |m| {
            c.args = m;
            return true;
        },
        else => {
            c.err = "invalid " ++ what ++ " arguments: arguments must be an object";
            return false;
        },
    }
}

fn taskFlowRun(c: *Call, raw: ?Value) ![]const u8 {
    if (!taskArgs(c, "flow_run", raw)) return textResult(c.a, c.err, true);
    const id = std.mem.trim(u8, c.arg("id"), " \t\r\n");
    if (id.len == 0) return textResult(c.a, "id is required", true);
    const props = if (c.args) |m| objOf(m, "props") else null;
    const snap = startTarget(c, "", id, c.arg("goal"), props, c.arg("cwd"), c.callerAgent()) catch |e| switch (e) {
        error.Tool => return textResult(c.a, c.err, true),
        else => return e,
    };
    return createTaskResult(c, snap, 1);
}

fn taskFlowResolve(c: *Call, raw: ?Value) ![]const u8 {
    if (!taskArgs(c, "flow_resolve", raw)) return textResult(c.a, c.err, true);
    const run_id = std.mem.trim(u8, c.arg("run_id"), " \t\r\n");
    const port = std.mem.trim(u8, c.arg("port"), " \t\r\n");
    if (run_id.len == 0 or port.len == 0) return textResult(c.a, "run_id and port are required", true);
    const raw_snap = resolveRpc(c, run_id, port) catch |e| switch (e) {
        error.Tool => return textResult(c.a, c.err, true),
        else => return e,
    };
    return createTaskResult(c, raw_snap, resolveTaskSeq(try parseSnap(c, raw_snap)));
}

fn taskDynamic(c: *Call, d: *const DynamicTool, raw: ?Value) ![]const u8 {
    const snap = try startDynamic(c, d, raw) orelse return textResult(c.a, c.err, true);
    return createTaskResult(c, snap, 1);
}

/// A strictly positive sequence > 1 derived only from persisted daemon state,
/// so each resolve gets a fresh task handle.
fn resolveTaskSeq(snap: res.Snapshot) i64 {
    var seq: i64 = @as(i64, @intCast(snap.attempts.len)) + 1;
    var done: i64 = 0;
    for (snap.nodes) |n| {
        if (std.mem.eql(u8, n.state, "done")) done += 1;
    }
    if (done + 1 > seq) seq = done + 1;
    return @max(seq, 2);
}

fn taskIdParam(c: *Call) ![]const u8 {
    const p = c.params orelse return c.rpcFail("taskId is required", .{});
    return strOf(p, "taskId");
}

/// A daemon error of a tasks/* method is a JSON-RPC error, not a tool result.
fn taskRpc(c: *Call, method: []const u8, params: anytype) ![]const u8 {
    return c.rpc(method, params) catch |e| return if (e == error.Tool) error.Rpc else e;
}

fn taskGet(c: *Call) ![]const u8 {
    const task_id = try taskIdParam(c);
    const t = try parseTaskId(c, task_id);
    return getTaskResult(c, task_id, try taskRpc(c, "dag.run.get", .{ .run_id = t.run_id }));
}

fn taskCancel(c: *Call) ![]const u8 {
    const task_id = try taskIdParam(c);
    const t = try parseTaskId(c, task_id);
    const reason = if (c.params) |p| strOf(p, "reason") else "";
    const raw = try taskRpc(c, "dag.run.cancel", .{ .run_id = t.run_id, .reason = reason });
    const snap = try parseSnap(c, raw);
    const extra = parseExtra(c.a, raw);
    const now = nowSec();
    var out: std.Io.Writer.Allocating = .init(c.a);
    const w = &out.writer;
    try w.writeAll("{\"taskId\":");
    try jsonString(w, task_id);
    try w.writeAll(",\"status\":\"cancelled\",\"statusMessage\":");
    try jsonString(w, firstNonEmpty(&.{ snap.run.@"error" orelse "", "cancelled" }));
    try w.writeAll(",\"createdAt\":");
    try writeTimestamp(w, snap.run.created_at, now);
    try w.writeAll(",\"lastUpdatedAt\":");
    try writeTimestamp(w, extra.run.updated_at orelse 0, now);
    try w.writeAll(",\"ttlMs\":null}");
    return out.written();
}

/// Optional input_required elicitation is disabled: an update only checks the run.
fn taskUpdate(c: *Call) ![]const u8 {
    const task_id = try taskIdParam(c);
    const t = try parseTaskId(c, task_id);
    const raw = try taskRpc(c, "dag.run.get", .{ .run_id = t.run_id });
    if (c.params) |p| if (objOf(p, "inputResponses")) |ir| if (ir.count() > 0)
        return c.rpcFail("task is not waiting for input_required elicitation; use flow_resolve for human gates", .{});
    return getTaskResult(c, task_id, raw);
}

pub const TaskId = struct { run_id: []const u8, seq: i64 };

fn parseTaskId(c: *Call, raw: []const u8) !TaskId {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    return splitTaskId(raw) catch |e| switch (e) {
        error.NoSeparator => c.rpcFail("invalid taskId \"{s}\": expected <run_id>:<seq>", .{t}),
        error.BadSeq => c.rpcFail("invalid taskId \"{s}\": expected <run_id>:<positive-int>", .{t}),
    };
}

/// "<run_id>:<seq>" with a positive integer seq (Go parseTaskID).
pub fn splitTaskId(raw: []const u8) error{ NoSeparator, BadSeq }!TaskId {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    const idx = std.mem.lastIndexOfScalar(u8, t, ':') orelse return error.NoSeparator;
    if (idx == 0 or idx >= t.len - 1) return error.NoSeparator;
    const run_id = std.mem.trim(u8, t[0..idx], " \t\r\n");
    const seq = std.fmt.parseInt(i64, std.mem.trim(u8, t[idx + 1 ..], " \t\r\n"), 10) catch return error.BadSeq;
    if (seq < 1 or run_id.len == 0) return error.BadSeq;
    return .{ .run_id = run_id, .seq = seq };
}

fn createTaskResult(c: *Call, raw: []const u8, seq: i64) ![]const u8 {
    const snap = try parseSnap(c, raw);
    const extra = parseExtra(c.a, raw);
    const p = try summarizeProgress(c.a, snap);
    const now = nowSec();
    var out: std.Io.Writer.Allocating = .init(c.a);
    const w = &out.writer;
    try w.writeAll("{\"resultType\":\"task\",\"taskId\":");
    try jsonString(w, try std.fmt.allocPrint(c.a, "{s}:{d}", .{ std.mem.trim(u8, snap.run.id, " \t\r\n"), @max(seq, 1) }));
    try w.writeAll(",\"status\":\"working\"");
    try statusMessage(w, p.msg);
    try w.writeAll(",\"createdAt\":");
    try writeTimestamp(w, snap.run.created_at, now);
    try w.writeAll(",\"lastUpdatedAt\":");
    try writeTimestamp(w, extra.run.updated_at orelse 0, now);
    try w.print(",\"ttlMs\":null,\"pollIntervalMs\":{d}}}", .{task_poll_interval_ms});
    return out.written();
}

fn statusMessage(w: *std.Io.Writer, msg: []const u8) !void {
    if (msg.len == 0) return;
    try w.writeAll(",\"statusMessage\":");
    try jsonString(w, msg);
}

/// Go buildGetTaskResult: "task" while the run works, "complete" with the
/// tool result once it ends or hands off at a timed-out human gate.
fn getTaskResult(c: *Call, task_id: []const u8, raw: []const u8) ![]const u8 {
    const snap = try parseSnap(c, raw);
    const extra = parseExtra(c.a, raw);
    const p = try summarizeProgress(c.a, snap);
    const now = nowSec();
    const st = std.mem.trim(u8, snap.run.state, " \t\r\n");
    const Kind = enum { working, completed, failed, cancelled };
    const kind: Kind = if (std.mem.eql(u8, st, "completed"))
        .completed
    else if (std.mem.eql(u8, st, "waiting_human") and humanGateTimedOut(snap, extra, now))
        .completed
    else if (std.mem.eql(u8, st, "failed") or std.mem.eql(u8, st, "interrupted"))
        .failed
    else if (std.mem.eql(u8, st, "cancelled"))
        .cancelled
    else
        .working;
    var out: std.Io.Writer.Allocating = .init(c.a);
    const w = &out.writer;
    try w.writeAll(if (kind == .working) "{\"resultType\":\"task\"" else "{\"resultType\":\"complete\"");
    try w.writeAll(",\"taskId\":");
    try jsonString(w, task_id);
    try w.writeAll(switch (kind) {
        .working => ",\"status\":\"working\"",
        .completed => ",\"status\":\"completed\"",
        .failed => ",\"status\":\"failed\"",
        .cancelled => ",\"status\":\"cancelled\"",
    });
    const run_err = snap.run.@"error" orelse "";
    try statusMessage(w, switch (kind) {
        .working, .completed => p.msg,
        .failed => firstNonEmpty(&.{ run_err, p.msg }),
        .cancelled => firstNonEmpty(&.{ run_err, "cancelled" }),
    });
    if (kind != .working) {
        try w.writeAll(",\"result\":");
        try w.writeAll(try textResult(c.a, try formatSnap(c, raw), kind == .failed));
    }
    try w.writeAll(",\"createdAt\":");
    try writeTimestamp(w, snap.run.created_at, now);
    try w.writeAll(",\"lastUpdatedAt\":");
    try writeTimestamp(w, extra.run.updated_at orelse 0, now);
    try w.writeAll(",\"ttlMs\":null");
    if (kind == .working) try w.print(",\"pollIntervalMs\":{d}", .{task_poll_interval_ms});
    try w.writeByte('}');
    return out.written();
}

/// True when the earliest open human gate has waited the run's human timeout
/// (0 means the default 300 s, a negative value means no limit).
fn humanGateTimedOut(snap: res.Snapshot, extra: Extra, now: i64) bool {
    var limit = extra.run.human_timeout_sec orelse 0;
    if (limit < 0) return false;
    if (limit == 0) limit = 300;
    var earliest: i64 = 0;
    for (snap.nodes) |n| {
        if (!std.mem.eql(u8, n.state, "waiting_human")) continue;
        const b = n.blocked_since orelse continue;
        if (earliest == 0 or b < earliest) earliest = b;
    }
    if (earliest == 0) return false;
    return now - earliest >= limit;
}

/// RFC 3339 UTC time of a unix second; the fallback when unix <= 0.
pub fn writeTimestamp(w: *std.Io.Writer, unix: i64, fallback: i64) !void {
    const t: u64 = @intCast(@max(if (unix > 0) unix else fallback, 0));
    const es: std.time.epoch.EpochSeconds = .{ .secs = t };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    try w.print("\"{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z\"", .{
        yd.year,
        md.month.numeric(),
        @as(u32, md.day_index) + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    });
}

// -- snapshots -----------------------------------------------------------------

/// Snapshot fields that the CLI result type does not carry.
const Extra = struct {
    timed_out: bool = false,
    run: struct {
        updated_at: ?i64 = null,
        human_timeout_sec: ?i64 = null,
    } = .{},
};

fn parseExtra(a: Allocator, raw: []const u8) Extra {
    return std.json.parseFromSliceLeaky(Extra, a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch .{};
}

fn parseSnap(c: *Call, raw: []const u8) !res.Snapshot {
    return res.parseSnapshot(c.a, raw) catch c.fail("invalid run snapshot from the daemon", .{});
}

fn isTerminal(state: []const u8) bool {
    for ([_][]const u8{ "completed", "failed", "cancelled", "interrupted" }) |s| {
        if (std.mem.eql(u8, s, state)) return true;
    }
    return false;
}

/// The result block of docs section 9.1 (Go FormatDAGRunResultText).
fn formatSnap(c: *Call, raw: []const u8) ![]const u8 {
    const o = try res.build(c.a, try parseSnap(c, raw));
    var out: std.Io.Writer.Allocating = .init(c.a);
    try res.writeText(&out.writer, o);
    return out.written();
}

/// Go externalFinalToolResult: a failed or interrupted run is a tool error.
fn finalResult(c: *Call, raw: []const u8) ![]const u8 {
    const st = (try parseSnap(c, raw)).run.state;
    const is_error = std.mem.eql(u8, st, "failed") or std.mem.eql(u8, st, "interrupted");
    return textResult(c.a, try formatSnap(c, raw), is_error);
}

pub const Progress = struct { pct: i64, msg: []const u8 };

/// Go summarizeDAGProgress: percent of nodes done or skipped, and the nodes
/// that wait for a person or that run.
pub fn summarizeProgress(a: Allocator, snap: res.Snapshot) !Progress {
    const wf = res.workflowOf(a, snap);
    const nodes = wf.nodes orelse &.{};
    var done: i64 = 0;
    var active: std.ArrayList([]const u8) = .empty;
    var waiting: std.ArrayList([]const u8) = .empty;
    for (snap.nodes) |ns| {
        const st = ns.state;
        if (std.mem.eql(u8, st, "done") or std.mem.eql(u8, st, "skipped")) {
            done += 1;
            continue;
        }
        const rn: model.Node = for (nodes) |n| {
            if (std.mem.eql(u8, n.id, ns.node_id)) break n;
        } else .{};
        const title = firstNonEmpty(&.{ rn.title, ns.node_id });
        if (std.mem.eql(u8, st, "running") or std.mem.eql(u8, st, "ready")) {
            const item = if (rn.max_loops > 1 and ns.iterations > 0)
                try std.fmt.allocPrint(a, "{s} {s} {d}/{d}", .{ ns.node_id, title, ns.iterations, rn.max_loops })
            else
                try std.fmt.allocPrint(a, "{s} {s}", .{ ns.node_id, title });
            try active.append(a, item);
        } else if (std.mem.eql(u8, st, "waiting_human")) {
            try waiting.append(a, try std.fmt.allocPrint(a, "waiting_human: {s} {s}", .{ ns.node_id, title }));
        }
    }
    const total: i64 = @intCast(snap.nodes.len);
    const pct: i64 = if (total > 0) std.math.clamp(@divTrunc(done * 100, total), 0, 100) else 0;
    const head = if (waiting.items.len > 0)
        try std.mem.join(a, ", ", waiting.items)
    else if (active.items.len > 0)
        try std.mem.join(a, ", ", active.items)
    else
        snap.run.state;
    return .{ .pct = pct, .msg = try std.fmt.allocPrint(a, "{s} \u{b7} {d}%", .{ head, pct }) };
}

// -- project packages ----------------------------------------------------------

/// A project package of dag.trust.list, with the facts of its files.
const Package = struct {
    path: []const u8 = "",
    /// "flow" or "node".
    kind: []const u8 = "",
    id: []const u8 = "",
    name: []const u8 = "",
    state: []const u8 = "",
    /// The package directory of <id>/flow.json and <id>/node.json, else "".
    dir: []const u8 = "",
    description: []const u8 = "",
    summary: []const u8 = "",
    mcp_tool: bool = false,
    properties: ?Value = null,

    fn trusted(p: Package) bool {
        return std.mem.eql(u8, p.state, "trusted");
    }
};

fn projectPackages(c: *Call, cwd: []const u8) ![]Package {
    const raw = try c.rpc("dag.trust.list", .{ .cwd = cwd });
    const L = struct { packages: []Package = &.{} };
    const l = std.json.parseFromSliceLeaky(L, c.a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return c.fail("dag.trust.list: invalid reply", .{});
    for (l.packages) |*p| {
        const base = std.fs.path.basename(p.path);
        if (std.mem.eql(u8, base, "flow.json") or std.mem.eql(u8, base, "node.json"))
            p.dir = std.fs.path.dirname(p.path) orelse "";
        if (p.id.len == 0) p.id = if (p.dir.len > 0) std.fs.path.basename(p.dir) else p.path;
        if (p.trusted()) readPackage(c.a, p);
    }
    return l.packages;
}

/// Reads the description and properties from the package JSON, and the
/// mcp_tool flag and summary from FLOW.md or NODE.md beside it.
fn readPackage(a: Allocator, p: *Package) void {
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    if (std.Io.Dir.cwd().readFileAlloc(io(), p.path, a, .limited(8 << 20))) |bytes| {
        if (std.mem.eql(u8, p.kind, "node")) {
            if (std.json.parseFromSliceLeaky(model.Plugin, a, bytes, opts)) |pl| {
                p.description = pl.description;
                p.properties = pl.properties;
                if (p.name.len == 0) p.name = pl.name;
            } else |_| {}
        } else if (std.json.parseFromSliceLeaky(model.Workflow, a, bytes, opts)) |wf| {
            p.description = wf.description;
            p.properties = wf.properties;
            if (p.name.len == 0) p.name = wf.name;
        } else |_| {}
    } else |_| {}
    if (p.dir.len == 0) return;
    const md_name = if (std.mem.eql(u8, p.kind, "node")) "NODE.md" else "FLOW.md";
    const md_path = std.fs.path.join(a, &.{ p.dir, md_name }) catch return;
    const md = std.Io.Dir.cwd().readFileAlloc(io(), md_path, a, .limited(1 << 20)) catch return;
    const doc = parseContract(a, md) catch return;
    p.mcp_tool = doc.mcp_tool;
    p.summary = doc.summary;
}

pub const Contract = struct { mcp_tool: bool = false, summary: []const u8 = "" };

/// Go ParseContractMarkdown: `mcp_tool` from the front matter, and the first
/// paragraph of the body (no headings, no code blocks) as the summary.
pub fn parseContract(a: Allocator, raw: []const u8) !Contract {
    const norm = try std.mem.replaceOwned(u8, a, raw, "\r\n", "\n");
    var out: Contract = .{};
    var body: []const u8 = norm;
    if (std.mem.startsWith(u8, norm, "---\n")) {
        const rest = norm[4..];
        var fm_end: ?usize = null;
        var pos: usize = 0;
        while (true) {
            const end = std.mem.indexOfScalarPos(u8, rest, pos, '\n') orelse rest.len;
            if (std.mem.eql(u8, std.mem.trim(u8, rest[pos..end], " \t\r"), "---")) {
                fm_end = pos;
                body = if (end < rest.len) rest[end + 1 ..] else "";
                break;
            }
            if (end >= rest.len) break;
            pos = end + 1;
        }
        if (fm_end) |fe| {
            var fit = std.mem.splitScalar(u8, rest[0..fe], '\n');
            while (fit.next()) |line| {
                if (line.len == 0 or line[0] == ' ' or line[0] == '\t') continue;
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "mcp_tool")) continue;
                const val = std.mem.trim(u8, std.mem.trim(u8, line[colon + 1 ..], " \t"), "\"'`");
                out.mcp_tool = std.ascii.eqlIgnoreCase(std.mem.trim(u8, val, " \t"), "true");
            }
        }
    }
    out.summary = try markdownSummary(a, body);
    return out;
}

fn markdownSummary(a: Allocator, body: []const u8) ![]const u8 {
    var in_code = false;
    var para: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, line, "```")) {
            in_code = !in_code;
            continue;
        }
        if (in_code) continue;
        if (line.len == 0 or line[0] == '#') {
            if (para.items.len > 0) break;
            continue;
        }
        try para.append(a, line);
    }
    return std.mem.trim(u8, try std.mem.join(a, " ", para.items), " \t");
}

/// Go buildDynamicToolInputSchema: goal (required), cwd, props, and one field
/// per declared property. Keys are sorted, as Go marshals a map.
fn dynamicSchema(a: Allocator, properties: ?Value, keys: *std.ArrayList([]const u8)) ![]const u8 {
    var entries: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    try entries.put(a, "goal", "{\"description\":\"Goal or task description\",\"type\":\"string\"}");
    try entries.put(a, "cwd", "{\"description\":\"Optional working directory (defaults to MCP server cwd)\",\"type\":\"string\"}");
    try entries.put(a, "props", "{\"additionalProperties\":{\"type\":\"string\"},\"description\":\"Optional additional workflow or node properties\",\"type\":\"object\"}");
    const items: []const Value = if (properties) |pv| (if (pv == .array) pv.array.items else &.{}) else &.{};
    for (items) |item| {
        if (item != .object) continue;
        const key = std.mem.trim(u8, strOf(item.object, "name"), " \t\r\n");
        if (key.len == 0 or std.mem.eql(u8, key, "goal") or std.mem.eql(u8, key, "cwd") or std.mem.eql(u8, key, "props")) continue;
        try keys.append(a, try a.dupe(u8, key));
        const def: []const u8 = if (item.object.get("default")) |d| switch (d) {
            .string => |s| std.mem.trim(u8, s, " \t\r\n"),
            .null => "",
            else => try sprint(a, d),
        } else "";
        const typ = try std.ascii.allocLowerString(a, std.mem.trim(u8, strOf(item.object, "type"), " \t\r\n"));
        const is_number = std.mem.eql(u8, typ, "number");
        const is_bool = std.mem.eql(u8, typ, "boolean");
        var out: std.Io.Writer.Allocating = .init(a);
        const w = &out.writer;
        try w.writeByte('{');
        if (is_number) {
            if (def.len > 0) if (std.fmt.parseFloat(f64, def)) |f| {
                try w.writeAll("\"default\":");
                try writeNumber(w, f);
                try w.writeByte(',');
            } else |_| {};
        } else if (is_bool) {
            if (parseGoBool(def)) |b| try w.print("\"default\":{s},", .{if (b) "true" else "false"});
        } else if (def.len > 0) {
            try w.writeAll("\"default\":");
            try jsonString(w, def);
            try w.writeByte(',');
        }
        try w.writeAll("\"description\":");
        try jsonString(w, firstNonEmpty(&.{ strOf(item.object, "label"), key }));
        try w.writeAll(if (is_number) ",\"type\":\"number\"}" else if (is_bool) ",\"type\":\"boolean\"}" else ",\"type\":\"string\"}");
        try entries.put(a, key, out.written());
    }
    const names = try a.dupe([]const u8, entries.keys());
    std.mem.sort([]const u8, names, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll("{\"properties\":{");
    for (names, 0..) |n, i| {
        if (i > 0) try w.writeByte(',');
        try jsonString(w, n);
        try w.writeByte(':');
        try w.writeAll(entries.get(n).?);
    }
    try w.writeAll("},\"required\":[\"goal\"],\"type\":\"object\"}");
    return out.written();
}

/// A JSON number: integral values without a fraction, like Go.
fn writeNumber(w: *std.Io.Writer, f: f64) !void {
    if (@floor(f) == f and @abs(f) < 1e15) return w.print("{d}", .{@as(i64, @intFromFloat(f))});
    try w.print("{d}", .{f});
}

/// Go strconv.ParseBool.
fn parseGoBool(s: []const u8) ?bool {
    for ([_][]const u8{ "1", "t", "T", "TRUE", "true", "True" }) |t| if (std.mem.eql(u8, s, t)) return true;
    for ([_][]const u8{ "0", "f", "F", "FALSE", "false", "False" }) |f| if (std.mem.eql(u8, s, f)) return false;
    return null;
}

pub fn validDynamicName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_dynamic_name_len) return false;
    for (name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-')) return false;
    return true;
}

/// Go truncateRunes: at most max code points, with "..." when cut.
pub fn truncateRunes(a: Allocator, s_in: []const u8, max: usize) ![]const u8 {
    const s = std.mem.trim(u8, try std.mem.replaceOwned(u8, a, s_in, "\r\n", "\n"), " \t\r\n");
    const view = std.unicode.Utf8View.init(s) catch return s[0..@min(s.len, max)];
    const keep = if (max <= 3) max else max - 3;
    var it = view.iterator();
    var count: usize = 0;
    var cut: usize = 0;
    while (it.nextCodepointSlice()) |_| {
        count += 1;
        if (count == keep) cut = it.i;
    }
    if (count <= max) return s;
    if (max <= 3) return s[0..cut];
    return std.fmt.allocPrint(a, "{s}...", .{std.mem.trim(u8, s[0..cut], " \t\r\n")});
}

// -- small helpers -------------------------------------------------------------

/// Go resolveExternalCwd: the override, else the server default, else the
/// process cwd, as an absolute path.
fn resolveCwd(a: Allocator, override: []const u8, fallback: []const u8) ![]const u8 {
    var cwd = std.mem.trim(u8, override, " \t\r\n");
    if (cwd.len == 0) cwd = std.mem.trim(u8, fallback, " \t\r\n");
    return args.absPath(a, cwd);
}

fn strOf(m: ObjectMap, key: []const u8) []const u8 {
    const v = m.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn objOf(m: ObjectMap, key: []const u8) ?ObjectMap {
    const v = m.get(key) orelse return null;
    return if (v == .object) v.object else null;
}

fn firstNonEmpty(vals: []const []const u8) []const u8 {
    for (vals) |v| {
        const t = std.mem.trim(u8, v, " \t\r\n");
        if (t.len > 0) return t;
    }
    return "";
}

fn oneLine(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    const end = std.mem.indexOfScalar(u8, t, '\n') orelse return t;
    return std.mem.trim(u8, t[0..end], " \t\r\n");
}

fn jsonString(w: *std.Io.Writer, s: []const u8) !void {
    try std.json.Stringify.encodeJsonString(s, .{}, w);
}

fn textResult(a: Allocator, text: []const u8, is_error: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll("{\"content\":[{\"type\":\"text\",\"text\":");
    try jsonString(w, text);
    try w.writeAll("}]");
    if (is_error) try w.writeAll(",\"isError\":true");
    try w.writeByte('}');
    return out.written();
}

// -- stdio ---------------------------------------------------------------------

/// True for the requests that run on their own thread, so a long flow_wait
/// does not block the next message.
fn isSlow(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "\"tools/call\"") != null or std.mem.indexOf(u8, line, "\"tasks/") != null;
}

fn replyLine(s: *Server, sink: *Sink, line: []const u8) void {
    const r = (s.handleLine(line) catch return) orelse return;
    defer s.a.free(r);
    sink.line(r);
}

fn worker(s: *Server, sink: *Sink, line: []u8) void {
    defer {
        s.a.free(line);
        _ = s.in_flight.fetchSub(1, .acq_rel);
    }
    replyLine(s, sink, line);
}

fn dispatchLine(s: *Server, sink: *Sink, line: []const u8) void {
    if (std.mem.trim(u8, line, " \t\r\n").len == 0) return;
    if (isSlow(line)) spawn: {
        const copy = s.a.dupe(u8, line) catch break :spawn;
        _ = s.in_flight.fetchAdd(1, .acq_rel);
        const t = std.Thread.spawn(.{}, worker, .{ s, sink, copy }) catch {
            _ = s.in_flight.fetchSub(1, .acq_rel);
            s.a.free(copy);
            break :spawn;
        };
        t.detach();
        return;
    }
    replyLine(s, sink, line);
}

/// Serves MCP over stdin and stdout until stdin ends, then waits for the
/// requests that still run.
pub fn serveStdio(a: Allocator, opts: Options) !void {
    var s = Server.init(a, opts);
    defer s.deinit();
    var out_buf: [64 * 1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io(), &out_buf);
    var sink: Sink = .{ .w = &out.interface };
    s.sink = &sink;
    s.loadDynamicTools();

    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(a);
    var chunk: [4096]u8 = undefined;
    const stdin = std.Io.File.stdin();
    while (true) {
        const n = stdin.readStreaming(io(), &.{&chunk}) catch break;
        if (n == 0) break;
        const data = chunk[0..n];
        var start: usize = 0;
        for (data, 0..) |ch, i| if (ch == '\n') {
            try line_buf.appendSlice(a, data[start..i]);
            dispatchLine(&s, &sink, line_buf.items);
            line_buf.clearRetainingCapacity();
            start = i + 1;
        };
        if (start < data.len) try line_buf.appendSlice(a, data[start..]);
    }
    if (line_buf.items.len > 0) dispatchLine(&s, &sink, line_buf.items);
    while (s.in_flight.load(.acquire) > 0) io().sleep(.fromMilliseconds(10), .awake) catch {};
}

/// `kephal mcp --external`: make sure that the daemon of data_dir runs (Go
/// EnsureDaemon), then serve. The caller pane comes from KEPHAL_PANE_ID.
pub fn run(a: Allocator, self_exe: []const u8, data_dir: []const u8) !void {
    var err_buf: [256]u8 = undefined;
    var err_w = std.Io.File.stderr().writerStreaming(io(), &err_buf);
    const ctx: cli.Ctx = .{ .a = a, .self_exe = self_exe, .data_dir = data_dir, .token = "", .thread_id = "", .args = &.{}, .out = &err_w.interface };
    args.ensureDaemon(&ctx);
    try serveStdio(a, .{ .data_dir = data_dir, .caller_pane_id = args.env("KEPHAL_PANE_ID") });
}

test {
    _ = @import("external_test.zig");
    _ = @import("external_e2e_test.zig");
}
