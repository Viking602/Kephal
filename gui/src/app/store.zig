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
    history_rows: std.ArrayList(p.Entry) = .empty,
    active_runs: []const p.Run = &.{},
    settings: ?Parsed(p.SettingsState) = null,
    cli_capabilities: ?Parsed(p.CliTerminalCapabilities) = null,
    storage: ?Parsed(p.StorageStats) = null,
    usage: ?Parsed(p.UsageStats) = null,
    daemon: ?Parsed(p.ConnectInfo) = null,
    daemon_pid: ?u32 = null,
    connected: bool = false,
    explicitly_offline: bool = false,
    outdated_version: bool = false,
    last_error: ?anyerror = null,
    event_cursor: i64 = 0,
    timeline_cutoff: i64 = 0,
    generation: u64 = 0,
    dirty_sidebar: u64 = 0,
    dirty_chat: u64 = 0,
    dirty_settings: u64 = 0,
    dirty_workspace: u64 = 0,
    dirty_any: u64 = 0,
    refresh_snapshot: bool = true,
    retry_on_poll: bool = false,
    retry_settings_on_poll: bool = false,
    refresh_settings: bool = false,
    refresh_catalog: bool = false,
    refresh_info: bool = false,
    pending_snapshot: ?u64 = null,
    on_result: ?*const fn (?*anyopaque, *const worker.Completion) void = null,
    result_context: ?*anyopaque = null,

    pub fn init(a: Allocator, local_build: []const u8) !AppStore {
        return .{ .allocator = a, .local_build = try a.dupe(u8, local_build) };
    }
    pub fn deinit(self: *AppStore) void {
        inline for (.{ "snapshot", "settings", "cli_capabilities", "storage", "usage", "daemon" }) |f|
            if (@field(self, f)) |parsed| parsed.deinit();
        self.allocator.free(self.active_thread);
        self.allocator.free(self.active_project);
        self.allocator.free(self.local_build);
        self.history_rows.deinit(self.allocator);
    }
    const Dirty = struct { sidebar: bool = false, chat: bool = false, settings: bool = false, workspace: bool = false };
    fn mark(self: *AppStore, flags: Dirty) void {
        self.generation += 1;
        self.dirty_any = self.generation;
        inline for (.{ "sidebar", "chat", "settings", "workspace" }) |name|
            if (@field(flags, name)) {
                @field(self, "dirty_" ++ name) = self.generation;
            };
    }
    pub fn select(self: *AppStore, project: []const u8, thread: []const u8) !void {
        if (same(self.active_project, project) and same(self.active_thread, thread)) return;
        const next_thread = try self.allocator.dupe(u8, thread);
        errdefer self.allocator.free(next_thread);
        const next_project = try self.allocator.dupe(u8, project);
        self.allocator.free(self.active_project);
        self.allocator.free(self.active_thread);
        self.active_project = next_project;
        self.active_thread = next_thread;
        self.timeline = &.{};
        self.history_rows.clearRetainingCapacity();
        self.has_older = false;
        self.loading_older = false;
        self.pending_history = null;
        self.oldest_seq = 0;
        self.timeline_cutoff = 0;
        if (self.snapshot) |*snap| {
            snap.value.Timeline = null;
            snap.value.HasOlder = false;
        }
        self.refresh_snapshot = true;
        self.mark(.{ .sidebar = true, .chat = true, .workspace = true });
    }

    /// Removes a thread that the daemon deleted from the current snapshot, so its row goes at once.
    /// The snapshot that the `ThreadDeleted` event asks for confirms the removal.
    pub fn dropThread(self: *AppStore, id: []const u8) !void {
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
        if (empty_delta) {
            // Keep the retained rows in place for a cursor-only poll.
            next.value.Timeline = self.timeline;
            next.value.HasOlder = self.has_older;
        } else if (next.value.TimelineDelta) {
            const older = self.has_older;
            const floor = if (older and self.timeline.len > 0) self.timeline[0].Seq else 0;
            next.value.Timeline = try mergeRows(a, self.timeline, next.value.Timeline orelse &.{}, floor);
            next.value.HasOlder = older;
        } else if (next.value.HasOlder and self.timeline_cutoff != 0) {
            const fresh = next.value.Timeline orelse &.{};
            if (fresh.len > 0) {
                var keep: usize = 0;
                while (keep < self.timeline.len and self.timeline[keep].Seq < fresh[0].Seq) keep += 1;
                // Only a shared boundary proves the retained prefix is contiguous.
                if (keep < self.timeline.len and self.timeline[keep].Seq == fresh[0].Seq) {
                    next.value.Timeline = try mergeRows(a, self.timeline[0..keep], fresh, 0);
                    next.value.HasOlder = self.has_older;
                }
            }
        }
        var dirty = Dirty{ .sidebar = true, .chat = true, .workspace = true };
        if (self.snapshot) |old| {
            const x = old.value;
            const y = next.value;
            const runs_changed = !equalItems(x.Runs, y.Runs);
            const tasks_changed = !equalItems(x.Tasks, y.Tasks);
            const threads_changed = !equalItems(x.Threads, y.Threads);
            const projects_changed = !equalItems(x.Projects, y.Projects);
            dirty.sidebar = runs_changed or tasks_changed or threads_changed or projects_changed;
            dirty.chat = dirty.sidebar or !contentEqual(self.timeline, y.Timeline orelse &.{}) or
                !contentEqual(@as(p.Map(p.ThreadTimeline), x.ExtraTimelines orelse .{}), y.ExtraTimelines orelse .{}) or !equalItems(x.Approvals, y.Approvals) or self.has_older != y.HasOlder;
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
        var runs: std.ArrayList(p.Run) = .empty;
        for (next.value.Runs orelse &.{}) |run| if (!self.explicitly_offline and active(run.State)) {
            try runs.append(a, run);
        };
        if (empty_delta and self.timeline.len != 0) next.value.Timeline = try copyRow(a, self.timeline);
        if (self.snapshot) |old| old.deinit();
        self.snapshot = next;
        self.history_rows.clearRetainingCapacity();
        self.timeline_cutoff = next.value.CutoffSeq;
        self.timeline = next.value.Timeline orelse &.{};
        self.has_older = next.value.HasOlder;
        self.oldest_seq = if (self.timeline.len > 0) self.timeline[0].Seq else 0;
        self.active_runs = runs.items;
        self.mark(dirty);
    }

    pub fn applyEvent(self: *AppStore, ev: p.DaemonEvent) void {
        if (ev.seq <= self.event_cursor) return;
        self.event_cursor = ev.seq;
        const settings_changed = same(ev.kind, "SettingsUpdated") or same(ev.kind, "QuotaUpdated");
        const foreground = ev.thread_id.len == 0 or same(ev.thread_id, self.active_thread);
        const ws = same(ev.kind, "browser.updated") or same(ev.kind, "DAGRunUpdated") or
            (foreground and (same(ev.kind, "RunFinished") or same(ev.kind, "FileSaved") or same(ev.kind, "TurnChanges")));
        self.refresh_snapshot = true;
        self.refresh_settings = self.refresh_settings or same(ev.kind, "SettingsUpdated");
        self.mark(.{ .sidebar = true, .chat = foreground, .settings = settings_changed, .workspace = ws });
    }

    fn setOnline(self: *AppStore, online: bool) void {
        self.explicitly_offline = !online;
        const cleared = !online and self.active_runs.len != 0;
        if (!online) self.active_runs = &.{};
        if (self.connected == online) {
            if (cleared) self.mark(.{ .sidebar = true, .chat = true });
            return;
        }
        self.connected = online;
        self.timeline_cutoff = 0;
        if (online) {
            self.refresh_snapshot = true;
            self.refresh_info = true;
            self.refresh_settings = true;
            self.refresh_catalog = true;
        } else {
            self.event_cursor = 0;
            self.pending_history = null;
            self.loading_older = false;
        }
        self.mark(.{ .sidebar = true, .chat = true, .settings = true });
    }

    pub fn consumeCompletion(self: *AppStore, item: *const worker.Completion) !void {
        if (self.pending_snapshot == item.ticket) self.pending_snapshot = null;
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
                self.retry_on_poll = false;
                self.retry_settings_on_poll = false;
            },
            .events => |batch| {
                self.retry_on_poll = false;
                self.retry_settings_on_poll = false;
                self.setOnline(true);
                for (batch.value orelse &.{}) |ev| self.applyEvent(ev);
            },
            .rpc => |outcome| {
                const result = try outcome;
                const was_online = self.connected;
                if (!self.explicitly_offline) self.setOnline(true);
                if (result.response.value.@"error" != null) return error.RemoteError;
                if (same(item.method, "snapshot") or same(item.method, "history")) {
                    const scope = try p.parse(p.HistoryParams, self.allocator, item.params_json);
                    defer scope.deinit();
                    if (!same(self.active_thread, scope.value.ThreadID)) return;
                    if (same(item.method, "snapshot")) {
                        try self.applySnapshot(try result.decode(p.Snapshot, self.allocator), scope.value.ThreadID);
                        if (!was_online) self.refresh_snapshot = false;
                    } else if (self.snapshot) |*snap| {
                        if (scope.value.Before != self.oldest_seq or !self.has_older) return;
                        const a = snap.arena.allocator();
                        const history = try std.json.parseFromSliceLeaky(p.History, a, result.response.value.result.bytes, p.parse_options);
                        // Pages are chronological. An overlapping boundary belongs
                        // to the live snapshot. Keep parsed row contents in its arena
                        // and reuse the contiguous index as the reader pages back.
                        const entries = history.Entries orelse &.{};
                        const count = for (entries, 0..) |row, i| {
                            if (row.Seq >= scope.value.Before) break i;
                        } else entries.len;
                        if (self.history_rows.items.len == 0)
                            try self.history_rows.appendSlice(self.allocator, self.timeline);
                        try self.history_rows.insertSlice(self.allocator, 0, entries[0..count]);
                        self.timeline = self.history_rows.items;
                        snap.value.Timeline = self.timeline;
                        self.oldest_seq = if (self.timeline.len > 0) self.timeline[0].Seq else 0;
                        self.has_older = history.HasOlder and self.oldest_seq < scope.value.Before;
                        snap.value.HasOlder = self.has_older;
                        self.mark(.{ .chat = true });
                    }
                } else inline for (.{
                    .{ "ping", "daemon", p.ConnectInfo },                                   .{ "settings.get", "settings", p.SettingsState },
                    .{ "settings.save", "settings", p.SettingsState },                      .{ "usage.stats", "usage", p.UsageStats },
                    .{ "storage.stats", "storage", p.StorageStats },                        .{ "tern.config.get", "cli_capabilities", p.CliTerminalCapabilities },
                    .{ "tern.config.save", "cli_capabilities", p.CliTerminalCapabilities },
                }) |spec| {
                    if (same(item.method, spec[0])) {
                        const parsed = try result.decode(spec[2], self.allocator);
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
            const own_snapshot = self.pending_snapshot == item.ticket;
            self.consumeCompletion(item) catch |err| {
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
            self.pending_snapshot = try queue.submit("snapshot", "", body, 10000);
            self.refresh_snapshot = false;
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
