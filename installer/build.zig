const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const os_tag = target.result.os.tag;
    const windows_gui = b.option(bool, "windows-gui", "Build with Windows GUI subsystem (for Setup stub)") orelse false;

    const tp_dep = b.dependency("third_party", .{ .target = target, .optimize = optimize });
    const zstd_lib = tp_dep.artifact("kephal_zstd");

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.linkLibrary(zstd_lib);
    const version = b.option([]const u8, "version", "Application version for the Windows version resource") orelse "0.2.0";
    const options = b.addOptions();
    options.addOption([]const u8, "version", version);
    options.addOption(bool, "dev", b.option(bool, "dev", "Install Kephal Dev separately") orelse false);
    mod.addOptions("options", options);
    addWindowsResource(b, mod, version, "Kephal Setup", "kephal-installer.exe");
    if (os_tag == .windows) {
        const win = b.addTranslateC(.{ .root_source_file = b.path("src/win32.h"), .target = target, .optimize = optimize, .link_libc = true });
        mod.addImport("win32", win.createModule());
        mod.addWin32ResourceFile(.{ .file = b.path("src/setup.rc"), .include_paths = &.{b.path("src")} });
        for ([_][]const u8{ "user32", "kernel32", "comctl32", "shell32", "ole32", "advapi32", "uuid" }) |lib| {
            mod.linkSystemLibrary(lib, .{ .use_pkg_config = .no });
        }
    }

    const exe = b.addExecutable(.{
        .name = "kephal-installer",
        .root_module = mod,
    });
    if (os_tag == .windows and windows_gui) exe.subsystem = .windows;
    b.installArtifact(exe);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("check", "Compile installer tests for the selected target").dependOn(&tests.step);
    const run = b.addRunArtifact(tests);
    // Windows integration tests observe live file locks and optional release artifacts.
    if (os_tag == .windows) run.has_side_effects = true;
    const step = b.step("test", "Run installer unit tests");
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
