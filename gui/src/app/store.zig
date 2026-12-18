const std = @import("std");
const ipc = @import("ipc_client.zig");
const worker = @import("worker.zig");
const p = @import("protocol.zig");
const Allocator = std.mem.Allocator;
const Parsed = std.json.Parsed;
const eql = std.mem.eql;

fn same(a: []const u8, b: []const u8) bool {
    return eql(u8, a, b);
}

/// Compare the paths in a snapshot without touching the filesystem on the UI thread.
pub fn sameWorkspacePath(lhs: []const u8, rhs: []const u8) bool {
    if (same(lhs, rhs)) return true;
    if (lhs.len == 0 or rhs.len == 0) return false;
    const windows = @import("builtin").os.tag == .windows;
    const separators = if (windows) "/\\" else "/";
    const a = std.mem.trimEnd(u8, lhs, separators);
    const b = std.mem.trimEnd(u8, rhs, separators);
    if (!windows) return same(a, b);
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (std.ascii.toLower(x) == std.ascii.toLower(y)) continue;
        if (!std.fs.path.isSep(x) or !std.fs.path.isSep(y)) return false;
    }
    return true;
}

const Fingerprint = struct { size: u64, time: i64 };
fn fingerprint(text: []const u8) ?Fingerprint {
    var it = std.mem.splitScalar(u8, text, ':');
    if ((it.next() orelse return null).len == 0) return null;
    const size = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    const time = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null;
    if (it.next() != null or time <= 0) return null;
    return .{ .size = size, .time = time };
}
pub fn isOlderBuild(running: []const u8, current: []const u8) bool {
    const local = std.mem.trim(u8, current, " \t\r\n");
    const remote = std.mem.trim(u8, running, " \t\r\n");
    if (local.len == 0 or std.mem.endsWith(u8, local, ":unknown") or same(local, remote)) return false;
    const old = fingerprint(remote) orelse return true;
    const new = fingerprint(local) orelse return false;
    return old.time < new.time or (old.time == new.time and old.size != new.size);
}

// Entries contain strings, slices, nullable values and nested records. Retained
// rows need new ownership when replacing the previous snapshot's parse arena.
fn copyRow(a: Allocator, value: anytype) Allocator.Error!@TypeOf(value) {
    const T = @TypeOf(value);
    return switch (@typeInfo(T)) {
        .pointer => |ptr| blk: {
            if (ptr.child == u8) break :blk try a.dupe(u8, value);
            const items = try a.alloc(ptr.child, value.len);
            for (value, items) |src, *dst| dst.* = try copyRow(a, src);
            break :blk items;
        },
        .optional => if (value) |v| try copyRow(a, v) else null,
        .@"struct" => |info| blk: {
            var result: T = undefined;
            inline for (info.field_names) |name| @field(result, name) = try copyRow(a, @field(value, name));
            break :blk result;
        },
        else => value,
    };
}

fn bySequence(_: void, a: p.Entry, b: p.Entry) bool {
    return a.Seq < b.Seq;
}

fn mergeRows(a: Allocator, old: []const p.Entry, fresh: []const p.Entry, floor: i64) ![]const p.Entry {
    var by_id: std.StringHashMapUnmanaged(void) = .empty;
    var rows: std.ArrayList(p.Entry) = .empty;
    try rows.ensureTotalCapacity(a, old.len + fresh.len);
    for (fresh) |row| {
        if (row.Seq < floor) continue;
        try by_id.put(a, row.ID, {});
        rows.appendAssumeCapacity(row);
    }
    for (old) |row| if (!by_id.contains(row.ID)) {
        rows.appendAssumeCapacity(try copyRow(a, row));
    };
    std.mem.sort(p.Entry, rows.items, {}, bySequence);
    return rows.items;
}

fn contentEqual(a: anytype, b: @TypeOf(a)) bool {
    switch (@typeInfo(@TypeOf(a))) {
        .pointer => |ptr| {
            if (a.len != b.len) return false;
            if (a.len == 0 or a.ptr == b.ptr) return true;
            if (ptr.child == u8) return same(a, b);
            for (a, b) |x, y| if (!contentEqual(x, y)) return false;
        },
        .optional => return if (a) |x| b != null and contentEqual(x, b.?) else b == null,
        .@"struct" => |info| {
            if (@hasField(@TypeOf(a), "map")) {
                if (a.map.count() != b.map.count()) return false;
                var it = a.map.iterator();
                while (it.next()) |e| if (!contentEqual(e.value_ptr.*, b.map.get(e.key_ptr.*) orelse return false)) return false;
            } else inline for (info.field_names) |name| {
                if (!contentEqual(@field(a, name), @field(b, name))) return false;
            }
        },
        else => return std.meta.eql(a, b),
    }
    return true;
}

fn equalItems(a: anytype, b: @TypeOf(a)) bool {
    const Items = @typeInfo(@TypeOf(a)).optional.child;
    const left: Items = a orelse &.{};
    return contentEqual(left, b orelse &.{});
}

fn active(state: []const u8) bool {
    inline for (.{ "dispatching", "running", "cancelling" }) |s| if (same(state, s)) return true;
    return false;
}

/// One recently viewed live turn can be shown immediately on return. Move the
/// owned rows, never pointers into the global snapshot (including its Runs).
/// The new selection always requests a full page before accepting more deltas.
const LiveTimeline = struct {
    active_project: []const u8 = "",
    active_thread: []const u8 = "",
    run_id: []const u8 = "", // borrowed from the last owned row
    epoch: i64 = 0,
    timeline_rows: std.ArrayList(p.Entry) = .empty,
    timeline_agent_count: usize = 0,
    timeline_index: std.StringHashMapUnmanaged(usize) = .empty,
    timeline_arena: std.heap.ArenaAllocator,
    tail_arena: std.heap.ArenaAllocator,
    tail_in_tail_arena: bool = false,
    timeline_stale_bytes: usize = 0,
    has_older: bool = false,

    fn exchange(saved: *LiveTimeline, store: *AppStore) void {
        inline for (.{ "active_project", "active_thread", "timeline_rows", "timeline_agent_count", "timeline_index", "timeline_arena", "tail_arena", "tail_in_tail_arena", "timeline_stale_bytes", "has_older" }) |name| {
            std.mem.swap(@FieldType(LiveTimeline, name), &@field(saved, name), &@field(store, name));
        }
    }

    fn deinit(saved: *LiveTimeline, a: Allocator) void {
        a.free(saved.active_project);
        a.free(saved.active_thread);
        saved.timeline_rows.deinit(a);
        saved.timeline_index.deinit(a);
        saved.timeline_arena.deinit();
        saved.tail_arena.deinit();
    }
};

/// UI-thread owned. Workers publish immutable completions through AsyncWorker.
/// Borrowed views stay valid until the next UI mutation. The build ID is copied.
pub const AppStore = struct {
    allocator: Allocator,
    local_build: []const u8,
    active_thread: []const u8 = "",
    active_project: []const u8 = "",
    snapshot: ?Parsed(p.Snapshot) = null,
    timeline: []const p.Entry = &.{},
    has_older: bool = false,
    loading_older: bool = false,
    oldest_seq: i64 = 0,
    pending_history: ?u64 = null,
    timeline_rows: std.ArrayList(p.Entry) = .empty,
    // Both navigation bars need this on every animation frame. Update it
    // alongside the owned rows, including replacements and older pages.
    timeline_agent_count: usize = 0,
    timeline_index: std.StringHashMapUnmanaged(usize) = .empty,
    timeline_arena: std.heap.ArenaAllocator = undefined,
    tail_arena: std.heap.ArenaAllocator = undefined,
    tail_in_tail_arena: bool = false,
    timeline_stale_bytes: usize = 0,
    last_live: ?LiveTimeline = null,
    nav_markers: []const p.NavMarker = &.{},
    nav_markers_arena: std.heap.ArenaAllocator = undefined,
    refresh_nav_markers: bool = false,
    pending_nav_markers: ?u64 = null,
    active_runs: []const p.Run = &.{},
    settings: ?Parsed(p.SettingsState) = null,
    cli_capabilities: ?Parsed(p.CliTerminalCapabilities) = null,
    storage: ?Parsed(p.StorageStats) = null,
    usage: ?Parsed(p.UsageStats) = null,
    daemon: ?Parsed(p.ConnectInfo) = null,
    daemon_pid: ?u32 = null,
    info_revision: u64 = 0,
    connected: bool = false,
    explicitly_offline: bool = false,
    outdated_version: bool = false,
    refresh_storage: bool = false,
    refresh_displays: bool = false,
    finished_display_epoch: i64 = 0,
    last_error: ?anyerror = null,
    event_cursor: i64 = 0,
    timeline_cutoff: i64 = 0,
    generation: u64 = 0,
    dirty_sidebar: u64 = 0,
    dirty_chat: u64 = 0,
    // A view at exactly this revision can keep every earlier turn. Never
    // advertise a prefix across missed snapshots, prepends or reordered IDs.
    tail_delta_from: ?u64 = null,
    dirty_settings: u64 = 0,
    dirty_workspace: u64 = 0,
    dirty_any: u64 = 0,
    refresh_snapshot: bool = true,
    /// No matching timeline yet. Runs alone cannot identify an empty conversation.
    timeline_pending: bool = false,
    retry_on_poll: bool = false,
    retry_settings_on_poll: bool = false,
    refresh_settings: bool = false,
    refresh_catalog: bool = false,
    refresh_info: bool = false,
    pending_snapshot: ?u64 = null,
    on_result: ?*const fn (?*anyopaque, *const worker.Completion) void = null,
    result_context: ?*anyopaque = null,

    pub fn init(a: Allocator, local_build: []const u8) !AppStore {
        return .{
            .allocator = a,
            .local_build = try a.dupe(u8, local_build),
            .timeline_arena = std.heap.ArenaAllocator.init(a),
            .tail_arena = std.heap.ArenaAllocator.init(a),
            .nav_markers_arena = std.heap.ArenaAllocator.init(a),
        };
    }
    pub fn deinit(self: *AppStore) void {
        self.discardLastLive();
        inline for (.{ "snapshot", "settings", "cli_capabilities", "storage", "usage", "daemon" }) |f|
            if (@field(self, f)) |parsed| parsed.deinit();
        self.allocator.free(self.active_thread);
        self.allocator.free(self.active_project);
        self.allocator.free(self.local_build);
        self.timeline_rows.deinit(self.allocator);
        self.timeline_index.deinit(self.allocator);
        self.timeline_arena.deinit();
        self.tail_arena.deinit();
        self.nav_markers_arena.deinit();
    }
    fn clearNavMarkers(self: *AppStore) void {
        _ = self.nav_markers_arena.reset(.{ .retain_with_limit = 64 * 1024 });
        self.nav_markers = &.{};
    }
    fn replaceNavMarkersOwned(self: *AppStore, markers: []const p.NavMarker) !void {
        var fresh_arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer fresh_arena.deinit();
        const fa = fresh_arena.allocator();
        const owned = try copyRow(fa, markers);
        self.nav_markers_arena.deinit();
        self.nav_markers_arena = fresh_arena;
        self.nav_markers = owned;
    }
    pub fn applyNavMarkers(self: *AppStore, markers: []const p.NavMarker, thread: []const u8) !void {
        if (!same(thread, self.active_thread)) return;
        if (contentEqual(self.nav_markers, markers)) return;
        try self.replaceNavMarkersOwned(markers);
        self.mark(.{ .chat = true });
    }
    fn clearTimeline(self: *AppStore) void {
        self.timeline_rows.clearRetainingCapacity();
        self.timeline_agent_count = 0;
        self.timeline_index.clearRetainingCapacity();
        _ = self.timeline_arena.reset(.{ .retain_with_limit = 1024 * 1024 });
        _ = self.tail_arena.reset(.{ .retain_with_limit = 256 * 1024 });
        self.tail_in_tail_arena = false;
        self.timeline_stale_bytes = 0;
        self.timeline = &.{};
    }
    fn rebuildTimelineIndex(self: *AppStore) !void {
        self.timeline_index.clearRetainingCapacity();
        try self.timeline_index.ensureTotalCapacity(self.allocator, @intCast(self.timeline_rows.items.len));
        for (self.timeline_rows.items, 0..) |row, idx| {
            self.timeline_index.putAssumeCapacity(row.ID, idx);
        }
    }
    fn promoteTail(self: *AppStore) !void {
        if (!self.tail_in_tail_arena or self.timeline_rows.items.len == 0) {
            self.tail_in_tail_arena = false;
            return;
        }
        const last_idx = self.timeline_rows.items.len - 1;
        const promoted = try copyRow(self.timeline_arena.allocator(), self.timeline_rows.items[last_idx]);
        self.timeline_rows.items[last_idx] = promoted;
        try self.timeline_index.put(self.allocator, promoted.ID, last_idx);
        _ = self.tail_arena.reset(.{ .retain_with_limit = 256 * 1024 });
        self.tail_in_tail_arena = false;
    }
    fn compactTimelineArena(self: *AppStore) !void {
        var fresh_arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer fresh_arena.deinit();
        const fa = fresh_arena.allocator();
        const new_rows = try self.allocator.alloc(p.Entry, self.timeline_rows.items.len);
        defer self.allocator.free(new_rows);
        for (self.timeline_rows.items, new_rows) |row, *dst| {
            dst.* = try copyRow(fa, row);
        }
        @memcpy(self.timeline_rows.items, new_rows);
        self.timeline_arena.deinit();
        self.timeline_arena = fresh_arena;
        _ = self.tail_arena.reset(.{ .retain_with_limit = 256 * 1024 });
        self.tail_in_tail_arena = false;
        self.timeline_stale_bytes = 0;
        try self.rebuildTimelineIndex();
        self.timeline = self.timeline_rows.items;
    }
    fn replaceTimelineOwned(self: *AppStore, rows: []const p.Entry) !void {
        var fresh_arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer fresh_arena.deinit();
        const fa = fresh_arena.allocator();
        var next_rows: std.ArrayList(p.Entry) = .empty;
        errdefer next_rows.deinit(self.allocator);
        try next_rows.ensureTotalCapacity(self.allocator, rows.len);
        var agents: usize = 0;
        for (rows) |row| {
            next_rows.appendAssumeCapacity(try copyRow(fa, row));
            agents += row.agentCount();
        }
        self.timeline_rows.deinit(self.allocator);
        self.timeline_rows = next_rows;
        self.timeline_agent_count = agents;
        self.timeline_arena.deinit();
        self.timeline_arena = fresh_arena;
        _ = self.tail_arena.reset(.{ .retain_with_limit = 256 * 1024 });
        self.tail_in_tail_arena = false;
        self.timeline_stale_bytes = 0;
        try self.rebuildTimelineIndex();
        self.timeline = self.timeline_rows.items;
    }
    const Dirty = struct { sidebar: bool = false, chat: bool = false, settings: bool = false, workspace: bool = false };
    fn mark(self: *AppStore, flags: Dirty) void {
        if (flags.chat) self.tail_delta_from = null;
        self.generation += 1;
        self.dirty_any = self.generation;
        inline for (.{ "sidebar", "chat", "settings", "workspace" }) |name|
            if (@field(flags, name)) {
                @field(self, "dirty_" ++ name) = self.generation;
            };
    }
    // Match the daemon's resolveWorkspaceDirAlloc. A newly created thread may
    // not be in this snapshot yet, so do not assume it uses the project root.
    fn workspaceDir(snap: *const p.Snapshot, thread: []const u8, root: []const u8) ?[]const u8 {
        if (thread.len == 0) return root;
        for (snap.Threads orelse &.{}) |th| {
            if (same(th.ID, thread)) return if (th.Worktree.len != 0) th.Worktree else root;
        }
        return null;
    }

    pub fn sharesWorkspace(self: *const AppStore, project: []const u8, thread: []const u8) bool {
        if (project.len == 0 or !same(project, self.active_project)) return false;
        const snap = &(self.snapshot orelse return false).value;
        for (snap.Projects orelse &.{}) |proj| {
            if (!same(proj.ID, project)) continue;
            const current = workspaceDir(snap, self.active_thread, proj.Path) orelse return false;
            const next = workspaceDir(snap, thread, proj.Path) orelse return false;
            return sameWorkspacePath(current, next);
        }
        return false;
    }

    fn discardLastLive(self: *AppStore) void {
        if (self.last_live) |*saved| saved.deinit(self.allocator);
        self.last_live = null;
    }

    fn liveEpoch(self: *const AppStore, thread: []const u8, run_id: []const u8) ?i64 {
        if (run_id.len == 0) return null;
        for (self.active_runs) |run| {
            if (same(run.ThreadID, thread) and same(run.ID, run_id)) return run.Epoch;
        }
        return null;
    }

    pub fn previewEpoch(self: *const AppStore) u64 {
        if (!self.connected or self.active_thread.len == 0) return 0;
        for (self.active_runs) |run| {
            if (run.Epoch > 0 and run.Epoch != self.finished_display_epoch and
                same(run.ThreadID, self.active_thread) and same(run.State, "running")) return @intCast(run.Epoch);
        }
        return 0;
    }

    fn switchTimeline(self: *AppStore, project: []const u8, thread: []const u8) bool {
        const restore = if (self.last_live) |saved|
            same(saved.active_thread, thread) and same(saved.active_project, project) and
                self.liveEpoch(thread, saved.run_id) == saved.epoch
        else
            false;
        // Keep the hot path bounded even if the user has paged back through
        // thousands of entries or a tool has returned a very large payload.
        const last = self.timeline_rows.getLastOrNull();
        const save_epoch = if (last != null and self.timeline_rows.capacity <= 1024 and self.timeline_index.capacity() <= 2048 and
            self.timeline_arena.queryCapacity() + self.tail_arena.queryCapacity() <= 4 << 20)
            self.liveEpoch(self.active_thread, last.?.RunID)
        else
            null;
        if (!restore and save_epoch == null) return false;
        if (!restore) {
            self.discardLastLive();
            self.last_live = .{
                .timeline_arena = std.heap.ArenaAllocator.init(self.allocator),
                .tail_arena = std.heap.ArenaAllocator.init(self.allocator),
            };
        }
        self.last_live.?.exchange(self);
        if (save_epoch) |epoch| {
            self.last_live.?.run_id = last.?.RunID;
            self.last_live.?.epoch = epoch;
        } else self.discardLastLive();
        return restore;
    }

    pub fn select(self: *AppStore, project: []const u8, thread: []const u8) !void {
        if (same(self.active_project, project) and same(self.active_thread, thread)) return;
        const next_thread = try self.allocator.dupe(u8, thread);
        errdefer self.allocator.free(next_thread);
        const next_project = try self.allocator.dupe(u8, project);
        const restored = self.switchTimeline(next_project, next_thread);
        self.allocator.free(self.active_project);
        self.allocator.free(self.active_thread);
        self.active_project = next_project;
        self.active_thread = next_thread;
        if (restored) {
            self.timeline = self.timeline_rows.items;
        } else {
            self.clearTimeline();
            self.has_older = false;
        }
        self.clearNavMarkers();
        self.loading_older = false;
        self.pending_history = null;
        self.oldest_seq = if (self.timeline.len == 0) 0 else self.timeline[0].Seq;
        self.timeline_cutoff = 0;
        if (self.snapshot) |*snap| {
            snap.value.Timeline = if (restored) self.timeline else null;
            snap.value.TimelineDelta = false;
            snap.value.HasOlder = self.has_older;
            snap.value.NavMarkers = null;
        }
        // A late delta for A is still stale after A -> B -> A.
        self.pending_snapshot = null;
        self.retry_on_poll = false;
        self.refresh_snapshot = true;
        self.refresh_nav_markers = next_thread.len > 0;
        self.pending_nav_markers = null;
        self.timeline_pending = !restored and next_thread.len > 0;
        self.mark(.{ .sidebar = true, .chat = true, .workspace = true });
    }

    /// Removes a thread that the daemon deleted from the current snapshot, so its row goes at once.
    /// The snapshot that the `ThreadDeleted` event asks for confirms the removal.
    pub fn dropThread(self: *AppStore, id: []const u8) !void {
        if (self.last_live) |saved| {
            if (same(id, saved.active_thread)) self.discardLastLive();
        }
        const snap = if (self.snapshot) |*s| s else return;
        const threads = snap.value.Threads orelse return;
        const kept = try snap.arena.allocator().alloc(p.Thread, threads.len);
        var n: usize = 0;
        for (threads) |t| if (!same(t.ID, id)) {
            kept[n] = t;
            n += 1;
        };
        if (n == threads.len) return;
        snap.value.Threads = kept[0..n];
        self.mark(.{ .sidebar = true });
    }

    /// Takes ownership even when the snapshot is stale or merging fails.
    pub fn applySnapshot(self: *AppStore, parsed: Parsed(p.Snapshot), thread: []const u8) !void {
        var next = parsed;
        errdefer next.deinit();
        if (!same(thread, self.active_thread) or
            next.value.CutoffSeq < self.timeline_cutoff)
        {
            next.deinit();
            return;
        }
        const a = next.arena.allocator();
        const fresh_timeline: []const p.Entry = next.value.Timeline orelse &.{};
        const empty_delta = next.value.TimelineDelta and fresh_timeline.len == 0;
        var next_has_older = if (empty_delta or next.value.TimelineDelta) self.has_older else next.value.HasOlder;

        // First detect whether non-timeline fields or timeline changed, avoiding
        // full-history deep copy & comparison on streaming deltas.
        var timeline_changed = false;
        var fast_tail_replace = false;
        var single_tail_edit = false;
        var keep_prefix: usize = 0;
        if (empty_delta) {
            timeline_changed = false;
        } else if (next.value.TimelineDelta) {
            const floor: i64 = if (self.has_older and self.timeline_rows.items.len > 0) self.timeline_rows.items[0].Seq else 0;
            if (fresh_timeline.len == 1 and self.timeline_rows.items.len > 0 and fresh_timeline[0].ID.len > 0) {
                const row = fresh_timeline[0];
                const last = self.timeline_rows.items[self.timeline_rows.items.len - 1];
                if (row.Seq >= floor and same(last.ID, row.ID) and row.Seq >= last.Seq) {
                    fast_tail_replace = true;
                    timeline_changed = !contentEqual(last, row);
                    single_tail_edit = same(last.Kind, row.Kind) and same(last.RunID, row.RunID);
                } else if (row.Seq >= floor) {
                    if (self.timeline_index.get(row.ID)) |idx| {
                        timeline_changed = !contentEqual(self.timeline_rows.items[idx], row);
                    } else {
                        timeline_changed = true;
                        single_tail_edit = row.Seq > last.Seq and same(last.RunID, row.RunID);
                    }
                }
            } else {
                for (fresh_timeline) |row| {
                    if (row.Seq < floor) continue;
                    if (row.ID.len > 0) if (self.timeline_index.get(row.ID)) |idx| {
                        if (!contentEqual(self.timeline_rows.items[idx], row)) {
                            timeline_changed = true;
                            break;
                        }
                        continue;
                    };
                    timeline_changed = true;
                    break;
                }
            }
        } else {
            if (next.value.HasOlder and self.timeline_cutoff != 0 and fresh_timeline.len > 0) {
                while (keep_prefix < self.timeline_rows.items.len and self.timeline_rows.items[keep_prefix].Seq < fresh_timeline[0].Seq) keep_prefix += 1;
                if (keep_prefix >= self.timeline_rows.items.len or self.timeline_rows.items[keep_prefix].Seq != fresh_timeline[0].Seq) {
                    keep_prefix = 0;
                }
            }
            const current_rows: []const p.Entry = self.timeline_rows.items;
            if (keep_prefix > 0) {
                next_has_older = self.has_older;
                timeline_changed = !contentEqual(current_rows[keep_prefix..], fresh_timeline);
            } else {
                timeline_changed = !contentEqual(current_rows, fresh_timeline);
            }
        }

        const nav_markers_update: ?[]const p.NavMarker = if (!next.value.TimelineDelta) next.value.NavMarkers else null;
        const nav_markers_changed = if (nav_markers_update) |nm| !contentEqual(self.nav_markers, nm) else false;
        if (nav_markers_update != null) self.refresh_nav_markers = false;

        var dirty = Dirty{ .sidebar = true, .chat = true, .workspace = true };
        if (self.snapshot) |old| {
            const x = old.value;
            const y = next.value;
            const runs_changed = !equalItems(x.Runs, y.Runs);
            const tasks_changed = !equalItems(x.Tasks, y.Tasks);
            const threads_changed = !equalItems(x.Threads, y.Threads);
            const projects_changed = !equalItems(x.Projects, y.Projects);
            dirty.sidebar = runs_changed or tasks_changed or threads_changed or projects_changed;
            dirty.chat = self.timeline_pending or dirty.sidebar or timeline_changed or nav_markers_changed or
                !contentEqual(@as(p.Map(p.ThreadTimeline), x.ExtraTimelines orelse .{}), y.ExtraTimelines orelse .{}) or !equalItems(x.Approvals, y.Approvals) or self.has_older != next_has_older;
            dirty.workspace = runs_changed or tasks_changed or projects_changed or threads_changed or x.BrowserRevision != y.BrowserRevision;
            const run_count = count: {
                var n: usize = 0;
                if (!self.explicitly_offline) for (y.Runs orelse &.{}) |run| {
                    n += @intFromBool(active(run.State));
                };
                break :count n;
            };
            if (!dirty.chat and !dirty.workspace and run_count == self.active_runs.len) {
                self.timeline_cutoff = y.CutoffSeq;
                self.snapshot.?.value.CutoffSeq = y.CutoffSeq;
                next.deinit();
                return;
            }
            if (run_count != self.active_runs.len) {
                dirty.sidebar = true;
                dirty.chat = true;
            }
        }

        // Apply timeline mutation into AppStore's persistent arenas in O(delta).
        if (timeline_changed) {
            if (next.value.TimelineDelta) {
                const floor: i64 = if (self.has_older and self.timeline_rows.items.len > 0) self.timeline_rows.items[0].Seq else 0;
                if (fast_tail_replace) {
                    const last_idx = self.timeline_rows.items.len - 1;
                    // The previous title may be owned by the arena we reset below.
                    const previous = self.timeline_rows.items[last_idx].agentCount();
                    if (!self.tail_in_tail_arena) self.timeline_stale_bytes += self.timeline_rows.items[last_idx].Text.len + self.timeline_rows.items[last_idx].Title.len;
                    _ = self.tail_arena.reset(.{ .retain_with_limit = 256 * 1024 });
                    const owned = try copyRow(self.tail_arena.allocator(), fresh_timeline[0]);
                    self.timeline_agent_count = self.timeline_agent_count - previous + owned.agentCount();
                    self.timeline_rows.items[last_idx] = owned;
                    self.tail_in_tail_arena = true;
                } else {
                    try self.promoteTail();
                    var need_sort = false;
                    for (fresh_timeline) |row| {
                        if (row.Seq < floor) continue;
                        if (row.ID.len > 0) if (self.timeline_index.get(row.ID)) |idx| {
                            if (!contentEqual(self.timeline_rows.items[idx], row)) {
                                const old_seq = self.timeline_rows.items[idx].Seq;
                                self.timeline_stale_bytes += self.timeline_rows.items[idx].Text.len;
                                const owned = try copyRow(self.timeline_arena.allocator(), row);
                                self.timeline_agent_count = self.timeline_agent_count - self.timeline_rows.items[idx].agentCount() + owned.agentCount();
                                self.timeline_rows.items[idx] = owned;
                                if (owned.Seq != old_seq) need_sort = true;
                            }
                            continue;
                        };
                        const owned = try copyRow(self.timeline_arena.allocator(), row);
                        const new_idx = self.timeline_rows.items.len;
                        try self.timeline_rows.append(self.allocator, owned);
                        self.timeline_agent_count += owned.agentCount();
                        if (owned.ID.len > 0) try self.timeline_index.put(self.allocator, owned.ID, new_idx);
                        if (new_idx > 0 and owned.Seq < self.timeline_rows.items[new_idx - 1].Seq) need_sort = true;
                    }
                    if (need_sort) {
                        std.mem.sort(p.Entry, self.timeline_rows.items, {}, bySequence);
                        try self.rebuildTimelineIndex();
                    }
                    if (self.timeline_stale_bytes > 2 << 20) try self.compactTimelineArena();
                }
            } else if (keep_prefix > 0) {
                try self.promoteTail();
                const merged = try mergeRows(a, self.timeline_rows.items[0..keep_prefix], fresh_timeline, 0);
                try self.replaceTimelineOwned(merged);
            } else {
                try self.replaceTimelineOwned(fresh_timeline);
            }
        }
        if (nav_markers_changed) {
            try self.replaceNavMarkersOwned(nav_markers_update.?);
        }

        var runs: std.ArrayList(p.Run) = .empty;
        for (next.value.Runs orelse &.{}) |run| if (!self.explicitly_offline and active(run.State)) {
            try runs.append(a, run);
        };
        if (self.timeline_rows.items.len > 0) {
            next.value.Timeline = self.timeline_rows.items;
        } else if (empty_delta or next.value.TimelineDelta) {
            next.value.Timeline = null;
        }
        next.value.HasOlder = next_has_older;
        if (self.snapshot) |old| old.deinit();
        self.snapshot = next;
        self.timeline_pending = false;
        self.timeline_cutoff = next.value.CutoffSeq;
        self.timeline = self.timeline_rows.items;
        self.has_older = next_has_older;
        self.oldest_seq = if (self.timeline.len > 0) self.timeline[0].Seq else 0;
        self.active_runs = runs.items;
        if (self.last_live) |saved| {
            if (self.liveEpoch(saved.active_thread, saved.run_id) != saved.epoch) self.discardLastLive();
        }
        const previous = self.dirty_chat;
        self.mark(dirty);
        if (timeline_changed and single_tail_edit and !dirty.sidebar) self.tail_delta_from = previous;
    }

    pub fn applyEvent(self: *AppStore, ev: p.DaemonEvent) void {
        if (ev.seq <= self.event_cursor) return;
        self.event_cursor = ev.seq;
        if (same(ev.kind, "ComputerDisplaysChanged")) {
            if (same(ev.thread_id, self.active_thread)) self.refresh_displays = true;
            return;
        }
        if (same(ev.kind, "RunFinished") or same(ev.kind, "RunCancelling")) {
            if (self.liveEpoch(ev.thread_id, ev.run_id)) |epoch| {
                if (same(ev.thread_id, self.active_thread)) self.finished_display_epoch = epoch;
            }
        }
        // Bot messages have their own snapshot. Run and thread events still update the workbench.
        if (same(ev.kind, "BotChanged") or same(ev.kind, "BotProgress")) return;
        if (same(ev.kind, "StorageMaintained")) {
            self.refresh_storage = true;
            self.mark(.{ .settings = true });
            return;
        }
        const settings_changed = same(ev.kind, "SettingsUpdated") or same(ev.kind, "QuotaUpdated");
        const foreground = ev.thread_id.len == 0 or same(ev.thread_id, self.active_thread);
        const ws = same(ev.kind, "browser.updated") or same(ev.kind, "DAGRunUpdated") or
            (foreground and (same(ev.kind, "RunFinished") or same(ev.kind, "FileSaved") or same(ev.kind, "FileDeleted") or same(ev.kind, "TurnChanges")));
        self.refresh_snapshot = true;
        self.refresh_settings = self.refresh_settings or same(ev.kind, "SettingsUpdated");
        self.mark(.{ .sidebar = true, .chat = foreground, .settings = settings_changed, .workspace = ws });
    }

    fn setOnline(self: *AppStore, online: bool) void {
        if (!online) self.discardLastLive();
        self.explicitly_offline = !online;
        const cleared = !online and self.active_runs.len != 0;
        if (!online) {
            self.active_runs = &.{};
            self.finished_display_epoch = 0;
        }
        if (self.connected == online) {
            if (cleared) self.mark(.{ .sidebar = true, .chat = true });
            return;
        }
        self.connected = online;
        self.timeline_cutoff = 0;
        if (online) {
            self.refresh_snapshot = true;
            if (self.active_thread.len != 0) self.refresh_nav_markers = true;
            self.refresh_info = true;
            self.refresh_settings = true;
            self.refresh_catalog = true;
        } else {
            self.event_cursor = 0;
            self.pending_history = null;
            self.pending_nav_markers = null;
            self.loading_older = false;
        }
        self.mark(.{ .sidebar = true, .chat = true, .settings = true });
    }

    // The send acknowledgement can arrive before the event poll. Publish its
    // run immediately, then reconcile the timeline and queue with a snapshot.
    fn acceptSentRun(self: *AppStore, json: []const u8) !void {
        self.refresh_snapshot = true;
        const snap = if (self.snapshot) |*s| s else return;
        if (self.explicitly_offline) return;
        const a = snap.arena.allocator();
        const run = try std.json.parseFromSliceLeaky(p.Run, a, json, p.parse_options);
        if (!active(run.State) or run.ID.len == 0 or run.ThreadID.len == 0) return;
        for (snap.value.Runs orelse &.{}) |known| {
            if (same(known.ID, run.ID)) return;
        }
        for (self.active_runs) |known| {
            if (same(known.ThreadID, run.ThreadID)) return;
        }
        const runs = try a.alloc(p.Run, self.active_runs.len + 1);
        @memcpy(runs[0..self.active_runs.len], self.active_runs);
        runs[self.active_runs.len] = run;
        self.active_runs = runs;
        self.mark(.{ .sidebar = true, .chat = true });
    }

    fn superseded(self: *const AppStore, item: *const worker.Completion) bool {
        return (same(item.method, "snapshot") and self.pending_snapshot != item.ticket) or
            (same(item.method, "thread.markers") and self.pending_nav_markers != item.ticket);
    }

    pub fn consumeCompletion(self: *AppStore, item: *const worker.Completion) !void {
        if (self.superseded(item)) return;
        try self.consumeCurrent(item);
    }

    fn consumeCurrent(self: *AppStore, item: *const worker.Completion) !void {
        if (self.pending_snapshot == item.ticket) self.pending_snapshot = null;
        if (self.pending_nav_markers == item.ticket) self.pending_nav_markers = null;
        if (same(item.method, "history")) {
            if (self.pending_history != item.ticket) return;
            self.pending_history = null;
            self.loading_older = false;
        }
        switch (item.outcome) {
            .pending => unreachable,
            .connection => |err| {
                self.setOnline(err == null);
                self.last_error = err;
                if (err == null and item.recovery_poll) self.refresh_snapshot = true;
                self.retry_on_poll = false;
                self.retry_settings_on_poll = false;
            },
            .events => |batch| {
                if (!self.connected) self.last_error = null;
                self.retry_on_poll = false;
                self.retry_settings_on_poll = false;
                self.setOnline(true);
                for (batch.value orelse &.{}) |ev| self.applyEvent(ev);
            },
            .rpc => |outcome| {
                const result = try outcome;
                const was_online = self.connected;
                if (!self.explicitly_offline) self.setOnline(true);
                if (result.response.value.@"error" != null) {
                    if (same(item.method, "thread.markers") or same(item.method, "computer.displays")) return;
                    return error.RemoteError;
                }
                if (same(item.method, "thread.markers")) {
                    const parsed = try result.decode(p.ThreadMarkers, self.allocator);
                    defer parsed.deinit();
                    try self.applyNavMarkers(parsed.value.Markers orelse &.{}, parsed.value.ThreadID);
                    return;
                }
                if (same(item.method, "run.send")) return self.acceptSentRun(result.response.value.result.bytes);
                if (same(item.method, "snapshot") or same(item.method, "history")) {
                    const scope = try p.parse(p.HistoryParams, self.allocator, item.params_json);
                    defer scope.deinit();
                    if (!same(self.active_thread, scope.value.ThreadID)) return;
                    if (same(item.method, "snapshot")) {
                        try self.applySnapshot(try result.decode(p.Snapshot, self.allocator), scope.value.ThreadID);
                        if (!was_online) self.refresh_snapshot = false;
                    } else if (self.snapshot) |*snap| {
                        if (scope.value.Before != self.oldest_seq or !self.has_older) return;
                        // parse_options owns all strings. Decode directly into the
                        // timeline's arena instead of deep-copying every page twice.
                        const history = try std.json.parseFromSliceLeaky(p.History, self.timeline_arena.allocator(), result.response.value.result.bytes, p.parse_options);
                        const entries = history.Entries orelse &.{};
                        const count = for (entries, 0..) |row, i| {
                            if (row.Seq >= scope.value.Before) break i;
                        } else entries.len;
                        if (count > 0) {
                            try self.promoteTail();
                            try self.timeline_rows.insertSlice(self.allocator, 0, entries[0..count]);
                            for (entries[0..count]) |entry| self.timeline_agent_count += entry.agentCount();
                            try self.rebuildTimelineIndex();
                        }
                        self.timeline = self.timeline_rows.items;
                        snap.value.Timeline = self.timeline;
                        self.oldest_seq = if (self.timeline.len > 0) self.timeline[0].Seq else 0;
                        self.has_older = history.HasOlder and self.oldest_seq < scope.value.Before;
                        snap.value.HasOlder = self.has_older;
                        self.mark(.{ .chat = true });
                    }
                } else inline for (.{
                    .{ "ping", "daemon", p.ConnectInfo },                                  .{ "settings.get", "settings", p.SettingsState },
                    .{ "settings.save", "settings", p.SettingsState },                     .{ "usage.stats", "usage", p.UsageStats },
                    .{ "storage.stats", "storage", p.StorageStats },                       .{ "cli.config.get", "cli_capabilities", p.CliTerminalCapabilities },
                    .{ "cli.config.save", "cli_capabilities", p.CliTerminalCapabilities },
                }) |spec| {
                    if (same(item.method, spec[0])) {
                        const parsed = try result.decode(spec[2], self.allocator);
                        if (spec[2] == p.ConnectInfo) self.info_revision +%= 1;
                        if (@field(self, spec[1])) |old| {
                            const same_peer = spec[2] != p.ConnectInfo or self.daemon_pid == result.peer_pid;
                            if (same_peer and contentEqual(old.value, parsed.value)) {
                                parsed.deinit();
                                break;
                            }
                            old.deinit();
                        }
                        @field(self, spec[1]) = parsed;
                        if (spec[2] == p.ConnectInfo) {
                            self.daemon_pid = result.peer_pid;
                            self.outdated_version = isOlderBuild(parsed.value.BuildID, self.local_build);
                        }
                        self.mark(.{ .settings = true, .sidebar = spec[2] == p.ConnectInfo });
                        break;
                    }
                }
            },
        }
    }

    /// The callback can inspect every completion, including daemon error details.
    /// This method performs no daemon I/O. Refreshes run on the worker.
    pub fn drainAsyncResults(self: *AppStore, queue: *ipc.AsyncWorker) !usize {
        var count: usize = 0;
        var batch = queue.takeBatch();
        while (batch) |item| {
            batch = item.next;
            item.next = null;
            defer item.deinit();
            // A discarded reply must not reach the desktop's bootstrap cache.
            if (self.superseded(item)) continue;
            const own_snapshot = self.pending_snapshot == item.ticket;
            self.consumeCurrent(item) catch |err| {
                self.last_error = err;
                self.mark(.{});
                if (own_snapshot) {
                    self.refresh_snapshot = true;
                    self.retry_on_poll = true;
                    queue.notify_on_poll.store(true, .release);
                }
                if (same(item.method, "settings.get")) {
                    self.refresh_settings = true;
                    self.retry_settings_on_poll = true;
                    queue.notify_on_poll.store(true, .release);
                }
            };
            if (self.on_result) |cb| cb(self.result_context, item);
            count += 1;
        }
        if (self.connected and self.refresh_info) {
            _ = try queue.submit("ping", "", "null", 3000);
            self.refresh_info = false;
        }
        if (self.connected and self.refresh_settings and !self.retry_settings_on_poll) {
            _ = try queue.submit("settings.get", "", "null", 5000);
            self.refresh_settings = false;
        }
        if (self.connected and self.refresh_snapshot and !self.retry_on_poll and self.pending_snapshot == null) {
            var cursors: p.Map(i64) = .{};
            defer cursors.deinit(self.allocator);
            var params: p.ThreadParams = .{ .ThreadID = self.active_thread };
            if (self.timeline_cutoff > 0 and self.active_thread.len != 0) {
                try cursors.map.put(self.allocator, self.active_thread, self.timeline_cutoff);
                params.TimelineCursors = cursors;
                params.TimelineEventsAfter = self.timeline_cutoff;
            }
            const body = try std.json.Stringify.valueAlloc(self.allocator, params, .{ .emit_null_optional_fields = false });
            defer self.allocator.free(body);
            self.pending_snapshot = try queue.submitSelection(.snapshot, body);
            self.refresh_snapshot = false;
        }
        if (self.connected and self.refresh_nav_markers and self.pending_nav_markers == null and self.active_thread.len != 0) {
            const body = try std.json.Stringify.valueAlloc(self.allocator, p.ThreadParams{ .ThreadID = self.active_thread }, .{ .emit_null_optional_fields = false });
            defer self.allocator.free(body);
            self.pending_nav_markers = try queue.submitSelection(.@"thread.markers", body);
            self.refresh_nav_markers = false;
        }
        if (self.connected and self.refresh_catalog) {
            _ = try queue.submit("probe", "", "{\"CachedOnly\":true}", 20000);
            _ = try queue.submit("usage.stats", "", "null", 10000);
            _ = try queue.submit("providers.quotas", "", "{}", 45000);
            self.refresh_catalog = false;
        }
        return count;
    }
};

test "disconnect and reconciliation park runs and identical snapshots retain borrowed data" {
    const a = std.testing.allocator;
    var store = try AppStore.init(a, "");
    defer store.deinit();
    store.setOnline(true);
    const waiting = "{\"CutoffSeq\":1,\"Runs\":[{\"ID\":\"r\",\"State\":\"needs_reconcile\"}]}";
    try store.applySnapshot(try p.parse(p.Snapshot, a, waiting), "");
    try std.testing.expectEqual(0, store.active_runs.len);
    const rev = store.dirty_any;
    const arena = store.snapshot.?.arena;
    try store.applySnapshot(try p.parse(p.Snapshot, a, waiting), "");
    try std.testing.expectEqual(rev, store.dirty_any);
    try std.testing.expectEqual(arena, store.snapshot.?.arena);
    const live = "{\"CutoffSeq\":2,\"Runs\":[{\"ID\":\"r\",\"State\":\"running\"}]}";
    try store.applySnapshot(try p.parse(p.Snapshot, a, live), "");
    try std.testing.expectEqual(1, store.active_runs.len);
    store.setOnline(false);
    try std.testing.expectEqual(0, store.active_runs.len);
    try store.applySnapshot(try p.parse(p.Snapshot, a, live), "");
    try std.testing.expectEqual(0, store.active_runs.len);
    store.setOnline(true);
    try store.applySnapshot(try p.parse(p.Snapshot, a, live), "");
    try std.testing.expectEqual(1, store.active_runs.len);
}

test "send acknowledgement shows active work before polling and queued sends preserve it" {
    const a = std.testing.allocator;
    var store = try AppStore.init(a, "");
    defer store.deinit();
    store.setOnline(true);
    try store.applySnapshot(try p.parse(p.Snapshot, a, "{}"), "");
    store.refresh_snapshot = false;
    const rev = store.dirty_chat;
    const sent = "{\"ID\":\"r\",\"ThreadID\":\"t\",\"State\":\"running\"}";
    try store.acceptSentRun(sent);
    try std.testing.expect(store.refresh_snapshot and store.dirty_chat != rev);
    try store.acceptSentRun("{\"ID\":\"q\",\"ThreadID\":\"t\",\"State\":\"queued\"}");
    try std.testing.expectEqual(1, store.active_runs.len);
    try std.testing.expectEqualStrings("r", store.active_runs[0].ID);
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":2,"Runs":[{"ID":"r","ThreadID":"t","State":"completed"}]}
    ), "");
    try store.acceptSentRun(sent);
    try std.testing.expectEqual(0, store.active_runs.len);
}

test "display changes coalesce without invalidating the timeline or replaying old events" {
    var store = try AppStore.init(std.testing.allocator, "");
    defer store.deinit();
    try store.select("p", "active");
    store.setOnline(true);
    store.active_runs = &.{.{ .ThreadID = "active", .ID = "r", .State = "running", .Epoch = 6 }};
    try std.testing.expectEqual(6, store.previewEpoch());
    store.refresh_snapshot = false;
    store.applyEvent(.{ .seq = 14, .kind = "ComputerDisplaysChanged", .thread_id = "other" });
    try std.testing.expect(!store.refresh_displays);
    const ev: p.DaemonEvent = .{ .seq = 15, .kind = "ComputerDisplaysChanged", .thread_id = "active" };
    store.applyEvent(ev);
    try std.testing.expect(store.refresh_displays and !store.refresh_snapshot);
    store.refresh_displays = false;
    store.applyEvent(ev);
    try std.testing.expect(!store.refresh_displays);
    try store.select("p", "other");
    try std.testing.expectEqual(0, store.previewEpoch());
    try store.select("p", "active");
    try std.testing.expectEqual(6, store.previewEpoch());
    store.applyEvent(.{ .seq = 16, .kind = "RunFinished", .thread_id = "active", .run_id = "r" });
    try std.testing.expectEqual(0, store.previewEpoch());
    store.active_runs = &.{.{ .ThreadID = "active", .ID = "next", .State = "running", .Epoch = 7 }};
    try std.testing.expectEqual(7, store.previewEpoch());
    store.setOnline(false);
    try std.testing.expectEqual(0, store.previewEpoch());
}

test "a healthy ping during an event outage requests fresh state without dropping active work" {
    const a = std.testing.allocator;
    var store = try AppStore.init(a, "");
    defer store.deinit();
    store.setOnline(true);
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":7,"Runs":[{"ID":"running-job","State":"running"}]}
    ), "");
    store.refresh_snapshot = false;
    store.retry_on_poll = true;
    try store.consumeCompletion(&.{
        .allocator = a,
        .outcome = .{ .connection = null },
        .recovery_poll = true,
    });
    try std.testing.expect(store.connected and store.refresh_snapshot and !store.retry_on_poll);
    try std.testing.expectEqual(7, store.timeline_cutoff);
    try std.testing.expectEqual(1, store.active_runs.len);
}

test "empty timeline delta advances the cursor without dirtying panes or losing retained rows" {
    const a = std.testing.allocator;
    var store = try AppStore.init(a, "");
    defer store.deinit();
    try store.applySnapshot(try p.parse(p.Snapshot, a, "{\"CutoffSeq\":1,\"Timeline\":[{\"ID\":\"a\",\"Seq\":1}]}"), "");
    const previous = store.snapshot.?.arena;
    const rev = store.dirty_any;
    try store.applySnapshot(try p.parse(p.Snapshot, a, "{\"CutoffSeq\":2,\"Threads\":[],\"Runs\":[],\"TimelineDelta\":true}"), "");
    try std.testing.expectEqual(rev, store.dirty_any);
    try std.testing.expectEqual(previous, store.snapshot.?.arena);
    try std.testing.expectEqual(2, store.timeline_cutoff);
    try store.applySnapshot(try p.parse(p.Snapshot, a, "{\"CutoffSeq\":3,\"BrowserRevision\":1,\"TimelineDelta\":true}"), "");
    try std.testing.expectEqual(rev, store.dirty_chat);
    try std.testing.expectEqual(rev, store.dirty_sidebar);
    try std.testing.expect(store.dirty_workspace > rev);
    try std.testing.expectEqualStrings("a", store.timeline[0].ID);
}

test "agent event count follows full snapshots, in-place edits, appends and thread changes" {
    const a = std.testing.allocator;
    var store = try AppStore.init(a, "");
    defer store.deinit();
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":2,"Timeline":[{"ID":"a","Seq":1,"Kind":"tool","Title":"spawn_agent"},{"ID":"b","Seq":2,"Kind":"input","Title":"send_message"}]}
    ), "");
    try std.testing.expectEqual(1, store.timeline_agent_count);
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":3,"TimelineDelta":true,"Timeline":[{"ID":"b","Seq":2,"Kind":"tool","Title":"Collab:Send_Message"}]}
    ), "");
    // A tool matching both agent and peer criteria still counts only once.
    try std.testing.expectEqual(2, store.timeline_agent_count);
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":4,"TimelineDelta":true,"Timeline":[{"ID":"b","Seq":2,"Kind":"tool","Title":"read"}]}
    ), "");
    try std.testing.expectEqual(1, store.timeline_agent_count);
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":5,"TimelineDelta":true,"Timeline":[{"ID":"a","Seq":1,"Kind":"assistant"},{"ID":"d","Seq":4,"Kind":"peer"},{"ID":"c","Seq":3,"Kind":"subagent"}]}
    ), "");
    try std.testing.expectEqual(2, store.timeline_agent_count);
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":6,"Timeline":[{"ID":"e","Seq":5,"Kind":"handoff"}]}
    ), "");
    try std.testing.expectEqual(1, store.timeline_agent_count);
    try store.select("project", "another");
    try std.testing.expectEqual(0, store.timeline_agent_count);
}

test "streaming tail deltas update in O(delta) without copying or invalidating earlier history rows" {
    const a = std.testing.allocator;
    var store = try AppStore.init(a, "");
    defer store.deinit();
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":2,"Timeline":[{"ID":"old","Seq":1,"Kind":"input","Text":"retained history"},{"ID":"tail","Seq":2,"Kind":"reasoning","Text":"step 1"}]}
    ), "");
    const old_text_ptr = store.timeline[0].Text.ptr;

    // 50 streaming deltas on the tail row must never copy or relocate earlier rows.
    for (0..50) |i| {
        const json = try std.fmt.allocPrint(a, "{{\"CutoffSeq\":{d},\"TimelineDelta\":true,\"Timeline\":[{{\"ID\":\"tail\",\"Seq\":2,\"Kind\":\"reasoning\",\"Text\":\"step 1 chunk {d}\"}}]}}", .{ 3 + i, i });
        defer a.free(json);
        try store.applySnapshot(try p.parse(p.Snapshot, a, json), "");
        try std.testing.expectEqual(old_text_ptr, store.timeline[0].Text.ptr);
        try std.testing.expectEqual(@as(usize, 2), store.timeline.len);
    }
    try std.testing.expectEqualStrings("step 1 chunk 49", store.timeline[1].Text);

    // Appending a new row promotes the finished tail cleanly and preserves both rows.
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":60,"TimelineDelta":true,"Timeline":[{"ID":"reply","Seq":3,"Kind":"assistant","Text":"done"}]}
    ), "");
    try std.testing.expectEqual(@as(usize, 3), store.timeline.len);
    try std.testing.expectEqual(old_text_ptr, store.timeline[0].Text.ptr);
    try std.testing.expectEqualStrings("step 1 chunk 49", store.timeline[1].Text);
    try std.testing.expectEqualStrings("done", store.timeline[2].Text);
}

test "returning to a live turn retains owned streaming rows but never replays an obsolete queue or run" {
    const a = std.testing.allocator;
    var store = try AppStore.init(a, "");
    defer store.deinit();
    store.setOnline(true);
    const runs =
        \\"Runs":[{"ThreadID":"a","ID":"ra","State":"running","Epoch":7},{"ThreadID":"b","ID":"rb","State":"running"}]
    ;
    try store.select("p", "a");
    try store.applySnapshot(try p.parse(p.Snapshot, a, "{" ++ runs ++
        \\,"CutoffSeq":1,"HasOlder":true,"Timeline":[{"Seq":10,"ID":"msg","RunID":"ra","Text":"first"}]}
    ), "a");
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"Runs":[{"ThreadID":"a","ID":"ra","State":"running","Epoch":7},{"ThreadID":"a","ID":"old","State":"queued"}],
        \\"CutoffSeq":2,"TimelineDelta":true,"Timeline":[{"Seq":10,"ID":"msg","RunID":"ra","Text":"updated"}]}
    ), "a");
    try std.testing.expect(store.tail_in_tail_arena);
    try store.select("p", "b");
    try store.applySnapshot(try p.parse(p.Snapshot, a, "{" ++ runs ++
        \\,"CutoffSeq":3,"Timeline":[{"Seq":1,"ID":"other","RunID":"rb","Text":"B"}]}
    ), "b");
    try store.select("p", "a");
    try std.testing.expect(!store.timeline_pending and store.refresh_snapshot and store.timeline_cutoff == 0);
    try std.testing.expect(store.has_older and store.oldest_seq == 10);
    try std.testing.expectEqualStrings("updated", store.timeline[0].Text);
    try std.testing.expectEqual(2, store.snapshot.?.value.Runs.?.len);
    try store.applySnapshot(try p.parse(p.Snapshot, a, "{" ++ runs ++
        \\,"CutoffSeq":4,"Timeline":[{"Seq":10,"ID":"msg","RunID":"ra","Text":"newest"}]}
    ), "a");
    try store.select("p", "b");
    try std.testing.expectEqualStrings("B", store.timeline[0].Text);
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":5,"Runs":[{"ThreadID":"a","ID":"ra","State":"running","Epoch":8}]}
    ), "b");
    try store.select("p", "a");
    try std.testing.expect(store.timeline_pending and store.timeline.len == 0);
}

test "a late delta from before A to B to A cannot complete the new selection" {
    const a = std.testing.allocator;
    var store = try AppStore.init(a, "");
    defer store.deinit();
    try store.select("p", "a");
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":2,"Timeline":[{"ID":"a1","Seq":1}]}
    ), "a");
    store.pending_snapshot = 21;
    try store.select("p", "b");
    try store.select("p", "a");
    try std.testing.expect(store.pending_snapshot == null and store.refresh_snapshot);
    store.pending_snapshot = 22;
    const late = try ipc.framing.decodeResponse(a,
        \\{"request_id":"late","version":1,"result":{"CutoffSeq":4,"TimelineDelta":true,"Timeline":[{"ID":"a2","Seq":2}]}}
    , "late");
    defer late.deinit();
    try store.consumeCompletion(&.{
        .allocator = a,
        .ticket = 21,
        .method = "snapshot",
        .params_json = "{\"ThreadID\":\"a\",\"TimelineEventsAfter\":2}",
        .outcome = .{ .rpc = late },
    });
    try std.testing.expect(store.pending_snapshot == 22 and store.timeline_pending);
    try std.testing.expectEqual(0, store.timeline.len);
    try std.testing.expectEqual(0, store.timeline_cutoff);
}

test "the first empty timeline completes a thread switch even when global runs are identical" {
    const a = std.testing.allocator;
    var store = try AppStore.init(a, "");
    defer store.deinit();
    const json =
        \\{"CutoffSeq":2,"Timeline":[],"Runs":[{"ID":"q","ThreadID":"b","State":"queued"}]}
    ;
    try store.applySnapshot(try p.parse(p.Snapshot, a, json), "");
    try store.select("p", "b");
    const pending = store.dirty_chat;
    try store.applySnapshot(try p.parse(p.Snapshot, a, json), "b");
    try std.testing.expect(!store.timeline_pending);
    try std.testing.expect(store.dirty_chat != pending and store.dirty_any != pending);
    try std.testing.expectEqual(1, store.snapshot.?.value.Runs.?.len);
}

test "nav markers hydrate before snapshot, survive streaming deltas, and clear on thread switch" {
    const a = std.testing.allocator;
    var store = try AppStore.init(a, "");
    defer store.deinit();
    try store.select("p1", "t1");
    try std.testing.expect(store.timeline_pending);
    try std.testing.expect(store.refresh_nav_markers);

    const early = [_]p.NavMarker{
        .{ .ID = "m1", .Seq = 1, .Kind = "input", .Title = "First prompt", .Preview = "Detail 1" },
        .{ .ID = "m2", .Seq = 50, .Kind = "steer", .Title = "Steer turn" },
    };
    try store.applyNavMarkers(&early, "t1");
    try std.testing.expectEqual(@as(usize, 2), store.nav_markers.len);
    try std.testing.expectEqualStrings("First prompt", store.nav_markers[0].Title);
    try std.testing.expect(store.timeline_pending);

    // Full snapshot with NavMarkers replaces and clears pending flag.
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":60,"HasOlder":true,"Timeline":[{"ID":"m2","Seq":50,"Kind":"steer","Text":"Steer turn"}],"NavMarkers":[{"ID":"m1","Seq":1,"Kind":"input","Title":"First prompt","Preview":"Detail 1"},{"ID":"m2","Seq":50,"Kind":"steer","Title":"Steer turn"}]}
    ), "t1");
    try std.testing.expect(!store.timeline_pending);
    try std.testing.expect(!store.refresh_nav_markers);
    try std.testing.expectEqual(@as(usize, 2), store.nav_markers.len);

    // Streaming deltas without NavMarkers retain existing markers.
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":61,"TimelineDelta":true,"Timeline":[{"ID":"a1","Seq":51,"Kind":"assistant","Text":"hi"}]}
    ), "t1");
    try std.testing.expectEqual(@as(usize, 2), store.nav_markers.len);

    // Switching threads clears nav markers and marks refresh_nav_markers for the new thread.
    try store.select("p1", "t2");
    try std.testing.expectEqual(@as(usize, 0), store.nav_markers.len);
    try std.testing.expect(store.refresh_nav_markers);
}
