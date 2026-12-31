const std = @import("std");

/// On x86_64 glibc, Zig 0.18's native linker can leave a copy relocation
/// for libc's environ pointing at null. PIE reads the live variable via the GOT.
pub fn linkProcessEnvironment(exe: *std.Build.Step.Compile) void {
    const target = exe.root_module.resolved_target.?.result;
    if (target.cpu.arch == .x86_64 and target.isGnuLibC()) exe.pie = true;
}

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

    // Portable packages keep the baseline ISA everywhere except these two
    // objects. No specialized code is entered before the process CPU check.
    const json_cpu = @import("src/timeline_json/cpu.zig");
    if (json_cpu.generic(target.result, optimize)) {
        inline for (.{ json_cpu.Level.avx2, json_cpu.Level.vbmi }) |level| {
            var query = target.query;
            query.cpu_model = .baseline;
            query.cpu_features_add = json_cpu.features(level);
            query.cpu_features_sub = .empty;
            const obj = b.addObject(.{
                .name = "kephal_json_" ++ @tagName(level),
                .use_llvm = true,
                .root_module = b.createModule(.{
                    .root_source_file = b.path("src/timeline_json/kernels.zig"),
                    .target = b.resolveTargetQuery(query),
                    .optimize = optimize,
                    .link_libc = true,
                }),
            });
            shared_mod.addObject(obj);
        }
    }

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
