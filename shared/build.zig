const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // The GUI, daemon and browser engine all resolve this package for their target.
    if (target.result.os.tag == .macos and target.result.cpu.arch != .aarch64)
        std.process.fatal("Kephal for macOS requires ARM64 (Apple Silicon)", .{});
    const optimize = b.standardOptimizeOption(.{});

    const shared_mod = b.addModule("shared", .{
        .root_source_file = b.path("src/mod.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const network = b.addModule("network", .{
        .root_source_file = b.path("src/network.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    shared_mod.addImport("network", network);
    if (target.result.os.tag == .windows) network.linkSystemLibrary("ws2_32", .{ .use_pkg_config = .no });
    if (target.result.os.tag == .macos) shared_mod.linkSystemLibrary("z", .{ .use_pkg_config = .no });

    inline for (.{ "h2", "h3" }) |name| {
        const dep = b.dependency(name, .{ .target = target, .optimize = optimize });
        network.addImport(name, dep.module(name));
        if (comptime std.mem.eql(u8, name, "h3")) {
            const protocol_tests = b.addRunArtifact(b.addTest(.{ .root_module = dep.module(name) }));
            b.step("test-h3", "Test the vendored HTTP/3 and QUIC library").dependOn(&protocol_tests.step);
        }
    }

    const tests = b.addTest(.{ .root_module = shared_mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run shared protocol, framing, transport, and SHM unit tests");
    test_step.dependOn(&run_tests.step);
    const net_tests = b.addRunArtifact(b.addTest(.{ .root_module = network }));
    test_step.dependOn(&net_tests.step);
}
