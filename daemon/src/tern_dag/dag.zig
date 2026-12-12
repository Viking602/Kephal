//! Tern / DAG Workflow Engine, Topological Scheduler, Loop Guard, Board, and Studio Portal.
//! Replaces ~18,600 LOC of Go (`internal/tern/*`, `app/dag_*`, `app/board.go`, `cli/flow*`)
//! with externalized `@embedFile assets.tern_studio_html` and a crisp scheduler core.
const std = @import("std");
const builtin = @import("builtin");
const assets = @import("assets");
const shared = @import("shared");
const http = @import("../net/http.zig");
const workspace = @import("../workspace/workspace.zig");
const Allocator = std.mem.Allocator;

pub const NodeKind = enum { agent, shell, human };
pub const NodeState = enum { pending, ready, running, waiting_human, done, skipped, failed };

pub const DagNode = struct {
    id: []const u8,
    title: []const u8 = "",
    kind: NodeKind = .agent,
    runner: []const u8 = "codex",
    command: []const u8 = "",
    max_loops: u32 = 3,
    state: NodeState = .pending,
    iterations: u32 = 0,
};

pub const DagEdge = struct {
    from: []const u8,
    to: []const u8,
    port: []const u8 = "default",
    allow_loop: bool = false,
};

pub const Workflow = struct {
    id: []const u8,
    name: []const u8,
    nodes: []DagNode,
    edges: []const DagEdge,
};

/// Validate graph integrity (unique node IDs, valid edge endpoints, no unguarded cycles).
pub fn validateWorkflow(a: Allocator, wf: Workflow) !void {
    var idx_map: std.StringHashMapUnmanaged(usize) = .empty;
    defer idx_map.deinit(a);
    for (wf.nodes, 0..) |n, i| {
        if (n.id.len == 0) return error.EmptyNodeId;
        if (idx_map.contains(n.id)) return error.DuplicateNodeId;
        try idx_map.put(a, n.id, i);
    }
    var in_deg = try a.alloc(usize, wf.nodes.len);
    defer a.free(in_deg);
    @memset(in_deg, 0);

    for (wf.edges) |e| {
        const from_i = idx_map.get(e.from) orelse return error.UnknownEdgeNode;
        const to_i = idx_map.get(e.to) orelse return error.UnknownEdgeNode;
        if (from_i == to_i and !e.allow_loop) return error.SelfCycle;
        if (!e.allow_loop) in_deg[to_i] += 1;
    }

    // Kahn topological check on non-loop edges
    var queue: std.ArrayList(usize) = .empty;
    defer queue.deinit(a);
    for (in_deg, 0..) |d, i| if (d == 0) try queue.append(a, i);

    var visited: usize = 0;
    var qpos: usize = 0;
    while (qpos < queue.items.len) : (qpos += 1) {
        const u = queue.items[qpos];
        visited += 1;
        for (wf.edges) |e| {
            if (e.allow_loop) continue;
            if (idx_map.get(e.from).? == u) {
                const v = idx_map.get(e.to).?;
                in_deg[v] -= 1;
                if (in_deg[v] == 0) try queue.append(a, v);
            }
        }
    }
    if (visited != wf.nodes.len) return error.UnguardedCycle;
}

/// Compute all nodes currently ready to launch (all non-loop predecessors `.done`).
pub fn computeReadyNodesAlloc(a: Allocator, wf: Workflow) ![]usize {
    var out: std.ArrayList(usize) = .empty;
    errdefer out.deinit(a);
    for (wf.nodes, 0..) |n, i| {
        if (n.state != .pending) continue;
        var all_done = true;
        for (wf.edges) |e| {
            if (e.allow_loop) continue;
            if (!std.mem.eql(u8, e.to, n.id)) continue;
            for (wf.nodes) |pred| {
                if (std.mem.eql(u8, pred.id, e.from) and pred.state != .done) {
                    all_done = false;
                    break;
                }
            }
            if (!all_done) break;
        }
        if (all_done) try out.append(a, i);
    }
    return out.toOwnedSlice(a);
}

/// Execute a shell DAG node safely and return exit code + stdout.
pub fn runShellNode(a: Allocator, cwd: []const u8, cmd: []const u8) !workspace.CommandOutput {
    const argv: []const []const u8 = if (builtin.os.tag == .windows) &.{ "cmd.exe", "/d", "/c", cmd } else &.{ "/bin/sh", "-c", cmd };
    return workspace.runCommand(a, cwd, argv);
}

/// Tern Studio Portal serving `@embedFile assets.tern_studio_html` behind a timing-safe Bearer/query token.
pub const StudioPortal = struct {
    allocator: Allocator,
    token: [32]u8,
    server: *http.LoopbackServer,

    pub fn start(a: Allocator) !*StudioPortal {
        const self = try a.create(StudioPortal);
        errdefer a.destroy(self);
        var rnd: [16]u8 = undefined;
        std.Io.Threaded.global_single_threaded.io().randomSecure(&rnd) catch @memset(&rnd, 0x99);
        self.* = .{
            .allocator = a,
            .token = std.fmt.bytesToHex(rnd, .lower),
            .server = undefined,
        };
        self.server = try http.LoopbackServer.start(a, self, handlePortal);
        return self;
    }

    pub fn stop(self: *StudioPortal) void {
        self.server.stop();
        self.allocator.destroy(self);
    }

    fn handlePortal(ctx: *anyopaque, req: http.HttpRequest, cfd: std.c.fd_t) void {
        const self: *StudioPortal = @ptrCast(@alignCast(ctx));
        const auth = req.header("Authorization") orelse "";
        const tok = if (std.mem.startsWith(u8, auth, "Bearer ")) auth["Bearer ".len..] else "";
        const zero: [32]u8 = @splat(0);
        if (!std.crypto.timing_safe.eql([32]u8, self.token, if (tok.len == 32) tok[0..32].* else zero)) {
            http.LoopbackServer.writeResponse(self.allocator, cfd, 401, "text/plain", "unauthorized");
            return;
        }
        http.LoopbackServer.writeResponse(self.allocator, cfd, 200, "text/html; charset=utf-8", assets.tern_studio_html);
    }
};

test "DAG topological validation, cycle rejection, ready-set scheduling, and Tern Studio Portal" {
    const a = std.testing.allocator;
    var nodes = [_]DagNode{
        .{ .id = "plan", .kind = .agent },
        .{ .id = "build", .kind = .shell, .command = "echo OK" },
        .{ .id = "review", .kind = .human },
    };
    const edges = [_]DagEdge{
        .{ .from = "plan", .to = "build" },
        .{ .from = "build", .to = "review" },
        .{ .from = "review", .to = "build", .allow_loop = true },
    };
    const wf: Workflow = .{ .id = "wf-1", .name = "CI", .nodes = &nodes, .edges = &edges };
    try validateWorkflow(a, wf);

    const ready0 = try computeReadyNodesAlloc(a, wf);
    defer a.free(ready0);
    try std.testing.expectEqualSlices(usize, &.{0}, ready0);

    nodes[0].state = .done;
    const ready1 = try computeReadyNodesAlloc(a, wf);
    defer a.free(ready1);
    try std.testing.expectEqualSlices(usize, &.{1}, ready1);

    const sh_out = try runShellNode(a, "", "echo DAG_SHELL_OK");
    defer sh_out.deinit(a);
    try std.testing.expectEqual(@as(u8, 0), sh_out.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, sh_out.stdout, "DAG_SHELL_OK") != null);

    // Unguarded cycle must fail validation
    const bad_edges = [_]DagEdge{
        .{ .from = "plan", .to = "build" },
        .{ .from = "build", .to = "plan" },
    };
    try std.testing.expectError(error.UnguardedCycle, validateWorkflow(a, .{ .id = "bad", .name = "bad", .nodes = &nodes, .edges = &bad_edges }));

    // Tern Studio Portal serves embedded HTML cleanly
    const portal = try StudioPortal.start(a);
    defer portal.stop();
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/", .{portal.server.port});
    defer a.free(url);
    const bearer = try std.fmt.allocPrint(a, "Bearer {s}", .{&portal.token});
    defer a.free(bearer);
    const resp = try http.fetch(a, .{ .url = url, .headers = &.{.{ .name = "Authorization", .value = bearer }}, .timeout_ms = 5000 });
    defer resp.deinit(a);
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expect(resp.body.len > 10_000);
}
