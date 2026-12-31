const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const kit = b.dependency("zui_kit", .{ .target = target, .optimize = optimize });
    const content = b.addModule("kephal_content", .{
        .root_source_file = b.path("src/mod.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "unicode", .module = kit.module("unicode") }},
    });
    const tests = b.addTest(.{ .root_module = content });
    b.step("test", "Test Markdown, HTML, syntax and diff parsing").dependOn(&b.addRunArtifact(tests).step);
}
