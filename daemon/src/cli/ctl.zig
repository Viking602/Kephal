//! `kephal ctl`: call one daemon RPC method and print its JSON reply, or restart the daemon.
const std = @import("std");
const cli = @import("registry.zig");
const args = @import("args.zig");

const Flag = args.Flag;

pub const commands = [_]cli.Command{
    .{ .command = "ctl", .run = run },
};

/// "ctl restart" when the first positional argument is "restart", else "ctl <METHOD>".
pub const subs = [_]args.Sub{
    .{ .path = "ctl <METHOD> [JSON|-]", .flags = &ctl_call_flags, .run = cmdCall, .args = "", .min_args = 1, .max_args = 2, .errors = .go_flag, .usage = "usage: kephal ctl [--data-dir DIR] [--command-id ID] METHOD [JSON]", .help = "Call one daemon RPC method and print its JSON reply. - reads the JSON from stdin." },
    .{ .path = "ctl restart", .flags = &ctl_restart_flags, .run = cmdRestart, .args = "", .min_args = 1, .max_args = 1, .errors = .go_flag, .usage = "usage: kephal ctl [--data-dir DIR] restart [--force]", .help = "Restart the daemon. A daemon with active work refuses; --force stops it anyway." },
};

pub const ctl_call_flags = [_]Flag{};

pub const ctl_restart_flags = [_]Flag{
    .{ .flag = "--force" },
};

/// Go reads at most 2 MiB of params from stdin.
const stdin_limit = 2 << 20;

fn run(ctx: *const cli.Ctx) anyerror!u8 {
    const restart = std.mem.eql(u8, args.firstPositional(ctx.args), "restart");
    return args.runSub(ctx, subs[if (restart) 1 else 0], ctx.args);
}

fn cmdCall(c: *args.Call) anyerror!u8 {
    const ctx = c.ctx;
    const a = ctx.a;
    const pos = c.p.positionals.items;

    var stdin_buf: ?[]u8 = null;
    defer if (stdin_buf) |b| a.free(b);
    var params: []const u8 = "null";
    if (pos.len == 2) {
        if (std.mem.eql(u8, pos[1], "-")) {
            stdin_buf = readStdin(a) catch |err| switch (err) {
                error.StreamTooLong => args.fail("input exceeds limit", .{}),
                else => return err,
            };
            params = stdin_buf.?;
        } else {
            params = pos[1];
        }
    }
    const trimmed = std.mem.trim(u8, params, " \t\r\n");
    if (trimmed.len == 0) params = "null";
    if (!(std.json.validate(a, params) catch false)) args.fail("invalid JSON params for {s}", .{pos[0]});

    var id_buf: [32]u8 = undefined;
    var sub = ctx.*;
    if (sub.command_id.len == 0) sub.command_id = newCommandId(&id_buf);
    const body = args.callOrExit(&sub, pos[0], params);
    defer a.free(body);
    try args.printJson(a, ctx.out, body);
    return args.exit_ok;
}

fn readStdin(a: std.mem.Allocator) ![]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    var buf: [4096]u8 = undefined;
    var r = std.Io.File.stdin().readerStreaming(io, &buf);
    return r.interface.allocRemaining(a, .limited(stdin_limit));
}

/// Go sends a fresh command ID when the caller gives none, so a retried mutation is not applied twice.
fn newCommandId(buf: *[32]u8) []const u8 {
    var raw: [16]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().randomSecure(&raw) catch @memset(&raw, 0x5A);
    buf.* = std.fmt.bytesToHex(raw, .lower);
    return buf;
}

/// Restarts the daemon of data_dir. Without --force, a daemon with active work refuses (daemon.prepare_restart).
/// With --force, the daemon stops through "shutdown" even with active work. Then a new daemon starts from
/// this executable and its ping reply is printed.
fn cmdRestart(c: *args.Call) anyerror!u8 {
    const ctx = c.ctx;
    const a = ctx.a;
    const force = c.p.has("--force");

    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var raw: ?[]u8 = null;
    var old_pid: i64 = -1;
    var launch = true;
    if (args.ping(aa, ctx.data_dir, &raw)) |info| {
        old_pid = info.PID;
        const method = if (force) "shutdown" else "daemon.prepare_restart";
        var body: ?[]u8 = null;
        const r = args.call(aa, ctx.data_dir, method, "", "null", &body) catch |err|
            args.fail("{s}: {s}", .{ method, @errorName(err) });
        switch (r) {
            .ok => {},
            .err => |e| {
                if (std.mem.indexOf(u8, e.message, "DaemonBusy") != null or std.mem.indexOf(u8, e.code, "busy") != null) {
                    var raw2: ?[]u8 = null;
                    const now = args.ping(aa, ctx.data_dir, &raw2) orelse info;
                    // The Zig ping counts all work in ActiveJobs. Go reports background jobs only.
                    const jobs = @max(0, now.ActiveJobs - now.ActiveRuns - now.ActiveDAGRuns - now.ActiveTerminals);
                    args.fail("daemon is busy (runs={d}, DAG runs={d}, terminals={d}, background jobs={d})", .{ now.ActiveRuns, now.ActiveDAGRuns, now.ActiveTerminals, jobs });
                }
                args.fail("{s}: {s}", .{ method, if (e.message.len > 0) e.message else e.code });
            },
        }
        switch (args.waitForHandoff(aa, ctx.data_dir, 30_000, old_pid)) {
            .released => {},
            .replaced => launch = false,
            .timeout => args.fail("wait for daemon ownership of {s} to change: timed out", .{ctx.data_dir}),
        }
    }
    if (launch) {
        args.spawnDaemon(aa, ctx.self_exe, ctx.data_dir) catch |err|
            args.fail("spawn detached kephal daemon: {s}", .{@errorName(err)});
    }
    _ = args.waitReady(aa, ctx.data_dir, 15_000, old_pid) orelse
        args.fail("wait for updated daemon at {s}: timed out", .{ctx.data_dir});
    var info_raw: ?[]u8 = null;
    _ = args.ping(aa, ctx.data_dir, &info_raw);
    try args.printJson(a, ctx.out, info_raw orelse "{}");
    return args.exit_ok;
}

test "e2e: ctl sends a JSON argument, and JSON from stdin with -" {
    const e2e = @import("e2e.zig");
    var env = try e2e.Env.init(std.testing.allocator);
    defer env.deinit();
    try env.startDaemon(&.{}, .ignore);
    const a = env.a;

    var arg = try env.run(&.{ "ctl", "snapshot", "{\"SkipExtras\":true}" }, null);
    defer arg.deinit(a);
    try std.testing.expectEqual(@as(?u8, 0), arg.code);
    try std.testing.expect(e2e.contains(arg.stdout, "\"Threads\": []"));

    const work = try std.fs.path.join(a, &.{ env.root, "work" });
    defer a.free(work);
    try std.Io.Dir.cwd().createDirPath(std.Io.Threaded.global_single_threaded.io(), work);
    const params = try std.json.Stringify.valueAlloc(a, .{ .Path = work, .Name = "from-stdin" }, .{});
    defer a.free(params);
    var piped = try env.run(&.{ "ctl", "project.open", "-" }, params);
    defer piped.deinit(a);
    try std.testing.expectEqual(@as(?u8, 0), piped.code);
    try std.testing.expect(e2e.contains(piped.stdout, "\"Name\": \"from-stdin\""));

    var usage = try env.run(&.{"ctl"}, null);
    defer usage.deinit(a);
    try std.testing.expectEqual(@as(?u8, 1), usage.code);
    try std.testing.expect(e2e.contains(usage.stderr, "usage: kephal ctl [--data-dir DIR] [--command-id ID] METHOD [JSON]"));
}

test "e2e: idle restart keeps ownership when the temporary lock was cleaned" {
    const unix = @import("shared").transport_unix;
    if (!unix.is_supported) return error.SkipZigTest;
    const t = std.testing;
    var env = try @import("e2e.zig").Env.init(t.allocator);
    defer env.deinit();
    try env.startDaemon(&.{}, .ignore);
    const old = env.daemon.?.id.?;
    const path = try unix.socketPath(env.a, unix.currentUid(), env.data_dir);
    defer env.a.free(path);
    const lock = try std.fmt.allocPrint(env.a, "{s}.lock", .{path});
    defer env.a.free(lock);
    try std.Io.Dir.cwd().deleteFile(t.io, lock);
    try t.expect(!unix.instanceLockReleased(env.a, env.data_dir, null));

    var restart = try env.run(&.{ "ctl", "restart" }, null);
    defer restart.deinit(env.a);
    try t.expectEqual(@as(?u8, 0), restart.code);
    try t.expect(args.waitForHandoff(env.a, env.data_dir, 500, old) == .replaced);
}

test "e2e: ctl restart is refused while a run is active and accepted with --force" {
    const e2e = @import("e2e.zig");
    var env = try e2e.Env.init(std.testing.allocator);
    defer env.deinit();
    const a = env.a;
    try env.fakeRuntime("codex");
    try env.startDaemon(&.{}, .ignore);
    const tid = try env.newThread("busy");
    defer a.free(tid);
    const rid = try env.startRun(tid, "keep running");
    defer a.free(rid);
    try env.waitActiveRuns(1);
    var raw: ?[]u8 = null;
    const old = args.ping(a, env.data_dir, &raw) orelse return error.NoDaemon;
    if (raw) |r| a.free(r);

    var refused = try env.run(&.{ "ctl", "restart" }, null);
    defer refused.deinit(a);
    try std.testing.expectEqual(@as(?u8, 1), refused.code);
    try std.testing.expect(e2e.contains(refused.stderr, "daemon is busy (runs=1, DAG runs=0, terminals=0, background jobs=0)"));
    try env.waitActiveRuns(1);

    var forced = try env.run(&.{ "ctl", "restart", "--force" }, null);
    defer forced.deinit(a);
    try std.testing.expectEqual(@as(?u8, 0), forced.code);
    const info = try std.json.parseFromSlice(struct { Backend: []const u8, PID: i64 }, a, forced.stdout, .{ .ignore_unknown_fields = true });
    defer info.deinit();
    try std.testing.expectEqualStrings("kephal", info.value.Backend);
    try std.testing.expect(info.value.PID != old.PID);
    // Another client already started the successor to a legacy Windows daemon.
    try std.testing.expect(args.waitForHandoff(a, env.data_dir, 500, 0) == .replaced);
    try std.testing.expect(args.waitForHandoff(a, env.data_dir, 0, info.value.PID) == .timeout);
    try std.testing.expect(!args.waitGone(a, env.data_dir, 0));
    // The old daemon cancels the run and exits cleanly. The new daemon has no active run.
    const term = try env.daemon.?.wait(env.procIo());
    env.daemon = null;
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
    try env.waitActiveRuns(0);
}

test "e2e: ctl restart preserves the running CLI shell and its input" {
    if (!@import("../pty/keeper.zig").supported) return error.SkipZigTest;
    const e2e = @import("e2e.zig");
    const t = std.testing;
    const a = t.allocator;
    var env = try e2e.Env.init(a);
    defer env.deinit();
    try env.environ.put("SHELL", "/bin/sh");
    try env.environ.put("KEPHAL_TEST_RUNTIME_DIR", env.bin_dir);
    try env.startDaemon(&.{}, .ignore);

    const tab = try env.rpc("cli.spawn",
        \\{"initial_prompt":"kephal_test=preserved; echo before_$kephal_test"}
    );
    defer a.free(tab);
    defer if (env.rpc("cli.close", tab)) |body| a.free(body) else |_| {};
    const waitForOutput = struct {
        fn wait(e: *e2e.Env, params: []const u8, marker: []const u8) !void {
            const end = std.Io.Clock.awake.now(t.io).toMilliseconds() + 5000;
            while (std.Io.Clock.awake.now(t.io).toMilliseconds() < end) {
                const output = try e.rpc("cli.capture", params);
                defer e.a.free(output);
                if (std.mem.indexOf(u8, output, marker) != null) return;
                try t.io.sleep(.fromMilliseconds(20), .awake);
            }
            return error.MissingShellOutput;
        }
    }.wait;
    try waitForOutput(&env, tab, "before_preserved");
    var restart = try env.run(&.{ "ctl", "restart", "--force" }, null);
    defer restart.deinit(a);
    try t.expectEqual(@as(?u8, 0), restart.code);

    // Only the original shell has this local variable. A freshly spawned
    // shell and the terminal's input echo cannot produce the expected line.
    const id = try std.json.parseFromSlice(struct { block_id: []const u8 }, a, tab, .{ .ignore_unknown_fields = true });
    defer id.deinit();
    const send = try std.json.Stringify.valueAlloc(a, .{ .block_id = id.value.block_id, .kind = "text", .value = "echo after_$kephal_test\n" }, .{});
    defer a.free(send);
    a.free(try env.rpc("cli.send", send));
    try waitForOutput(&env, tab, "after_preserved");
}

test "e2e: restart cancels a silent CLI probe without caching a failed runtime" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const e2e = @import("e2e.zig");
    const t = std.testing;
    var env = try e2e.Env.init(t.allocator);
    defer env.deinit();
    try env.environ.put("KEPHAL_TEST_RUNTIME_DIR", env.bin_dir);
    const exe = try std.fs.path.join(env.a, &.{ env.bin_dir, "codex" });
    defer env.a.free(exe);
    const marker = try std.fs.path.join(env.a, &.{ env.root, "started" });
    defer env.a.free(marker);
    const script = try std.fmt.allocPrint(env.a, "#!/bin/sh\necho probe >> '{s}'\nexec /bin/sleep 8\n", .{marker});
    defer env.a.free(script);
    try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = exe, .data = script, .flags = .{ .permissions = .fromMode(0o755) } });
    try env.startDaemon(&.{}, .ignore);
    const pid = env.daemon.?.id.?;
    const Probe = struct {
        fn run(dir: []const u8) void {
            const a = std.heap.page_allocator;
            var body: ?[]u8 = null;
            defer if (body) |b| a.free(b);
            _ = args.call(a, dir, "probe", "", "{\"Runtime\":\"codex\"}", &body) catch {};
        }
    };
    const probe = try std.Thread.spawn(.{}, Probe.run, .{env.data_dir});
    defer probe.join();
    const deadline = std.Io.Clock.awake.now(t.io).toMilliseconds() + 5000;
    while (std.Io.Clock.awake.now(t.io).toMilliseconds() < deadline) {
        std.Io.Dir.cwd().access(t.io, marker, .{}) catch {
            try t.io.sleep(.fromMilliseconds(10), .awake);
            continue;
        };
        break;
    } else return error.ProbeDidNotStart;

    const start = std.Io.Clock.awake.now(t.io).toMilliseconds();
    var restart = try env.run(&.{ "ctl", "restart" }, null);
    defer restart.deinit(env.a);
    try t.expectEqual(@as(?u8, 0), restart.code);
    try t.expect(std.Io.Clock.awake.now(t.io).toMilliseconds() - start < 4000);
    const info = try std.json.parseFromSlice(args.PingInfo, env.a, restart.stdout, .{ .ignore_unknown_fields = true });
    defer info.deinit();
    try t.expect(info.value.PID != pid);
    try t.expect(args.waitForHandoff(env.a, env.data_dir, 500, pid) == .replaced);
    const cached = try std.fs.path.join(env.a, &.{ env.data_dir, "probe_cache.json" });
    defer env.a.free(cached);
    try t.expectError(error.FileNotFound, std.Io.Dir.cwd().access(t.io, cached, .{}));
}
