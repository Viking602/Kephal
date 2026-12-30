//! Pi's built-in MCP client reads mcp.json from PI_CODING_AGENT_DIR.
//! Only Kephal-owned profiles receive this configuration.
const std = @import("std");
const builtin = @import("builtin");
const auth = @import("auth.zig");
const Allocator = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Dir = std.Io.Dir;

pub const rpc_args = [_][]const u8{ "--mode", "rpc", "--no-extensions", "--no-themes", "--no-prompt-templates", "--no-approve" };
pub const mcp_args = [_][]const u8{ "-e", "builtin:mcp" };

fn replaceFile(io: std.Io, dir: Dir, name: []const u8, bytes: []const u8) !void {
    var file = try dir.createFileAtomic(io, name, .{
        .replace = true,
        .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
    });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

fn syncNativeFile(a: Allocator, io: std.Io, dir: Dir, src: []const u8, comptime name: []const u8) !void {
    const is_auth = comptime std.mem.eql(u8, name, "auth.json");
    const marker = ".kephal-auth-sync";
    const from = try std.fs.path.join(a, &.{ src, name });
    defer a.free(from);
    const bytes = Dir.cwd().readFileAlloc(io, from, a, .limited(8 << 20)) catch |err| switch (err) {
        error.FileNotFound => {
            dir.deleteFile(io, name) catch |e| if (e != error.FileNotFound) return e;
            if (is_auth) dir.deleteFile(io, marker) catch |e| if (e != error.FileNotFound) return e;
            return;
        },
        else => return err,
    };
    defer a.free(bytes);
    if (is_auth) {
        // Pi may refresh OAuth inside this profile. Replace a refreshed login only
        // when the selected source actually changes. Logout removes the copy above.
        const hash = std.hash.Wyhash.hash(0, bytes);
        var buf: [@sizeOf(u64) + 1]u8 = undefined;
        const prev = dir.readFile(io, marker, &buf) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
        if (std.mem.eql(u8, prev, std.mem.asBytes(&hash))) {
            if (dir.access(io, name, .{})) |_| return else |err| if (err != error.FileNotFound) return err;
        }
        try replaceFile(io, dir, name, bytes);
        try replaceFile(io, dir, marker, std.mem.asBytes(&hash));
    } else try replaceFile(io, dir, name, bytes);
}

/// A routed model already has an isolated agent directory. For native Pi models
/// keep the selected login and model settings, excluding host MCPs and extensions.
fn nativeDirAlloc(a: Allocator, io: std.Io, env: *const Env, data_dir: []const u8) ![]u8 {
    const source = try auth.piAgentDirAlloc(a, env);
    defer if (source) |s| a.free(s);
    var buf: [16]u8 = undefined;
    const slot = try std.fmt.bufPrint(&buf, "{x:0>16}", .{std.hash.Wyhash.hash(0, source orelse "")});
    const dir = try std.fs.path.join(a, &.{ data_dir, "runtime-profiles", "pi", "state", slot });
    errdefer a.free(dir);
    try Dir.cwd().createDirPath(io, dir);
    var profile = try Dir.cwd().openDir(io, dir, .{ .follow_symlinks = false });
    defer profile.close(io);
    if (source) |src| {
        inline for (.{ "auth.json", "models.json", "settings.json" }) |name| {
            try syncNativeFile(a, io, profile, src, name);
        }
    }
    return dir;
}

/// Profiles can serve simultaneous threads. Store only environment references in
/// mcp.json and supply a fresh grant for the lifetime of this thread's Pi process.
pub fn prepare(
    a: Allocator,
    io: std.Io,
    env: *Env,
    self_exe: []const u8,
    data_dir: []const u8,
    thread_id: []const u8,
    routed_dir: ?[]const u8,
) !bool {
    _ = env.swapRemove("KEPHAL_WORKSPACE_TOKEN");
    _ = env.swapRemove("KEPHAL_THREAD_ID");
    if (routed_dir) |dir| try env.put("PI_CODING_AGENT_DIR", dir);
    if (self_exe.len == 0 or data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:") or thread_id.len == 0) return false;

    const dir = routed_dir orelse try nativeDirAlloc(a, io, env, data_dir);
    defer if (routed_dir == null) a.free(dir);
    var profile = try Dir.cwd().openDir(io, dir, .{ .follow_symlinks = false });
    defer profile.close(io);
    const mcp_env = .{
        .KEPHAL_THREAD_ID = "${KEPHAL_THREAD_ID}",
        .KEPHAL_WORKSPACE_TOKEN = "${KEPHAL_WORKSPACE_TOKEN}",
    };
    const config = try std.json.Stringify.valueAlloc(a, .{ .mcpServers = .{
        .kephal = .{
            .command = self_exe,
            .args = .{ "mcp", "--data-dir", data_dir },
            .exposure = "direct",
            .env = mcp_env,
        },
        .kephal_browser = .{
            .command = self_exe,
            .args = .{ "browser-mcp", "--data-dir", data_dir },
            .exposure = "direct",
            .env = mcp_env,
        },
    } }, .{});
    defer a.free(config);
    try replaceFile(io, profile, "mcp.json", config);

    var bytes: [32]u8 = undefined;
    try io.randomSecure(&bytes);
    const grant = std.fmt.bytesToHex(bytes, .lower);
    if (routed_dir == null) try env.put("PI_CODING_AGENT_DIR", dir);
    try env.put("KEPHAL_DATA_DIR", data_dir);
    try env.put("KEPHAL_THREAD_ID", thread_id);
    try env.put("KEPHAL_WORKSPACE_TOKEN", &grant);
    return true;
}

test "Issue #84: Pi exposes the browser through the current daemon with per-process grants and no host MCPs" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "selected pi");
    const source = try tmp.dir.realPathFileAlloc(io, "selected pi", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "selected pi/mcp.json", .data = "unmanaged" });
    try tmp.dir.writeFile(io, .{ .sub_path = "selected pi/auth.json", .data = "original" });
    try tmp.dir.writeFile(io, .{ .sub_path = "selected pi/models.json", .data = "native" });
    try tmp.dir.createDirPath(io, "runtime-profiles/pi/routed/test");
    const routed = try tmp.dir.realPathFileAlloc(io, "runtime-profiles/pi/routed/test", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "runtime-profiles/pi/routed/test/models.json", .data = "routed" });
    const exe = try std.fs.path.join(a, &.{ data, "test bin", "kephal" });
    var previous: []const u8 = "";
    for ([_]?[]const u8{ null, null, routed, routed }, 0..) |route, i| {
        var env = Env.init(a);
        try env.put("PI_CODING_AGENT_DIR", source);
        try env.put("KEPHAL_THREAD_ID", "inherited");
        try env.put("KEPHAL_WORKSPACE_TOKEN", "stale");
        const tid = if (i % 2 == 0) "first-thread" else "second-thread";
        try t.expect(try prepare(a, io, &env, exe, data, tid, route));
        try t.expectEqualStrings(tid, env.get("KEPHAL_THREAD_ID").?);
        try t.expectEqualStrings(data, env.get("KEPHAL_DATA_DIR").?);
        const grant = env.get("KEPHAL_WORKSPACE_TOKEN").?;
        try t.expect(grant.len == 64 and !std.mem.eql(u8, previous, grant));
        previous = grant;
        const path = env.get("PI_CODING_AGENT_DIR").?;
        try t.expect(!std.mem.eql(u8, source, path));
        if (route) |r| try t.expectEqualStrings(r, path);
        var profile = try Dir.cwd().openDir(io, path, .{});
        defer profile.close(io);
        try t.expectEqualStrings(if (route == null) "native" else "routed", try profile.readFileAlloc(io, "models.json", a, .limited(64)));
        if (i == 0) {
            try t.expectEqualStrings("original", try profile.readFileAlloc(io, "auth.json", a, .limited(64)));
            try profile.writeFile(io, .{ .sub_path = "auth.json", .data = "refreshed" });
        } else if (i == 1) {
            try t.expectEqualStrings("refreshed", try profile.readFileAlloc(io, "auth.json", a, .limited(64)));
            try tmp.dir.deleteFile(io, "selected pi/auth.json");
            var logout = Env.init(a);
            try logout.put("PI_CODING_AGENT_DIR", source);
            try t.expect(try prepare(a, io, &logout, exe, data, tid, null));
            try t.expectError(error.FileNotFound, profile.access(io, "auth.json", .{}));
        }
        const raw = try profile.readFileAlloc(io, "mcp.json", a, .limited(4096));
        try t.expect(std.mem.indexOf(u8, raw, grant) == null and std.mem.indexOf(u8, raw, tid) == null);
        const json = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
        const servers = json.object.get("mcpServers").?.object;
        try t.expectEqual(2, servers.count());
        const workspace = servers.get("kephal").?.object;
        try t.expectEqualStrings(exe, workspace.get("command").?.string);
        try t.expectEqualStrings("direct", workspace.get("exposure").?.string);
        const w_args = workspace.get("args").?.array.items;
        try t.expectEqualStrings("mcp", w_args[0].string);
        try t.expectEqualStrings("--data-dir", w_args[1].string);
        try t.expectEqualStrings(data, w_args[2].string);
        const w_refs = workspace.get("env").?.object;
        try t.expectEqualStrings("${KEPHAL_WORKSPACE_TOKEN}", w_refs.get("KEPHAL_WORKSPACE_TOKEN").?.string);
        try t.expectEqualStrings("${KEPHAL_THREAD_ID}", w_refs.get("KEPHAL_THREAD_ID").?.string);
        const server = servers.get("kephal_browser").?.object;
        try t.expectEqualStrings(exe, server.get("command").?.string);
        try t.expectEqualStrings("direct", server.get("exposure").?.string);
        const args = server.get("args").?.array.items;
        try t.expectEqualStrings("browser-mcp", args[0].string);
        try t.expectEqualStrings("--data-dir", args[1].string);
        try t.expectEqualStrings(data, args[2].string);
        const refs = server.get("env").?.object;
        try t.expectEqualStrings("${KEPHAL_WORKSPACE_TOKEN}", refs.get("KEPHAL_WORKSPACE_TOKEN").?.string);
        try t.expectEqualStrings("${KEPHAL_THREAD_ID}", refs.get("KEPHAL_THREAD_ID").?.string);
    }
    try t.expectEqualStrings("unmanaged", try tmp.dir.readFileAlloc(io, "selected pi/mcp.json", a, .limited(64)));
}

test "Pi launches without a session cannot inherit a parent grant" {
    var env = Env.init(std.testing.allocator);
    defer env.deinit();
    try env.put("KEPHAL_WORKSPACE_TOKEN", "stale");
    try env.put("KEPHAL_THREAD_ID", "inherited");
    try std.testing.expect(!try prepare(std.testing.allocator, std.testing.io, &env, "kephal", "data", "", null));
    try std.testing.expect(env.get("KEPHAL_WORKSPACE_TOKEN") == null and env.get("KEPHAL_THREAD_ID") == null);
}
