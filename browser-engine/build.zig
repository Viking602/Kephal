const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const os_tag = target.result.os.tag;

    const shared_dep = b.dependency("shared", .{ .target = target, .optimize = optimize });
    const shared_mod = shared_dep.module("shared");

    const engine_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    engine_mod.addImport("shared", shared_mod);
    const version = b.option([]const u8, "version", "Application version for the Windows version resource") orelse "0.2.0";
    addWindowsResource(b, engine_mod, version, "Kephal Browser Engine", "kephal-browser-engine.exe");
    if (os_tag == .windows) {
        for ([_][]const u8{ "kernel32", "user32", "winmm", "ws2_32", "advapi32" }) |lib| {
            engine_mod.linkSystemLibrary(lib, .{ .use_pkg_config = .no });
        }
    }

    const exe = b.addExecutable(.{
        .name = "kephal-browser-engine",
        .root_module = engine_mod,
    });
    if (os_tag == .windows) exe.subsystem = .windows;
    b.installArtifact(exe);

    const helper_mod = b.createModule(.{
        .root_source_file = b.path("src/helper_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    helper_mod.addImport("shared", shared_mod);
    addWindowsResource(b, helper_mod, version, "Kephal Browser Engine Helper", "kephal-browser-engine-helper.exe");
    if (os_tag == .windows) {
        for ([_][]const u8{ "kernel32", "user32" }) |lib| {
            helper_mod.linkSystemLibrary(lib, .{ .use_pkg_config = .no });
        }
    }

    const helper_exe = b.addExecutable(.{
        .name = "kephal-browser-engine-helper",
        .root_module = helper_mod,
    });
    if (os_tag == .windows) helper_exe.subsystem = .windows;
    b.installArtifact(helper_exe);

    const tests = b.addTest(.{ .root_module = engine_mod });
    const run = b.addRunArtifact(tests);
    const step = b.step("test", "Run pure-Zig CEF 158 browser-engine unit tests");
    step.dependOn(&run.step);
}

/// Adds packaging/windows/kephal.rc (version info and icon). Non-Windows targets ignore it.
fn addWindowsResource(b: *std.Build, mod: *std.Build.Module, version: []const u8, description: []const u8, file_name: []const u8) void {
    var num = [4]u16{ 0, 0, 0, 0 };
    var parts = std.mem.splitScalar(u8, version, '.');
    for (&num) |*n| {
        const part = parts.next() orelse break;
        const end = std.mem.indexOfNone(u8, part, "0123456789") orelse part.len;
        n.* = std.fmt.parseInt(u16, part[0..end], 10) catch 0;
        if (end < part.len) break;
    }
    mod.addWin32ResourceFile(.{
        .file = b.path("../packaging/windows/kephal.rc"),
        .include_paths = &.{b.path("../packaging/windows")},
        .flags = &.{
            b.fmt("/dKEPHAL_VERSION_NUM={d},{d},{d},{d}", .{ num[0], num[1], num[2], num[3] }),
            b.fmt("/dKEPHAL_FILE_VERSION_STR=\"{d}.{d}.{d}.{d}\"", .{ num[0], num[1], num[2], num[3] }),
            b.fmt("/dKEPHAL_VERSION_STR=\"{s}\"", .{version}),
            b.fmt("/dKEPHAL_FILE_DESCRIPTION=\"{s}\"", .{description}),
            b.fmt("/dKEPHAL_ORIGINAL_FILENAME=\"{s}\"", .{file_name}),
        },
    });
}
