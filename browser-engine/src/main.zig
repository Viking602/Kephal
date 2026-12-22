//! Pure-Zig Out-of-Process CEF 158 Browser Engine Sidecar (`kephal-browser-engine`).
//! Supports `--socket <path>`, `--profile <dir>`, `--print-cef-dir`, and direct CEF subprocess
//! re-exec (`--type=...`) on Linux/Windows.
const std = @import("std");
const builtin = @import("builtin");

pub const wire = @import("wire.zig");
pub const policy = @import("policy.zig");
pub const keys = @import("keys.zig");
pub const platform = @import("platform.zig");
pub const hub = @import("hub.zig");
pub const shm = @import("shm.zig");
pub const cef_types = @import("cef_types.zig");
pub const cef_lib = @import("cef_lib.zig");
pub const cef_backend = @import("cef_backend.zig");
pub const server = @import("server.zig");

fn writeStdout(s: []const u8) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.File.stdout().writeStreamingAll(io, s) catch {};
}

fn writeStderr(s: []const u8) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.File.stderr().writeStreamingAll(io, s) catch {};
}

pub fn main(init: std.process.Init) void {
    const a = init.gpa;
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch &.{};

    var threaded = std.Io.Threaded.init(a, .{ .stack_size = @import("shared").worker_thread.stack_size });
    defer threaded.deinit();
    const io = threaded.io();

    // CEF renderer/GPU/utility child processes respawn this binary with `--type=...`.
    if (cef_lib.maybeExecuteSubprocess(a, io, args)) |exit_code| {
        std.process.exit(exit_code);
    }

    var socket_opt: []const u8 = "";
    var profile_opt: []const u8 = "";
    var language_opt: []const u8 = "";
    var print_cef_dir = false;
    var proxy_sw: std.ArrayList([]const u8) = .empty;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if ((std.mem.eql(u8, arg, "--socket") or std.mem.eql(u8, arg, "-socket")) and i + 1 < args.len) {
            i += 1;
            socket_opt = args[i];
        } else if (std.mem.startsWith(u8, arg, "--socket=")) {
            socket_opt = arg["--socket=".len..];
        } else if ((std.mem.eql(u8, arg, "--profile") or std.mem.eql(u8, arg, "-profile")) and i + 1 < args.len) {
            i += 1;
            profile_opt = args[i];
        } else if (std.mem.startsWith(u8, arg, "--profile=")) {
            profile_opt = arg["--profile=".len..];
        } else if ((std.mem.eql(u8, arg, "--language") or std.mem.eql(u8, arg, "-language")) and i + 1 < args.len) {
            i += 1;
            language_opt = args[i];
        } else if (std.mem.startsWith(u8, arg, "--language=")) {
            language_opt = arg["--language=".len..];
        } else if (std.mem.eql(u8, arg, "--print-cef-dir") or std.mem.eql(u8, arg, "-print-cef-dir")) {
            print_cef_dir = true;
        } else if (std.mem.startsWith(u8, arg, "--proxy-switch=")) {
            proxy_sw.append(init.arena.allocator(), arg["--proxy-switch=".len..]) catch {};
        }
    }
    cef_lib.proxy_switches = proxy_sw.items;

    if (print_cef_dir) {
        const dir = cef_lib.resolveCefDirAlloc(a, io) catch ".";
        defer a.free(dir);
        writeStdout(dir);
        writeStdout("\n");
        return;
    }

    const owned_tmp: ?[]u8 = if (builtin.os.tag == .windows)
        (platform.getEnvVarAlloc(a, "TEMP") orelse platform.getEnvVarAlloc(a, "TMP"))
    else
        platform.getEnvVarAlloc(a, "TMPDIR");
    defer if (owned_tmp) |t| a.free(t);
    const tmp_dir: []const u8 = owned_tmp orelse (if (builtin.os.tag == .windows) "C:\\Temp" else "/tmp");
    const owned_sock = if (socket_opt.len > 0)
        a.dupe(u8, socket_opt) catch return
    else
        std.fs.path.join(a, &.{ tmp_dir, "kephal-browser-engine.sock" }) catch return;
    defer a.free(owned_sock);

    const owned_profile = if (profile_opt.len > 0)
        a.dupe(u8, profile_opt) catch return
    else if (platform.getEnvVarAlloc(a, "KEPHAL_BROWSER_PROFILE")) |env_p|
        env_p
    else
        std.fs.path.join(a, &.{ tmp_dir, "kephal-browser-profile" }) catch return;
    defer a.free(owned_profile);

    const owned_env_lang: ?[]u8 = if (language_opt.len > 0) null else platform.getEnvVarAlloc(a, "KEPHAL_BROWSER_LANGUAGE");
    defer if (owned_env_lang) |l| a.free(l);
    const language = if (language_opt.len > 0) language_opt else (owned_env_lang orelse "");

    server.run(a, io, args, .{
        .socket_path = owned_sock,
        .profile_dir = owned_profile,
        .language = language,
        .print_listening = true,
    }) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "kephal-browser-engine: {s}\n", .{@errorName(err)}) catch "kephal-browser-engine: fatal error\n";
        writeStderr(msg);
        std.process.exit(1);
    };
}

test {
    _ = wire;
    _ = policy;
    _ = keys;
    _ = platform;
    _ = shm;
    _ = cef_types;
    _ = server;
    _ = hub;
}
