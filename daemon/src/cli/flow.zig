//! `kephal flow` (alias `kephal dag`): run, watch and steer DAG workflows
//! through the daemon. Contract: docs/headless-dag-orchestration.md section 9.
//! The CLI keeps no engine state. Every subcommand is a client of a dag.* RPC
//! (core/rpc/dag.zig), and leaving the CLI never cancels a run.
const std = @import("std");
const cli = @import("registry.zig");
const args = @import("args.zig");
const res = @import("dag_result.zig");
const model = @import("../dag/model.zig");
const trust = @import("../dag/trust.zig");
const Call = args.Call;
const Flag = args.Flag;

pub const commands = [_]cli.Command{
    .{ .command = "flow", .run = run },
};

pub fn run(ctx: *const cli.Ctx) anyerror!u8 {
    return args.dispatchGroup(ctx, "flow", &subs);
}

pub const subs = [_]args.Sub{
    .{ .path = "flow ls", .flags = &ls_flags, .run = cmdLs, .max_args = 0, .help = "List saved workflows and the project workflows under --cwd." },
    .{ .path = "flow inspect", .flags = &inspect_flags, .run = cmdInspect, .args = "<flow|path>", .min_args = 1, .help = "Show the contract of one workflow: nodes, ports, properties." },
    .{ .path = "flow run", .flags = &run_flags, .run = cmdRun, .args = "<flow|path>", .min_args = 1, .help = "Start a workflow run and wait for its result (exit 0/1/2/3)." },
    .{ .path = "flow status", .flags = &status_flags, .run = cmdStatus, .args = "[run_id]", .help = "List recent runs, or show one run (-w waits for it)." },
    .{ .path = "flow wait", .flags = &wait_flags, .run = cmdWait, .args = "<run_id>", .min_args = 1, .help = "Wait for a run and print its result." },
    .{ .path = "flow logs", .flags = &logs_flags, .run = cmdLogs, .args = "<run_id> [node_id]", .min_args = 1, .max_args = 2, .help = "Print the output of a node attempt (-f follows it)." },
    .{ .path = "flow tail", .flags = &logs_flags, .run = cmdLogs, .args = "<run_id> [node_id]", .min_args = 1, .max_args = 2, .help = "Same as flow logs." },
    .{ .path = "flow resolve", .flags = &resolve_flags, .run = cmdResolve, .args = "<run_id> [node_id]", .min_args = 1, .max_args = 2, .help = "Choose the port of a human gate." },
    .{ .path = "flow confirm-timeout", .flags = &confirm_flags, .run = cmdConfirmTimeout, .args = "<run_id> <node_id>", .min_args = 2, .max_args = 2, .help = "Answer a possible timeout of an agent node: --action continue|cancel." },
    .{ .path = "flow resume", .flags = &resume_flags, .run = cmdResume, .args = "<run_id>", .min_args = 1, .help = "Run the interrupted or failed nodes of a run again." },
    .{ .path = "flow cancel", .flags = &cancel_flags, .run = cmdCancel, .args = "<run_id>", .min_args = 1, .help = "Cancel a run and stop its node processes." },
    .{ .path = "flow shim", .flags = &shim_flags, .run = cmdShim, .args = "<flow>", .min_args = 1, .help = "Write an executable script that runs the workflow." },
    .{ .path = "flow trust", .flags = &trust_flags, .run = cmdTrust, .args = "<flow|path>", .min_args = 1, .help = "Trust a project package after you read it (interactive terminal only)." },
    .{ .path = "flow save", .flags = &save_flags, .run = cmdSave, .args = "<file|->", .min_args = 1, .help = "Save a workflow JSON file to the catalog (same as Studio Save)." },
    .{ .path = "flow rm", .flags = &no_flags, .run = cmdRm, .args = "<flow>", .min_args = 1, .help = "Delete a saved workflow." },
    .{ .path = "flow rm-run", .flags = &no_flags, .run = cmdRmRun, .args = "<run_id>", .min_args = 1, .help = "Delete a run record and its run directory." },
    .{ .path = "flow open", .flags = &no_flags, .run = cmdOpen, .args = "<run_id> <node_id>", .min_args = 2, .max_args = 2, .help = "Open a terminal in the GUI in the working directory of a run." },
};

pub const no_flags = [_]Flag{};
pub const ls_flags = [_]Flag{
    .{ .flag = "--cwd", .value = true },
    .{ .flag = "--json" },
};
pub const inspect_flags = [_]Flag{
    .{ .flag = "--cwd", .value = true },
    .{ .flag = "--json" },
};
pub const run_flags = [_]Flag{
    .{ .flag = "--goal", .value = true },
    .{ .flag = "--prop", .value = true, .many = true },
    .{ .flag = "--cwd", .value = true },
    .{ .flag = "--human-timeout", .value = true },
    .{ .flag = "--wait-timeout", .value = true },
    .{ .flag = "--require-isolation" },
    .{ .flag = "--json" },
    .{ .flag = "--async" },
};
pub const status_flags = [_]Flag{
    .{ .flag = "--watch", .short = "-w" },
    .{ .flag = "--json" },
    .{ .flag = "--human-timeout", .value = true },
    .{ .flag = "--wait-timeout", .value = true },
};
pub const wait_flags = [_]Flag{
    .{ .flag = "--human-timeout", .value = true },
    .{ .flag = "--wait-timeout", .value = true },
    .{ .flag = "--json" },
};
pub const logs_flags = [_]Flag{
    .{ .flag = "--follow", .short = "-f" },
    .{ .flag = "--browse", .short = "-b" },
    .{ .flag = "--attempt", .value = true },
};
pub const resolve_flags = [_]Flag{
    .{ .flag = "--port", .value = true },
    .{ .flag = "--note", .value = true },
    .{ .flag = "--wait" },
    .{ .flag = "--json" },
    .{ .flag = "--human-timeout", .value = true },
    .{ .flag = "--wait-timeout", .value = true },
};
pub const resume_flags = [_]Flag{
    .{ .flag = "--retry-interrupted" },
    .{ .flag = "--retry-failed" },
    .{ .flag = "--wait" },
    .{ .flag = "--json" },
    .{ .flag = "--human-timeout", .value = true },
    .{ .flag = "--wait-timeout", .value = true },
};
pub const confirm_flags = [_]Flag{
    .{ .flag = "--action", .value = true },
    .{ .flag = "--json" },
};
pub const cancel_flags = [_]Flag{
    .{ .flag = "--reason", .value = true },
    .{ .flag = "--json" },
};
pub const shim_flags = [_]Flag{
    .{ .flag = "--dir", .value = true },
};
pub const trust_flags = [_]Flag{
    .{ .flag = "--cwd", .value = true },
};
pub const save_flags = [_]Flag{
    .{ .flag = "--json" },
};

fn timeouts(c: *Call) !args.Timeouts {
    return args.resolveTimeouts(c, args.isTty(std.Io.File.stdout()), c.p.get("--wait-timeout"), c.p.get("--human-timeout"));
}

// -- catalog ----------------------------------------------------------------------

const Meta = struct { id: []const u8 = "", name: []const u8 = "" };
const Package = struct { path: []const u8 = "", kind: []const u8 = "", id: []const u8 = "", name: []const u8 = "", state: []const u8 = "" };

fn projectPackages(c: *Call, cwd: []const u8) ![]const Package {
    const raw = try c.rpc("dag.trust.list", .{ .cwd = cwd });
    const L = struct { packages: []const Package = &.{} };
    const l = try std.json.parseFromSliceLeaky(L, c.a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    return l.packages;
}

/// `kephal flow ls` and `kephal node ls`.
pub fn listCatalog(c: *Call, kind: []const u8) !u8 {
    const cwd = try args.absPath(c.a, c.p.get("--cwd"));
    const raw = try c.rpcRaw("dag.catalog", "{}");
    const Cat = struct { workflows: []const Meta = &.{}, nodes: []const model.Plugin = &.{} };
    const cat = try std.json.parseFromSliceLeaky(Cat, c.a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    const pkgs = try projectPackages(c, cwd);
    const is_node = std.mem.eql(u8, kind, "node");
    const Row = struct { id: []const u8, name: []const u8, source: []const u8, path: ?[]const u8 = null };
    var rows: std.ArrayList(Row) = .empty;
    var skipped: std.ArrayList(Package) = .empty;
    if (is_node) {
        for (cat.nodes) |n| try rows.append(c.a, .{ .id = n.id, .name = firstLine(if (n.description.len > 0) n.description else n.name), .source = if (n.builtin) "builtin" else "catalog" });
    } else {
        for (cat.workflows) |w| try rows.append(c.a, .{ .id = w.id, .name = w.name, .source = "catalog" });
    }
    for (pkgs) |pk| if (std.mem.eql(u8, pk.kind, kind)) {
        if (std.mem.eql(u8, pk.state, "trusted")) {
            try rows.append(c.a, .{ .id = if (pk.id.len > 0) pk.id else pk.path, .name = pk.name, .source = "project", .path = pk.path });
        } else try skipped.append(c.a, pk);
    };
    if (c.p.has("--json")) {
        if (is_node) {
            try res.writeJson(c.out, .{ .nodes = rows.items, .skipped_untrusted = skipped.items });
        } else try res.writeJson(c.out, .{ .flows = rows.items, .skipped_untrusted = skipped.items });
        return args.exit_ok;
    }
    for (rows.items) |r| try c.out.print("{s}\t{s}\t{s}\n", .{ r.id, r.source, r.name });
    for (skipped.items) |sk| try c.out.print("# {s} {s} {s} at {s} (run: kephal flow trust {s})\n", .{ sk.state, sk.kind, sk.id, sk.path, sk.path });
    if (rows.items.len == 0 and skipped.items.len == 0)
        try c.out.print("# no {s}s in the catalog of {s} or in {s}/.kephal/{s}s\n", .{ kind, c.ctx.data_dir, cwd, kind });
    return args.exit_ok;
}

fn firstLine(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    return t[0 .. std.mem.indexOfScalar(u8, t, '\n') orelse t.len];
}

fn cmdLs(c: *Call) !u8 {
    return listCatalog(c, "flow");
}

/// The raw JSON of a catalog workflow, or of a project package (read here:
/// the CLI runs on the daemon host).
fn loadWorkflowJson(c: *Call, target: []const u8, cwd: []const u8) !struct { raw: []const u8, source: []const u8 } {
    const studio = try c.rpcRaw("dag.studio.get", "{}");
    const S = struct { workflows: []const Meta = &.{} };
    const s = try std.json.parseFromSliceLeaky(S, c.a, studio, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    for (s.workflows) |w| if (std.mem.eql(u8, w.id, target)) {
        const one = try c.rpc("dag.studio.get", .{ .template_id = target });
        const W = struct { workflow: std.json.Value = .null };
        const wv = try std.json.parseFromSliceLeaky(W, c.a, one, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        return .{ .raw = try std.json.Stringify.valueAlloc(c.a, wv.workflow, .{}), .source = "catalog" };
    };
    const path = (try trust.resolveAlloc(c.a, cwd, target, .workflows)) orelse return c.fail("flow \"{s}\" not found (catalog or {s}/.kephal/flows)", .{ target, cwd });
    return .{ .raw = try trust.readAlloc(c.a, path), .source = try std.fmt.allocPrint(c.a, "project {s}", .{path}) };
}

fn cmdInspect(c: *Call) !u8 {
    const cwd = try args.absPath(c.a, c.p.get("--cwd"));
    const got = try loadWorkflowJson(c, c.p.arg(0), cwd);
    if (c.p.has("--json")) {
        try c.out.print("{s}\n", .{got.raw});
        return args.exit_ok;
    }
    const wf = std.json.parseFromSliceLeaky(model.Workflow, c.a, got.raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return c.fail("flow \"{s}\" is not valid workflow JSON", .{c.p.arg(0)});
    try writeContract(c.out, c.a, wf, got.source);
    return args.exit_ok;
}

/// The FLOW.md-style contract of a workflow, derived from its JSON.
fn writeContract(w: *std.Io.Writer, a: std.mem.Allocator, wf: model.Workflow, source: []const u8) !void {
    try w.print("# {s}\n\nid: {s}\nsource: {s}\n", .{ if (wf.name.len > 0) wf.name else wf.id, wf.id, source });
    if (wf.description.len > 0) try w.print("\n{s}\n", .{wf.description});
    if (wf.properties) |props| try w.print("\nproperties (set with --prop key=value): {f}\n", .{std.json.fmt(props, .{})});
    if (wf.success_ports) |sp| try w.print("success_ports: {s}\n", .{try std.mem.join(a, ", ", sp)});
    try w.print("human_timeout_sec: {d}\n\nnodes:\n", .{if (wf.human_timeout_sec > 0) wf.human_timeout_sec else 300});
    for (wf.nodes orelse &.{}) |n| {
        try w.print("  - {s} [{s}]", .{ n.id, @tagName(model.execOf(n)) });
        if (n.title.len > 0) try w.print(" {s}", .{n.title});
        if (n.plugin_id.len > 0) try w.print(" (plugin {s})", .{n.plugin_id});
        const outs = model.outputsOf(n);
        if (outs.len > 0) try w.print(" ports: {s}", .{try std.mem.join(a, "|", outs)});
        try w.writeAll("\n");
    }
    if (wf.edges) |edges| if (edges.len > 0) {
        try w.writeAll("\nedges:\n");
        for (edges) |e| try w.print("  - {s}.{s} -> {s}{s}\n", .{ e.from, if (e.fromPort.len > 0) e.fromPort else "*", e.to, if (e.backEdge) " (loop)" else "" });
    };
    try w.print("\nrun: kephal flow run {s} --goal \"...\" [--prop key=value] [--json]\n", .{wf.id});
}

// -- run and wait -----------------------------------------------------------------

/// `kephal flow run` and `kephal node run`.
pub fn startRun(c: *Call, kind: []const u8) !u8 {
    const t = try timeouts(c);
    var props: std.json.ObjectMap = .empty;
    for (c.p.names.items, c.p.values.items) |n, v| if (std.mem.eql(u8, n, "--prop")) {
        const eq = std.mem.indexOfScalar(u8, v, '=') orelse return c.usage(c.sub, "invalid --prop \"{s}\": expected key=value", .{v});
        const key = std.mem.trim(u8, v[0..eq], " \t");
        if (key.len == 0) return c.usage(c.sub, "invalid --prop \"{s}\": empty key", .{v});
        try props.put(c.a, key, .{ .string = v[eq + 1 ..] });
    };
    const cwd = try args.absPath(c.a, c.p.get("--cwd"));
    const raw = try c.rpc("dag.run.start", .{
        .target = c.p.arg(0),
        .kind = kind,
        .goal = c.p.get("--goal"),
        .cwd = cwd,
        .props = std.json.Value{ .object = props },
        .depth = args.nextDepth(),
        .require_isolation = c.p.has("--require-isolation"),
        // Stored on the run so other waiters (MCP flow_wait, GUI) honor it (Go flow.go).
        .human_timeout_sec = t.human_sec,
        .lead_agent = args.callerAgent(),
        .caller_kind = "cli",
        .caller_pane_id = args.env("KEPHAL_PANE_ID"),
    });
    const snap = try res.parseSnapshot(c.a, raw);
    const json = c.p.has("--json");
    if (json and c.p.has("--async")) {
        try res.writeJson(c.out, .{ .status = "started", .run_id = snap.run.id });
        return args.exit_ok;
    }
    if (!json) {
        // The receipt comes first, so a caller that is killed can still wait.
        try c.out.print("status: started\nrun_id: {s}\n", .{snap.run.id});
        try c.out.flush();
    }
    if (c.p.has("--async")) return args.exit_ok;
    return res.waitAndRender(c, snap.run.id, t, json);
}

fn cmdRun(c: *Call) !u8 {
    return startRun(c, "flow");
}

fn cmdWait(c: *Call) !u8 {
    return res.waitAndRender(c, c.p.arg(0), try timeouts(c), c.p.has("--json"));
}

fn cmdStatus(c: *Call) !u8 {
    const json = c.p.has("--json");
    const id = c.p.arg(0);
    if (id.len == 0) {
        if (c.p.has("--watch")) return c.usage(c.sub, "-w/--watch requires a run_id", .{});
        const raw = try c.rpc("dag.run.list", .{ .limit = 20 });
        if (json) {
            try c.out.print("{s}\n", .{raw});
            return args.exit_ok;
        }
        const L = struct { runs: []const res.Run = &.{} };
        const l = try std.json.parseFromSliceLeaky(L, c.a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        if (l.runs.len == 0) try c.out.writeAll("no runs\n");
        for (l.runs) |r| try c.out.print("{s}\t{s}\t{s}\t{s}\n", .{ r.id, r.state, r.workflow_name orelse r.workflow_id orelse "", firstLine(r.summary orelse r.goal orelse "") });
        return args.exit_ok;
    }
    if (c.p.has("--watch")) return res.waitAndRender(c, id, try timeouts(c), json);
    _ = try res.render(c, try c.rpc("dag.run.get", .{ .run_id = id }), false, json);
    return args.exit_ok;
}

// -- gates, resume, cancel ----------------------------------------------------------

fn cmdResolve(c: *Call) !u8 {
    const port = std.mem.trim(u8, c.p.get("--port"), " \t");
    if (port.len == 0) return c.usage(c.sub, "--port is required", .{});
    const id = c.p.arg(0);
    const t = if (c.p.has("--wait")) try timeouts(c) else undefined;
    _ = try c.rpc("dag.run.resolve", .{ .run_id = id, .node_id = c.p.arg(1), .port = port, .note = c.p.get("--note") });
    if (c.p.has("--wait")) return res.waitAndRender(c, id, t, c.p.has("--json"));
    return receipt(c, "resolved", id);
}

fn cmdResume(c: *Call) !u8 {
    const id = c.p.arg(0);
    const t = if (c.p.has("--wait")) try timeouts(c) else undefined;
    const snap = try res.parseSnapshot(c.a, try c.rpc("dag.run.get", .{ .run_id = id }));
    if (std.mem.eql(u8, snap.run.state, "failed") and !c.p.has("--retry-failed"))
        return c.fail("run {s} failed; pass --retry-failed to run its failed nodes again", .{id});
    // An interrupted run always runs its interrupted nodes again; --retry-interrupted
    // states that intent and is accepted for the resume_cmd of section 9.1.
    _ = try c.rpc("dag.run.resume", .{ .run_id = id });
    if (c.p.has("--wait")) return res.waitAndRender(c, id, t, c.p.has("--json"));
    return receipt(c, "resumed", id);
}

/// Answer a possible_timeout attention (dag.node.confirm_timeout).
fn cmdConfirmTimeout(c: *Call) !u8 {
    const action = std.mem.trim(u8, c.p.get("--action"), " \t");
    if (!std.mem.eql(u8, action, "continue") and !std.mem.eql(u8, action, "cancel"))
        return c.usage(c.sub, "--action must be continue or cancel", .{});
    const id = c.p.arg(0);
    _ = try c.rpc("dag.node.confirm_timeout", .{ .run_id = id, .node_id = c.p.arg(1), .action = action });
    return receipt(c, if (std.mem.eql(u8, action, "continue")) "continued" else "cancelling", id);
}

fn cmdCancel(c: *Call) !u8 {
    const id = c.p.arg(0);
    _ = try c.rpc("dag.run.cancel", .{ .run_id = id, .reason = c.p.get("--reason") });
    return receipt(c, "cancelled", id);
}

fn receipt(c: *Call, status: []const u8, id: []const u8) !u8 {
    if (c.p.has("--json")) {
        try res.writeJson(c.out, .{ .status = status, .run_id = id });
    } else try c.out.print("status: {s}\nrun_id: {s}\n", .{ status, id });
    return args.exit_ok;
}

// -- logs -----------------------------------------------------------------------------

const LogReply = struct {
    run_state: []const u8 = "",
    node_id: []const u8 = "",
    title: []const u8 = "",
    exec: []const u8 = "",
    attempt: i64 = 0,
    attempts: i64 = 0,
    state: []const u8 = "",
    summary: []const u8 = "",
    @"error": []const u8 = "",
    offset: i64 = 0,
    data: []const u8 = "",
    done: bool = false,
};

fn cmdLogs(c: *Call) !u8 {
    const id = c.p.arg(0);
    var node_id = c.p.arg(1);
    var attempt: i64 = 0;
    if (c.p.get("--attempt").len > 0) {
        attempt = std.fmt.parseInt(i64, c.p.get("--attempt"), 10) catch 0;
        if (attempt <= 0) return c.usage(c.sub, "invalid --attempt value \"{s}\"", .{c.p.get("--attempt")});
    }
    const follow = c.p.has("--follow");
    const browse = c.p.has("--browse");
    if (follow) args.catchSignals();
    var offset: i64 = 0;
    var printed = false;
    while (true) {
        const raw = try c.rpc("dag.run.log", .{ .run_id = id, .node_id = node_id, .attempt = attempt, .offset = offset, .all = browse });
        const r = try std.json.parseFromSliceLeaky(LogReply, c.a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        node_id = r.node_id;
        if (r.data.len > 0) {
            try c.out.writeAll(r.data);
            try c.out.flush();
            printed = true;
        }
        offset = r.offset;
        const run_active = res.isActive(r.run_state) or std.mem.eql(u8, r.run_state, "waiting_human");
        if (!follow or args.interrupted.load(.acquire)) {
            if (!r.done and r.data.len > 0 and !follow) continue; // more bytes than one reply
            if (!printed and r.summary.len > 0) try c.out.print("{s}\n", .{r.summary});
            break;
        }
        if (r.done) {
            // A loop or retry can start a newer attempt of the same node.
            if (attempt == 0 and r.attempts > r.attempt) {
                offset = 0;
                continue;
            }
            break;
        }
        if (r.attempt == 0 and !run_active) break;
        args.io().sleep(.fromMilliseconds(300), .awake) catch {};
    }
    return args.exit_ok;
}

// -- shim, trust ----------------------------------------------------------------------

fn safeShimId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128 or std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    for (id) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.')) return false;
    return true;
}

fn cmdShim(c: *Call) !u8 {
    const id = c.p.arg(0);
    if (!safeShimId(id)) return c.fail("invalid flow identifier \"{s}\" for a shim file name (use letters, digits, '-', '_' and '.')", .{id});
    const dir = try args.absPath(c.a, if (c.p.get("--dir").len > 0) c.p.get("--dir") else "scripts");
    const io = args.io();
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const target = try std.fs.path.join(c.a, &.{ dir, id });
    const f = std.Io.Dir.cwd().createFile(io, target, .{ .exclusive = true, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o755) }) catch |e| switch (e) {
        error.PathAlreadyExists => return c.fail("shim target {s} already exists; refusing to overwrite", .{target}),
        else => return e,
    };
    defer f.close(io);
    const script = try std.fmt.allocPrint(c.a, "#!/usr/bin/env sh\nset -eu\nexec kephal flow run '{s}' \"$@\"\n", .{id});
    try f.writeStreamingAll(io, script);
    try c.out.print("{s}\n", .{target});
    return args.exit_ok;
}

/// Show what a project package runs, ask the person, then record the trust.
/// Only an interactive terminal can confirm: an agent cannot trust its own package.
fn cmdTrust(c: *Call) !u8 {
    if (!args.isTty(std.Io.File.stdin()))
        return c.fail("kephal flow trust requires an interactive terminal (stdin must be a TTY); refusing a non-interactive trust confirmation", .{});
    const cwd = try args.absPath(c.a, c.p.get("--cwd"));
    const target = c.p.arg(0);
    var kind: trust.Kind = .workflows;
    const path = (try trust.resolveAlloc(c.a, cwd, target, .workflows)) orelse blk: {
        kind = .nodes;
        break :blk (try trust.resolveAlloc(c.a, cwd, target, .nodes)) orelse
            return c.fail("could not locate a project package \"{s}\" (a .json path, or an id under {s}/.kephal/flows or .kephal/nodes)", .{ target, cwd });
    };
    const bytes = try trust.readAlloc(c.a, path);
    const hash = try trust.hashAlloc(c.a, bytes);
    try c.out.print("Package: {s}\n{s}\n", .{ path, hash });
    try describePackage(c, kind, bytes);
    try c.out.writeAll("Trust this package? [y/N]: ");
    try c.out.flush();
    var buf: [64]u8 = undefined;
    const n = std.Io.File.stdin().readStreaming(args.io(), &.{&buf}) catch 0;
    const ans = std.mem.trim(u8, buf[0..n], " \t\r\n");
    if (!(std.ascii.eqlIgnoreCase(ans, "y") or std.ascii.eqlIgnoreCase(ans, "yes")))
        return c.fail("trust confirmation cancelled", .{});
    const raw = try c.rpc("dag.trust.set", .{ .path = path, .kind = if (kind == .nodes) "node" else "flow", .trusted = true });
    const R = struct { hash: []const u8 = "" };
    const r = try std.json.parseFromSliceLeaky(R, c.a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    // The daemon hashed the file again; a change after the display is refused.
    if (!std.mem.eql(u8, r.hash, hash)) {
        _ = try c.rpc("dag.trust.set", .{ .path = path, .kind = if (kind == .nodes) "node" else "flow", .trusted = false });
        return c.fail("{s} changed while you read it; nothing is trusted", .{path});
    }
    try c.out.print("trusted: {s}\n", .{path});
    return args.exit_ok;
}

/// The runners and commands of a package, so the person sees what it runs.
fn describePackage(c: *Call, kind: trust.Kind, bytes: []const u8) !void {
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    if (kind == .nodes) {
        const p = std.json.parseFromSliceLeaky(model.Plugin, c.a, bytes, opts) catch return c.out.writeAll("(not valid node JSON)\n");
        try c.out.print("Runner: {s} {s}\n", .{ p.runner.kind, p.runner.runtime });
        if (p.runner.command) |cmd| try c.out.print("Command: {s}\n", .{try std.mem.join(c.a, " ", cmd)});
        if (p.script_body.len > 0) try c.out.print("Script {s}:\n{s}\n", .{ p.script_name, p.script_body });
        return;
    }
    const wf = std.json.parseFromSliceLeaky(model.Workflow, c.a, bytes, opts) catch return c.out.writeAll("(not valid workflow JSON)\n");
    for (wf.nodes orelse &.{}) |n| {
        try c.out.print("  {s} [{s}]", .{ n.id, @tagName(model.execOf(n)) });
        if (n.runner.len > 0) try c.out.print(" runner={s}", .{n.runner});
        if (n.plugin_id.len > 0) try c.out.print(" plugin={s}", .{n.plugin_id});
        if (model.execOf(n) == .shell and n.prompt.len > 0) try c.out.print(" command: {s}", .{n.prompt});
        try c.out.writeAll("\n");
    }
}

// -- catalog edits and GUI terminal --------------------------------------------------

/// JSON text of a file, or of stdin for "-".
pub fn readInput(c: *Call, path: []const u8) ![]const u8 {
    if (std.mem.eql(u8, path, "-")) {
        var out: std.ArrayList(u8) = .empty;
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = try std.Io.File.stdin().readStreaming(args.io(), &.{&buf});
            if (n == 0) break;
            try out.appendSlice(c.a, buf[0..n]);
        }
        return out.items;
    }
    return std.Io.Dir.cwd().readFileAlloc(args.io(), path, c.a, .limited(8 << 20)) catch |e|
        return c.fail("cannot read {s}: {s}", .{ path, @errorName(e) });
}

fn cmdSave(c: *Call) !u8 {
    const raw = try readInput(c, c.p.arg(0));
    const out = try c.rpcRaw("dag.workflow.save", raw);
    if (c.p.has("--json")) {
        try c.out.print("{s}\n", .{out});
        return args.exit_ok;
    }
    const W = struct { id: []const u8 = "", name: []const u8 = "" };
    const S = struct { workflow: W = .{} };
    const s = try std.json.parseFromSliceLeaky(S, c.a, out, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    try c.out.print("saved: {s}\n", .{s.workflow.id});
    return args.exit_ok;
}

fn cmdRm(c: *Call) !u8 {
    _ = try c.rpc("dag.workflow.delete", .{ .id = c.p.arg(0) });
    try c.out.print("deleted: {s}\n", .{c.p.arg(0)});
    return args.exit_ok;
}

fn cmdRmRun(c: *Call) !u8 {
    _ = try c.rpc("dag.run.delete", .{ .run_id = c.p.arg(0) });
    try c.out.print("deleted: {s}\n", .{c.p.arg(0)});
    return args.exit_ok;
}

fn cmdOpen(c: *Call) !u8 {
    const raw = try c.rpc("dag.node.open_terminal", .{ .run_id = c.p.arg(0), .node_id = c.p.arg(1), .mode = "attach" });
    try c.out.print("{s}\n", .{raw});
    return args.exit_ok;
}

test {
    _ = res;
    _ = args;
    _ = @import("dag.zig");
    _ = @import("node.zig");
}
