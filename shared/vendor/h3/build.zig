//! Source and local changes are recorded in shared/src/http/THIRD_PARTY.md.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const assertions = b.option(bool, "assertions", "Enable protocol assertions") orelse true;
    const cpu = target.result.cpu;
    const dynamic = cpu.arch == .x86_64 and (target.result.os.tag == .windows or target.result.os.tag == .linux or target.result.os.tag == .macos) and (!cpu.has(.x86, .aes) or !cpu.has(.x86, .avx) or !cpu.has(.x86, .pclmul));
    const options = b.addOptions();
    options.addOption(bool, "dispatch_gcm", dynamic);
    options.addOption(bool, "assertions", assertions);
    options.addOption([]const u8, "package", "h3");
    const hpack = b.dependency("hpack", .{
        .target = target,
        .optimize = optimize,
        .assertions = assertions,
    });
    const module = b.addModule("h3", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "build_options", .module = options.createModule() },
            .{ .name = "hpack", .module = hpack.module("hpack") },
        },
    });
    if (dynamic) addKernels(b, module, target);
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = module }));
    b.step("test", "Run the HTTP/3 and QUIC unit tests").dependOn(&tests.step);
}

// Keep portable executables usable without AVX. Build only these small
// objects with added CPU features and select them on the running host.
// Native and non-x86-64 targets continue to inline the Zig implementation.
fn addKernels(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    const Feature = std.Target.x86.Feature;
    const basic = [_]Feature{ .aes, .avx, .pclmul };
    const vector = basic ++ [_]Feature{ .avx2, .vaes, .vpclmulqdq };
    const wide = vector ++ [_]Feature{ .avx512f, .avx512bw };
    inline for (.{ "aesni", "vaes", "wide" }, .{ basic, vector, wide }) |suffix, features| {
        var query = target.query;
        query.cpu_model = .baseline;
        query.cpu_features_add = std.Target.x86.featureSet(&features);
        query.cpu_features_sub = .empty;
        const symbol = "kephal_aes_" ++ suffix;
        const opts = b.addOptions();
        opts.addOption([]const u8, "symbol", symbol);
        opts.addOption(bool, "dispatch_gcm", false);
        const m = b.createModule(.{
            .root_source_file = b.path("src/quic/crypto/accelerated.zig"),
            .target = b.resolveTargetQuery(query),
            .optimize = .fast,
            .pic = true,
        });
        m.addOptions("build_options", opts);
        module.addObject(b.addObject(.{ .name = symbol, .root_module = m, .use_llvm = true }));
    }
}
