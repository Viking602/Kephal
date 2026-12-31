const std = @import("std");
const Translator = @import("translate_c").Translator;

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
    if (os_tag == .windows) {
        if (b.lazyDependency("windows_resources", .{
            .target = target,
            .optimize = optimize,
            .version = version,
            .description = "Kephal Setup",
            .filename = "kephal-installer.exe",
            .setup = b.path("src/setup.rc"),
        })) |resources| mod.addObjectFile(resources.namedLazyPath("resources"));
        const win = Translator.init(b, b.createNamespace().dependency("translate_c", .{}), .{
            .c_source_file = b.path("src/win32.h"),
            .target = target,
            .optimize = optimize,
            .default_init = true,
        });
        mod.addImport("win32", win.mod);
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
