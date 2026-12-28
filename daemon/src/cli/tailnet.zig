//! Independent of the standalone "relay" and DAG "node" commands.
const std = @import("std");
const cli = @import("registry.zig");
const args = @import("args.zig");
const wire = @import("shared").protocol.Tailnet;
const gateway = @import("../core/rpc/tailnet.zig");
const Call = args.Call;
const Str = []const u8;
const M = wire.Methods;
const mode_arg = "<lan|system|embedded>";

pub const commands = [_]cli.Command{.{ .command = "tailnet", .run = run }};

fn run(ctx: *const cli.Ctx) anyerror!u8 {
    return args.dispatchGroup(ctx, "tailnet", &subs);
}

const config_flags = [_]args.Flag{
    .{ .flag = "--hostname", .value = true }, .{ .flag = "--port", .value = true }, .{ .flag = "--derp-only" }, .{ .flag = "--direct" },
};
const status_flags = [_]args.Flag{.{ .flag = "--include-login" }};
const invite_flags = [_]args.Flag{
    .{ .flag = "--control" }, .{ .flag = "--approve" }, .{ .flag = "--scope", .value = true }, .{ .flag = "--all-threads" }, .{ .flag = "--code-only" },
};
const queue_flags = [_]args.Flag{.{ .flag = "--queue" }};
const outbox_flags = [_]args.Flag{
    .{ .flag = "--retry", .value = true }, .{ .flag = "--cancel", .value = true }, .{ .flag = "--dismiss", .value = true }, .{ .flag = "--find", .value = true },
};
pub const subs = [_]args.Sub{
    .{ .path = "tailnet status", .flags = &status_flags, .run = status, .max_args = 0, .help = "Show LAN and Tailscale connections, stable device IDs and Kephal peers. --include-login reveals the local authorization URL." },
    .{ .path = "tailnet enable", .flags = &config_flags, .run = enable, .args = mode_arg, .min_args = 1, .help = "Enable LAN discovery, system Tailscale or independent login. Embedded options include --hostname, --direct and --derp-only." },
    .{ .path = "tailnet disable", .flags = &.{}, .run = disable, .args = mode_arg, .min_args = 1, .help = "Disconnect this transport without forgetting its identity or grants." },
    .{ .path = "tailnet login", .flags = &config_flags, .run = login, .max_args = 0, .help = "Start an independent login and print the browser authorization URL when required." },
    .{ .path = "tailnet logout", .flags = &.{}, .run = logout, .max_args = 0, .help = "Sign out the embedded device and remove its grants. System Tailscale is unchanged." },
    .{ .path = "tailnet invite", .flags = &invite_flags, .run = invite, .args = mode_arg ++ " DEVICE_ID", .min_args = 2, .max_args = 2, .help = "Issue a ten-minute invitation for one device. Default access is read-only. Choose --scope THREAD_ID or --all-threads (including future conversations). --control and --approve grant separate permissions." },
    .{ .path = "tailnet pair", .flags = &.{}, .run = pair, .args = mode_arg, .min_args = 1, .help = "Read an invitation from stdin and pair with the specified Kephal host." },
    .{ .path = "tailnet revoke", .flags = &.{}, .run = revoke, .args = "PEER_ID", .min_args = 1, .help = "Revoke one grant, pending invitation or outgoing pairing." },
    .{ .path = "tailnet call", .flags = &.{}, .run = call, .args = "PEER_ID METHOD [JSON|-]", .min_args = 2, .max_args = 3, .help = "Call ping, events, sync, snapshot, history, thread.create, run.send, run.steer, run.cancel, approval.decide or command.receipt. Use --command-id for mutations." },
    .{ .path = "tailnet sync", .flags = &.{}, .run = sync, .args = "PEER_ID [THREAD_ID]", .min_args = 1, .max_args = 2, .help = "List shared conversations, or fetch the current tail of a conversation." },
    .{ .path = "tailnet send", .flags = &queue_flags, .run = send, .args = "PEER_ID THREAD_ID TEXT", .min_args = 3, .max_args = 3, .help = "Send text to the host. --queue stores it locally for up to 30 minutes until accepted. Pass --command-id to choose an idempotency key, or - for text on stdin." },
    .{ .path = "tailnet outbox", .flags = &outbox_flags, .run = outbox, .args = "PEER_ID THREAD_ID", .min_args = 2, .max_args = 2, .help = "Inspect local delivery, or choose --find, --retry, --cancel or --dismiss followed by a command ID. Only unambiguous queued messages can be canceled." },
    .{ .path = "tailnet receipt", .flags = &.{}, .run = receipt, .args = "PEER_ID COMMAND_ID", .min_args = 2, .max_args = 2, .help = "Check a previous remote command without repeating it." },
};

fn mode(c: *Call) !wire.Mode {
    return std.meta.stringToEnum(wire.Mode, c.p.arg(0)) orelse c.fail("choose lan, system or embedded", .{});
}
fn stdin(c: *Call, limit: usize) !Str {
    var buf: [4096]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(args.io(), &buf);
    return input.interface.allocRemaining(c.a, .limited(limit)) catch c.fail("cannot read stdin within {d} bytes", .{limit});
}
fn show(c: *Call, bytes: Str) !u8 {
    try args.printJson(c.a, c.ctx.out, bytes);
    return args.exit_ok;
}
fn status(c: *Call) !u8 {
    return show(c, try c.rpc(M.status, wire.StatusParams{ .include_login = c.p.has("--include-login") }));
}
fn configure(c: *Call, kind: wire.Mode) !Str {
    var cfg = wire.Config{ .mode = kind, .enabled = true };
    if (c.p.has("--hostname")) cfg.hostname = c.p.get("--hostname");
    if (c.p.has("--port")) cfg.port = std.fmt.parseInt(u16, c.p.get("--port"), 10) catch return c.fail("invalid UDP port", .{});
    if (c.p.has("--direct") and c.p.has("--derp-only")) return c.fail("choose either --direct or --derp-only", .{});
    if (c.p.has("--direct") or c.p.has("--derp-only")) cfg.direct = c.p.has("--direct");
    return c.rpc(M.config, cfg);
}
fn enable(c: *Call) !u8 {
    return show(c, try configure(c, try mode(c)));
}
fn disable(c: *Call) !u8 {
    return show(c, try c.rpc(M.config, wire.Config{ .mode = try mode(c), .enabled = false }));
}
fn login(c: *Call) !u8 {
    var body = try configure(c, .embedded);
    for (0..60) |_| {
        var arena = std.heap.ArenaAllocator.init(c.a);
        defer arena.deinit();
        const st = try std.json.parseFromSliceLeaky(wire.Status, arena.allocator(), body, .{ .ignore_unknown_fields = true });
        for (st.networks) |network| if (network.mode == .embedded and !std.mem.eql(u8, network.state, "starting")) return show(c, body);
        try args.io().sleep(.fromMilliseconds(200), .awake);
        body = try c.rpc(M.status, wire.StatusParams{ .include_login = true });
    }
    return show(c, body);
}
fn logout(c: *Call) !u8 {
    return show(c, try c.rpcRaw(M.logout, "{}"));
}
fn invite(c: *Call) !u8 {
    const params = wire.InviteParams{
        .mode = try mode(c),
        .device_id = c.p.arg(1),
        .thread_id = c.p.get("--scope"),
        .all_threads = c.p.has("--all-threads"),
        .control = c.p.has("--control"),
        .approve = c.p.has("--approve"),
    };
    if (!params.validScope() or (params.all_threads and c.p.has("--scope")))
        return c.fail("choose --scope THREAD_ID or --all-threads", .{});
    const body = try c.rpc(M.invite, params);
    if (!c.p.has("--code-only")) return show(c, body);
    const response = try std.json.parseFromSliceLeaky(wire.Invite, c.a, body, .{});
    try c.ctx.out.print("{s}\n", .{response.code});
    return args.exit_ok;
}
fn pair(c: *Call) !u8 {
    const kind = try mode(c);
    const code = std.mem.trim(u8, try stdin(c, 4096), " \t\r\n");
    if (code.len == 0) return c.fail("an invitation is required on stdin", .{});
    return show(c, try c.rpc(M.pair, wire.PairParams{ .mode = kind, .code = code }));
}
fn revoke(c: *Call) !u8 {
    return show(c, try c.rpc(M.revoke, wire.RevokeParams{ .peer_id = c.p.arg(0) }));
}

fn remote(c: *Call, method: Str, params: anytype) !u8 {
    if (!gateway.allowed(method)) return c.fail("unsupported remote method {s}", .{method});
    const id = if (gateway.mutation(method)) try commandId(c) else c.ctx.command_id;
    return show(c, try c.rpc(M.call, .{ .peer_id = c.p.arg(0), .method = method, .command_id = id, .params = params }));
}
fn call(c: *Call) !u8 {
    const text = c.p.arg(2);
    const bytes = if (std.mem.eql(u8, text, "-")) try stdin(c, 512 << 10) else if (text.len == 0) "{}" else text;
    const params = std.json.parseFromSliceLeaky(std.json.Value, c.a, bytes, .{}) catch return c.fail("expected JSON parameters", .{});
    return remote(c, c.p.arg(1), params);
}
fn sync(c: *Call) !u8 {
    return remote(c, "sync", wire.SyncParams{ .ThreadID = c.p.arg(1) });
}
fn send(c: *Call) !u8 {
    const text = c.p.arg(2);
    const body = if (std.mem.eql(u8, text, "-")) try stdin(c, 256 << 10) else text;
    if (!c.p.has("--queue")) return remote(c, "run.send", wire.RunParams{ .ThreadID = c.p.arg(1), .Text = body });
    return show(c, try c.rpc(M.enqueue, wire.EnqueueParams{
        .peer_id = c.p.arg(0),
        .thread_id = c.p.arg(1),
        .command_id = try commandId(c),
        .text = body,
    }));
}

fn commandId(c: *Call) !Str {
    if (c.ctx.command_id.len > 0) return c.ctx.command_id;
    const id = try @import("../tailnet/state.zig").randomHex(c.a, args.io(), 16);
    try c.err.print("Command ID {s}\n", .{id});
    try c.err.flush();
    return id;
}

fn outbox(c: *Call) !u8 {
    var params = wire.OutboxParams{ .peer_id = c.p.arg(0), .thread_id = c.p.arg(1) };
    inline for (outbox_flags) |flag| {
        if (c.p.has(flag.flag)) {
            if (params.command_id.len != 0) return c.fail("choose one outbox operation", .{});
            params.command_id = c.p.get(flag.flag);
            if (params.command_id.len == 0) return c.fail("provide a command ID", .{});
            params.action = std.meta.stringToEnum(@TypeOf(params.action), flag.flag[2..]) orelse .list;
        }
    }
    return show(c, try c.rpc(M.outbox, params));
}
fn receipt(c: *Call) !u8 {
    return remote(c, "command.receipt", wire.ReceiptParams{ .CommandID = c.p.arg(1) });
}
