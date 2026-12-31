const std = @import("std");

const Modules = struct {
    core: *std.Build.Module,
    kit: *std.Build.Module,
    unicode_tables: *std.Build.Module,
};

/// Share the renderer's ZUI instance so rectangles, charts and selections
/// have a single type identity. Standalone consumers use module("kephal_core").
pub fn withZui(
    b: *std.Build,
    package: *std.Build.Dependency,
    zui: *std.Build.Module,
    kit: *std.Build.Dependency,
) Modules {
    return modules(b, package.path("src/mod.zig"), zui, kit);
}

fn modules(
    b: *std.Build,
    root: std.Build.LazyPath,
    zui: *std.Build.Module,
    kit: *std.Build.Dependency,
) Modules {
    const unicode = kit.module("unicode");
    // Share the exact Cased ranges used by unicode.writeLowercase. The public
    // Unicode module exposes the conversion but not this classification.
    inline for (.{ "tables.zig", "class.zig" }) |name| {
        if (!unicode.import_table.contains(name)) unicode.addAnonymousImport(name, .{
            .root_source_file = kit.path("src/unicode/" ++ name),
        });
    }
    const tables = unicode.import_table.get("tables.zig").?;
    tables.addImport("unicode.zig", unicode);
    tables.addImport("class.zig", unicode.import_table.get("class.zig").?);
    // Use the kit's public Zig declarations without its native window,
    // second graphics backend, font libraries or image decoders.
    const toolkit = b.createModule(.{
        .root_source_file = kit.path("src/root.zig"),
        .target = zui.resolved_target,
        .optimize = zui.optimize,
        .imports = &.{
            .{ .name = "zui", .module = zui },
            .{ .name = "unicode", .module = unicode },
            .{ .name = "values", .module = kit.module("values") },
            .{ .name = "kit_options", .module = kit.module("zui_kit").import_table.get("kit_options").? },
        },
    });
    const core = b.addModule("kephal_core", .{
        .root_source_file = root,
        .target = zui.resolved_target,
        .optimize = zui.optimize,
        .imports = &.{
            .{ .name = "zui", .module = zui },
            .{ .name = "zui_kit", .module = toolkit },
            .{ .name = "unicode_tables", .module = tables },
            .{ .name = "unicode", .module = unicode },
        },
    });
    return .{ .core = core, .kit = toolkit, .unicode_tables = tables };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const kit = b.dependency("zui_kit", .{ .target = target, .optimize = optimize });
    // Geometry and sampling need no Vulkan headers, fonts or window server.
    const zui = b.createModule(.{
        .root_source_file = b.dependency("zui", .{}).path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const core = modules(b, b.path("src/mod.zig"), zui, kit).core;
    const tests = b.addTest(.{ .root_module = core });
    b.step("test", "Test layout, motion, editing and virtual lists").dependOn(&b.addRunArtifact(tests).step);
}
