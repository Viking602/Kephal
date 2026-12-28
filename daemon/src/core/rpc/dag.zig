//! dag.* RPC methods: workflow studio, node plugins, and DAG runs.
//! The engine is daemon/src/dag/engine.zig; it lives in Subsystems.dag.
//! JSON shapes are the ones gui/src/app/protocol.zig parses
//! (DAGStudioState, DAGRunSnapshot, DAGRunListResult).
const std = @import("std");
const rpc = @import("registry.zig");
const model = @import("../../dag/model.zig");
const catalog = @import("../../dag/catalog.zig");
const engine_mod = @import("../../dag/engine.zig");
const trust = @import("../../dag/trust.zig");
const dagstore = @import("../../store/dag.zig");
const Allocator = std.mem.Allocator;

pub const methods = [_]rpc.Method{
    .{ .method = "dag.studio.get", .handle = studioGet },
    .{ .method = "dag.catalog", .handle = catalogList },
    .{ .method = "dag.workflow.save", .handle = workflowSave },
    .{ .method = "dag.workflow.delete", .handle = workflowDelete },
    .{ .method = "dag.node.save", .handle = nodeSave },
    .{ .method = "dag.node.delete", .handle = nodeDelete },
    .{ .method = "dag.node.test", .handle = nodeTest },
    .{ .method = "dag.node.launch", .handle = nodeLaunch },
    .{ .method = "dag.node.open_terminal", .handle = nodeOpenTerminal },
    .{ .method = "dag.node.confirm_timeout", .handle = nodeConfirmTimeout },
    .{ .method = "dag.run.start", .handle = runStart },
    .{ .method = "dag.run.get", .handle = runGet },
    .{ .method = "dag.run.list", .handle = runList },
    .{ .method = "dag.run.wait", .handle = runWait, .blocking = true },
    .{ .method = "dag.run.log", .handle = runLog },
    .{ .method = "dag.run.resolve", .handle = runResolve },
    .{ .method = "dag.run.resume", .handle = runResume },
    .{ .method = "dag.run.cancel", .handle = runCancel },
    .{ .method = "dag.run.delete", .handle = runDelete },
    .{ .method = "dag.trust.list", .handle = trustList },
    .{ .method = "dag.trust.set", .handle = trustSet },
};

fn engine(ctx: *const rpc.Ctx) *engine_mod.Engine {
    return &ctx.subs.dag;
}

fn dataDir(ctx: *const rpc.Ctx) []const u8 {
    return ctx.daemon.data_dir;
}

// ── studio and catalog ────────────────────────────────────────────────

const IdOnly = struct { id: []const u8 = "", name: []const u8 = "" };

const Meta = struct { id: []const u8, name: []const u8, raw: []const u8 };

/// Saved workflows sorted by display name (Go ListSavedWorkflows order).
fn sortedMetas(arena: Allocator, raws: []const []u8) ![]Meta {
    var out: std.ArrayList(Meta) = .empty;
    for (raws) |raw| {
        const p = std.json.parseFromSliceLeaky(IdOnly, arena, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
        if (p.id.len == 0) continue;
        try out.append(arena, .{ .id = p.id, .name = if (p.name.len > 0) p.name else p.id, .raw = raw });
    }
    std.mem.sort(Meta, out.items, {}, struct {
        fn lt(_: void, x: Meta, y: Meta) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.lt);
    return out.items;
}

fn metasJsonAlloc(a: Allocator, metas: []const Meta) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, '[');
    for (metas, 0..) |m, i| {
        if (i > 0) try out.append(a, ',');
        const meta = try std.json.Stringify.valueAlloc(a, .{ .id = m.id, .name = m.name, .builtin = false }, .{});
        defer a.free(meta);
        try out.appendSlice(a, meta);
    }
    try out.append(a, ']');
    return out.toOwnedSlice(a);
}

fn joinRaw(a: Allocator, raws: []const []u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, '[');
    for (raws, 0..) |raw, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, raw);
    }
    try out.append(a, ']');
    return out.toOwnedSlice(a);
}

/// DAGStudioState for `template_id` (or the first saved workflow).
fn studioJsonAlloc(a: Allocator, data_dir: []const u8, template_id: []const u8) ![]u8 {
    const wfs = try catalog.listAlloc(a, data_dir, .workflows);
    defer catalog.freeList(a, wfs);
    const nodes = try catalog.listAlloc(a, data_dir, .nodes);
    defer catalog.freeList(a, nodes);
    var current: ?[]u8 = null;
    defer if (current) |c| a.free(c);
    if (template_id.len > 0) current = try catalog.loadAlloc(a, data_dir, .workflows, template_id);
    if (current == null and template_id.len > 0) return error.NotFound;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const sorted = try sortedMetas(arena.allocator(), wfs);
    const wf_raw: []const u8 = current orelse if (sorted.len > 0) sorted[0].raw else "{\"nodes\":[],\"edges\":[]}";
    const metas = try metasJsonAlloc(a, sorted);
    defer a.free(metas);
    const plugs = try joinRaw(a, nodes);
    defer a.free(plugs);
    return std.fmt.allocPrint(a, "{{\"workflow\":{s},\"workflows\":{s},\"nodes\":{s}}}", .{ wf_raw, metas, plugs });
}

fn studioGet(ctx: *const rpc.Ctx) anyerror![]u8 {
    const p = try ctx.parse(struct { template_id: []const u8 = "" });
    defer p.deinit();
    return studioJsonAlloc(ctx.a, dataDir(ctx), p.value.template_id);
}

fn catalogList(ctx: *const rpc.Ctx) anyerror![]u8 {
    const a = ctx.a;
    const wfs = try catalog.listAlloc(a, dataDir(ctx), .workflows);
    defer catalog.freeList(a, wfs);
    const nodes = try catalog.listAlloc(a, dataDir(ctx), .nodes);
    defer catalog.freeList(a, nodes);
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const metas = try metasJsonAlloc(a, try sortedMetas(arena.allocator(), wfs));
    defer a.free(metas);
    const plugs = try joinRaw(a, nodes);
    defer a.free(plugs);
    return std.fmt.allocPrint(a, "{{\"workflows\":{s},\"nodes\":{s}}}", .{ metas, plugs });
}

fn workflowSave(ctx: *const rpc.Ctx) anyerror![]u8 {
    const a = ctx.a;
    const p = model.parseWorkflow(a, if (ctx.params_json.len > 0) ctx.params_json else "{}") catch return error.InvalidParams;
    defer p.deinit();
    var wf = p.value;
    if (wf.id.len == 0) wf.id = wf.name;
    if (!model.validId(wf.id)) return error.InvalidParams;
    if (wf.name.len == 0) wf.name = wf.id;
    if (wf.nodes != null and wf.nodes.?.len > 0) {
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        _ = @import("../../dag/sched.zig").Graph.build(arena.allocator(), wf) catch return error.InvalidParams;
    }
    const json = try std.json.Stringify.valueAlloc(a, wf, model.stringify_options);
    defer a.free(json);
    try catalog.save(a, dataDir(ctx), .workflows, wf.id, json);
    return studioJsonAlloc(a, dataDir(ctx), wf.id);
}

fn workflowDelete(ctx: *const rpc.Ctx) anyerror![]u8 {
    const p = try ctx.parse(struct { id: []const u8 = "" });
    defer p.deinit();
    try catalog.delete(ctx.a, dataDir(ctx), .workflows, p.value.id);
    return studioJsonAlloc(ctx.a, dataDir(ctx), "");
}

fn nodeSave(ctx: *const rpc.Ctx) anyerror![]u8 {
    const a = ctx.a;
    const p = model.parsePlugin(a, if (ctx.params_json.len > 0) ctx.params_json else "{}") catch return error.InvalidParams;
    defer p.deinit();
    var plug = p.value;
    if (plug.builtin or !model.validId(plug.id)) return error.InvalidParams;
    if (plug.name.len == 0) plug.name = plug.id;
    const json = try std.json.Stringify.valueAlloc(a, plug, model.stringify_options);
    defer a.free(json);
    try catalog.save(a, dataDir(ctx), .nodes, plug.id, json);
    return catalogList(ctx);
}

fn nodeDelete(ctx: *const rpc.Ctx) anyerror![]u8 {
    const p = try ctx.parse(struct { id: []const u8 = "" });
    defer p.deinit();
    try catalog.delete(ctx.a, dataDir(ctx), .nodes, p.value.id);
    return catalogList(ctx);
}

/// Run one plugin as a one-node DAG run, without saving it. The GUI shows
/// the result in the run panel (it reloads the newest run after dag.*).
fn nodeTest(ctx: *const rpc.Ctx) anyerror![]u8 {
    const a = ctx.a;
    const p = model.parsePlugin(a, if (ctx.params_json.len > 0) ctx.params_json else "{}") catch return error.InvalidParams;
    defer p.deinit();
    const P = struct { project_id: []const u8 = "", goal: []const u8 = "" };
    const extra = try ctx.parse(P);
    defer extra.deinit();
    const wf_json = try oneNodeWorkflowAlloc(a, p.value);
    defer a.free(wf_json);
    const id = try engine(ctx).start(a, .{ .kind = "node", .workflow_json = wf_json, .project_id = extra.value.project_id, .goal = extra.value.goal, .caller_kind = "gui" });
    defer a.free(id);
    return snapshot(ctx, id);
}

fn oneNodeWorkflowAlloc(a: Allocator, plug: model.Plugin) ![]u8 {
    var n: model.Node = .{ .id = "n1", .plugin_id = plug.id, .title = plug.name };
    engine_mod.applyPlugin(&n, plug);
    const wf: model.Workflow = .{ .id = plug.id, .name = if (plug.name.len > 0) plug.name else plug.id, .nodes = &.{n}, .edges = &.{} };
    return std.json.Stringify.valueAlloc(a, wf, model.stringify_options);
}

// ── terminals ─────────────────────────────────────────────────────────

/// Open a terminal block (same path as cli.spawn) and announce it.
fn spawnTerminal(ctx: *const rpc.Ctx, project_id: []const u8, cwd: []const u8, agent_kind: []const u8, prompt: []const u8) ![]u8 {
    const d = ctx.daemon;
    const bid = try d.pty.spawnCliTabSized(project_id, cwd, agent_kind, prompt, "", 0, 0);
    defer d.pty.allocator.free(bid);
    _ = d.store.emitEvent("cli.updated", "cli", bid, "", 0, null) catch {};
    d.event_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
    return std.json.Stringify.valueAlloc(ctx.a, .{ .block_id = bid }, .{});
}

/// "Launch node" in the studio inspector: run the node interactively in a
/// terminal block, with its runner CLI and its prompt.
fn nodeLaunch(ctx: *const rpc.Ctx) anyerror![]u8 {
    const P = struct { project_id: []const u8 = "", title: []const u8 = "", kind: []const u8 = "", runner: []const u8 = "", sandbox: []const u8 = "", desc: []const u8 = "", prompt: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    const v = p.value;
    const node = model.Node{ .kind = v.kind, .runner = v.runner };
    const agent_kind: []const u8 = switch (model.execOf(node)) {
        .shell => "shell",
        .human => return error.InvalidParams,
        .agent, .judge => blk: {
            const runtime = model.resolveRunner(node, "");
            if (model.isJevRunner(runtime)) return error.InvalidParams;
            break :blk runtime;
        },
    };
    const cwd = try ctx.daemon.store.resolveWorkspaceDirAlloc(v.project_id, "");
    defer if (cwd) |c| ctx.daemon.store.allocator.free(c);
    return spawnTerminal(ctx, v.project_id, cwd orelse "", agent_kind, if (v.prompt.len > 0) v.prompt else v.desc);
}

/// "Open terminal" on a run node: a shell in the working directory of the run.
fn nodeOpenTerminal(ctx: *const rpc.Ctx) anyerror![]u8 {
    const P = struct { run_id: []const u8 = "", node_id: []const u8 = "", mode: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    const id = try runIdOf(.{ .run_id = p.value.run_id });
    const raw = (try dagstore.runJsonAlloc(&ctx.daemon.store, ctx.a, id)) orelse return error.NotFound;
    defer ctx.a.free(raw);
    const Row = struct { project_id: []const u8 = "", cwd: []const u8 = "", run_dir: []const u8 = "" };
    const row = try std.json.parseFromSlice(Row, ctx.a, raw, .{ .ignore_unknown_fields = true });
    defer row.deinit();
    const cwd = if (row.value.cwd.len > 0) row.value.cwd else row.value.run_dir;
    return spawnTerminal(ctx, row.value.project_id, cwd, "shell", "");
}

// ── runs ───────────────────────────────────────────────────────────────

fn snapshot(ctx: *const rpc.Ctx, id: []const u8) ![]u8 {
    const snap = (try dagstore.snapshotJsonAlloc(&ctx.daemon.store, ctx.a, id)) orelse {
        std.log.warn("dag run {s}: not found in the store", .{id});
        return error.NotFound;
    };
    return withAttention(ctx.a, snap);
}

/// A pending possible_timeout of a running agent node, as the store keeps it.
const PendingAttention = struct {
    node_id: []const u8,
    kind: []const u8,
    attempt: i64,
    started_at: i64,
    soft_timeout_sec: i64,
};

/// The first pending attention of an active run, or null.
fn pendingAttention(a: Allocator, snap: []const u8) ?std.json.Parsed(PendingAttention) {
    const Att = struct { kind: []const u8 = "", attempt: i64 = 0, started_at: i64 = 0, soft_timeout_sec: i64 = 0 };
    const S = struct {
        run: struct { state: []const u8 = "" } = .{},
        nodes: []const struct { node_id: []const u8 = "", state: []const u8 = "", attention: ?Att = null } = &.{},
    };
    const s = std.json.parseFromSlice(S, a, snap, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
    defer s.deinit();
    const st = s.value.run.state;
    if (!std.mem.eql(u8, st, "running") and !std.mem.eql(u8, st, "waiting_human")) return null;
    for (s.value.nodes) |n| if (std.mem.eql(u8, n.state, "running")) if (n.attention) |att| {
        const copy: PendingAttention = .{ .node_id = n.node_id, .kind = att.kind, .attempt = att.attempt, .started_at = att.started_at, .soft_timeout_sec = att.soft_timeout_sec };
        const json = std.json.Stringify.valueAlloc(a, copy, .{}) catch return null;
        defer a.free(json);
        return std.json.parseFromSlice(PendingAttention, a, json, .{ .allocate = .alloc_always }) catch null;
    };
    return null;
}

/// Put a top-level "attention" object first in a snapshot when an agent node
/// waits for the caller to confirm a possible timeout. Takes ownership of `snap`.
fn withAttention(a: Allocator, snap: []u8) ![]u8 {
    const p = pendingAttention(a, snap) orelse return snap;
    defer p.deinit();
    defer a.free(snap);
    const att = p.value;
    const io = std.Io.Threaded.global_single_threaded.io();
    const now = std.Io.Clock.real.now(io).toSeconds();
    const elapsed = if (att.started_at > 0) @max(0, now - att.started_at) else 0;
    const hint = try std.fmt.allocPrint(a, "Agent node {s} has run {d} min, past its {d} min soft timeout; the turn still runs. Confirm with flow_confirm_timeout (RPC dag.node.confirm_timeout) action \"continue\" to wait another window or \"cancel\" to stop the turn.", .{ att.node_id, @divTrunc(elapsed, 60), @divTrunc(att.soft_timeout_sec, 60) });
    defer a.free(hint);
    const obj = try std.json.Stringify.valueAlloc(a, .{
        .kind = att.kind,
        .node_id = att.node_id,
        .attempt = att.attempt,
        .elapsed_sec = elapsed,
        .soft_timeout_sec = att.soft_timeout_sec,
        .hint = hint,
    }, .{});
    defer a.free(obj);
    // snap is a JSON object: insert the field right after "{".
    return std.fmt.allocPrint(a, "{{\"attention\":{s},{s}", .{ obj, snap[1..] });
}

/// Answer a possible_timeout attention of an agent node: action "continue"
/// (wait another soft timeout window) or "cancel" (stop the turn; the node fails).
fn nodeConfirmTimeout(ctx: *const rpc.Ctx) anyerror![]u8 {
    const p = try ctx.parse(struct { run_id: []const u8 = "", RunID: []const u8 = "", node_id: []const u8 = "", action: []const u8 = "" });
    defer p.deinit();
    const id = try runIdOf(.{ .run_id = p.value.run_id, .RunID = p.value.RunID });
    const action = std.mem.trim(u8, p.value.action, " \t\r\n");
    if (!std.mem.eql(u8, action, "continue") and !std.mem.eql(u8, action, "cancel")) return error.InvalidParams;
    const node_id = std.mem.trim(u8, p.value.node_id, " \t\r\n");
    if (node_id.len == 0) return error.InvalidParams;
    try engine(ctx).confirmTimeout(id, node_id, action);
    return snapshot(ctx, id);
}

const RunIdParams = struct { run_id: []const u8 = "", RunID: []const u8 = "" };

fn runIdOf(p: RunIdParams) ![]const u8 {
    const id = std.mem.trim(u8, if (p.run_id.len > 0) p.run_id else p.RunID, " \t\r\n");
    if (id.len == 0) return error.InvalidParams;
    return id;
}

fn runStart(ctx: *const rpc.Ctx) anyerror![]u8 {
    const a = ctx.a;
    const P = struct {
        project_id: []const u8 = "",
        target: []const u8 = "",
        workflow_id: []const u8 = "",
        kind: []const u8 = "flow",
        goal: []const u8 = "",
        lead_agent: []const u8 = "",
        cwd: []const u8 = "",
        caller_thread_id: []const u8 = "",
        caller_kind: []const u8 = "",
        caller_pane_id: []const u8 = "",
        /// Run properties (an object of strings). They override node prop_values.
        props: ?std.json.Value = null,
        /// Nesting depth. The CLI sends KEPHAL_DAG_DEPTH + 1.
        depth: i64 = 0,
        /// Refuse the run when a node cannot run isolated.
        require_isolation: bool = false,
        /// Seconds a human gate may wait before a waiter hands off: -1 no limit,
        /// 0 the workflow value or 300 (Go dagRunStartSpec.HumanTimeoutSec).
        human_timeout_sec: i64 = 0,
        /// Injected by the MCP bridge for agent callers.
        ThreadID: []const u8 = "",
    };
    const p = try ctx.parse(P);
    defer p.deinit();
    const v = p.value;
    const target = std.mem.trim(u8, if (v.target.len > 0) v.target else v.workflow_id, " \t\r\n");
    if (target.len == 0) return error.InvalidParams;
    const is_node = std.ascii.eqlIgnoreCase(v.kind, "node");
    if (!is_node and !std.ascii.eqlIgnoreCase(v.kind, "flow") and v.kind.len > 0) return error.InvalidParams;
    const k: catalog.Kind = if (is_node) .nodes else .workflows;
    const raw = (try catalog.loadAlloc(a, dataDir(ctx), k, target)) orelse try projectPackageAlloc(ctx, v.cwd, target, k);
    defer a.free(raw);
    const wf_json: []u8 = if (is_node) blk: {
        const plug = model.parsePlugin(a, raw) catch return error.InvalidState;
        defer plug.deinit();
        break :blk try oneNodeWorkflowAlloc(a, plug.value);
    } else try a.dupe(u8, raw);
    defer a.free(wf_json);
    const props_json: []u8 = if (v.props) |pv| switch (pv) {
        .object => try std.json.Stringify.valueAlloc(a, pv, .{}),
        .null => try a.dupe(u8, ""),
        else => return error.InvalidParams,
    } else try a.dupe(u8, "");
    defer a.free(props_json);
    const caller_kind = if (v.caller_kind.len > 0) v.caller_kind else if (v.ThreadID.len > 0) "agent" else "gui";
    const id = try engine(ctx).start(a, .{
        .kind = if (is_node) "node" else "flow",
        .workflow_json = wf_json,
        .project_id = v.project_id,
        .cwd = v.cwd,
        .goal = v.goal,
        .lead_agent = v.lead_agent,
        .caller_kind = caller_kind,
        .caller_pane_id = if (v.caller_pane_id.len > 0) v.caller_pane_id else if (v.caller_thread_id.len > 0) v.caller_thread_id else v.ThreadID,
        .props_json = props_json,
        .depth = v.depth,
        .require_isolation = v.require_isolation,
        .human_timeout_sec = v.human_timeout_sec,
    });
    defer a.free(id);
    return snapshot(ctx, id);
}

/// The bytes of a project package (see dag/trust.zig) that a person trusted.
fn projectPackageAlloc(ctx: *const rpc.Ctx, cwd: []const u8, target: []const u8, k: catalog.Kind) ![]u8 {
    const a = ctx.a;
    const path = (try trust.resolveAlloc(a, cwd, target, k)) orelse return error.NotFound;
    defer a.free(path);
    const bytes = try trust.readAlloc(a, path);
    errdefer a.free(bytes);
    return switch (try trust.check(a, dataDir(ctx), path, bytes)) {
        .trusted => bytes,
        .untrusted => error.UntrustedProjectPackage,
        .changed => error.PackageChangedAfterTrust,
    };
}

fn runGet(ctx: *const rpc.Ctx) anyerror![]u8 {
    const p = try ctx.parse(RunIdParams);
    defer p.deinit();
    return snapshot(ctx, try runIdOf(p.value));
}

fn runList(ctx: *const rpc.Ctx) anyerror![]u8 {
    const p = try ctx.parse(struct { project_id: []const u8 = "", limit: i64 = 20 });
    defer p.deinit();
    return dagstore.listRunsJsonAlloc(&ctx.daemon.store, ctx.a, p.value.project_id, p.value.limit);
}

/// Block until the run is no longer pending or running, or until the timeout
/// (Go waitDAGRun). At a human gate the wait goes on until the earliest open
/// gate has waited human_timeout_sec: 0 ends the wait at once, -1 waits until
/// the timeout. Without the param the run's stored human_timeout_sec applies
/// (set at dag.run.start; default 300). When the timeout passes while the run is
/// still active, the reply has "timed_out":true. This is a blocking handler: it
/// holds actor_mu only while it reads the store, and event_cv releases actor_mu
/// while it waits.
fn runWait(ctx: *const rpc.Ctx) anyerror![]u8 {
    const p = try ctx.parse(struct {
        run_id: []const u8 = "",
        RunID: []const u8 = "",
        timeout_seconds: i64 = 30,
        /// Overrides timeout_seconds when >= 0.
        wait_ms: i64 = -1,
        human_timeout_sec: ?i64 = null,
    });
    defer p.deinit();
    const id = try ctx.a.dupe(u8, try runIdOf(.{ .run_id = p.value.run_id, .RunID = p.value.RunID }));
    defer ctx.a.free(id);
    const d = ctx.daemon;
    const io = std.Io.Threaded.global_single_threaded.io();
    const wait_ms: i64 = if (p.value.wait_ms >= 0) @min(p.value.wait_ms, 110_000) else std.math.clamp(p.value.timeout_seconds, 0, 110) * 1000;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + wait_ms;
    d.actor_mu.lockUncancelable(io);
    defer d.actor_mu.unlock(io);
    while (true) {
        const snap = try snapshot(ctx, id);
        const now = std.Io.Clock.awake.now(io).toMilliseconds();
        const human = p.value.human_timeout_sec orelse storedHumanTimeout(ctx.a, snap);
        const until = waitUntil(ctx.a, snap, human, now, deadline);
        if (until <= now or d.stopping.load(.acquire)) {
            if (now < deadline or !isActiveSnap(ctx.a, snap)) return snap;
            return withTimedOut(ctx.a, snap);
        }
        ctx.a.free(snap);
        d.event_cv.waitTimeout(io, &d.actor_mu, .{
            .duration = .{ .raw = .fromMilliseconds(@min(until - now, 250)), .clock = .awake },
        }) catch {};
    }
}

/// The human_timeout_sec stored on the run row (300 when it is missing).
fn storedHumanTimeout(a: Allocator, snap: []const u8) i64 {
    const S = struct { run: struct { human_timeout_sec: i64 = 300 } = .{} };
    const s = std.json.parseFromSlice(S, a, snap, .{ .ignore_unknown_fields = true }) catch return 300;
    defer s.deinit();
    return s.value.run.human_timeout_sec;
}

/// True while the run is pending, running or waits for a person.
fn isActiveSnap(a: Allocator, snap: []const u8) bool {
    const S = struct { run: struct { state: []const u8 = "" } = .{} };
    const s = std.json.parseFromSlice(S, a, snap, .{ .ignore_unknown_fields = true }) catch return false;
    defer s.deinit();
    const st = s.value.run.state;
    return std.mem.eql(u8, st, "pending") or std.mem.eql(u8, st, "running") or std.mem.eql(u8, st, "waiting_human");
}

/// Add "timed_out":true to a snapshot object. Takes ownership of `snap`.
fn withTimedOut(a: Allocator, snap: []u8) ![]u8 {
    defer a.free(snap);
    const end = std.mem.lastIndexOfScalar(u8, snap, '}') orelse return a.dupe(u8, snap);
    return std.fmt.allocPrint(a, "{s},\"timed_out\":true}}", .{snap[0..end]});
}

/// When (awake-clock ms) a wait on this snapshot must end. <= now ends it now.
fn waitUntil(a: Allocator, snap: []const u8, human_timeout_sec: i64, now: i64, deadline: i64) i64 {
    const S = struct {
        attention: ?std.json.Value = null,
        run: struct { state: []const u8 = "" } = .{},
        nodes: []const struct { state: []const u8 = "", blocked_since: ?i64 = null } = &.{},
    };
    const s = std.json.parseFromSlice(S, a, snap, .{ .ignore_unknown_fields = true }) catch return now;
    defer s.deinit();
    // A possible_timeout question ends the wait at once, like a human gate.
    if (s.value.attention != null) return now;
    const st = s.value.run.state;
    if (std.mem.eql(u8, st, "running") or std.mem.eql(u8, st, "pending")) return deadline;
    if (!std.mem.eql(u8, st, "waiting_human") or human_timeout_sec == 0) return now;
    if (human_timeout_sec < 0) return deadline;
    var earliest: ?i64 = null;
    for (s.value.nodes) |n| if (std.mem.eql(u8, n.state, "waiting_human")) if (n.blocked_since) |b| {
        if (earliest == null or b < earliest.?) earliest = b;
    };
    const since = earliest orelse return deadline;
    const io = std.Io.Threaded.global_single_threaded.io();
    const left_ms = (since + human_timeout_sec) * 1000 - std.Io.Clock.real.now(io).toMilliseconds();
    return @min(deadline, now + left_ms);
}

/// Output of one node attempt from a byte offset, so a client can follow it.
/// Shell node: the attempt log file, which the node process writes while it
/// runs. Agent or judge node: the assistant text of the attempt turn (with
/// `all`, every entry of the node thread). Human node: the attempt summary.
/// Without node_id: the running node, else the waiting gate, else the node of
/// the last attempt. Without attempt: the last attempt of the node.
fn runLog(ctx: *const rpc.Ctx) anyerror![]u8 {
    const P = struct {
        run_id: []const u8 = "",
        RunID: []const u8 = "",
        node_id: []const u8 = "",
        attempt: i64 = 0,
        offset: i64 = 0,
        max_bytes: i64 = 256 * 1024,
        all: bool = false,
    };
    const p = try ctx.parse(P);
    defer p.deinit();
    const id = try runIdOf(.{ .run_id = p.value.run_id, .RunID = p.value.RunID });
    const snap = try snapshot(ctx, id);
    defer ctx.a.free(snap);
    var arena: std.heap.ArenaAllocator = .init(ctx.a);
    defer arena.deinit();
    const aa = arena.allocator();
    const Att = struct {
        node_id: []const u8 = "",
        attempt: i64 = 0,
        state: []const u8 = "",
        output_rel: ?[]const u8 = null,
        thread_id: ?[]const u8 = null,
        run_id: ?[]const u8 = null,
        summary: ?[]const u8 = null,
        @"error": ?[]const u8 = null,
    };
    const S = struct {
        run: struct { state: []const u8 = "", run_dir: []const u8 = "", snapshot_json: []const u8 = "{}" } = .{},
        nodes: []const struct { node_id: []const u8 = "", state: []const u8 = "", attempts: i64 = 0 } = &.{},
        attempts: []const Att = &.{},
    };
    const s = try std.json.parseFromSliceLeaky(S, aa, snap, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    const node_id = if (p.value.node_id.len > 0) p.value.node_id else pick: {
        for (s.nodes) |n| if (std.mem.eql(u8, n.state, "running")) break :pick n.node_id;
        for (s.nodes) |n| if (std.mem.eql(u8, n.state, "waiting_human")) break :pick n.node_id;
        if (s.attempts.len > 0) break :pick s.attempts[s.attempts.len - 1].node_id;
        if (s.nodes.len > 0) break :pick s.nodes[0].node_id;
        return error.NotFound;
    };
    var node_state: ?[]const u8 = null;
    for (s.nodes) |n| if (std.mem.eql(u8, n.node_id, node_id)) {
        node_state = n.state;
    };
    if (node_state == null) return error.NotFound;
    var att: ?Att = null;
    var count: i64 = 0;
    for (s.attempts) |x| if (std.mem.eql(u8, x.node_id, node_id)) {
        count = @max(count, x.attempt);
        if (p.value.attempt == 0 or x.attempt == p.value.attempt) att = x;
    };
    const wf = std.json.parseFromSliceLeaky(model.Workflow, aa, s.run.snapshot_json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch model.Workflow{};
    var exec: model.Exec = .agent;
    var title: []const u8 = node_id;
    for (wf.nodes orelse &.{}) |n| if (std.mem.eql(u8, n.id, node_id)) {
        exec = model.execOf(n);
        if (n.title.len > 0) title = n.title;
    };
    const offset: usize = @intCast(@max(0, p.value.offset));
    const max: usize = @intCast(std.math.clamp(p.value.max_bytes, 1, 4 << 20));
    var data: []const u8 = "";
    var end: usize = offset;
    var path: []const u8 = "";
    var finished = false;
    if (att) |x| {
        finished = !(std.mem.eql(u8, x.state, "running") or std.mem.eql(u8, x.state, "waiting_human"));
        switch (exec) {
            .shell => if (x.output_rel) |rel| if (rel.len > 0) {
                path = try std.fs.path.join(aa, &.{ s.run.run_dir, rel });
                data = try readFrom(aa, path, offset, max);
                end = offset + data.len;
            },
            .agent, .judge => {
                const text = try threadTextAlloc(ctx, aa, x.thread_id orelse "", x.run_id orelse "", p.value.all);
                if (offset < text.len) data = text[offset..@min(text.len, offset + max)];
                end = @max(offset, offset + data.len);
                // A turn that failed before the CLI started has no text. The
                // engine wrote its error to the attempt log.
                if (text.len == 0) if (x.output_rel) |rel| if (rel.len > 0) {
                    path = try std.fs.path.join(aa, &.{ s.run.run_dir, rel });
                    data = try readFrom(aa, path, offset, max);
                    end = offset + data.len;
                };
            },
            .human => {
                const text = if (x.summary) |sm| (if (sm.len > 0) try std.fmt.allocPrint(aa, "{s}\n", .{sm}) else "") else "";
                if (offset < text.len) data = text[offset..];
                end = @max(offset, offset + data.len);
            },
        }
    }
    const done = finished and data.len < max;
    return std.json.Stringify.valueAlloc(ctx.a, .{
        .run_id = id,
        .run_state = s.run.state,
        .node_id = node_id,
        .title = title,
        .exec = @tagName(exec),
        .node_state = node_state.?,
        .attempt = if (att) |x| x.attempt else 0,
        .attempts = count,
        .state = if (att) |x| x.state else node_state.?,
        .path = path,
        .thread_id = if (att) |x| x.thread_id orelse "" else "",
        .summary = if (att) |x| x.summary orelse "" else "",
        .@"error" = if (att) |x| x.@"error" orelse "" else "",
        .offset = end,
        .data = data,
        .done = done,
    }, .{});
}

/// Up to `max` bytes of the file at `path` from `offset`. A missing file reads as "".
fn readFrom(a: Allocator, path: []const u8, offset: usize, max: usize) ![]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch |e| switch (e) {
        error.FileNotFound => return a.dupe(u8, ""),
        else => return e,
    };
    defer f.close(io);
    const buf = try a.alloc(u8, max);
    const n = try f.readPositionalAll(io, buf, offset);
    return buf[0..n];
}

/// Assistant text of one turn of a node thread, or every entry with `all`.
fn threadTextAlloc(ctx: *const rpc.Ctx, aa: Allocator, thread_id: []const u8, turn_run_id: []const u8, all: bool) ![]const u8 {
    if (thread_id.len == 0) return "";
    const st = &ctx.daemon.store;
    const raw = try st.queryThreadTimelineRaw(thread_id, 0, 1000);
    defer st.allocator.free(raw);
    const E = struct { RunID: []const u8 = "", Kind: []const u8 = "", Text: []const u8 = "" };
    const entries = std.json.parseFromSliceLeaky([]const E, aa, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return "";
    var out: std.ArrayList(u8) = .empty;
    for (entries) |e| {
        if (e.Text.len == 0) continue;
        if (all) {
            try out.print(aa, "[{s}] {s}\n", .{ e.Kind, e.Text });
        } else if (std.mem.eql(u8, e.Kind, "assistant") and (turn_run_id.len == 0 or std.mem.eql(u8, e.RunID, turn_run_id))) {
            try out.print(aa, "{s}\n", .{e.Text});
        }
    }
    return out.items;
}

fn runResolve(ctx: *const rpc.Ctx) anyerror![]u8 {
    const p = try ctx.parse(struct { run_id: []const u8 = "", node_id: []const u8 = "", port: []const u8 = "", decision: []const u8 = "", note: []const u8 = "" });
    defer p.deinit();
    const id = try ctx.a.dupe(u8, try runIdOf(.{ .run_id = p.value.run_id }));
    defer ctx.a.free(id);
    const decision = if (p.value.port.len > 0) p.value.port else p.value.decision;
    try engine(ctx).resolve(id, p.value.node_id, decision, p.value.note);
    return snapshot(ctx, id);
}

fn runResume(ctx: *const rpc.Ctx) anyerror![]u8 {
    const p = try ctx.parse(RunIdParams);
    defer p.deinit();
    const id = try runIdOf(p.value);
    try engine(ctx).resumeRun(id);
    return snapshot(ctx, id);
}

fn runCancel(ctx: *const rpc.Ctx) anyerror![]u8 {
    const p = try ctx.parse(struct { run_id: []const u8 = "", RunID: []const u8 = "", reason: []const u8 = "" });
    defer p.deinit();
    const id = try runIdOf(.{ .run_id = p.value.run_id, .RunID = p.value.RunID });
    try engine(ctx).cancel(id, std.mem.trim(u8, p.value.reason, " \t\r\n"));
    return snapshot(ctx, id);
}

// -- trust --------------------------------------------------------------------

/// {"packages":[...]}: trust records plus the packages under <cwd>/.kephal.
fn trustList(ctx: *const rpc.Ctx) anyerror![]u8 {
    const p = try ctx.parse(struct { cwd: []const u8 = "" });
    defer p.deinit();
    return trust.listJsonAlloc(ctx.a, dataDir(ctx), p.value.cwd);
}

/// Record or remove the trust of one project package. `path` is a package
/// path or id, resolved against `cwd` like dag.run.start does.
fn trustSet(ctx: *const rpc.Ctx) anyerror![]u8 {
    const a = ctx.a;
    const p = try ctx.parse(struct { path: []const u8 = "", cwd: []const u8 = "", kind: []const u8 = "flow", trusted: bool = true });
    defer p.deinit();
    const k: catalog.Kind = if (std.ascii.eqlIgnoreCase(p.value.kind, "node")) .nodes else .workflows;
    const path = (try trust.resolveAlloc(a, p.value.cwd, std.mem.trim(u8, p.value.path, " \t\r\n"), k)) orelse return error.NotFound;
    defer a.free(path);
    const hash = try trust.set(a, dataDir(ctx), path, p.value.trusted);
    defer a.free(hash);
    return std.json.Stringify.valueAlloc(a, .{ .path = path, .trusted = p.value.trusted, .hash = hash }, .{});
}

fn runDelete(ctx: *const rpc.Ctx) anyerror![]u8 {
    const p = try ctx.parse(RunIdParams);
    defer p.deinit();
    const id = try runIdOf(p.value);
    try engine(ctx).delete(id);
    return std.fmt.allocPrint(ctx.a, "{{\"deleted\":true}}", .{});
}

test {
    _ = model;
    _ = catalog;
    _ = engine_mod;
    _ = trust;
    _ = @import("../../dag/sched.zig");
    _ = @import("../../dag/engine_test.zig");
}
