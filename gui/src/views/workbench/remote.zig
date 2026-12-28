//! Project an authorized snapshot onto the ordinary chat and composer.
//! UI keys are local to a grant. Only the original IDs cross the wire.
const std = @import("std");
const b = @import("mod.zig");
const p = b.p;
const t = p.Tailnet;
const Str = []const u8;

pub fn draftKey(peer: Str, thread: Str) u64 {
    return b.keyId(b.keyId(b.id("remote.draft"), peer), thread);
}

pub fn newDraftKey(peer: Str, project: Str) u64 {
    return b.keyId(b.keyId(b.id("remote.new.draft"), peer), project);
}

pub const Operation = struct {
    peer: Str,
    thread: Str,
    intent: Intent,

    pub const Intent = union(enum) {
        start: struct { project: Str, text: Str },
        send: struct { text: Str, run: Str = "" },
        cancel: Str,
        decide: p.ApprovalParams,
        older,
        retry,
    };
};

/// All slices are owned by the snapshot arena. Convert just once per update,
/// including when a history page replaces the arena with the same cursor.
pub const Conversation = struct {
    projects: []const p.Project = &.{},
    threads: []const p.Thread = &.{},
    active_runs: []const p.Run = &.{},
    entries: []const p.Entry = &.{},
    runs: []const p.Run = &.{},
    approvals: []const p.Approval = &.{},
    key: Str = "",
    has_older: bool = false,
    host_review: bool = false,

    pub fn init(a: std.mem.Allocator, snap: t.Snapshot, limit: usize) !Conversation {
        const key = try sessionKey(a, snap.PeerID, snap.ThreadID);
        const entries = try a.alloc(p.Entry, snap.Timeline.len);
        const Phase = @typeInfo(@FieldType(p.Entry, "Phase")).optional.child;
        for (entries, snap.Timeline) |*entry, item| {
            entry.* = .{
                .ID = item.ID,
                .Seq = item.Seq,
                .Runtime = item.Runtime,
                .Kind = item.Kind,
                .RunID = item.RunID,
                .Phase = if (item.Phase) |phase| std.meta.stringToEnum(Phase, phase) else null,
                .Title = item.Title,
                .Text = item.Text,
                .Status = item.Status,
                .StartedAt = b.fallback(item.StartedAt, item.At),
                .EndedAt = item.EndedAt,
                .ExitCode = item.ExitCode,
                .OutputHead = item.OutputHead,
                .OutputTail = item.OutputTail,
            };
        }
        const runs = try a.alloc(p.Run, snap.Runs.len);
        for (runs, snap.Runs) |*run, item| run.* = .{
            .ID = item.ID,
            .ThreadID = key,
            .Kind = item.Kind,
            .State = item.State,
            .Input = item.Input,
            .Runtime = item.Runtime,
            .Epoch = item.Epoch,
            .CreatedAt = item.CreatedAt,
            .StartedAt = item.StartedAt,
            .FinishedAt = item.FinishedAt,
            .Detail = item.Error,
        };
        var approvals: std.ArrayList(p.Approval) = .empty;
        var host_review = false;
        for (snap.Approvals) |item| {
            if (!b.same(item.State, "pending")) continue;
            if (!item.Reviewable or item.Summary.len == 0 or item.Digest.len == 0) {
                host_review = true;
                continue;
            }
            try approvals.append(a, .{
                .ID = item.ID,
                .ThreadID = key,
                .RunID = item.RunID,
                .State = item.State,
                .Method = item.Method,
                .Summary = item.Summary,
                .Digest = item.Digest,
                .ExpiresAt = item.ExpiresAt,
            });
        }
        const catalog = try projectCatalog(a, snap.PeerID, snap.Threads, snap.Projects);
        var active: std.ArrayList(p.Run) = .empty;
        for (catalog.threads, snap.Threads) |thread, row| {
            if (b.same(row.ID, snap.ThreadID)) continue;
            if (row.ActiveRunID.len == 0) continue;
            try active.append(a, .{ .ID = row.ActiveRunID, .State = row.ActiveState, .ThreadID = thread.ID, .StartedAt = row.ActiveSince, .Runtime = row.Runtime });
        }
        for (runs) |run| {
            if (!b.same(run.State, "running") and !b.same(run.State, "dispatching") and !b.same(run.State, "cancelling")) continue;
            try active.append(a, run);
            break;
        }
        return .{
            .key = key,
            .projects = catalog.projects,
            .threads = catalog.threads,
            .active_runs = active.items,
            .entries = entries,
            .runs = runs,
            .approvals = approvals.items,
            .host_review = host_review,
            .has_older = snap.HasOlder and entries.len < limit,
        };
    }
};

fn sessionKey(a: std.mem.Allocator, peer: Str, thread: Str) !Str {
    return std.fmt.allocPrint(a, "remote/{s}/{s}", .{ peer, thread });
}

pub const Catalog = struct {
    projects: []const p.Project = &.{},
    threads: []const p.Thread = &.{},
};

pub fn projectCatalog(a: std.mem.Allocator, peer: Str, threads: []const t.Conversation, projects: []const t.Project) !Catalog {
    const folders = try a.alloc(p.Project, projects.len);
    const rows = try a.alloc(p.Thread, threads.len);
    var ids: std.StringHashMapUnmanaged(Str) = .empty;
    for (folders, projects) |*folder, item| {
        const id = try std.fmt.allocPrint(a, "remote.project/{s}/{s}", .{ peer, item.ID });
        try ids.put(a, item.ID, id);
        folder.* = .{ .ID = id, .Name = item.Name, .Branch = item.Branch, .Pinned = item.Pinned, .Archived = item.Archived };
    }
    for (rows, threads) |*row, item| {
        row.* = .{
            .ID = try sessionKey(a, peer, item.ID),
            .ProjectID = ids.get(item.ProjectID) orelse "",
            .Title = item.Title,
            .Runtime = item.Runtime,
            .Model = item.Model,
            .Effort = item.Effort,
            .ServiceTier = item.ServiceTier,
            .PermissionMode = item.PermissionMode,
            .Branch = item.Branch,
            .Epoch = item.Epoch,
            .Archived = item.Archived,
            .LastActiveAt = item.LastActiveAt,
        };
    }
    return .{ .projects = folders, .threads = rows };
}

pub fn bind(f: *b.Frame, store: *b.Store) !void {
    const v = f.s.machines;
    const host = v.host.?;
    const conv = v.conversation;
    const key = if (conv.key.len > 0) conv.key else try sessionKey(f.c.temp(), host.peer_id, v.thread_id);
    // During a switch the catalog can still be visible while the new chat loads.
    const catalog: Catalog = if (conv.key.len != 0) .{ .projects = conv.projects, .threads = conv.threads } else try projectCatalog(f.c.temp(), host.peer_id, v.threads, v.projects);
    f.thread = .{ .ID = key, .Title = f.s.tr("Session", "会话") };
    f.snap = .{
        .Projects = catalog.projects,
        .Threads = catalog.threads,
        .Timeline = conv.entries,
        .Runs = conv.runs,
        .Approvals = if (host.approve) conv.approvals else &.{},
        .HasOlder = conv.has_older,
    };
    store.* = .{
        .allocator = f.c.temp(),
        .local_build = "",
        .connected = v.enabled and !v.offline,
        .active_thread = key,
        .active_runs = conv.active_runs,
        .timeline = conv.entries,
        .timeline_pending = v.fetching,
        .loading_older = v.history_loading,
        .history_failed = v.history_failed,
        .has_older = conv.has_older,
        .dirty_chat = v.revision,
        .dirty_sidebar = v.revision,
        .dirty_any = v.revision,
    };
    f.store = store;
    f.remote_chat = true;
    f.project = .{};
    f.run = null;
    if (v.new_project.len != 0) {
        f.thread = .{};
        for (v.projects, 0..) |project, i| {
            if (b.same(project.ID, v.new_project)) {
                f.project = catalog.projects[i];
                break;
            }
        }
        store.active_thread = "";
    } else {
        for (catalog.threads) |thread| if (b.same(thread.ID, key)) {
            f.thread = thread;
            break;
        };
        for (catalog.projects) |project| if (b.same(project.ID, f.thread.ProjectID)) {
            f.project = project;
            break;
        };
        for (conv.active_runs) |run| if (b.same(run.ThreadID, key)) {
            f.run = run;
            break;
        };
    }
    f.launch_project = f.project;
    store.active_project = f.project.ID;
    if (v.thread_id.len > 0 or v.new_project.len > 0) try f.s.compose.bind(f);
}

fn operation(f: *b.Frame, intent: Operation.Intent) !b.WorkbenchAction {
    const v = f.s.machines;
    // The user can pick a different host in the same frame. Never borrow
    // mutable selection buffers or snapshot strings across dispatch.
    return .{ .machine = .{ .operate = .{
        .peer = try f.c.temp().dupe(u8, v.host.?.peer_id),
        .thread = try f.c.temp().dupe(u8, v.thread_id),
        .intent = intent,
    } } };
}

pub fn send(f: *b.Frame, text: Str, steer: bool) !void {
    const v = f.s.machines;
    if (!v.can_send or text.len == 0 or (steer and (!v.ready or f.run == null))) return;
    const a = f.c.temp();
    if (v.new_project.len > 0) {
        try f.emit(try operation(f, .{ .start = .{ .project = try a.dupe(u8, v.new_project), .text = try a.dupe(u8, text) } }));
        return;
    }
    try f.emit(try operation(f, .{ .send = .{ .text = try a.dupe(u8, text), .run = if (steer) try a.dupe(u8, f.run.?.ID) else "" } }));
}

/// The remote timeline cannot invoke project, file, terminal, provider or
/// session mutation handlers belonging to the local workbench.
pub fn route(f: *b.Frame, action: b.WorkbenchAction) !?b.WorkbenchAction {
    const v = f.s.machines;
    const a = f.c.temp();
    switch (action) {
        .machine, .minimize, .maximize, .close, .open_settings, .request_mermaid_bitmap, .switch_studio_mode, .toggle_theme_dark, .switch_theme_preset, .set_surface, .open_updater, .bot_panel, .select_bot, .refresh_quotas => return action,
        .select_thread => |target| {
            const threads = f.snap.Threads orelse return null;
            for (threads, 0..) |row, i| {
                if (!b.same(target.thread, row.ID) or i >= v.threads.len) continue;
                return .{ .machine = .{ .select = .{
                    .peer_id = try a.dupe(u8, v.host.?.peer_id),
                    .thread_id = try a.dupe(u8, v.threads[i].ID),
                } } };
            }
        },
        .copy_text => |text| return .{ .copy_text = try a.dupe(u8, text) },
        .open_link, .open_external_link => |url| {
            if (std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://"))
                return .{ .open_external_link = try a.dupe(u8, url) };
        },
        .cancel_run => |run| if (v.ready and v.host.?.control)
            return try operation(f, .{ .cancel = try a.dupe(u8, run.RunID) }),
        .load_history_to_seq => if (v.conversation.has_older and !v.history_loading)
            return try operation(f, .older),
        .decide_approval => |choice| if (v.ready and v.host.?.approve) {
            const decision: Str = if (b.same(choice.Decision, "accept")) "allow_once" else if (b.same(choice.Decision, "decline")) "deny" else return null;
            return try operation(f, .{ .decide = .{ .ID = try a.dupe(u8, choice.ID), .Digest = try a.dupe(u8, choice.Digest), .Decision = decision } });
        },
        else => {},
    }
    return null;
}

/// Keep the ordinary new-session project switcher scoped to its host.
pub fn projectMenu(f: *b.Frame, anchor: b.R, clicked: bool) !void {
    const open = &f.s.side.machines.projects_open;
    const v = f.s.machines;
    const c = f.c;
    if (clicked) open.* = !open.*;
    const key = b.id("remote.projects");
    if (!open.* and !b.w.popoverMounted(c, key)) return;
    var options: std.ArrayList(b.w.RichMenuItem) = .empty;
    var ids: std.ArrayList(Str) = .empty;
    for (v.projects) |project| {
        if (project.Archived) continue;
        try options.append(c.temp(), .{ .label = project.Name, .icon = .folder, .checked = b.same(project.ID, v.new_project) });
        try ids.append(c.temp(), project.ID);
    }
    if (ids.items.len == 0) {
        open.* = false;
        return;
    }
    const result = try b.w.richContextMenu(c, key, anchor, options.items, open, .{});
    if (result.changed and result.index < ids.items.len) try f.emit(.{ .machine = .{ .create = .{
        .peer_id = try c.temp().dupe(u8, v.host.?.peer_id),
        .project_id = try c.temp().dupe(u8, ids.items[result.index]),
    } } });
}

/// Reuse the session's existing ellipsis for connection and delivery details.
pub fn delivery(f: *b.Frame, button: b.R) !void {
    const s = f.s;
    const c = f.c;
    const v = s.machines;
    const state = &s.side.machines;
    const text = if (!v.enabled) s.tr("Disconnected", "已断开") else if (v.offline) s.tr("Offline", "离线") else if (v.attention) s.tr("Check delivery", "查看发送状态") else if (v.conversation.host_review) s.tr("Review on host", "请在主机处理") else if (v.queued) s.tr("Sending…", "发送中…") else if (!v.host.?.control) s.tr("Read only", "只读") else s.tr("Connection and delivery", "连接与发送状态");
    state.delivery_anchor = button;
    const hit = try b.w.iconButton(c, b.id("header.session.actions"), button, .ellipsis, .{ .active = state.delivery_open });
    if (v.offline or v.attention or v.conversation.host_review or !v.enabled or v.queued)
        try c.box(b.rect(button.right() - 6, button.y + 2, 5, 5), 2.5, if (v.queued) c.palette.accent else c.palette.warning);
    if (hit.hovered) try b.w.tooltip(c, button, text);
    if (hit.clicked) {
        state.delivery_open = !state.delivery_open;
        c.requestFrame();
    }
}
