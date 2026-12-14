//! Terminal split panes: the binary layout tree and the pane set of one terminal.
//!
//! Wire contract: docs/terminal-panes.md. This ports the Go layout logic
//! (internal/terminal/session.go: Split, ClosePane, Focus, Ratio, replaceLayout).
//! A terminal is a session terminal (`terminal.*`, key ThreadID) or a CLI tab
//! (`tern.pty.*`, key block_id). Each pane is one PtySession.
//! The PtyManager mutex protects every PaneGroup. The streams read the layout
//! revision and the active pane from atomics on each PtySession (PtySession.noteLayout).
const std = @import("std");
const shared = @import("shared");
const pty = @import("pty.zig");

const Allocator = std.mem.Allocator;
const RawBuilder = shared.json_raw.RawBuilder;
const PtySession = pty.PtySession;

/// A terminal has 1 to 8 panes.
pub const max_panes: usize = 8;
pub const min_ratio: f64 = 0.15;
pub const max_ratio: f64 = 0.85;

pub const Error = error{ PaneLimit, PaneNotFound, LastPane, InvalidParams };

/// Layout node. A leaf holds a pane ID. A split holds two children.
pub const Node = union(enum) {
    pane: u32,
    split: *Split,

    pub fn deinit(self: Node, a: Allocator) void {
        switch (self) {
            .pane => {},
            .split => |s| {
                s.a.deinit(a);
                s.b.deinit(a);
                a.destroy(s);
            },
        }
    }
};

/// `vertical` true is a top/bottom split ("Split below"). `ratio` is the share of `a`.
pub const Split = struct {
    id: u32,
    vertical: bool,
    ratio: f64,
    a: Node,
    b: Node,
};

pub fn containsPane(node: Node, id: u32) bool {
    return switch (node) {
        .pane => |p| p == id,
        .split => |s| containsPane(s.a, id) or containsPane(s.b, id),
    };
}

/// The first pane in tree order (left/top first).
pub fn firstPane(node: Node) u32 {
    return switch (node) {
        .pane => |p| p,
        .split => |s| firstPane(s.a),
    };
}

/// Pane IDs in tree order. `out` must hold max_panes items.
pub fn collectPanes(node: Node, out: []u32, n: *usize) void {
    switch (node) {
        .pane => |p| {
            if (n.* < out.len) {
                out[n.*] = p;
                n.* += 1;
            }
        },
        .split => |s| {
            collectPanes(s.a, out, n);
            collectPanes(s.b, out, n);
        },
    }
}

pub fn findSplit(node: Node, id: u32) ?*Split {
    return switch (node) {
        .pane => null,
        .split => |s| if (s.id == id) s else (findSplit(s.a, id) orelse findSplit(s.b, id)),
    };
}

/// Replaces the leaf of `pane_id` with {split, ratio 0.5, vertical, a: old leaf, b: new leaf}.
/// Returns false when no leaf matches.
pub fn splitLeaf(a: Allocator, node: *Node, pane_id: u32, split_id: u32, new_pane: u32, vertical: bool) Allocator.Error!bool {
    switch (node.*) {
        .pane => |p| {
            if (p != pane_id) return false;
            const s = try a.create(Split);
            s.* = .{ .id = split_id, .vertical = vertical, .ratio = 0.5, .a = .{ .pane = p }, .b = .{ .pane = new_pane } };
            node.* = .{ .split = s };
            return true;
        },
        .split => |s| {
            if (try splitLeaf(a, &s.a, pane_id, split_id, new_pane, vertical)) return true;
            return splitLeaf(a, &s.b, pane_id, split_id, new_pane, vertical);
        },
    }
}

/// Removes the leaf of `pane_id`. Its sibling takes the place of the parent.
/// Returns false when no leaf matches or when the leaf is the root (the last pane).
pub fn removeLeaf(a: Allocator, node: *Node, pane_id: u32) bool {
    switch (node.*) {
        .pane => return false,
        .split => |s| {
            if (s.a == .pane and s.a.pane == pane_id) {
                node.* = s.b;
                a.destroy(s);
                return true;
            }
            if (s.b == .pane and s.b.pane == pane_id) {
                node.* = s.a;
                a.destroy(s);
                return true;
            }
            if (removeLeaf(a, &s.a, pane_id)) return true;
            return removeLeaf(a, &s.b, pane_id);
        },
    }
}

/// Clamps a split ratio to 0.15..0.85. NaN and infinity are InvalidParams.
pub fn clampRatio(r: f64) Error!f64 {
    if (!std.math.isFinite(r)) return error.InvalidParams;
    return std.math.clamp(r, min_ratio, max_ratio);
}

/// Writes a layout node. Zero fields are left out (Go omitempty).
pub fn writeNodeJson(rb: *RawBuilder, a: Allocator, node: Node) !void {
    var f = true;
    try rb.beginObject(a);
    switch (node) {
        .pane => |p| try rb.fieldInt(a, &f, "pane", p),
        .split => |s| {
            try rb.fieldInt(a, &f, "split", s.id);
            if (s.vertical) try rb.fieldBool(a, &f, "vertical", true);
            var buf: [64]u8 = undefined;
            const txt = std.fmt.bufPrint(&buf, "{d}", .{s.ratio}) catch "0.5";
            try rb.fieldRaw(a, &f, "ratio", txt);
            try rb.fieldKey(a, &f, "a");
            try writeNodeJson(rb, a, s.a);
            try rb.fieldKey(a, &f, "b");
            try writeNodeJson(rb, a, s.b);
        },
    }
    try rb.endObject(a);
}

pub const Pane = struct {
    id: u32,
    /// The group owns one reference.
    sess: *PtySession,
};

/// The panes of one terminal. The PtyManager mutex protects all fields.
pub const PaneGroup = struct {
    /// Terminal key: ThreadID ("__global__" when empty) or CLI block_id.
    key: []u8,
    /// Working directory of the terminal. Split panes start here.
    cwd: []u8,
    /// Panes in creation order. Tree order comes from `root`.
    panes: [max_panes]Pane = undefined,
    len: usize = 0,
    root: Node = .{ .pane = 1 },
    active: u32 = 1,
    next_pane: u32 = 2,
    next_split: u32 = 1,
    layout_rev: u64 = 1,

    /// Takes over the caller's reference to `first`. `first` becomes pane 1.
    pub fn create(a: Allocator, key: []const u8, cwd: []const u8, first: *PtySession) !*PaneGroup {
        const g = try a.create(PaneGroup);
        errdefer a.destroy(g);
        const key_copy = try a.dupe(u8, key);
        errdefer a.free(key_copy);
        const cwd_copy = try a.dupe(u8, cwd);
        g.* = .{ .key = key_copy, .cwd = cwd_copy };
        g.panes[0] = .{ .id = 1, .sess = first };
        g.len = 1;
        first.noteLayout(g.layout_rev, g.active);
        return g;
    }

    /// Stops every pane, drops the references and frees the group.
    pub fn destroy(self: *PaneGroup, a: Allocator, force_kill: bool) void {
        for (self.panes[0..self.len]) |p| {
            p.sess.stop(force_kill);
            p.sess.release();
        }
        self.root.deinit(a);
        a.free(self.key);
        a.free(self.cwd);
        a.destroy(self);
    }

    pub fn indexOf(self: *const PaneGroup, id: u32) ?usize {
        for (self.panes[0..self.len], 0..) |p, i| if (p.id == id) return i;
        return null;
    }

    pub fn indexOfSession(self: *const PaneGroup, sess: *const PtySession) ?usize {
        for (self.panes[0..self.len], 0..) |p, i| if (p.sess == sess) return i;
        return null;
    }

    pub fn get(self: *const PaneGroup, id: u32) ?*PtySession {
        const i = self.indexOf(id) orelse return null;
        return self.panes[i].sess;
    }

    /// Pane for input, resize, split, close and focus: 0 means the active pane.
    pub fn resolve(self: *const PaneGroup, pane: u32) ?*PtySession {
        return self.get(if (pane == 0) self.active else pane);
    }

    /// Pane for a stream: 0 means the first pane that exists (tree order).
    pub fn resolveStream(self: *const PaneGroup, pane: u32) ?*PtySession {
        return self.get(if (pane == 0) firstPane(self.root) else pane);
    }

    /// The first pane in tree order. Status, capture and the legacy single-session API use it.
    pub fn primary(self: *const PaneGroup) *PtySession {
        return self.get(firstPane(self.root)) orelse self.panes[0].sess;
    }

    /// True when at least one pane process still runs.
    pub fn live(self: *const PaneGroup) bool {
        for (self.panes[0..self.len]) |p| {
            if (!p.sess.exited.load(.acquire) and !p.sess.closed.load(.acquire)) return true;
        }
        return false;
    }

    /// Increments layout_rev and wakes every pane stream for a heartbeat update.
    pub fn changed(self: *PaneGroup) void {
        self.layout_rev += 1;
        for (self.panes[0..self.len]) |p| p.sess.noteLayout(self.layout_rev, self.active);
    }

    /// Checks a split request. Returns the pane to split (0 resolved to the active pane).
    pub fn checkSplit(self: *const PaneGroup, pane: u32) Error!u32 {
        const target = if (pane == 0) self.active else pane;
        if (self.indexOf(target) == null) return error.PaneNotFound;
        if (self.len >= max_panes) return error.PaneLimit;
        return target;
    }

    /// Inserts a spawned pane next to `target`. Takes over the caller's reference to
    /// `sess` only on success. The new pane becomes active.
    pub fn addSplit(self: *PaneGroup, a: Allocator, target: u32, vertical: bool, new_id: u32, sess: *PtySession) !void {
        if (self.len >= max_panes) return error.PaneLimit;
        if (!try splitLeaf(a, &self.root, target, self.next_split, new_id, vertical)) return error.PaneNotFound;
        self.next_split += 1;
        if (new_id >= self.next_pane) self.next_pane = new_id + 1;
        self.panes[self.len] = .{ .id = new_id, .sess = sess };
        self.len += 1;
        self.active = new_id;
        self.changed();
    }

    /// Removes a pane from the layout. The caller gets the group's reference to the
    /// session and must stop and release it. The last pane gives LastPane.
    pub fn removePane(self: *PaneGroup, a: Allocator, id: u32) Error!*PtySession {
        const idx = self.indexOf(id) orelse return error.PaneNotFound;
        if (self.len <= 1) return error.LastPane;
        _ = removeLeaf(a, &self.root, id);
        const sess = self.panes[idx].sess;
        var i = idx;
        while (i + 1 < self.len) : (i += 1) self.panes[i] = self.panes[i + 1];
        self.len -= 1;
        // The first running pane in tree order becomes active. When no pane
        // runs, the first pane in tree order becomes active.
        if (self.active == id) self.active = self.firstRunning() orelse firstPane(self.root);
        self.changed();
        return sess;
    }

    /// A pane process exited. The pane stays in the layout with ended=true
    /// (contract amendment 1). If it was the active pane and a running pane
    /// exists, the first running pane in tree order becomes active.
    /// Returns true when at least one pane still runs.
    pub fn paneExited(self: *PaneGroup, sess: *const PtySession) bool {
        const idx = self.indexOfSession(sess) orelse return self.live();
        if (self.panes[idx].id == self.active) {
            if (self.firstRunning()) |id| self.active = id;
        }
        self.changed();
        return self.live();
    }

    /// The first pane in tree order whose process still runs.
    pub fn firstRunning(self: *const PaneGroup) ?u32 {
        var ids: [max_panes]u32 = undefined;
        var n: usize = 0;
        collectPanes(self.root, &ids, &n);
        for (ids[0..n]) |id| {
            const s = self.get(id) orelse continue;
            if (!s.exited.load(.acquire) and !s.closed.load(.acquire)) return id;
        }
        return null;
    }

    pub fn focus(self: *PaneGroup, id: u32) Error!void {
        const target = if (id == 0) self.active else id;
        if (self.indexOf(target) == null) return error.PaneNotFound;
        self.active = target;
        self.changed();
    }

    pub fn setRatio(self: *PaneGroup, split_id: u32, ratio: f64) Error!void {
        const r = try clampRatio(ratio);
        const s = findSplit(self.root, split_id) orelse return error.PaneNotFound;
        s.ratio = r;
        self.changed();
    }

    /// Layout state: {"layout":..., "active":N, "layout_rev":N, "panes":[...]}.
    pub fn writeStateJson(self: *const PaneGroup, a: Allocator, rb: *RawBuilder) !void {
        var f = true;
        try rb.beginObject(a);
        try rb.fieldKey(a, &f, "layout");
        try writeNodeJson(rb, a, self.root);
        try rb.fieldInt(a, &f, "active", self.active);
        try rb.fieldInt(a, &f, "layout_rev", self.layout_rev);
        try rb.fieldKey(a, &f, "panes");
        try rb.beginArray(a);
        var ids: [max_panes]u32 = undefined;
        var n: usize = 0;
        collectPanes(self.root, &ids, &n);
        var af = true;
        for (ids[0..n]) |id| {
            const s = self.get(id) orelse continue;
            try rb.appendArrayRawItem(a, &af, "");
            const ended = s.exited.load(.acquire) or s.closed.load(.acquire);
            const meta: ?@import("location.zig").MetaSnapshot = s.probeAndSnapshotMetaAlloc(a, false) catch null;
            defer if (meta) |m| m.deinit(a);
            const title = if (meta) |m| (if (m.title.len > 0) m.title else s.title) else s.title;
            const cwd = if (meta) |m| (if (m.cwd.len > 0) m.cwd else s.cwd) else s.cwd;
            const loc = if (meta) |m| m.location else "";
            var pf = true;
            try rb.beginObject(a);
            try rb.fieldInt(a, &pf, "id", id);
            try rb.fieldString(a, &pf, "title", title);
            try rb.fieldString(a, &pf, "cwd", cwd);
            try rb.fieldString(a, &pf, "location", loc);
            try rb.fieldBool(a, &pf, "ended", ended);
            try rb.fieldInt(a, &pf, "exit_code", if (s.exited.load(.acquire)) s.exit_code.load(.acquire) else 0);
            try rb.endObject(a);
        }
        try rb.endArray(a);
        try rb.endObject(a);
    }

    pub fn stateJsonAlloc(self: *const PaneGroup, a: Allocator) ![]u8 {
        var rb: RawBuilder = .{};
        errdefer rb.deinit(a);
        try self.writeStateJson(a, &rb);
        return rb.buf.toOwnedSlice(a);
    }
};

// ── Tree logic tests (no PTY) ───────────────────────────────────────────────

fn layoutJsonAlloc(a: Allocator, node: Node) ![]u8 {
    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    try writeNodeJson(&rb, a, node);
    return rb.buf.toOwnedSlice(a);
}

test "pane layout: split, ratio clamp, remove promotes the sibling" {
    const a = std.testing.allocator;
    var root: Node = .{ .pane = 1 };
    defer root.deinit(a);

    try std.testing.expect(try splitLeaf(a, &root, 1, 1, 2, false));
    try std.testing.expect(try splitLeaf(a, &root, 2, 2, 3, true));
    try std.testing.expect(!try splitLeaf(a, &root, 9, 3, 4, false));
    {
        const j = try layoutJsonAlloc(a, root);
        defer a.free(j);
        try std.testing.expectEqualStrings(
            "{\"split\":1,\"ratio\":0.5,\"a\":{\"pane\":1},\"b\":{\"split\":2,\"vertical\":true,\"ratio\":0.5,\"a\":{\"pane\":2},\"b\":{\"pane\":3}}}",
            j,
        );
    }
    var ids: [max_panes]u32 = undefined;
    var n: usize = 0;
    collectPanes(root, &ids, &n);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, ids[0..n]);

    try std.testing.expectEqual(@as(f64, 0.15), try clampRatio(0.01));
    try std.testing.expectEqual(@as(f64, 0.85), try clampRatio(2));
    try std.testing.expectEqual(@as(f64, 0.3), try clampRatio(0.3));
    try std.testing.expectError(error.InvalidParams, clampRatio(std.math.nan(f64)));
    try std.testing.expectError(error.InvalidParams, clampRatio(std.math.inf(f64)));
    try std.testing.expect(findSplit(root, 2) != null);
    try std.testing.expect(findSplit(root, 7) == null);

    // Remove pane 1: split 2 takes the root.
    try std.testing.expect(removeLeaf(a, &root, 1));
    try std.testing.expectEqual(@as(u32, 2), firstPane(root));
    try std.testing.expect(!containsPane(root, 1));
    // Remove pane 3: pane 2 is the root leaf. The root leaf is never removed.
    try std.testing.expect(removeLeaf(a, &root, 3));
    try std.testing.expect(root == .pane and root.pane == 2);
    try std.testing.expect(!removeLeaf(a, &root, 2));
}
