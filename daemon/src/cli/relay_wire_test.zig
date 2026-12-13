//! CLI end-to-end tests of `kephal relay host`, `relay connect` and `relay ctl`: usage errors and exit
//! codes, and the built binary against the in-process fake relay (relay/fake_relay.zig).
const std = @import("std");
const builtin = @import("builtin");
const e2e = @import("e2e.zig");
const pairing = @import("../relay/pairing.zig");
const peerstore = @import("../relay/peerstore.zig");
const host_mod = @import("../relay/host.zig");
const FakeRelay = @import("../relay/fake_relay.zig").FakeRelay;
const EchoTarget = @import("../relay/wire_test.zig").EchoTarget;
const http = @import("../net/http.zig");
const Allocator = std.mem.Allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn nowMs() i64 {
    return std.Io.Clock.awake.now(io()).toMilliseconds();
}

fn newEnv(a: Allocator) !e2e.Env {
    var env = try e2e.Env.init(a);
    _ = env.environ.swapRemove("KEPHAL_RELAY_URL");
    _ = env.environ.swapRemove("KEPHAL_RELAY_KEY");
    return env;
}

/// A kephal process that runs in the background with stdout and stderr in files.
const Bg = struct {
    a: Allocator,
    env: *e2e.Env,
    child: std.process.Child,
    out_path: []u8,
    err_path: []u8,

    fn start(env: *e2e.Env, argv_in: []const []const u8, name: []const u8) !Bg {
        const a = env.a;
        const out_path = try std.fmt.allocPrint(a, "{s}/{s}.out", .{ env.root, name });
        errdefer a.free(out_path);
        const err_path = try std.fmt.allocPrint(a, "{s}/{s}.err", .{ env.root, name });
        errdefer a.free(err_path);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        try argv.append(a, env.exe);
        try argv.appendSlice(a, argv_in);
        try argv.appendSlice(a, &.{ "--data-dir", env.data_dir });
        const cwd = std.Io.Dir.cwd();
        const out_f = try cwd.createFile(io(), out_path, .{});
        defer out_f.close(io());
        const err_f = try cwd.createFile(io(), err_path, .{});
        defer err_f.close(io());
        const child = try std.process.spawn(env.procIo(), .{
            .argv = argv.items,
            .environ_map = &env.environ,
            .stdin = .ignore,
            .stdout = .{ .file = out_f },
            .stderr = .{ .file = err_f },
        });
        return .{ .a = a, .env = env, .child = child, .out_path = out_path, .err_path = err_path };
    }

    fn read(self: *Bg, which: enum { out, err }) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(io(), if (which == .out) self.out_path else self.err_path, self.a, .limited(1 << 20));
    }

    /// Polls stdout or stderr until it contains needle. Returns the text (caller frees).
    fn waitFor(self: *Bg, which: enum { out, err }, needle: []const u8, timeout_ms: i64) ![]u8 {
        const started = nowMs();
        while (true) {
            const text = try self.read(if (which == .out) .out else .err);
            if (std.mem.indexOf(u8, text, needle) != null) return text;
            if (nowMs() - started > timeout_ms) {
                const other = self.read(if (which == .out) .err else .out) catch try self.a.dupe(u8, "");
                defer self.a.free(other);
                std.debug.print("waiting for {s}\n--- got:\n{s}\n--- other stream:\n{s}\n", .{ needle, text, other });
                self.a.free(text);
                return error.Timeout;
            }
            self.a.free(text);
            std.Io.sleep(io(), .fromMilliseconds(50), .awake) catch {};
        }
    }

    /// Sends SIGTERM and returns the exit code (null when a signal ended the process).
    fn terminate(self: *Bg) !?u8 {
        if (self.child.id) |pid| std.posix.kill(pid, .TERM) catch {};
        const term = try self.child.wait(self.env.procIo());
        return switch (term) {
            .exited => |c| c,
            else => null,
        };
    }

    fn deinit(self: *Bg) void {
        if (self.child.id != null) self.child.kill(self.env.procIo());
        self.a.free(self.out_path);
        self.a.free(self.err_path);
    }
};

test "e2e: relay host, connect and ctl usage errors and exit codes" {
    const a = std.testing.allocator;
    var env = try newEnv(a);
    defer env.deinit();

    const Case = struct { argv: []const []const u8, stderr: []const u8 };
    const cases = [_]Case{
        .{ .argv = &.{ "relay", "host" }, .stderr = "missing --relay URL\n" },
        .{ .argv = &.{ "relay", "host", "--relay", "ftp://relay.example" }, .stderr = "unsupported relay URL scheme \"ftp\"\n" },
        .{ .argv = &.{ "relay", "host", "--relay", "http://127.0.0.1:9", "--ttl", "soon" }, .stderr = "invalid value \"soon\" for flag -ttl: parse error\n" },
        .{ .argv = &.{ "relay", "host", "--relay", "http://127.0.0.1:9", "--bogus" }, .stderr = "flag provided but not defined: -bogus\n" },
        .{ .argv = &.{ "relay", "host", "--relay", "http://127.0.0.1:9", "--no-pair" }, .stderr = "relay connect failed: " },
        .{ .argv = &.{ "relay", "connect" }, .stderr = "usage: kephal relay connect --cred ./peer.json [--ping | --listen 127.0.0.1:9090]\n" },
        .{ .argv = &.{ "relay", "connect", "--cred", "/nonexistent/peer.json" }, .stderr = "open /nonexistent/peer.json: no such file or directory\n" },
        .{ .argv = &.{ "relay", "ctl" }, .stderr = "usage: kephal relay ctl [--command-id ID] METHOD [JSON]\n" },
        .{ .argv = &.{ "relay", "ctl", "a", "{}", "c" }, .stderr = "usage: kephal relay ctl [--command-id ID] METHOD [JSON]\n" },
        .{ .argv = &.{ "relay", "ctl", "ping", "{bad" }, .stderr = "json: error calling MarshalJSON for type json.RawMessage: invalid JSON\n" },
    };
    for (cases) |cs| {
        var r = try env.run(cs.argv, null);
        defer r.deinit(a);
        if (r.code != 1 or std.mem.indexOf(u8, r.stderr, cs.stderr) == null) {
            const joined = try std.mem.join(a, " ", cs.argv);
            defer a.free(joined);
            std.debug.print("argv {s}: code {?d}\nstderr: {s}\n", .{ joined, r.code, r.stderr });
            return error.TestUnexpectedResult;
        }
    }

    // A credential file that is not JSON.
    const bad = try std.fs.path.join(a, &.{ env.root, "bad.json" });
    defer a.free(bad);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = bad, .data = "not json" });
    var pr = try env.run(&.{ "relay", "connect", "--cred", bad }, null);
    defer pr.deinit(a);
    try std.testing.expectEqual(@as(?u8, 1), pr.code);
    try std.testing.expect(std.mem.startsWith(u8, pr.stderr, "parse credential: "));

    // The group help lists the new subcommands.
    var help = try env.run(&.{ "relay", "--help" }, null);
    defer help.deinit(a);
    for ([_][]const u8{ "relay host", "relay connect", "relay ctl" }) |s| try std.testing.expect(e2e.contains(help.stdout, s));

    // relay ctl reaches the daemon RPC relay.client.rpc: with no connected remote host it fails.
    try env.startDaemon(&.{}, .ignore);
    var ctl = try env.run(&.{ "relay", "ctl", "--command-id", "c-1", "ping" }, null);
    defer ctl.deinit(a);
    try std.testing.expectEqual(@as(?u8, 1), ctl.code);
    try std.testing.expectEqualStrings("relay.client.rpc: RelayClientNotConnected\n", ctl.stderr);
}

test "e2e: relay host pairs a device, relay connect pings it, SIGTERM exits 0" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try newEnv(a);
    defer env.deinit();
    const fake = try FakeRelay.start(a);
    defer fake.stop();
    const url = try fake.urlAlloc(a);
    defer a.free(url);

    var host = try Bg.start(&env, &.{ "relay", "host", "--relay", url, "--name", "CLI Host", "--ttl", "60" }, "host");
    defer host.deinit();
    const out = try host.waitFor(.out, "\n\n\u{2588}", 20_000);
    defer a.free(out);
    const head = try std.fmt.allocPrint(a, "Kephal Relay Host connected ({s})\nHost: CLI Host  Fingerprint: ", .{url});
    defer a.free(head);
    try std.testing.expect(std.mem.startsWith(u8, out, head));
    const code_at = (std.mem.indexOf(u8, out, "\n\nPairing Code: ") orelse return error.NoCode) + "\n\nPairing Code: ".len;
    const code = out[code_at..][0..9];
    try std.testing.expectEqual(@as(u8, '-'), code[4]);
    const qr_line = try std.fmt.allocPrint(a, "\nQR URI:       kephal-relay://pair?c={s}&n=CLI+Host&r=", .{code});
    defer a.free(qr_line);
    try std.testing.expect(std.mem.indexOf(u8, out, qr_line) != null);

    var diag: pairing.Diag = .{};
    var res = pairing.pairWithCode(a, url, code, "CLI \"Phone\"", 10_000, &diag) catch |e| {
        std.debug.print("pair: {s}\n", .{diag.text()});
        return e;
    };
    defer res.deinit(a);
    const paired_line = try std.fmt.allocPrint(a, "[kephal-relay] paired device \"CLI \\\"Phone\\\"\" ({s}) SAS={s}\n", .{ res.credential.peer_id, &res.sas });
    defer a.free(paired_line);
    const err1 = try host.waitFor(.err, paired_line, 10_000);
    a.free(err1);
    // The default store is <data-dir>/relay/host.json.
    const store_path = try std.fs.path.join(a, &.{ env.data_dir, "relay", "host.json" });
    defer a.free(store_path);
    var store = try peerstore.FilePeerStore.init(a, store_path);
    defer store.deinit();
    var saved = (try store.getPeer(a, res.credential.peer_id)).?;
    defer saved.deinit(a);
    try std.testing.expectEqualStrings("CLI \"Phone\"", saved.label);

    const cred_json = try pairing.credentialJsonAlloc(a, res.credential, true);
    defer a.free(cred_json);
    const cred_path = try std.fs.path.join(a, &.{ env.root, "peer.json" });
    defer a.free(cred_path);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = cred_path, .data = cred_json });
    var ping = try env.run(&.{ "relay", "connect", "--cred", cred_path, "--ping" }, null);
    defer ping.deinit(a);
    if (ping.code != 0) std.debug.print("connect stderr: {s}\n", .{ping.stderr});
    try std.testing.expectEqual(@as(?u8, 0), ping.code);
    const Reply = struct { hostName: []const u8, ok: bool, peerId: []const u8, rttMs: i64, sas: []const u8 };
    const reply = try std.json.parseFromSlice(Reply, a, ping.stdout, .{});
    defer reply.deinit();
    try std.testing.expect(reply.value.ok);
    try std.testing.expectEqualStrings("CLI Host", reply.value.hostName);
    try std.testing.expectEqualStrings(res.credential.peer_id, reply.value.peerId);
    try std.testing.expectEqual(@as(usize, 6), reply.value.sas.len);
    try std.testing.expect(std.mem.startsWith(u8, ping.stdout, "{\n  \"hostName\": \"CLI Host\",\n  \"ok\": true,\n"));

    const connected_line = try std.fmt.allocPrint(a, "[kephal-relay] peer connected: CLI \"Phone\" ({s}) SAS={s}\n", .{ res.credential.peer_id, reply.value.sas });
    defer a.free(connected_line);
    const err2 = try host.waitFor(.err, connected_line, 10_000);
    a.free(err2);
    const left_line = try std.fmt.allocPrint(a, "[kephal-relay] peer disconnected: CLI \"Phone\" ({s})\n", .{res.credential.peer_id});
    defer a.free(left_line);
    const err3 = try host.waitFor(.err, left_line, 10_000);
    a.free(err3);

    try std.testing.expectEqual(@as(?u8, 0), try host.terminate());
    const err_all = try host.read(.err);
    defer a.free(err_all);
    try std.testing.expect(std.mem.startsWith(u8, err_all, "[kephal-relay] host status: connecting\n[kephal-relay] host status: connected\n"));
    try std.testing.expect(std.mem.endsWith(u8, err_all, "[kephal-relay] host status: disconnected\n"));
}

test "e2e: relay connect --listen serves a local HTTP proxy into the E2EE tunnel" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try newEnv(a);
    defer env.deinit();
    const fake = try FakeRelay.start(a);
    defer fake.stop();
    const target = try EchoTarget.start(a);
    defer target.stop();
    const url = try fake.urlAlloc(a);
    defer a.free(url);
    const target_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{target.port});
    defer a.free(target_url);

    const store_path = try std.fs.path.join(a, &.{ env.root, "host.json" });
    defer a.free(store_path);
    var store = try peerstore.FilePeerStore.init(a, store_path);
    defer store.deinit();
    var diag: pairing.Diag = .{};
    const host = try host_mod.Host.init(a, .{ .relay_url = url, .host_name = "Desk", .target_http_url = target_url, .store = &store }, &diag);
    defer host.deinit();
    try host.start(&diag);
    const ident = host.tunnelIdentity().?;
    var cred = try pairing.createPeerCredential(a, host.relayUrl(), ident.routing_token, "Desk", ident.host_fingerprint);
    defer cred.deinit(a);
    try store.savePeer(.{ .peer_id = cred.peer_id, .peer_secret = cred.peer_secret, .label = @constCast("Laptop"), .mode = @constCast("paired"), .created_at = cred.created_at });
    const cred_json = try pairing.credentialJsonAlloc(a, cred, true);
    defer a.free(cred_json);
    const cred_path = try std.fs.path.join(a, &.{ env.root, "peer.json" });
    defer a.free(cred_path);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = cred_path, .data = cred_json });

    // A free port for the proxy.
    const port = blk: {
        const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var s = try addr.listen(io(), .{});
        defer s.deinit(io());
        break :blk s.socket.address.getPort();
    };
    const listen = try std.fmt.allocPrint(a, "127.0.0.1:{d}", .{port});
    defer a.free(listen);
    var proxy = try Bg.start(&env, &.{ "relay", "connect", "--cred", cred_path, "--listen", listen }, "proxy");
    defer proxy.deinit();
    const line = try std.fmt.allocPrint(a, "Kephal E2EE local proxy listening on http://{s} -> Desk (SAS=", .{listen});
    defer a.free(line);
    const out = try proxy.waitFor(.out, line, 20_000);
    a.free(out);

    const req_url = try std.fmt.allocPrint(a, "http://{s}/hello?x=1", .{listen});
    defer a.free(req_url);
    var tries: usize = 0;
    const resp = while (true) : (tries += 1) {
        break http.fetch(a, .{ .url = req_url, .timeout_ms = 10_000 }) catch |e| {
            if (tries > 50) return e;
            std.Io.sleep(io(), .fromMilliseconds(100), .awake) catch {};
            continue;
        };
    };
    defer resp.deinit(a);
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("GET /hello?x=1 ", resp.body);

    try std.testing.expectEqual(@as(?u8, 0), try proxy.terminate());
}
