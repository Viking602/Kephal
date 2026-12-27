//! Thread-unified Subagent Coordinator, Shared-Workspace File Claims, Sibling Messaging,
//! Ask-User Interactive Cards, and Published Artifacts.
//! Replaces ~7,500 LOC of Go `subagent.go` + `collab.go` + `ask_user.go` + `handoff.go`.
const std = @import("std");
const shared = @import("shared");
const Allocator = std.mem.Allocator;

pub const FileClaim = struct {
    path: []u8,
    owner_thread: []u8,
    note: []u8,
};

pub const SiblingMessage = struct {
    id: []u8,
    sender_thread: []u8,
    target_thread: []u8,
    text: []u8,
    read: bool = false,
};

/// A delegated child session. The child thread and its runs live in the store; the
/// record links them to the parent thread. State and output are read from the
/// child's latest run, so the store stays the single source of truth.
pub const SubagentRecord = struct {
    id: []u8,
    parent_thread: []u8,
    child_thread: []u8,
    /// The run that the last start or follow-up created on the child thread.
    run_id: []u8,
    agent: []u8,
    model: []u8,
    effort: []u8,
    read_only: bool,
    /// True once the subagent's live runtime slot/resources have been closed after completion or cancellation.
    closed: bool = false,
};

/// A question from the ask_user agent tool. The approval row in the store is what
/// the GUI shows; this entry is what the waiting tool call blocks on.
pub const AskEntry = struct {
    id: []u8,
    /// Null while the question waits; the GUI decision text after `resolve`.
    decision: ?[]u8 = null,
};

/// Questions that wait for a person. `mu` guards `entries`. The waiting tool call
/// blocks on `cv` without `actor_mu`; `resolve` runs from approval.decide.
pub const AskHub = struct {
    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    entries: std.ArrayList(AskEntry) = .empty,

    pub fn deinit(self: *AskHub, a: Allocator) void {
        for (self.entries.items) |e| freeEntry(a, e);
        self.entries.deinit(a);
    }

    fn freeEntry(a: Allocator, e: AskEntry) void {
        a.free(e.id);
        if (e.decision) |d| a.free(d);
    }

    fn indexOf(self: *AskHub, id: []const u8) ?usize {
        for (self.entries.items, 0..) |e, i| if (std.mem.eql(u8, e.id, id)) return i;
        return null;
    }

    pub fn open(self: *AskHub, a: Allocator, id: []const u8) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const owned = try a.dupe(u8, id);
        errdefer a.free(owned);
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        try self.entries.append(a, .{ .id = owned });
    }

    /// Stores the decision for a waiting question and wakes the waiter. Returns
    /// false when `id` is not a waiting question (unknown, expired or answered).
    pub fn resolve(self: *AskHub, a: Allocator, id: []const u8, decision: []const u8) !bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const i = self.indexOf(id) orelse return false;
        if (self.entries.items[i].decision != null) return false;
        self.entries.items[i].decision = try a.dupe(u8, decision);
        self.cv.broadcast(io);
        return true;
    }

    /// Waits up to `timeout_ms` for a decision. On a decision it removes the entry
    /// and returns the decision (the caller frees it). On timeout it returns null
    /// and keeps the entry, so the caller can wait again or call `remove`.
    pub fn take(self: *AskHub, a: Allocator, id: []const u8, timeout_ms: i64) ?[]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + timeout_ms;
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        while (true) {
            const i = self.indexOf(id) orelse return null;
            if (self.entries.items[i].decision) |d| {
                const e = self.entries.orderedRemove(i);
                a.free(e.id);
                return d;
            }
            const now = std.Io.Clock.awake.now(io).toMilliseconds();
            if (now >= deadline) return null;
            self.cv.waitTimeout(io, &self.mu, .{ .duration = .{ .raw = .fromMilliseconds(@min(deadline - now, 100)), .clock = .awake } }) catch {};
        }
    }

    /// Removes a question without a decision (timeout or cancel). Returns false when
    /// a decision arrived first; the caller then calls `take` to read it.
    pub fn remove(self: *AskHub, a: Allocator, id: []const u8) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const i = self.indexOf(id) orelse return true;
        if (self.entries.items[i].decision != null) return false;
        freeEntry(a, self.entries.orderedRemove(i));
        self.cv.broadcast(io);
        return true;
    }
};

pub const CollabHub = struct {
    allocator: Allocator,
    claims: std.ArrayList(FileClaim) = .empty,
    messages: std.ArrayList(SiblingMessage) = .empty,
    subagents: std.ArrayList(SubagentRecord) = .empty,
    asks: AskHub = .{},

    pub fn deinit(self: *CollabHub) void {
        const a = self.allocator;
        for (self.claims.items) |c| {
            a.free(c.path);
            a.free(c.owner_thread);
            a.free(c.note);
        }
        self.claims.deinit(a);
        for (self.messages.items) |m| {
            a.free(m.id);
            a.free(m.sender_thread);
            a.free(m.target_thread);
            a.free(m.text);
        }
        self.messages.deinit(a);
        for (self.subagents.items) |s| {
            a.free(s.id);
            a.free(s.parent_thread);
            a.free(s.child_thread);
            a.free(s.agent);
            a.free(s.model);
            a.free(s.effort);
            a.free(s.run_id);
        }
        self.subagents.deinit(a);
        self.asks.deinit(a);
    }

    fn pathsOverlap(a: []const u8, b: []const u8) bool {
        if (std.mem.eql(u8, a, b)) return true;
        if (std.mem.startsWith(u8, a, b) and a.len > b.len and a[b.len] == '/') return true;
        if (std.mem.startsWith(u8, b, a) and b.len > a.len and b[a.len] == '/') return true;
        return false;
    }

    /// Claim paths for `thread_id`. Returns JSON with `ok` and any conflicting claims held by siblings.
    pub fn claimFilesJsonAlloc(self: *CollabHub, thread_id: []const u8, paths: []const []const u8, note: []const u8) ![]u8 {
        const a = self.allocator;
        var conflicts: std.ArrayList(FileClaim) = .empty;
        defer conflicts.deinit(a);

        for (paths) |p| {
            const clean = std.mem.trim(u8, p, "/ \t\r\n");
            if (clean.len == 0) continue;
            for (self.claims.items) |existing| {
                if (!std.mem.eql(u8, existing.owner_thread, thread_id) and pathsOverlap(clean, existing.path)) {
                    try conflicts.append(a, existing);
                }
            }
        }
        if (conflicts.items.len > 0) {
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            try rb.appendRaw(a, "{\"ok\":false,\"conflicts\":[");
            for (conflicts.items, 0..) |c, i| {
                if (i > 0) try rb.appendByte(a, ',');
                var f = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &f, "path", c.path);
                try rb.fieldString(a, &f, "owner", c.owner_thread);
                try rb.fieldString(a, &f, "note", c.note);
                try rb.endObject(a);
            }
            try rb.appendRaw(a, "]}");
            return rb.buf.toOwnedSlice(a);
        }

        for (paths) |p| {
            const clean = std.mem.trim(u8, p, "/ \t\r\n");
            if (clean.len == 0) continue;
            var exists = false;
            for (self.claims.items) |*c| {
                if (std.mem.eql(u8, c.owner_thread, thread_id) and std.mem.eql(u8, c.path, clean)) {
                    exists = true;
                    break;
                }
            }
            if (!exists) {
                try self.claims.append(a, .{
                    .path = try a.dupe(u8, clean),
                    .owner_thread = try a.dupe(u8, thread_id),
                    .note = try a.dupe(u8, note),
                });
            }
        }
        return a.dupe(u8, "{\"ok\":true}");
    }

    pub fn releaseFiles(self: *CollabHub, thread_id: []const u8, paths: ?[]const []const u8) void {
        const a = self.allocator;
        var i: usize = 0;
        while (i < self.claims.items.len) {
            const c = self.claims.items[i];
            if (!std.mem.eql(u8, c.owner_thread, thread_id)) {
                i += 1;
                continue;
            }
            var should_remove = paths == null or paths.?.len == 0;
            if (!should_remove) {
                for (paths.?) |p| {
                    if (std.mem.eql(u8, std.mem.trim(u8, p, "/ \t"), c.path)) {
                        should_remove = true;
                        break;
                    }
                }
            }
            if (should_remove) {
                const rem = self.claims.orderedRemove(i);
                a.free(rem.path);
                a.free(rem.owner_thread);
                a.free(rem.note);
            } else {
                i += 1;
            }
        }
    }

    pub fn sendMessage(self: *CollabHub, sender: []const u8, target: []const u8, text: []const u8) !void {
        const a = self.allocator;
        var rnd: [8]u8 = undefined;
        std.Io.Threaded.global_single_threaded.io().randomSecure(&rnd) catch @memset(&rnd, 0x11);
        const hex = std.fmt.bytesToHex(rnd, .lower);
        try self.messages.append(a, .{
            .id = try a.dupe(u8, &hex),
            .sender_thread = try a.dupe(u8, sender),
            .target_thread = try a.dupe(u8, target),
            .text = try a.dupe(u8, text),
        });
    }

    pub fn readMessagesJsonAlloc(self: *CollabHub, thread_id: []const u8, unread_only: bool) ![]u8 {
        const a = self.allocator;
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        try rb.beginArray(a);
        var af = true;
        for (self.messages.items) |*m| {
            if (!std.mem.eql(u8, m.target_thread, thread_id)) continue;
            if (unread_only and m.read) continue;
            m.read = true;
            if (!af) try rb.appendByte(a, ',') else af = false;
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "id", m.id);
            try rb.fieldString(a, &f, "sender", m.sender_thread);
            try rb.fieldString(a, &f, "text", m.text);
            try rb.endObject(a);
        }
        try rb.endArray(a);
        return rb.buf.toOwnedSlice(a);
    }

    /// Records a child session of `parent`. Returns the new subagent ID (owned by the hub).
    pub fn spawnSubagent(self: *CollabHub, parent: []const u8, child: []const u8, run_id: []const u8, agent: []const u8, model: []const u8, effort: []const u8, read_only: bool) ![]const u8 {
        const a = self.allocator;
        var rnd: [8]u8 = undefined;
        std.Io.Threaded.global_single_threaded.io().randomSecure(&rnd) catch @memset(&rnd, 0x22);
        const hex = std.fmt.bytesToHex(rnd, .lower);
        var rec: SubagentRecord = .{
            .id = try a.dupe(u8, &hex),
            .parent_thread = &.{},
            .child_thread = &.{},
            .run_id = &.{},
            .agent = &.{},
            .model = &.{},
            .effort = &.{},
            .read_only = read_only,
        };
        errdefer freeSubagent(a, rec);
        rec.parent_thread = try a.dupe(u8, parent);
        rec.child_thread = try a.dupe(u8, child);
        rec.run_id = try a.dupe(u8, run_id);
        rec.agent = try a.dupe(u8, agent);
        rec.model = try a.dupe(u8, model);
        rec.effort = try a.dupe(u8, effort);
        try self.subagents.append(a, rec);
        return rec.id;
    }

    fn freeSubagent(a: Allocator, s: SubagentRecord) void {
        a.free(s.id);
        a.free(s.parent_thread);
        a.free(s.child_thread);
        a.free(s.run_id);
        a.free(s.agent);
        a.free(s.model);
        a.free(s.effort);
    }

    /// Finds a subagent of `parent` by ID. The pointer is valid until the next spawn.
    pub fn findSubagent(self: *CollabHub, parent: []const u8, id: []const u8) ?*SubagentRecord {
        for (self.subagents.items) |*s| {
            if (std.mem.eql(u8, s.id, id) and std.mem.eql(u8, s.parent_thread, parent)) return s;
        }
        return null;
    }

    /// Finds a subagent record by its child thread ID.
    pub fn findSubagentByChild(self: *CollabHub, child_thread: []const u8) ?*SubagentRecord {
        for (self.subagents.items) |*s| {
            if (std.mem.eql(u8, s.child_thread, child_thread)) return s;
        }
        return null;
    }

    /// Marks the subagent closed and releases any file claims held by its child thread.
    pub fn closeSubagent(self: *CollabHub, rec: *SubagentRecord) void {
        rec.closed = true;
        self.releaseFiles(rec.child_thread, null);
    }

    /// Points the record at the run that a follow-up created on the child thread.
    pub fn setSubagentRun(self: *CollabHub, rec: *SubagentRecord, run_id: []const u8) !void {
        const owned = try self.allocator.dupe(u8, run_id);
        self.allocator.free(rec.run_id);
        rec.run_id = owned;
        rec.closed = false;
    }
};

test "CollabHub file claim overlap conflict detection and sibling messaging" {
    const a = std.testing.allocator;
    var hub: CollabHub = .{ .allocator = a };
    defer hub.deinit();

    const r1 = try hub.claimFilesJsonAlloc("t1", &.{"gui/src/views"}, "ZUI work");
    defer a.free(r1);
    try std.testing.expectEqualStrings("{\"ok\":true}", r1);

    // Overlapping child path claimed by another thread must return conflict!
    const r2 = try hub.claimFilesJsonAlloc("t2", &.{"gui/src/views/settings/mod.zig"}, "other");
    defer a.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "\"ok\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, r2, "\"owner\":\"t1\"") != null);

    hub.releaseFiles("t1", null);
    const r3 = try hub.claimFilesJsonAlloc("t2", &.{"gui/src/views/settings/mod.zig"}, "now free");
    defer a.free(r3);
    try std.testing.expectEqualStrings("{\"ok\":true}", r3);

    try hub.sendMessage("t1", "t2", "hello sibling");
    const msgs = try hub.readMessagesJsonAlloc("t2", true);
    defer a.free(msgs);
    try std.testing.expect(std.mem.indexOf(u8, msgs, "hello sibling") != null);
    const msgs2 = try hub.readMessagesJsonAlloc("t2", true);
    defer a.free(msgs2);
    try std.testing.expectEqualStrings("[]", msgs2);
}
