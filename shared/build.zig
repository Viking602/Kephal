const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const shared_mod = b.addModule("shared", .{
        .root_source_file = b.path("src/mod.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const tests = b.addTest(.{ .root_module = shared_mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run shared protocol, framing, transport, and SHM unit tests");
    test_step.dependOn(&run_tests.step);
}
