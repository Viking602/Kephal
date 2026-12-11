//! OpenCode runtime (`opencode acp`). OpenCode speaks the same ACP wire as AGY, so the
//! turn driver in executor.zig reuses `acp.AcpAdapter` to parse session/update lines.
//! This file holds the parts that are specific to OpenCode: the profile directories,
//! the Kephal MCP servers for session/new, and the permission answer policy.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("core.zig");
const Allocator = std.mem.Allocator;

pub const runtime_id = "opencode";

/// Pending permission requests of live OpenCode turns. A turn runs on its own thread
/// with its own adapter, so `approval.decide` reaches the turn through this one gate.
pub var approvals: core.ApprovalGate = .{};
/// The gate keys outlive any one turn allocator, so they use a thread-safe allocator.
pub const approvals_allocator = std.heap.page_allocator;

/// Points the XDG base directories of the child at `<data_dir>/runtime-profiles/opencode`,
/// so OpenCode reads and writes its config, sessions, cache, and logs there and not in the
/// user's home. The user's sign-in (`opencode/auth.json` of the real data home) is linked in
/// when it exists, so a user who ran `opencode auth login` stays signed in.
/// An in-memory daemon (tests) has no profile directory and keeps the parent environment.
pub fn applyProfileEnv(a: Allocator, io: std.Io, data_dir: []const u8, env: *std.process.Environ.Map) !void {
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return;
    const root = try std.fs.path.join(a, &.{ data_dir, "runtime-profiles", runtime_id });
    defer a.free(root);

    const real_data_home = try realDataHomeAlloc(a, env);
    defer if (real_data_home) |p| a.free(p);

    const vars = [_][2][]const u8{
        .{ "XDG_CONFIG_HOME", "config" },
        .{ "XDG_DATA_HOME", "data" },
        .{ "XDG_CACHE_HOME", "cache" },
        .{ "XDG_STATE_HOME", "state" },
    };
    for (vars) |v| {
        const dir = try std.fs.path.join(a, &.{ root, v[1] });
        defer a.free(dir);
        try std.Io.Dir.cwd().createDirPath(io, dir);
        try env.put(v[0], dir);
    }

    if (real_data_home) |home| {
        const src = try std.fs.path.join(a, &.{ home, "opencode", "auth.json" });
        defer a.free(src);
        const dst_dir = try std.fs.path.join(a, &.{ root, "data", "opencode" });
        defer a.free(dst_dir);
        const dst = try std.fs.path.join(a, &.{ dst_dir, "auth.json" });
        defer a.free(dst);
        if (!std.mem.eql(u8, src, dst)) linkIfMissing(io, src, dst_dir, dst);
    }
}

/// The data home that OpenCode uses without Kephal: `$XDG_DATA_HOME`, else `~/.local/share`.
fn realDataHomeAlloc(a: Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    if (env.get("XDG_DATA_HOME")) |v| {
        if (v.len > 0) return try a.dupe(u8, v);
    }
    const home = env.get("HOME") orelse env.get("USERPROFILE") orelse return null;
    if (home.len == 0) return null;
    return try std.fs.path.join(a, &.{ home, ".local", "share" });
}

fn linkIfMissing(io: std.Io, src: []const u8, dst_dir: []const u8, dst: []const u8) void {
    const cwd = std.Io.Dir.cwd();
    _ = cwd.statFile(io, src, .{}) catch return;
    if (cwd.statFile(io, dst, .{})) |_| return else |_| {}
    cwd.createDirPath(io, dst_dir) catch return;
    // A failed link (for example no symlink privilege on Windows) leaves the profile signed out.
    cwd.symLink(io, src, dst, .{}) catch {};
}

/// The ACP `mcpServers` array for session/new: the three Kephal MCP bridges as stdio servers.
/// The grant goes in the server environment, not in argv, so it does not show in a process list.
pub fn mcpServersJsonAlloc(a: Allocator, self_exe: []const u8, data_dir: []const u8, thread_id: []const u8, grant: []const u8) ![]u8 {
    const EnvVar = struct { name: []const u8, value: []const u8 };
    const Server = struct { name: []const u8, command: []const u8, args: []const []const u8, env: []const EnvVar };
    const env = [_]EnvVar{.{ .name = "KEPHAL_WORKSPACE_TOKEN", .value = grant }};
    const servers = [_]Server{
        .{ .name = "kephal", .command = self_exe, .args = &.{ "mcp", "--data-dir", data_dir, "--thread-id", thread_id }, .env = &env },
        .{ .name = "kephal_browser", .command = self_exe, .args = &.{ "browser-mcp", "--data-dir", data_dir, "--thread-id", thread_id }, .env = &env },
        .{ .name = "kephal_computer", .command = self_exe, .args = &.{ "computer-mcp", "--data-dir", data_dir, "--thread-id", thread_id }, .env = &env },
    };
    return std.json.Stringify.valueAlloc(a, servers, .{});
}

/// The answer that the Kephal permission mode gives without a card, or null to ask the user.
/// `kind` is the ACP tool kind of the request (read, edit, delete, move, search, execute, think, fetch, other).
pub fn autoDecision(permission_mode: []const u8, kind: []const u8) ?core.ApprovalDecision {
    if (std.ascii.eqlIgnoreCase(permission_mode, "full-access")) return .allow_once;
    const is_edit = eqlAny(kind, &.{ "edit", "delete", "move" });
    const is_read = eqlAny(kind, &.{ "read", "search", "think" });
    if (std.ascii.eqlIgnoreCase(permission_mode, "auto-accept-edits") and is_edit) return .allow_once;
    if (std.ascii.eqlIgnoreCase(permission_mode, "auto") and (is_edit or is_read)) return .allow_once;
    return null;
}

fn eqlAny(s: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.ascii.eqlIgnoreCase(s, x)) return true;
    return false;
}

/// The `optionId` of the ACP permission option that matches the decision, or "" when the
/// request offers none. The result borrows from `options`.
pub fn pickPermissionOption(options: ?std.json.Value, decision: core.ApprovalDecision) []const u8 {
    const opts = options orelse return "";
    if (opts != .array) return "";
    const kinds: []const []const u8 = switch (decision) {
        .allow_once => &.{ "allow_once", "allow_always" },
        .allow_always => &.{ "allow_always", "allow_once" },
        else => &.{ "reject_once", "reject_always" },
    };
    for (kinds) |want| {
        for (opts.array.items) |o| {
            if (o != .object) continue;
            const k = o.object.get("kind") orelse continue;
            const id = o.object.get("optionId") orelse continue;
            if (k == .string and id == .string and std.mem.eql(u8, k.string, want)) return id.string;
        }
    }
    return "";
}

test "opencode permission policy and option choice" {
    try std.testing.expectEqual(core.ApprovalDecision.allow_once, autoDecision("full-access", "execute").?);
    try std.testing.expectEqual(core.ApprovalDecision.allow_once, autoDecision("auto-accept-edits", "edit").?);
    try std.testing.expect(autoDecision("auto-accept-edits", "execute") == null);
    try std.testing.expect(autoDecision("approval-required", "read") == null);
    try std.testing.expect(autoDecision("", "edit") == null);

    const a = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, a,
        \\[{"optionId":"once","kind":"allow_once"},{"optionId":"always","kind":"allow_always"},{"optionId":"no","kind":"reject_once"}]
    , .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("once", pickPermissionOption(parsed.value, .allow_once));
    try std.testing.expectEqualStrings("always", pickPermissionOption(parsed.value, .allow_always));
    try std.testing.expectEqualStrings("no", pickPermissionOption(parsed.value, .deny));
    try std.testing.expectEqualStrings("", pickPermissionOption(null, .deny));
}
