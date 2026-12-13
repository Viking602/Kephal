//! End-to-end test of the hidden "kephal sandbox-landlock" helper (the Landlock
//! sandbox backend): the built kephal binary restricts itself and execs a shell.
//! The test skips when the kernel has no Landlock.
const std = @import("std");
const builtin = @import("builtin");

const a = std.testing.allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const Out = struct { code: u8, stdout: []u8, stderr: []u8 };

fn runHelper(exe: []const u8, args: []const []const u8) !Out {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.appendSlice(a, &.{ exe, "sandbox-landlock" });
    try argv.appendSlice(a, args);
    const r = try std.process.run(a, std.testing.io, .{ .argv = argv.items });
    return .{ .code = switch (r.term) {
        .exited => |c| c,
        else => 255,
    }, .stdout = r.stdout, .stderr = r.stderr };
}

test "sandbox-landlock: writes stay in --rw paths and --hide paths are unreadable" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const v = std.c.getenv("KEPHAL_E2E_EXE") orelse return error.SkipZigTest;
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(io(), std.mem.span(v), a);
    defer a.free(exe);

    // Usage errors exit 125 like Go.
    const bad = try runHelper(exe, &.{"--bogus"});
    defer a.free(bad.stdout);
    defer a.free(bad.stderr);
    try std.testing.expectEqual(@as(u8, 125), bad.code);
    try std.testing.expect(std.mem.indexOf(u8, bad.stderr, "unknown flag") != null);

    // The temp dir is in the working directory (the build output), not under
    // /tmp, which the helper always keeps writable.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io(), "ok");
    try tmp.dir.createDirPath(io(), "secret");
    try tmp.dir.writeFile(io(), .{ .sub_path = "secret/s.txt", .data = "token" });
    const root = try tmp.dir.realPathFileAlloc(io(), ".", a);
    defer a.free(root);
    const ok = try std.fs.path.join(a, &.{ root, "ok" });
    defer a.free(ok);
    const secret = try std.fs.path.join(a, &.{ root, "secret" });
    defer a.free(secret);

    const script =
        \\echo in > ok/in.txt && echo wrote-ok
        \\echo out > escape.txt 2>/dev/null && echo wrote-escape
        \\cat secret/s.txt 2>/dev/null && echo read-secret
        \\cat /etc/hostname >/dev/null 2>&1 || cat /etc/passwd >/dev/null && echo read-system
        \\exit 0
    ;
    const r = try runHelper(exe, &.{ "--rw", ok, "--hide", secret, "--chdir", root, "--", "/bin/sh", "-c", script });
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    if (r.code == 126 and std.mem.indexOf(u8, r.stderr, "not supported") != null) return error.SkipZigTest;
    if (r.code != 0) {
        std.debug.print("helper exit {d}\nstdout: {s}\nstderr: {s}\n", .{ r.code, r.stdout, r.stderr });
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(std.mem.indexOf(u8, r.stdout, "wrote-ok") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.stdout, "read-system") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.stdout, "wrote-escape") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.stdout, "read-secret") == null);
    try tmp.dir.access(io(), "ok/in.txt", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io(), "escape.txt", .{}));

    // A missing command exits 127.
    const miss = try runHelper(exe, &.{ "--", "kephal-no-such-command-xyz" });
    defer a.free(miss.stdout);
    defer a.free(miss.stderr);
    try std.testing.expectEqual(@as(u8, 127), miss.code);
}
