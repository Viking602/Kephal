const std = @import("std");
const builtin = @import("builtin");
const ipc = @import("ipc_client.zig");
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

pub fn resolveDataDir(a: Allocator, io: std.Io, env: Env.Map) ![]u8 {
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    if (env.get("KEPHAL_DATA_DIR")) |dir| if (dir.len != 0)
        return std.fs.path.resolveAlloc(a, &.{ cwd, dir });
    const home_dir = env.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse return error.NoHomeDirectory;
    if (home_dir.len == 0) return error.NoHomeDirectory;
    const channel = std.mem.trim(u8, env.get("KEPHAL_CHANNEL") orelse "", " \t\r\n");
    const dev = std.mem.trim(u8, env.get("KEPHAL_DEV") orelse "", " \t\r\n");
    const is_dev = std.ascii.eqlIgnoreCase(channel, "dev") or
        std.ascii.eqlIgnoreCase(dev, "dev") or std.ascii.eqlIgnoreCase(dev, "yes") or
        std.ascii.eqlIgnoreCase(dev, "true") or std.mem.eql(u8, dev, "1");
    return std.fs.path.resolveAlloc(a, &.{ cwd, home_dir, if (is_dev) ".kephal-dev" else ".kephal" });
}

pub fn resolveDefaultDataDir(a: Allocator) ![]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    var env = try environment(a, io);
    defer env.deinit();
    return resolveDataDir(a, io, env);
}

fn reachable(client: ipc.Client, a: Allocator) anyerror!void {
    const pong = try client.typed(p.ConnectInfo, a, "ping", "", null, 600);
    defer pong.deinit();
    if (!std.mem.eql(u8, pong.value.Backend, "kephal")) return error.UnexpectedBackend;
}

fn reap(child: std.process.Child) void {
    var owned = child;
    _ = owned.wait(std.Io.Threaded.global_single_threaded.io()) catch {};
}

/// GUI semantics: reuse a live daemon, including an older build. Start only the specified executable.
pub fn ensureDaemon(a: Allocator, exe_path: []const u8, data_dir: []const u8) !void {
    if (data_dir.len == 0 or exe_path.len == 0) return error.InvalidArgument;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    const dir = try std.fs.path.resolveAlloc(a, &.{ cwd, data_dir });
    defer a.free(dir);
    const client: ipc.Client = .{ .io = io, .data_dir = dir };
    if (reachable(client, a)) return else |err| switch (err) {
        error.DaemonUnavailable, error.FileNotFound, error.ConnectionRefused => {},
        else => return err,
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
    const until = std.Io.Clock.awake.now(io).toMilliseconds() + 8000;
    while (std.Io.Clock.awake.now(io).toMilliseconds() < until) {
        if (reachable(client, a)) return else |_| {}
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    return error.DaemonStartTimeout;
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
