const std = @import("std");
const rc = @import("rc");

/// Compile the icon and version block once per executable, including any
/// installer dialogs and manifest in the same COFF resource object.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "Application version") orelse "0.2.0";
    const description = b.option([]const u8, "description", "File description") orelse "Kephal";
    const file_name = b.option([]const u8, "filename", "Original filename") orelse "kephal.exe";
    const setup = b.option(std.Build.LazyPath, "setup", "Installer resource file");
    if (target.result.os.tag != .windows) return;

    var num = [4]u16{ 0, 0, 0, 0 };
    var parts = std.mem.splitScalar(u8, version, '.');
    for (&num) |*n| {
        const part = parts.next() orelse break;
        const end = std.mem.indexOfNone(u8, part, "0123456789") orelse part.len;
        n.* = std.fmt.parseInt(u16, part[0..end], 10) catch 0;
        if (end < part.len) break;
    }
    const common = b.path("kephal.rc");
    // The resource compiler and translate-c pin different versions of Aro.
    const compiler = rc.Compiler.init(b, b.createNamespace().dependency("rc", .{}), .{
        .target = target,
        .optimize = optimize,
        .rc_files = if (setup) |file| &.{ common, file } else &.{common},
        .rc_options = .{
            .include_paths = if (setup) |file| &.{ b.path("."), file.dirname() } else &.{b.path(".")},
            .defines = &.{
                b.fmt("KEPHAL_VERSION_NUM={d},{d},{d},{d}", .{ num[0], num[1], num[2], num[3] }),
                b.fmt("KEPHAL_FILE_VERSION_STR=\"{d}.{d}.{d}.{d}\"", .{ num[0], num[1], num[2], num[3] }),
                b.fmt("KEPHAL_VERSION_STR=\"{s}\"", .{version}),
                b.fmt("KEPHAL_FILE_DESCRIPTION=\"{s}\"", .{description}),
                b.fmt("KEPHAL_ORIGINAL_FILENAME=\"{s}\"", .{file_name}),
            },
        },
    });
    b.addNamedLazyPath("resources", compiler.getObjectFile());
}
