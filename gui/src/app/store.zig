const std = @import("std");
const ipc = @import("ipc_client.zig");
const worker = @import("worker.zig");
const HistoryCache = @import("history.zig").Cache;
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
pub fn copyRow(a: Allocator, value: anytype) Allocator.Error!@TypeOf(value) {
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
            if (@hasField(T, "map")) {
                var result: T = .{};
                try result.map.ensureTotalCapacity(a, value.map.count());
                for (value.map.keys(), value.map.values()) |key, item| {
                    result.map.putAssumeCapacity(try a.dupe(u8, key), try copyRow(a, item));
                }
                break :blk result;
            }
            var result: T = undefined;
            inline for (info.field_names) |name| @field(result, name) = try copyRow(a, @field(value, name));
            break :blk result;
        },
        else => value,
    };
}

/// Arena growth reserves spare space proportional to the largest request.
/// A multi-MiB message should neither pay that premium nor inflate the next
/// chunk of small metadata. Keep its exact allocation on the same lifetime
/// as the rows, including when exchanging a cached live timeline.
pub const EntryArena = struct {
    const Large = struct { bytes: []const u8, next: ?*Large };
    pub const large_threshold = 64 << 10;
    small: std.heap.ArenaAllocator,
    large: ?*Large = null,
    large_bytes: usize = 0,

    pub fn init(a: Allocator) EntryArena {
        return .{ .small = .init(a) };
    }

    pub fn deinit(self: *EntryArena) void {
        var next = self.large;
        while (next) |item| : (next = item.next) self.small.child_allocator.free(item.bytes);
        self.small.deinit();
        self.* = undefined;
    }

    fn clear(self: *EntryArena) void {
        const a = self.small.child_allocator;
        self.deinit();
        self.* = .init(a);
    }

    pub fn queryCapacity(self: *const EntryArena) usize {
        return self.small.queryCapacity() + self.large_bytes;
    }

    pub fn dupe(self: *EntryArena, bytes: []const u8) ![]const u8 {
        if (bytes.len < large_threshold) return self.small.allocator().dupe(u8, bytes);
        const owned = try self.small.child_allocator.dupe(u8, bytes);
        errdefer self.small.child_allocator.free(owned);
        try self.takeLarge(owned);
        return owned;
    }

    /// Takes an exact child allocation on success only.
    pub fn takeLarge(self: *EntryArena, bytes: []u8) !void {
        std.debug.assert(bytes.len >= large_threshold);
        const item = try self.small.allocator().create(Large);
        item.* = .{ .bytes = bytes, .next = self.large };
        self.large = item;
        self.large_bytes += bytes.len;
    }

    fn copy(self: *EntryArena, row: p.Entry) !p.Entry {
        var result: p.Entry = undefined;
        inline for (@typeInfo(p.Entry).@"struct".field_names) |name| {
            const value = @field(row, name);
            @field(result, name) = if (comptime @TypeOf(value) == []const u8)
                try self.dupe(value)
            else
                try copyRow(self.small.allocator(), value);
        }
        return result;
    }
};

test "large entry fields have exact storage and follow the moved arena" {
    const t = std.testing;
    const a = t.allocator;
    const text = try a.alloc(u8, 1 << 20);
    defer a.free(text);
    @memset(text, 'v');
    var arena = EntryArena.init(a);
    defer arena.deinit();
    const row = try arena.copy(.{ .ID = "a", .Text = text, .OutputTail = text[0 .. 64 << 10] });
    try t.expectEqual(text.len + (64 << 10), arena.large_bytes);
    try t.expect(arena.queryCapacity() < arena.large_bytes + 4096);
    @memset(text, 'x');
    var moved = EntryArena.init(a);
    defer moved.deinit();
    std.mem.swap(EntryArena, &moved, &arena);
    arena.clear();
    try t.expectEqualStrings("a", row.ID);
    try t.expect(std.mem.allEqual(u8, row.Text, 'v') and std.mem.allEqual(u8, row.OutputTail, 'v'));
    moved.clear();
    try t.expectEqual(0, moved.queryCapacity());
}

// Match the allocations made by copyRow. An in-flight tool often changes
// OutputTail while Text is empty. Nested replies and attachments also own data.
fn rowPayloadBytes(value: anytype) usize {
    return switch (@typeInfo(@TypeOf(value))) {
        .pointer => |ptr| blk: {
            var bytes = value.len * @sizeOf(ptr.child);
            if (ptr.child != u8) for (value) |item| {
                bytes += rowPayloadBytes(item);
            };
            break :blk bytes;
        },
        .optional => if (value) |v| rowPayloadBytes(v) else 0,
        .@"struct" => |info| blk: {
            var bytes: usize = 0;
            inline for (info.field_names) |name| bytes += rowPayloadBytes(@field(value, name));
            break :blk bytes;
        },
        else => 0,
    };
}

fn bySequence(_: void, a: p.Entry, b: p.Entry) bool {
    return a.Seq < b.Seq;
}

// Both sources stay alive until replaceTimelineOwned has copied the merged rows.
fn mergeRows(a: Allocator, old: []const p.Entry, fresh: []const p.Entry) ![]const p.Entry {
    var by_id: std.StringHashMapUnmanaged(void) = .empty;
    var rows: std.ArrayList(p.Entry) = .empty;
    try rows.ensureTotalCapacityPrecise(a, old.len + fresh.len);
    try by_id.ensureTotalCapacity(a, @intCast(fresh.len));
    for (fresh) |row| {
        by_id.putAssumeCapacity(row.ID, {});
        rows.appendAssumeCapacity(row);
    }
    for (old) |row| if (!by_id.contains(row.ID)) {
        rows.appendAssumeCapacity(row);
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

/// Keep recently viewed conversations for immediate return. Move the
/// owned rows, never pointers into the global snapshot (including its Runs).
/// The new selection always requests a full page before accepting more deltas.
const CachedTimeline = struct {
    const Revision = union(enum) {
        live: struct { run_id: []const u8, epoch: i64 },
        idle: u64,

        fn current(rev: Revision, store: *const AppStore, project: []const u8, thread: []const u8) bool {
            return switch (rev) {
                .live => |r| store.liveEpoch(thread, r.run_id) == r.epoch,
                .idle => |stamp| store.idleStamp(project, thread) == stamp,
            };
        }
    };
    active_project: []const u8 = "",
    active_thread: []const u8 = "",
    revision: Revision,
    timeline_rows: std.ArrayList(p.Entry) = .empty,
    timeline_agent_count: usize = 0,
    timeline_index: std.StringHashMapUnmanaged(usize) = .empty,
    timeline_arena: EntryArena,
    edit_arena: EntryArena,
    edit_index: ?usize = null,
    timeline_stale_bytes: usize = 0,
    has_older: bool = false,
    history_cache: ?*HistoryCache = null,

    fn bytes(saved: *const CachedTimeline) usize {
        return saved.timeline_arena.queryCapacity() + saved.edit_arena.queryCapacity() +
            saved.timeline_rows.capacity * @sizeOf(p.Entry) +
            @as(usize, saved.timeline_index.capacity()) * (@sizeOf([]const u8) + @sizeOf(usize) + 1) +
            saved.active_project.len + saved.active_thread.len;
    }

    fn current(saved: *const CachedTimeline, store: *const AppStore) bool {
        return saved.revision.current(store, saved.active_project, saved.active_thread);
    }

    fn exchange(saved: *CachedTimeline, store: *AppStore) void {
        std.mem.swap(?*HistoryCache, &saved.history_cache, &store.history_cache);
        inline for (.{ "active_project", "active_thread", "timeline_rows", "timeline_agent_count", "timeline_index", "timeline_arena", "edit_arena", "edit_index", "timeline_stale_bytes", "has_older" }) |name| {
            std.mem.swap(@FieldType(CachedTimeline, name), &@field(saved, name), &@field(store, name));
        }
    }

    fn deinit(saved: *CachedTimeline, a: Allocator) void {
        if (saved.history_cache) |prefix| prefix.release();
        a.free(saved.active_project);
        a.free(saved.active_thread);
        saved.timeline_rows.deinit(a);
        saved.timeline_index.deinit(a);
        saved.timeline_arena.deinit();
        saved.edit_arena.deinit();
    }
};

/// Separate from recent_timelines so speculation cannot evict a visited
/// conversation or its decoded history. Own all keys across snapshot swaps.
const TimelinePreview = struct {
    project: []const u8,
    thread: []const u8,
    revision: CachedTimeline.Revision,
    ticket: u64,
    page: ?worker.PreviewPage = null,
    live_retry: enum { waiting, ready, spent } = .waiting,

    // A run can be visible before its first entry is committed. Remember
    // updates racing the read too, but never poll on each streamed token.
    fn noteEntry(preview: *TimelinePreview, ev: p.DaemonEvent) void {
        if (preview.revision != .live or preview.page != null or preview.live_retry != .waiting) return;
        const live = preview.revision.live;
        if (!same(ev.thread_id, preview.thread) or (ev.run_id.len != 0 and !same(ev.run_id, live.run_id))) return;
        if (ev.execution_epoch != 0 and live.epoch != 0 and ev.execution_epoch != live.epoch) return;
        preview.live_retry = .ready;
    }

    fn deinit(preview: TimelinePreview, a: Allocator) void {
        a.free(preview.project);
        a.free(preview.thread);
        if (preview.revision == .live) a.free(preview.revision.live.run_id);
        if (preview.page) |page| page.deinit();
    }
};

/// UI-thread owned. Workers publish immutable completions through AsyncWorker.
/// Borrowed views stay valid until the next UI mutation. The build ID is copied.
pub const AppStore = struct {
    pub const DetailKey = @import("history.zig").Details.Key;

    allocator: Allocator,
    local_build: []const u8,
    active_thread: []const u8 = "",
    active_project: []const u8 = "",
    snapshot: ?Parsed(p.Snapshot) = null,
    timeline: []const p.Entry = &.{},
    has_older: bool = false,
    loading_older: bool = false,
    oldest_seq: i64 = 0,
    // Only the selected chat sees the prefix. Snapshots and event cursors
    // always operate on the live tail.
    history_cache: ?*HistoryCache = null,
    pending_history: ?u64 = null,
    pending_history_edits: HistoryCache.Edits = .{},
    history_failed: bool = false,
    history_version: u64 = 0,
    details: @import("history.zig").Details = .{},
    history_requested: bool = false,
    timeline_rows: std.ArrayList(p.Entry) = .empty,
    // Both navigation bars need this on every animation frame. Update it
    // alongside the owned rows, including replacements and older pages.
    timeline_agent_count: usize = 0,
    timeline_index: std.StringHashMapUnmanaged(usize) = .empty,
    timeline_arena: EntryArena = undefined,
    edit_arena: EntryArena = undefined,
    edit_index: ?usize = null,
    timeline_stale_bytes: usize = 0,
    // Only complete idle histories can accompany their own tail.
    recent_timelines: [3]?CachedTimeline = @splat(null),
    previews: std.ArrayList(TimelinePreview) = .empty,
    pending_preview: ?u64 = null,
    restored_idle: ?u64 = null,
    // The active run list can lag the event stream. Do not put a retired
    // foreground page back into the cache while its replacement is in flight.
    preview_after: i64 = 0,
    selection_generation: u64 = 0,
    nav_markers: []const p.NavMarker = &.{},
    nav_markers_arena: std.heap.ArenaAllocator = undefined,
    refresh_nav_markers: bool = false,
    pending_nav_markers: ?u64 = null,
    // Per-domain arenas for IPC v2 `RawSegments` incremental snapshots.
    // Untouched domains keep their existing arena and skip JSON parse + diff.
    domain_projects: ?Parsed(?[]const p.Project) = null,
    domain_threads: ?Parsed(?[]const p.Thread) = null,
    domain_runs: ?Parsed(?[]const p.Run) = null,
    domain_approvals: ?Parsed(?[]const p.Approval) = null,
    domain_tasks: ?Parsed(?[]const p.Task) = null,
    snapshot_is_v2: bool = false,
    /// The displayed tail came from the startup cache or a sidebar preview.
    /// Seed it without arrival animations and await the authoritative snapshot.
    bootstrap_hydrated: bool = false,
    known_revs: [6]u64 = @splat(0),
    active_runs_buf: std.ArrayList(p.Run) = .empty,
    sent_run_arena: std.heap.ArenaAllocator = undefined,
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
            .timeline_arena = .init(a),
            .edit_arena = .init(a),
            .nav_markers_arena = std.heap.ArenaAllocator.init(a),
            .sent_run_arena = std.heap.ArenaAllocator.init(a),
        };
    }
    fn clearV2Domains(self: *AppStore) void {
        inline for (.{ "domain_projects", "domain_threads", "domain_runs", "domain_approvals", "domain_tasks" }) |f| {
            if (@field(self, f)) |parsed| parsed.deinit();
            @field(self, f) = null;
        }
        self.known_revs = @splat(0);
        self.snapshot_is_v2 = false;
    }
    fn activeRunCount(self: *const AppStore, runs: []const p.Run) usize {
        if (self.explicitly_offline) return 0;
        var count: usize = 0;
        for (runs) |run| count += @intFromBool(active(run.State));
        return count;
    }
    fn reserveActiveRuns(self: *AppStore, count: usize) !void {
        try self.active_runs_buf.ensureTotalCapacity(self.allocator, count);
        // A timeline allocation can still fail before the new runs commit.
        self.active_runs = self.active_runs_buf.items;
    }
    fn rebuildActiveRuns(self: *AppStore, runs: []const p.Run) void {
        self.active_runs_buf.clearRetainingCapacity();
        if (!self.explicitly_offline) {
            for (runs) |run| {
                if (active(run.State)) self.active_runs_buf.appendAssumeCapacity(run);
            }
        }
        self.active_runs = self.active_runs_buf.items;
    }
    fn initSnapshotHolder(self: *AppStore) !Parsed(p.Snapshot) {
        const arena = try self.allocator.create(std.heap.ArenaAllocator);
        errdefer self.allocator.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(self.allocator);
        return .{ .arena = arena, .value = .{} };
    }
    pub fn deinit(self: *AppStore) void {
        self.clearRecentTimelines();
        self.details.clear(self.allocator);
        self.resetHistoryCache();
        inline for (.{ "snapshot", "settings", "cli_capabilities", "storage", "usage", "daemon" }) |f|
            if (@field(self, f)) |parsed| parsed.deinit();
        self.clearV2Domains();
        self.active_runs_buf.deinit(self.allocator);
        self.sent_run_arena.deinit();
        self.allocator.free(self.active_thread);
        self.allocator.free(self.active_project);
        self.allocator.free(self.local_build);
        self.timeline_rows.deinit(self.allocator);
        self.timeline_index.deinit(self.allocator);
        self.timeline_arena.deinit();
        self.edit_arena.deinit();
        self.nav_markers_arena.deinit();
    }
    fn resetHistoryCache(self: *AppStore) void {
        if (self.history_cache != null or self.history_failed) self.mark(.{ .chat = true });
        if (self.history_cache) |cache| cache.release();
        self.history_cache = null;
        self.clearHistoryRequest();
    }

    fn clearHistoryRequest(self: *AppStore) void {
        self.pending_history_edits.clear(self.allocator);
        self.history_requested = false;
        self.history_failed = false;
        self.pending_history = null;
        self.loading_older = false;
    }

    fn startHistory(self: *AppStore, queue: *ipc.AsyncWorker) void {
        if (!self.connected or self.history_requested or self.snapshot == null or
            self.bootstrap_hydrated or self.timeline_pending or !self.has_older or
            self.oldest_seq <= 0 or self.active_thread.len == 0) return;
        self.history_requested = true;
        self.history_failed = false;
        self.pending_history = queue.loadHistory(self.active_thread, self.oldest_seq) catch {
            self.history_failed = true;
            self.mark(.{ .chat = true });
            return;
        };
        self.loading_older = true;
    }

    /// Navigation waits for the same complete result as initial selection.
    /// Only an explicit retry can restart a failed read.
    pub fn requestHistory(self: *AppStore, queue: *ipc.AsyncWorker) void {
        if (self.history_failed and self.connected) {
            self.history_requested = false;
            self.mark(.{ .chat = true });
        }
        self.startHistory(queue);
    }

    fn updateTimelineFloor(self: *AppStore, has_older: bool) void {
        const previous = self.oldest_seq;
        self.has_older = has_older;
        self.oldest_seq = if (self.timeline.len > 0) self.timeline[0].Seq else 0;
        if (!has_older or previous != self.oldest_seq) self.resetHistoryCache();
        if (self.restored_idle) |stamp| {
            if (self.idleStamp(self.active_project, self.active_thread) != stamp) self.resetHistoryCache();
            self.restored_idle = null;
        }
    }

    fn updateHistory(self: *AppStore, rows: []const p.Entry, is_delta: bool) void {
        if (self.details.invalidate(self.allocator, rows, is_delta)) self.mark(.{ .chat = true });
        if (!is_delta or (self.pending_history == null and self.history_cache == null)) return;
        for (rows) |row| {
            if (row.Seq <= 0 or row.Seq >= self.oldest_seq) continue;
            // The in-flight read may predate this delta. Replay the latest
            // edit on completion instead of restarting a whole-thread read.
            if (self.pending_history != null) {
                _ = self.pending_history_edits.put(self.allocator, row) catch return self.resetHistoryCache();
            }
            if (self.history_cache) |cache| {
                if (!cache.replace(row)) return self.resetHistoryCache();
                self.mark(.{ .chat = true });
            }
        }
    }

    /// The view borrows the live tail for this frame. The prefix is already
    /// decoded in chronological order and never becomes part of a snapshot.
    pub fn historyView(self: *const AppStore, view: *AppStore) !*const AppStore {
        const cache = self.history_cache orelse return self;
        view.* = self.*;
        view.timeline = try cache.withLive(self.timeline);
        view.has_older = false;
        return view;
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
        // A full snapshot swaps in its own rows and arena. Keeping the
        // previous thread's allocation here doesn't help the next load.
        self.timeline_rows.clearAndFree(self.allocator);
        self.timeline_agent_count = 0;
        self.timeline_index.clearAndFree(self.allocator);
        self.timeline_arena.clear();
        self.clearEdit();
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
    // The index keys always live in timeline_arena. Only the latest edited
    // row can borrow a separate arena, including a tool above the last row.
    fn promoteEdit(self: *AppStore) !void {
        const idx = self.edit_index orelse return;
        const row = &self.timeline_rows.items[idx];
        row.* = try self.timeline_arena.copy(row.*);
        self.clearEdit();
    }
    fn clearEdit(self: *AppStore) void {
        self.edit_arena.clear();
        self.edit_index = null;
    }
    fn compactTimelineArena(self: *AppStore) !void {
        var fresh_arena = EntryArena.init(self.allocator);
        errdefer fresh_arena.deinit();
        const new_rows = try self.allocator.alloc(p.Entry, self.timeline_rows.items.len);
        defer self.allocator.free(new_rows);
        for (self.timeline_rows.items, new_rows) |row, *dst| {
            dst.* = try fresh_arena.copy(row);
        }
        try self.timeline_index.ensureTotalCapacity(self.allocator, @intCast(new_rows.len));
        @memcpy(self.timeline_rows.items, new_rows);
        self.timeline_arena.deinit();
        self.timeline_arena = fresh_arena;
        self.clearEdit();
        self.timeline_stale_bytes = 0;
        self.rebuildTimelineIndex() catch unreachable; // reserved before the swap
        self.timeline = self.timeline_rows.items;
    }
    fn replaceTimelineOwned(self: *AppStore, rows: []const p.Entry) !void {
        var fresh_arena = EntryArena.init(self.allocator);
        errdefer fresh_arena.deinit();
        var next_rows: std.ArrayList(p.Entry) = .empty;
        errdefer next_rows.deinit(self.allocator);
        try next_rows.ensureTotalCapacity(self.allocator, rows.len);
        var agents: usize = 0;
        for (rows) |row| {
            next_rows.appendAssumeCapacity(try fresh_arena.copy(row));
            agents += row.agentCount();
        }
        try self.timeline_index.ensureTotalCapacity(self.allocator, @intCast(next_rows.items.len));
        self.timeline_rows.deinit(self.allocator);
        self.timeline_rows = next_rows;
        self.timeline_agent_count = agents;
        self.timeline_arena.deinit();
        self.timeline_arena = fresh_arena;
        self.clearEdit();
        self.timeline_stale_bytes = 0;
        self.rebuildTimelineIndex() catch unreachable; // reserved before the swap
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
            if (same(th.ID, thread)) {
                if (th.Worktree.len != 0) return th.Worktree;
                return if (same(th.WorkspaceMode, "agenticfs")) null else root;
            }
        }
        return null;
    }

    pub fn workspacePath(self: *const AppStore, project: []const u8, thread: []const u8) ?[]const u8 {
        const snap = &(self.snapshot orelse return null).value;
        for (snap.Projects orelse &.{}) |proj| {
            if (same(proj.ID, project)) return workspaceDir(snap, thread, proj.Path);
        }
        return null;
    }

    pub fn sharesWorkspace(self: *const AppStore, project: []const u8, thread: []const u8) bool {
        if (project.len == 0 or !same(project, self.active_project)) return false;
        const current = self.workspacePath(project, self.active_thread) orelse return false;
        const next = self.workspacePath(project, thread) orelse return false;
        return sameWorkspacePath(current, next);
    }

    fn discardTimeline(self: *AppStore, slot: *?CachedTimeline) void {
        if (slot.*) |*saved| saved.deinit(self.allocator);
        slot.* = null;
    }

    fn clearRecentTimelines(self: *AppStore) void {
        for (&self.recent_timelines) |*slot| self.discardTimeline(slot);
        for (self.previews.items) |preview| preview.deinit(self.allocator);
        self.previews.clearAndFree(self.allocator);
        // Invalidating rows does not cancel the worker. Keep its ticket
        // until finishPreview drains it so the query lane stays bounded.
        self.restored_idle = null;
        self.preview_after = 1;
    }

    fn pruneRecentTimelines(self: *AppStore, sidebar_changed: bool) void {
        for (&self.recent_timelines) |*slot| {
            const saved = &(slot.* orelse continue);
            if ((sidebar_changed or saved.revision == .live) and !saved.current(self))
                self.discardTimeline(slot);
        }
        if (sidebar_changed) {
            var i = self.previews.items.len;
            while (i > 0) {
                i -= 1;
                const preview = self.previews.items[i];
                if (!preview.revision.current(self, preview.project, preview.thread))
                    self.previews.swapRemove(i).deinit(self.allocator);
            }
        }
    }

    fn invalidatePreview(self: *AppStore, thread: []const u8, run_boundary: ?i64) void {
        if (same(thread, self.active_thread)) {
            // A switch raced a new event before the confirming snapshot.
            if (self.restored_idle != null and self.history_cache != null) self.resetHistoryCache();
            self.restored_idle = null;
            if (run_boundary) |seq| self.preview_after = @max(self.preview_after, seq);
        }
        for (&self.recent_timelines) |*slot| {
            const saved = &(slot.* orelse continue);
            if ((run_boundary != null or saved.revision == .idle) and same(thread, saved.active_thread)) self.discardTimeline(slot);
        }
        for (self.previews.items, 0..) |preview, i| {
            if ((run_boundary != null or preview.revision == .idle) and same(thread, preview.thread)) {
                self.previews.swapRemove(i).deinit(self.allocator);
                break;
            }
        }
    }

    fn rememberTimeline(self: *AppStore, saved: CachedTimeline) void {
        // Bound total retained storage as well as the per-page limits.
        var carry: ?CachedTimeline = saved;
        for (&self.recent_timelines) |*slot| {
            if (carry == null) break;
            std.mem.swap(?CachedTimeline, slot, &carry);
        }
        self.discardTimeline(&carry);
        // Keep the small tail previews even if a prefix is too large.
        var history_budget: usize = 16 << 20;
        var remaining: usize = 8 << 20;
        for (&self.recent_timelines) |*slot| {
            const page = if (slot.*) |*entry| entry else continue;
            const size = page.bytes();
            if (size > remaining) {
                self.discardTimeline(slot);
                remaining = 0;
                continue;
            }
            remaining -= size;
            if (page.history_cache) |prefix| {
                if (page.revision == .idle and page.has_older) {
                    if (prefix.park(history_budget)) |used| {
                        history_budget -= used;
                        continue;
                    }
                }
                prefix.release();
                page.history_cache = null;
            }
        }
    }

    fn liveEpoch(self: *const AppStore, thread: []const u8, run_id: []const u8) ?i64 {
        if (run_id.len == 0) return null;
        for (self.active_runs) |run| {
            if (same(run.ThreadID, thread) and same(run.ID, run_id)) return run.Epoch;
        }
        return null;
    }

    // LastActiveAt lives in a replaceable snapshot arena. Keep only a
    // fingerprint, and fail closed for unknown, archived or busy threads.
    fn idleStamp(self: *const AppStore, project: []const u8, thread: []const u8) ?u64 {
        const snap = &(self.snapshot orelse return null).value;
        // A send acknowledgement can publish a new run before the next snapshot.
        for (self.active_runs) |run| {
            if (same(run.ThreadID, thread)) return null;
        }
        for (snap.Runs orelse &.{}) |run| {
            if (same(run.ThreadID, thread) and (same(run.State, "queued") or same(run.State, "needs_reconcile"))) return null;
        }
        for (snap.Threads orelse &.{}) |t| {
            if (!same(t.ID, thread)) continue;
            if (!same(t.ProjectID, project) or !t.inSessionList() or t.LastActiveAt.len == 0) return null;
            return std.hash.Wyhash.hash(@bitCast(t.Epoch), t.LastActiveAt);
        }
        return null;
    }

    pub const preview_capacity = 8;

    /// Indices are only meaningful for the sidebar revision that drew them.
    /// Advance once per completion without requesting more frames or polling.
    pub fn warmTimelines(self: *AppStore, queue: *ipc.AsyncWorker, revision: u64, indices: []const usize) void {
        if (self.pending_preview != null or indices.len == 0 or revision != self.dirty_sidebar or
            !self.connected or self.bootstrap_hydrated or self.timeline_pending or
            self.event_cursor > self.timeline_cutoff or self.refresh_snapshot) return;
        const threads = (self.snapshot orelse return).value.Threads orelse return;
        const visible = indices[0..@min(indices.len, preview_capacity)];
        next: for (visible) |index| {
            if (index >= threads.len) return;
            const thread = &threads[index];
            if (!thread.inSessionList() or thread.ID.len == 0 or same(thread.ID, self.active_thread)) continue;
            for (self.recent_timelines) |slot| {
                if (slot) |saved| if (same(saved.active_thread, thread.ID)) continue :next;
            }
            for (self.previews.items) |*preview| {
                if (!same(preview.thread, thread.ID)) continue;
                if (preview.page != null or preview.live_retry != .ready) continue :next;
                preview.live_retry = .spent;
                preview.ticket = queue.previewTimeline(preview.thread) catch return;
                self.pending_preview = preview.ticket;
                return;
            }
            const rev: CachedTimeline.Revision = for (self.active_runs) |run| {
                if (same(run.ThreadID, thread.ID) and run.ID.len != 0)
                    break .{ .live = .{ .run_id = run.ID, .epoch = run.Epoch } };
            } else .{ .idle = self.idleStamp(thread.ProjectID, thread.ID) orelse continue };
            if (self.previews.items.len == preview_capacity) {
                // Keep the intersection when the viewport moves by one row.
                outer: for (self.previews.items, 0..) |preview, i| {
                    for (visible) |ti| {
                        if (ti < threads.len and same(preview.thread, threads[ti].ID)) continue :outer;
                    }
                    self.previews.swapRemove(i).deinit(self.allocator);
                    break;
                } else return;
            }
            self.startPreview(queue, thread, rev) catch {};
            return;
        }
    }

    fn startPreview(self: *AppStore, queue: *ipc.AsyncWorker, thread: *const p.Thread, revision: CachedTimeline.Revision) !void {
        const a = self.allocator;
        try self.previews.ensureUnusedCapacity(a, 1);
        const id = try a.dupe(u8, thread.ID);
        errdefer a.free(id);
        const project = try a.dupe(u8, thread.ProjectID);
        errdefer a.free(project);
        var rev = revision;
        if (rev == .live) rev.live.run_id = try a.dupe(u8, rev.live.run_id);
        errdefer if (rev == .live) a.free(rev.live.run_id);
        const ticket = try queue.previewTimeline(id);
        self.pending_preview = ticket;
        self.previews.appendAssumeCapacity(.{ .thread = id, .project = project, .revision = rev, .ticket = ticket });
    }

    fn finishPreview(self: *AppStore, item: *worker.Completion) void {
        if (self.pending_preview != item.ticket) return;
        self.pending_preview = null;
        // Retain a miss so idle wakes cannot repeatedly request a page.
        // Only a matching entry can enable one retry during a live run.
        if (item.decoded != .preview) return;
        const page = item.decoded.preview;
        const entries = page.timeline.value.?;
        for (self.previews.items) |*preview| {
            if (preview.ticket != item.ticket) continue;
            if (!preview.revision.current(self, preview.project, preview.thread)) return;
            if (preview.revision == .live and !same(entries[entries.len - 1].RunID, preview.revision.live.run_id)) return;
            preview.page = page;
            item.decoded = .none;
            return;
        }
    }

    fn takePreview(self: *AppStore, project: []const u8, thread: []const u8) bool {
        for (self.previews.items, 0..) |entry, i| {
            if (!same(entry.thread, thread)) continue;
            var preview = self.previews.swapRemove(i);
            defer preview.deinit(self.allocator);
            const page = preview.page orelse return false;
            if (!same(project, preview.project) or !preview.revision.current(self, project, thread)) return false;
            // The history decoder owns the strings in this arena, just like
            // a v2 timeline segment. Move it only after the index succeeds.
            var parsed: ?Parsed(?[]const p.Entry) = page.timeline;
            self.adoptTimelineParsed(&parsed) catch return false;
            preview.page = null;
            self.has_older = page.has_older;
            return true;
        }
        return false;
    }

    fn cacheRevision(self: *const AppStore) ?CachedTimeline.Revision {
        if (self.timeline_cutoff < self.preview_after or self.timeline_pending or self.bootstrap_hydrated) return null;
        // Skip oversized pages even when the cache is otherwise empty.
        const last = self.timeline_rows.getLastOrNull() orelse return null;
        if (self.timeline_rows.capacity > 1024 or self.timeline_index.capacity() > 2048 or
            self.timeline_arena.queryCapacity() + self.edit_arena.queryCapacity() > 4 << 20) return null;
        if (self.liveEpoch(self.active_thread, last.RunID)) |epoch| {
            // The ID moves with the owned rows in exchange().
            return .{ .live = .{ .run_id = last.RunID, .epoch = epoch } };
        }
        if (!self.connected) return null;
        const stamp = self.idleStamp(self.active_project, self.active_thread) orelse return null;
        // Rapid back/forward can leave again before the full page arrives.
        // A restored preview stays eligible only until a relevant event.
        if (self.timeline_cutoff == 0) {
            if (self.restored_idle != stamp) return null;
        } else if (self.event_cursor > self.timeline_cutoff) return null;
        return .{ .idle = stamp };
    }

    fn switchTimeline(self: *AppStore, project: []const u8, thread: []const u8) bool {
        const revision = self.cacheRevision();
        if (self.history_cache != null and (!self.history_requested or self.pending_history != null or self.history_failed))
            self.resetHistoryCache();
        self.restored_idle = null;
        self.preview_after = 0;
        for (&self.recent_timelines) |*slot| {
            var saved = slot.* orelse continue;
            if (!same(saved.active_thread, thread) or !same(saved.active_project, project)) continue;
            slot.* = null;
            if (!saved.current(self)) {
                saved.deinit(self.allocator);
                break;
            }
            if (saved.revision == .idle) self.restored_idle = saved.revision.idle;
            saved.exchange(self);
            if (revision) |save| {
                saved.revision = save;
                self.rememberTimeline(saved);
            } else saved.deinit(self.allocator);
            return true;
        }
        var saved = CachedTimeline{
            .revision = revision orelse return false,
            .timeline_arena = .init(self.allocator),
            .edit_arena = .init(self.allocator),
        };
        saved.exchange(self);
        self.rememberTimeline(saved);
        return false;
    }

    pub fn select(self: *AppStore, project: []const u8, thread: []const u8) !void {
        if (same(self.active_project, project) and same(self.active_thread, thread)) return;
        const next_thread = try self.allocator.dupe(u8, thread);
        errdefer self.allocator.free(next_thread);
        const next_project = try self.allocator.dupe(u8, project);
        const recent = self.switchTimeline(next_project, next_thread);
        const preview = !recent and self.takePreview(next_project, next_thread);
        const restored = recent or preview;
        self.selection_generation +%= 1;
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
        self.details.clear(self.allocator);
        // Only a recent timeline exchanged its own prefix. On a preview
        // hit an uncacheable outgoing selection can still own the old one.
        if (recent and self.history_cache != null) {
            self.clearHistoryRequest();
            self.history_requested = true;
            self.history_version +%= 1;
        } else self.resetHistoryCache();
        self.oldest_seq = if (self.timeline.len == 0) 0 else self.timeline[0].Seq;
        self.timeline_cutoff = 0;
        self.bootstrap_hydrated = preview;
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
        self.invalidatePreview(id, std.math.maxInt(i64));
        const snap = if (self.snapshot) |*s| s else return;
        const threads = snap.value.Threads orelse return;
        const alloc = if (self.domain_threads) |dt| dt.arena.allocator() else snap.arena.allocator();
        const kept = try alloc.alloc(p.Thread, threads.len);
        var n: usize = 0;
        for (threads) |t| if (!same(t.ID, id)) {
            kept[n] = t;
            n += 1;
        };
        if (n == threads.len) return;
        snap.value.Threads = kept[0..n];
        self.known_revs[1] = 0;
        self.mark(.{ .sidebar = true });
    }

    const TimelinePlan = struct {
        changed: bool = false,
        edit_index: ?usize = null,
        single_tail_edit: bool = false,
        keep_prefix: usize = 0,
        next_has_older: bool = false,
    };

    fn analyzeTimeline(self: *const AppStore, fresh_timeline: []const p.Entry, is_delta: bool, incoming_has_older: bool) TimelinePlan {
        const empty_delta = is_delta and fresh_timeline.len == 0;
        var plan: TimelinePlan = .{
            .next_has_older = if (is_delta) self.has_older else incoming_has_older,
        };
        if (empty_delta) {
            plan.changed = false;
        } else if (is_delta) {
            const floor: i64 = if (self.has_older and self.timeline_rows.items.len > 0) self.timeline_rows.items[0].Seq else 0;
            if (fresh_timeline.len == 1 and self.timeline_rows.items.len > 0 and fresh_timeline[0].ID.len > 0) {
                const row = fresh_timeline[0];
                const last = self.timeline_rows.items[self.timeline_rows.items.len - 1];
                if (row.Seq >= floor and same(last.ID, row.ID) and row.Seq >= last.Seq) {
                    plan.edit_index = self.timeline_rows.items.len - 1;
                    plan.changed = !contentEqual(last, row);
                    plan.single_tail_edit = same(last.Kind, row.Kind) and same(last.RunID, row.RunID);
                } else if (row.Seq >= floor) {
                    if (self.timeline_index.get(row.ID)) |idx| {
                        const old = self.timeline_rows.items[idx];
                        plan.changed = !contentEqual(old, row);
                        if (row.Seq == old.Seq) plan.edit_index = idx;
                    } else {
                        plan.changed = true;
                        plan.single_tail_edit = row.Seq > last.Seq and same(last.RunID, row.RunID);
                    }
                }
            } else {
                for (fresh_timeline) |row| {
                    if (row.Seq < floor) continue;
                    if (row.ID.len > 0) if (self.timeline_index.get(row.ID)) |idx| {
                        if (!contentEqual(self.timeline_rows.items[idx], row)) {
                            plan.changed = true;
                            break;
                        }
                        continue;
                    };
                    plan.changed = true;
                    break;
                }
            }
        } else {
            if (incoming_has_older and self.timeline_cutoff != 0 and fresh_timeline.len > 0) {
                while (plan.keep_prefix < self.timeline_rows.items.len and self.timeline_rows.items[plan.keep_prefix].Seq < fresh_timeline[0].Seq) plan.keep_prefix += 1;
                if (plan.keep_prefix >= self.timeline_rows.items.len or self.timeline_rows.items[plan.keep_prefix].Seq != fresh_timeline[0].Seq) {
                    plan.keep_prefix = 0;
                }
            }
            const current_rows: []const p.Entry = self.timeline_rows.items;
            if (plan.keep_prefix > 0) {
                plan.next_has_older = self.has_older;
                plan.changed = !contentEqual(current_rows[plan.keep_prefix..], fresh_timeline);
            } else {
                plan.changed = !contentEqual(current_rows, fresh_timeline);
            }
        }
        return plan;
    }

    fn takeTimelineArena(parsed: *?Parsed(?[]const p.Entry)) EntryArena {
        const box = parsed.*.?.arena;
        const arena = box.*;
        arena.child_allocator.destroy(box);
        parsed.* = null;
        return .{ .small = arena };
    }

    fn adoptTimelineParsed(self: *AppStore, parsed: *?Parsed(?[]const p.Entry)) !void {
        const tl = parsed.* orelse return;
        const rows = tl.value orelse &.{};
        var next_rows: std.ArrayList(p.Entry) = .empty;
        errdefer next_rows.deinit(self.allocator);
        try next_rows.ensureTotalCapacity(self.allocator, rows.len);
        var next_index: std.StringHashMapUnmanaged(usize) = .empty;
        errdefer next_index.deinit(self.allocator);
        try next_index.ensureTotalCapacity(self.allocator, @intCast(rows.len));
        var agents: usize = 0;
        for (rows, 0..) |row, idx| {
            next_rows.appendAssumeCapacity(row);
            next_index.putAssumeCapacity(row.ID, idx);
            agents += row.agentCount();
        }
        // Infallible ownership transfer: adopt the background-decoded arena directly
        // so switching to a 240-entry thread avoids deep-copying ~1 MB of strings on the UI thread.
        const moved_arena = takeTimelineArena(parsed);
        self.timeline_rows.deinit(self.allocator);
        self.timeline_rows = next_rows;
        self.timeline_agent_count = agents;
        self.timeline_index.deinit(self.allocator);
        self.timeline_index = next_index;
        self.timeline_arena.deinit();
        self.timeline_arena = moved_arena;
        self.clearEdit();
        self.timeline_stale_bytes = 0;
        self.timeline = self.timeline_rows.items;
    }

    fn mergeDelta(self: *AppStore, rows: []const p.Entry, floor: i64) !void {
        // Stage only the delta. Both the snapshot and the visible timeline
        // borrow timeline_rows, so growing that vector must be the final
        // fallible operation. A single new entry needs no heap scratch.
        var first: [1]p.Entry = undefined;
        const staged = if (rows.len <= 1) first[0..rows.len] else try self.allocator.alloc(p.Entry, rows.len);
        defer if (rows.len > 1) self.allocator.free(staged);
        var count: usize = 0;
        var added: usize = 0;
        // A failed copy may have left unused strings in the arena. Compact
        // on the next merge, after the current allocation pressure subsides.
        errdefer self.timeline_stale_bytes = @max(self.timeline_stale_bytes, 1 << 20);
        for (rows) |row| {
            if (row.Seq < floor) continue;
            const prev = if (row.ID.len > 0) self.timeline_index.get(row.ID) else null;
            if (prev == null) added += 1;
            staged[count] = if (prev != null and contentEqual(self.timeline_rows.items[prev.?], row))
                self.timeline_rows.items[prev.?]
            else
                try self.timeline_arena.copy(row);
            count += 1;
        }
        try self.timeline_index.ensureTotalCapacity(self.allocator, @intCast(self.timeline_rows.items.len + added));
        try self.timeline_rows.ensureUnusedCapacity(self.allocator, added);
        var need_sort = false;
        for (staged[0..count]) |owned| {
            if (owned.ID.len > 0) if (self.timeline_index.get(owned.ID)) |idx| {
                const old = &self.timeline_rows.items[idx];
                if (!contentEqual(old.*, owned)) {
                    self.timeline_stale_bytes += rowPayloadBytes(old.*);
                    self.timeline_agent_count = self.timeline_agent_count - old.agentCount() + owned.agentCount();
                    if (owned.Seq != old.Seq) need_sort = true;
                    old.* = owned;
                }
                continue;
            };
            const new_idx = self.timeline_rows.items.len;
            self.timeline_rows.appendAssumeCapacity(owned);
            self.timeline_agent_count += owned.agentCount();
            if (owned.ID.len > 0) self.timeline_index.putAssumeCapacity(owned.ID, new_idx);
            if (new_idx > 0 and owned.Seq < self.timeline_rows.items[new_idx - 1].Seq) need_sort = true;
        }
        if (need_sort) {
            std.mem.sort(p.Entry, self.timeline_rows.items, {}, bySequence);
            self.rebuildTimelineIndex() catch unreachable;
        }
    }

    fn commitTimeline(self: *AppStore, fresh_timeline: []const p.Entry, is_delta: bool, plan: TimelinePlan, parsed: ?*?Parsed(?[]const p.Entry)) !void {
        if (!plan.changed) return;
        if (is_delta) {
            const floor: i64 = if (self.has_older and self.timeline_rows.items.len > 0) self.timeline_rows.items[0].Seq else 0;
            if (self.timeline_stale_bytes >= 1 << 20 and
                (plan.edit_index == null or self.edit_index != plan.edit_index)) try self.compactTimelineArena();
            if (plan.edit_index) |idx| {
                if (self.edit_index != idx) try self.promoteEdit();
                const row = &self.timeline_rows.items[idx];
                // V2 already owns a complete row arena. For V1, finish all
                // allocations before invalidating any of the previous strings.
                var next = EntryArena.init(self.allocator);
                errdefer next.deinit();
                const owned = if (parsed) |tl| blk: {
                    next = takeTimelineArena(tl);
                    break :blk fresh_timeline[0];
                } else try next.copy(fresh_timeline[0]);
                if (self.edit_index == null) self.timeline_stale_bytes += rowPayloadBytes(row.*);
                self.timeline_agent_count = self.timeline_agent_count - row.agentCount() + owned.agentCount();
                row.* = owned;
                self.edit_arena.deinit();
                self.edit_arena = next;
                self.edit_index = idx;
            } else {
                try self.promoteEdit();
                try self.mergeDelta(fresh_timeline, floor);
            }
        } else if (plan.keep_prefix > 0) {
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const merged = try mergeRows(scratch.allocator(), self.timeline_rows.items[0..plan.keep_prefix], fresh_timeline);
            try self.replaceTimelineOwned(merged);
        } else {
            try self.replaceTimelineOwned(fresh_timeline);
        }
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
        const fresh_timeline: []const p.Entry = next.value.Timeline orelse &.{};
        self.updateHistory(fresh_timeline, next.value.TimelineDelta);
        const run_count = self.activeRunCount(next.value.Runs orelse &.{});
        const plan = self.analyzeTimeline(fresh_timeline, next.value.TimelineDelta, next.value.HasOlder);
        if (self.restored_idle != null and plan.changed) self.resetHistoryCache();

        const nav_markers_update: ?[]const p.NavMarker = if (!next.value.TimelineDelta) next.value.NavMarkers else null;
        const nav_markers_changed = if (nav_markers_update) |nm| !contentEqual(self.nav_markers, nm) else false;

        var dirty = Dirty{ .sidebar = true, .chat = true, .workspace = true };
        if (self.snapshot) |old| {
            const x = old.value;
            const y = next.value;
            const runs_changed = !equalItems(x.Runs, y.Runs);
            const tasks_changed = !equalItems(x.Tasks, y.Tasks);
            const threads_changed = !equalItems(x.Threads, y.Threads);
            const projects_changed = !equalItems(x.Projects, y.Projects);
            dirty.sidebar = runs_changed or tasks_changed or threads_changed or projects_changed;
            dirty.chat = self.timeline_pending or dirty.sidebar or plan.changed or nav_markers_changed or
                !contentEqual(@as(p.Map(p.ThreadTimeline), x.ExtraTimelines orelse .{}), y.ExtraTimelines orelse .{}) or !equalItems(x.Approvals, y.Approvals) or self.has_older != plan.next_has_older;
            dirty.workspace = runs_changed or tasks_changed or projects_changed or threads_changed or x.BrowserRevision != y.BrowserRevision;
            if (!dirty.chat and !dirty.workspace and run_count == self.active_runs.len) {
                if (nav_markers_update != null) self.refresh_nav_markers = false;
                self.bootstrap_hydrated = false;
                self.restored_idle = null;
                self.timeline_cutoff = y.CutoffSeq;
                self.snapshot.?.value.CutoffSeq = y.CutoffSeq;
                next.deinit();
                if (self.connected and self.event_cursor > self.timeline_cutoff) self.refresh_snapshot = true;
                return;
            }
            if (run_count != self.active_runs.len) {
                dirty.sidebar = true;
                dirty.chat = true;
            }
        }

        // Bootstrap and V1 parse the whole snapshot in one arena. After the
        // timeline gets its own storage, avoid pinning a second large copy for
        // the lifetime of the sidebar. Skip this work for small deltas.
        var metadata: ?Parsed(p.Snapshot) = null;
        errdefer if (metadata) |m| m.deinit();
        if (rowPayloadBytes(fresh_timeline) >= 64 * 1024) {
            var rest = next.value;
            rest.Timeline = null;
            metadata = try self.initSnapshotHolder();
            metadata.?.value = try copyRow(metadata.?.arena.allocator(), rest);
        }
        // A successful timeline swap frees the old snapshot's row storage.
        // Stage navigation first so no later allocation can leave it dangling.
        var marker_arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer marker_arena.deinit();
        const markers = if (nav_markers_changed) try copyRow(marker_arena.allocator(), nav_markers_update.?) else null;
        try self.reserveActiveRuns(run_count);
        try self.commitTimeline(fresh_timeline, next.value.TimelineDelta, plan, null);
        if (markers) |owned| {
            self.nav_markers_arena.deinit();
            self.nav_markers_arena = marker_arena;
            self.nav_markers = owned;
        }
        if (nav_markers_update != null) self.refresh_nav_markers = false;

        if (metadata) |m| {
            next.deinit();
            next = m;
            metadata = null;
        }
        next.value.Timeline = if (self.timeline_rows.items.len != 0) self.timeline_rows.items else null;
        next.value.HasOlder = plan.next_has_older;
        if (self.snapshot) |old| old.deinit();
        self.clearV2Domains();
        self.snapshot = next;
        _ = self.sent_run_arena.reset(.{ .retain_with_limit = 16 * 1024 });
        self.rebuildActiveRuns(self.snapshot.?.value.Runs orelse &.{});
        self.bootstrap_hydrated = false;
        self.timeline_pending = false;
        self.timeline_cutoff = self.snapshot.?.value.CutoffSeq;
        if (self.connected and self.event_cursor > self.timeline_cutoff) self.refresh_snapshot = true;
        self.timeline = self.timeline_rows.items;
        self.updateTimelineFloor(plan.next_has_older);
        self.pruneRecentTimelines(dirty.sidebar);
        const previous = self.dirty_chat;
        self.mark(dirty);
        if (plan.changed and plan.single_tail_edit and !dirty.sidebar) self.tail_delta_from = previous;
    }

    /// Apply a 6-domain incremental IPC v2 `RawSegments` snapshot delta.
    /// Untouched domains stay pinned to their existing arenas with O(1) null checks
    /// (zero JSON decoding, zero slice allocation, zero deep equality scanning).
    /// Takes ownership of `delta_in` even when stale or on error.
    pub fn applySnapshotV2(self: *AppStore, delta_in: worker.SnapshotV2Delta, thread: []const u8) !void {
        var delta = delta_in;
        defer delta.deinit();
        if (!same(thread, self.active_thread) or delta.cutoff_seq < self.timeline_cutoff) {
            return;
        }

        const has_timeline_seg = delta.timeline != null;
        const fresh_timeline: []const p.Entry = if (delta.timeline) |tl| (tl.value orelse &.{}) else &.{};
        self.updateHistory(fresh_timeline, delta.timeline_delta);
        const plan: TimelinePlan = if (has_timeline_seg)
            self.analyzeTimeline(fresh_timeline, delta.timeline_delta, delta.has_older)
        else
            .{ .next_has_older = self.has_older };
        if (self.restored_idle != null and plan.changed) self.resetHistoryCache();

        var dirty = Dirty{ .sidebar = true, .chat = true, .workspace = true };
        const effective_runs = if (delta.runs) |rn| rn.value else if (self.snapshot) |old| old.value.Runs else null;
        const run_count = self.activeRunCount(effective_runs orelse &.{});
        var runs_updated = delta.runs != null;
        if (self.snapshot) |old| {
            const x = old.value;
            const projects_changed = if (delta.projects) |pr| !equalItems(x.Projects, pr.value) else false;
            const threads_changed = if (delta.threads) |th| !equalItems(x.Threads, th.value) else false;
            const runs_changed = if (delta.runs) |rn| !equalItems(x.Runs, rn.value) else false;
            const approvals_changed = if (delta.approvals) |ap| !equalItems(x.Approvals, ap.value) else false;
            const tasks_changed = if (delta.tasks) |tk| !equalItems(x.Tasks, tk.value) else false;
            const browser_changed = x.BrowserRevision != delta.browser_rev;

            dirty.sidebar = runs_changed or tasks_changed or threads_changed or projects_changed;
            dirty.chat = self.timeline_pending or dirty.sidebar or plan.changed or approvals_changed or self.has_older != plan.next_has_older;
            dirty.workspace = runs_changed or tasks_changed or projects_changed or threads_changed or browser_changed;

            if (!dirty.chat and !dirty.workspace and run_count == self.active_runs.len) {
                if (delta.projects_rev) |r| self.known_revs[0] = r;
                if (delta.threads_rev) |r| self.known_revs[1] = r;
                if (delta.runs_rev) |r| self.known_revs[2] = r;
                if (delta.approvals_rev) |r| self.known_revs[3] = r;
                if (delta.tasks_rev) |r| self.known_revs[4] = r;
                self.known_revs[5] = delta.browser_rev;
                self.bootstrap_hydrated = false;
                self.restored_idle = null;
                self.timeline_cutoff = delta.cutoff_seq;
                self.snapshot.?.value.CutoffSeq = delta.cutoff_seq;
                self.snapshot.?.value.BrowserRevision = delta.browser_rev;
                if (self.connected and self.event_cursor > self.timeline_cutoff) self.refresh_snapshot = true;
                return;
            }
            if (run_count != self.active_runs.len) {
                dirty.sidebar = true;
                dirty.chat = true;
                runs_updated = true;
            }
        } else {
            runs_updated = true;
        }

        // Pre-allocate every fallible buffer BEFORE moving ownership of domain arenas
        // so the swap phase below is completely infallible.
        const need_new_holder = self.snapshot == null or
            (!self.snapshot_is_v2 and
                delta.projects != null and delta.threads != null and delta.runs != null and
                delta.approvals != null and delta.tasks != null);
        var fresh_holder: ?Parsed(p.Snapshot) = if (need_new_holder) try self.initSnapshotHolder() else null;
        errdefer if (fresh_holder) |fh| fh.deinit();

        if (runs_updated) try self.reserveActiveRuns(run_count);

        if (plan.changed) {
            if (!delta.timeline_delta and plan.keep_prefix == 0 and delta.timeline != null) {
                try self.adoptTimelineParsed(&delta.timeline);
            } else {
                try self.commitTimeline(fresh_timeline, delta.timeline_delta, plan, &delta.timeline);
            }
        }

        // Infallible commit phase.
        if (fresh_holder) |fh| {
            if (self.snapshot) |old| old.deinit();
            self.snapshot = fh;
            fresh_holder = null;
            self.snapshot_is_v2 = true;
        }
        const snap = &self.snapshot.?.value;
        if (delta.projects) |pr| {
            if (self.domain_projects) |old_d| old_d.deinit();
            self.domain_projects = pr;
            delta.projects = null;
            snap.Projects = pr.value;
            if (delta.projects_rev) |r| self.known_revs[0] = r;
        }
        if (delta.threads) |th| {
            if (self.domain_threads) |old_d| old_d.deinit();
            self.domain_threads = th;
            delta.threads = null;
            snap.Threads = th.value;
            if (delta.threads_rev) |r| self.known_revs[1] = r;
        }
        if (delta.runs) |rn| {
            if (self.domain_runs) |old_d| old_d.deinit();
            self.domain_runs = rn;
            delta.runs = null;
            snap.Runs = rn.value;
            if (delta.runs_rev) |r| self.known_revs[2] = r;
        }
        if (delta.approvals) |ap| {
            if (self.domain_approvals) |old_d| old_d.deinit();
            self.domain_approvals = ap;
            delta.approvals = null;
            snap.Approvals = ap.value;
            if (delta.approvals_rev) |r| self.known_revs[3] = r;
        }
        if (delta.tasks) |tk| {
            if (self.domain_tasks) |old_d| old_d.deinit();
            self.domain_tasks = tk;
            delta.tasks = null;
            snap.Tasks = tk.value;
            if (delta.tasks_rev) |r| self.known_revs[4] = r;
        }
        self.known_revs[5] = delta.browser_rev;
        snap.CutoffSeq = delta.cutoff_seq;
        snap.BrowserRevision = delta.browser_rev;
        snap.TimelineDelta = has_timeline_seg and delta.timeline_delta;
        snap.HasOlder = plan.next_has_older;
        snap.Timeline = if (self.timeline_rows.items.len != 0) self.timeline_rows.items else null;

        if (runs_updated) {
            _ = self.sent_run_arena.reset(.{ .retain_with_limit = 16 * 1024 });
            self.rebuildActiveRuns(snap.Runs orelse &.{});
        }
        self.bootstrap_hydrated = false;
        self.timeline_pending = false;
        self.timeline_cutoff = delta.cutoff_seq;
        if (self.connected and self.event_cursor > self.timeline_cutoff) self.refresh_snapshot = true;
        self.timeline = self.timeline_rows.items;
        self.updateTimelineFloor(plan.next_has_older);
        self.pruneRecentTimelines(dirty.sidebar);
        const previous = self.dirty_chat;
        self.mark(dirty);
        if (plan.changed and plan.single_tail_edit and !dirty.sidebar) self.tail_delta_from = previous;
    }

    pub fn applyEvent(self: *AppStore, ev: p.DaemonEvent) void {
        if (ev.seq <= self.event_cursor) return;
        // Detect pruned/dropped event sequences: even when the current event kind
        // is normally ignored (`BotChanged`, `StorageMaintained`),
        // a skipped sequence means an earlier run/timeline transition may have been lost.
        const gap = self.event_cursor > 0 and ev.seq > self.event_cursor + 1;
        self.event_cursor = ev.seq;
        const run_boundary = same(ev.kind, "RunFinished") or same(ev.kind, "RunStarted") or
            same(ev.kind, "RunPromoted") or same(ev.kind, "ThreadDeleted");
        self.invalidatePreview(ev.thread_id, if (run_boundary) ev.seq else null);
        if (same(ev.kind, "EntryUpdated")) {
            for (self.previews.items) |*preview| preview.noteEntry(ev);
        }
        if (gap) {
            self.clearRecentTimelines();
            self.preview_after = ev.seq;
            self.timeline_cutoff = 0;
            self.resetHistoryCache();
            self.known_revs = @splat(0);
            self.refresh_snapshot = true;
            self.mark(.{ .sidebar = true, .chat = true, .workspace = true });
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
        if (!online) self.clearRecentTimelines();
        self.explicitly_offline = !online;
        const cleared = !online and self.active_runs.len != 0;
        if (!online) {
            self.active_runs_buf.clearRetainingCapacity();
            self.active_runs = &.{};
            self.known_revs = @splat(0);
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
            // Keep the readable window while offline and drop detached output.
            self.details.clear(self.allocator);
            self.pending_history = null;
            self.pending_history_edits.clear(self.allocator);
            self.history_requested = false;
            self.loading_older = false;
            self.pending_nav_markers = null;
        }
        self.mark(.{ .sidebar = true, .chat = true, .settings = true });
    }

    // The send acknowledgement can arrive before the event poll. Publish its
    // run immediately, then reconcile the timeline and queue with a snapshot.
    fn acceptSentRun(self: *AppStore, json: []const u8) !void {
        self.refresh_snapshot = true;
        self.known_revs[1] = 0;
        self.known_revs[2] = 0;
        const snap = if (self.snapshot) |*s| s else return;
        if (self.explicitly_offline) return;
        const run = try std.json.parseFromSliceLeaky(p.Run, self.sent_run_arena.allocator(), json, p.parse_options);
        if (run.ID.len == 0 or run.ThreadID.len == 0) return;
        self.invalidatePreview(run.ThreadID, null);
        if (!active(run.State)) {
            self.mark(.{ .sidebar = true, .chat = true });
            return;
        }
        for (snap.value.Runs orelse &.{}) |known| {
            if (same(known.ID, run.ID)) return;
        }
        for (self.active_runs) |known| {
            if (same(known.ThreadID, run.ThreadID)) return;
        }
        try self.active_runs_buf.append(self.allocator, run);
        self.active_runs = self.active_runs_buf.items;
        self.mark(.{ .sidebar = true, .chat = true });
    }

    fn superseded(self: *const AppStore, item: *const worker.Completion) bool {
        if (item.history_detail) return self.details.pending != item.ticket;
        if (item.history_floor > 0) return self.pending_history != item.ticket or self.oldest_seq != item.history_floor;
        return (same(item.method, "snapshot") and self.pending_snapshot != item.ticket) or
            (same(item.method, "thread.markers") and self.pending_nav_markers != item.ticket);
    }

    pub fn consumeCompletion(self: *AppStore, item: *const worker.Completion) !void {
        if (self.superseded(item)) return;
        try self.consumeCurrent(item, null);
    }

    fn consumeCurrent(self: *AppStore, item: *const worker.Completion, decoded_opt: ?*worker.Decoded) !void {
        if (self.pending_snapshot == item.ticket) self.pending_snapshot = null;
        if (self.pending_nav_markers == item.ticket) self.pending_nav_markers = null;
        if (item.history_detail) {
            self.details.finish(item.ticket, item.outcome.history_loaded);
            self.mark(.{ .chat = true });
            return;
        }
        if (item.history_floor > 0) {
            self.pending_history = null;
            defer self.pending_history_edits.clear(self.allocator);
            self.loading_older = false;
            defer self.mark(.{ .chat = true });
            const cache = item.outcome.history_loaded catch {
                // Preserve the last complete view if a reconnect refresh fails.
                self.history_failed = true;
                return;
            };
            if (!self.has_older or cache.before != self.oldest_seq) return;
            if (!cache.applyPending(&self.pending_history_edits)) return self.resetHistoryCache();
            self.history_failed = false;
            if (self.history_cache) |old| if (old.sameContents(cache)) return;
            if (self.history_cache) |old| old.release();
            self.history_cache = cache.retain();
            self.history_version +%= 1;
            return;
        }
        // A history RPC for a drawer is consumed by its own desktop callback.
        if (same(item.method, "history")) return;
        switch (item.outcome) {
            .history_loaded => unreachable,
            .pending => unreachable,
            .connection => |err| {
                self.setOnline(err == null);
                self.last_error = err;
                if (err == null and item.recovery_poll) {
                    self.known_revs = @splat(0);
                    self.refresh_snapshot = true;
                }
                self.retry_on_poll = false;
                self.retry_settings_on_poll = false;
            },
            .events => |batch| {
                if (!self.connected) self.last_error = null;
                self.retry_on_poll = false;
                self.retry_settings_on_poll = false;
                self.setOnline(true);
                const events = batch.value orelse &.{};
                if (events.len > 0) {
                    var max_seq: i64 = 0;
                    for (events) |ev| max_seq = @max(max_seq, ev.seq);
                    // A restarted/recreated daemon database can emit sequences lower than
                    // our cursor; reset cursors and force a full snapshot resync.
                    if (max_seq > 0 and max_seq < self.event_cursor) {
                        self.clearRecentTimelines();
                        self.resetHistoryCache();
                        self.event_cursor = 0;
                        self.timeline_cutoff = 0;
                        self.known_revs = @splat(0);
                        self.refresh_snapshot = true;
                        self.mark(.{ .sidebar = true, .chat = true, .workspace = true });
                    }
                    for (events) |ev| self.applyEvent(ev);
                }
            },
            .rpc => |outcome| {
                const result = try outcome;
                const was_online = self.connected;
                if (!self.explicitly_offline) self.setOnline(true);
                if (result.response.value.@"error" != null) {
                    if (same(item.method, "thread.markers")) return;
                    return error.RemoteError;
                }
                if (same(item.method, "thread.markers")) {
                    const parsed = if (decoded_opt != null and decoded_opt.?.* == .thread_markers) blk: {
                        const taken = decoded_opt.?.thread_markers;
                        decoded_opt.?.* = .none;
                        break :blk taken;
                    } else try result.decode(p.ThreadMarkers, self.allocator);
                    defer parsed.deinit();
                    try self.applyNavMarkers(parsed.value.Markers orelse &.{}, parsed.value.ThreadID);
                    return;
                }
                if (same(item.method, "run.send")) return self.acceptSentRun(result.response.value.result.bytes);
                if (same(item.method, "snapshot")) {
                    const scope = try p.parse(p.HistoryParams, self.allocator, item.params_json);
                    defer scope.deinit();
                    if (!same(self.active_thread, scope.value.ThreadID)) return;
                    if (decoded_opt != null and decoded_opt.?.* == .snapshot_v2) {
                        const taken = decoded_opt.?.snapshot_v2;
                        decoded_opt.?.* = .none;
                        try self.applySnapshotV2(taken, scope.value.ThreadID);
                    } else if (result.codec == .raw_segments) {
                        const decoded_v2 = try worker.decodeRawSegments(self.allocator, result.response.value.result.bytes);
                        try self.applySnapshotV2(decoded_v2, scope.value.ThreadID);
                    } else {
                        const parsed = if (decoded_opt != null and decoded_opt.?.* == .snapshot) blk: {
                            const taken = decoded_opt.?.snapshot;
                            decoded_opt.?.* = .none;
                            break :blk taken;
                        } else try result.decode(p.Snapshot, self.allocator);
                        try self.applySnapshot(parsed, scope.value.ThreadID);
                    }
                    if (!was_online and self.event_cursor <= self.timeline_cutoff) self.refresh_snapshot = false;
                } else inline for (.{
                    .{ "ping", "daemon", p.ConnectInfo, "connect_info" },
                    .{ "settings.get", "settings", p.SettingsState, "settings" },
                    .{ "settings.save", "settings", p.SettingsState, "settings" },
                    .{ "usage.stats", "usage", p.UsageStats, "usage" },
                    .{ "storage.stats", "storage", p.StorageStats, "storage" },
                    .{ "cli.config.get", "cli_capabilities", p.CliTerminalCapabilities, "cli_capabilities" },
                    .{ "cli.config.save", "cli_capabilities", p.CliTerminalCapabilities, "cli_capabilities" },
                }) |spec| {
                    if (same(item.method, spec[0])) {
                        const parsed = if (decoded_opt != null and decoded_opt.?.* == @field(worker.Decoded, spec[3])) blk: {
                            const taken = @field(decoded_opt.?.*, spec[3]);
                            decoded_opt.?.* = .none;
                            break :blk taken;
                        } else try result.decode(spec[2], self.allocator);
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
                            if (self.daemon_pid != null and result.peer_pid != null and self.daemon_pid != result.peer_pid) {
                                self.clearRecentTimelines();
                                self.known_revs = @splat(0);
                                self.timeline_cutoff = 0;
                                self.event_cursor = 0;
                                self.refresh_snapshot = true;
                            }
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

    /// Immediately dispatch pending `snapshot` and `thread.markers` selection reads
    /// to their dedicated worker lanes so thread switches start daemon I/O at T+0
    /// instead of waiting for the next vsync drain or pane loads.
    pub fn submitPendingSelections(self: *AppStore, queue: *ipc.AsyncWorker) !void {
        if (self.connected and self.refresh_snapshot and !self.retry_on_poll and self.pending_snapshot == null) {
            var cursors: p.Map(i64) = .{};
            defer cursors.deinit(self.allocator);
            var params = p.ThreadParams.selectedSnapshot(self.active_thread, self.known_revs);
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
        if (self.timeline_cutoff > 0 or self.pending_snapshot == null) self.startHistory(queue);
    }

    /// The callback can inspect every completion, including daemon error details.
    /// This method performs no daemon I/O. Refreshes run on the worker.
    pub fn drainAsyncResults(self: *AppStore, queue: *ipc.AsyncWorker) !usize {
        return self.drainAsyncResultsBudget(queue, 0);
    }

    /// Drain queued completions with an optional monotonic nanosecond budget (`0` = unbounded).
    /// Always processes at least one item; when the budget expires with items remaining,
    /// re-queues the remainder at the front of `queue.ready` and wakes the UI for the next turn.
    pub fn drainAsyncResultsBudget(self: *AppStore, queue: *ipc.AsyncWorker, budget_ns: i96) !usize {
        var count: usize = 0;
        const start_ns: i96 = if (budget_ns > 0) std.Io.Clock.awake.now(queue.client.io).nanoseconds else 0;
        var batch = queue.takeBatch();
        while (batch) |item| {
            if (budget_ns > 0 and count > 0) {
                const elapsed = std.Io.Clock.awake.now(queue.client.io).nanoseconds - start_ns;
                if (elapsed >= budget_ns) {
                    queue.putBackFront(item);
                    break;
                }
            }
            batch = item.next;
            item.next = null;
            defer item.deinit();
            if (item.preview) {
                self.finishPreview(item);
                continue;
            }
            // A discarded reply must not reach the desktop's bootstrap cache.
            if (self.superseded(item)) continue;
            const own_snapshot = self.pending_snapshot == item.ticket;
            self.consumeCurrent(item, &item.decoded) catch |err| {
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
        try self.submitPendingSelections(queue);
        if (self.connected and self.refresh_catalog) {
            _ = try queue.submit("probe", "", "{\"CachedOnly\":true}", 20000);
            _ = try queue.submit("usage.stats", "", "null", 10000);
            _ = try queue.submit("providers.quotas", "", "{}", 45000);
            self.refresh_catalog = false;
        }
        return count;
    }
};

test "first selection adopts a visible idle or running tail before the authoritative snapshot" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const queue = try worker.AsyncWorker.createRpcOnly(a, .{ .io = t.io, .data_dir = dir }, null, null);
    defer queue.destroy();
    const catalog =
        \\"Threads":[{"ID":"a","ProjectID":"p","LastActiveAt":"first"},{"ID":"b","ProjectID":"p","LastActiveAt":"second"}]
        \\,"Runs":[{"ID":"r","ThreadID":"b","Epoch":3,"State":"running"}]
    ;
    for ([_][]const u8{ "a", "b" }, 0..) |id, index| {
        var store = try AppStore.init(a, "");
        defer store.deinit();
        store.connected = true;
        try store.applySnapshot(try p.parse(p.Snapshot, a, "{" ++ catalog ++ ",\"CutoffSeq\":5}"), "");
        store.refresh_snapshot = false;
        const rev = store.dirty_sidebar;
        const start = queue.next_ticket;
        store.warmTimelines(queue, rev - 1, &.{index});
        try t.expectEqual(start, queue.next_ticket);
        for (0..20) |_| store.warmTimelines(queue, rev, &.{index});
        try t.expectEqual(start + 1, queue.next_ticket);
        queue.flushPending();
        // Substitute the decoded page for an unavailable isolated daemon.
        const item = queue.take().?;
        queue.putBackFront(item);
        try t.expect(item.preview and !item.selection_read and item.history_floor == 0);
        const params = try p.parse(p.HistoryParams, a, item.params_json);
        defer params.deinit();
        try t.expectEqualStrings(id, params.value.ThreadID);
        try t.expect(params.value.Compact and params.value.Summaries == true and params.value.Whole == null);
        try t.expectEqual(std.math.maxInt(i64), params.value.Before);
        try t.expectEqual(48, params.value.Limit);
        item.decoded = .{ .preview = try worker.PreviewPage.decode(a,
            \\{"HasOlder":true,"Entries":[{"Seq":42,"ID":"msg","RunID":"r","Kind":"assistant","Text":"visible now"}]}
        ) };
        const text = item.decoded.preview.timeline.value.?[0].Text;
        try t.expectEqual(0, try store.drainAsyncResults(queue));
        try t.expect(store.timeline.len == 0 and store.dirty_sidebar == rev and store.last_error == null);
        store.warmTimelines(queue, rev, &.{index});
        try t.expectEqual(start + 1, queue.next_ticket);
        // The outgoing tail cannot be parked without a matching thread.
        // Its history must never be prepended to the newly adopted rows.
        const Source = struct {
            pub fn read(_: @This(), _: i64) !Parsed(p.History) {
                return p.parse(p.History, std.testing.allocator,
                    \\{"Entries":[{"ID":"unrelated","Seq":1,"Kind":"input"}]}
                );
            }
        };
        store.history_cache = try HistoryCache.collect(a, 10, Source{}, .{});
        store.history_requested = true;
        try store.select("p", id);
        try t.expect(!store.timeline_pending and store.bootstrap_hydrated and store.refresh_snapshot);
        try t.expect(store.history_cache == null and !store.history_requested);
        try t.expect(store.timeline_cutoff == 0 and store.pending_history == null and store.has_older);
        try t.expectEqual(42, store.oldest_seq);
        try t.expectEqualStrings("msg", store.timeline[0].ID);
        try t.expectEqual(1, store.timeline_index.count());
        try t.expectEqual(@as(?usize, 0), store.timeline_index.get("msg"));
        try t.expect(store.snapshot.?.value.Timeline.?[0].Text.ptr == text.ptr);
        try t.expectEqualStrings("visible now", store.timeline[0].Text);
        try store.applySnapshot(try p.parse(p.Snapshot, a, "{" ++ catalog ++
            \\,"CutoffSeq":6,"Timeline":[{"Seq":1,"ID":"old"},{"Seq":42,"ID":"msg","Text":"confirmed"}]}
        ), id);
        try t.expect(!store.bootstrap_hydrated and !store.timeline_pending and store.timeline_cutoff == 6);
        try t.expectEqual(2, store.timeline.len);
        try t.expectEqualStrings("confirmed", store.timeline[1].Text);
    }
}

test "sidebar speculation ignores invalidated and late pages and never loops on a miss" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const queue = try worker.AsyncWorker.createRpcOnly(a, .{ .io = t.io, .data_dir = dir }, null, null);
    defer queue.destroy();
    for (0..7) |case| {
        var store = try AppStore.init(a, "");
        defer store.deinit();
        store.connected = true;
        try store.applySnapshot(try p.parse(p.Snapshot, a,
            \\{"CutoffSeq":5,"Threads":[{"ID":"t","ProjectID":"p","LastActiveAt":"then"}],"Runs":[{"ThreadID":"t","ID":"r","State":"running"}]}
        ), "");
        store.refresh_snapshot = false;
        store.event_cursor = 5;
        const rev = store.dirty_sidebar;
        store.warmTimelines(queue, rev, &.{0});
        queue.flushPending();
        const item = queue.take().?;
        defer item.deinit();
        if (case != 0) item.decoded = .{ .preview = try worker.PreviewPage.decode(a, if (case == 1)
            \\{"Entries":[{"Seq":1,"RunID":"other"}]}
        else
            \\{"Entries":[{"Seq":1,"ID":"msg","RunID":"r","Text":"stale"}]}
        ) };
        switch (case) {
            0, 1 => {},
            2 => store.applyEvent(.{ .seq = 6, .thread_id = "t", .kind = "RunFinished" }),
            3 => store.applyEvent(.{ .seq = 8, .thread_id = "other", .kind = "BotChanged" }),
            4 => store.setOnline(false),
            5 => try store.dropThread("t"),
            6 => try store.select("p", "t"),
            else => unreachable,
        }
        if (case == 3 or case == 4) {
            try t.expectEqual(item.ticket, store.pending_preview);
            try t.expectEqual(0, store.previews.items.len);
        }
        if (case == 3) {
            // The new snapshot can arrive before the discarded page.
            store.refresh_snapshot = false;
            try store.applySnapshotV2(.{ .cutoff_seq = 8 }, "");
            const before = queue.next_ticket;
            store.warmTimelines(queue, store.dirty_sidebar, &.{0});
            try t.expectEqual(before, queue.next_ticket);
        }
        store.finishPreview(item);
        try t.expect(store.pending_preview == null);
        const after = queue.next_ticket;
        for (0..20) |_| store.warmTimelines(queue, rev, &.{0});
        try t.expectEqual(after, queue.next_ticket);
        try store.select("p", "t");
        try t.expect(store.timeline_pending and store.timeline.len == 0 and store.refresh_snapshot);
    }
}

test "a matching entry gives a missed live preview one retry even when it races the reply" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const queue = try worker.AsyncWorker.createRpcOnly(a, .{ .io = t.io, .data_dir = dir }, null, null);
    defer queue.destroy();
    const catalog =
        \\{"Threads":[{"ID":"t","ProjectID":"p"}],"Runs":[{"ThreadID":"t","ID":"r","State":"running","Epoch":3}]}
    ;
    const current =
        \\{"Entries":[{"ID":"msg","RunID":"r","Seq":2}]}
    ;
    const Case = enum { previous_run, empty_in_flight, hit_in_flight, repeated_miss };
    for (std.enums.values(Case)) |case| {
        var store = try AppStore.init(a, "");
        defer store.deinit();
        store.connected = true;
        store.refresh_snapshot = false;
        try store.applySnapshot(try p.parse(p.Snapshot, a, catalog), "");
        store.warmTimelines(queue, store.dirty_sidebar, &.{0});
        queue.flushPending();
        const first = queue.take().?;
        defer first.deinit();
        const start = queue.next_ticket;
        if (case == .previous_run) first.decoded = .{ .preview = try worker.PreviewPage.decode(a,
            \\{"Entries":[{"ID":"old","RunID":"previous","Seq":1}]}
        ) };
        if (case == .hit_in_flight) first.decoded = .{ .preview = try worker.PreviewPage.decode(a, current) };
        const racing = case == .empty_in_flight or case == .hit_in_flight;
        if (!racing) store.finishPreview(first);
        for ([_][]const u8{ "other", "r", "r" }, 1..) |run, seq| {
            store.applyEvent(.{ .seq = @intCast(seq), .kind = "EntryUpdated", .thread_id = "t", .run_id = run, .execution_epoch = 3 });
            if (seq == 2 and racing) store.finishPreview(first);
            store.refresh_snapshot = false;
            try store.applySnapshotV2(.{ .cutoff_seq = @intCast(seq) }, "");
            for (0..20) |_| store.warmTimelines(queue, store.dirty_sidebar, &.{0});
            const retry = seq >= 2 and case != .hit_in_flight;
            try t.expectEqual(start + @as(u64, @intFromBool(retry)), queue.next_ticket);
            if (seq == 2 and retry) {
                queue.flushPending();
                const second = queue.take().?;
                defer second.deinit();
                if (case != .repeated_miss) second.decoded = .{ .preview = try worker.PreviewPage.decode(a, current) };
                store.finishPreview(second);
            }
        }
        try store.select("p", "t");
        try t.expectEqual(case == .repeated_miss, store.timeline_pending);
        if (case != .repeated_miss) try t.expectEqualStrings("msg", store.timeline[0].ID);
    }
}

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

test "interleaved tool updates keep one output and preserve the index across reordering and empty snapshots" {
    const t = std.testing;
    const a = t.allocator;
    var store = try AppStore.init(a, "");
    defer store.deinit();
    try store.applySnapshotV2(.{ .timeline = try p.parse(?[]const p.Entry, a,
        \\[{"ID":"tool","Seq":1,"Kind":"tool"},{"ID":"reply","Seq":2,"Text":"keep this"}]
    ) }, "");
    const stable = store.timeline[1].Text.ptr;
    var output: [16 * 1024]u8 = @splat('x');
    for (0..96) |i| {
        output[0] = if (i % 2 == 0) 'a' else 'b';
        const json = try std.json.Stringify.valueAlloc(a, .{.{ .ID = "tool", .Seq = 1, .OutputTail = &output }}, .{});
        defer a.free(json);
        try store.applySnapshotV2(.{ .timeline = try p.parse(?[]const p.Entry, a, json), .timeline_delta = true }, "");
        try t.expectEqualStrings(&output, store.timeline[0].OutputTail);
        try t.expectEqual(stable, store.timeline[1].Text.ptr);
        try t.expectEqual(0, store.timeline_index.get("tool").?);
        try t.expect(store.timeline_arena.queryCapacity() + store.edit_arena.queryCapacity() < 256 * 1024);
    }
    try store.applySnapshotV2(.{ .timeline = try p.parse(?[]const p.Entry, a,
        \\[{"ID":"reply","Seq":2,"Text":"updated"}]
    ), .timeline_delta = true }, "");
    try t.expectEqualStrings(&output, store.timeline[0].OutputTail);
    try store.applySnapshotV2(.{ .timeline = try p.parse(?[]const p.Entry, a,
        \\[{"ID":"tool","Seq":3,"Title":"spawn_agent","Kind":"tool"}]
    ), .timeline_delta = true }, "");
    try t.expectEqual(1, store.timeline_index.get("tool").?);
    try t.expectEqual(1, store.timeline_agent_count);
    try t.expectEqualStrings("updated", store.timeline[0].Text);
    try t.expect(store.timeline_stale_bytes >= output.len);
    try store.applySnapshotV2(.{ .timeline = try p.parse(?[]const p.Entry, a, "[]") }, "");
    try t.expect(store.snapshot.?.value.Timeline == null and store.timeline.len == 0);
    try t.expectEqual(0, store.edit_arena.queryCapacity());
}

test "V1 releases large timeline JSON and owns nested metadata and active runs" {
    const t = std.testing;
    const a = t.allocator;
    var store = try AppStore.init(a, "");
    defer store.deinit();
    var parsed = try p.parse(p.Snapshot, a,
        \\{"Threads":[{"ID":"t","RuntimeSessions":{"codex":"session"},"RuntimeSessionSeqs":{"codex":9}}],
        \\ "ExtraTimelines":{"other":{"Entries":[{"Text":"nested"}]}}}
    );
    const arena = parsed.arena.allocator();
    const rows = try arena.alloc(p.Entry, 1);
    const bytes = try arena.alloc(u8, 128 * 1024);
    @memset(bytes, 'z');
    rows[0] = .{ .ID = "page", .OutputHead = bytes };
    parsed.value.Timeline = rows;
    const runs = try arena.alloc(p.Run, 256);
    @memset(runs, .{ .State = "completed" });
    runs[3] = .{ .State = "running", .ID = "only" };
    parsed.value.Runs = runs;
    const before = parsed.arena.queryCapacity();
    try store.applySnapshot(parsed, "");
    const snapshot = store.snapshot.?;
    try t.expect(snapshot.arena.queryCapacity() < before);
    try t.expectEqualStrings("session", snapshot.value.Threads.?[0].RuntimeSessions.?.map.get("codex").?);
    try t.expectEqual(9, snapshot.value.Threads.?[0].RuntimeSessionSeqs.?.map.get("codex").?);
    try t.expectEqualStrings("nested", snapshot.value.ExtraTimelines.?.map.get("other").?.Entries.?[0].Text);
    try t.expectEqual('z', store.timeline[0].OutputHead[127 * 1024]);
    try t.expectEqualStrings("only", store.active_runs[0].ID);
    try t.expect(store.active_runs_buf.capacity < 16);
}

test "failing to copy a V1 edit leaves the last committed tool output intact" {
    const t = std.testing;
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var store = try AppStore.init(failing.allocator(), "");
    defer store.deinit();
    try store.applySnapshot(try p.parse(p.Snapshot, t.allocator,
        \\{"Timeline":[{"ID":"a","Text":"original"}]}
    ), "");
    try store.applySnapshot(try p.parse(p.Snapshot, t.allocator,
        \\{"TimelineDelta":true,"Timeline":[{"ID":"a","Text":"last good update"}]}
    ), "");
    failing.fail_index = failing.alloc_index;
    try t.expectError(error.OutOfMemory, store.applySnapshot(try p.parse(p.Snapshot, t.allocator,
        \\{"TimelineDelta":true,"Timeline":[{"ID":"a","Text":"failed update"}]}
    ), ""));
    try t.expectEqualStrings("last good update", store.timeline[0].Text);
    try t.expectEqual(0, store.timeline_index.get("a").?);
}

test "a failed full snapshot preserves matching navigation and timeline storage" {
    const t = std.testing;
    var saw_failure = false;
    for (0..32) |offset| {
        var failing = t.FailingAllocator.init(t.allocator, .{});
        var store = try AppStore.init(failing.allocator(), "");
        defer store.deinit();
        try store.applySnapshot(try p.parse(p.Snapshot, t.allocator,
            \\{"Timeline":[{"ID":"a","Text":"original"}],"NavMarkers":[{"ID":"a"}]}
        ), "");
        store.refresh_nav_markers = true;
        failing.fail_index = failing.alloc_index + offset;
        store.applySnapshot(try p.parse(p.Snapshot, t.allocator,
            \\{"Timeline":[{"ID":"b","Text":"replaced"}],"NavMarkers":[{"ID":"b"}]}
        ), "") catch |err| {
            try t.expectEqual(error.OutOfMemory, err);
            saw_failure = true;
            try t.expect(store.refresh_nav_markers);
            try t.expectEqualStrings("a", store.nav_markers[0].ID);
            try t.expectEqualStrings("original", store.snapshot.?.value.Timeline.?[0].Text);
            try t.expectEqualStrings("original", store.timeline[0].Text);
            continue;
        };
        try t.expect(saw_failure);
        try t.expect(!store.refresh_nav_markers);
        try t.expectEqualStrings("b", store.nav_markers[0].ID);
        try t.expectEqualStrings("replaced", store.timeline[0].Text);
        break;
    } else return error.SnapshotNeverSucceeded;
}

test "a mixed delta keeps both timeline views and the ID index valid on allocation failure" {
    const t = std.testing;
    const delta =
        \\{"CutoffSeq":10,"TimelineDelta":true,"Timeline":[
        \\ {"ID":"existing","Seq":2,"Text":"edited"},{"ID":"first","Seq":1},
        \\ {"ID":"c","Seq":3},{"ID":"d","Seq":4},{"ID":"e","Seq":5},
        \\ {"ID":"f","Seq":6},{"ID":"g","Seq":7},{"ID":"h","Seq":8},
        \\ {"ID":"last","Seq":9},{"ID":"last","Seq":9,"Text":"done"}]}
    ;
    for (0..48) |offset| {
        var failing = t.FailingAllocator.init(t.allocator, .{});
        var store = try AppStore.init(failing.allocator(), "");
        defer store.deinit();
        try store.applySnapshot(try p.parse(p.Snapshot, t.allocator,
            \\{"Timeline":[{"ID":"existing","Seq":2,"Text":"original"}]}
        ), "");
        failing.fail_index = failing.alloc_index + offset;
        store.applySnapshot(try p.parse(p.Snapshot, t.allocator, delta), "") catch |err| {
            try t.expectEqual(error.OutOfMemory, err);
            try t.expectEqual(1, store.timeline.len);
            try t.expectEqualStrings("original", store.snapshot.?.value.Timeline.?[0].Text);
            try t.expectEqualStrings("original", store.timeline[0].Text);
            try t.expectEqual(0, store.timeline_index.get("existing").?);
            try t.expectEqual(1, store.timeline_index.count());
            continue;
        };
        try t.expect(offset > 0);
        try t.expectEqual(9, store.timeline.len);
        try t.expectEqual(1, store.timeline_index.get("existing").?);
        try t.expectEqualStrings("edited", store.timeline[1].Text);
        try t.expectEqualStrings("done", store.timeline[8].Text);
        break;
    } else return error.DeltaNeverSucceeded;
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
    try std.testing.expectEqual(@as(?usize, 0), store.edit_index);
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

test "a live preview cannot survive a run boundary, deletion or missed events before the next snapshot" {
    const t = std.testing;
    for ([_][]const u8{ "RunFinished", "RunStarted", "RunPromoted", "ThreadDeleted", "gap", "drop" }) |kind| {
        for ([_]bool{ true, false }) |foreground| {
            var store = try AppStore.init(t.allocator, "");
            defer store.deinit();
            store.setOnline(true);
            try store.select("p", "a");
            try store.applySnapshot(try p.parse(p.Snapshot, t.allocator,
                \\{"CutoffSeq":5,"Runs":[{"ThreadID":"a","ID":"r","State":"running"}],
                \\"Timeline":[{"ID":"entry","Seq":1,"RunID":"r","Text":"old"}]}
            ), "a");
            store.event_cursor = 5;
            if (!foreground) try store.select("p", "b");
            if (same(kind, "drop")) {
                try store.dropThread("a");
            } else if (same(kind, "gap")) {
                store.applyEvent(.{ .seq = 8, .kind = "BotChanged", .thread_id = "other" });
            } else {
                store.applyEvent(.{ .seq = 6, .kind = kind, .thread_id = "a" });
            }
            if (foreground) try store.select("p", "b");
            try store.select("p", "a");
            try t.expect(store.timeline_pending and store.timeline.len == 0 and store.refresh_snapshot);
        }
    }
}

test "returning to an unchanged idle thread restores owned rows immediately and still requests a full page" {
    const t = std.testing;
    var store = try AppStore.init(t.allocator, "");
    defer store.deinit();
    store.setOnline(true);
    const threads =
        \\"Threads":[{"ID":"a","ProjectID":"p","Epoch":1,"LastActiveAt":"first"},{"ID":"b","ProjectID":"p","LastActiveAt":"second"}]
    ;
    try store.select("p", "a");
    try store.applySnapshot(try p.parse(p.Snapshot, t.allocator, "{" ++ threads ++
        \\,"CutoffSeq":10,"HasOlder":true,"Timeline":[{"ID":"r1","Seq":6,"Kind":"assistant","Text":"A"}]}
    ), "a");
    const first = store.timeline.ptr;
    try store.select("p", "b");
    try t.expect(store.timeline_pending and store.timeline.len == 0);
    try store.applySnapshot(try p.parse(p.Snapshot, t.allocator, "{" ++ threads ++
        \\,"CutoffSeq":11,"Timeline":[{"ID":"r2","Seq":8,"Kind":"assistant","Text":"B"}]}
    ), "b");
    try store.select("p", "a");
    try t.expect(!store.timeline_pending and store.refresh_snapshot and store.timeline_cutoff == 0);
    try t.expect(first == store.timeline.ptr);
    try t.expect(store.has_older and store.oldest_seq == 6);
    try t.expectEqualStrings("A", store.snapshot.?.value.Timeline.?[0].Text);
    try store.applySnapshot(try p.parse(p.Snapshot, t.allocator, "{" ++ threads ++
        \\,"CutoffSeq":12,"Timeline":[{"ID":"r1","Seq":6,"Kind":"assistant","Text":"A refreshed"}]}
    ), "a");
    try t.expectEqualStrings("A refreshed", store.timeline[0].Text);
    try store.select("p", "b");
    try t.expectEqualStrings("B", store.timeline[0].Text);
    try t.expect(!store.has_older);
}

test "recent pages survive rapid cross-project switches without waiting for reconciliation" {
    const t = std.testing;
    var store = try AppStore.init(t.allocator, "");
    defer store.deinit();
    store.setOnline(true);
    const threads =
        \\{"Threads":[{"ID":"a","ProjectID":"p","LastActiveAt":"1"},{"ID":"b","ProjectID":"p","LastActiveAt":"2"},{"ID":"c","ProjectID":"w","LastActiveAt":"3"}],"CutoffSeq":10,
    ;
    const keys = [_][]const u8{ "a", "b", "c" };
    for (keys, 0..) |tid, i| {
        try store.select(if (i == 2) "w" else "p", tid);
        const json = try std.fmt.allocPrint(t.allocator, "{s}\"Timeline\":[{{\"ID\":\"{s}\",\"Seq\":1}}]}}", .{ threads, tid });
        defer t.allocator.free(json);
        try store.applySnapshot(try p.parse(p.Snapshot, t.allocator, json), tid);
    }
    const generation = store.selection_generation;
    for (0..12) |n| {
        const i = n % keys.len;
        try store.select(if (i == 2) "w" else "p", keys[i]);
        try t.expect(!store.timeline_pending and store.timeline_cutoff == 0 and store.refresh_snapshot);
        try t.expectEqualStrings(keys[i], store.timeline[0].ID);
        try t.expectEqual(generation + n + 1, store.selection_generation);
    }
    // Invalidate one background page and the foreground preview before its
    // full reply. Other cached threads remain usable.
    store.applyEvent(.{ .seq = 11, .kind = "RunStarted", .thread_id = "b" });
    store.applyEvent(.{ .seq = 12, .kind = "RunStarted", .thread_id = "c" });
    try store.select("p", "a");
    try t.expectEqualStrings("a", store.timeline[0].ID);
    try store.select("p", "b");
    try t.expect(store.timeline_pending and store.timeline.len == 0);
    try store.select("w", "c");
    try t.expect(store.timeline_pending and store.timeline.len == 0);
}

test "recent pages evict the least recently viewed thread and release all pages on disconnect" {
    const t = std.testing;
    var store = try AppStore.init(t.allocator, "");
    defer store.deinit();
    store.setOnline(true);
    const snap =
        \\{"Threads":[{"ID":"a","ProjectID":"p","LastActiveAt":"1"},{"ID":"b","ProjectID":"p","LastActiveAt":"2"},{"ID":"c","ProjectID":"p","LastActiveAt":"3"},{"ID":"d","ProjectID":"p","LastActiveAt":"4"}],"CutoffSeq":10,"Timeline":[{"ID":"row","Seq":1}]}
    ;
    for ([_][]const u8{ "a", "b", "c", "d" }) |tid| {
        try store.select("p", tid);
        try store.applySnapshot(try p.parse(p.Snapshot, t.allocator, snap), tid);
    }
    try store.select("p", "a");
    try t.expect(!store.timeline_pending);
    try store.select("p", "e");
    try store.select("p", "b");
    try t.expect(store.timeline_pending);
    try store.select("p", "c");
    try t.expect(!store.timeline_pending);
    store.setOnline(false);
    for (store.recent_timelines) |slot| try t.expect(slot == null);
}

test "a send acknowledgement before the snapshot prevents replaying the previous turn as idle" {
    const t = std.testing;
    for ([_]bool{ false, true }) |sent_after_switch| {
        var store = try AppStore.init(t.allocator, "");
        defer store.deinit();
        store.setOnline(true);
        try store.select("p", "a");
        try store.applySnapshot(try p.parse(p.Snapshot, t.allocator,
            \\{"Threads":[{"ID":"a","ProjectID":"p","LastActiveAt":"old"}],"CutoffSeq":5,"Timeline":[{"ID":"r1","Seq":1,"RunID":"old"}]}
        ), "a");
        if (sent_after_switch) try store.select("p", "b");
        try store.acceptSentRun(
            \\{"ID":"new","ThreadID":"a","State":"running"}
        );
        if (!sent_after_switch) try store.select("p", "b");
        try t.expect(store.recent_timelines[0] == null);
        try store.select("p", "a");
        try t.expect(store.timeline_pending and store.timeline.len == 0);
    }
}

test "returning to a changed, busy or removed thread waits for fresh rows" {
    const t = std.testing;
    for (0..7) |case| {
        var store = try AppStore.init(t.allocator, "");
        defer store.deinit();
        store.setOnline(true);
        try store.select("p", "a");
        try store.applySnapshot(try p.parse(p.Snapshot, t.allocator,
            \\{"Threads":[{"ID":"a","ProjectID":"p","LastActiveAt":"old"}],"CutoffSeq":5,"Timeline":[{"ID":"r1","Seq":1,"Text":"old A"}]}
        ), "a");
        try store.select("p", "b");
        try t.expect(store.recent_timelines[0] != null);
        switch (case) {
            0 => store.applyEvent(.{ .seq = 6, .kind = "RunStarted", .thread_id = "a" }),
            1 => try store.dropThread("a"),
            2 => store.setOnline(false),
            3 => try store.applySnapshot(try p.parse(p.Snapshot, t.allocator,
                \\{"Threads":[{"ID":"a","ProjectID":"p","LastActiveAt":"new"}],"CutoffSeq":6}
            ), "b"),
            4 => try store.applySnapshot(try p.parse(p.Snapshot, t.allocator,
                \\{"Threads":[{"ID":"a","ProjectID":"p","LastActiveAt":"old","Epoch":2}],"CutoffSeq":6}
            ), "b"),
            5 => try store.applySnapshot(try p.parse(p.Snapshot, t.allocator,
                \\{"Threads":[{"ID":"a","ProjectID":"p","LastActiveAt":"old"}],"Runs":[{"ID":"q","ThreadID":"a","State":"queued"}],"CutoffSeq":6}
            ), "b"),
            else => {
                store.event_cursor = 5;
                store.applyEvent(.{ .seq = 8, .kind = "RunFinished", .thread_id = "b" });
            },
        }
        try store.select("p", "a");
        try t.expect(store.timeline_pending and store.timeline.len == 0);
    }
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

test "a long delta stream and a refreshed tail retain a continuous selected timeline" {
    const t = std.testing;
    const a = t.allocator;
    var store = try AppStore.init(a, "");
    defer store.deinit();
    try store.applySnapshotV2(.{ .cutoff_seq = 1, .has_older = true, .timeline = try p.parse(?[]const p.Entry, a,
        \\[{"ID":"start","Seq":10,"Kind":"input"}]
    ) }, "");
    const Source = struct {
        pub fn read(_: @This(), before: i64) !Parsed(p.History) {
            try std.testing.expectEqual(10, before);
            return p.parse(p.History, std.testing.allocator,
                \\{"Entries":[{"ID":"first","Seq":1,"Kind":"input"}]}
            );
        }
    };
    store.history_cache = try HistoryCache.collect(a, 10, Source{}, .{});
    const prefix = store.history_cache;
    var rows: [480]struct { ID: []const u8, Seq: usize } = undefined;
    var ids: [480][8]u8 = undefined;
    for (&rows, &ids, 11..) |*row, *id, seq| row.* = .{ .ID = try std.fmt.bufPrint(id, "m{d}", .{seq}), .Seq = seq };
    const raw = try std.json.Stringify.valueAlloc(a, &rows, .{});
    defer a.free(raw);
    try store.applySnapshotV2(.{ .timeline_delta = true, .cutoff_seq = 2, .timeline = try p.parse(?[]const p.Entry, a, raw) }, "");
    try t.expectEqual(481, store.timeline.len);
    try store.applySnapshotV2(.{ .cutoff_seq = 3, .has_older = true, .timeline = try p.parse(?[]const p.Entry, a,
        \\[{"ID":"m490","Seq":490}]
    ) }, "");
    try t.expectEqual(481, store.timeline.len);
    try t.expectEqual(10, store.oldest_seq);
    try t.expectEqual(3, store.timeline_cutoff);
    try t.expect(prefix == store.history_cache);
    var temp: AppStore = undefined;
    const view = try store.historyView(&temp);
    try t.expect(!view.has_older);
    try t.expectEqual(482, view.timeline.len);
    try t.expectEqual(1, view.timeline[0].Seq);
    for (view.timeline[1..], 10..) |row, i| try t.expectEqual(@as(i64, @intCast(i)), row.Seq);
}

test "a failed history read does not restart on the next frame or replace a new selection" {
    const t = std.testing;
    const a = t.allocator;
    var store = try AppStore.init(a, "test");
    defer store.deinit();
    try store.select("p", "t");
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":2,"HasOlder":true,"Timeline":[{"ID":"live","Seq":65536,"Kind":"assistant","Text":"a"}]}
    ), "t");
    store.pending_history = 42;
    store.history_requested = true;
    store.loading_older = true;
    var result = worker.Completion{ .allocator = a, .ticket = 41, .history_floor = 65536, .method = "history", .outcome = .{ .history_loaded = error.InvalidHistoryOrder } };
    try store.consumeCompletion(&result);
    try t.expect(store.loading_older and !store.history_failed);
    result.ticket = 42;
    try store.consumeCompletion(&result);
    try t.expect(store.history_failed and store.history_requested and !store.loading_older);
    try t.expectEqualStrings("a", store.timeline[0].Text);
    try store.select("p", "other");
    try store.consumeCompletion(&result);
    try t.expect(!store.history_failed and store.history_cache == null);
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
        .{ .ID = "m1", .Seq = 1, .Kind = "input", .Title = "First prompt", .Preview = "Detail 1", .StartedAt = "2026-12-17T08:15:00Z" },
        .{ .ID = "m2", .Seq = 50, .Kind = "steer", .Title = "Steer turn", .StartedAt = "2026-12-18T14:32:00Z" },
    };
    try store.applyNavMarkers(&early, "t1");
    try std.testing.expectEqual(@as(usize, 2), store.nav_markers.len);
    try std.testing.expectEqualStrings("First prompt", store.nav_markers[0].Title);
    try std.testing.expectEqualStrings("2026-12-17T08:15:00Z", store.nav_markers[0].StartedAt);
    try std.testing.expectEqualStrings("2026-12-18T14:32:00Z", store.nav_markers[1].StartedAt);
    try std.testing.expect(store.timeline_pending);

    // Full snapshot with NavMarkers replaces and clears pending flag.
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":60,"HasOlder":true,"Timeline":[{"ID":"m2","Seq":50,"Kind":"steer","Text":"Steer turn"}],"NavMarkers":[{"ID":"m1","Seq":1,"Kind":"input","Title":"First prompt","Preview":"Detail 1","StartedAt":"2026-12-17T08:15:00Z"},{"ID":"m2","Seq":50,"Kind":"steer","Title":"Steer turn","StartedAt":"2026-12-18T14:32:00Z"}]}
    ), "t1");
    try std.testing.expect(!store.timeline_pending);
    try std.testing.expect(!store.refresh_nav_markers);
    try std.testing.expectEqual(@as(usize, 2), store.nav_markers.len);
    try std.testing.expectEqualStrings("2026-12-17T08:15:00Z", store.nav_markers[0].StartedAt);

    // Streaming deltas without NavMarkers retain existing markers.
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":61,"TimelineDelta":true,"Timeline":[{"ID":"a1","Seq":51,"Kind":"assistant","Text":"hi"}]}
    ), "t1");
    try std.testing.expectEqual(@as(usize, 2), store.nav_markers.len);
    try std.testing.expectEqualStrings("2026-12-17T08:15:00Z", store.nav_markers[0].StartedAt);

    // Switching threads clears nav markers and marks refresh_nav_markers for the new thread.
    try store.select("p1", "t2");
    try std.testing.expectEqual(@as(usize, 0), store.nav_markers.len);
    try std.testing.expect(store.refresh_nav_markers);
}

test "v2 RawSegments snapshots hydrate 6 domains, skip untouched domains on streaming deltas, and reset revs offline" {
    const shared = @import("shared");
    const a = std.testing.allocator;
    var store = try AppStore.init(a, "");
    defer store.deinit();
    store.setOnline(true);
    try store.select("p1", "t1");

    // 1) Initial full v2 RawSegments hydration across all 5 domains + timeline.
    var enc: shared.frame.RawSegmentsEncoder = .{};
    defer enc.deinit(a);
    try enc.begin(a, 10, 2);
    try enc.addSegment(a, .{ .domain = .projects, .rev = 3, .bytes = "[{\"ID\":\"p1\",\"Name\":\"Alpha\",\"Path\":\"/a\"}]" });
    try enc.addSegment(a, .{ .domain = .threads, .rev = 5, .bytes = "[{\"ID\":\"t1\",\"ProjectID\":\"p1\",\"Title\":\"Chat 1\"}]" });
    try enc.addSegment(a, .{ .domain = .runs, .rev = 7, .bytes = "[{\"ID\":\"r1\",\"ThreadID\":\"t1\",\"State\":\"running\",\"Epoch\":1}]" });
    try enc.addSegment(a, .{ .domain = .approvals, .rev = 2, .bytes = "[]" });
    try enc.addSegment(a, .{ .domain = .tasks, .rev = 4, .bytes = "[]" });
    try enc.addSegment(a, .{
        .domain = .timeline,
        .flags = .{ .delta = false, .has_older = true },
        .rev = 10,
        .bytes = "[{\"ID\":\"e1\",\"Seq\":1,\"Kind\":\"input\",\"Text\":\"hi\"},{\"ID\":\"e2\",\"Seq\":2,\"Kind\":\"assistant\",\"Text\":\"part 1\"}]",
    });

    const d1 = try worker.decodeRawSegments(a, enc.finish());
    const d1_text_ptr = d1.timeline.?.value.?[0].Text.ptr;
    try store.applySnapshotV2(d1, "t1");
    try std.testing.expect(store.snapshot_is_v2);
    try std.testing.expectEqual([6]u64{ 3, 5, 7, 2, 4, 2 }, store.known_revs);
    try std.testing.expectEqual(@as(usize, 1), store.snapshot.?.value.Projects.?.len);
    try std.testing.expectEqual(@as(usize, 1), store.snapshot.?.value.Threads.?.len);
    try std.testing.expectEqual(@as(usize, 1), store.active_runs.len);
    try std.testing.expectEqual(@as(usize, 2), store.timeline.len);
    // Full v2 timeline adopts the pre-decoded arena directly with zero string copy.
    try std.testing.expectEqual(d1_text_ptr, store.timeline[0].Text.ptr);
    try std.testing.expect(store.has_older);

    const proj_ptr = store.snapshot.?.value.Projects.?.ptr;
    const thread_ptr = store.snapshot.?.value.Threads.?.ptr;
    const runs_ptr = store.snapshot.?.value.Runs.?.ptr;
    const sidebar_rev = store.dirty_sidebar;
    const chat_rev = store.dirty_chat;

    // 2) Streaming delta carrying ONLY the 1 changed tail timeline entry (all 5 domains omitted).
    try enc.begin(a, 11, 2);
    try enc.addSegment(a, .{
        .domain = .timeline,
        .flags = .{ .delta = true, .has_older = false },
        .rev = 11,
        .bytes = "[{\"ID\":\"e2\",\"Seq\":2,\"Kind\":\"assistant\",\"Text\":\"part 1 + part 2\"}]",
    });
    const d2 = try worker.decodeRawSegments(a, enc.finish());
    try store.applySnapshotV2(d2, "t1");
    // Untouched domains keep the exact same allocations/pointers and sidebar stays clean!
    try std.testing.expectEqual(proj_ptr, store.snapshot.?.value.Projects.?.ptr);
    try std.testing.expectEqual(thread_ptr, store.snapshot.?.value.Threads.?.ptr);
    try std.testing.expectEqual(runs_ptr, store.snapshot.?.value.Runs.?.ptr);
    try std.testing.expectEqual(sidebar_rev, store.dirty_sidebar);
    try std.testing.expect(store.dirty_chat > chat_rev);
    try std.testing.expectEqual(chat_rev, store.tail_delta_from.?);
    try std.testing.expectEqualStrings("part 1 + part 2", store.timeline[1].Text);
    try std.testing.expect(store.has_older);

    // 3) Selective single-domain update (runs completes; projects/threads remain pinned).
    try enc.begin(a, 12, 2);
    try enc.addSegment(a, .{ .domain = .runs, .rev = 8, .bytes = "[{\"ID\":\"r1\",\"ThreadID\":\"t1\",\"State\":\"completed\",\"Epoch\":1}]" });
    const d3 = try worker.decodeRawSegments(a, enc.finish());
    try store.applySnapshotV2(d3, "t1");
    try std.testing.expectEqual(proj_ptr, store.snapshot.?.value.Projects.?.ptr);
    try std.testing.expectEqual(thread_ptr, store.snapshot.?.value.Threads.?.ptr);
    try std.testing.expectEqual(@as(usize, 0), store.active_runs.len);
    try std.testing.expectEqual(@as(u64, 8), store.known_revs[2]);
    try std.testing.expect(store.dirty_sidebar > sidebar_rev);

    // 4) dropThread clears threads rev so next v2 snapshot reconciles; offline clears all revs.
    try store.dropThread("t1");
    try std.testing.expectEqual(@as(u64, 0), store.known_revs[1]);
    try std.testing.expectEqual(@as(usize, 0), store.snapshot.?.value.Threads.?.len);
    store.setOnline(false);
    try std.testing.expectEqual([6]u64{ 0, 0, 0, 0, 0, 0 }, store.known_revs);
}

test "Issue #61: event gaps, sequence rollbacks, queued sends, and lagging snapshots always reconcile" {
    const a = std.testing.allocator;
    var store = try AppStore.init(a, "");
    defer store.deinit();
    store.setOnline(true);
    try store.select("p1", "t1");
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":10,"Runs":[{"ID":"r1","ThreadID":"t1","State":"running"}],"Timeline":[{"ID":"e1","Seq":1,"Kind":"input","Text":"hi"}]}
    ), "t1");
    store.event_cursor = 10;
    store.known_revs = .{ 1, 2, 3, 4, 5, 6 };
    store.refresh_snapshot = false;

    // 1. Queued send acknowledgement clears threads/runs revs and marks dirty for immediate snapshot reconciliation.
    const rev_before_q = store.dirty_chat;
    try store.acceptSentRun("{\"ID\":\"q1\",\"ThreadID\":\"t1\",\"State\":\"queued\"}");
    try std.testing.expect(store.refresh_snapshot);
    try std.testing.expectEqual(@as(u64, 0), store.known_revs[1]);
    try std.testing.expectEqual(@as(u64, 0), store.known_revs[2]);
    try std.testing.expect(store.dirty_chat != rev_before_q);

    // 2. Event sequence gap on an ignored event (`BotChanged`) still invalidates cursors/revs and requests full snapshot.
    store.known_revs = .{ 1, 2, 3, 4, 5, 6 };
    store.timeline_cutoff = 10;
    store.refresh_snapshot = false;
    store.applyEvent(.{ .seq = 15, .kind = "BotChanged", .thread_id = "t1" });
    try std.testing.expectEqual(@as(i64, 15), store.event_cursor);
    try std.testing.expectEqual(@as(i64, 0), store.timeline_cutoff);
    try std.testing.expectEqual([6]u64{ 0, 0, 0, 0, 0, 0 }, store.known_revs);
    try std.testing.expect(store.refresh_snapshot);

    // 3. Snapshot whose CutoffSeq trails already-observed event_cursor keeps refresh_snapshot = true to catch up.
    store.refresh_snapshot = false;
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":12,"Runs":[{"ID":"r1","ThreadID":"t1","State":"running"}],"Timeline":[{"ID":"e1","Seq":1,"Kind":"input","Text":"hi"}]}
    ), "t1");
    try std.testing.expectEqual(@as(i64, 12), store.timeline_cutoff);
    try std.testing.expect(store.refresh_snapshot);

    // Snapshot caught up to event_cursor does not re-request unnecessarily.
    store.refresh_snapshot = false;
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":15,"Runs":[{"ID":"r1","ThreadID":"t1","State":"running"}],"Timeline":[{"ID":"e1","Seq":1,"Kind":"input","Text":"hi"}]}
    ), "t1");
    try std.testing.expect(!store.refresh_snapshot);

    // 4. Event sequence rollback (e.g. restarted daemon with fresh DB) resets cursors/revs and forces full snapshot.
    store.known_revs = .{ 9, 9, 9, 9, 9, 9 };
    store.refresh_snapshot = false;
    const rb_batch = try p.parse(?[]const p.DaemonEvent, a, "[{\"seq\":2,\"kind\":\"RunStarted\",\"thread_id\":\"t1\",\"run_id\":\"r2\"}]");
    defer rb_batch.deinit();
    try store.consumeCompletion(&.{
        .allocator = a,
        .outcome = .{ .events = rb_batch },
    });
    try std.testing.expectEqual(@as(i64, 2), store.event_cursor);
    try std.testing.expectEqual(@as(i64, 0), store.timeline_cutoff);
    try std.testing.expectEqual([6]u64{ 0, 0, 0, 0, 0, 0 }, store.known_revs);
    try std.testing.expect(store.refresh_snapshot);
}
