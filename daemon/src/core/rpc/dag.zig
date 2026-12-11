//! dag.* RPC methods: workflow studio, node plugins, and DAG runs.
//! The engine is daemon/src/dag/engine.zig; it lives in Subsystems.dag.
//! JSON shapes are the ones gui/src/app/protocol.zig parses
//! (DAGStudioState, DAGRunSnapshot, DAGRunListResult).
const std = @import("std");
const rpc = @import("registry.zig");
const model = @import("../../dag/model.zig");
const catalog = @import("../../dag/catalog.zig");
const engine_mod = @import("../../dag/engine.zig");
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
    .{ .method = "dag.run.start", .handle = runStart },
    .{ .method = "dag.run.get", .handle = runGet },
    .{ .method = "dag.run.list", .handle = runList },
    .{ .method = "dag.run.wait", .handle = runWait },
    .{ .method = "dag.run.resolve", .handle = runResolve },
    .{ .method = "dag.run.resume", .handle = runResume },
    .{ .method = "dag.run.cancel", .handle = runCancel },
    .{ .method = "dag.run.delete", .handle = runDelete },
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

/// Open a terminal block (same path as tern.spawn) and announce it.
fn spawnTerminal(ctx: *const rpc.Ctx, project_id: []const u8, cwd: []const u8, agent_kind: []const u8, prompt: []const u8) ![]u8 {
    const d = ctx.daemon;
    const bid = try d.pty.spawnCliTabSized(project_id, cwd, agent_kind, prompt, "", 0, 0);
    defer d.pty.allocator.free(bid);
    _ = d.store.emitEvent("tern.updated", "tern", bid, "", 0, null) catch {};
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
    const exec = model.execOf(.{ .kind = v.kind, .runner = v.runner });
    const agent_kind: []const u8 = switch (exec) {
        .shell => "shell",
        .human => return error.InvalidParams,
        .agent, .judge => if (v.runner.len > 0 and !std.ascii.eqlIgnoreCase(v.runner, "agent")) v.runner else "codex",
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
    return (try dagstore.snapshotJsonAlloc(&ctx.daemon.store, ctx.a, id)) orelse error.NotFound;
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
    const wf_json: []u8 = if (is_node) blk: {
        const raw = (try catalog.loadAlloc(a, dataDir(ctx), .nodes, target)) orelse return error.NotFound;
        defer a.free(raw);
        const plug = model.parsePlugin(a, raw) catch return error.InvalidState;
        defer plug.deinit();
        break :blk try oneNodeWorkflowAlloc(a, plug.value);
    } else (try catalog.loadAlloc(a, dataDir(ctx), .workflows, target)) orelse return error.NotFound;
    defer a.free(wf_json);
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
    });
    defer a.free(id);
    return snapshot(ctx, id);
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

/// Block until the run is no longer pending/running (done, failed, cancelled,
/// interrupted, or waiting for a human), or until the timeout. The wait
/// releases actor_mu through event_cv, the same way "events" long-polls.
fn runWait(ctx: *const rpc.Ctx) anyerror![]u8 {
    const p = try ctx.parse(struct { run_id: []const u8 = "", RunID: []const u8 = "", timeout_seconds: i64 = 30 });
    defer p.deinit();
    const id = try runIdOf(.{ .run_id = p.value.run_id, .RunID = p.value.RunID });
    const d = ctx.daemon;
    const io = std.Io.Threaded.global_single_threaded.io();
    const wait_ms: i64 = std.math.clamp(p.value.timeout_seconds, 0, 110) * 1000;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + wait_ms;
    while (true) {
        const snap = try snapshot(ctx, id);
        const S = struct { run: struct { state: []const u8 = "" } = .{} };
        const busy = blk: {
            const s = std.json.parseFromSlice(S, ctx.a, snap, .{ .ignore_unknown_fields = true }) catch break :blk false;
            defer s.deinit();
            break :blk std.mem.eql(u8, s.value.run.state, "running") or std.mem.eql(u8, s.value.run.state, "pending");
        };
        const now = std.Io.Clock.awake.now(io).toMilliseconds();
        if (!busy or now >= deadline or d.stopping.load(.acquire)) return snap;
        ctx.a.free(snap);
        d.event_cv.waitTimeout(io, &d.actor_mu, .{
            .duration = .{ .raw = .fromMilliseconds(@min(deadline - now, 250)), .clock = .awake },
        }) catch {};
    }
}

fn runResolve(ctx: *const rpc.Ctx) anyerror![]u8 {
    const p = try ctx.parse(struct { run_id: []const u8 = "", node_id: []const u8 = "", port: []const u8 = "", decision: []const u8 = "" });
    defer p.deinit();
    const id = try ctx.a.dupe(u8, try runIdOf(.{ .run_id = p.value.run_id }));
    defer ctx.a.free(id);
    const decision = if (p.value.port.len > 0) p.value.port else p.value.decision;
    try engine(ctx).resolve(id, p.value.node_id, decision);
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
    const p = try ctx.parse(RunIdParams);
    defer p.deinit();
    const id = try runIdOf(p.value);
    try engine(ctx).cancel(id);
    return snapshot(ctx, id);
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
    _ = @import("../../dag/sched.zig");
    _ = @import("../../dag/engine_test.zig");
}
