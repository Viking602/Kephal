//! Backend-owned multi-folder Workspace directory materializer.
//! Maps a Workspace's bound folders into `<data_dir>/workspaces/<workspace_id>/<alias>`
//! using OS-native directory junctions (Windows, no admin required) or symlinks (POSIX),
//! so any Agent runtime, shell, or file scanner at `cwd = <workspace_root>` natively sees
//! all bound folders as one unified project without copying files.
const std = @import("std");
const builtin = @import("builtin");
const workspace = @import("../workspace/workspace.zig");

const Allocator = std.mem.Allocator;

pub const WorkspaceFolder = struct {
    Alias: []const u8 = "",
    Path: []const u8 = "",
};

pub const SyncResult = struct {
    root: []u8,
    folders: []WorkspaceFolder,

    pub fn deinit(self: SyncResult, a: Allocator) void {
        a.free(self.root);
        for (self.folders) |f| {
            a.free(f.Alias);
            a.free(f.Path);
        }
        a.free(self.folders);
    }
};

fn sanitizeAliasBase(a: Allocator, raw: []const u8, path: []const u8) ![]u8 {
    const trimmed_raw = std.mem.trim(u8, raw, " \t\r\n/\\");
    const trimmed_path = std.mem.trimEnd(u8, std.mem.trim(u8, path, " \t\r\n"), "/\\");
    const src = if (trimmed_raw.len > 0) trimmed_raw else std.fs.path.basename(trimmed_path);
    const fallback = if (src.len > 0) src else "folder";
    var out = try a.alloc(u8, fallback.len);
    for (fallback, 0..) |ch, i| {
        out[i] = switch (ch) {
            '/', '\\', ':', '*', '?', '"', '<', '>', '|' => '-',
            else => ch,
        };
    }
    if (std.mem.eql(u8, out, ".") or std.mem.eql(u8, out, "..")) {
        a.free(out);
        return a.dupe(u8, "folder");
    }
    return out;
}

fn uniqueAlias(a: Allocator, raw: []const u8, path: []const u8, used: *std.StringHashMapUnmanaged(void)) ![]u8 {
    const base = try sanitizeAliasBase(a, raw, path);
    errdefer a.free(base);
    if (!used.contains(base)) {
        try used.put(a, base, {});
        return base;
    }
    var n: usize = 2;
    while (true) : (n += 1) {
        const cand = try std.fmt.allocPrint(a, "{s}-{d}", .{ base, n });
        if (!used.contains(cand)) {
            a.free(base);
            try used.put(a, cand, {});
            return cand;
        }
        a.free(cand);
    }
}

/// Remove a single junction/symlink entry WITHOUT ever recursing into its target directory.
fn unlinkJunctionOrSymlink(a: Allocator, full_path: []const u8) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    if (builtin.os.tag == .windows) {
        // On Windows, NTFS directory junctions are removed by RemoveDirectoryW (which
        // deletes only the reparse point and never touches files inside the target).
        const wpath = std.unicode.utf8ToUtf16LeAllocZ(a, full_path) catch return;
        defer a.free(wpath);
        const k32 = struct {
            extern "kernel32" fn RemoveDirectoryW([*:0]const u16) callconv(.winapi) i32;
            extern "kernel32" fn DeleteFileW([*:0]const u16) callconv(.winapi) i32;
        };
        if (k32.RemoveDirectoryW(wpath.ptr) == 0) {
            _ = k32.DeleteFileW(wpath.ptr);
        }
    } else {
        std.Io.Dir.cwd().deleteFile(io, full_path) catch {
            std.Io.Dir.cwd().deleteDir(io, full_path) catch {};
        };
    }
}

fn createDirLink(a: Allocator, link_path: []const u8, target_path: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    if (builtin.os.tag == .windows) {
        // NTFS Junction (`mklink /J`) requires no admin privileges and is transparent to all tools.
        const out = try workspace.runCommand(a, std.fs.path.dirname(link_path) orelse ".", &.{
            "cmd.exe", "/c", "mklink", "/J", link_path, target_path,
        });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.WorkspaceLinkFailed;
    } else {
        try std.Io.Dir.cwd().symLink(io, target_path, link_path, .{ .is_directory = true });
    }
}

/// Ensure `<data_dir>/workspaces/<workspace_id>` exists and contains exact links to `folders`.
/// Returns the workspace root path and the normalized/deduplicated `WorkspaceFolder` list.
pub fn syncWorkspaceDir(a: Allocator, data_dir: []const u8, workspace_id: []const u8, input_folders: []const WorkspaceFolder) !SyncResult {
    if (data_dir.len == 0 or workspace_id.len == 0 or input_folders.len == 0) return error.InvalidParams;
    const io = std.Io.Threaded.global_single_threaded.io();
    const root = try std.fs.path.join(a, &.{ data_dir, "workspaces", workspace_id });
    errdefer a.free(root);
    try std.Io.Dir.cwd().createDirPath(io, root);

    // Clear all existing direct link entries (never recursing into linked targets).
    {
        var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        var existing: std.ArrayList([]u8) = .empty;
        defer {
            for (existing.items) |name| a.free(name);
            existing.deinit(a);
        }
        var it = dir.iterate();
        while (try it.next(io)) |ent| {
            try existing.append(a, try a.dupe(u8, ent.name));
        }
        for (existing.items) |name| {
            const child = try std.fs.path.join(a, &.{ root, name });
            defer a.free(child);
            unlinkJunctionOrSymlink(a, child);
        }
    }

    var used: std.StringHashMapUnmanaged(void) = .empty;
    defer used.deinit(a);

    var resolved = try a.alloc(WorkspaceFolder, input_folders.len);
    var built: usize = 0;
    errdefer {
        for (resolved[0..built]) |f| {
            a.free(f.Alias);
            a.free(f.Path);
        }
        a.free(resolved);
    }

    for (input_folders) |f| {
        const trimmed = std.mem.trim(u8, f.Path, " \t\r\n");
        if (trimmed.len == 0) return error.InvalidParams;
        const owned_path = try a.dupe(u8, trimmed);
        errdefer a.free(owned_path);
        const alias = try uniqueAlias(a, f.Alias, owned_path, &used);
        errdefer a.free(alias);
        const link_path = try std.fs.path.join(a, &.{ root, alias });
        defer a.free(link_path);
        try createDirLink(a, link_path, owned_path);
        resolved[built] = .{ .Alias = alias, .Path = owned_path };
        built += 1;
    }

    return .{ .root = root, .folders = resolved };
}

/// Safely delete a backend-managed workspace root directory by unlinking each direct
/// junction/symlink first (never deleting files inside the user's real project folders).
pub fn removeWorkspaceDir(a: Allocator, workspace_path: []const u8) void {
    if (workspace_path.len == 0) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    if (std.Io.Dir.cwd().openDir(io, workspace_path, .{ .iterate = true })) |opened| {
        var dir = opened;
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| a.free(n);
            names.deinit(a);
        }
        var it = dir.iterate();
        while (it.next(io) catch null) |ent| {
            names.append(a, a.dupe(u8, ent.name) catch continue) catch {};
        }
        dir.close(io);
        for (names.items) |name| {
            const child = std.fs.path.join(a, &.{ workspace_path, name }) catch continue;
            defer a.free(child);
            unlinkJunctionOrSymlink(a, child);
        }
    } else |_| {}
    std.Io.Dir.cwd().deleteDir(io, workspace_path) catch {};
}

test "syncWorkspaceDir creates junctions/symlinks, deduplicates aliases, and removes safely without touching targets" {
    const a = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);

    const data_dir = try std.fs.path.join(a, &.{ base, "data" });
    defer a.free(data_dir);
    const dir_a = try std.fs.path.join(a, &.{ base, "group1", "api" });
    defer a.free(dir_a);
    const dir_b = try std.fs.path.join(a, &.{ base, "group2", "api" });
    defer a.free(dir_b);
    try std.Io.Dir.cwd().createDirPath(io, dir_a);
    try std.Io.Dir.cwd().createDirPath(io, dir_b);
    const sentinel_a = try std.fs.path.join(a, &.{ dir_a, "hello.txt" });
    defer a.free(sentinel_a);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sentinel_a, .data = "keep-me" });

    const synced = try syncWorkspaceDir(a, data_dir, "ws-test", &.{
        .{ .Path = dir_a },
        .{ .Path = dir_b },
    });
    defer synced.deinit(a);

    try std.testing.expectEqualStrings("api", synced.folders[0].Alias);
    try std.testing.expectEqualStrings("api-2", synced.folders[1].Alias);

    // Verify reading through the workspace junction/symlink reads the real file.
    const through = try std.fs.path.join(a, &.{ synced.root, "api", "hello.txt" });
    defer a.free(through);
    const content = try std.Io.Dir.cwd().readFileAlloc(io, through, a, .limited(64));
    defer a.free(content);
    try std.testing.expectEqualStrings("keep-me", content);

    // Removing the workspace must NOT delete the user's real directory or files.
    removeWorkspaceDir(a, synced.root);
    const still_there = try std.Io.Dir.cwd().readFileAlloc(io, sentinel_a, a, .limited(64));
    defer a.free(still_there);
    try std.testing.expectEqualStrings("keep-me", still_there);
}
