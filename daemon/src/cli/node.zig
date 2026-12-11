//! `kephal node`: node plugins as black-box commands (Agent as CLI).
//! `node run` starts a one-node run with the flags of `flow run`.
const std = @import("std");
const cli = @import("registry.zig");
const args = @import("args.zig");
const res = @import("dag_result.zig");
const flow = @import("flow.zig");
const model = @import("../dag/model.zig");
const trust = @import("../dag/trust.zig");
const Call = args.Call;
const Flag = args.Flag;

pub const commands = [_]cli.Command{
    .{ .command = "node", .run = run },
};

fn run(ctx: *const cli.Ctx) anyerror!u8 {
    return args.dispatchGroup(ctx, "node", &subs);
}

pub const subs = [_]args.Sub{
    .{ .path = "node ls", .flags = &flow.ls_flags, .run = cmdLs, .max_args = 0, .help = "List node plugins and the project nodes under --cwd." },
    .{ .path = "node inspect", .flags = &flow.inspect_flags, .run = cmdInspect, .args = "<node|path>", .min_args = 1, .help = "Show the contract of one node plugin." },
    .{ .path = "node run", .flags = &flow.run_flags, .run = cmdRun, .args = "<node|path>", .min_args = 1, .help = "Run one node plugin as a one-node workflow (exit 0/1/2/3)." },
    .{ .path = "node save", .flags = &flow.no_flags, .run = cmdSave, .args = "<file|->", .min_args = 1, .help = "Save a node plugin JSON file to the catalog." },
    .{ .path = "node rm", .flags = &flow.no_flags, .run = cmdRm, .args = "<node>", .min_args = 1, .help = "Delete a node plugin." },
    .{ .path = "node launch", .flags = &launch_flags, .run = cmdLaunch, .args = "<node>", .min_args = 1, .help = "Open the node runner CLI with its prompt in a GUI terminal." },
};

pub const launch_flags = [_]Flag{
    .{ .flag = "--project", .value = true },
};

fn cmdLs(c: *Call) !u8 {
    return flow.listCatalog(c, "node");
}

/// The plugin JSON of a catalog node or of a project node package.
fn loadPlugin(c: *Call, target: []const u8, cwd: []const u8) !struct { raw: []const u8, source: []const u8 } {
    const raw = try c.rpcRaw("dag.catalog", "{}");
    const Cat = struct { nodes: []const std.json.Value = &.{} };
    const cat = try std.json.parseFromSliceLeaky(Cat, c.a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    for (cat.nodes) |n| if (n == .object) if (n.object.get("id")) |id| if (id == .string and std.mem.eql(u8, id.string, target))
        return .{ .raw = try std.json.Stringify.valueAlloc(c.a, n, .{}), .source = "catalog" };
    const path = (try trust.resolveAlloc(c.a, cwd, target, .nodes)) orelse return c.fail("node \"{s}\" not found (catalog or {s}/.kephal/nodes)", .{ target, cwd });
    return .{ .raw = try trust.readAlloc(c.a, path), .source = try std.fmt.allocPrint(c.a, "project {s}", .{path}) };
}

fn cmdInspect(c: *Call) !u8 {
    const cwd = try args.absPath(c.a, c.p.get("--cwd"));
    const got = try loadPlugin(c, c.p.arg(0), cwd);
    if (c.p.has("--json")) {
        try c.out.print("{s}\n", .{got.raw});
        return args.exit_ok;
    }
    const p = std.json.parseFromSliceLeaky(model.Plugin, c.a, got.raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return c.fail("node \"{s}\" is not valid node JSON", .{c.p.arg(0)});
    const w = c.out;
    try w.print("# {s}\n\nid: {s}\nsource: {s}\n", .{ if (p.name.len > 0) p.name else p.id, p.id, got.source });
    if (p.description.len > 0) try w.print("\n{s}\n", .{p.description});
    try w.print("\nrunner: {s}", .{if (p.runner.kind.len > 0) p.runner.kind else "agent"});
    if (p.runner.runtime.len > 0) try w.print(" ({s})", .{p.runner.runtime});
    try w.writeAll("\n");
    if (p.inputs) |x| try w.print("inputs: {s}\n", .{try std.mem.join(c.a, ", ", x)});
    if (p.outputs) |x| try w.print("ports: {s}\n", .{try std.mem.join(c.a, "|", x)});
    if (p.properties) |props| try w.print("properties (set with --prop key=value): {f}\n", .{std.json.fmt(props, .{})});
    if (p.script_name.len > 0) try w.print("script: {s}\n", .{p.script_name});
    try w.print("\nrun: kephal node run {s} --goal \"...\" [--prop key=value] [--json]\n", .{p.id});
    return args.exit_ok;
}

fn cmdRun(c: *Call) !u8 {
    return flow.startRun(c, "node");
}

fn cmdSave(c: *Call) !u8 {
    const raw = try flow.readInput(c, c.p.arg(0));
    _ = try c.rpcRaw("dag.node.save", raw);
    const P = struct { id: []const u8 = "" };
    const p = std.json.parseFromSliceLeaky(P, c.a, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch P{};
    try c.out.print("saved: {s}\n", .{p.id});
    return args.exit_ok;
}

fn cmdRm(c: *Call) !u8 {
    _ = try c.rpc("dag.node.delete", .{ .id = c.p.arg(0) });
    try c.out.print("deleted: {s}\n", .{c.p.arg(0)});
    return args.exit_ok;
}

/// Same as the Launch button of the Studio inspector (dag.node.launch).
fn cmdLaunch(c: *Call) !u8 {
    const got = try loadPlugin(c, c.p.arg(0), try args.absPath(c.a, ""));
    const p = std.json.parseFromSliceLeaky(model.Plugin, c.a, got.raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        return c.fail("node \"{s}\" is not valid node JSON", .{c.p.arg(0)});
    const raw = try c.rpc("dag.node.launch", .{
        .project_id = c.p.get("--project"),
        .title = if (p.name.len > 0) p.name else p.id,
        .kind = p.runner.kind,
        .runner = p.runner.runtime,
        .desc = p.description,
    });
    try c.out.print("{s}\n", .{raw});
    return args.exit_ok;
}

test {
    _ = res;
}
