//! `kephal relay host`, `kephal relay connect` and `kephal relay ctl` (Go internal/cli/relay.go:
//! runRelayStandaloneHost, runRelayConnect and the "ctl" case of runRelay).
//!
//! host and connect run the relay wire in this process (relay/host.zig, relay/client.zig); they need
//! no daemon. ctl calls the daemon RPC relay.client.rpc.
const std = @import("std");
const builtin = @import("builtin");
const args = @import("args.zig");
const relay = @import("../relay/relay.zig");
const host_mod = @import("../relay/host.zig");
const client_mod = @import("../relay/client.zig");
const pairing = @import("../relay/pairing.zig");
const peerstore = @import("../relay/peerstore.zig");
const shared = @import("shared");

const Flag = args.Flag;

pub const host_usage = "usage: kephal relay host --relay <url> [--target <url>] [--name <name>] [--key <key>] [--store <path>] [--no-pair] [--ttl <seconds>]";
pub const connect_usage = "usage: kephal relay connect --cred ./peer.json [--ping | --listen 127.0.0.1:9090]";
pub const ctl_usage = "usage: kephal relay ctl [--command-id ID] METHOD [JSON]";

pub const relay_host_flags = [_]Flag{
    .{ .flag = "--relay", .value = true },
    .{ .flag = "--target", .value = true },
    .{ .flag = "--name", .value = true },
    .{ .flag = "--key", .value = true },
    .{ .flag = "--store", .value = true },
    .{ .flag = "--no-pair" },
    .{ .flag = "--ttl", .value = true },
};

pub const relay_connect_flags = [_]Flag{
    .{ .flag = "--cred", .value = true },
    .{ .flag = "--ping" },
    .{ .flag = "--listen", .value = true },
};

/// --command-id is a global flag: main.zig reads it into ctx.command_id; the row documents it.
pub const relay_ctl_flags = [_]Flag{
    .{ .flag = "--command-id", .value = true },
};

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

var stderr_mu: std.Io.Mutex = .init;

/// One line to stderr; safe from the host threads.
fn errLine(comptime fmt: []const u8, fmt_args: anytype) void {
    stderr_mu.lockUncancelable(io());
    defer stderr_mu.unlock(io());
    var buf: [1024]u8 = undefined;
    var w = std.Io.File.stderr().writerStreaming(io(), &buf);
    w.interface.print(fmt, fmt_args) catch {};
    w.interface.flush() catch {};
}

fn sleepMs(ms: u64) void {
    std.Io.sleep(io(), .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

/// The value of a flag, or env when the flag is absent (Go flag default from os.Getenv).
fn flagOrEnv(c: *args.Call, flag: []const u8, env_name: [:0]const u8) []const u8 {
    if (c.p.has(flag)) return c.p.get(flag);
    return args.env(env_name);
}

// -- relay host -----------------------------------------------------------------------

const HostEvents = struct {
    fn onStatus(_: ?*anyopaque, st: host_mod.Status) void {
        errLine("[kephal-relay] host status: {s}\n", .{@tagName(st)});
    }

    fn onConnected(_: ?*anyopaque, peer: host_mod.PeerInfo) void {
        errLine("[kephal-relay] peer connected: {s} ({s}) SAS={s}\n", .{ peer.label, peer.peer_id, peer.sas });
    }

    fn onDisconnected(_: ?*anyopaque, peer: host_mod.PeerInfo) void {
        errLine("[kephal-relay] peer disconnected: {s} ({s})\n", .{ peer.label, peer.peer_id });
    }

    fn onError(_: ?*anyopaque, msg: []const u8) void {
        errLine("[kephal-relay] error: {s}\n", .{msg});
    }
};

pub fn cmdHost(c: *args.Call) anyerror!u8 {
    const ctx = c.ctx;
    const a = ctx.a;
    const relay_url = flagOrEnv(c, "--relay", "KEPHAL_RELAY_URL");
    const target = c.p.get("--target");
    const name = c.p.get("--name");
    const key = flagOrEnv(c, "--key", "KEPHAL_RELAY_KEY");
    const default_store = try std.fs.path.join(a, &.{ ctx.data_dir, "relay", "host.json" });
    defer a.free(default_store);
    const store_path = if (c.p.has("--store")) c.p.get("--store") else default_store;
    const no_pair = c.p.has("--no-pair");
    var ttl: i64 = 300;
    if (c.p.has("--ttl")) {
        const raw = c.p.get("--ttl");
        ttl = std.fmt.parseInt(i64, raw, 0) catch return c.failPlain("invalid value \"{s}\" for flag -ttl: parse error\n{s}", .{ raw, host_usage });
    }
    if (std.mem.trim(u8, relay_url, " \t\r\n").len == 0) return c.failPlain("missing --relay URL", .{});

    args.catchSignals();
    var store = try peerstore.FilePeerStore.init(a, store_path);
    defer store.deinit();
    var diag: pairing.Diag = .{};
    const host = host_mod.Host.init(a, .{
        .relay_url = relay_url,
        .host_name = name,
        .registration_key = key,
        .target_http_url = target,
        .store = &store,
        .events = .{
            .on_status = HostEvents.onStatus,
            .on_peer_connected = HostEvents.onConnected,
            .on_peer_disconnected = HostEvents.onDisconnected,
            .on_error = HostEvents.onError,
        },
    }, &diag) catch return c.failPlain("{s}", .{diag.text()});
    defer host.deinit();
    host.start(&diag) catch return c.failPlain("{s}", .{diag.text()});

    const id = host.tunnelIdentity().?;
    try ctx.out.print("Kephal Relay Host connected ({s})\n", .{host.relayUrl()});
    try ctx.out.print("Host: {s}  Fingerprint: {s}\n", .{ host.hostName(), id.host_fingerprint });
    try ctx.out.flush();

    var session: ?*pairing.PairingSession = null;
    defer if (session) |s| s.deinit();
    if (!no_pair) {
        session = host.createPairingSession(ttl, "", &args.interrupted, &diag) catch {
            if (args.interrupted.load(.acquire)) return args.exit_ok;
            return c.failPlain("{s}", .{diag.text()});
        };
        const s = session.?;
        try ctx.out.print("\nPairing Code: {s}\nQR URI:       {s}\n\n", .{ s.pairing_code, s.qr_uri });
        if (pairing.qrTerminalAlloc(a, s.qr_uri)) |art| {
            defer a.free(art);
            try ctx.out.writeAll(art);
        } else |_| {}
        try ctx.out.flush();
    }

    var reported = no_pair;
    while (!args.interrupted.load(.acquire)) {
        if (reported) {
            sleepMs(100);
            continue;
        }
        switch (session.?.wait(100)) {
            .pending => {},
            .paired => |p| {
                reported = true;
                const q = try pairing.goQuoteAlloc(a, p.peer.label);
                defer a.free(q);
                errLine("[kephal-relay] paired device {s} ({s}) SAS={s}\n", .{ q, p.peer.peer_id, &p.sas });
            },
            .failed => |msg| {
                reported = true;
                if (!args.interrupted.load(.acquire)) errLine("[kephal-relay] pairing ended: {s}\n", .{msg});
            },
        }
    }
    return args.exit_ok;
}

// -- relay connect --------------------------------------------------------------------

pub fn cmdConnect(c: *args.Call) anyerror!u8 {
    const ctx = c.ctx;
    const a = ctx.a;
    const cred_path = std.mem.trim(u8, c.p.get("--cred"), " \t\r\n");
    const do_ping = c.p.has("--ping");
    const listen = c.p.get("--listen");
    if (cred_path.len == 0) return c.failPlain(connect_usage, .{});
    const raw = std.Io.Dir.cwd().readFileAlloc(io(), c.p.get("--cred"), a, .limited(1 << 20)) catch |err| return switch (err) {
        error.FileNotFound => c.failPlain("open {s}: no such file or directory", .{c.p.get("--cred")}),
        error.IsDir => c.failPlain("read {s}: is a directory", .{c.p.get("--cred")}),
        error.AccessDenied, error.PermissionDenied => c.failPlain("open {s}: permission denied", .{c.p.get("--cred")}),
        else => c.failPlain("open {s}: {s}", .{ c.p.get("--cred"), @errorName(err) }),
    };
    defer a.free(raw);
    var cred = pairing.parseCredentialAlloc(a, raw) catch |err| return c.failPlain("parse credential: {s}", .{switch (err) {
        error.CredentialNotObject => "json: cannot unmarshal into Go value of type relay.PeerCredential",
        else => @errorName(err),
    }});
    defer cred.deinit(a);

    args.catchSignals();
    var diag: pairing.Diag = .{};
    const cl = client_mod.Client.connect(a, cred, .{ .timeout_ms = 20_000, .interrupt = &args.interrupted }, &diag) catch return c.failPlain("{s}", .{diag.text()});
    defer cl.deinit();

    if (do_ping or std.mem.trim(u8, listen, " \t\r\n").len == 0) {
        const rtt = cl.pingCancelable(0, &args.interrupted, &diag) catch return c.failPlain("{s}", .{diag.text()});
        // Go printJSON of a map: keys in sorted order.
        const body = try std.json.Stringify.valueAlloc(a, .{
            .hostName = cl.host_name,
            .ok = true,
            .peerId = cl.credential.peer_id,
            .rttMs = rtt,
            .sas = &cl.sas,
        }, .{ .whitespace = .indent_2 });
        defer a.free(body);
        try ctx.out.writeAll(body);
        try ctx.out.writeAll("\n");
        return args.exit_ok;
    }

    try ctx.out.print("Kephal E2EE local proxy listening on http://{s} -> {s} (SAS={s})\n", .{ listen, cl.host_name, &cl.sas });
    try ctx.out.flush();
    const proxy = client_mod.LocalProxy.start(a, cl, listen, &diag) catch return c.failPlain("{s}", .{diag.text()});
    while (!args.interrupted.load(.acquire) and !cl.isDone()) sleepMs(100);
    // Close the tunnel first: open proxy requests then fail fast and their threads end.
    cl.close(1000, "Done");
    proxy.stop();
    return args.exit_ok;
}

// -- relay ctl --------------------------------------------------------------------------

/// A random command ID like Go domain.ID() (crypto/rand.Text: 26 base32 characters).
pub fn newCommandId(buf: *[26]u8) []const u8 {
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
    var raw: [26]u8 = undefined;
    relay.randomFill(&raw);
    for (buf, raw) |*o, r| o.* = alphabet[r & 31];
    return buf;
}

pub fn cmdCtl(c: *args.Call) anyerror!u8 {
    const ctx = c.ctx;
    const a = ctx.a;
    const pos = c.p.positionals.items;
    if (pos.len < 1 or pos.len > 2) return c.failPlain(ctl_usage, .{});
    const raw_params: []const u8 = if (pos.len == 2) pos[1] else "null";
    if (!(std.json.validate(a, raw_params) catch false))
        return c.failPlain("json: error calling MarshalJSON for type json.RawMessage: invalid JSON", .{});
    var id_buf: [26]u8 = undefined;
    var cid = std.mem.trim(u8, ctx.command_id, " \t\r\n");
    if (cid.len == 0) cid = newCommandId(&id_buf);

    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer };
    try js.beginObject();
    try js.objectField("method");
    try js.write(pos[0]);
    try js.objectField("command_id");
    try js.write(cid);
    try js.objectField("params");
    try js.beginWriteRaw();
    try js.writer.writeAll(std.mem.trim(u8, raw_params, " \t\r\n"));
    js.endWriteRaw();
    try js.endObject();

    var body: ?[]u8 = null;
    defer if (body) |b| a.free(b);
    const reply = args.call(a, ctx.data_dir, "relay.client.rpc", "", out.written(), &body) catch |err|
        return c.failPlain("relay.client.rpc: daemon at {s} is not reachable: {s}", .{ ctx.data_dir, @errorName(err) });
    switch (reply) {
        .ok => |b| {
            try args.printJson(a, ctx.out, b);
            return args.exit_ok;
        },
        .err => |e| return c.failPlain("relay.client.rpc: {s}", .{if (e.message.len > 0) e.message else e.code}),
    }
}

/// Go relay pair --relay --code --out: pairs over the relay wire in this process and writes the credential.
pub fn pairWithCodeToFile(c: *args.Call, relay_url: []const u8, code: []const u8, device: []const u8, out_path: []const u8) anyerror!u8 {
    const ctx = c.ctx;
    const a = ctx.a;
    var diag: pairing.Diag = .{};
    var res = pairing.pairWithCode(a, relay_url, code, device, 30_000, &diag) catch return c.failPlain("{s}", .{diag.text()});
    defer res.deinit(a);
    const cred_json = try pairing.credentialJsonAlloc(a, res.credential, true);
    defer a.free(cred_json);
    peerstore.writePrivateFileAtomic(a, out_path, cred_json) catch |err| return c.failPlain("write {s}: {s}", .{ out_path, @errorName(err) });
    // Go printJSON(PairResult): {"credential": {...}, "sas": "..."}.
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    try js.beginObject();
    try js.objectField("credential");
    try js.beginWriteRaw();
    // Re-indent the credential one level inside the result object.
    var lines = std.mem.splitScalar(u8, cred_json, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try js.writer.writeAll("\n  ");
        try js.writer.writeAll(line);
        first = false;
    }
    js.endWriteRaw();
    try js.objectField("sas");
    try js.write(&res.sas);
    try js.endObject();
    try ctx.out.writeAll(out.written());
    try ctx.out.writeAll("\n");
    return args.exit_ok;
}

test {
    _ = @import("relay_wire_test.zig");
}
