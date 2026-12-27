//! Official CLI distributions. Keep complete packages (including helpers and
//! plugins) side by side and publish one verified slot with an atomic rename.
const std = @import("std");
const builtin = @import("builtin");
const http = @import("../net/http.zig");
const version = @import("version.zig");
const discover = @import("discover.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Dir = std.Io.Dir;
const Cancel = *const std.atomic.Value(bool);
pub const Runtime = enum { codex, claude, agy, pi, dim, opencode };
const windows = builtin.os.tag == .windows;
const suffix = if (windows) ".exe" else "";
const os = switch (builtin.os.tag) {
    .macos => "darwin",
    .linux => "linux",
    .windows => "windows",
    else => "unsupported",
};
const arch = switch (builtin.cpu.arch) {
    .aarch64 => "arm64",
    .x86_64 => "x64",
    else => "unsupported",
};
const platform = os ++ "-" ++ arch;
const musl = if (builtin.os.tag == .linux and builtin.abi.isMusl()) "-musl" else "";
const archive = if (windows) ".zip" else ".tar.gz";

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn binary(rt: Runtime) Str {
    return switch (rt) {
        .codex => "bin/codex" ++ suffix,
        .claude => "claude" ++ suffix,
        .agy => "agy" ++ suffix,
        .pi => if (windows) "pi.exe" else "pi/pi",
        .dim => "dimcode-" ++ platform ++ "/bin/dimcode" ++ suffix,
        .opencode => "opencode" ++ suffix,
    };
}

fn currentSlot(marker: Str) !?u8 {
    var buf: [2]u8 = undefined;
    const slot = Dir.cwd().readFile(io(), marker, &buf) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (slot.len != 1 or (slot[0] != 'a' and slot[0] != 'b')) return error.InvalidCliSlot;
    return slot[0];
}

pub fn activePathAlloc(a: Allocator, data_dir: Str, id: Str) !?[]u8 {
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return null;
    const rt = std.meta.stringToEnum(Runtime, id) orelse return null;
    const marker = try std.fs.path.join(a, &.{ data_dir, "runtime-cli", id, "current" });
    defer a.free(marker);
    const slot = try currentSlot(marker) orelse return null;
    const path = try std.fs.path.join(a, &.{ std.fs.path.dirname(marker).?, &.{slot}, binary(rt) });
    defer a.free(path);
    return Dir.cwd().realPathFileAlloc(io(), path, a) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

const Release = struct {
    tag_name: Str,
    draft: bool = false,
    assets: []const struct { name: Str, browser_download_url: Str, digest: ?Str = null },
};
const Asset = struct { ver: Str, url: Str, checksum: Str };
const json_opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

// Only counters and stage names cross threads. Network callbacks never
// wait on the actor or the GUI.
pub const Progress = struct {
    pub const StageName = enum(u8) { preparing, release, downloading, checksum, extracting, verifying, stopping, installing, activating };
    stage: std.atomic.Value(StageName) = .init(.preparing),
    downloaded: std.atomic.Value(u64) = .init(0),
    total: std.atomic.Value(u64) = .init(0),
    http_error: std.atomic.Value(u16) = .init(0),

    pub fn enter(self: *Progress, stage: StageName) void {
        self.stage.store(stage, .release);
    }
};

fn manifest(a: Allocator, url: Str, cancel: Cancel, progress: *Progress) !Str {
    if (cancel.load(.acquire)) return error.Canceled;
    const res = try http.fetch(a, .{
        .url = url,
        .headers = &.{.{ .name = "User-Agent", .value = "Kephal" }},
        .max_body_bytes = 2 << 20,
        .cancel = cancel,
    });
    if (res.status != 200) {
        progress.http_error.store(res.status, .release);
        return error.ReleaseUnavailable;
    }
    return std.mem.trim(u8, res.body, " \t\r\n");
}

fn packageName(a: Allocator, rt: Runtime, ver: Str) !Str {
    const triple = (if (builtin.cpu.arch == .aarch64) "aarch64" else "x86_64") ++ switch (builtin.os.tag) {
        .macos => "-apple-darwin",
        .linux => "-unknown-linux-musl",
        .windows => "-pc-windows-msvc",
        else => return error.NoSupportedInstaller,
    };
    return switch (rt) {
        .codex => "codex-package-" ++ triple ++ ".tar.gz",
        .pi => "pi-" ++ platform ++ archive,
        .dim => try std.fmt.allocPrint(a, "dimcode-" ++ platform ++ "-{s}" ++ archive, .{ver}),
        .opencode => "opencode-" ++ platform ++ (if (builtin.cpu.arch == .x86_64) "-baseline" else "") ++ musl ++
            (if (builtin.os.tag == .linux) ".tar.gz" else ".zip"),
        else => unreachable,
    };
}

fn releaseAsset(a: Allocator, rt: Runtime, rel: Release) !Asset {
    const ver = version.extractSemver(rel.tag_name);
    if (rel.draft or ver.len == 0) return error.ReleaseUnavailable;
    const name = try packageName(a, rt, ver);
    for (rel.assets) |asset| {
        if (!std.mem.eql(u8, asset.name, name)) continue;
        const digest = asset.digest orelse return error.InvalidChecksum;
        if (!std.mem.startsWith(u8, digest, "sha256:")) return error.InvalidChecksum;
        return .{ .ver = ver, .url = asset.browser_download_url, .checksum = digest[7..] };
    }
    return error.NoSupportedInstaller;
}

fn latest(a: Allocator, rt: Runtime, cancel: Cancel, progress: *Progress) !Asset {
    if (builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return error.NoSupportedInstaller;
    switch (rt) {
        .codex, .pi => {
            const body = try manifest(a, if (rt == .codex) version.codex_channel else version.pi_release, cancel, progress);
            return releaseAsset(a, rt, try std.json.parseFromSliceLeaky(Release, a, body, json_opts));
        },
        .dim => {
            const body = try manifest(a, version.dim_releases, cancel, progress);
            const releases = try std.json.parseFromSliceLeaky([]const Release, a, body, json_opts);
            for (releases) |rel| if (!rel.draft) return releaseAsset(a, rt, rel);
            return error.ReleaseUnavailable;
        },
        .opencode => {
            const File = struct { url: Str, sha256: Str };
            const Channel = struct { version: Str, metadata: struct { files: std.json.ArrayHashMap(File) } };
            const body = try manifest(a, version.opencode_release, cancel, progress);
            const rel = try std.json.parseFromSliceLeaky(Channel, a, body, json_opts);
            if (!discover.isOpenCode2(rel.version)) return error.OpenCode2Required;
            const file = rel.metadata.files.map.get(try packageName(a, rt, rel.version)) orelse return error.NoSupportedInstaller;
            return .{ .ver = rel.version, .url = file.url, .checksum = file.sha256 };
        },
        .claude => {
            const ver = try manifest(a, version.claude_releases ++ "/latest", cancel, progress);
            if (ver.len == 0 or !std.mem.eql(u8, ver, version.extractSemver(ver))) return error.ReleaseUnavailable;
            const base = try std.fmt.allocPrint(a, version.claude_releases ++ "/{s}", .{ver});
            const body = try manifest(a, try std.mem.concat(a, u8, &.{ base, "/manifest.json" }), cancel, progress);
            const Manifest = struct { platforms: std.json.ArrayHashMap(struct { checksum: Str }) };
            const rel = try std.json.parseFromSliceLeaky(Manifest, a, body, json_opts);
            const key = if (windows) "win32-" ++ arch else platform ++ musl;
            const file = rel.platforms.map.get(key) orelse return error.NoSupportedInstaller;
            return .{ .ver = ver, .url = try std.mem.join(a, "/", &.{ base, key, binary(rt) }), .checksum = file.checksum };
        },
        .agy => {
            const body = try manifest(a, version.agyManifestUrl() orelse return error.NoSupportedInstaller, cancel, progress);
            const rel = try std.json.parseFromSliceLeaky(struct { version: Str, url: Str, sha512: Str }, a, body, json_opts);
            return .{ .ver = rel.version, .url = rel.url, .checksum = rel.sha512 };
        },
    }
}

fn download(comptime Hash: type, a: Allocator, asset: Asset, dest: Str, cancel: Cancel, progress: *Progress) !void {
    const Sink = struct {
        file: std.Io.File,
        hash: Hash = .init(.{}),
        bytes: usize = 0,
        progress: *Progress,
        failure: ?anyerror = null,
        fn head(ctx: *anyopaque, h: @import("shared").HttpClient.Head) !void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            const status: u16 = @backingInt(h.status);
            if (status != 200) {
                s.progress.http_error.store(status, .release);
                return error.DownloadFailed;
            }
            s.progress.total.store(h.content_length orelse 0, .release);
        }
        fn write(ctx: *anyopaque, chunk: Str) bool {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.bytes += chunk.len;
            if (s.bytes > 1 << 30) {
                s.failure = error.PackageTooLarge;
                return false;
            }
            s.file.writeStreamingAll(io(), chunk) catch |err| {
                s.failure = err;
                return false;
            };
            s.progress.downloaded.store(s.bytes, .release);
            s.hash.update(chunk);
            return true;
        }
    };
    if (asset.checksum.len != 2 * Hash.digest_length) return error.InvalidChecksum;
    if (!std.mem.startsWith(u8, asset.url, "https://")) return error.InvalidReleaseUrl;
    if (cancel.load(.acquire)) return error.Canceled;
    var sink: Sink = .{ .progress = progress, .file = try Dir.cwd().createFile(io(), dest, .{ .exclusive = true }) };
    defer sink.file.close(io());
    const status = http.fetchStream(a, .{
        .url = asset.url,
        .headers = &.{.{ .name = "User-Agent", .value = "Kephal" }},
        .timeout_ms = 2 * 60 * 60 * 1000,
        .idle_timeout_ms = 60_000,
        .cancel = cancel,
    }, .{ .ctx = &sink, .on_head = Sink.head, .on_chunk = Sink.write }) catch |err| return sink.failure orelse err;
    if (status != 200) return error.DownloadFailed;
    progress.enter(.checksum);
    const digest = std.fmt.bytesToHex(sink.hash.finalResult(), .lower);
    if (!std.ascii.eqlIgnoreCase(&digest, asset.checksum)) return error.InvalidChecksum;
    try sink.file.sync(io());
}

pub const Stage = struct {
    marker: Str,
    slot: u8,
    dir: Str,
    exe: Str,
    ver: Str,

    pub fn discard(s: Stage) void {
        Dir.cwd().deleteTree(io(), s.dir) catch {};
    }

    pub fn activate(s: Stage, cancel: Cancel) !void {
        var file = try Dir.cwd().createFileAtomic(io(), s.marker, .{ .replace = true });
        defer file.deinit(io());
        try file.file.writeStreamingAll(io(), &.{s.slot});
        try file.file.sync(io());
        if (cancel.load(.acquire)) return error.Canceled;
        try file.replace(io());
    }
};

// The caller's arena owns the manifest, paths and version for this install only.
pub fn prepare(a: Allocator, data_dir: Str, rt: Runtime, before: Str, env: *const std.process.Environ.Map, cancel: Cancel, progress: *Progress, result: anytype) !Stage {
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return error.InvalidPath;
    progress.enter(.release);
    const asset = try latest(a, rt, cancel, progress);
    if (before.len > 0 and !version.isNewerVersion(before, asset.ver)) return error.VersionUnchanged;
    const cwd = Dir.cwd();
    // Profiles are writable in the sandbox and counted against session cache limits.
    const root = try std.fs.path.join(a, &.{ data_dir, "runtime-cli", @tagName(rt) });
    try cwd.createDirPath(io(), root);
    if ((try cwd.statFile(io(), root, .{ .follow_symlinks = false })).kind != .directory) return error.InvalidPath;
    const marker = try std.fs.path.join(a, &.{ root, "current" });
    const slot: u8 = if (try currentSlot(marker) == 'a') 'b' else 'a';
    const dir = try std.fs.path.join(a, &.{ root, &.{slot} });
    try cwd.deleteTree(io(), dir);
    try cwd.createDir(io(), dir, if (windows) .default_dir else .fromMode(0o700));
    errdefer cwd.deleteTree(io(), dir) catch {};
    const exe = try std.fs.path.join(a, &.{ dir, binary(rt) });
    const raw = rt == .claude or (rt == .agy and windows);
    progress.enter(.downloading);
    const dest = if (raw) exe else try std.fs.path.join(a, &.{ dir, "archive" });
    if (rt == .agy)
        try download(std.crypto.hash.sha2.Sha512, a, asset, dest, cancel, progress)
    else
        try download(std.crypto.hash.sha2.Sha256, a, asset, dest, cancel, progress);
    if (!raw) {
        progress.enter(.extracting);
        const tar: Str = if (windows) try std.fs.path.join(a, &.{
            try std.unicode.wtf16LeToWtf8Alloc(a, std.os.windows.getSystemDirectoryWtf16Le()), "tar.exe",
        }) else if (cwd.access(io(), "/usr/bin/tar", .{ .execute = true })) |_| "/usr/bin/tar" else |_| "/bin/tar";
        try @import("install.zig").runStreaming(a, &.{ tar, "-xf", dest, "-C", dir }, env, cancel, result, 120_000);
        try cwd.deleteFile(io(), dest);
        if (rt == .agy) try Dir.rename(cwd, try std.fs.path.join(a, &.{ dir, "antigravity" }), cwd, exe, io());
    }
    progress.enter(.verifying);
    if ((try cwd.statFile(io(), exe, .{ .follow_symlinks = false })).kind != .file) return error.VerificationFailed;
    if (!windows) {
        const file = try cwd.openFile(io(), exe, .{});
        defer file.close(io());
        try file.setPermissions(io(), .fromMode(0o755));
    }
    const path = try cwd.realPathFileAlloc(io(), exe, a);
    const check = try discover.verifyExecutableAlloc(a, path, 8000, env);
    if (!check.available or asset.ver.len == 0 or !std.mem.eql(u8, version.extractSemver(check.version), asset.ver)) return error.VerificationFailed;
    return .{ .marker = marker, .slot = slot, .dir = dir, .exe = path, .ver = check.version };
}

test "only an activated release supersedes PATH and explicit executables still win" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const spec = discover.findSpec("opencode").?;
    const legacy = try std.fs.path.join(a, &.{ root, binary(.opencode) });
    try tmp.dir.writeFile(t.io, .{ .sub_path = binary(.opencode), .data = "old", .flags = .{ .permissions = .executable_file } });
    const cli = try std.fs.path.join(a, &.{ root, "runtime-cli", spec.id });
    const marker = try std.fs.path.join(a, &.{ cli, "current" });
    var cancel = std.atomic.Value(bool).init(false);
    var active: Str = legacy;
    for ("ab") |slot| {
        const dir = try std.fs.path.join(a, &.{ cli, &.{slot} });
        try Dir.cwd().createDirPath(t.io, dir);
        const exe = try std.fs.path.join(a, &.{ dir, binary(.opencode) });
        try Dir.cwd().writeFile(t.io, .{ .sub_path = exe, .data = "new", .flags = .{ .permissions = .executable_file } });
        const stage: Stage = .{ .marker = marker, .dir = dir, .exe = exe, .slot = slot, .ver = "2.0.0" };
        cancel.store(true, .release);
        try t.expectError(error.Canceled, stage.activate(&cancel));
        try t.expectEqualStrings(active, (try discover.resolveRuntimeAlloc(a, root, spec, "", &.{root}, null)).?);
        cancel.store(false, .release);
        try stage.activate(&cancel);
        active = try Dir.cwd().realPathFileAlloc(t.io, exe, a);
        try t.expectEqualStrings(active, (try discover.resolveRuntimeAlloc(a, root, spec, "", &.{root}, null)).?);
        try t.expectEqualStrings(legacy, (try discover.resolveRuntimeAlloc(a, root, spec, legacy, &.{root}, null)).?);
    }
    try Dir.cwd().writeFile(t.io, .{ .sub_path = marker, .data = ".." });
    try t.expectError(error.InvalidCliSlot, activePathAlloc(a, root, spec.id));
}

test "release selection ignores unrelated packages and rejects missing digests and insecure downloads" {
    const t = std.testing;
    const name = try packageName(t.allocator, .codex, "1.0.0");
    const rel: Release = .{ .tag_name = "rust-v1.0.0", .assets = &.{
        .{ .name = "codex-source.tar.gz", .browser_download_url = "https://unused" },
        .{ .name = name, .browser_download_url = "https://unused" },
    } };
    try t.expectError(error.InvalidChecksum, releaseAsset(t.allocator, .codex, rel));
    const asset: Asset = .{ .ver = "1.0.0", .url = "http://unused", .checksum = &@as([64]u8, @splat('0')) };
    const cancel = std.atomic.Value(bool).init(false);
    var progress: Progress = .{};
    try t.expectError(error.InvalidReleaseUrl, download(std.crypto.hash.sha2.Sha256, t.allocator, asset, "", &cancel, &progress));
}
