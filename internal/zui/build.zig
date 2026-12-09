const std = @import("std");

fn liveTests(b: *std.Build, module: *std.Build.Module, name: []const u8, dll_path: ?[]const u8) *std.Build.Step.Run {
    const run = std.Build.Step.Run.create(b, name);
    run.addArtifactArg(b.addTest(.{ .root_module = module }));
    run.setCwd(b.path("."));
    run.stdio = .inherit;
    if (dll_path) |path| run.setEnvironmentVariable("PATH", path);
    return run;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const dep = b.dependency("zui", .{ .target = target, .optimize = optimize });
    const mod = b.createModule(.{
        .root_source_file = b.path("canvas.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const zui = dep.module("zui");
    const unicode = b.createModule(.{
        .root_source_file = b.path("third_party/zui_kit/unicode/unicode.zig"),
        .target = target,
        .optimize = optimize,
    });
    const kit_selection = b.createModule(.{
        .root_source_file = b.path("third_party/zui_kit/interact/selection.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "unicode", .module = unicode },
            .{ .name = "../units.zig", .module = zui },
        },
    });
    const kit_popover = b.createModule(.{
        .root_source_file = b.path("third_party/zui_kit/overlays/popover.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "../units.zig", .module = zui },
        },
    });
    const kit_appearance = b.createModule(.{
        .root_source_file = b.path("third_party/zui_kit/window/appearance.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const kit_format = b.createModule(.{
        .root_source_file = b.path("third_party/zui_kit/values/format.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("zui", zui);
    mod.addImport("vulkan", zui.import_table.get("vulkan").?);
    const ft_lib = b.option([]const u8, "freetype-import-lib", "Windows FreeType import library");
    const static_ft = b.graph.environ_map.get("ZUI_FREETYPE") orelse b.graph.environ_map.get("RYN_FREETYPE");
    const ft_prefix = b.option([]const u8, "freetype-prefix", "FreeType installation prefix") orelse b.graph.environ_map.get("KEPHAL_FREETYPE_PREFIX") orelse static_ft orelse
        (if (b.graph.search_prefixes.items.len > 0) b.graph.search_prefixes.items[0] else if (ft_lib) |path| std.fs.path.dirname(std.fs.path.dirname(path) orelse "") else null);
    const hb_prefix = b.option([]const u8, "harfbuzz-prefix", "HarfBuzz installation prefix") orelse
        b.graph.environ_map.get("KEPHAL_HARFBUZZ_PREFIX") orelse
        (if (target.result.os.tag == .windows) b.graph.environ_map.get("ZUI_WINDOWS_HARFBUZZ") else if (target.result.os.tag == .macos) b.graph.environ_map.get("ZUI_MACOS_HARFBUZZ") else null) orelse
        b.graph.environ_map.get("ZUI_HARFBUZZ") orelse
        ft_prefix;
    const dynamic_ft = target.result.os.tag == .windows and static_ft == null;
    const import_lib = if (dynamic_ft) ft_lib orelse b.pathJoin(&.{ ft_prefix orelse @panic("supply a FreeType search prefix or KEPHAL_FREETYPE_PREFIX"), "lib", "libfreetype.dll.a" }) else "";
    if (dynamic_ft) mod.addObjectFile(.{ .cwd_relative = import_lib });
    if (target.result.os.tag == .macos) {
        mod.linkSystemLibrary("freetype", .{});
        mod.addCSourceFile(.{ .file = b.path("layer.m"), .flags = &.{"-fobjc-arc"} });
        mod.linkFramework("QuartzCore", .{});
        mod.linkFramework("Foundation", .{});
    }

    const header = b.addTranslateC(.{ .root_source_file = b.path("canvas.h"), .target = target, .optimize = optimize, .link_libc = true });
    mod.addImport("kephal_abi", header.createModule());
    const dll_path: ?[]const u8 = if (target.result.os.tag == .windows) path: {
        const repo_bin = b.root.joinString(b.allocator, "../../bin") catch @panic("OOM");
        var path = b.fmt("{s};{s}", .{ repo_bin, b.graph.environ_map.get("PATH") orelse "" });
        for (b.graph.search_prefixes.items) |prefix| path = b.fmt("{s};{s}", .{ b.pathJoin(&.{ prefix, "bin" }), path });
        if (ft_prefix) |dir| path = b.fmt("{s};{s}", .{ b.pathJoin(&.{ dir, "bin" }), path });
        break :path path;
    } else null;
    const run = liveTests(b, mod, "run live Vulkan tests", dll_path);
    const verify = b.step("test", "Run ABI, native UI and live Vulkan tests");
    verify.dependOn(&run.step);
    const app = b.createModule(.{ .root_source_file = b.path("main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const ui = b.addModule("ui", .{ .root_source_file = b.path("ui/mod.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const vk = b.createModule(.{ .root_source_file = b.path("vk_renderer.zig"), .target = target, .optimize = optimize });
    const vulkan = zui.import_table.get("vulkan").?;
    vk.addImport("zui", zui);
    vk.addImport("vulkan", vulkan);
    ui.addImport("vk", vk);
    ui.addImport("zui", zui);
    ui.addImport("unicode", unicode);
    ui.addImport("kit_selection", kit_selection);
    ui.addImport("kit_popover", kit_popover);
    ui.addImport("kit_appearance", kit_appearance);
    ui.addImport("kit_format", kit_format);
    const all = b.step("test-all", "Run all suites including the live daemon and desktop smoke test");
    all.dependOn(verify);
    for ([_][]const u8{ "core", "rich", "app" }) |name| {
        const module = b.addModule(name, .{
            .root_source_file = b.path(b.pathJoin(&.{ name, "mod.zig" })),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        module.addImport("unicode", unicode);
        app.addImport(name, module);
        if (!std.mem.eql(u8, name, "app")) ui.addImport(name, module);
        const suite = liveTests(b, module, b.fmt("run {s} tests", .{name}), dll_path);
        verify.dependOn(&suite.step);
    }
    app.addImport("zui", zui);
    app.addImport("vulkan", vulkan);
    app.addImport("ui", ui);
    app.addImport("unicode", unicode);
    app.addImport("kit_selection", kit_selection);
    app.addImport("kit_popover", kit_popover);
    app.addImport("kit_appearance", kit_appearance);
    app.addImport("kit_format", kit_format);
    const ft = b.addTranslateC(.{ .root_source_file = b.path("ui/freetype.h"), .target = target, .optimize = optimize, .link_libc = true });
    if (ft_prefix) |dir| ft.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ dir, "include", "freetype2" }) });
    const freetype = ft.createModule();
    ui.addImport("freetype", freetype);
    app.addImport("freetype", freetype);
    const hb = b.addTranslateC(.{ .root_source_file = b.path("ui/harfbuzz.h"), .target = target, .optimize = optimize, .link_libc = true });
    if (hb_prefix) |dir| hb.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ dir, "include", "harfbuzz" }) });
    const harfbuzz = hb.createModule();
    ui.addImport("harfbuzz", harfbuzz);
    app.addImport("harfbuzz", harfbuzz);
    if (target.result.os.tag == .windows) {
        const win = b.addTranslateC(.{ .root_source_file = b.path("ui/win32.h"), .target = target, .optimize = optimize, .link_libc = true });
        const win32 = win.createModule();
        ui.addImport("win32", win32);
        app.addImport("win32", win32);
        const kit_win = b.addTranslateC(.{ .root_source_file = b.path("third_party/zui_kit/window/win.h"), .target = target, .optimize = optimize, .link_libc = true }).createModule();
        const kit_com = b.createModule(.{
            .root_source_file = b.path("third_party/zui_kit/platform/com.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "win", .module = kit_win }},
        });
        ui.addImport("kit_com", kit_com);
        app.addImport("kit_com", kit_com);
        for ([_][]const u8{ "user32", "gdi32", "dwmapi", "dwrite", "imm32", "shell32", "comdlg32", "ole32", "advapi32", "ws2_32" }) |name| ui.linkSystemLibrary(name, .{});
        if (dynamic_ft) ui.addObjectFile(.{ .cwd_relative = import_lib });
        if (hb_prefix) |dir| ui.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ dir, "lib", "libharfbuzz.a" }) });
    } else {
        ui.linkSystemLibrary("freetype", .{});
        ui.linkSystemLibrary("harfbuzz", .{});
    }

    var last_view_run = run;
    for ([_][]const u8{ "workbench", "settings", "workspace", "studio" }) |name| {
        const view = b.addModule(name, .{ .root_source_file = b.path(b.fmt("views/{s}/mod.zig", .{name})), .target = target, .optimize = optimize });
        inline for (.{ "ui", "core", "rich", "app", "unicode", "kit_selection", "kit_popover", "kit_format" }) |module_name| view.addImport(module_name, app.import_table.get(module_name).?);
        if (target.result.os.tag == .windows and std.mem.eql(u8, name, "workbench"))
            view.addImport("win32", app.import_table.get("win32").?);
        app.addImport(name, view);
        const suite = liveTests(b, view, b.fmt("run {s} tests", .{name}), dll_path);
        suite.step.dependOn(&last_view_run.step);
        last_view_run = suite;
    }
    const view_test = b.step("view-test", "Run a view test on the live GPU");
    if (b.option([]const u8, "view-test", "View test root relative to build.zig")) |view_test_path| {
        if (std.mem.eql(u8, view_test_path, "ui/mod.zig")) {
            view_test.dependOn(&liveTests(b, ui, "run live view test", dll_path).step);
        } else {
            const view = b.createModule(.{ .root_source_file = b.path(view_test_path), .target = target, .optimize = optimize, .link_libc = true });
            // Use the same module instances and transitive native libraries as the GUI.
            var imports = app.import_table.iterator();
            while (imports.next()) |entry| view.addImport(entry.key_ptr.*, entry.value_ptr.*);
            view.addImport("vk", vk);
            view_test.dependOn(&liveTests(b, view, "run live view test", dll_path).step);
        }
    } else view_test.dependOn(&b.addFail("Supply -Dview-test=views/<view>/<test>.zig").step);
    const exe = b.addExecutable(.{ .name = "kephal-gui", .root_module = app });
    if (target.result.os.tag == .windows) exe.subsystem = .windows;
    const install = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install.step);
    const gui = b.step("gui", "Build the native desktop application");
    gui.dependOn(&install.step);
    const exe_dev = b.addExecutable(.{ .name = "kephal-gui-dev", .root_module = app });
    if (target.result.os.tag == .windows) exe_dev.subsystem = .windows;
    const install_dev = b.addInstallArtifact(exe_dev, .{});
    const gui_dev = b.step("gui-dev", "Build the isolated dev native desktop application");
    gui_dev.dependOn(&install_dev.step);
    if (dynamic_ft) {
        const dll = b.addInstallFileWithDir(.{ .cwd_relative = b.pathJoin(&.{ ft_prefix.?, "bin", "libfreetype.dll" }) }, .bin, "libfreetype.dll");
        install.step.dependOn(&dll.step);
        install_dev.step.dependOn(&dll.step);
    }
    const ui_run = liveTests(b, ui, "run live UI tests", dll_path);
    ui_run.step.dependOn(&last_view_run.step);
    const desktop_run = liveTests(b, app, "run native desktop tests", dll_path);
    // Desktop restart tests spawn the daemon with a private home as well as a private data directory.
    const private_home = b.root.joinString(b.allocator, ".zig-cache/desktop-test-home") catch @panic("OOM");
    for ([_][]const u8{ "HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME" }) |key| desktop_run.setEnvironmentVariable(key, private_home);
    desktop_run.step.dependOn(&ui_run.step);
    verify.dependOn(&desktop_run.step);
    if (target.result.os.tag == .windows) {
        const smoke = b.addRunArtifact(exe_dev);
        smoke.addArg("--smoke-test");
        smoke.stdio = .inherit;
        smoke.setEnvironmentVariable("PATH", dll_path.?);
        smoke.step.dependOn(&desktop_run.step);
        verify.dependOn(&smoke.step);
    }
}
