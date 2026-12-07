const std = @import("std");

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
    mod.addImport("zui", zui);
    mod.addImport("vulkan", zui.import_table.get("vulkan").?);
    if (target.result.os.tag == .windows and b.graph.environ_map.get("RYN_FREETYPE") == null)
        mod.addObjectFile(.{ .cwd_relative = b.option([]const u8, "freetype-import-lib", "Path to the Windows FreeType import library") orelse @panic("supply -Dfreetype-import-lib or RYN_FREETYPE") });
    if (target.result.os.tag == .macos) {
        mod.linkSystemLibrary("freetype", .{});
        mod.addCSourceFile(.{ .file = b.path("layer.m"), .flags = &.{"-fobjc-arc"} });
        mod.linkFramework("QuartzCore", .{});
        mod.linkFramework("Foundation", .{});
    }
    const lib = b.addLibrary(.{ .name = "akivli_zui", .linkage = .dynamic, .root_module = mod });
    lib.installHeader(b.path("canvas.h"), "akivli_canvas.h");
    b.installArtifact(lib);
}
