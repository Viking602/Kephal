const std = @import("std");
const Translator = @import("translate_c").Translator;

fn liveTests(
    b: *std.Build,
    module: *std.Build.Module,
    name: []const u8,
    lib_path: ?[]const u8,
    daemon_exe: ?[]const u8,
) *std.Build.Step.Run {
    const run = std.Build.Step.Run.create(b, name);
    const tests = b.addTest(.{ .root_module = module });
    @import("shared").linkProcessEnvironment(tests);
    run.addArtifactArg(tests);
    run.setCwd(b.path("."));
    run.stdio = .inherit;
    if (lib_path) |path| {
        const env_key = switch (module.resolved_target.?.result.os.tag) {
            .windows => "PATH",
            .macos => "DYLD_LIBRARY_PATH",
            else => "LD_LIBRARY_PATH",
        };
        run.setEnvironmentVariable(env_key, path);
    }
    if (daemon_exe) |exe| run.setEnvironmentVariable("KEPHAL_TEST_DAEMON_EXE", exe);
    return run;
}

/// `zig build test-<module>` runs one test module with no order dependency on
/// another suite. In `zig build test` the GPU suites run in a chain, so a failed
/// suite skips the later ones; make test-gui and CI run these steps one by one
/// instead, so each module reports its own result. All steps share one cache.
fn moduleTestStep(
    b: *std.Build,
    step_name: []const u8,
    module: *std.Build.Module,
    lib_path: ?[]const u8,
    daemon_exe: ?[]const u8,
) *std.Build.Step.Run {
    const run = liveTests(b, module, b.fmt("run {s}", .{step_name}), lib_path, daemon_exe);
    b.step(step_name, b.fmt("Run only the {s} suite", .{step_name})).dependOn(&run.step);
    return run;
}

pub fn build(b: *std.Build) void {
    // Zig 0.18 caches the SDK and library paths plus the test environment.
    // Reconfigure for the current host while reusing compiled artifacts.
    b.graph.poisonCache();

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const fast_build = b.option(
        bool,
        "fast-build",
        "Optimize GPU/rendering/rich/UI/workbench at ReleaseFast and view glue at ReleaseSmall (fast local builds without Debug -O0 slowdown)",
    ) orelse false;
    const hot_opt: std.builtin.OptimizeMode = if (fast_build) .ReleaseFast else optimize;
    const view_opt: std.builtin.OptimizeMode = if (fast_build) .ReleaseSmall else optimize;
    const os_tag = target.result.os.tag;
    const macos_sdk = resolveMacOsSdk(b, target);

    const translate_c = b.createNamespace().dependency("translate_c", .{});
    // Match the kit's dependency options. Both consumers use the same sources.
    const dep = b.dependency("zui", .{});
    // Share one ZUI module with the core package and the renderer. Only
    // the Linux renderer needs the Vulkan bindings added below.
    const zui = b.createModule(.{
        .root_source_file = dep.path("src/root.zig"),
        .target = target,
        .optimize = hot_opt,
    });

    // Import only the kit components used by Kephal. The full window and
    // renderer stack would pull in a second ZUI module and image decoders.
    const kit = b.dependency("zui_kit", .{ .target = target, .optimize = hot_opt });
    const unicode = kit.module("unicode");
    const kit_features = b.createModule(.{
        .root_source_file = kit.path("src/features.zig"),
        .target = target,
        .optimize = hot_opt,
        .imports = &.{
            .{ .name = "kit_options", .module = kit.module("zui_kit").import_table.get("kit_options").? },
        },
    });
    const kit_appearance = b.createModule(.{
        .root_source_file = kit.path("src/window/appearance.zig"),
        .target = target,
        .optimize = hot_opt,
        .link_libc = true,
        .imports = &.{
            .{ .name = "../features.zig", .module = kit_features },
        },
    });

    if (os_tag == .macos) kit_appearance.addImport("objc", kit.module("objc"));

    const ft_lib = b.option([]const u8, "freetype-import-lib", "Windows FreeType import library");
    const hb_lib = b.option([]const u8, "harfbuzz-import-lib", "Windows HarfBuzz import library");
    const daemon_exe_opt = b.option([]const u8, "daemon-exe", "Path to kephal daemon binary for live IPC/desktop tests");
    const ghostty_vt_dir = b.option([]const u8, "ghostty-vt-dir", "Directory containing libghostty-vt shared library");

    const static_ft = b.graph.environ_map.get("ZUI_FREETYPE") orelse b.graph.environ_map.get("RYN_FREETYPE");
    const ft_prefix = b.option([]const u8, "freetype-prefix", "FreeType installation prefix") orelse
        b.graph.environ_map.get("KEPHAL_FREETYPE_PREFIX") orelse
        static_ft orelse
        (if (b.graph.search_prefixes.items.len > 0)
            b.graph.search_prefixes.items[0]
        else if (ft_lib) |path|
            std.fs.path.dirname(std.fs.path.dirname(path) orelse "")
        else
            null);
    const hb_prefix = b.option([]const u8, "harfbuzz-prefix", "HarfBuzz installation prefix") orelse
        b.graph.environ_map.get("KEPHAL_HARFBUZZ_PREFIX") orelse
        (if (os_tag == .windows)
            b.graph.environ_map.get("ZUI_WINDOWS_HARFBUZZ")
        else if (os_tag == .macos)
            b.graph.environ_map.get("ZUI_MACOS_HARFBUZZ")
        else
            null) orelse
        b.graph.environ_map.get("ZUI_HARFBUZZ") orelse
        ft_prefix;

    const dynamic_ft = os_tag == .windows and static_ft == null and ft_prefix != null;

    // Runtime search paths for test execution.
    // IMPORTANT on macOS: never add /opt/homebrew/lib to DYLD_LIBRARY_PATH because
    // Homebrew libJPEG/libTIFF/libPNG conflict with Apple's system ImageIO framework.
    const repo_bin = b.root().joinString(b.allocator, "../bin") catch @panic("OOM");
    const lib_path: ?[]const u8 = switch (os_tag) {
        .windows => blk: {
            var path = b.fmt("{s};{s}", .{ repo_bin, b.graph.environ_map.get("PATH") orelse "" });
            if (ghostty_vt_dir) |dir| path = b.fmt("{s};{s}", .{ dir, path });
            for (b.graph.search_prefixes.items) |prefix| path = b.fmt("{s};{s}", .{ b.pathJoin(&.{ prefix, "bin" }), path });
            if (ft_prefix) |dir| path = b.fmt("{s};{s}", .{ b.pathJoin(&.{ dir, "bin" }), path });
            break :blk path;
        },
        .macos => blk: {
            var path = if (b.graph.environ_map.get("DYLD_LIBRARY_PATH")) |existing|
                b.fmt("{s}:{s}", .{ repo_bin, existing })
            else
                repo_bin;
            if (ghostty_vt_dir) |dir| path = b.fmt("{s}:{s}", .{ dir, path });
            break :blk path;
        },
        .linux => blk: {
            var path = if (b.graph.environ_map.get("LD_LIBRARY_PATH")) |existing|
                b.fmt("{s}:{s}", .{ repo_bin, existing })
            else
                repo_bin;
            if (ghostty_vt_dir) |dir| path = b.fmt("{s}:{s}", .{ dir, path });
            break :blk path;
        },
        else => null,
    };

    const verify = b.step("test", "Run fast core, rich, and app unit tests");
    const all = b.step("test-all", "Run all test suites including live smoke test");
    all.dependOn(verify);

    // ── GPU renderer module ─────────────────────────────────────────────────
    const gpu_mod = b.createModule(.{
        .root_source_file = b.path(switch (os_tag) {
            .macos => "src/gpu/ca_tiled_renderer.zig",
            .windows => "src/gpu/d3d11_renderer.zig",
            .linux => "src/gpu/vk_renderer.zig",
            else => @panic("Kephal GUI requires Linux, macOS or Windows"),
        }),
        .target = target,
        .optimize = hot_opt,
        .link_libc = true,
    });
    gpu_mod.addImport("zui", zui);
    if (os_tag == .macos) {
        addMacOsSdk(b, gpu_mod, macos_sdk);
        gpu_mod.linkSystemLibrary("objc", .{});
        gpu_mod.linkSystemLibrary("compression", .{});
        gpu_mod.linkFramework("CoreFoundation", .{});
        gpu_mod.linkFramework("CoreGraphics", .{});
        gpu_mod.linkFramework("Foundation", .{});
        gpu_mod.linkFramework("IOSurface", .{});
        gpu_mod.linkFramework("QuartzCore", .{});
        gpu_mod.linkFramework("Accelerate", .{});
    } else if (os_tag == .linux) {
        const vk = Translator.init(b, translate_c, .{
            .c_source_file = dep.path("src/gpu/vulkan.h"),
            .target = target,
            .optimize = hot_opt,
            .default_init = true,
        });
        if (b.graph.environ_map.get("ZUI_VULKAN_INCLUDE")) |dir| vk.addIncludePath(.{ .cwd_relative = dir });
        zui.link_libc = true;
        zui.addImport("vulkan", vk.mod);
        gpu_mod.addImport("vulkan", vk.mod);
        gpu_mod.linkSystemLibrary("freetype", .{});
    }
    const gpu_tests = moduleTestStep(b, "test-gpu", gpu_mod, lib_path, daemon_exe_opt);
    b.step("test-vk", "Compatibility alias for test-gpu").dependOn(&gpu_tests.step);

    // ── Core, Rich, App foundation modules ──────────────────────────────────
    const app_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = view_opt,
        .link_libc = true,
    });
    if (os_tag == .macos) addMacOsSdk(b, app_mod, macos_sdk);
    const scroll_options = b.addOptions();
    const scroll_steps = b.option(u32, "memory-scroll", "Replay N precise scroll events in a macOS live-memory fixture") orelse 0;
    if (scroll_steps != 0 and os_tag != .macos) @panic("The window replay uses the macOS uptime clock");
    scroll_options.addOption(u32, "steps", scroll_steps);
    app_mod.addOptions("scroll_options", scroll_options);

    const kit_args = .{ .target = target, .optimize = hot_opt };
    const core_pkg = b.dependency("kephal_core", kit_args);
    const modules = @import("kephal_core").withZui(b, core_pkg, zui, kit);
    const core_mod = modules.core;
    // The native appearance detector is also compiled as a standalone module.
    // Zig requires its shared features file to have one module identity.
    modules.kit.addImport("features.zig", kit_features);
    modules.kit.addImport("../features.zig", kit_features);
    const content = b.dependency("kephal_content", kit_args).module("kephal_content");
    const rich_mod = b.addModule("rich", .{
        .root_source_file = b.path("src/rich/mod.zig"),
        .target = target,
        .optimize = hot_opt,
        .link_libc = true,
    });
    rich_mod.addImport("kephal_content", content);
    rich_mod.addImport("unicode", unicode);
    rich_mod.addImport("unicode_tables", modules.unicode_tables);
    if (os_tag == .macos) {
        addMacOsSdk(b, rich_mod, macos_sdk);
        rich_mod.linkFramework("ImageIO", .{});
        rich_mod.linkFramework("CoreGraphics", .{});
        rich_mod.linkFramework("CoreFoundation", .{});
    }
    const app_ipc_mod = b.addModule("app", .{
        .root_source_file = b.path("src/app/mod.zig"),
        .target = target,
        .optimize = view_opt,
        .link_libc = true,
    });
    app_ipc_mod.addImport("unicode", unicode);
    app_mod.addImport("core", core_mod);
    app_mod.addImport("rich", rich_mod);
    app_mod.addImport("app", app_ipc_mod);

    // Preserve the CPU-only test entry points. The standalone core has no
    // Vulkan import, and test-rich also exercises the extracted content models.
    const headless_core = core_pkg.module("kephal_core");
    const headless_kit = headless_core.import_table.get("zui_kit").?;
    // Exercise the same static document adapter in tests and benchmarks
    // without linking the window, font libraries or graphics backend.
    const notes = b.createModule(.{
        .root_source_file = b.path("src/ui/static_markdown.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zui_kit", .module = headless_kit },
            .{ .name = "rich", .module = content },
        },
    });
    _ = moduleTestStep(b, "test-notes", notes, null, null);
    const core_tests = moduleTestStep(b, "test-core", headless_core, lib_path, daemon_exe_opt);
    const rich_tests = moduleTestStep(b, "test-rich", rich_mod, lib_path, daemon_exe_opt);
    const content_tests = moduleTestStep(b, "test-content", content, lib_path, daemon_exe_opt);
    const app_tests = moduleTestStep(b, "test-app", app_ipc_mod, lib_path, daemon_exe_opt);
    rich_tests.step.dependOn(&content_tests.step);
    for ([_]*std.Build.Step.Run{ core_tests, rich_tests, app_tests }) |suite|
        verify.dependOn(&suite.step);

    const shared = b.dependency("shared", .{ .target = target, .optimize = view_opt });
    app_ipc_mod.addImport("shared", shared.module("shared"));
    rich_mod.addImport("shared", shared.module("shared"));
    const tp = b.dependency("third_party", .{ .target = target, .optimize = .ReleaseFast });
    app_ipc_mod.linkLibrary(tp.artifact("kephal_zstd"));
    if (os_tag == .macos) app_ipc_mod.linkSystemLibrary("z", .{});

    // ── Platform abstraction layer (strict OS boundary) ─────────────────────
    const platform = b.addModule("platform", .{
        .root_source_file = b.path("src/platform/mod.zig"),
        .target = target,
        .optimize = view_opt,
        .link_libc = true,
    });
    platform.addImport("core", core_mod);
    platform.addImport("zui", zui);
    platform.addImport("kit_appearance", kit_appearance);
    // Kit's modal dialog only uses Window.surface(). Pass the owning Kephal
    // window directly, with no extra window or competing native message pump.
    modules.kit.addImport("window/appearance.zig", kit_appearance);
    modules.kit.addImport("appearance.zig", kit_appearance);
    modules.kit.addImport("window.zig", platform);
    modules.kit.addImport("loop", kit.module("loop"));
    if (os_tag == .macos) modules.kit.addImport("objc", kit.module("objc"));
    platform.addImport("zui_kit", modules.kit);
    if (os_tag == .linux) {
        modules.kit.addImport("dbus", kit.module("dbus"));
        modules.kit.addImport("environ", kit.module("environ"));
        platform.addImport("kit_dbus", kit.module("dbus"));
    }

    if (os_tag == .windows) {
        platform.addImport("shared", shared.module("shared"));
        const win = Translator.init(b, translate_c, .{
            .c_source_file = b.path("src/platform/win32.h"),
            .target = target,
            .optimize = view_opt,
            .default_init = true,
        });
        platform.addImport("win32", win.mod);
        for ([_][]const u8{
            "user32", "gdi32", "dwmapi", "imm32", "shell32", "ole32", "advapi32", "ws2_32",
        }) |lib_name| {
            platform.linkSystemLibrary(lib_name, .{ .use_pkg_config = .no });
        }
    } else if (os_tag == .macos) {
        addMacOsSdk(b, platform, macos_sdk);
        platform.addCSourceFile(.{
            .file = b.path("src/platform/macos.m"),
            .flags = if (scroll_steps != 0) &.{ "-fobjc-arc", "-DKEPHAL_MEMORY_SCROLL=1" } else &.{"-fobjc-arc"},
        });
        // Opt-in: this test opens a real AppKit window and needs a GUI session.
        const window_test = b.createModule(.{ .target = target, .optimize = view_opt, .link_libc = true });
        addMacOsSdk(b, window_test, macos_sdk);
        window_test.addCSourceFile(.{
            .file = b.path("src/platform/macos_window_test.m"),
            .flags = &.{"-fobjc-arc"},
        });
        for ([_][]const u8{
            "Cocoa",        "QuartzCore", "Foundation", "CoreGraphics", "CoreText", "CoreFoundation", "UserNotifications", "IOKit", "IOSurface",
            "AVFoundation", "AVKit",      "CoreMedia",
        }) |fw| {
            platform.linkFramework(fw, .{});
            window_test.linkFramework(fw, .{});
        }
        const window_exe = b.addExecutable(.{ .name = "macos-window-test", .root_module = window_test });
        const run_window = b.addRunArtifact(window_exe);
        run_window.stdio = .inherit;
        b.step("test-macos-window", "Exercise macOS display recovery and window zoom").dependOn(&run_window.step);
    }

    // ── UI toolkit module ───────────────────────────────────────────────────
    const ui = b.addModule("ui", .{
        .root_source_file = b.path("src/ui/mod.zig"),
        .target = target,
        .optimize = hot_opt,
        .link_libc = true,
    });
    if (os_tag == .macos) addMacOsSdk(b, ui, macos_sdk);
    ui.addImport("platform", platform);
    ui.addImport("gpu", gpu_mod);
    ui.addImport("zui", zui);
    ui.addImport("core", core_mod);
    ui.addImport("zui_kit", modules.kit);
    ui.addImport("rich", rich_mod);
    ui.addImport("unicode", unicode);

    // Without a prefix, Linux discovers the include paths via pkg-config.
    inline for (.{ "freetype", "harfbuzz" }, .{ "freetype2", "harfbuzz" }, .{ ft_prefix, hb_prefix }) |name, lib, prefix| {
        const header = Translator.init(b, translate_c, .{
            .c_source_file = b.path("src/ui/" ++ name ++ ".h"),
            .target = target,
            .optimize = hot_opt,
            .default_init = true,
            .link_system_libs = if (prefix == null and os_tag == .linux)
                &.{.{ .name = lib, .options = .{ .use_pkg_config = .force } }}
            else
                &.{},
        });
        if (prefix) |dir| {
            header.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ dir, "include", lib }) });
        } else if (os_tag == .windows) {
            // Only targets using the font headers need a Windows SDK prefix.
            header.run.step.dependOn(&b.addFail("Supply --search-prefix or KEPHAL_FREETYPE_PREFIX for " ++ name).step);
        }
        ui.addImport(name, header.mod);
        app_mod.addImport(name, header.mod);
    }

    if (os_tag == .windows) {
        const kit_win = Translator.init(b, translate_c, .{
            .c_source_file = kit.path("src/window/win.h"),
            .target = target,
            .optimize = hot_opt,
            .default_init = true,
        });
        const kit_com = b.createModule(.{
            .root_source_file = kit.path("src/platform/com.zig"),
            .target = target,
            .optimize = hot_opt,
            .link_libc = true,
            .imports = &.{.{ .name = "win", .module = kit_win.mod }},
        });
        modules.kit.addImport("com", kit_com);
        platform.addImport("kit_com", kit_com);
        platform.linkSystemLibrary("dwrite", .{ .use_pkg_config = .no });
        if (dynamic_ft) ui.addObjectFile(.{ .cwd_relative = ft_lib orelse b.pathJoin(&.{ ft_prefix.?, "lib", "libfreetype.dll.a" }) });
        if (hb_prefix) |dir| ui.addObjectFile(.{ .cwd_relative = hb_lib orelse b.pathJoin(&.{ dir, "lib", "libharfbuzz.a" }) });
    } else {
        ui.linkSystemLibrary("freetype", .{});
        ui.linkSystemLibrary("harfbuzz", .{});
    }

    app_mod.addImport("platform", platform);
    app_mod.addImport("zui", zui);
    app_mod.addImport("ui", ui);
    app_mod.addImport("unicode", unicode);

    // ── Views (strictly platform-agnostic — no win32/OS imports) ────────────
    // Optimize workbench at hot_opt so chat timeline, markdown flow, and scrolling stay 120 FPS even in fast-build.
    for ([_][]const u8{ "workbench", "settings", "workspace", "studio", "bot" }) |name| {
        const view = b.addModule(name, .{
            .root_source_file = b.path(b.fmt("src/views/{s}/mod.zig", .{name})),
            .target = target,
            .optimize = if (std.mem.eql(u8, name, "workbench")) hot_opt else view_opt,
        });
        inline for (.{ "ui", "core", "rich", "app", "unicode" }) |module_name| {
            view.addImport(module_name, app_mod.import_table.get(module_name).?);
        }
        app_mod.addImport(name, view);
        _ = moduleTestStep(b, b.fmt("test-{s}", .{name}), view, lib_path, daemon_exe_opt);
    }

    const bot = app_mod.import_table.get("bot").?;
    bot.addImport("settings", app_mod.import_table.get("settings").?);
    bot.addImport("workbench", app_mod.import_table.get("workbench").?);

    const view_test = b.step("view-test", "Run a single view test on the live GPU");
    if (b.option([]const u8, "view-test", "View test root relative to gui/")) |view_test_path| {
        if (std.mem.eql(u8, view_test_path, "src/ui/mod.zig") or std.mem.eql(u8, view_test_path, "ui/mod.zig")) {
            view_test.dependOn(&liveTests(b, ui, "run live view test", lib_path, daemon_exe_opt).step);
        } else if (std.mem.eql(u8, view_test_path, "src/platform/mod.zig") or std.mem.eql(u8, view_test_path, "platform/mod.zig")) {
            view_test.dependOn(&liveTests(b, platform, "run platform tests", lib_path, daemon_exe_opt).step);
        } else {
            const view = b.createModule(.{
                .root_source_file = b.path(view_test_path),
                .target = target,
                .optimize = view_opt,
                .link_libc = true,
            });
            var imports = app_mod.import_table.iterator();
            while (imports.next()) |entry| view.addImport(entry.key_ptr.*, entry.value_ptr.*);
            view.addImport("gpu", gpu_mod);
            view_test.dependOn(&liveTests(b, view, "run live view test", lib_path, daemon_exe_opt).step);
        }
    } else {
        view_test.dependOn(&b.addFail("Supply -Dview-test=src/views/<view>/<test>.zig").step);
    }

    // ── Native GUI executables (release + isolated dev) ─────────────────────
    if (os_tag == .macos) app_mod.addRPathSpecial("@executable_path");
    if (os_tag == .linux) app_mod.addRPathSpecial("$ORIGIN");
    const version = b.option([]const u8, "version", "Application version for the Windows version resource") orelse "0.2.0";
    if (os_tag == .windows) {
        if (b.lazyDependency("windows_resources", .{
            .target = target,
            .optimize = view_opt,
            .version = version,
            .description = "Kephal",
            .filename = "kephal-gui.exe",
        })) |resources| app_mod.addObjectFile(resources.namedLazyPath("resources"));
    }

    const exe = b.addExecutable(.{ .name = "kephal-gui", .root_module = app_mod });
    @import("shared").linkProcessEnvironment(exe);
    if (os_tag == .windows) exe.subsystem = .windows;
    const install = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install.step);
    const gui_step = b.step("gui", "Build the native desktop application");
    gui_step.dependOn(&install.step);

    const exe_dev = b.addExecutable(.{ .name = "kephal-gui-dev", .root_module = app_mod });
    @import("shared").linkProcessEnvironment(exe_dev);
    if (os_tag == .windows) exe_dev.subsystem = .windows;
    const install_dev = b.addInstallArtifact(exe_dev, .{});
    const gui_dev_step = b.step("gui-dev", "Build the isolated dev native desktop application");
    gui_dev_step.dependOn(&install_dev.step);

    if (dynamic_ft) {
        const dll = b.addInstallFileWithDir(
            .{ .cwd_relative = b.pathJoin(&.{ ft_prefix.?, "bin", "libfreetype.dll" }) },
            .bin,
            "libfreetype.dll",
        );
        install.step.dependOn(&dll.step);
        install_dev.step.dependOn(&dll.step);
    }

    _ = moduleTestStep(b, "test-ui", ui, lib_path, daemon_exe_opt);
    _ = moduleTestStep(b, "test-platform", platform, lib_path, daemon_exe_opt);

    const desktop_solo = moduleTestStep(b, "test-desktop", app_mod, lib_path, daemon_exe_opt);
    const private_home = b.root().joinString(b.allocator, ".zig-cache/desktop-test-home") catch @panic("OOM");
    for ([_][]const u8{
        "HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME",
    }) |key| {
        desktop_solo.setEnvironmentVariable(key, private_home);
    }

    const kit_bench = b.addExecutable(.{
        .name = "kephal-kit-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kit_bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "core", .module = headless_core },
                .{ .name = "notes", .module = notes },
                .{ .name = "content", .module = content },
                .{ .name = "zui_kit", .module = headless_kit },
            },
        }),
    });
    const run_kit_bench = b.addRunArtifact(kit_bench);
    run_kit_bench.stdio = .inherit;
    b.step("kit-bench", "Measure list, filter, Markdown and history costs without a window").dependOn(&run_kit_bench.step);

    // Automated CPU + live-GPU performance benchmark suite
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/perf_bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    if (os_tag == .macos) addMacOsSdk(b, bench_mod, macos_sdk);
    inline for (.{ "core", "rich", "app", "ui", "workbench", "workspace", "settings", "unicode" }) |m| {
        bench_mod.addImport(m, app_mod.import_table.get(m).?);
    }
    bench_mod.addImport("shared", shared.module("shared"));
    bench_mod.addImport("gpu", gpu_mod);
    const bench_exe = b.addExecutable(.{ .name = "kephal-perf-bench", .root_module = bench_mod });
    @import("shared").linkProcessEnvironment(bench_exe);
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.stdio = .inherit;
    if (lib_path) |path| {
        run_bench.setEnvironmentVariable(if (os_tag == .windows) "PATH" else "DYLD_LIBRARY_PATH", path);
    }
    b.step("perf-bench", "Run automated CPU and live-GPU performance benchmarks").dependOn(&run_bench.step);

    const snapshot_mod = b.createModule(.{
        .root_source_file = b.path("src/snapshot_bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    if (os_tag == .macos) addMacOsSdk(b, snapshot_mod, macos_sdk);
    snapshot_mod.addImport("app", app_mod.import_table.get("app").?);
    snapshot_mod.addImport("shared", shared.module("shared"));
    const snapshot_exe = b.addExecutable(.{ .name = "kephal-snapshot-bench", .root_module = snapshot_mod });
    @import("shared").linkProcessEnvironment(snapshot_exe);
    const snapshot_run = b.addRunArtifact(snapshot_exe);
    snapshot_run.stdio = .inherit;
    if (b.option([]const u8, "history-snapshot-dir", "Directory of synthetic frames from daemon bench-history")) |dir|
        snapshot_run.addArg(dir);
    b.step("bench-snapshot", "Replay synthetic v2 frames through local IPC, GUI decode and store merge").dependOn(&snapshot_run.step);

    const mem_mod = b.createModule(.{
        .root_source_file = b.path("src/memory_bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    if (os_tag == .macos) addMacOsSdk(b, mem_mod, macos_sdk);
    inline for (.{ "app", "ui", "rich", "workbench", "workspace" }) |m| {
        mem_mod.addImport(m, app_mod.import_table.get(m).?);
    }
    mem_mod.addImport("platform", platform);
    mem_mod.addImport("gpu", gpu_mod);
    const mem_exe = b.addExecutable(.{ .name = "kephal-memory-bench", .root_module = mem_mod });
    @import("shared").linkProcessEnvironment(mem_exe);
    const mem_bench = b.addRunArtifact(mem_exe);
    const mem_gpu = b.addRunArtifact(mem_exe);
    mem_gpu.addArg("gpu");
    const mem_soak = b.addRunArtifact(mem_exe);
    mem_soak.addArg("soak");
    const mem_stream = b.addRunArtifact(mem_exe);
    mem_stream.addArg("stream");
    const mem_preview = b.addRunArtifact(mem_exe);
    mem_preview.addArg("preview");
    for ([_]*std.Build.Step.Run{ mem_bench, mem_gpu, mem_soak, mem_stream, mem_preview }) |run| {
        run.stdio = .inherit;
        if (lib_path) |path| {
            run.setEnvironmentVariable(switch (os_tag) {
                .windows => "PATH",
                .macos => "DYLD_LIBRARY_PATH",
                else => "LD_LIBRARY_PATH",
            }, path);
        }
    }
    b.step("memory-bench", "Measure retained GUI allocations without a window or daemon").dependOn(&mem_bench.step);
    b.step("memory-gpu", "Measure 4K workbench scrolling in a separate offscreen renderer process").dependOn(&mem_gpu.step);
    b.step("memory-soak", "Stream 51200 tool updates through the offscreen GPU workbench").dependOn(&mem_soak.step);
    b.step("memory-preview", "Time expanded tool previews with header and full body updates").dependOn(&mem_preview.step);
    b.step("memory-stream", "Measure workbench process memory during 8192 updates of 128 KiB").dependOn(&mem_stream.step);

    // Live GPU smoke test step (available on Windows and macOS)
    const smoke_step = b.step("smoke-test", "Run live GPU desktop smoke test");
    if (os_tag == .windows or os_tag == .macos) {
        const smoke = b.addRunArtifact(exe_dev);
        smoke.addArg("--smoke-test");
        smoke.addArg("--no-daemon");
        smoke.stdio = .inherit;
        if (lib_path) |path| {
            smoke.setEnvironmentVariable(if (os_tag == .windows) "PATH" else "DYLD_LIBRARY_PATH", path);
        }
        smoke_step.dependOn(&smoke.step);
        all.dependOn(&smoke.step);
    } else {
        smoke_step.dependOn(&b.addFail("Live GPU smoke test requires Windows or macOS display session").step);
    }
}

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
