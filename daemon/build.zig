const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const os_tag = target.result.os.tag;

    const shared_dep = b.dependency("shared", .{ .target = target, .optimize = optimize });
    const shared_mod = shared_dep.module("shared");
    const tailnet_mod = b.dependency("tailnet", .{ .target = target, .optimize = optimize }).module("tailnet");

    const assets_dep = b.dependency("assets", .{ .target = target, .optimize = optimize });
    const assets_mod = assets_dep.module("assets");

    // Compile static third-party C libraries (sqlite3 ~250k LOC, zstd, qrcodegen)
    // once in ReleaseFast so they are shared across Debug/test/Release builds
    // without triggering 20-30s C recompiles when switching optimize modes.
    const tp_dep = b.dependency("third_party", .{ .target = target, .optimize = .ReleaseFast });
    const sqlite_lib = tp_dep.artifact("kephal_sqlite3");
    const zstd_lib = tp_dep.artifact("kephal_zstd");
    const qr_lib = tp_dep.artifact("kephal_qrcodegen");

    const version = b.option([]const u8, "version", "Application version stamped into the binary") orelse "0.2.0";
    const macos_sdk = resolveMacOsSdk(b, target);
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);
    const deps: ModuleDeps = .{
        .target = target,
        .optimize = optimize,
        .shared = shared_mod,
        .tailnet = tailnet_mod,
        .assets = assets_mod,
        .build_options = build_options,
        .libs = &.{ sqlite_lib, zstd_lib, qr_lib },
        .macos_sdk = macos_sdk,
    };
    const daemon_mod = daemonModule(b, deps, "src/main.zig");

    const is_dev = b.option(bool, "dev", "Build isolated dev-channel daemon binary (kephal-dev)") orelse false;
    const windows_gui = b.option(bool, "windows-gui", "Use Windows GUI subsystem (no console window)") orelse (os_tag == .windows);
    addWindowsResource(b, daemon_mod, version, if (is_dev) "Kephal Dev" else "Kephal", if (is_dev) "kephal-dev.exe" else "kephal.exe");

    const exe = b.addExecutable(.{
        .name = if (is_dev) "kephal-dev" else "kephal",
        .root_module = daemon_mod,
    });
    if (os_tag == .windows and windows_gui) exe.subsystem = .windows;
    b.installArtifact(exe);

    // The tests get their own module: the CLI end-to-end tests in src/cli/ read the path of the built
    // binary from test_options, and that path depends on the exe, which is built from daemon_mod.
    const test_mod = daemonModule(b, deps, "src/main.zig");
    const test_options = b.addOptions();
    test_options.addOptionPath("kephal_exe", exe.getEmittedBin());
    const mock_codex_probe = b.addExecutable(.{
        .name = "mock-codex-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/runtime/mock_codex_probe.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_options.addOptionPath("mock_codex_probe", mock_codex_probe.getEmittedBin());
    test_options.addOption([]const u8, "tailnet_lab", b.option([]const u8, "tailnet-lab", "Loopback testcontrol origin for tailnet integration tests") orelse "");
    test_options.addOption(u16, "tailnet_derp", b.option(u16, "tailnet-derp", "Loopback DERP test listener") orelse 0);
    test_mod.addOptions("test_options", test_options);
    test_mod.addAnonymousImport("agenticfs_golden", .{ .root_source_file = b.path("../protocol/rpc-fixtures/agenticfs.json") });
    const test_filter = b.option([]const u8, "test-filter", "Run daemon tests whose name contains the given text");
    const tests = b.addTest(.{ .root_module = test_mod, .filters = if (test_filter) |filter| &.{filter} else &.{} });
    const check = b.step("check", "Compile daemon and CLI tests for the selected target");
    check.dependOn(&tests.step);
    const live_tests = b.option(bool, "live-tests", "Print each daemon test as the native runner starts it") orelse false;
    const run_tests = testRun(b, tests, live_tests);
    // No desktop notification for the human gates of test runs.
    run_tests.setEnvironmentVariable("KEPHAL_DAG_NOTIFY", "0");
    if (b.option([]const u8, "test-browser-engine", "Run the local browser MCP test with this CEF engine executable")) |engine|
        run_tests.setEnvironmentVariable("KEPHAL_TEST_BROWSER_ENGINE", engine);
    const test_step = b.step("test", "Run daemon unit & integration tests");
    test_step.dependOn(&run_tests.step);
    b.step("test-unit", "Run daemon tests without the separate CLI binary suite").dependOn(&run_tests.step);

    const fs_tests = b.addTest(.{
        .root_module = daemonModule(b, deps, "src/agenticfs_test.zig"),
        .filters = if (test_filter) |filter| &.{filter} else &.{"agenticFS"},
    });
    b.step("test-agenticfs", "Run isolated agenticFS storage and recovery tests").dependOn(&testRun(b, fs_tests, live_tests).step);

    // Runs only on demand. Test-local storage keeps benchmarks independent
    // from user databases, active daemons and their archive caches.
    const bench = b.addTest(.{
        .root_module = daemonModule(b, deps, "src/history_bench.zig"),
        .filters = &.{"benchmark selected history"},
    });
    const run_bench = testRun(b, bench, true);
    const jsonl = b.option([]const u8, "history-jsonl", "Read an existing Kephal Entry JSONL file instead of generating benchmark data");
    run_bench.setEnvironmentVariable("KEPHAL_BENCH_JSONL", jsonl orelse "");
    const export_dir = b.option([]const u8, "history-snapshot-dir", "Write synthetic v2 benchmark frames to a new directory");
    run_bench.setEnvironmentVariable("KEPHAL_BENCH_SNAPSHOT_DIR", export_dir orelse "");
    b.step("bench-history", "Measure 300 MiB JSONL and seekable history reads").dependOn(&run_bench.step);

    // End-to-end CLI tests: the built kephal binary against a real daemon.
    // The test runs in the directory of the binary and finds it by name.
    const e2e_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/flow_e2e_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    e2e_mod.addImport("shared", shared_mod);
    const e2e_tests = b.addTest(.{ .root_module = e2e_mod });
    check.dependOn(&e2e_tests.step);
    const run_e2e = testRun(b, e2e_tests, live_tests);
    run_e2e.setCwd(exe.getEmittedBinDirectory());
    run_e2e.setEnvironmentVariable("KEPHAL_E2E_EXE", if (os_tag == .windows) "kephal.exe" else exe.name);
    run_e2e.setEnvironmentVariable("KEPHAL_DAG_NOTIFY", "0");
    test_step.dependOn(&run_e2e.step);
}

fn testRun(b: *std.Build, tests: *std.Build.Step.Compile, live: bool) *std.Build.Step.Run {
    if (!live) return b.addRunArtifact(tests);
    const run = std.Build.Step.Run.create(b, "run daemon tests");
    run.addArtifactArg(tests);
    run.stdio = .inherit;
    return run;
}

const ModuleDeps = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    shared: *std.Build.Module,
    tailnet: *std.Build.Module,
    assets: *std.Build.Module,
    build_options: *std.Build.Step.Options,
    libs: []const *std.Build.Step.Compile,
    macos_sdk: ?[]const u8,
};

fn resolveMacOsSdk(b: *std.Build, target: std.Build.ResolvedTarget) ?[]const u8 {
    const opt = b.option([]const u8, "macos-sdk", "Path to macOS SDK (used when cross-compiling for macOS)");
    if (target.result.os.tag != .macos) return null;
    if (opt) |sdk| {
        if (sdk.len > 0) return sdk;
    }
    if (b.graph.environ_map.get("KEPHAL_MACOS_SDK")) |sdk| {
        if (sdk.len > 0) return sdk;
    }
    if (!target.query.isNative()) {
        if (b.graph.environ_map.get("SDKROOT")) |sdk| {
            if (sdk.len > 0) return sdk;
        }
        if (b.graph.host.result.os.tag == .macos) {
            if (std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result)) |sdk| {
                if (sdk.len > 0) return sdk;
            }
        }
    }
    return null;
}

fn addMacOsSdk(b: *std.Build, mod: *std.Build.Module, macos_sdk: ?[]const u8) void {
    const sdk = macos_sdk orelse return;
    mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr", "include" }) });
    mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr", "lib" }) });
    mod.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System", "Library", "Frameworks" }) });
}

/// Daemon and opt-in benchmarks share imports and libraries.
fn daemonModule(b: *std.Build, deps: ModuleDeps, root: []const u8) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path(root),
        .target = deps.target,
        .optimize = deps.optimize,
        .link_libc = true,
    });
    mod.addImport("shared", deps.shared);
    mod.addImport("tailnet", deps.tailnet);
    mod.addImport("assets", deps.assets);
    mod.addOptions("build_options", deps.build_options);
    for (deps.libs) |lib| mod.linkLibrary(lib);
    const os_tag = deps.target.result.os.tag;
    if (os_tag == .windows) {
        for ([_][]const u8{ "advapi32", "ws2_32", "shell32", "ole32" }) |lib| {
            mod.linkSystemLibrary(lib, .{ .use_pkg_config = .no });
        }
    } else if (os_tag == .macos) {
        addMacOsSdk(b, mod, deps.macos_sdk);
        mod.linkFramework("ApplicationServices", .{});
        mod.linkSystemLibrary("z", .{ .use_pkg_config = .no });
    }
    return mod;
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
