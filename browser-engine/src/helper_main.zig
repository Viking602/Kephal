//! Minimal Pure-Zig CEF 158 Subprocess Helper (`Kephal Browser Engine Helper`).
//! macOS CEF requires dedicated Helper app bundles for Renderer / GPU / Plugin / Alerts.
const std = @import("std");
const cef_lib = @import("cef_lib.zig");

pub fn main(init: std.process.Init) void {
    const a = init.gpa;
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch &.{};
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const code = cef_lib.executeSubprocess(a, threaded.io(), args);
    std.process.exit(code);
}
