//! `kephal relay`: relay state, peer revoke and client pairing on the running daemon, plus the
//! standalone wire commands `relay host`, `relay connect` and `relay ctl` (cli/relay_wire.zig).
//!
//! The Zig daemon hosts the relay through Settings (relay.config). `relay host` and `relay connect`
//! run the relay wire in the CLI process; `relay ctl` calls the daemon RPC relay.client.rpc.
const std = @import("std");
const builtin = @import("builtin");
const cli = @import("registry.zig");
const args = @import("args.zig");
const relay_mod = @import("../relay/relay.zig");
const wire = @import("relay_wire.zig");

const Flag = args.Flag;

pub const commands = [_]cli.Command{
    .{ .command = "relay", .run = run },
};

pub const subs = [_]args.Sub{
    .{ .path = "relay status", .flags = &relay_status_flags, .run = cmdStatus, .max_args = 0, .errors = .go_flag, .usage = "usage: kephal relay status", .help = "Print the relay state of the daemon (relay.status)." },
    .{ .path = "relay pair", .flags = &relay_pair_flags, .run = cmdPair, .max_args = 0, .errors = .go_flag, .usage = pair_usage, .help = "Pair this machine as a peer client of a remote host." },
    .{ .path = "relay revoke", .flags = &relay_revoke_flags, .run = cmdRevoke, .args = "[peerId]", .max_args = 1, .errors = .go_flag, .usage = revoke_usage, .help = "Revoke a paired peer." },
    .{ .path = "relay host", .flags = &wire.relay_host_flags, .run = wire.cmdHost, .max_args = 64, .errors = .go_flag, .usage = wire.host_usage, .help = "Run a standalone E2EE relay host and print a pairing code." },
    .{ .path = "relay connect", .flags = &wire.relay_connect_flags, .run = wire.cmdConnect, .max_args = 64, .errors = .go_flag, .usage = wire.connect_usage, .help = "Connect to a paired host over E2EE: ping it, or serve a local HTTP proxy." },
    .{ .path = "relay ctl", .flags = &wire.relay_ctl_flags, .run = wire.cmdCtl, .args = "METHOD [JSON]", .min_args = 1, .max_args = 2, .errors = .go_flag, .usage = wire.ctl_usage, .help = "Call a Kephal RPC on the connected remote host (relay.client.rpc)." },
};

const pair_usage = "usage: kephal relay pair (--qr <kephal-relay://...> | --relay <url> --code <code>) [--name <device>] [--connect] [--out <file>]";
const revoke_usage = "usage: kephal relay revoke --peer <peerId>";

pub const relay_status_flags = [_]Flag{
};

pub const relay_pair_flags = [_]Flag{
    .{ .flag = "--relay", .value = true },
    .{ .flag = "--code", .value = true },
    .{ .flag = "--qr", .value = true },
    .{ .flag = "--name", .value = true },
    .{ .flag = "--out", .value = true },
    .{ .flag = "--connect" },
};

pub const relay_revoke_flags = [_]Flag{
    .{ .flag = "--peer", .value = true },
};

fn run(ctx: *const cli.Ctx) anyerror!u8 {
    return args.dispatchGroup(ctx, "relay", &subs);
}

fn cmdStatus(c: *args.Call) anyerror!u8 {
    const ctx = c.ctx;
    const body = args.callOrExit(ctx, "relay.status", "null");
    defer ctx.a.free(body);
    try args.printJson(ctx.a, ctx.out, body);
    return args.exit_ok;
}

fn cmdRevoke(c: *args.Call) anyerror!u8 {
    const ctx = c.ctx;
    const a = ctx.a;
    var pid = std.mem.trim(u8, c.p.get("--peer"), " \t\r\n");
    if (pid.len == 0) pid = std.mem.trim(u8, c.p.arg(0), " \t\r\n");
    if (pid.len == 0) return c.failPlain("{s}", .{revoke_usage});
    const params = try std.json.Stringify.valueAlloc(a, .{ .peer_id = pid }, .{});
    defer a.free(params);
    const body = args.callOrExit(ctx, "relay.peer.revoke", params);
    defer a.free(body);
    try args.printJson(a, ctx.out, body);
    return args.exit_ok;
}

/// Without --out, the daemon pairs and saves the remote host (relay.client.pair); the client state is printed.
/// With --out, the credential of a direct-credential QR URI is written to that file (mode 0600).
fn cmdPair(c: *args.Call) anyerror!u8 {
    const ctx = c.ctx;
    const a = ctx.a;
    const p = &c.p;
    const qr = std.mem.trim(u8, p.get("--qr"), " \t\r\n");
    const relay_url = std.mem.trim(u8, p.get("--relay"), " \t\r\n");
    const code = std.mem.trim(u8, p.get("--code"), " \t\r\n");
    const out_path = std.mem.trim(u8, p.get("--out"), " \t\r\n");

    if (out_path.len == 0) {
        const params = try std.json.Stringify.valueAlloc(a, .{
            .qr_uri = qr,
            .relay_url = relay_url,
            .pairing_code = code,
            .device_name = p.get("--name"),
            .connect_now = p.has("--connect"),
        }, .{});
        defer a.free(params);
        const body = args.callOrExit(ctx, "relay.client.pair", params);
        defer a.free(body);
        // The Zig daemon does not read connect_now. With --connect, connect to the host that this pairing saved.
        if (p.has("--connect")) {
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            if (newestSavedHost(arena.allocator(), body)) |host_id| {
                const cp = try std.json.Stringify.valueAlloc(arena.allocator(), .{ .host_id = host_id }, .{});
                const connected = args.callOrExit(ctx, "relay.client.connect", cp);
                defer a.free(connected);
                try printClient(a, ctx.out, connected);
                return args.exit_ok;
            }
        }
        try printClient(a, ctx.out, body);
        return args.exit_ok;
    }

    if (qr.len == 0) {
        if (relay_url.len == 0 or code.len == 0) return c.failPlain("provide --qr or both --relay and --code", .{});
        return wire.pairWithCodeToFile(c, relay_url, code, p.get("--name"), out_path);
    }
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const cred = parseCredQr(arena.allocator(), qr) catch |err| return switch (err) {
        error.UnsupportedQr => c.failPlain("unsupported QR URI: only kephal-relay://cred? credential URIs pair without a relay session", .{}),
        error.MissingFields => c.failPlain("credential QR URI missing rt/pid/ps", .{}),
        error.MissingRelay => c.failPlain("QR URI missing relay URL (r)", .{}),
        error.UnsupportedVersion => c.failPlain("unsupported QR version", .{}),
        else => c.failPlain("invalid QR URI: {s}", .{@errorName(err)}),
    };
    const result = .{ .credential = cred };
    const json = try std.json.Stringify.valueAlloc(a, result, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
    defer a.free(json);
    const file_json = try std.json.Stringify.valueAlloc(arena.allocator(), cred, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
    writePrivateFile(a, out_path, file_json) catch |err| return c.failPlain("write {s}: {s}", .{ out_path, @errorName(err) });
    try ctx.out.writeAll(json);
    try ctx.out.writeAll("\n");
    return args.exit_ok;
}

/// Prints the "client" object of a relay.status reply (Go prints RelayState.Client).
fn printClient(a: std.mem.Allocator, out: *std.Io.Writer, body: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    const client = if (parsed.value == .object) parsed.value.object.get("client") else null;
    try std.json.Stringify.value(client orelse parsed.value, .{ .whitespace = .indent_2 }, out);
    try out.writeAll("\n");
}

/// The ID of the last saved remote host when the pairing reported no client error, else null.
fn newestSavedHost(arena: std.mem.Allocator, body: []const u8) ?[]const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return null;
    if (v != .object) return null;
    const client = v.object.get("client") orelse return null;
    if (client != .object) return null;
    if (client.object.get("error")) |e| if (e == .string and e.string.len > 0) return null;
    const hosts = client.object.get("saved_hosts") orelse return null;
    if (hosts != .array or hosts.array.items.len == 0) return null;
    const last = hosts.array.items[hosts.array.items.len - 1];
    if (last != .object) return null;
    const id = last.object.get("id") orelse return null;
    return if (id == .string and id.string.len > 0) id.string else null;
}

/// The JSON form of a peer credential file (Go relay.PeerCredential).
const CredentialJson = struct {
    version: i64 = 1,
    mode: []const u8 = "paired",
    relayUrl: []const u8,
    routingToken: []const u8,
    peerId: []const u8,
    peerSecret: []const u8,
    hostName: ?[]const u8 = null,
    hostFingerprint: ?[]const u8 = null,
    createdAt: []const u8,
};

fn parseCredQr(a: std.mem.Allocator, raw: []const u8) !CredentialJson {
    const prefix = "kephal-relay://cred?";
    if (raw.len < prefix.len or !std.ascii.eqlIgnoreCase(raw[0..prefix.len], prefix)) return error.UnsupportedQr;
    var r: []const u8 = "";
    var rt: []const u8 = "";
    var pid: []const u8 = "";
    var ps: []const u8 = "";
    var n: []const u8 = "";
    var fp: []const u8 = "";
    var it = std.mem.splitScalar(u8, raw[prefix.len..], '&');
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        const k = kv[0..eq];
        const v = try percentDecode(a, kv[eq + 1 ..]);
        if (std.mem.eql(u8, k, "v")) {
            if (v.len > 0 and !std.mem.eql(u8, v, "1")) return error.UnsupportedVersion;
        } else if (std.mem.eql(u8, k, "r")) r = v else if (std.mem.eql(u8, k, "rt")) rt = v else if (std.mem.eql(u8, k, "pid")) pid = v else if (std.mem.eql(u8, k, "ps")) ps = v else if (std.mem.eql(u8, k, "n")) n = v else if (std.mem.eql(u8, k, "fp")) fp = v;
    }
    if (r.len == 0) return error.MissingRelay;
    if (rt.len == 0 or pid.len == 0 or ps.len == 0) return error.MissingFields;
    return .{
        .relayUrl = try relay_mod.normalizeRelayHttpUrlAlloc(a, r),
        .routingToken = rt,
        .peerId = pid,
        .peerSecret = ps,
        .hostName = if (n.len > 0) n else null,
        .hostFingerprint = if (fp.len > 0) fp else null,
        .createdAt = try isoNowAlloc(a),
    };
}

fn percentDecode(a: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '+') {
            try out.append(a, ' ');
        } else if (s[i] == '%' and i + 2 < s.len) {
            const byte = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch {
                try out.append(a, s[i]);
                continue;
            };
            try out.append(a, byte);
            i += 2;
        } else {
            try out.append(a, s[i]);
        }
    }
    return out.items;
}

fn isoNowAlloc(a: std.mem.Allocator) ![]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const secs: u64 = @intCast(@max(0, std.Io.Clock.real.now(io).toSeconds()));
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{ day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() });
}

fn writePrivateFile(a: std.mem.Allocator, path: []const u8, body: []const u8) !void {
    _ = a;
    const io = std.Io.Threaded.global_single_threaded.io();
    if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    const f = try std.Io.Dir.cwd().createFile(io, path, .{
        .truncate = true,
        .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
    });
    defer f.close(io);
    var w = f.writerStreaming(io, &.{});
    try w.interface.writeAll(body);
}

test "relay cli: direct credential QR parses into the Go credential shape" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const c = try parseCredQr(arena.allocator(), "kephal-relay://cred?v=1&r=https%3A%2F%2Frelay.example.dev&rt=RT1&pid=P1&ps=S%2B1&n=My+Host");
    try std.testing.expectEqualStrings("RT1", c.routingToken);
    try std.testing.expectEqualStrings("S+1", c.peerSecret);
    try std.testing.expectEqualStrings("My Host", c.hostName.?);
    try std.testing.expectError(error.MissingFields, parseCredQr(arena.allocator(), "kephal-relay://cred?r=https%3A%2F%2Fx.dev&rt=a"));
    try std.testing.expectError(error.UnsupportedQr, parseCredQr(arena.allocator(), "kephal-relay://pair?c=1"));
}

test "e2e: relay status, relay pair --out, relay pair through the daemon, and relay revoke" {
    const e2e = @import("e2e.zig");
    const io = std.Io.Threaded.global_single_threaded.io();
    var env = try e2e.Env.init(std.testing.allocator);
    defer env.deinit();
    const a = env.a;
    try env.startDaemon(&.{}, .ignore);

    var st = try env.run(&.{ "relay", "status" }, null);
    defer st.deinit(a);
    try std.testing.expectEqual(@as(?u8, 0), st.code);
    try std.testing.expect(e2e.contains(st.stdout, "\"peers\": []"));
    try std.testing.expect(e2e.contains(st.stdout, "\"saved_hosts\": []"));

    const qr = "kephal-relay://cred?v=1&r=https%3A%2F%2Frelay.example.dev&rt=RT1&pid=P1&ps=S%2B1&n=My+Host";
    const out_path = try std.fs.path.join(a, &.{ env.root, "creds", "peer.json" });
    defer a.free(out_path);
    var local = try env.run(&.{ "relay", "pair", "--qr", qr, "--out", out_path }, null);
    defer local.deinit(a);
    try std.testing.expectEqual(@as(?u8, 0), local.code);
    try std.testing.expect(e2e.contains(local.stdout, "\"routingToken\": \"RT1\""));
    if (builtin.os.tag != .windows) {
        const stat = try std.Io.Dir.cwd().statFile(io, out_path, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }
    const saved = try std.Io.Dir.cwd().readFileAlloc(io, out_path, a, .limited(1 << 20));
    defer a.free(saved);
    const cred = try std.json.parseFromSlice(CredentialJson, a, saved, .{});
    defer cred.deinit();
    try std.testing.expectEqualStrings("https://relay.example.dev", cred.value.relayUrl);
    try std.testing.expectEqualStrings("S+1", cred.value.peerSecret);
    try std.testing.expectEqualStrings("My Host", cred.value.hostName.?);

    // Without --out, the daemon saves the remote host (relay.client.pair).
    var remote = try env.run(&.{ "relay", "pair", "--qr", qr, "--name", "laptop" }, null);
    defer remote.deinit(a);
    try std.testing.expectEqual(@as(?u8, 0), remote.code);
    try std.testing.expect(e2e.contains(remote.stdout, "\"host_name\": \"My Host\""));

    var no_peer = try env.run(&.{ "relay", "revoke" }, null);
    defer no_peer.deinit(a);
    try std.testing.expectEqual(@as(?u8, 1), no_peer.code);
    try std.testing.expect(e2e.contains(no_peer.stderr, "usage: kephal relay revoke --peer <peerId>"));
    var revoked = try env.run(&.{ "relay", "revoke", "--peer", "P1" }, null);
    defer revoked.deinit(a);
    try std.testing.expectEqual(@as(?u8, 0), revoked.code);

    var bogus = try env.run(&.{ "relay", "bogus" }, null);
    defer bogus.deinit(a);
    try std.testing.expectEqual(@as(?u8, 1), bogus.code);
    try std.testing.expect(e2e.contains(bogus.stderr, "unknown relay subcommand \"bogus\""));
}

test {
    _ = wire;
}
