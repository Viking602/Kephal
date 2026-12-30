//! Workspace changes can arrive as a thread delta without selecting a new
//! conversation. Keep the previous identity until dirty buffers are parked.
const std = @import("std");
const root = @import("desktop.zig");
const data = @import("data.zig");
const D = root.Desktop;
const Str = []const u8;
const same = root.wb.same;
const A = std.mem.Allocator;

pub const View = struct {
    token: Str = "",
    id: Str = "",
    revision: u64 = 0,
    snapshot: bool = false,
    native: bool = false,
};

pub fn view(d: *const D, thread: Str) View {
    if (thread.len == 0) return .{};
    const snap = d.store.snapshot orelse return .{};
    for (snap.value.Threads orelse &.{}) |item| {
        if (!same(item.ID, thread)) continue;
        return .{
            .token = item.WorkspaceToken,
            .id = item.WorkspaceID,
            .revision = item.WorkspaceRevision,
            .native = same(item.WorkspaceFormat, "native_v2"),
            .snapshot = same(item.WorkspaceMode, "agenticfs") and item.Worktree.len == 0,
        };
    }
    return .{};
}

pub const State = struct {
    thread: Str = "",
    token: Str = "",
    id: Str = "",
    dir: ?Str = null,
    activation: ?u64 = null,

    pub fn deinit(self: *State, a: A) void {
        a.free(self.thread);
        a.free(self.id);
        a.free(self.token);
        if (self.dir) |path| a.free(path);
        self.* = .{};
    }

    pub fn remember(self: *State, d: *D) !void {
        const thread = d.store.active_thread;
        const current = view(d, thread);
        const path = d.store.workspacePath(d.store.active_project, thread);
        if (same(self.thread, thread) and same(self.token, current.token) and same(self.dir orelse "", path orelse "")) return;
        var next: State = .{};
        errdefer next.deinit(d.a);
        next.thread = try d.a.dupe(u8, thread);
        next.token = try d.a.dupe(u8, current.token);
        next.id = try d.a.dupe(u8, current.id);
        if (path) |dir| next.dir = try d.a.dupe(u8, dir);
        self.deinit(d.a);
        self.* = next;
    }

    pub fn sync(self: *State, d: *D) !void {
        if (d.store.snapshot == null) return;
        const current = view(d, d.store.active_thread);
        if (!same(self.thread, d.store.active_thread) or same(self.token, current.token)) return self.remember(d);
        try d.project_drafts.parkIn(d, self.id, self.dir);
        d.scope_start = if (d.worker) |q| q.next_ticket else 0;
        if (!d.terminal_is_cli) data.stopTerminal(d);
        d.pane.git.active_repo_index = 0;
        d.pane.git.workspace_folders = &.{};
        try data.scopeChanged(d, false, false);
        d.c.requestFrame();
    }

    /// An explicit terminal or Git view needs a physical checkout. Ordinary
    /// file listings, branch badges and snapshot reads never go through here.
    pub fn activate(self: *State, d: *D) !bool {
        const thread = d.store.active_thread;
        if (!view(d, thread).snapshot) return false;
        if (self.activation == null and d.worker != null)
            self.activation = try d.submitWithTimeout("agenticfs.activate", .{ .ThreadID = thread }, 120000);
        return true;
    }
};

fn scoped(method: Str) bool {
    return std.mem.startsWith(u8, method, "terminal.") or std.mem.startsWith(u8, method, "git.") or
        std.mem.startsWith(u8, method, "agenticfs.") or same(method, "thread.fork") or same(method, "run.send") or same(method, "run.steer") or same(method, "run.check") or
        same(method, "files") or same(method, "file") or same(method, "file.save") or same(method, "file.delete") or
        same(method, "changes") or same(method, "diff");
}

/// Only mutate the serialized request that is being submitted. Its immutable
/// copy travels with the reply. A stale terminal can never adopt a newer token.
pub fn params(d: *const D, method: Str, raw: Str) !?[]u8 {
    if (!scoped(method) or raw.len < 2 or raw[0] != '{') return null;
    const req = try std.json.parseFromSlice(struct { ThreadID: Str = "", WorkspaceToken: ?Str = null }, d.a, raw, .{ .ignore_unknown_fields = true });
    defer req.deinit();
    const thread = req.value.ThreadID;
    if (thread.len == 0) return null;
    const current = view(d, thread);
    if (std.mem.startsWith(u8, method, "terminal.") and
        (!same(d.terminal_binding, current.token) or (current.token.len > 0 and !same(d.terminal_target, thread)))) return error.StaleWorkspaceBinding;
    if (req.value.WorkspaceToken) |token| {
        // The first send can precede the new thread's snapshot. Its token
        // comes directly from the create reply and is checked by the daemon.
        if (!same(token, current.token) and !(same(method, "run.send") and current.token.len == 0)) return error.StaleWorkspaceBinding;
        return null;
    }
    if (current.token.len == 0) return null;
    const extra = if (same(method, "file.delete"))
        try std.json.Stringify.valueAlloc(d.a, .{ .WorkspaceToken = current.token, .WorkspaceRevision = current.revision }, .{})
    else
        try std.json.Stringify.valueAlloc(d.a, .{ .WorkspaceToken = current.token }, .{});
    defer d.a.free(extra);
    return try std.mem.concat(d.a, u8, &.{ raw[0 .. raw.len - 1], ",", extra[1..] });
}

pub fn currentReply(d: *const D, method: Str, raw: Str) bool {
    if (!scoped(method) or raw.len == 0) return true;
    // A save ticket can still belong to a parked document.
    if (same(method, "file.save") or std.mem.startsWith(u8, method, "run.")) return true;
    const req = std.json.parseFromSlice(struct { ThreadID: Str = "", WorkspaceToken: Str = "" }, d.a, raw, .{ .ignore_unknown_fields = true }) catch return false;
    defer req.deinit();
    if (req.value.ThreadID.len == 0) return true;
    const token = view(d, req.value.ThreadID).token;
    if (!same(token, req.value.WorkspaceToken)) return false;
    if (std.mem.startsWith(u8, method, "terminal.")) return same(token, d.terminal_binding);
    return true;
}
