//! Human and script entry point for the same workspace service as MCP. Host
//! commands resolve one binding before dispatch. Agent subprocesses inherit
//! the binding they were started with and cannot silently follow a switch.
const std = @import("std");
const cli = @import("registry.zig");
const args = cli.args;
const Str = []const u8;
const eq = @import("../agenticfs/path.zig").eq;
const Action = enum { status, enable, disable, configure, new, switch_to, activate, checkpoint, files, @"suspend", @"export", preview, verify, apply, recover, maintain, cache };
pub const commands = [_]cli.Command{.{ .command = "workspace", .run = run }};

const sub = args.Sub{
    .path = "workspace",
    .args = "<action> [ID] [JSON]",
    .min_args = 1,
    .max_args = 3,
    .flags = &.{
        .{ .flag = "--project-id", .value = true },
        .{ .flag = "--binding", .value = true },
        .{ .flag = "--exclusive" },
        .{ .flag = "--confirm" },
    },
    .run = perform,
    .help =
    \\  status | enable | disable   Global agenticFS switch for all projects. No project required.
    \\Use --thread-id ID for workspace operations or --project-id ID for project storage.
    \\  status | configure JSON     Storage options are separate from the global switch.
    \\  new [JSON] | switch [previous|local|ID] | activate | checkpoint [JSON] | files [JSON]
    \\  suspend [--exclusive] | export | preview [JSON] | maintain [JSON] | cache JSON
    \\  new '{"import_files":["src/main.zig","build.zig"]}' for a plain folder.
    \\  preview '{"target":"main","paths":["src/main.zig"]}' previews a direct merge into the project folder.
    \\  The default target is the parent. Add "include_parent":true only to include inherited edits.
    \\  verify ID '{"argv":["zig","build","test"]}' | apply ID --confirm | recover ID --confirm
    \\  maintain '{"release":{"kind":"workspace","id":"ID"}}' for a dry run.
    \\  To confirm, include its proof inside release and pass --confirm. Host only.
    \\  maintain '{"global_cache":{}}' inspects idle grants across projects.
    \\  Add collect:true and --confirm to enforce the global budget.
    \\--exclusive asserts that all external users of the running directory have stopped.
    \\  suspend '{"private_files":[".env.local"]}' --exclusive preserves named private text files separately.
    \\  suspend '{"keep_sources":true}' --exclusive keeps original file identities while the cache becomes idle.
    \\--binding pins a previous status token. --command-id identifies a single retryable operation.
    ,
};

fn run(ctx: *const cli.Ctx) anyerror!u8 {
    return args.runSub(ctx, sub, ctx.args);
}

fn env(key: [*:0]const u8) Str {
    return if (std.c.getenv(key)) |ptr| std.mem.span(ptr) else "";
}

fn perform(c: *args.Call) anyerror!u8 {
    const pos = c.p.positionals.items;
    const action = if (eq(pos[0], "switch")) Action.switch_to else std.meta.stringToEnum(Action, pos[0]) orelse return c.usage(sub, "unknown workspace action {s}", .{pos[0]});
    const inherited = env("KEPHAL_THREAD_ID");
    const from_agent = inherited.len != 0 and (env("KEPHAL_WORKSPACE_TOKEN").len != 0 or std.c.getenv("KEPHAL_WORKSPACE_BINDING") != null);
    const thread = if (c.ctx.thread_id.len != 0) c.ctx.thread_id else inherited;
    const project = c.p.get("--project-id");
    if (from_agent and !eq(thread, inherited)) return c.fail("the current agent is bound to another thread", .{});
    const key: ?Str = switch (action) {
        .switch_to => "workspace_id",
        .verify, .apply => "candidate_id",
        .recover => "journal_id",
        else => null,
    };
    const has_id = key != null and pos.len >= 2 and !std.mem.startsWith(u8, pos[1], "{");
    const start: usize = if (has_id) 2 else 1;
    if (pos.len > start + 1) return c.usage(sub, "unexpected workspace arguments", .{});
    const input = if (pos.len > start) pos[start] else "{}";
    var json = std.json.parseFromSliceLeaky(std.json.Value, c.a, input, .{ .allocate = .alloc_always }) catch return c.usage(sub, "expected a JSON object", .{});
    if (json != .object) return c.usage(sub, "expected a JSON object", .{});
    const fields = &json.object;
    if (thread.len == 0 and switch (action) {
        .status, .enable, .disable => false,
        .configure => project.len == 0 and !fields.contains("enabled"),
        .maintain => project.len == 0,
        else => true,
    }) return c.usage(sub, "missing --thread-id", .{});
    for ([_]Str{ "ThreadID", "ProjectID", "FromAgent", "WorkspaceToken", "RequestID", "confirm", "exclusive" }) |k|
        if (fields.contains(k)) return c.usage(sub, "use command flags instead of {s}", .{k});
    if (has_id) try fields.put(c.a, key.?, .{ .string = pos[1] });
    if (key != null and action != .switch_to and !fields.contains(key.?)) return c.usage(sub, "missing {s}", .{key.?});
    if (c.p.has("--exclusive") and (from_agent or action != .@"suspend")) return c.usage(sub, "--exclusive is only for host suspension", .{});
    const releasing = action == .maintain and fields.contains("release");
    const global_policy = action == .maintain and fields.contains("global_cache");
    if (releasing and from_agent) return c.usage(sub, "release is a host-only operation", .{});
    if (!releasing and !global_policy and c.p.has("--confirm") != (action == .apply or action == .recover))
        return c.usage(sub, "apply and recover require --confirm", .{});
    if (action == .enable or action == .disable) try fields.put(c.a, "enabled", .{ .bool = action == .enable });
    if (c.p.has("--confirm")) try fields.put(c.a, "confirm", .{ .bool = true });
    if (c.p.has("--exclusive")) try fields.put(c.a, "exclusive", .{ .bool = true });
    if (thread.len > 0) try fields.put(c.a, "ThreadID", .{ .string = thread });
    if (project.len > 0) try fields.put(c.a, "ProjectID", .{ .string = project });
    if (from_agent) try fields.put(c.a, "FromAgent", .{ .bool = true });
    if (c.ctx.command_id.len > 0) try fields.put(c.a, "RequestID", .{ .string = c.ctx.command_id });
    if (action != .status and thread.len > 0) {
        const token = if (from_agent) env("KEPHAL_WORKSPACE_BINDING") else if (c.p.has("--binding")) c.p.get("--binding") else blk: {
            const reply = try c.rpc("agenticfs.status", .{ .ThreadID = thread });
            const status = try std.json.parseFromSliceLeaky(struct { protocol: u32, workspace_token: Str }, c.a, reply, .{ .ignore_unknown_fields = true });
            if (status.protocol != 1) return c.fail("unsupported workspace protocol", .{});
            break :blk status.workspace_token;
        };
        try fields.put(c.a, "WorkspaceToken", .{ .string = token });
    }
    const name: Str = switch (action) {
        .enable, .disable => "configure",
        .switch_to => "switch",
        else => @tagName(action),
    };
    const result = try c.rpc(try std.mem.concat(c.a, u8, &.{ "agenticfs.", name }), json);
    try args.printJson(c.a, c.out, result);
    return args.exit_ok;
}
