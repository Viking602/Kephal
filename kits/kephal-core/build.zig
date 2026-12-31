const std = @import("std");

/// A desktop consumer can supply its own ZUI module with platform bindings.
/// Every module in the same executable must share the same ZUI types.
pub fn addModule(
    b: *std.Build,
    name: []const u8,
    package: anytype, // *std.Build locally, *std.Build.Dependency in a host
    zui: *std.Build.Module,
    kit: *std.Build.Dependency,
) *std.Build.Module {
    const target = zui.resolved_target;
    const optimize = zui.optimize;
    const unicode = kit.module("unicode");
    // Kit currently exports these helpers through the entire widget stack.
    // Both use only Rect from units. Share the host type without the renderer.
    const kit_selection = b.createModule(.{
        .root_source_file = kit.path("src/interact/selection.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "unicode", .module = unicode },
            .{ .name = "../units.zig", .module = zui },
        },
    });
    const kit_popover = b.createModule(.{
        .root_source_file = kit.path("src/overlays/popover.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "../units.zig", .module = zui },
        },
    });
    return b.addModule(name, .{
        .root_source_file = package.path("src/mod.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zui", .module = zui },
            .{ .name = "kit_selection", .module = kit_selection },
            .{ .name = "kit_popover", .module = kit_popover },
            .{ .name = "unicode", .module = unicode },
        },
    });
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
    const core = addModule(b, "kephal_core", b, zui, kit);
    const tests = b.addTest(.{ .root_module = core });
    b.step("test", "Test layout, motion, editing and virtual lists").dependOn(&b.addRunArtifact(tests).step);
}
