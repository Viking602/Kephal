//! Only file-based login is shared with the host. Threads, rollouts and
//! resumable SQLite state belong to the Kephal data directory.
const std = @import("std");
const builtin = @import("builtin");
const auth = @import("auth.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Env = std.process.Environ.Map;

pub const Profile = enum { home, ephemeral, cli, probe };

pub fn pathAlloc(a: Allocator, data_dir: []const u8, profile: Profile) ![]u8 {
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return error.MissingCodexDataDir;
    return std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "codex", @tagName(profile) });
}

pub fn prepare(a: Allocator, io: std.Io, data_dir: []const u8, profile: Profile, env: *const Env) ![:0]u8 {
    const path = try pathAlloc(a, data_dir, profile);
    defer a.free(path);
    const cwd = Dir.cwd();
    const perms: Dir.Permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);
    // Never follow legacy links from a profile back into the native state store.
    var dir = try cwd.openDir(io, data_dir, .{});
    defer dir.close(io);
    for ([_][]const u8{ "runtime-profiles", "codex", @tagName(profile) }) |part| {
        dir.createDir(io, part, perms) catch |err| if (err != error.PathAlreadyExists) return err;
        const next = try dir.openDir(io, part, .{ .follow_symlinks = false, .iterate = true });
        dir.close(io);
        dir = next;
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, "sessions") or std.mem.eql(u8, entry.name, "archived_sessions")) {
            if (entry.kind != .directory) return error.UnsafeCodexProfile;
        } else if (std.mem.indexOf(u8, entry.name, ".sqlite") != null or
            std.mem.eql(u8, entry.name, "session_index.jsonl") or std.mem.eql(u8, entry.name, "history.jsonl"))
        {
            const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue, // A WAL sidecar can disappear during a checkpoint.
                else => return err,
            };
            if (st.kind != .file or st.nlink > 1) return error.UnsafeCodexProfile;
        }
    }
    if (try auth.codexAuthPathAlloc(a, env)) |host| {
        defer a.free(host);
        if (cwd.realPathFileAlloc(io, host, a)) |file| {
            defer a.free(file);
            // Preserve any private login. Hard links break atomic token refresh.
            dir.symLink(io, file, "auth.json", .{}) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
        } else |err| if (err != error.FileNotFound) return err;
    }
    return cwd.realPathFileAlloc(io, path, a);
}

/// Codex gives sqlite_home in config.toml precedence over CODEX_SQLITE_HOME.
/// Pin both for the server and its child processes.
pub fn configureServer(a: Allocator, io: std.Io, data_dir: []const u8, profile: Profile, env: *Env) ![]u8 {
    const home = try prepare(a, io, data_dir, profile, env);
    defer a.free(home);
    try env.put("CODEX_HOME", home);
    try env.put("CODEX_SQLITE_HOME", home);
    _ = env.swapRemove("CODEX_THREAD_ID");
    _ = env.swapRemove("CODEX_SESSION_ID");
    const quoted = try std.json.Stringify.valueAlloc(a, home, .{});
    defer a.free(quoted);
    return std.mem.concat(a, u8, &.{ "sqlite_home=", quoted });
}

test "Codex sessions use Kephal state even with inherited host paths and thread ids" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    try tmp.dir.createDirPath(t.io, "native/sessions");
    const host = try tmp.dir.realPathFileAlloc(t.io, "native", a);
    defer a.free(host);
    var env = Env.init(a);
    defer env.deinit();
    try env.put("CODEX_HOME", host);
    try env.put("CODEX_SQLITE_HOME", host);
    try env.put("CODEX_THREAD_ID", "host-thread");
    try env.put("CODEX_SESSION_ID", "host-session");
    const arg = try configureServer(a, t.io, root, .home, &env);
    defer a.free(arg);
    const expected = try pathAlloc(a, root, .home);
    defer a.free(expected);
    try t.expectEqualStrings(expected, env.get("CODEX_HOME").?);
    try t.expectEqualStrings(expected, env.get("CODEX_SQLITE_HOME").?);
    try t.expect(env.get("CODEX_THREAD_ID") == null and env.get("CODEX_SESSION_ID") == null);
    const value = try std.json.parseFromSlice([]const u8, a, arg["sqlite_home=".len..], .{});
    defer value.deinit();
    try t.expectEqualStrings(expected, value.value);
    try t.expectError(error.MissingCodexDataDir, prepare(a, t.io, "", .home, &env));
    try t.expectError(error.MissingCodexDataDir, prepare(a, t.io, ":memory:", .home, &env));
}

test "Codex shares file login only and rejects linked native history without changing it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    try tmp.dir.createDirPath(t.io, ".codex/sessions");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".codex/auth.json", .data = "fixture" });
    var env = Env.init(a);
    defer env.deinit();
    try env.put("HOME", root);
    for ([_]Profile{ .home, .ephemeral, .cli, .probe }) |kind| {
        const home = try prepare(a, t.io, root, kind, &env);
        defer a.free(home);
        var dir = try Dir.cwd().openDir(t.io, home, .{});
        defer dir.close(t.io);
        try t.expectEqual(.sym_link, (try dir.statFile(t.io, "auth.json", .{ .follow_symlinks = false })).kind);
        var buf: [32]u8 = undefined;
        try t.expectEqualStrings("fixture", try dir.readFile(t.io, "auth.json", &buf));
        try dir.symLink(t.io, "../../../.codex/sessions", "sessions", .{ .is_directory = true });
        try t.expectError(error.UnsafeCodexProfile, prepare(a, t.io, root, kind, &env));
        try dir.deleteFile(t.io, "sessions");
        try dir.symLink(t.io, "../../../.codex/state_5.sqlite", "state_5.sqlite", .{});
        try t.expectError(error.UnsafeCodexProfile, prepare(a, t.io, root, kind, &env));
    }
    try tmp.dir.access(t.io, ".codex/sessions", .{});
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, ".codex/state_5.sqlite", .{}));
}
