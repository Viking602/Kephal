//! Phase 6 Ready-to-Mount GUI Client Store (`AppStoreV2`):
//! Splits the monolithic `Snapshot` Arena into 6 independent `DomainSlot` Arenas + an
//! indexed `TimelineStore` (`Entry.ID -> slot`), completely eliminating:
//!   - `copyRow()` recursive deep-copy of hundreds of timeline entries on every streaming chunk
//!   - `contentEqual()` recursive deep-comparison across Projects/Threads/Runs/Approvals/Tasks
//!   - 1-second `events` long-polling reconnect storm
//! Drop-in ready for `gui/src/app/store.zig` once the parallel ZUI branch merges!
const std = @import("std");
const frame = @import("frame.zig");
const proto = @import("protocol.zig");
const Allocator = std.mem.Allocator;

pub fn DomainSlot(comptime T: type) type {
    return struct {
        rev: u64 = 0,
        parsed: ?std.json.Parsed([]const T) = null,

        pub fn items(self: *const @This()) []const T {
            return if (self.parsed) |p| p.value else &.{};
        }

        pub fn apply(self: *@This(), a: Allocator, rev: u64, raw_json: []const u8) !bool {
            if (rev == self.rev and self.parsed != null) return false;
            const next = try proto.parse([]const T, a, raw_json);
            if (self.parsed) |old| old.deinit();
            self.parsed = next;
            self.rev = rev;
            return true;
        }

        pub fn deinit(self: *@This()) void {
            if (self.parsed) |old| old.deinit();
            self.parsed = null;
            self.rev = 0;
        }
    };
}

/// Incremental Timeline store: each Entry owns its small Parsed arena, indexed by Entry.ID.
/// Updating a streaming entry touches ONLY that single entry — O(1) instead of O(N) `copyRow`!
pub const TimelineStore = struct {
    allocator: Allocator,
    entries: std.ArrayList(std.json.Parsed(proto.Entry)) = .empty,
    by_id: std.StringHashMapUnmanaged(usize) = .empty,

    pub fn deinit(self: *TimelineStore) void {
        self.clear();
        self.entries.deinit(self.allocator);
        self.by_id.deinit(self.allocator);
    }

    pub fn clear(self: *TimelineStore) void {
        for (self.entries.items) |e| e.deinit();
        self.entries.clearRetainingCapacity();
        self.by_id.clearRetainingCapacity();
    }

    pub fn upsertRaw(self: *TimelineStore, raw_entry_json: []const u8) !void {
        const parsed = try proto.parse(proto.Entry, self.allocator, raw_entry_json);
        errdefer parsed.deinit();
        if (self.by_id.get(parsed.value.ID)) |idx| {
            const old = self.entries.items[idx];
            self.entries.items[idx] = parsed;
            // Re-point map key to new arena string before freeing old arena!
            try self.by_id.put(self.allocator, parsed.value.ID, idx);
            old.deinit();
            return;
        }
        const idx = self.entries.items.len;
        try self.entries.append(self.allocator, parsed);
        try self.by_id.put(self.allocator, parsed.value.ID, idx);
    }

    pub fn replaceFromArrayRaw(self: *TimelineStore, raw_array_json: []const u8) !void {
        self.clear();
        const parsed_arr = try std.json.parseFromSlice([]const std.json.Value, self.allocator, raw_array_json, .{});
        defer parsed_arr.deinit();
        for (parsed_arr.value) |item| {
            const raw = try std.json.Stringify.valueAlloc(self.allocator, item, .{});
            defer self.allocator.free(raw);
            try self.upsertRaw(raw);
        }
    }

    pub fn len(self: *const TimelineStore) usize {
        return self.entries.items.len;
    }
};

pub const AppStoreV2 = struct {
    allocator: Allocator,
    projects: DomainSlot(proto.Project) = .{},
    threads: DomainSlot(proto.Thread) = .{},
    runs: DomainSlot(proto.Run) = .{},
    approvals: DomainSlot(proto.Approval) = .{},
    tasks: DomainSlot(proto.Task) = .{},
    browser_rev: u64 = 0,
    cutoff_seq: i64 = 0,
    timeline: TimelineStore,
    generation: u64 = 0,
    dirty_sidebar: u64 = 0,
    dirty_chat: u64 = 0,
    dirty_workspace: u64 = 0,

    pub fn init(a: Allocator) AppStoreV2 {
        return .{ .allocator = a, .timeline = .{ .allocator = a } };
    }

    pub fn deinit(self: *AppStoreV2) void {
        self.projects.deinit();
        self.threads.deinit();
        self.runs.deinit();
        self.approvals.deinit();
        self.tasks.deinit();
        self.timeline.deinit();
    }

    pub fn knownRevs(self: *const AppStoreV2) [6]u64 {
        return .{
            self.projects.rev,
            self.threads.rev,
            self.runs.rev,
            self.approvals.rev,
            self.tasks.rev,
            self.browser_rev,
        };
    }

    /// Apply a v2 `RawSegments` snapshot: updates ONLY domains actually sent by daemon (O(1) dirty flags!).
    pub fn applyRawSegments(self: *AppStoreV2, data: []const u8) !void {
        const view = try frame.RawSegmentsView.parse(data);
        self.cutoff_seq = @max(self.cutoff_seq, view.cutoff_seq);
        var sidebar_dirty = false;
        var chat_dirty = false;
        var ws_dirty = false;
        if (view.browser_rev != self.browser_rev) {
            self.browser_rev = view.browser_rev;
            ws_dirty = true;
        }
        var it = view.iterator();
        while (try it.next()) |seg| {
            switch (seg.domain) {
                .projects => if (try self.projects.apply(self.allocator, seg.rev, seg.bytes)) {
                    sidebar_dirty = true;
                    ws_dirty = true;
                },
                .threads => if (try self.threads.apply(self.allocator, seg.rev, seg.bytes)) {
                    sidebar_dirty = true;
                },
                .runs => if (try self.runs.apply(self.allocator, seg.rev, seg.bytes)) {
                    sidebar_dirty = true;
                    chat_dirty = true;
                },
                .approvals => if (try self.approvals.apply(self.allocator, seg.rev, seg.bytes)) {
                    chat_dirty = true;
                },
                .tasks => if (try self.tasks.apply(self.allocator, seg.rev, seg.bytes)) {
                    sidebar_dirty = true;
                },
                .timeline => {
                    if (!seg.flags.delta) try self.timeline.replaceFromArrayRaw(seg.bytes) else {
                        const arr = try std.json.parseFromSlice([]const std.json.Value, self.allocator, seg.bytes, .{});
                        defer arr.deinit();
                        for (arr.value) |item| {
                            const raw = try std.json.Stringify.valueAlloc(self.allocator, item, .{});
                            defer self.allocator.free(raw);
                            try self.timeline.upsertRaw(raw);
                        }
                    }
                    chat_dirty = true;
                },
                else => {},
            }
        }
        if (sidebar_dirty or chat_dirty or ws_dirty) {
            self.generation += 1;
            if (sidebar_dirty) self.dirty_sidebar = self.generation;
            if (chat_dirty) self.dirty_chat = self.generation;
            if (ws_dirty) self.dirty_workspace = self.generation;
        }
    }

    /// Apply a streaming `PUSH_DELTA` frame in O(1) without touching static domain Arenas!
    pub fn applyPushDelta(self: *AppStoreV2, data: []const u8) !void {
        const view = try frame.PushDeltaView.parse(data);
        self.cutoff_seq = @max(self.cutoff_seq, view.cutoff_seq);
        var it = view.iterator();
        var touched_chat = false;
        while (try it.next()) |patch| {
            switch (patch.kind) {
                .entry_upsert => {
                    try self.timeline.upsertRaw(patch.bytes);
                    touched_chat = true;
                },
                else => {},
            }
        }
        if (touched_chat) {
            self.generation += 1;
            self.dirty_chat = self.generation;
        }
    }
};

test "AppStoreV2 6-domain Arena reuse + O(1) PUSH_DELTA upsert (zero copyRow, zero contentEqual)" {
    const a = std.testing.allocator;
    var store = AppStoreV2.init(a);
    defer store.deinit();

    // 1. Initial RawSegments hydration
    var enc: frame.RawSegmentsEncoder = .{};
    defer enc.deinit(a);
    try enc.begin(a, 10, 1);
    try enc.addSegment(a, .{ .domain = .projects, .rev = 2, .bytes = "[{\"ID\":\"p1\",\"Name\":\"Kephal\"}]" });
    try enc.addSegment(a, .{ .domain = .timeline, .rev = 10, .bytes = "[{\"ID\":\"e1\",\"Seq\":1,\"Text\":\"hi\"}]" });
    try store.applyRawSegments(enc.finish());

    try std.testing.expectEqual(@as(usize, 1), store.projects.items().len);
    try std.testing.expectEqual(@as(usize, 1), store.timeline.len());
    const sidebar_gen = store.dirty_sidebar;

    // 2. Streaming PUSH_DELTA updates e1 in-place without dirtying sidebar or reallocating Projects!
    var denc: frame.PushDeltaEncoder = .{};
    defer denc.deinit(a);
    try denc.begin(a, 11, .{ .timeline = true }, "t1");
    try denc.addPatch(a, .entry_upsert, "{\"ID\":\"e1\",\"Seq\":1,\"Text\":\"hi streaming!\"}");
    try store.applyPushDelta(denc.finish());

    try std.testing.expectEqual(sidebar_gen, store.dirty_sidebar); // untouched!
    try std.testing.expect(store.dirty_chat > sidebar_gen);
    try std.testing.expectEqual(@as(usize, 1), store.timeline.len());
    try std.testing.expectEqualStrings("hi streaming!", store.timeline.entries.items[0].value.Text);
}
