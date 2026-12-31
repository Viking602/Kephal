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
    if (os_tag == .windows) {
        if (b.lazyDependency("windows_resources", .{
            .target = target,
            .optimize = optimize,
            .version = version,
            .description = "Kephal Browser Engine",
            .filename = "kephal-browser-engine.exe",
        })) |resources| engine_mod.addObjectFile(resources.namedLazyPath("resources"));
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
    if (os_tag == .windows) {
        if (b.lazyDependency("windows_resources", .{
            .target = target,
            .optimize = optimize,
            .version = version,
            .description = "Kephal Browser Engine Helper",
            .filename = "kephal-browser-engine-helper.exe",
        })) |resources| helper_mod.addObjectFile(resources.namedLazyPath("resources"));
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
