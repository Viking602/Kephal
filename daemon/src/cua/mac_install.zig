//! Verify a private, same-volume bundle before a single atomic swap. A failed
//! download, cancellation or verification never takes the live driver offline.
const std = @import("std");
const builtin = @import("builtin");
const discover = @import("../runtime/discover.zig");
const version = @import("../runtime/version.zig");
const runStreaming = @import("../runtime/install.zig").runStreaming;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Dir = std.Io.Dir;
const exe_suffix = "/Contents/MacOS/cua-driver";
const requirement = "identifier \"com.trycua.driver\" and anchor apple generic and certificate leaf[subject.OU] = \"YCK386LBJ7\"";
extern "c" fn renamex_np([*:0]const u8, [*:0]const u8, c_uint) c_int;
const rename_swap = 0x2;
const rename_excl = 0x4;

pub fn sameDriver(a: Allocator, path: Str, expected: Str) !bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    const resolved = try Dir.cwd().realPathFileAlloc(io, path, a);
    defer a.free(resolved);
    const target = Dir.cwd().realPathFileAlloc(io, expected, a) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer a.free(target);
    return std.mem.eql(u8, resolved, target);
}

fn command(a: Allocator, env: *const discover.Env, argv: []const Str) !Str {
    const io = @import("../workspace/workspace.zig").sharedProcIo();
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
    const result = try std.process.run(a, io, .{
        .argv = argv,
        .environ_map = &env.map,
        .stdout_limit = .limited(512 << 10),
        .stderr_limit = .limited(32 << 10),
        .timeout = timeout.toDeadline(io),
    });
    if (!result.term.eql(.success)) return error.DriverCheckFailed;
    return std.mem.trim(u8, result.stdout, " \t\n\r");
}

fn verify(a: Allocator, env: *const discover.Env, app: Str, expected: Str) !void {
    // Check the release identity before executing anything downloaded.
    _ = command(a, env, &.{ "/usr/bin/codesign", "--verify", "--deep", "--strict", "-R=" ++ requirement, app }) catch return error.InvalidDriverSignature;
    const exe = try std.mem.concat(a, u8, &.{ app, exe_suffix });
    const reported = try command(a, env, &.{ exe, "--version" });
    if (expected.len == 0 or !std.mem.eql(u8, version.extractSemver(reported), expected)) return error.VersionMismatch;
    if ((try command(a, env, &.{ exe, "list-tools" })).len == 0) return error.DriverToolsUnavailable;
}

fn bundleInode(io: std.Io, path: Str) !?u64 {
    const stat = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind != .directory) return error.CustomDriver;
    return stat.inode;
}

fn activate(a: Allocator, env: *const discover.Env, staged: [:0]const u8, dest: [:0]const u8, existing: bool, link: Str, expected: Str) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const exe = try std.mem.concat(a, u8, &.{ dest, exe_suffix });
    try Dir.cwd().createDirPath(io, std.fs.path.dirname(link) orelse return error.InvalidDriverPath);
    if (renamex_np(staged, dest, if (existing) rename_swap else rename_excl) != 0) return error.DriverSwapFailed;
    // Keep the old directory until the installed binary and visible PATH
    // entry are both usable. Never overwrite an unrelated user's executable.
    const result: anyerror!void = check: {
        verify(a, env, dest, expected) catch |err| break :check err;
        Dir.symLinkAbsolute(io, exe, link, .{}) catch |err| switch (err) {
            error.PathAlreadyExists => {
                const correct = sameDriver(a, link, exe) catch false;
                if (!correct) break :check error.CustomDriver;
            },
            else => break :check err,
        };
    };
    result catch |err| {
        if (renamex_np(dest, staged, if (existing) rename_swap else rename_excl) != 0) return error.RollbackFailed;
        return err;
    };
}

/// The allocator is scoped to one install worker.
pub fn install(a: Allocator, env: *const discover.Env, sink: anytype, cancel: *const std.atomic.Value(bool), dest: [:0]const u8, link: Str) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    if (!std.fs.path.isAbsolute(link)) return error.InvalidDriverPath;
    const old = try bundleInode(io, dest);
    if (old != null) {
        _ = command(a, env, &.{ "/usr/bin/codesign", "--verify", "--strict", "-R=" ++ requirement, dest }) catch return error.CustomDriver;
    }
    var entropy: [12]u8 = undefined;
    try io.randomSecure(&entropy);
    const work = try std.fmt.allocPrint(a, "{s}/.kephal-cua-{x}", .{ std.fs.path.dirname(dest).?, &entropy });
    try Dir.createDirAbsolute(io, work, .fromMode(0o700));
    var keep = false;
    defer if (!keep) Dir.cwd().deleteTree(io, work) catch sink.log("Could not remove the staging directory.");
    const staged = try std.fmt.allocPrintSentinel(a, "{s}/CuaDriver.app", .{work}, 0);
    try runStreaming(std.heap.page_allocator, &.{ "/bin/bash", "-c", @embedFile("macos_prepare.sh"), "kephal-cua", work }, &env.map, cancel, sink, 30 * 60 * 1000);
    const target = try Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ work, "version" }), a, .limited(128));
    if (env.get("CUA_DRIVER_RS_VERSION")) |pinned| {
        if (!std.mem.eql(u8, std.mem.trimStart(u8, pinned, "v"), target)) return error.VersionMismatch;
    }
    try verify(a, env, staged, target);
    if (try bundleInode(io, dest) != old) return error.DriverChangedDuringInstall;
    try sink.beginActivation();
    activate(a, env, staged, dest, old != null, link, target) catch |err| {
        if (err == error.RollbackFailed) {
            keep = true;
            sink.log(staged);
        } else if (old != null) sink.log("Previous cua-driver retained.");
        return err;
    };
    sink.log("Verified the installed version and driver tools. Existing sessions were left running.");
}

test "verification failure rolls back the actual bundle swap and leaves the CLI alone" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = discover.Env.initEmpty(a);
    defer env.deinit();
    try tmp.dir.createDir(t.io, "old.app", .default_dir);
    try tmp.dir.createDir(t.io, "bad.app", .default_dir);
    const old = try tmp.dir.realPathFileAlloc(t.io, "old.app", a);
    const bad = try tmp.dir.realPathFileAlloc(t.io, "bad.app", a);
    const link = try std.fs.path.join(a, &.{ std.fs.path.dirname(old).?, "cua-driver" });
    const previous = (try bundleInode(t.io, old)).?;
    const incoming = (try bundleInode(t.io, bad)).?;
    try t.expectError(error.InvalidDriverSignature, activate(a, &env, bad, old, true, link, "0.73.7"));
    try t.expectEqual(previous, (try bundleInode(t.io, old)).?);
    try t.expectEqual(incoming, (try bundleInode(t.io, bad)).?);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "cua-driver", .{ .follow_symlinks = false }));
}
