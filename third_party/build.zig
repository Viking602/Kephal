const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // 1. SQLite 3 amalgamation (static library, C-ABI, zero external runtime deps)
    const sqlite_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    sqlite_mod.addIncludePath(b.path("sqlite3"));
    sqlite_mod.addCSourceFile(.{
        .file = b.path("sqlite3/sqlite3.c"),
        .flags = &.{
            "-DSQLITE_THREADSAFE=1",
            "-DSQLITE_ENABLE_FTS5=1",
            "-DSQLITE_ENABLE_JSON1=1",
            "-DSQLITE_ENABLE_RTREE=1",
            "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1",
            "-DSQLITE_DQS=0",
            "-DSQLITE_OMIT_DEPRECATED=1",
            "-DSQLITE_USE_URI=1",
            "-fno-sanitize=undefined",
        },
    });
    const sqlite_lib = b.addLibrary(.{
        .name = "kephal_sqlite3",
        .linkage = .static,
        .root_module = sqlite_mod,
    });
    sqlite_lib.installHeader(b.path("sqlite3/sqlite3.h"), "sqlite3.h");
    b.installArtifact(sqlite_lib);

    // 2. Zstd single-file library (static library for seekable .karc archives)
    const zstd_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    zstd_mod.addIncludePath(b.path("zstd"));
    zstd_mod.addCSourceFile(.{
        .file = b.path("zstd/zstd.c"),
        .flags = &.{
            "-DZSTD_DISABLE_ASM=1",
            "-fno-sanitize=undefined",
        },
    });
    const zstd_lib = b.addLibrary(.{
        .name = "kephal_zstd",
        .linkage = .static,
        .root_module = zstd_mod,
    });
    zstd_lib.installHeader(b.path("zstd/zstd.h"), "zstd.h");
    b.installArtifact(zstd_lib);

    // 3. Nayuki QR Code Generator (static library for Relay pairing QR SVG/PNG)
    const qr_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    qr_mod.addIncludePath(b.path("qrcodegen"));
    qr_mod.addCSourceFile(.{
        .file = b.path("qrcodegen/qrcodegen.c"),
        .flags = &.{"-fno-sanitize=undefined"},
    });
    const qr_lib = b.addLibrary(.{
        .name = "kephal_qrcodegen",
        .linkage = .static,
        .root_module = qr_mod,
    });
    qr_lib.installHeader(b.path("qrcodegen/qrcodegen.h"), "qrcodegen.h");
    b.installArtifact(qr_lib);
}
