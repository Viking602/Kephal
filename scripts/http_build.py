"""Build the HTTP test executables against the exact production shared package."""
import os
from pathlib import Path
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[1]


def build(folder, source, *, optimize="ReleaseFast", native=False, curl_lib=None):
    shared = ROOT / "shared"
    shutil.copytree(shared, folder / "shared", dirs_exist_ok=True,
                    ignore=shutil.ignore_patterns(".zig-cache", "zig-out", "zig-pkg"))
    (folder / "build.zig.zon").write_text('''
.{
    .name = .kephal_http_test,
    .version = "0.0.1",
    .fingerprint = 0x7efde90958e8a79d,
    .dependencies = .{ .shared = .{ .path = "shared" } },
    .paths = .{""},
}
''', encoding="utf-8")
    (folder / "build.zig").write_text('''
const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const shared = b.dependency("shared", .{ .target = target, .optimize = optimize });
    const root = b.createModule(.{
        .root_source_file = b.path(b.option([]const u8, "source", "Driver source").?),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    root.addImport("shared", shared.module("shared"));
    if (b.option(bool, "native", "Link the previous platform client") orelse false) {
        if (target.result.os.tag == .windows) {
            inline for (.{ "winhttp", "crypt32", "ws2_32" }) |lib| root.linkSystemLibrary(lib, .{});
        } else root.linkSystemLibrary("curl", .{});
    }
    if (b.option([]const u8, "curl", "Path to libcurl import library")) |path|
        root.addObjectFile(.{ .cwd_relative = path });
    b.installArtifact(b.addExecutable(.{ .name = "driver", .root_module = root }));
}
''', encoding="utf-8")
    args = ["zig", "build", f"-Dsource={source}", f"-Doptimize={optimize}"]
    if native:
        args.append("-Dnative=true")
    if curl_lib:
        args.append(f"-Dcurl={Path(curl_lib).resolve()}")
    # Reuse the package store from 'cd shared && zig build test' offline.
    store = shared / "zig-pkg"
    if all(any(store.glob(f"{name}-*")) for name in ("h2", "hpack")):
        args += ["--system", str(store)]
    subprocess.run(args, cwd=folder, check=True)
    return folder / "zig-out/bin" / ("driver.exe" if os.name == "nt" else "driver")
