//! Pure DAG run scheduler: no IO, no clock, no locks.
//!
//! A run is a state machine over its nodes. Every change goes through one
//! method of `Sched`; a method that does not apply to the current state
//! returns error.InvalidTransition and changes nothing. The engine persists
//! the result after each call.
//!
//! Run states:  pending -> running <-> waiting_human -> completed
//!              running/waiting_human -> failed | cancelled | interrupted
//!              interrupted -> running (resume) ; failed -> running (resume, retries failed nodes)
//! Node states: pending -> ready -> running|waiting_human -> done | failed | interrupted | cancelled
//!              pending -> skipped (no activated input edge)
const std = @import("std");
const model = @import("model.zig");

pub const RunState = enum {
    pending,
    running,
    waiting_human,
    completed,
    failed,
    cancelled,
    interrupted,

    /// A terminal run never changes again. Interrupted is not terminal: resume continues it.
    pub fn isTerminal(s: RunState) bool {
        return s == .completed or s == .failed or s == .cancelled;
    }
    pub fn isActive(s: RunState) bool {
        return s == .pending or s == .running or s == .waiting_human;
    }
};

pub const NodeState = enum { pending, ready, running, waiting_human, done, skipped, failed, interrupted, cancelled };

pub const Edge = struct {
    from: usize,
    to: usize,
    /// "" matches every selected port.
    port: []const u8,
    back: bool,
};

/// Index view of a workflow. Slices point into the workflow and its arena.
pub const Graph = struct {
    ids: []const []const u8,
    exec: []const model.Exec,
    outputs: []const []const []const u8,
    join_any: []const bool,
    max_loops: []const u32,
    edges: []const Edge,

    pub fn len(g: Graph) usize {
        return g.ids.len;
    }

    pub fn indexOf(g: Graph, id: []const u8) ?usize {
        for (g.ids, 0..) |x, i| if (std.mem.eql(u8, x, id)) return i;
        return null;
    }

    /// Build the index view. Errors name the first defect found.
    pub fn build(a: std.mem.Allocator, wf: model.Workflow) !Graph {
        const nodes = wf.nodes orelse &.{};
        if (nodes.len == 0) return error.EmptyWorkflow;
        const ids = try a.alloc([]const u8, nodes.len);
        const exec = try a.alloc(model.Exec, nodes.len);
        const outs = try a.alloc([]const []const u8, nodes.len);
        const join_any = try a.alloc(bool, nodes.len);
        const max_loops = try a.alloc(u32, nodes.len);
        for (nodes, 0..) |n, i| {
            if (n.id.len == 0) return error.EmptyNodeId;
            for (ids[0..i]) |prev| if (std.mem.eql(u8, prev, n.id)) return error.DuplicateNodeId;
            ids[i] = n.id;
            exec[i] = model.execOf(n);
            outs[i] = model.outputsOf(n);
            join_any[i] = std.ascii.eqlIgnoreCase(n.join, "any");
            max_loops[i] = if (n.max_loops > 0) @intCast(@min(n.max_loops, 1000)) else 3;
        }
        const src_edges = wf.edges orelse &.{};
        const edges = try a.alloc(Edge, src_edges.len);
        const g0: Graph = .{ .ids = ids, .exec = exec, .outputs = outs, .join_any = join_any, .max_loops = max_loops, .edges = &.{} };
        for (src_edges, 0..) |e, i| {
            const f = g0.indexOf(e.from) orelse return error.UnknownEdgeNode;
            const t = g0.indexOf(e.to) orelse return error.UnknownEdgeNode;
            if (f == t and !e.backEdge) return error.SelfCycle;
            const port = if (std.mem.eql(u8, e.fromPort, "default")) "" else e.fromPort;
            if (port.len > 0 and outs[f].len > 0 and !contains(outs[f], port)) return error.UnknownEdgePort;
            edges[i] = .{ .from = f, .to = t, .port = port, .back = e.backEdge };
        }
        var g = g0;
        g.edges = edges;
        try g.checkAcyclic(a);
        return g;
    }

    /// Kahn check over forward edges: a cycle must be marked as a back edge.
    fn checkAcyclic(g: Graph, a: std.mem.Allocator) !void {
        const deg = try a.alloc(usize, g.len());
        defer a.free(deg);
        @memset(deg, 0);
        for (g.edges) |e| if (!e.back) {
            deg[e.to] += 1;
        };
        var queue: std.ArrayList(usize) = .empty;
        defer queue.deinit(a);
        for (deg, 0..) |d, i| if (d == 0) try queue.append(a, i);
        var seen: usize = 0;
        var qi: usize = 0;
        while (qi < queue.items.len) : (qi += 1) {
            const u = queue.items[qi];
            seen += 1;
            for (g.edges) |e| if (!e.back and e.from == u) {
                deg[e.to] -= 1;
                if (deg[e.to] == 0) try queue.append(a, e.to);
            };
        }
        if (seen != g.len()) return error.UnguardedCycle;
    }

    fn hasForwardInput(g: Graph, i: usize) bool {
        for (g.edges) |e| if (!e.back and e.to == i) return true;
        return false;
    }
};

pub fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

pub const NodeRun = struct {
    state: NodeState = .pending,
    /// The caller cancelled this node for good (confirm_timeout "cancel"). A
    /// resume does not run it again; it never takes a failure route.
    final_cancel: bool = false,
    attempts: u32 = 0,
    iterations: u32 = 0,
    /// Selected output port of the last finished attempt. Points into Graph.outputs
    /// (or is "" when the node declares no outputs).
    port: ?[]const u8 = null,
};

pub const Sched = struct {
    g: *const Graph,
    nodes: []NodeRun,
    state: RunState = .pending,
    /// Short machine code of the failure ("node_failed", "loop_limit_exceeded", "auth_expired", ...).
    error_code: []const u8 = "",

    pub fn start(s: *Sched) !void {
        if (s.state != .pending) return error.InvalidTransition;
        s.state = .running;
        for (s.nodes, 0..) |*n, i| if (n.state == .pending and !s.g.hasForwardInput(i)) {
            n.state = .ready;
        };
        s.propagate();
        s.settle();
    }

    /// Move every ready node to running (or waiting_human for gates) and
    /// return their indices in template order. The caller starts the work.
    pub fn dispatch(s: *Sched, a: std.mem.Allocator) ![]usize {
        var out: std.ArrayList(usize) = .empty;
        errdefer out.deinit(a);
        if (s.state != .running and s.state != .waiting_human) return out.toOwnedSlice(a);
        for (s.nodes, 0..) |*n, i| if (n.state == .ready) {
            n.attempts += 1;
            n.iterations += 1;
            n.state = if (s.g.exec[i] == .human) .waiting_human else .running;
            try out.append(a, i);
        };
        s.settle();
        return out.toOwnedSlice(a);
    }

    /// A node finished and selected `port` ("" when it declares no outputs).
    pub fn finish(s: *Sched, i: usize, port: []const u8) !void {
        if (!s.state.isActive()) return error.InvalidTransition;
        const n = &s.nodes[i];
        if (n.state != .running and n.state != .waiting_human) return error.InvalidTransition;
        const outs = s.g.outputs[i];
        var selected: []const u8 = "";
        if (outs.len > 0) {
            const p = if (port.len == 0) outs[0] else port;
            selected = for (outs) |o| {
                if (std.mem.eql(u8, o, p)) break o;
            } else return error.InvalidPort;
        }
        n.state = .done;
        n.port = selected;
        if (s.loopBack(i, selected)) |code| {
            s.state = .failed;
            s.error_code = code;
            return;
        }
        s.propagate();
        s.settle();
    }

    pub fn fail(s: *Sched, i: usize, code: []const u8) !void {
        if (!s.state.isActive()) return error.InvalidTransition;
        const n = &s.nodes[i];
        if (n.state != .running and n.state != .waiting_human) return error.InvalidTransition;
        n.state = .failed;
        s.state = .failed;
        s.error_code = code;
        s.stopOthers(.cancelled);
    }

    /// Park the run: the node lost something it cannot recover alone (login,
    /// daemon shutdown). Resume runs the interrupted nodes again.
    pub fn interrupt(s: *Sched, i: ?usize, code: []const u8) !void {
        if (!s.state.isActive() and s.state != .interrupted) return error.InvalidTransition;
        if (i) |idx| {
            const n = &s.nodes[idx];
            if (n.state == .running) n.state = .interrupted;
        }
        if (s.state != .interrupted) {
            s.state = .interrupted;
            s.error_code = code;
        }
        s.stopOthers(.interrupted);
    }

    pub fn cancel(s: *Sched) !void {
        if (s.state.isTerminal()) return error.InvalidTransition;
        s.state = .cancelled;
        s.error_code = "cancelled";
        for (s.nodes) |*n| switch (n.state) {
            .pending, .ready, .running, .waiting_human, .interrupted => n.state = .cancelled,
            else => {},
        };
    }

    /// Cancel one running node for good (the caller confirmed "cancel" after a
    /// possible timeout). It is not a failure: the run keeps running its other
    /// branches; nodes that depend on it are cancelled too. When nothing else
    /// runs, the run ends "cancelled" (a failed node elsewhere keeps "failed").
    pub fn cancelNode(s: *Sched, i: usize) !void {
        if (!s.state.isActive()) return error.InvalidTransition;
        const n = &s.nodes[i];
        if (n.state != .running) return error.InvalidTransition;
        n.state = .cancelled;
        n.final_cancel = true;
        s.propagate();
        s.settle();
    }

    /// Continue an interrupted run, or retry the failed nodes of a failed run.
    pub fn resumeRun(s: *Sched) !void {
        switch (s.state) {
            .interrupted, .failed => {},
            else => return error.InvalidTransition,
        }
        for (s.nodes) |*n| switch (n.state) {
            .interrupted, .failed => n.state = .ready,
            // A node the caller cancelled for good stays cancelled; its
            // dependents go back to pending and propagate cancels them again.
            .cancelled => if (!n.final_cancel) {
                n.state = .pending;
            },
            else => {},
        };
        s.state = .running;
        s.error_code = "";
        s.propagate();
        s.settle();
    }

    /// Nodes still running when the run stops: running work is stopped by the engine.
    fn stopOthers(s: *Sched, to: NodeState) void {
        for (s.nodes) |*n| if (n.state == .running or n.state == .ready or n.state == .waiting_human) {
            n.state = to;
        };
    }

    fn portMatches(e: Edge, port: ?[]const u8) bool {
        const p = port orelse return false;
        return e.port.len == 0 or std.mem.eql(u8, e.port, p);
    }

    /// Handle back edges that fire from node i. Returns a failure code when a loop limit is hit.
    fn loopBack(s: *Sched, i: usize, port: []const u8) ?[]const u8 {
        var fired = false;
        for (s.g.edges) |e| if (e.back and e.from == i and portMatches(e, port)) {
            if (s.nodes[e.to].iterations >= s.g.max_loops[e.to]) return "loop_limit_exceeded";
            fired = true;
        };
        if (!fired) return null;
        for (s.g.edges) |e| if (e.back and e.from == i and portMatches(e, port)) {
            // Loop body: nodes on a forward path from the target to the source.
            for (s.nodes, 0..) |*n, k| {
                if (k == e.to or (s.reaches(e.to, k) and s.reaches(k, i))) {
                    n.state = if (k == e.to) .ready else .pending;
                    n.port = null;
                }
            }
        };
        // Nodes downstream of the body that were skipped get a new chance.
        for (s.nodes, 0..) |*n, k| if (n.state == .skipped) {
            for (s.g.edges) |e| if (e.back and e.from == i and s.reaches(e.to, k)) {
                n.state = .pending;
            };
        };
        return null;
    }

    /// True when `to` is reachable from `from` over forward edges (or from == to).
    fn reaches(s: *Sched, from: usize, to: usize) bool {
        if (from == to) return true;
        var buf: [256]usize = undefined;
        var seen: [256]bool = @splat(false);
        if (s.nodes.len > buf.len) return false;
        var len: usize = 1;
        buf[0] = from;
        seen[from] = true;
        while (len > 0) {
            len -= 1;
            const u = buf[len];
            for (s.g.edges) |e| if (!e.back and e.from == u and !seen[e.to]) {
                if (e.to == to) return true;
                seen[e.to] = true;
                buf[len] = e.to;
                len += 1;
            };
        }
        return false;
    }

    fn propagate(s: *Sched) void {
        var changed = true;
        while (changed) {
            changed = false;
            for (s.nodes, 0..) |*n, i| {
                if (n.state != .pending) continue;
                var activated: usize = 0;
                var skipped: usize = 0;
                var pending: usize = 0;
                // Inputs from a node cancelled for good (or cancelled because of one).
                var cancelled: usize = 0;
                for (s.g.edges) |e| {
                    if (e.back or e.to != i) continue;
                    const src = s.nodes[e.from];
                    switch (src.state) {
                        .done => if (portMatches(e, src.port)) {
                            activated += 1;
                        } else {
                            skipped += 1;
                        },
                        .skipped => skipped += 1,
                        .cancelled => cancelled += 1,
                        else => pending += 1,
                    }
                }
                if (activated + skipped + pending + cancelled == 0) continue;
                // A node that needs a cancelled input never runs: it is cancelled
                // too. Join "any" still runs when another input activated it.
                const next: ?NodeState = if (s.g.join_any[i])
                    (if (activated > 0) .ready else if (pending == 0) (if (cancelled > 0) NodeState.cancelled else .skipped) else null)
                else if (cancelled > 0)
                    .cancelled
                else if (pending == 0)
                    (if (activated > 0) .ready else .skipped)
                else
                    null;
                if (next) |st| {
                    n.state = st;
                    changed = true;
                }
            }
        }
    }

    fn settle(s: *Sched) void {
        if (!s.state.isActive()) return;
        var running = false;
        var waiting = false;
        for (s.nodes) |n| switch (n.state) {
            .ready, .running => running = true,
            .waiting_human => waiting = true,
            else => {},
        };
        var final_cancel = false;
        for (s.nodes) |n| if (n.final_cancel and n.state == .cancelled) {
            final_cancel = true;
        };
        s.state = if (running) .running else if (waiting) .waiting_human else if (final_cancel) .cancelled else .completed;
        if (s.state == .cancelled) s.error_code = "node_cancelled";
    }
};

// ── tests ──────────────────────────────────────────────────────────────

const T = struct {
    arena: std.heap.ArenaAllocator,
    g: Graph,
    nodes: []NodeRun,
    s: Sched,

    fn init(wf: model.Workflow) !*T {
        const t = try std.testing.allocator.create(T);
        t.arena = .init(std.testing.allocator);
        const a = t.arena.allocator();
        t.g = try Graph.build(a, wf);
        t.nodes = try a.alloc(NodeRun, t.g.len());
        @memset(t.nodes, .{});
        t.s = .{ .g = &t.g, .nodes = t.nodes };
        return t;
    }
    fn deinit(t: *T) void {
        t.arena.deinit();
        std.testing.allocator.destroy(t);
    }
    fn step(t: *T) ![]usize {
        return t.s.dispatch(t.arena.allocator());
    }
};

const next_out: []const []const u8 = &.{"next"};
const gate_out: []const []const u8 = &.{ "approved", "rejected" };

test "linear chain runs in order and completes" {
    const t = try T.init(.{ .nodes = &.{
        .{ .id = "a", .kind = "shell", .outputs = next_out },
        .{ .id = "b", .kind = "shell", .outputs = next_out },
        .{ .id = "c", .kind = "shell", .outputs = next_out },
    }, .edges = &.{ .{ .from = "a", .to = "b" }, .{ .from = "b", .to = "c" } } });
    defer t.deinit();
    try t.s.start();
    try std.testing.expectEqualSlices(usize, &.{0}, try t.step());
    try t.s.finish(0, "next");
    try std.testing.expectEqualSlices(usize, &.{1}, try t.step());
    try t.s.finish(1, "");
    try std.testing.expectEqualSlices(usize, &.{2}, try t.step());
    try t.s.finish(2, "next");
    try std.testing.expectEqual(RunState.completed, t.s.state);
    try std.testing.expectError(error.InvalidTransition, t.s.finish(2, "next"));
}

test "failed node stops dependents; resume retries it" {
    const t = try T.init(.{ .nodes = &.{
        .{ .id = "a", .kind = "shell" },
        .{ .id = "b", .kind = "shell" },
    }, .edges = &.{.{ .from = "a", .to = "b" }} });
    defer t.deinit();
    try t.s.start();
    _ = try t.step();
    try t.s.fail(0, "node_failed");
    try std.testing.expectEqual(RunState.failed, t.s.state);
    try std.testing.expectEqual(NodeState.pending, t.nodes[1].state);
    try std.testing.expectEqual(@as(usize, 0), (try t.step()).len);
    try t.s.resumeRun();
    try std.testing.expectEqualSlices(usize, &.{0}, try t.step());
    try std.testing.expectEqual(@as(u32, 2), t.nodes[0].attempts);
}

test "gate port routes branches; unselected branch is skipped" {
    const t = try T.init(.{ .nodes = &.{
        .{ .id = "g", .kind = "human_gate", .outputs = gate_out },
        .{ .id = "yes", .kind = "shell" },
        .{ .id = "no", .kind = "shell" },
    }, .edges = &.{ .{ .from = "g", .fromPort = "approved", .to = "yes" }, .{ .from = "g", .fromPort = "rejected", .to = "no" } } });
    defer t.deinit();
    try t.s.start();
    _ = try t.step();
    try std.testing.expectEqual(RunState.waiting_human, t.s.state);
    try std.testing.expectError(error.InvalidPort, t.s.finish(0, "maybe"));
    try t.s.finish(0, "approved");
    try std.testing.expectEqual(NodeState.skipped, t.nodes[2].state);
    try std.testing.expectEqualSlices(usize, &.{1}, try t.step());
    try t.s.finish(1, "");
    try std.testing.expectEqual(RunState.completed, t.s.state);
}

test "back edge loops until max_loops then fails" {
    const t = try T.init(.{ .nodes = &.{
        .{ .id = "build", .kind = "shell", .max_loops = 2 },
        .{ .id = "review", .kind = "human_gate", .outputs = gate_out },
    }, .edges = &.{ .{ .from = "build", .to = "review" }, .{ .from = "review", .fromPort = "rejected", .to = "build", .backEdge = true } } });
    defer t.deinit();
    try t.s.start();
    _ = try t.step();
    try t.s.finish(0, "");
    _ = try t.step();
    try t.s.finish(1, "rejected");
    try std.testing.expectEqualSlices(usize, &.{0}, try t.step());
    try std.testing.expectEqual(@as(u32, 2), t.nodes[0].iterations);
    try t.s.finish(0, "");
    _ = try t.step();
    try t.s.finish(1, "rejected");
    try std.testing.expectEqual(RunState.failed, t.s.state);
    try std.testing.expectEqualStrings("loop_limit_exceeded", t.s.error_code);
}

test "interrupt parks the run and resume continues" {
    const t = try T.init(.{ .nodes = &.{
        .{ .id = "a", .kind = "agent" },
        .{ .id = "b", .kind = "shell" },
    }, .edges = &.{.{ .from = "a", .to = "b" }} });
    defer t.deinit();
    try t.s.start();
    _ = try t.step();
    try t.s.interrupt(0, "auth_expired");
    try std.testing.expectEqual(RunState.interrupted, t.s.state);
    try std.testing.expectError(error.InvalidTransition, t.s.finish(0, ""));
    try t.s.resumeRun();
    try std.testing.expectEqualSlices(usize, &.{0}, try t.step());
    try t.s.finish(0, "");
    try std.testing.expectEqualSlices(usize, &.{1}, try t.step());
}

test "graph rejects unguarded cycles and unknown ports" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.UnguardedCycle, Graph.build(a, .{ .nodes = &.{ .{ .id = "a" }, .{ .id = "b" } }, .edges = &.{ .{ .from = "a", .to = "b" }, .{ .from = "b", .to = "a" } } }));
    try std.testing.expectError(error.UnknownEdgePort, Graph.build(a, .{ .nodes = &.{ .{ .id = "a", .outputs = next_out }, .{ .id = "b" } }, .edges = &.{.{ .from = "a", .fromPort = "nope", .to = "b" }} }));
}

test "a node cancelled for good stops its dependents, not its siblings; the run ends cancelled" {
    // a -> b, and an independent c.
    const t = try T.init(.{ .nodes = &.{
        .{ .id = "a", .kind = "agent", .outputs = next_out },
        .{ .id = "b", .kind = "shell", .outputs = next_out },
        .{ .id = "c", .kind = "shell", .outputs = next_out },
    }, .edges = &.{.{ .from = "a", .to = "b" }} });
    defer t.deinit();
    try t.s.start();
    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, try t.step());
    try t.s.cancelNode(0);
    try std.testing.expectEqual(NodeState.cancelled, t.nodes[0].state);
    try std.testing.expectEqual(NodeState.cancelled, t.nodes[1].state);
    // The independent branch keeps running.
    try std.testing.expectEqual(RunState.running, t.s.state);
    try t.s.finish(2, "next");
    try std.testing.expectEqual(NodeState.done, t.nodes[2].state);
    try std.testing.expectEqual(RunState.cancelled, t.s.state);
    try std.testing.expectEqualStrings("node_cancelled", t.s.error_code);
    try std.testing.expectError(error.InvalidTransition, t.s.resumeRun());
}

test "a failure elsewhere keeps the run failed; a resume does not run the cancelled node again" {
    const t = try T.init(.{ .nodes = &.{
        .{ .id = "a", .kind = "agent", .outputs = next_out },
        .{ .id = "b", .kind = "shell", .outputs = next_out },
        .{ .id = "c", .kind = "shell", .outputs = next_out },
    }, .edges = &.{.{ .from = "a", .to = "b" }} });
    defer t.deinit();
    try t.s.start();
    _ = try t.step();
    try t.s.cancelNode(0);
    try t.s.fail(2, "node_failed");
    try std.testing.expectEqual(RunState.failed, t.s.state);
    // Retry the failed node: only c runs again; a and b stay cancelled.
    try t.s.resumeRun();
    try std.testing.expectEqual(NodeState.cancelled, t.nodes[0].state);
    try std.testing.expectEqual(NodeState.cancelled, t.nodes[1].state);
    try std.testing.expectEqualSlices(usize, &.{2}, try t.step());
    try t.s.finish(2, "next");
    try std.testing.expectEqual(RunState.cancelled, t.s.state);
}

test "join any still runs when another input activated it" {
    const t = try T.init(.{ .nodes = &.{
        .{ .id = "a", .kind = "agent", .outputs = next_out },
        .{ .id = "b", .kind = "shell", .outputs = next_out },
        .{ .id = "c", .kind = "shell", .outputs = next_out, .join = "any" },
    }, .edges = &.{ .{ .from = "a", .to = "c" }, .{ .from = "b", .to = "c" } } });
    defer t.deinit();
    try t.s.start();
    _ = try t.step();
    try t.s.cancelNode(0);
    try t.s.finish(1, "next");
    try std.testing.expectEqualSlices(usize, &.{2}, try t.step());
    try t.s.finish(2, "next");
    try std.testing.expectEqual(RunState.cancelled, t.s.state);
}
