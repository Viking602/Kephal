const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const os_tag = target.result.os.tag;

    const shared_dep = b.dependency("shared", .{ .target = target, .optimize = optimize });
    const shared_mod = shared_dep.module("shared");

    const assets_dep = b.dependency("assets", .{ .target = target, .optimize = optimize });
    const assets_mod = assets_dep.module("assets");

    // Compile static third-party C libraries (sqlite3 ~250k LOC, zstd, qrcodegen)
    // once in ReleaseFast so they are shared across Debug/test/Release builds
    // without triggering 20-30s C recompiles when switching optimize modes.
    const tp_dep = b.dependency("third_party", .{ .target = target, .optimize = .ReleaseFast });
    const sqlite_lib = tp_dep.artifact("kephal_sqlite3");
    const zstd_lib = tp_dep.artifact("kephal_zstd");
    const qr_lib = tp_dep.artifact("kephal_qrcodegen");

    const daemon_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    daemon_mod.addImport("shared", shared_mod);
    daemon_mod.addImport("assets", assets_mod);
    const version = b.option([]const u8, "version", "Application version stamped into the binary") orelse "0.2.0-zig";
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);
    daemon_mod.addOptions("build_options", build_options);
    daemon_mod.linkLibrary(sqlite_lib);
    daemon_mod.linkLibrary(zstd_lib);
    daemon_mod.linkLibrary(qr_lib);

    if (os_tag == .windows) {
        for ([_][]const u8{ "advapi32", "ws2_32", "winhttp", "shell32", "ole32" }) |lib| {
            daemon_mod.linkSystemLibrary(lib, .{});
        }
    } else if (os_tag == .macos or os_tag == .linux) {
        daemon_mod.linkSystemLibrary("curl", .{});
    }

    const is_dev = b.option(bool, "dev", "Build isolated dev-channel daemon binary (kephal-dev)") orelse false;
    const windows_gui = b.option(bool, "windows-gui", "Use Windows GUI subsystem (no console window)") orelse false;

    const exe = b.addExecutable(.{
        .name = if (is_dev) "kephal-dev" else "kephal",
        .root_module = daemon_mod,
    });
    if (os_tag == .windows and windows_gui) exe.subsystem = .windows;
    b.installArtifact(exe);

    const tests = b.addTest(.{ .root_module = daemon_mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run daemon unit & integration tests");
    test_step.dependOn(&run_tests.step);
}
