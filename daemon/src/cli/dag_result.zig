//! Run results for `kephal flow` and `kephal node`: the snapshot that the
//! daemon returns (core/rpc/dag.zig), the output of docs section 9.1 (text or
//! JSON), the exit code, and the wait loop over dag.run.wait.
const std = @import("std");
const args = @import("args.zig");
const model = @import("../dag/model.zig");
const Allocator = std.mem.Allocator;

pub const Run = struct {
    id: []const u8 = "",
    workflow_id: ?[]const u8 = null,
    workflow_name: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    goal: ?[]const u8 = null,
    snapshot_json: ?[]const u8 = null,
    state: []const u8 = "",
    terminal_ports_json: ?[]const u8 = null,
    summary: ?[]const u8 = null,
    run_dir: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    created_at: i64 = 0,
    ended_at: ?i64 = null,
};

pub const NodeState = struct {
    node_id: []const u8 = "",
    state: []const u8 = "",
    attempts: i64 = 0,
    iterations: i64 = 0,
    last_summary: ?[]const u8 = null,
    last_output_rel: ?[]const u8 = null,
    blocked_since: ?i64 = null,
};

pub const Attempt = struct {
    node_id: []const u8 = "",
    attempt: i64 = 0,
    iteration: i64 = 0,
    state: []const u8 = "",
    output_rel: ?[]const u8 = null,
    artifacts_json: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
};

pub const Snapshot = struct {
    /// A pending question to the caller (possible_timeout of an agent node).
    attention: ?Attention = null,
    run: Run = .{},
    nodes: []const NodeState = &.{},
    attempts: []const Attempt = &.{},
};

pub const Attention = struct {
    kind: []const u8 = "",
    node_id: []const u8 = "",
    attempt: i64 = 0,
    elapsed_sec: i64 = 0,
    soft_timeout_sec: i64 = 0,
    hint: []const u8 = "",
};

pub fn parseSnapshot(a: Allocator, raw: []const u8) !Snapshot {
    return std.json.parseFromSliceLeaky(Snapshot, a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

pub fn workflowOf(a: Allocator, snap: Snapshot) model.Workflow {
    const raw = snap.run.snapshot_json orelse return .{};
    return std.json.parseFromSliceLeaky(model.Workflow, a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch .{};
}

pub fn isActive(state: []const u8) bool {
    return eql(state, "running") or eql(state, "pending");
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn stringList(a: Allocator, raw: ?[]const u8) []const []const u8 {
    const r = raw orelse return &.{};
    return std.json.parseFromSliceLeaky([]const []const u8, a, r, .{ .allocate = .alloc_always }) catch &.{};
}

/// Exit code of section 9.1. `wait_ended`: the CLI stopped waiting (timeout or
/// signal) while the run was still active.
pub fn exitCode(a: Allocator, snap: Snapshot, wait_ended: bool) u8 {
    const st = snap.run.state;
    if (eql(st, "completed")) {
        const success = workflowOf(a, snap).success_ports orelse return args.exit_ok;
        if (success.len == 0) return args.exit_ok;
        const term = stringList(a, snap.run.terminal_ports_json);
        if (term.len == 0) return args.exit_negative;
        for (term) |t| {
            const ok = for (success) |s| {
                if (eql(s, t)) break true;
            } else false;
            if (!ok) return args.exit_negative;
        }
        return args.exit_ok;
    }
    if (eql(st, "waiting_human")) return args.exit_waiting;
    if (isActive(st)) return if (wait_ended) args.exit_waiting else args.exit_error;
    return args.exit_error;
}

/// The output of section 9.1. Empty fields are left out of the JSON.
pub const Output = struct {
    status: []const u8,
    run_id: []const u8,
    ports: ?[]const []const u8 = null,
    duration: ?[]const u8 = null,
    nodes_executed: ?i64 = null,
    retries: ?i64 = null,
    summary: ?[]const u8 = null,
    artifacts: ?[]const []const u8 = null,
    blocked_node: ?[]const u8 = null,
    available_ports: ?[]const []const u8 = null,
    active_nodes: ?[]const []const u8 = null,
    failed_node: ?[]const u8 = null,
    /// A node the caller cancelled after a possible timeout (section 7.2).
    cancelled_node: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    output: ?[]const u8 = null,
    resume_cmd: ?[]const u8 = null,
    details: ?[]const u8 = null,
};

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    const v = std.mem.trim(u8, s orelse return null, " \t\r\n");
    return if (v.len > 0) v else null;
}

fn nodeOf(wf: model.Workflow, id: []const u8) ?model.Node {
    for (wf.nodes orelse &.{}) |n| if (eql(n.id, id)) return n;
    return null;
}

fn label(a: Allocator, wf: model.Workflow, id: []const u8) ![]const u8 {
    const n = nodeOf(wf, id) orelse return id;
    if (n.title.len == 0) return id;
    return std.fmt.allocPrint(a, "{s} ({s})", .{ id, n.title });
}

/// `full` relative to `cwd` when it is under cwd, else `full`.
pub fn displayPath(a: Allocator, cwd: []const u8, full: []const u8) ![]const u8 {
    if (cwd.len > 0 and std.mem.startsWith(u8, full, cwd) and full.len > cwd.len and full[cwd.len] == std.fs.path.sep)
        return a.dupe(u8, full[cwd.len + 1 ..]);
    return full;
}

/// Go time.Duration style: "45s", "2m14s", "1h2m3s".
pub fn formatDuration(a: Allocator, secs: i64) ![]const u8 {
    if (secs <= 0) return "0s";
    const h = @divTrunc(secs, 3600);
    const m = @divTrunc(@mod(secs, 3600), 60);
    const s = @mod(secs, 60);
    if (h > 0) return std.fmt.allocPrint(a, "{d}h{d}m{d}s", .{ h, m, s });
    if (m > 0) return std.fmt.allocPrint(a, "{d}m{d}s", .{ m, s });
    return std.fmt.allocPrint(a, "{d}s", .{s});
}

pub fn build(a: Allocator, snap: Snapshot) !Output {
    const wf = workflowOf(a, snap);
    const r = snap.run;
    const cwd = r.cwd orelse "";
    const run_dir = r.run_dir orelse "";
    var out: Output = .{ .status = r.state, .run_id = r.id };
    if (eql(r.state, "completed")) {
        out.ports = stringList(a, r.terminal_ports_json);
        var executed: i64 = 0;
        for (snap.nodes) |n| if (n.attempts > 0) {
            executed += 1;
        };
        out.nodes_executed = executed;
        out.retries = retries(a, snap);
        const end = r.ended_at orelse std.Io.Clock.real.now(args.io()).toSeconds();
        out.duration = try formatDuration(a, end - r.created_at);
        out.summary = nonEmpty(r.summary);
        var arts: std.ArrayList([]const u8) = .empty;
        for (snap.attempts) |x| if (eql(x.state, "done")) for (stringList(a, x.artifacts_json)) |p| {
            const shown = if (std.fs.path.isAbsolute(p) or run_dir.len == 0) p else try displayPath(a, cwd, try std.fs.path.join(a, &.{ run_dir, p }));
            for (arts.items) |have| {
                if (eql(have, shown)) break;
            } else try arts.append(a, shown);
        };
        if (arts.items.len > 0) out.artifacts = arts.items;
    } else if (eql(r.state, "waiting_human")) {
        for (snap.nodes) |n| if (eql(n.state, "waiting_human")) {
            out.blocked_node = try label(a, wf, n.node_id);
            const ports = if (nodeOf(wf, n.node_id)) |nd| model.outputsOf(nd) else &.{};
            if (ports.len > 0) out.available_ports = ports;
            out.summary = nonEmpty(n.last_summary);
            const hint = if (ports.len > 0) try std.fmt.allocPrint(a, "<{s}>", .{try std.mem.join(a, "|", ports)}) else "<port>";
            out.resume_cmd = try std.fmt.allocPrint(a, "kephal flow resolve {s} {s} --port {s} --wait", .{ r.id, n.node_id, hint });
            break;
        };
        if (out.resume_cmd == null) out.resume_cmd = try std.fmt.allocPrint(a, "kephal flow resolve {s} --port <port> --wait", .{r.id});
        if (run_dir.len > 0) out.details = try displayPath(a, cwd, run_dir);
    } else if (isActive(r.state)) {
        out.status = "running";
        var active: std.ArrayList([]const u8) = .empty;
        for (snap.nodes) |n| if (eql(n.state, "running") or eql(n.state, "ready")) {
            const nd = nodeOf(wf, n.node_id);
            const max_loops = if (nd) |x| x.max_loops else 0;
            const l = try label(a, wf, n.node_id);
            try active.append(a, if (max_loops > 0 and n.iterations > 0)
                try std.fmt.allocPrint(a, "{s}, iteration {d}/{d}", .{ l, n.iterations, max_loops })
            else
                l);
        };
        if (active.items.len > 0) out.active_nodes = active.items;
        out.resume_cmd = try std.fmt.allocPrint(a, "kephal flow wait {s}", .{r.id});
    } else {
        out.@"error" = nonEmpty(r.@"error");
        // Report a failed node first. Else report a cancelled node.
        var pick: ?usize = null;
        for (snap.nodes, 0..) |n, i| if (eql(n.state, "failed") or eql(n.state, "interrupted")) {
            pick = i;
            break;
        };
        if (pick == null) for (snap.nodes, 0..) |n, i| if (eql(n.state, "cancelled")) {
            pick = i;
            break;
        };
        if (pick) |pi| {
            const n = snap.nodes[pi];
            if (eql(n.state, "cancelled"))
                out.cancelled_node = try label(a, wf, n.node_id)
            else
                out.failed_node = try label(a, wf, n.node_id);
            out.summary = nonEmpty(n.last_summary);
            if (nonEmpty(n.last_output_rel)) |rel| if (run_dir.len > 0) {
                out.output = try displayPath(a, cwd, try std.fs.path.join(a, &.{ run_dir, rel }));
            };
            if (out.@"error" == null) {
                var i = snap.attempts.len;
                while (i > 0) : (i -= 1) if (eql(snap.attempts[i - 1].node_id, n.node_id)) {
                    out.@"error" = nonEmpty(snap.attempts[i - 1].@"error");
                    break;
                };
            }
        }
        if (eql(r.state, "interrupted")) {
            out.resume_cmd = try std.fmt.allocPrint(a, "kephal flow resume {s} --retry-interrupted --wait", .{r.id});
        } else if (eql(r.state, "failed")) {
            out.resume_cmd = try std.fmt.allocPrint(a, "kephal flow resume {s} --retry-failed --wait", .{r.id});
        }
    }
    return out;
}

/// Attempts beyond the first for each (node, iteration).
fn retries(a: Allocator, snap: Snapshot) i64 {
    var seen: std.StringHashMapUnmanaged(i64) = .empty;
    var n: i64 = 0;
    for (snap.attempts) |x| {
        const key = std.fmt.allocPrint(a, "{s}#{d}", .{ x.node_id, @max(x.iteration, 1) }) catch continue;
        const gop = seen.getOrPut(a, key) catch continue;
        if (gop.found_existing) n += 1 else gop.value_ptr.* = 1;
    }
    return n;
}

pub fn writeText(w: *std.Io.Writer, o: Output) !void {
    try w.print("status: {s}\nrun_id: {s}\n", .{ o.status, o.run_id });
    if (o.ports) |p| if (p.len > 0) try w.print("ports: {s}\n", .{try joinAlloc(p)});
    if (o.duration) |d| try w.print("duration: {s} (nodes: {d} executed, {d} {s})\n", .{ d, o.nodes_executed orelse 0, o.retries orelse 0, if ((o.retries orelse 0) == 1) "retry" else "retries" });
    if (o.blocked_node) |b| try w.print("blocked_node: {s}\n", .{b});
    if (o.available_ports) |p| try w.print("available_ports: [{s}]\n", .{try joinAlloc(p)});
    if (o.active_nodes) |p| try w.print("active_nodes: {s}\n", .{try joinAlloc(p)});
    if (o.failed_node) |f| try w.print("failed_node: {s}\n", .{f});
    if (o.cancelled_node) |f| try w.print("cancelled_node: {s}\n", .{f});
    if (o.@"error") |e| try w.print("error: {s}\n", .{e});
    if (o.summary) |s| {
        try w.writeAll("summary: |\n");
        var it = std.mem.splitScalar(u8, s, '\n');
        while (it.next()) |line| try w.print("  {s}\n", .{std.mem.trimEnd(u8, line, "\r")});
    }
    if (o.artifacts) |arts| {
        try w.writeAll("artifacts:\n");
        for (arts) |x| try w.print("  - {s}\n", .{x});
    }
    if (o.output) |x| try w.print("output: {s}\n", .{x});
    if (o.resume_cmd) |x| try w.print("resume_cmd: {s}\n", .{x});
    if (o.details) |x| try w.print("details: {s}\n", .{x});
}

var join_buf: [4096]u8 = undefined;

fn joinAlloc(items: []const []const u8) ![]const u8 {
    var fba = std.heap.FixedBufferAllocator.init(&join_buf);
    return std.mem.join(fba.allocator(), ", ", items);
}

pub fn writeJson(w: *std.Io.Writer, value: anytype) !void {
    try std.json.Stringify.value(value, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, w);
    try w.writeAll("\n");
}

/// Print the result and return its exit code.
pub fn render(c: *args.Call, raw: []const u8, wait_ended: bool, json: bool) !u8 {
    const snap = try parseSnapshot(c.a, raw);
    var out = try build(c.a, snap);
    if (wait_ended and isActive(snap.run.state)) out.status = "running";
    if (json) try writeJson(c.out, out) else try writeText(c.out, out);
    try c.out.flush();
    return exitCode(c.a, snap, wait_ended);
}

/// Wait for the run and print its result (section 9.1). The wait ends when
/// the run ends, when a human gate waited longer than the human timeout,
/// when the wait timeout passes, or on SIGINT/SIGTERM/SIGHUP. The run goes on
/// in the daemon in every case except its end.
pub fn waitAndRender(c: *args.Call, run_id: []const u8, t: args.Timeouts, json: bool) !u8 {
    args.catchSignals();
    const io = args.io();
    const start = std.Io.Clock.awake.now(io).toMilliseconds();
    const progress = args.isTty(std.Io.File.stderr());
    var last: std.StringHashMapUnmanaged([]const u8) = .empty;
    var raw: []u8 = try c.rpc("dag.run.get", .{ .run_id = run_id });
    while (true) {
        const snap = try parseSnapshot(c.a, raw);
        if (progress) try reportProgress(c, &last, snap);
        const st = snap.run.state;
        if (!isActive(st) and !eql(st, "waiting_human")) return render(c, raw, false, json);
        // An agent node ran past its soft timeout: hand off to the caller (exit 2).
        if (snap.attention) |att| {
            try c.err.print("attention: {s}\nconfirm: kephal flow confirm-timeout {s} {s} --action <continue|cancel>\n", .{ att.hint, snap.run.id, att.node_id });
            try c.err.flush();
            return render(c, raw, true, json);
        }
        if (eql(st, "waiting_human")) {
            if (t.human_sec == 0) return render(c, raw, false, json);
            if (t.human_sec > 0) {
                var earliest: ?i64 = null;
                for (snap.nodes) |n| if (eql(n.state, "waiting_human")) if (n.blocked_since) |b| {
                    if (earliest == null or b < earliest.?) earliest = b;
                };
                if (earliest) |e| if (std.Io.Clock.real.now(io).toSeconds() >= e + t.human_sec) return render(c, raw, false, json);
            }
        }
        const now = std.Io.Clock.awake.now(io).toMilliseconds();
        if (args.interrupted.load(.acquire)) return render(c, raw, true, json);
        if (t.wait_ms > 0 and now - start >= t.wait_ms) return render(c, raw, true, json);
        // Short chunks keep the wait responsive to signals.
        var chunk: i64 = 1000;
        if (t.wait_ms > 0) chunk = @min(chunk, @max(1, t.wait_ms - (now - start)));
        raw = try c.rpc("dag.run.wait", .{ .run_id = run_id, .wait_ms = chunk, .human_timeout_sec = if (t.human_sec == 0) @as(i64, 0) else -1 });
    }
}

/// One stderr line per node state change (only when stderr is a terminal).
fn reportProgress(c: *args.Call, last: *std.StringHashMapUnmanaged([]const u8), snap: Snapshot) !void {
    for (snap.nodes) |n| {
        const prev = last.get(n.node_id);
        if (prev != null and eql(prev.?, n.state)) continue;
        if (prev == null and eql(n.state, "pending")) {
            try last.put(c.a, n.node_id, n.state);
            continue;
        }
        try last.put(c.a, n.node_id, n.state);
        try c.err.print("[{s}] {s}: {s}\n", .{ snap.run.id, n.node_id, n.state });
    }
    try c.err.flush();
}

test "exit codes follow section 9.1" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wf = "{\"success_ports\":[\"merged\"]}";
    try std.testing.expectEqual(args.exit_ok, exitCode(a, .{ .run = .{ .state = "completed", .snapshot_json = wf, .terminal_ports_json = "[\"merged\"]" } }, false));
    try std.testing.expectEqual(args.exit_negative, exitCode(a, .{ .run = .{ .state = "completed", .snapshot_json = wf, .terminal_ports_json = "[\"rejected\"]" } }, false));
    try std.testing.expectEqual(args.exit_ok, exitCode(a, .{ .run = .{ .state = "completed", .snapshot_json = "{}" } }, false));
    try std.testing.expectEqual(args.exit_waiting, exitCode(a, .{ .run = .{ .state = "waiting_human" } }, false));
    try std.testing.expectEqual(args.exit_waiting, exitCode(a, .{ .run = .{ .state = "running" } }, true));
    try std.testing.expectEqual(args.exit_error, exitCode(a, .{ .run = .{ .state = "failed" } }, false));
    try std.testing.expectEqual(args.exit_error, exitCode(a, .{ .run = .{ .state = "cancelled" } }, false));
    try std.testing.expectEqualStrings("2m14s", try formatDuration(a, 134));
    try std.testing.expectEqualStrings("0s", try formatDuration(a, 0));
}

test "a run with a node cancelled after a possible timeout names that node" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw =
        \\{"run":{"id":"r1","state":"cancelled","error":"node a: cancelled after possible timeout","snapshot_json":"{}"},
        \\ "nodes":[{"node_id":"a","state":"cancelled"},{"node_id":"b","state":"cancelled"},{"node_id":"c","state":"done"}],"attempts":[]}
    ;
    const out = try build(a, try parseSnapshot(a, raw));
    try std.testing.expectEqualStrings("a", out.cancelled_node.?);
    try std.testing.expect(out.failed_node == null);
    try std.testing.expect(out.resume_cmd == null);
    try std.testing.expectEqualStrings("node a: cancelled after possible timeout", out.@"error".?);
    // A failed node elsewhere wins: the run failed.
    const raw2 =
        \\{"run":{"id":"r2","state":"failed","error":"","snapshot_json":"{}"},
        \\ "nodes":[{"node_id":"a","state":"cancelled"},{"node_id":"c","state":"failed"}],"attempts":[]}
    ;
    const out2 = try build(a, try parseSnapshot(a, raw2));
    try std.testing.expectEqualStrings("c", out2.failed_node.?);
    try std.testing.expect(out2.cancelled_node == null);
}
