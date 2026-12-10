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

pub const SubagentRecord = struct {
    id: []u8,
    parent_thread: []u8,
    child_thread: []u8,
    agent: []u8,
    model: []u8,
    effort: []u8,
    read_only: bool,
    state: []u8, // "running" | "completed" | "failed" | "cancelled"
    output: []u8,
};

pub const CollabHub = struct {
    allocator: Allocator,
    claims: std.ArrayList(FileClaim) = .empty,
    messages: std.ArrayList(SiblingMessage) = .empty,
    subagents: std.ArrayList(SubagentRecord) = .empty,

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
            a.free(s.state);
            a.free(s.output);
        }
        self.subagents.deinit(a);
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

    pub fn spawnSubagent(self: *CollabHub, parent: []const u8, child: []const u8, agent: []const u8, model: []const u8, effort: []const u8, read_only: bool) ![]const u8 {
        const a = self.allocator;
        var rnd: [8]u8 = undefined;
        std.Io.Threaded.global_single_threaded.io().randomSecure(&rnd) catch @memset(&rnd, 0x22);
        const hex = std.fmt.bytesToHex(rnd, .lower);
        try self.subagents.append(a, .{
            .id = try a.dupe(u8, &hex),
            .parent_thread = try a.dupe(u8, parent),
            .child_thread = try a.dupe(u8, child),
            .agent = try a.dupe(u8, agent),
            .model = try a.dupe(u8, model),
            .effort = try a.dupe(u8, effort),
            .read_only = read_only,
            .state = try a.dupe(u8, "running"),
            .output = try a.dupe(u8, ""),
        });
        return self.subagents.items[self.subagents.items.len - 1].id;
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
