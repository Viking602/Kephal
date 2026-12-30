//! Kephal Pure-Zig Unified Binary (`kephal-zig`):
//! Subcommands:
//!   gui [--mode desktop|tui|terminal]  Open kephal-gui (default when no subcommand)
//!   daemon [--data-dir <dir>]     Run persistent v1+v2 IPC daemon + Core Actor
//!   mcp / browser-mcp / computer-mcp  Ultralight stdio<->IPC MCP bridge (~2-4 MB RSS!)
//!   ping [--data-dir <dir>]       Check live daemon via IPC v2/v1
//!   version                       Print version & build info
//!   doctor                        Verify SQLite, Zstd, Seatbelt/Sandbox, CUA & 5 runtimes
const std = @import("std");
const builtin = @import("builtin");
pub const shared = @import("shared");
pub const assets = @import("assets");
pub const c_libs = @import("c_libs.zig");
pub const http = @import("net/http.zig");
pub const store_migrations = @import("store/migrations.zig");
pub const store_archive = @import("store/archive.zig");
pub const store_db = @import("store/db.zig");
pub const pty = @import("pty/pty.zig");
pub const workspace = @import("workspace/workspace.zig");
pub const actor = @import("core/actor.zig");
pub const router = @import("core/router.zig");
pub const cli = @import("cli/registry.zig");
pub const mcp_bridge = @import("mcp/bridge.zig");
pub const mcp_external = @import("mcp/external.zig");
pub const runtime = @import("runtime/registry.zig");
pub const runtime_executor = @import("runtime/executor.zig");
pub const runtime_thread_lock = @import("runtime/thread_lock.zig");
pub const runtime_discover = @import("runtime/discover.zig");
pub const runtime_version = @import("runtime/version.zig");
pub const runtime_auth = @import("runtime/auth.zig");
pub const runtime_title = @import("runtime/title.zig");
pub const providers = @import("providers/providers.zig");
pub const subagent = @import("subagent/subagent.zig");
pub const sandbox = @import("sandbox/sandbox.zig");
pub const ext = @import("ext/ext.zig");
pub const relay = @import("relay/relay.zig");
pub const cua = @import("cua/cua.zig");
pub const github = @import("github/github.zig");
pub const judge = @import("judge/judge.zig");
pub const updater = @import("updater/updater.zig");
pub const browser = @import("browser/browser.zig");

pub const version = @import("build_info.zig").version;

/// Matches `gui/src/desktop/desktop.zig` build fingerprint (`release:<size>:<mtime_ns>`)
/// so `kephal-gui` recognizes the running Zig daemon as up-to-date.
pub fn computeBuildIdAlloc(a: std.mem.Allocator, exe_path: []const u8) ![]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    if (exe_path.len > 0) {
        if (std.Io.Dir.cwd().statFile(io, exe_path, .{})) |st| {
            return std.fmt.allocPrint(a, "release:{d}:{d}", .{ st.size, st.mtime.nanoseconds });
        } else |_| {}
    }
    return a.dupe(u8, "release:0:unknown");
}

fn writeOut(s: []const u8) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.File.stdout().writeStreamingAll(io, s) catch {};
}

fn resolveDataDir(a: std.mem.Allocator, exe_path: []const u8, override: []const u8) ![]u8 {
    if (override.len > 0) return actor.dataDirAlloc(a, override);
    if (std.c.getenv("KEPHAL_DATA_DIR")) |v| {
        const s = std.mem.span(v);
        if (s.len > 0) return actor.dataDirAlloc(a, s);
    }
    const home_key = if (builtin.os.tag == .windows) "USERPROFILE" else "HOME";
    const home_c = std.c.getenv(home_key) orelse return error.NoHomeDirectory;
    const home = std.mem.span(home_c);
    if (home.len == 0) return error.NoHomeDirectory;
    const dir = try std.fs.path.join(a, &.{ home, if (devChannel(exe_path)) ".kephal-dev" else ".kephal" });
    defer a.free(dir);
    return actor.dataDirAlloc(a, dir);
}

test "agenticFS relative CLI profiles resolve before IPC and preserve memory stores" {
    const t = std.testing;
    const a = t.allocator;
    const cwd = try std.process.currentPathAlloc(t.io, a);
    defer a.free(cwd);
    const expected = try std.fs.path.resolveAlloc(a, &.{ cwd, "profile" });
    defer a.free(expected);
    const dir = try resolveDataDir(a, "kephal", "./sub/../profile");
    defer a.free(dir);
    try t.expectEqualStrings(expected, dir);
    for ([_][]const u8{ "", ":memory:" }) |sentinel| {
        const unchanged = try actor.dataDirAlloc(a, sentinel);
        defer a.free(unchanged);
        try t.expectEqualStrings(sentinel, unchanged);
    }
}

fn devChannel(exe: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(std.fs.path.stem(std.fs.path.basename(exe)), "kephal-dev")) return true;
    if (std.c.getenv("KEPHAL_CHANNEL")) |ch| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, std.mem.span(ch), " \t\r\n"), "dev")) return true;
    }
    if (std.c.getenv("KEPHAL_DEV")) |v| {
        const flag = std.mem.trim(u8, std.mem.span(v), " \t\r\n");
        inline for (.{ "1", "yes", "true", "dev" }) |yes| if (std.ascii.eqlIgnoreCase(flag, yes)) return true;
    }
    return false;
}

fn setWindowsProcessAumid(self_exe: []const u8) void {
    if (comptime builtin.os.tag != .windows) return;
    const api = struct {
        extern "shell32" fn SetCurrentProcessExplicitAppUserModelID(app_id: [*:0]const u16) callconv(.winapi) i32;
    };
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const aumid = if (devChannel(self_exe)) wide("dev.kephal.desktop.dev") else wide("dev.kephal.desktop");
    _ = api.SetCurrentProcessExplicitAppUserModelID(aumid);
}

fn findSiblingGuiAlloc(a: std.mem.Allocator, self_exe: []const u8) ![]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    if (std.c.getenv("KEPHAL_GUI_EXE")) |v| {
        const s = std.mem.span(v);
        if (s.len > 0) return a.dupe(u8, s);
    }
    const dir = std.fs.path.dirname(self_exe) orelse ".";
    const suffix = if (builtin.os.tag == .windows) ".exe" else "";
    if (devChannel(self_exe)) {
        const dev_path = try std.fs.path.join(a, &.{ dir, "kephal-gui-dev" ++ suffix });
        if (std.Io.Dir.cwd().statFile(io, dev_path, .{})) |_| {
            return dev_path;
        } else |_| {
            a.free(dev_path);
        }
    }
    const path = try std.fs.path.join(a, &.{ dir, "kephal-gui" ++ suffix });
    errdefer a.free(path);
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return error.GuiBinaryNotFound;
    return path;
}

/// `kephal --mode` values. kephal-gui maps each one to its window surface.
const gui_modes = [_][]const u8{ "desktop", "tui", "terminal" };
const gui_mode_usage = "kephal: --mode needs one of: desktop, tui, terminal\n";

fn isGuiMode(value: []const u8) bool {
    for (gui_modes) |m| if (std.mem.eql(u8, value, m)) return true;
    return false;
}

fn launchNativeGui(a: std.mem.Allocator, gui_exe: []const u8, self_exe: []const u8, data_dir: []const u8, mode: ?[]const u8) !void {
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var env = try (std.process.Environ{
        .block = if (builtin.os.tag == .windows) .global else .{ .slice = std.mem.span(std.c.environ) },
    }).createMap(a);
    defer env.deinit();
    try env.put("KEPHAL_DATA_DIR", data_dir);
    if (devChannel(self_exe)) {
        try env.put("KEPHAL_CHANNEL", "dev");
    }

    const argv = [_][]const u8{ gui_exe, "--data-dir", data_dir, "--daemon-exe", self_exe, "--mode", mode orelse "" };
    var child = try std.process.spawn(io, .{
        .argv = if (mode != null) &argv else argv[0..5],
        .environ_map = &env,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
        .create_no_window = true,
    });
    _ = try child.wait(io);
}

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const raw_args = try init.minimal.args.toSlice(init.arena.allocator());
    // Hidden Landlock helper of the Landlock sandbox backend (Go cli.Run checks
    // LandlockHelperMode first): restrict this process, then exec the command.
    if (raw_args.len >= 2 and std.mem.eql(u8, raw_args[1], @import("sandbox/landlock.zig").helper_mode)) {
        const aa = init.arena.allocator();
        const words = try aa.alloc([]const u8, raw_args.len - 2);
        for (raw_args[2..], words) |w, *o| o.* = w;
        std.process.exit(@import("sandbox/landlock.zig").run(aa, init.io, init.environ_map, words));
    }

    // A CLI terminal keeper (pty/keeper.zig): the parent of one terminal
    // program, so the program outlives a daemon restart.
    if (raw_args.len >= 2 and std.mem.eql(u8, raw_args[1], "pty-keeper")) {
        std.process.exit(@import("pty/keeper.zig").main(raw_args[2..]));
    }
    shared.timeline_json.enableAcceleration(init.io);
    // Keep the sentinel type so `free` releases the same length that was allocated.
    const self_exe: [:0]u8 = std.process.executablePathAlloc(std.Io.Threaded.global_single_threaded.io(), a) catch
        try a.dupeSentinel(u8, if (raw_args.len > 0) raw_args[0] else "kephal", 0);
    defer a.free(self_exe);

    // The command word can follow global flags (`kephal --data-dir d flow ls`).
    // Only an argument list without a command word opens the GUI.
    const argv = raw_args[1..];
    const cmd_index = cli.args.positionalIndex(argv, &.{"--mode"});
    var cmd: []const u8 = if (cmd_index) |n| argv[n] else "gui";
    // The arguments without the command word.
    const rest: []const [:0]const u8 = if (cmd_index) |n| blk: {
        if (n == 0) break :blk argv[1..];
        const r = try init.arena.allocator().alloc([:0]const u8, argv.len - 1);
        @memcpy(r[0..n], argv[0..n]);
        @memcpy(r[n..], argv[n + 1 ..]);
        break :blk r;
    } else argv;
    if (cmd_index == null) for (rest) |x| {
        if (std.mem.eql(u8, x, "--version") or std.mem.eql(u8, x, "-version")) cmd = "version";
    };
    // A registered CLI command prints its own help. Help for every other mode
    // prints the usage here, before any GUI, daemon or MCP server starts.
    const help = std.mem.eql(u8, cmd, "help") or (!isCliCommand(cmd) and for (rest) |x| {
        if (cli.args.isHelpFlag(x)) break true;
    } else false);
    if (help) {
        var obuf: [4096]u8 = undefined;
        var ow = std.Io.File.stdout().writerStreaming(std.Io.Threaded.global_single_threaded.io(), &obuf);
        try writeUsage(&ow.interface);
        try ow.interface.flush();
        return;
    }

    if (std.mem.eql(u8, cmd, "version")) {
        const bid = computeBuildIdAlloc(a, self_exe) catch try a.dupe(u8, "release:0:unknown");
        defer a.free(bid);
        const line = try std.fmt.allocPrint(a, "kephal {s} ({s})\n", .{ version, bid });
        defer a.free(line);
        writeOut(line);
        return;
    }

    var data_dir_opt: []const u8 = "";
    var token_opt: []const u8 = "";
    var thread_opt: []const u8 = "";
    var command_id_opt: []const u8 = "";
    var exit_with_parent = false;
    var external = false;
    var mode_opt: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        // "--flag value" and "--flag=value", as the CLI parser of args.zig accepts them.
        const eq = std.mem.indexOfScalar(u8, rest[i], '=');
        const name = rest[i][0 .. eq orelse rest[i].len];
        const inline_value: ?[]const u8 = if (eq) |e| rest[i][e + 1 ..] else null;
        const value_ptr: ?*[]const u8 = if (std.mem.eql(u8, name, "--data-dir"))
            &data_dir_opt
        else if (std.mem.eql(u8, name, "--token"))
            &token_opt
        else if (std.mem.eql(u8, name, "--thread-id"))
            &thread_opt
        else if (std.mem.eql(u8, name, "--command-id"))
            &command_id_opt
        else
            null;
        if (value_ptr) |p| {
            if (inline_value) |v| {
                p.* = v;
            } else if (i + 1 < rest.len) {
                i += 1;
                p.* = rest[i];
            }
        } else if (std.mem.eql(u8, rest[i], "--exit-with-parent")) {
            exit_with_parent = true;
        } else if (std.mem.eql(u8, rest[i], "--external")) {
            external = true;
        } else if (std.mem.eql(u8, name, "--mode")) {
            if (inline_value) |v| {
                mode_opt = v;
            } else {
                i += 1;
                mode_opt = if (i < rest.len) rest[i] else "";
            }
        }
    }

    const data_dir = try resolveDataDir(a, self_exe, data_dir_opt);
    defer a.free(data_dir);

    if (std.mem.eql(u8, cmd, "gui")) {
        setWindowsProcessAumid(self_exe);
        if (mode_opt) |m| if (!isGuiMode(m)) {
            std.Io.File.stderr().writeStreamingAll(std.Io.Threaded.global_single_threaded.io(), gui_mode_usage) catch {};
            std.process.exit(2);
        };
        const gui_exe = try findSiblingGuiAlloc(a, self_exe);
        defer a.free(gui_exe);
        try launchNativeGui(a, gui_exe, self_exe, data_dir, mode_opt);
        return;
    }

    if (std.mem.eql(u8, cmd, "daemon")) {
        setWindowsProcessAumid(self_exe);
        // A release build has no segfault handler by default, so a crash left no
        // line in daemon.log. Print the signal and the stack trace to stderr.
        if (std.debug.have_segfault_handling_support) std.debug.attachSegfaultHandler();
        // Before any thread starts: the children of the daemon get the host environment.
        workspace.restoreHostEnviron();
        const io = std.Io.Threaded.global_single_threaded.io();
        try std.Io.Dir.cwd().createDirPath(io, data_dir);
        // A second launch must lose ownership before opening the store and
        // reconciling "orphaned" runs that the first daemon is still serving.
        const unix = shared.transport_unix;
        const data_lock = if (unix.is_supported) try unix.lockDataDir(a, data_dir) else -1;
        defer if (unix.is_supported) unix.closeFd(data_lock);
        var listener = try shared.transport.Listener.bind(a, data_dir);
        defer listener.close();
        const bid = try computeBuildIdAlloc(a, self_exe);
        defer a.free(bid);
        const d = try actor.Daemon.init(a, data_dir, version, bid, self_exe);
        defer d.deinit();
        // CLI tab programs run under keepers: take back the tabs that the
        // previous daemon left running.
        d.pty.enableKeepers(data_dir, self_exe);
        d.pty.reclaimKeepers();
        const subs = try router.Subsystems.init(a, version, data_dir, self_exe, &d.store);
        defer subs.deinit();
        subs.attach(d);
        const storage_bg = try @import("core/rpc/storage.zig").Background.start(a, d);
        defer storage_bg.stop(a);
        const quota_bg = try @import("core/rpc/providers.zig").QuotaPoller.start(a, d);
        defer quota_bg.stop(a);
        // Go WarmProbes: sync the local Magpie gateway once after start.
        const magpie_th = @import("core/rpc/providers.zig").startStartupSync(d);
        defer if (magpie_th) |t| t.join();
        if (exit_with_parent) try cli.args.exitWithParent(data_dir);
        var reaper: @import("runtime/warm_pool.zig").IdleReaper = .{};
        try reaper.start();
        defer reaper.stop();
        try d.serve(&listener);
        return;
    }

    if (external and std.mem.eql(u8, cmd, "mcp")) return mcp_external.run(a, self_exe, data_dir);
    if (std.mem.eql(u8, cmd, "mcp") or std.mem.eql(u8, cmd, "browser-mcp") or std.mem.eql(u8, cmd, "computer-mcp")) {
        const mode: mcp_bridge.Mode = if (std.mem.eql(u8, cmd, "browser-mcp"))
            .browser
        else if (std.mem.eql(u8, cmd, "computer-mcp"))
            .computer
        else
            .workspace;
        const tok = if (token_opt.len > 0) token_opt else if (std.c.getenv("KEPHAL_WORKSPACE_TOKEN")) |v| std.mem.span(v) else "";
        const tid = if (thread_opt.len > 0) thread_opt else if (std.c.getenv("KEPHAL_THREAD_ID")) |v| std.mem.span(v) else "";
        try mcp_bridge.serveStdio(a, mode, data_dir, tok, tid);
        return;
    }

    {
        var buf: [4096]u8 = undefined;
        var w = std.Io.File.stdout().writerStreaming(std.Io.Threaded.global_single_threaded.io(), &buf);
        const ctx: cli.Ctx = .{ .a = a, .self_exe = self_exe, .data_dir = data_dir, .token = token_opt, .thread_id = thread_opt, .command_id = command_id_opt, .args = rest, .out = &w.interface };
        const ran = try cli.dispatch(cmd, &ctx);
        try w.interface.flush();
        if (ran) return;
    }

    if (std.mem.eql(u8, cmd, "doctor")) {
        const sb = try sandbox.runSelfTestJsonAlloc(a, "/tmp");
        defer a.free(sb);
        const cs = try cua.statusJsonAlloc(a, true, "");
        defer a.free(cs);
        const up = try updater.statusJsonAlloc(a, .{ .version = version });
        defer a.free(up);
        const settings = actor.Daemon.loadSettingsStateJsonAlloc(a, data_dir) catch try a.dupe(u8, "{}");
        defer a.free(settings);
        const rts = try runtime_discover.probeAllJsonAlloc(a, data_dir, "{}", settings, "", 8_000);
        defer a.free(rts);
        const out = try std.fmt.allocPrint(a, "{{\"version\":\"{s}\",\"sandbox\":{s},\"computer\":{s},\"updater\":{s},\"runtimes\":{s}}}\n", .{ version, sb, cs, up, rts });
        defer a.free(out);
        writeOut(out);
        return;
    }

    var ebuf: [256]u8 = undefined;
    var ew = std.Io.File.stderr().writerStreaming(std.Io.Threaded.global_single_threaded.io(), &ebuf);
    // Go: `unknown mode %q. Use gui, daemon, ...`; the list here is the modes this binary has.
    ew.interface.print("unknown mode \"{s}\". Use gui, daemon, mcp, browser-mcp, computer-mcp, doctor, version", .{cmd}) catch {};
    for (cli.commands) |c| ew.interface.print(", {s}", .{c.command}) catch {};
    ew.interface.writeAll("\nRun \"kephal --help\" for usage.\n") catch {};
    ew.interface.flush() catch {};
    std.process.exit(1);
}

fn isCliCommand(cmd: []const u8) bool {
    for (cli.commands) |c| if (std.mem.eql(u8, c.command, cmd)) return true;
    return false;
}

fn writeUsage(w: *std.Io.Writer) !void {
    try w.writeAll(
        \\Usage: kephal [command] [flags]
        \\
        \\Without a command, kephal opens the desktop window (gui).
        \\
        \\Commands:
        \\  gui [--mode desktop|tui|terminal]  Open the desktop window.
        \\  daemon [--exit-with-parent]        Run the daemon in the foreground.
        \\  mcp, browser-mcp, computer-mcp     Serve MCP tools over stdio.
        \\  doctor                             Print a JSON health report.
        \\  version                            Print the version.
        \\  help                               Print this text.
        \\
    );
    try w.writeAll("  ");
    for (cli.commands, 0..) |c, n| try w.print("{s}{s}", .{ if (n == 0) "" else ", ", c.command });
    try w.writeAll(
        \\
        \\      CLI commands. They never open a window. A command that needs the
        \\      daemon starts a headless daemon when none runs.
        \\      Run "kephal <command> --help" for its subcommands and flags.
        \\
        \\Global flags:
        \\  --data-dir <dir>  Data directory (default: $KEPHAL_DATA_DIR, else ~/.kephal).
        \\
    );
}

test "end-to-end Core Actor + full Subsystems router covers all golden fixtures" {
    const a = std.testing.allocator;
    const d = try actor.Daemon.init(a, ":memory:", version, "release:100:200", "/tmp/kephal-zig");
    defer d.deinit();
    const subs = try router.Subsystems.init(a, version, ":memory:", "", &d.store);
    defer subs.deinit();
    subs.attach(d);
    // Keep unit tests fast and hermetic: pre-warm probe cache timestamp so
    // `tool.list_agents` exercises JSON parsing without spawning 5 live CLIs.
    d.last_full_probe_ms = std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();

    inline for (.{
        "ping",
        "providers.presets",
        "providers.oauth.status",
        "runtime.auth.status",
        "runtime.install.status",
        "sandbox.test",
        "extensions.get",
        "computer.status",
        "computer.list_tools",
        "updater.status",
        "browser.state",
        "relay.status",
        "cli.status",
        "dag.run.list",
        "files",
        "changes",
        "git.log",
        "git.branches",
        "github.pr.list",
        "github.issue.list",
        "usage.stats",
        "storage.stats",
        "tool.list_agents",
    }) |method| {
        const res = try d.dispatchRpc(method, "", "{}", false);
        defer res.deinit(a);
        try std.testing.expect(res.body.len >= 2);
    }
    // Exercise the actual dispatch path without depending on a gh login or network.
    for ([_][]const u8{ "github.issue.detail", "github.pr.detail" }) |method| {
        try std.testing.expectError(error.InvalidNumber, d.dispatchRpc(method, "", "{}", false));
        try std.testing.expectError(error.WorkspaceNotFound, d.dispatchRpc(method, "", "{\"Number\":17}", true));
    }
    for ([_][]const u8{ "extensions.plugin.invoke", "extensions.plugin.create_script", "extensions.plugin.badges", "extensions.plugin.logs" }) |method| {
        try std.testing.expectError(error.PluginsRemoved, d.dispatchRpc(method, "", "{}", false));
    }
}

test {
    _ = c_libs;
    _ = http;
    _ = @import("net/proxy.zig");
    _ = @import("test_tmp.zig");
    _ = @import("agenticfs/mod.zig");
    _ = @import("core/rpc/agenticfs_tests.zig");
    _ = store_archive;
    _ = store_db;
    _ = pty;
    _ = workspace;
    _ = actor;
    _ = mcp_bridge;
    _ = mcp_external;
    _ = cli;
    _ = @import("core/rpc/registry.zig");
    _ = @import("mcp/tools/registry.zig");
    _ = runtime.core;
    _ = runtime.codex;
    _ = runtime.claude;
    _ = runtime.pi;
    _ = runtime.acp;
    _ = runtime.opencode;
    _ = @import("runtime/opencode_test.zig");
    _ = @import("runtime/codex_history.zig");
    _ = @import("runtime/agy_history.zig");
    _ = @import("runtime/claude_history.zig");
    _ = @import("runtime/opencode_history.zig");
    _ = @import("runtime/pi_profile.zig");
    _ = @import("runtime/preview.zig");
    _ = @import("runtime/dim_live.zig");
    _ = runtime;
    _ = runtime_executor;
    _ = runtime_thread_lock;
    _ = runtime_discover;
    _ = runtime_version;
    _ = runtime_auth;
    _ = runtime_title;
    _ = providers;
    _ = subagent;
    _ = sandbox;
    _ = @import("sandbox/launch.zig");
    _ = @import("sandbox/agent.zig");
    _ = @import("sandbox/landlock.zig");
    _ = ext;
    _ = relay;
    _ = cua;
    _ = updater;
    _ = browser;
}

test "kephal --mode accepts desktop, tui and terminal only" {
    for (gui_modes) |m| try std.testing.expect(isGuiMode(m));
    try std.testing.expect(!isGuiMode("x"));
    try std.testing.expect(!isGuiMode(""));
    try std.testing.expect(!isGuiMode("cli"));
}

test "kephal --mode passes the mode to kephal-gui, and no --mode passes none" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const gui = try std.fs.path.join(a, &.{ dir, "fake-gui" });
    defer a.free(gui);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = gui,
        .data = "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$KEPHAL_DATA_DIR/argv\"\n",
        .flags = .{ .permissions = .executable_file },
    });

    try launchNativeGui(a, gui, "/opt/kephal/kephal", dir, "terminal");
    const with_mode = try tmp.dir.readFileAlloc(io, "argv", a, .limited(4096));
    defer a.free(with_mode);
    const want_mode = try std.fmt.allocPrint(a, "--data-dir\n{s}\n--daemon-exe\n/opt/kephal/kephal\n--mode\nterminal\n", .{dir});
    defer a.free(want_mode);
    try std.testing.expectEqualStrings(want_mode, with_mode);

    try launchNativeGui(a, gui, "/opt/kephal/kephal", dir, null);
    const without = try tmp.dir.readFileAlloc(io, "argv", a, .limited(4096));
    defer a.free(without);
    try std.testing.expectEqualStrings(want_mode[0 .. want_mode.len - "--mode\nterminal\n".len], without);
}
