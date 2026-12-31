const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const shared = b.dependency("shared", .{ .target = target, .optimize = optimize }).module("network");
    const mod = b.addModule("tailnet", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("shared", shared);
    const lab = b.addOptions();
    lab.addOption([]const u8, "origin", b.option([]const u8, "lab-origin", "Loopback testcontrol URL for opt-in interoperability tests") orelse "");
    lab.addOption(u16, "derp", b.option(u16, "lab-derp", "Loopback DERP test listener") orelse 0);
    lab.addOption(u16, "stun", b.option(u16, "lab-stun", "Loopback STUN test listener") orelse 0);
    lab.addOption(bool, "system", b.option(bool, "check-system", "Read-only test against local tailscaled") orelse false);
    lab.addOption([]const u8, "auth", b.option([]const u8, "lab-auth", "Interactive loopback testcontrol origin") orelse "");
    lab.addOption(u16, "auth_derp", b.option(u16, "lab-auth-derp", "Interactive test DERP listener") orelse 0);
    lab.addOption(u16, "tls_control", b.option(u16, "lab-tls-control", "Local TLS testcontrol port") orelse 0);
    lab.addOption(u16, "tls_derp", b.option(u16, "lab-tls-derp", "Local TLS DERP port") orelse 0);
    lab.addOption([]const u8, "tls_ca", b.option([]const u8, "lab-tls-ca", "Absolute test CA PEM path for the local TLS fixtures") orelse "");
    mod.addOptions("lab", lab);
    const tests = b.addTest(.{ .root_module = mod, .filters = if (b.option([]const u8, "test-filter", "Filter by name")) |name| &.{name} else &.{} });
    @import("shared").linkProcessEnvironment(tests);
    b.step("check", "Compile the tailnet test binary for the selected target").dependOn(&tests.step);
    const run = b.addRunArtifact(tests);
    b.step("test", "Run isolated tailnet tests").dependOn(&run.step);
}
