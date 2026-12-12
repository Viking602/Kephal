//! Helpers for the CLI end-to-end tests. A test runs the installed kephal binary against a daemon
//! on a new temporary data directory. daemon/build.zig passes the binary path in test_options.
//! The daemon and the CLI get PATH=<root>/bin and HOME=<root>/home. So the daemon finds only the
//! fake runtimes that a test writes to <root>/bin, and never a real agent CLI of the host.
//! Every wait polls a condition until a deadline. No test step waits for a fixed time.
const std = @import("std");
const builtin = @import("builtin");
const args = @import("args.zig");

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub const Result = struct {
    /// The exit code, or null when a signal ended the process.
    code: ?u8,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(r: *Result, a: std.mem.Allocator) void {
        a.free(r.stdout);
        a.free(r.stderr);
    }
};

/// A fake agent CLI. It reads stdin and never answers, so a run on it stays active until it is cancelled.
const silent_runtime =
    \\#!/bin/sh
    \\while read -r line; do :; done
    \\
;

pub const Env = struct {
    a: std.mem.Allocator,
    exe: []const u8,
    root: []u8,
    data_dir: []u8,
    bin_dir: []u8,
    environ: std.process.Environ.Map,
    /// Process spawn needs an Io with an allocator. global_single_threaded has none.
    threaded: *std.Io.Threaded,
    daemon: ?std.process.Child = null,
    runs: usize = 0,

    /// Creates /tmp/kephal-cli-e2e-<random>. A short path keeps the daemon socket path short.
    pub fn init(a: std.mem.Allocator) !Env {
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        const exe: []const u8 = @import("test_options").kephal_exe;
        var raw: [8]u8 = undefined;
        io().random(&raw);
        const hex = std.fmt.bytesToHex(raw, .lower);
        const root = try std.fmt.allocPrint(a, "/tmp/kephal-cli-e2e-{s}", .{&hex});
        errdefer a.free(root);
        const data_dir = try std.fs.path.join(a, &.{ root, "data" });
        errdefer a.free(data_dir);
        const bin_dir = try std.fs.path.join(a, &.{ root, "bin" });
        errdefer a.free(bin_dir);
        const home_dir = try std.fs.path.join(a, &.{ root, "home" });
        defer a.free(home_dir);
        for ([_][]const u8{ data_dir, bin_dir, home_dir }) |d| try std.Io.Dir.cwd().createDirPath(io(), d);

        var environ = try (std.process.Environ{ .block = .{ .slice = std.mem.span(std.c.environ) } }).createMap(a);
        errdefer environ.deinit();
        try environ.put("PATH", bin_dir);
        try environ.put("HOME", home_dir);
        for ([_][]const u8{ "KEPHAL_DATA_DIR", "KEPHAL_DEV", "KEPHAL_CHANNEL", "KEPHAL_THREAD_ID", "KEPHAL_WORKSPACE_TOKEN" }) |k| _ = environ.swapRemove(k);
        const threaded = try a.create(std.Io.Threaded);
        threaded.* = std.Io.Threaded.init(a, .{});
        return .{ .a = a, .exe = exe, .root = root, .data_dir = data_dir, .bin_dir = bin_dir, .environ = environ, .threaded = threaded };
    }

    /// Stops every daemon on data_dir (also one that `ctl restart` started), reaps the child and deletes root.
    pub fn deinit(env: *Env) void {
        var body: ?[]u8 = null;
        _ = args.call(env.a, env.data_dir, "shutdown", "", "null", &body) catch {};
        if (body) |b| env.a.free(b);
        const gone = args.waitGone(env.a, env.data_dir, 15_000);
        if (env.daemon) |*child| {
            if (gone) _ = child.wait(env.procIo()) catch {} else child.kill(env.procIo());
        }
        env.threaded.deinit();
        env.a.destroy(env.threaded);
        std.Io.Dir.cwd().deleteTree(io(), env.root) catch {};
        env.environ.deinit();
        env.a.free(env.bin_dir);
        env.a.free(env.data_dir);
        env.a.free(env.root);
    }

    /// The Io for spawn, wait and kill of child processes.
    pub fn procIo(env: *Env) std.Io {
        return env.threaded.io();
    }

    /// Writes the silent fake runtime as <root>/bin/<name>.
    pub fn fakeRuntime(env: *Env, name: []const u8) !void {
        const path = try std.fs.path.join(env.a, &.{ env.bin_dir, name });
        defer env.a.free(path);
        try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = path, .data = silent_runtime, .flags = .{ .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o755) } });
    }

    /// Starts `kephal daemon --data-dir <data_dir> <extra...>` and waits until it answers ping.
    pub fn startDaemon(env: *Env, extra: []const []const u8, stdin: std.process.SpawnOptions.StdIo) !void {
        const log_path = try std.fs.path.join(env.a, &.{ env.root, "daemon.log" });
        defer env.a.free(log_path);
        const log = try std.Io.Dir.cwd().createFile(io(), log_path, .{ .truncate = false });
        defer log.close(io());
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(env.a);
        try argv.appendSlice(env.a, &.{ env.exe, "daemon", "--data-dir", env.data_dir });
        try argv.appendSlice(env.a, extra);
        env.daemon = try std.process.spawn(env.procIo(), .{ .argv = argv.items, .environ_map = &env.environ, .stdin = stdin, .stdout = .{ .file = log }, .stderr = .{ .file = log } });
        if (args.waitReady(env.a, env.data_dir, 15_000, -1) == null) return error.DaemonNotReady;
    }

    /// Runs `kephal <argv...> --data-dir <data_dir>` to completion. input, when set, is its stdin.
    pub fn run(env: *Env, argv_in: []const []const u8, input: ?[]const u8) !Result {
        const a = env.a;
        env.runs += 1;
        const out_path = try std.fmt.allocPrint(a, "{s}/run{d}.out", .{ env.root, env.runs });
        defer a.free(out_path);
        const err_path = try std.fmt.allocPrint(a, "{s}/run{d}.err", .{ env.root, env.runs });
        defer a.free(err_path);
        const in_path = try std.fmt.allocPrint(a, "{s}/run{d}.in", .{ env.root, env.runs });
        defer a.free(in_path);
        const cwd = std.Io.Dir.cwd();
        if (input) |data| try cwd.writeFile(io(), .{ .sub_path = in_path, .data = data });

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        try argv.append(a, env.exe);
        try argv.appendSlice(a, argv_in);
        try argv.appendSlice(a, &.{ "--data-dir", env.data_dir });
        {
            const out_f = try cwd.createFile(io(), out_path, .{});
            defer out_f.close(io());
            const err_f = try cwd.createFile(io(), err_path, .{});
            defer err_f.close(io());
            const in_f: ?std.Io.File = if (input != null) try cwd.openFile(io(), in_path, .{}) else null;
            defer if (in_f) |f| f.close(io());
            var child = try std.process.spawn(env.procIo(), .{
                .argv = argv.items,
                .environ_map = &env.environ,
                .stdin = if (in_f) |f| .{ .file = f } else .ignore,
                .stdout = .{ .file = out_f },
                .stderr = .{ .file = err_f },
            });
            const term = try child.wait(env.procIo());
            const code: ?u8 = switch (term) {
                .exited => |c| c,
                else => null,
            };
            const stdout = try cwd.readFileAlloc(io(), out_path, a, .limited(8 << 20));
            errdefer a.free(stdout);
            return .{ .code = code, .stdout = stdout, .stderr = try cwd.readFileAlloc(io(), err_path, a, .limited(8 << 20)) };
        }
    }

    /// One RPC to the daemon, made in-process for test setup. Returns the JSON reply. The caller frees it.
    pub fn rpc(env: *Env, method: []const u8, params: []const u8) ![]u8 {
        var body: ?[]u8 = null;
        const r = try args.call(env.a, env.data_dir, method, "", params, &body);
        switch (r) {
            .ok => |b| return b,
            .err => |e| {
                std.debug.print("rpc {s} failed: {s} {s}\n", .{ method, e.code, e.message });
                if (body) |b| env.a.free(b);
                return error.RpcFailed;
            },
        }
    }

    /// The string field "ID" of an RPC reply.
    pub fn rpcId(env: *Env, method: []const u8, params: []const u8) ![]u8 {
        const body = try env.rpc(method, params);
        defer env.a.free(body);
        const parsed = try std.json.parseFromSlice(struct { ID: []const u8 }, env.a, body, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        return env.a.dupe(u8, parsed.value.ID);
    }

    /// Opens <root>/work as a project and creates a codex thread in it. Returns the thread ID.
    pub fn newThread(env: *Env, title: []const u8) ![]u8 {
        const a = env.a;
        const work = try std.fs.path.join(a, &.{ env.root, "work" });
        defer a.free(work);
        try std.Io.Dir.cwd().createDirPath(io(), work);
        const pp = try std.json.Stringify.valueAlloc(a, .{ .Path = work, .Name = "work" }, .{});
        defer a.free(pp);
        const project_id = try env.rpcId("project.open", pp);
        defer a.free(project_id);
        const tp = try std.json.Stringify.valueAlloc(a, .{ .ProjectID = project_id, .Title = title, .Runtime = "codex" }, .{});
        defer a.free(tp);
        return env.rpcId("thread.create", tp);
    }

    /// Starts a run with the prompt text on the thread. Returns the run ID.
    pub fn startRun(env: *Env, thread_id: []const u8, text: []const u8) ![]u8 {
        const p = try std.json.Stringify.valueAlloc(env.a, .{ .ThreadID = thread_id, .Text = text }, .{});
        defer env.a.free(p);
        return env.rpcId("run.send", p);
    }

    /// Waits until the daemon reports `want` active runs.
    pub fn waitActiveRuns(env: *Env, want: i64) !void {
        const deadline = nowMs() + 15_000;
        while (nowMs() < deadline) {
            var raw: ?[]u8 = null;
            const info = args.ping(env.a, env.data_dir, &raw);
            if (raw) |r| env.a.free(r);
            if (info) |i| if (i.ActiveRuns == want) return;
            args.sleepMs(20);
        }
        return error.Timeout;
    }
};

fn nowMs() i64 {
    return std.Io.Clock.awake.now(io()).toMilliseconds();
}

/// True when haystack contains needle. Prints both on a miss, so a failed test shows the output.
pub fn contains(haystack: []const u8, needle: []const u8) bool {
    if (std.mem.indexOf(u8, haystack, needle) != null) return true;
    std.debug.print("expected to find \"{s}\" in:\n{s}\n", .{ needle, haystack });
    return false;
}

test "e2e: --exit-with-parent stops the daemon when its stdin closes" {
    var env = try Env.init(std.testing.allocator);
    defer env.deinit();
    try env.startDaemon(&.{"--exit-with-parent"}, .pipe);
    // The parent process ends: the write end of the daemon's stdin closes.
    env.daemon.?.stdin.?.close(env.procIo());
    env.daemon.?.stdin = null;
    try std.testing.expect(args.waitGone(env.a, env.data_dir, 15_000));
    const term = try env.daemon.?.wait(env.procIo());
    env.daemon = null;
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
}

test "e2e: unknown mode and unknown flag exit 1 with the Go messages" {
    var env = try Env.init(std.testing.allocator);
    defer env.deinit();
    // Go TestRunUnknownMode: the error names the mode.
    var mode = try env.run(&.{"bogus-mode"}, null);
    defer mode.deinit(env.a);
    try std.testing.expectEqual(@as(?u8, 1), mode.code);
    try std.testing.expect(contains(mode.stderr, "unknown mode \"bogus-mode\""));
    // Go flag package: "flag provided but not defined: -bogus", exit 1.
    var flag = try env.run(&.{ "ctl", "--bogus", "ping" }, null);
    defer flag.deinit(env.a);
    try std.testing.expectEqual(@as(?u8, 1), flag.code);
    try std.testing.expect(std.mem.startsWith(u8, flag.stderr, "flag provided but not defined: -bogus\n"));
    try std.testing.expectEqualStrings("", flag.stdout);
}
