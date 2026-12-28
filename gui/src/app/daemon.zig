const std = @import("std");
const builtin = @import("builtin");
const ipc = @import("ipc_client.zig");
const unix = @import("shared").transport_unix;
pub const isDaemonSuccessor = @import("shared").protocol.isDaemonSuccessor;
const p = @import("protocol.zig");
const Allocator = std.mem.Allocator;
const Env = std.process.Environ;
const Dir = std.Io.Dir;

fn environment(a: Allocator, io: std.Io) !Env.Map {
    if (builtin.os.tag == .windows) return (Env{ .block = .global }).createMap(a);
    if (builtin.link_libc) {
        return (Env{ .block = .{ .slice = std.mem.span(std.c.environ) } }).createMap(a);
    }
    const bytes = try Dir.cwd().readFileAlloc(io, "/proc/self/environ", a, .limited(16 << 20));
    defer a.free(bytes);
    var env = Env.Map.init(a);
    errdefer env.deinit();
    var it = std.mem.tokenizeScalar(u8, bytes, 0);
    while (it.next()) |item| {
        const i = std.mem.indexOfScalar(u8, item, '=') orelse continue;
        try env.put(item[0..i], item[i + 1 ..]);
    }
    return env;
}

pub fn devChannel(env: Env.Map, exe_path: []const u8) bool {
    const channel = std.mem.trim(u8, env.get("KEPHAL_CHANNEL") orelse "", " \t\r\n");
    const dev = std.mem.trim(u8, env.get("KEPHAL_DEV") orelse "", " \t\r\n");
    return std.ascii.eqlIgnoreCase(std.fs.path.stem(std.fs.path.basename(exe_path)), "kephal-gui-dev") or std.ascii.eqlIgnoreCase(channel, "dev") or
        std.ascii.eqlIgnoreCase(dev, "dev") or std.ascii.eqlIgnoreCase(dev, "yes") or
        std.ascii.eqlIgnoreCase(dev, "true") or std.mem.eql(u8, dev, "1");
}

pub fn resolveDataDir(a: Allocator, io: std.Io, env: Env.Map) ![]u8 {
    const exe = try std.process.executablePathAlloc(io, a);
    defer a.free(exe);
    return channelDataDir(a, io, env, devChannel(env, exe));
}

pub fn channelDataDir(a: Allocator, io: std.Io, env: Env.Map, is_dev: bool) ![]u8 {
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    if (env.get("KEPHAL_DATA_DIR")) |dir| if (dir.len != 0)
        return std.fs.path.resolveAlloc(a, &.{ cwd, dir });
    const home_dir = env.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse return error.NoHomeDirectory;
    if (home_dir.len == 0) return error.NoHomeDirectory;
    return std.fs.path.resolveAlloc(a, &.{ cwd, home_dir, if (is_dev) ".kephal-dev" else ".kephal" });
}

pub fn resolveDefaultDataDir(a: Allocator) ![]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    var env = try environment(a, io);
    defer env.deinit();
    return resolveDataDir(a, io, env);
}

fn queryInfo(client: ipc.Client, a: Allocator, timeout_ms: u32) anyerror!std.json.Parsed(p.ConnectInfo) {
    const pong = try client.typed(p.ConnectInfo, a, "ping", "", null, timeout_ms);
    errdefer pong.deinit();
    if (!std.mem.eql(u8, pong.value.Backend, "kephal")) return error.UnexpectedBackend;
    return pong;
}

pub fn isIdle(info: p.ConnectInfo) bool {
    return std.mem.eql(u8, info.Backend, "kephal") and
        info.ActiveJobs == 0 and
        info.ActiveRuns == 0 and
        info.ActiveDAGRuns == 0 and
        info.ActiveTerminals == 0;
}

fn reap(child: std.process.Child) void {
    var owned = child;
    _ = owned.wait(std.Io.Threaded.global_single_threaded.io()) catch {};
}

/// GUI semantics: reuse a live daemon, or start the specified executable when absent.
pub fn ensureDaemon(a: Allocator, exe_path: []const u8, data_dir: []const u8) !void {
    return ensureDaemonWithBuild(a, exe_path, data_dir, "");
}

const StartAction = enum { launch, reuse };
const shutdown_timeout_ms = 30_000;
const startup_timeout_ms = 15_000;

pub fn isTransientIpcError(err: anyerror) bool {
    return switch (err) {
        error.DaemonUnavailable,
        error.FileNotFound,
        error.ConnectionRefused,
        error.Timeout,
        error.EndOfStream,
        error.ConnectionResetByPeer,
        error.BrokenPipe,
        error.PipeClosed,
        error.PipeOpenFailed,
        error.ReadFailed,
        error.WriteFailed,
        error.IoReadFailed,
        error.IoWriteFailed,
        => true,
        else => false,
    };
}

// Closing IPC and releasing the instance lock are separate steps. A daemon
// starting up can also own the lock before it is ready to answer its first ping.
fn waitForOwner(a: Allocator, client: ipc.Client, replacing_pid: ?i64, timeout_ms: i64) !StartAction {
    const io = client.io;
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + timeout_ms;
    while (true) {
        if (queryInfo(client, a, 250)) |reply| {
            defer reply.deinit();
            if (replacing_pid == null or isDaemonSuccessor(replacing_pid.?, reply.value.PID)) return .reuse;
        } else |err| switch (err) {
            error.DaemonUnavailable, error.FileNotFound, error.ConnectionRefused => {
                if (unix.instanceLockReleased(a, client.data_dir, replacing_pid)) return .launch;
            },
            else => if (!isTransientIpcError(err)) return err,
        }
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline)
            return if (replacing_pid != null) error.DaemonShutdownTimeout else error.DaemonStartTimeout;
        try io.sleep(.fromMilliseconds(25), .awake);
    }
}

/// Like `ensureDaemon`, except when `expected_build_id` is newer than a running daemon that
/// currently has no active runs/DAG runs/terminals, it automatically restarts the idle daemon
/// onto `exe_path` so the user never sees a stale-backend alert on startup.
pub fn ensureDaemonWithBuild(a: Allocator, exe_path: []const u8, data_dir: []const u8, expected_build_id: []const u8) !void {
    return ensure(a, exe_path, data_dir, expected_build_id, null);
}

/// The desktop already sent shutdown once. A timeout/disconnect can precede
/// lock release. Never send it again or replace a peer's newly started daemon.
pub fn startAfterShutdown(a: Allocator, exe_path: []const u8, data_dir: []const u8, previous_pid: i64) !void {
    return ensure(a, exe_path, data_dir, "", previous_pid);
}

fn ensure(a: Allocator, exe_path: []const u8, data_dir: []const u8, expected_build_id: []const u8, replacing_pid: ?i64) !void {
    if (data_dir.len == 0 or exe_path.len == 0) return error.InvalidArgument;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    const dir = try std.fs.path.resolveAlloc(a, &.{ cwd, data_dir });
    defer a.free(dir);
    const client: ipc.Client = .{ .io = io, .data_dir = dir };
    if (replacing_pid) |pid| {
        if (try waitForOwner(a, client, pid, shutdown_timeout_ms) == .reuse) return;
    } else if (queryInfo(client, a, 600)) |pong| {
        const old_pid = pong.value.PID;
        const should_replace = expected_build_id.len > 0 and
            @import("store.zig").isOlderBuild(pong.value.BuildID, expected_build_id) and
            isIdle(pong.value) and
            pong.value.Clients <= 1;
        pong.deinit();
        if (!should_replace) return;

        // Gracefully shut down the idle outdated daemon before launching the newer binary.
        // prepare_restart checks for work and stops in one locked step; it refuses a busy daemon.
        if (client.typed(bool, a, "daemon.prepare_restart", "", null, 1500)) |stopped| {
            defer stopped.deinit();
            if (!stopped.value or try waitForOwner(a, client, old_pid, shutdown_timeout_ms) == .reuse) return;
        } else |_| {
            return;
        }
    } else |err| switch (err) {
        error.DaemonUnavailable, error.FileNotFound, error.ConnectionRefused => {
            if (!unix.instanceLockReleased(a, dir, null) and try waitForOwner(a, client, null, startup_timeout_ms) == .reuse) return;
        },
        else => {
            if (!isTransientIpcError(err)) return err;
            if (try waitForOwner(a, client, null, startup_timeout_ms) == .reuse) return;
        },
    }
    var env = try environment(a, io);
    defer env.deinit();
    var child = try spawn(a, io, exe_path, dir, &env, .inherit);
    if (builtin.os.tag == .windows) {
        _ = std.os.windows.ntdll.NtClose(child.thread_handle);
        _ = std.os.windows.ntdll.NtClose(child.id.?);
    } else {
        const thread = std.Thread.spawn(.{}, reap, .{child}) catch |err| {
            child.kill(io);
            return err;
        };
        thread.detach();
    }
    const until = std.Io.Clock.awake.now(io).toMilliseconds() + startup_timeout_ms;
    while (std.Io.Clock.awake.now(io).toMilliseconds() < until) {
        if (queryInfo(client, a, 600)) |pong| {
            pong.deinit();
            return;
        } else |_| {}
        try io.sleep(.fromMilliseconds(25), .awake);
    }
    return error.DaemonStartTimeout;
}

test "GUI waits through the gap between IPC closing and daemon ownership release" {
    if (!unix.is_supported) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(dir);
    const client: ipc.Client = .{ .io = std.testing.io, .data_dir = dir };
    {
        var listener = try unix.Listener.bind(a, dir);
        defer listener.close();
        listener.stopAccepting();
        try std.testing.expectError(error.DaemonUnavailable, unix.dial(a, dir));
        try std.testing.expect(!unix.instanceLockReleased(a, dir, null));
        try std.testing.expectError(error.DaemonStartTimeout, waitForOwner(a, client, null, 30));
        try std.testing.expectError(error.DaemonShutdownTimeout, waitForOwner(a, client, 1, 30));
        // Older versions kept only the temporary lock and unlinked the socket last.
        const lock = try std.fmt.allocPrint(a, "{s}.lock", .{listener.sock_path});
        defer a.free(lock);
        try Dir.cwd().deleteFile(std.testing.io, lock);
        try std.testing.expectError(error.DaemonShutdownTimeout, waitForOwner(a, client, std.c.getpid(), 30));
    }
    try std.testing.expectEqual(.launch, try waitForOwner(a, client, null, 100));
}

/// Called on GUI exit after closing this GUI's own event/terminal connections.
/// Shuts down the daemon cleanly iff it has zero active jobs/runs/DAG runs/terminals
/// and no other attached client (`Clients <= 1`, where 1 is our own `ping` probe).
pub fn shutdownIfIdle(a: Allocator, io: std.Io, data_dir: []const u8) bool {
    if (data_dir.len == 0) return false;
    const cwd = std.process.currentPathAlloc(io, a) catch return false;
    defer a.free(cwd);
    const dir = std.fs.path.resolveAlloc(a, &.{ cwd, data_dir }) catch return false;
    defer a.free(dir);
    const client: ipc.Client = .{ .io = io, .data_dir = dir };

    // Allow a brief grace window for our own just-closed event-poll connection to decrement `Clients`.
    for (0..6) |attempt| {
        const pong = queryInfo(client, a, 500) catch return false;
        const idle = isIdle(pong.value);
        const clients = pong.value.Clients;
        pong.deinit();
        if (!idle) return false;
        if (clients <= 1) {
            if (client.typed(bool, a, "shutdown", "", .{ .if_idle = true }, 1000)) |res| {
                const ok = res.value;
                res.deinit();
                return ok;
            } else |_| return false;
        }
        if (attempt < 5) io.sleep(.fromMilliseconds(25), .awake) catch return false;
    }
    return false;
}

/// Starts a background process and returns its owned handle to the caller.
/// env is a private copy of the child environment and is sanitized in place.
pub fn spawn(a: Allocator, io: std.Io, exe_path: []const u8, dir: []const u8, env: *Env.Map, cwd: std.process.Child.Cwd) !std.process.Child {
    const logs_path = try std.fs.path.join(a, &.{ dir, "logs" });
    defer a.free(logs_path);
    var logs = try Dir.cwd().createDirPathOpen(io, logs_path, .{
        .permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700),
    });
    defer logs.close(io);
    if (logs.statFile(io, "daemon.log", .{})) |st| {
        if (st.size > 10 << 20) try logs.rename("daemon.log", logs, "daemon.log.1", io);
    } else |err| if (err != error.FileNotFound) return err;
    const file = try logs.createFile(io, "daemon.log", .{ .truncate = false, .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600) });
    defer file.close(io);
    var writer = file.writerStreaming(io, &.{});
    try writer.seekTo(try file.length(io));
    // GUI fixtures must not start installed agent CLIs that outlive the temporary home.
    if (builtin.is_test) try env.put("KEPHAL_TEST_RUNTIME_DIR", dir);
    for ([_][]const u8{ "CLAUDECODE", "CODEX_THREAD_ID", "KEPHAL_WORKSPACE_TOKEN", "KEPHAL_THREAD_ID", "OSC7577_TOKEN" }) |key| _ = env.swapRemove(key);
    return std.process.spawn(io, .{
        .argv = &.{ exe_path, "daemon", "--data-dir", dir },
        .environ_map = env,
        .cwd = cwd,
        .stdin = .ignore,
        .stdout = .{ .file = file },
        .stderr = .{ .file = file },
        .create_no_window = true,
        .pgid = if (builtin.os.tag == .windows) null else 0,
    });
}
