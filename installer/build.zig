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
    if (os_tag == .windows) {
        for ([_][]const u8{ "user32", "kernel32", "comctl32", "shell32", "ole32" }) |lib| {
            mod.linkSystemLibrary(lib, .{});
        }
    }

    const exe = b.addExecutable(.{
        .name = "kephal-installer",
        .root_module = mod,
    });
    if (os_tag == .windows and windows_gui) exe.subsystem = .windows;
    b.installArtifact(exe);

    const tests = b.addTest(.{ .root_module = mod });
    const run = b.addRunArtifact(tests);
    const step = b.step("test", "Run installer unit tests");
    step.dependOn(&run.step);
}
