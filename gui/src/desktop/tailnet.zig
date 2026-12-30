//! Remote timelines are independent of the local workbench store. The selected
//! pairing, the host identity and the thread must all match a response.
const std = @import("std");
const root = @import("desktop.zig");
const D = root.Desktop;
const Str = root.Str;
const A = std.mem.Allocator;
const settings = root.settings;
const eq = settings.equal;
const t = root.app.protocol.Tailnet;
const names = t.Methods;
const Item = root.app.worker.Completion;
const max_messages = 1024;

const Label = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn get(l: *const Label) Str {
        return l.buf[0..l.len];
    }

    fn set(l: *Label, value: Str) void {
        l.len = @min(l.buf.len, value.len);
        std.mem.copyForwards(u8, l.buf[0..l.len], value[0..l.len]);
    }
};

fn parse(comptime T: type, a: A, bytes: Str) !std.json.Parsed(T) {
    return std.json.parseFromSlice(T, a, bytes, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
}

fn clear(slot: anytype) void {
    if (slot.*) |old| old.deinit();
    slot.* = null;
}

fn cloneRow(a: A, item: anytype) !@TypeOf(item) {
    var out = item;
    const info = @typeInfo(@TypeOf(item)).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        const value = @field(item, name);
        if (T == Str) {
            @field(out, name) = try a.dupe(u8, value);
        } else if (T == ?Str) {
            if (value) |v| @field(out, name) = try a.dupe(u8, v);
        }
    }
    return out;
}

fn cloneRows(a: A, items: anytype) !@TypeOf(items) {
    const copy = try a.alloc(std.meta.Child(@TypeOf(items)), items.len);
    for (items, copy) |item, *dest| dest.* = try cloneRow(a, item);
    return copy;
}

fn reuseBase(prev: t.Snapshot, hash: *[64]u8) ?t.SyncBase {
    if (prev.CutoffSeq <= 0 or prev.StateID.len != 64) return null;
    var base = t.SyncBase{ .StateID = prev.StateID };
    if (prev.Timeline.len != 0) {
        const last = prev.Timeline[prev.Timeline.len - 1];
        if (last.ID.len > 0 and last.Text.len >= t.TextPrefix.minimum) {
            hash.* = t.TextPrefix.digest(last.Text);
            base.Tail = .{ .ID = last.ID, .Bytes = @intCast(last.Text.len), .SHA256 = hash };
        }
    }
    return base;
}

/// A valid cursor-only delta can reuse the entire existing snapshot.
fn restoreDelta(a: A, snap: *t.Snapshot, prev: t.Snapshot) !bool {
    if (snap.SameState) {
        if (snap.StateID.len != 64 or !eq(snap.StateID, prev.StateID)) return error.MissingBase;
        if (snap.Projects.len != 0 or snap.Threads.len != 0 or snap.Runs.len != 0 or snap.Approvals.len != 0)
            return error.InvalidResponse;
        if (snap.Timeline.len == 0 and snap.AppendTo == null) return false;
        snap.Projects = try cloneRows(a, prev.Projects);
        snap.Threads = try cloneRows(a, prev.Threads);
        snap.Runs = try cloneRows(a, prev.Runs);
        snap.Approvals = try cloneRows(a, prev.Approvals);
        snap.SameState = false;
    }
    if (snap.AppendTo) |prefix| {
        if (prev.Timeline.len == 0) return error.MissingBase;
        const tail = prev.Timeline[prev.Timeline.len - 1];
        if (prefix.Bytes != tail.Text.len or !prefix.matches(tail)) return error.MissingBase;
        const entries = try a.dupe(t.Message, snap.Timeline);
        for (entries) |*item| {
            if (!eq(item.ID, tail.ID)) continue;
            if (item.Seq != tail.Seq or !eq(item.ThreadID, tail.ThreadID)) return error.MissingBase;
            item.Text = try std.mem.concat(a, u8, &.{ tail.Text, item.Text });
            break;
        } else return error.MissingBase;
        snap.Timeline = entries;
        snap.AppendTo = null;
    }
    return true;
}

fn earlier(_: void, x: t.Message, y: t.Message) bool {
    return x.Seq < y.Seq;
}

/// New entries replace old entries by ID, including edits to streamed output
/// whose sequence predates this cursor. Keep the retained tail bounded.
fn merge(a: A, thread: Str, old: []const t.Message, fresh: []const t.Message) ![]const t.Message {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var items: std.ArrayList(t.Message) = .empty;
    for (fresh) |item| {
        if (!eq(item.ThreadID, thread) or item.ID.len == 0) return error.WrongTarget;
        if ((try seen.getOrPut(a, item.ID)).found_existing) return error.InvalidResponse;
        try items.append(a, item);
    }
    for (old) |item| {
        if (!eq(item.ThreadID, thread)) return error.WrongTarget;
        if (seen.contains(item.ID)) continue;
        try items.append(a, try cloneRow(a, item));
    }
    std.mem.sort(t.Message, items.items, {}, earlier);
    if (items.items.len <= max_messages) return items.items;
    // A page can arrive after a live update used the remaining capacity.
    // Discard the oldest entries so the new cursor never hides a live edit.
    return items.items[items.items.len - max_messages ..];
}

const Pending = struct {
    id: Label = .{},
    peer: Label = .{},
    thread: Label = .{},
    draft_hash: ?u64 = null,
    local: bool = false,
    checks: u8 = 0,
    next_check: f64 = 0,

    fn active(p: *const Pending, peer: Str, thread: Str) bool {
        return p.id.len > 0 and eq(p.peer.get(), peer) and eq(p.thread.get(), thread);
    }
};

const Cached = struct {
    snapshot: std.json.Parsed(t.Snapshot),
    conversation: root.wb.remote.Conversation,
    synced: f64,
};

fn enabled(st: t.Status, mode: t.Mode) bool {
    for (st.networks) |n| if (n.mode == mode) return n.enabled;
    return false;
}

fn reusable(st: t.Status, snap: t.Snapshot) bool {
    for (st.peers) |p| {
        if (p.outgoing and !p.pending and eq(p.peer_id, snap.PeerID) and eq(p.node_id, snap.NodeID) and
            (p.thread_id.len == 0 or eq(p.thread_id, snap.ThreadID)) and enabled(st, p.mode)) return true;
    }
    return false;
}

fn retryDelay(peer: Str, failures: u8) f64 {
    const base: u64 = @min(@as(u64, 450) << @intCast(@min(failures -| 1, 5)), 12800);
    return @as(f64, @floatFromInt(base + std.hash.Wyhash.hash(failures, peer) % (base / 6))) / 1000.0;
}

const Group = root.wb.machines.Group;

const CachedCatalog = struct {
    snapshot: std.json.Parsed(t.Snapshot),
    catalog: root.wb.remote.Catalog,
};

const Creation = struct {
    ticket: u64 = 0,
    id: [32]u8 = undefined,
    peer: Label = .{},
    project: Label = .{},
    node: Label = .{},
    text_hash: u64 = 0,
    follow: bool = true,

    fn matches(self: *const Creation, peer: Str, project: Str) bool {
        return eq(self.peer.get(), peer) and eq(self.project.get(), project);
    }
};

pub const Model = struct {
    groups: std.ArrayList(Group) = .empty,
    folded: [3]?CachedCatalog = @splat(null),
    tree_revision: u64 = 0,
    status_hash: ?u64 = null,
    new_project: Label = .{},
    new_projects: ?std.json.Parsed([]const t.Project) = null,
    creation: ?Creation = null,
    status: ?std.json.Parsed(t.Status) = null,
    on_stage: bool = false,
    requested: ?struct { mode: t.Mode, node: Label, device: Label } = null,
    snapshot: ?std.json.Parsed(t.Snapshot) = null,
    conversation: root.wb.remote.Conversation = .{},
    revision: u64 = 0,
    cache: [3]?Cached = @splat(null),
    cached: bool = false,
    last_synced: f64 = 0,
    restored_at: f64 = 0,
    failures: u8 = 0,
    force_snapshot: bool = false,
    outbox: ?std.json.Parsed(t.Outbox) = null,
    outbox_error: Label = .{},
    outbox_ticket: u64 = 0,
    outbox_action: @FieldType(t.OutboxParams, "action") = .list,
    next_outbox: f64 = 0,
    outbox_hash: ?u64 = null,
    save_ticket: u64 = 0,
    saving: Pending = .{},
    invite: ?std.json.Parsed(t.Invite) = null,
    receipt: ?std.json.Parsed(t.Receipt) = null,
    peer_id: Label = .{},
    thread_id: Label = .{},
    command: Pending = .{},
    // Keep unconfirmed sends when a user moves to another device and sends
    // a second command there. A different host must never answer a receipt.
    unconfirmed: std.ArrayList(Pending) = .empty,
    sync_error: Label = .{},
    error_name: Label = .{},
    status_error: Label = .{},
    status_ticket: u64 = 0,
    sync_ticket: u64 = 0,
    history_ticket: u64 = 0,
    history_error: Label = .{},
    ticket: u64 = 0,
    action: std.meta.Tag(settings.TailnetAction) = .retry,
    next_status: f64 = 0,
    first_probe: bool = false,
    next_sync: f64 = 0,
    sync_started: f64 = 0,

    pub fn deinit(m: *Model, a: A) void {
        for (m.groups.items) |*g| g.deinit(a);
        m.groups.deinit(a);
        clear(&m.new_projects);
        m.unconfirmed.deinit(a);
        m.purgeCache("");
        clear(&m.outbox);
        clear(&m.status);
        clear(&m.snapshot);
        clear(&m.invite);
        clear(&m.receipt);
    }

    fn groupIndex(m: *const Model, peer: Str) ?usize {
        for (m.groups.items, 0..) |g, i| if (eq(g.peer_id, peer)) return i;
        return null;
    }

    fn removeGroup(m: *Model, a: A, i: usize) void {
        var g = m.groups.orderedRemove(i);
        g.deinit(a);
        m.tree_revision +%= 1;
    }

    fn fold(m: *Model, a: A, i: usize) void {
        defer m.removeGroup(a, i);
        const g = &m.groups.items[i];
        const snap = g.snapshot orelse return;
        // Retain only catalog data in memory, never a scoped conversation.
        if (g.scope.len != 0 or snap.value.Timeline.len != 0 or snap.value.Runs.len != 0 or
            snap.value.Approvals.len != 0 or snap.arena.queryCapacity() > 4 << 20) return;
        var at: usize = 0;
        while (at < m.folded.len - 1 and m.folded[at] != null) at += 1;
        if (m.folded[at]) |old| old.snapshot.deinit();
        while (at != 0) : (at -= 1) m.folded[at] = m.folded[at - 1];
        m.folded[0] = .{ .snapshot = snap, .catalog = g.catalog };
        g.snapshot = null;
    }

    fn expand(m: *Model, a: A, host: t.Peer) !void {
        if (m.groupIndex(host.peer_id) != null) return;
        if (!host.outgoing or host.pending or host.peer_id.len == 0 or host.node_id.len == 0) return error.Unpaired;
        const peer = try a.dupe(u8, host.peer_id);
        errdefer a.free(peer);
        const node = try a.dupe(u8, host.node_id);
        errdefer a.free(node);
        const scope = try a.dupe(u8, host.thread_id);
        errdefer a.free(scope);
        const g = try m.groups.addOne(a);
        g.* = .{ .peer_id = peer, .node_id = node, .scope = scope };
        for (&m.folded) |*slot| if (slot.*) |entry| {
            const snap = entry.snapshot.value;
            if (!eq(peer, snap.PeerID)) continue;
            slot.* = null;
            if (eq(node, snap.NodeID) and eq(scope, snap.ThreadID)) {
                g.snapshot = entry.snapshot;
                g.catalog = entry.catalog;
                // Suppress old running indicators until the refresh succeeds.
                g.failed = true;
            } else entry.snapshot.deinit();
            break;
        };
        m.tree_revision +%= 1;
    }

    fn updateGroup(m: *Model, a: A, g: *Group, bytes: Str) !void {
        const result = try parse(t.Snapshot, a, bytes);
        errdefer result.deinit();
        const snap = result.value;
        if (!eq(snap.PeerID, g.peer_id) or !eq(snap.NodeID, g.node_id) or !eq(snap.ThreadID, g.scope) or snap.SameState or snap.Unchanged) return error.WrongTarget;
        if (g.scope.len > 0) for (snap.Threads) |row| {
            if (!eq(g.scope, row.ID)) return error.WrongTarget;
        };
        if (g.snapshot) |prev| {
            if (!g.failed and snap.StateID.len != 0 and eq(snap.StateID, prev.value.StateID)) {
                result.deinit();
                return;
            }
        }
        const rows = try root.wb.remote.projectCatalog(result.arena.allocator(), g.peer_id, snap.Threads, snap.Projects);
        clear(&g.snapshot);
        g.snapshot = result;
        g.catalog = rows;
        g.failed = false;
        m.tree_revision +%= 1;
    }

    fn unresolved(m: *const Model) ?usize {
        for (m.unconfirmed.items, 0..) |*cmd, i| if (cmd.active(m.peer_id.get(), m.thread_id.get())) return i;
        return null;
    }

    fn forgetCommand(m: *Model, cmd: Pending) void {
        for (m.unconfirmed.items, 0..) |*p, idx| {
            if (p.active(cmd.peer.get(), cmd.thread.get()) and eq(p.id.get(), cmd.id.get())) {
                _ = m.unconfirmed.swapRemove(idx);
                return;
            }
        }
    }

    fn forgetCurrent(m: *Model) void {
        if (m.unresolved()) |idx| _ = m.unconfirmed.swapRemove(idx);
    }

    fn catalog(m: *const Model) settings.TailnetView.Catalog {
        if (m.snapshot) |snap| return .{ .threads = snap.value.Threads, .projects = snap.value.Projects };
        if (m.new_projects) |projects| return .{ .projects = projects.value, .threads = &.{} };
        const st = m.status orelse return .{};
        if (m.groupIndex(m.peer_id.get())) |idx| if (m.groups.items[idx].snapshot) |snap|
            return .{ .threads = snap.value.Threads, .projects = snap.value.Projects };
        // Keep the project tree usable while a new conversation is downloading.
        // A cached list grants no access to the previous timeline or runs.
        for (m.cache) |slot| {
            const entry = slot orelse continue;
            const snap = entry.snapshot.value;
            if (!eq(snap.PeerID, m.peer_id.get()) or !reusable(st.value, snap)) continue;
            return .{ .threads = snap.Threads, .projects = snap.Projects };
        }
        return .{};
    }

    pub fn view(m: *const Model) settings.TailnetView {
        const pending = if (m.unresolved()) |idx| &m.unconfirmed.items[idx] else null;
        const active = m.command.active(m.peer_id.get(), m.thread_id.get()) and (pending == null or eq(pending.?.id.get(), m.command.id.get()));
        return .{
            .status = if (m.status) |st| st.value else .{},
            .snapshot = if (m.snapshot) |snap| snap.value else null,
            .catalog = m.catalog(),
            .invite = if (m.invite) |v| v.value else null,
            .receipt = if (active and m.receipt != null) m.receipt.?.value else null,
            .peer_id = m.peer_id.get(),
            .thread_id = m.thread_id.get(),
            .command_id = if (pending) |cmd| (if (cmd.local and m.save_ticket != 0) "" else cmd.id.get()) else if (active) m.command.id.get() else "",
            .cached = m.cached,
            .last_synced = m.last_synced,
            .restored_at = m.restored_at,
            .sync_started = m.sync_started,
            .retry_at = if (m.failures == 0) 0 else m.next_sync,
            .deliveries = if (m.outbox) |box| box.value.items else &.{},
            .outbox_busy = m.outbox_ticket != 0 and m.outbox_action != .list,
            .outbox_error = m.outbox_error.get(),
            .saving = m.save_ticket != 0,
            .verifying_local = pending != null and pending.?.local,
            .busy = m.ticket != 0,
            .syncing = m.sync_ticket != 0,
            .history_loading = m.history_ticket != 0,
            .history_error = m.history_error.get(),
            .loading = m.status_ticket != 0,
            .error_name = settings.fallback(m.error_name.get(), m.status_error.get()),
            .sync_error = m.sync_error.get(),
        };
    }

    fn purgeCache(m: *Model, peer: Str) void {
        for (&m.folded) |*slot| if (slot.*) |entry| {
            if (peer.len != 0 and !eq(entry.snapshot.value.PeerID, peer)) continue;
            entry.snapshot.deinit();
            slot.* = null;
        };
        for (&m.cache) |*slot| if (slot.*) |entry| {
            if (peer.len != 0 and !eq(entry.snapshot.value.PeerID, peer)) continue;
            entry.snapshot.deinit();
            slot.* = null;
        };
    }

    pub fn machines(m: *const Model, now: f64) root.wb.machines.View {
        const v = m.view();
        const host = if (m.on_stage) v.host() else null;
        const connected = if (host) |h| enabled(v.status, h.mode) else false;
        const creating = m.new_project.len != 0;
        const busy = v.busy or v.saving or (creating and m.creation != null and m.creation.?.ticket != 0);
        const unresolved_command = m.unresolved() != null;
        const blocked = busy or unresolved_command or !connected;
        const selected = for (v.catalog.threads) |row| {
            if (eq(row.ID, v.thread_id)) break !row.Archived;
        } else v.snapshot == null;
        const rejected = if (v.receipt) |receipt| eq(receipt.state, "rejected") else false;
        const failed = for (v.deliveries) |item| {
            if (item.state == .failed or item.state == .expired or item.state == .unknown) break true;
        } else false;
        return .{
            .status = v.status,
            .host = host,
            .groups = m.groups.items,
            .tree_revision = m.tree_revision,
            .new_project = m.new_project.get(),
            .threads = v.catalog.threads,
            .projects = v.catalog.projects,
            .thread_id = v.thread_id,
            .busy = busy,
            .loading = v.loading,
            .failure = v.error_name,
            .offline = v.sync_error.len != 0,
            .enabled = connected,
            .conversation = m.conversation,
            .revision = m.revision,
            .fetching = !creating and v.snapshot == null,
            .can_send = if (creating) !blocked and host != null and host.?.control and host.?.thread_id.len == 0 else selected and !blocked and v.canQueue(),
            .ready = selected and !blocked and v.snapshot != null and !v.cached and v.sync_error.len == 0 and !v.slow(now),
            .history_loading = v.history_loading,
            .history_failed = v.history_error.len != 0,
            .attention = v.error_name.len != 0 or v.outbox_error.len != 0 or rejected or failed or (unresolved_command and !busy),
            .queued = busy or m.hasPending(),
        };
    }

    fn clearSelection(m: *Model) void {
        clear(&m.snapshot);
        m.conversation = .{};
        m.revision +%= 1;
        clear(&m.outbox);
        m.outbox_hash = null;
        m.outbox_error.len = 0;
        m.next_outbox = 0;
        m.outbox_ticket = 0;
        m.sync_ticket = 0;
        m.history_ticket = 0;
        m.history_error.len = 0;
        m.next_sync = 0;
        m.sync_started = 0;
        m.cached = false;
        m.last_synced = 0;
        m.restored_at = 0;
        m.force_snapshot = false;
    }

    fn select(m: *Model, peer: Str, thread: Str) void {
        if (m.creation) |*cmd| cmd.follow = false;
        if (m.groupIndex(m.peer_id.get())) |idx| m.groups.items[idx].next_refresh = 0;
        m.new_project.len = 0;
        clear(&m.new_projects);
        if (peer.len == 0) m.on_stage = false;
        m.peer_id.set(peer);
        m.thread_id.set(thread);
        const st = if (m.status) |v| v.value else t.Status{};
        // Never write remote transcripts to disk. Keep three small, recently
        // visited snapshots in memory, bound to their original grant.
        var restore: ?Cached = null;
        for (&m.cache) |*slot| if (slot.*) |entry| {
            const snap = entry.snapshot.value;
            if (!eq(snap.PeerID, peer) or !eq(snap.ThreadID, thread)) continue;
            slot.* = null;
            if (reusable(st, snap)) restore = entry else entry.snapshot.deinit();
            break;
        };
        if (m.snapshot) |snap| {
            if (snap.arena.queryCapacity() <= 4 << 20 and reusable(st, snap.value)) {
                if (eq(snap.value.PeerID, peer) and eq(snap.value.ThreadID, thread)) {
                    if (restore) |copy| copy.snapshot.deinit();
                    restore = .{ .snapshot = snap, .conversation = m.conversation, .synced = m.last_synced };
                } else {
                    var at: usize = 0;
                    while (at < m.cache.len - 1 and m.cache[at] != null) at += 1;
                    if (m.cache[at]) |old| old.snapshot.deinit();
                    while (at != 0) : (at -= 1) m.cache[at] = m.cache[at - 1];
                    m.cache[0] = .{ .snapshot = snap, .conversation = m.conversation, .synced = m.last_synced };
                }
                m.snapshot = null;
            }
        }
        m.clearSelection();
        m.sync_error.len = 0;
        m.failures = 0;
        if (restore) |copy| {
            m.snapshot = copy.snapshot;
            m.conversation = copy.conversation;
            m.last_synced = copy.synced;
            m.cached = true;
        }
    }

    fn updateStatus(m: *Model, a: A, bytes: Str) !void {
        const result = try parse(t.Status, a, bytes);
        const initial = m.status == null;
        m.status_error.len = 0;
        const previous = m.status;
        defer if (previous) |old| old.deinit();
        m.status = result;
        const status_hash = settings.id(bytes);
        if (m.status_hash != status_hash) m.tree_revision +%= 1;
        m.status_hash = status_hash;
        var gi = m.groups.items.len;
        while (gi != 0) {
            gi -= 1;
            const g = &m.groups.items[gi];
            for (result.value.peers) |peer| {
                if (!peer.outgoing or peer.pending or !eq(peer.peer_id, g.peer_id) or !eq(peer.node_id, g.node_id) or
                    !eq(peer.thread_id, g.scope) or !enabled(result.value, peer.mode)) continue;
                // A returning service can bypass the retry delay. Discovery
                // alone never authorizes the response or changes the target.
                if (g.failed and g.ticket == 0 and root.wb.machines.advertised(result.value, peer) and
                    (previous == null or !root.wb.machines.advertised(previous.?.value, peer))) g.next_refresh = 0;
                break;
            } else m.removeGroup(a, gi);
        }
        for (&m.folded) |*slot| if (slot.*) |entry| {
            if (!reusable(result.value, entry.snapshot.value)) {
                entry.snapshot.deinit();
                slot.* = null;
            }
        };
        for (&m.cache) |*slot| if (slot.*) |entry| {
            if (!reusable(result.value, entry.snapshot.value)) {
                entry.snapshot.deinit();
                slot.* = null;
            }
        };
        if (m.invite) |code| {
            for (result.value.peers) |p| {
                if (p.pending and eq(p.peer_id, code.value.peer_id)) break;
            } else clear(&m.invite);
        }
        var idx = m.unconfirmed.items.len;
        while (idx > 0) {
            idx -= 1;
            const cmd = &m.unconfirmed.items[idx];
            for (result.value.peers) |p| {
                if (p.outgoing and eq(p.peer_id, cmd.peer.get())) break;
            } else _ = m.unconfirmed.swapRemove(idx);
        }
        if (m.peer_id.len != 0) {
            if (m.view().host()) |selected| {
                const wrong_host = if (m.snapshot) |snap| !eq(snap.value.NodeID, selected.node_id) else false;
                if (wrong_host or (selected.thread_id.len != 0 and !eq(selected.thread_id, m.thread_id.get()))) {
                    m.purgeCache(selected.peer_id);
                    m.clearSelection();
                    m.select("", "");
                    m.error_name.set("WrongTarget");
                } else if (result.value.networks.len != 0 and !enabled(result.value, selected.mode)) {
                    m.clearSelection();
                    m.sync_error.len = 0;
                    m.failures = 0;
                } else if (!selected.control) {
                    m.outbox_ticket = 0;
                    clear(&m.outbox);
                    m.outbox_hash = null;
                }
            } else m.select("", "");
            return;
        }
        // Only auto-open a sole host on the initial load. A revoked or
        // removed pairing must never silently redirect the conversation.
        if (!initial) return;
        var sole: ?t.Peer = null;
        for (result.value.peers) |p| {
            if (!p.outgoing or p.pending) continue;
            if (sole != null) return;
            sole = p;
        }
        if (sole) |p| m.select(p.peer_id, p.thread_id);
    }

    /// Local revocation can also come from another window or the CLI. Do
    /// not leave a stale transcript or send target visible until refresh.
    fn syncFailure(m: *Model, now: f64) bool {
        m.failures +|= 1;
        m.next_sync = now + retryDelay(m.peer_id.get(), m.failures);
        const code = m.sync_error.get();
        if (eq(code, "Unpaired")) {
            m.purgeCache(m.peer_id.get());
            m.clearSelection();
            m.select("", "");
            m.error_name.set("Unpaired");
            m.status_ticket = 0;
            return true;
        }
        for ([_]Str{ "Forbidden", "WrongTarget", "LocalIdentityChanged", "PeerChanged", "NotFound", "NodeExpired" }) |reason| {
            if (!eq(code, reason)) continue;
            m.purgeCache(m.peer_id.get());
            m.clearSelection();
            m.next_sync = now + @max(3, retryDelay(m.peer_id.get(), m.failures));
            return true;
        }
        if (eq(code, "InvalidResponse") or eq(code, "MissingBase") or eq(code, "InvalidParams")) m.force_snapshot = true;
        m.cached = m.snapshot != null;
        // A read has no command ID and cannot be reconciled by a receipt.
        if (eq(code, "DeliveryUnknown")) m.sync_error.set("Offline");
        return false;
    }

    fn applySnapshot(m: *Model, a: A, bytes: Str) !bool {
        var result = try parse(t.Snapshot, a, bytes);
        errdefer result.deinit();
        const snap = &result.value;
        const host = m.view().host() orelse return error.Unpaired;
        if (!eq(snap.PeerID, host.peer_id) or !eq(snap.NodeID, host.node_id) or !eq(snap.ThreadID, m.thread_id.get())) return error.WrongTarget;
        if ((snap.SameState or snap.AppendTo != null) and (snap.Unchanged or !snap.TimelineDelta)) return error.InvalidResponse;
        if (snap.Unchanged) {
            if (m.snapshot == null or m.snapshot.?.value.CutoffSeq != snap.CutoffSeq) return error.InvalidResponse;
            result.deinit();
            return false;
        }
        for (snap.Runs) |run| if (!eq(run.ThreadID, snap.ThreadID)) return error.WrongTarget;
        for (snap.Approvals) |item| if (!eq(item.ThreadID, snap.ThreadID)) return error.WrongTarget;
        const previous: []const t.Message = if (snap.TimelineDelta) blk: {
            const prev = m.snapshot orelse return error.MissingBase;
            if (prev.value.CutoffSeq > snap.CutoffSeq) return error.InvalidResponse;
            if (!try restoreDelta(result.arena.allocator(), snap, prev.value)) {
                // Another conversation advanced the host's global sequence.
                // Preserve our timeline arena, pagination and current frame.
                m.snapshot.?.value.CutoffSeq = snap.CutoffSeq;
                result.deinit();
                return false;
            }
            snap.HasOlder = prev.value.HasOlder;
            break :blk prev.value.Timeline;
        } else &.{};
        snap.Timeline = try merge(result.arena.allocator(), snap.ThreadID, previous, snap.Timeline);
        if (snap.Timeline.len == max_messages) snap.HasOlder = true;
        const conversation = try root.wb.remote.Conversation.init(result.arena.allocator(), result.value, max_messages);
        clear(&m.snapshot);
        m.snapshot = result;
        m.conversation = conversation;
        m.revision +%= 1;
        return true;
    }

    fn applyOutbox(m: *Model, a: A, bytes: Str) !bool {
        const hash = settings.id(bytes);
        if (m.outbox_hash != null and m.outbox_hash.? == hash and m.outbox != null) return false;
        const result = try parse(t.Outbox, a, bytes);
        errdefer result.deinit();
        const box = result.value;
        const host = m.view().host() orelse return error.Unpaired;
        if (!host.control or !eq(box.peer_id, host.peer_id) or !eq(box.thread_id, m.thread_id.get())) return error.WrongTarget;
        for (box.items) |item| {
            if (item.command_id.len == 0 or !eq(item.thread_id, box.thread_id) or !eq(item.peer_id, box.peer_id)) return error.WrongTarget;
            if (item.state == .accepted and item.run_id.len == 0) return error.InvalidResponse;
        }
        clear(&m.outbox);
        m.outbox = result;
        m.outbox_hash = hash;
        return true;
    }

    fn hasPending(m: *const Model) bool {
        if (m.outbox) |list| {
            for (list.value.items) |row| if (row.pending()) return true;
        }
        return false;
    }

    fn applyHistory(m: *Model, a: A, bytes: Str) !void {
        const previous = m.snapshot orelse return error.MissingBase;
        const page = try parse(t.History, a, bytes);
        defer page.deinit();
        const v = page.value;
        if (!eq(v.NodeID, previous.value.NodeID) or !eq(v.PeerID, previous.value.PeerID) or !eq(v.ThreadID, previous.value.ThreadID))
            return error.WrongTarget;
        // Rebuild only for an explicit page request. A concurrent stream edit
        // already visible in the current snapshot wins over historical data.
        const encoded = try std.json.Stringify.valueAlloc(a, previous.value, .{});
        defer a.free(encoded);
        var result = try parse(t.Snapshot, a, encoded);
        errdefer result.deinit();
        result.value.Timeline = try merge(result.arena.allocator(), v.ThreadID, v.Entries, result.value.Timeline);
        result.value.HasOlder = v.HasOlder or result.value.Timeline.len == max_messages;
        const conversation = try root.wb.remote.Conversation.init(result.arena.allocator(), result.value, max_messages);
        clear(&m.snapshot);
        m.snapshot = result;
        m.conversation = conversation;
        m.revision +%= 1;
    }
};

pub fn refresh(d: *D) !void {
    const m = &d.catalog.tailnet;
    if (m.status_ticket != 0) return;
    const admin = d.modal.open and d.modal.tab == .relay;
    m.status_ticket = try d.submit(names.status, t.StatusParams{ .include_login = admin, .discover = d.work.surface == .desktop or m.requested != null });
}

fn remote(d: *D, method: Str, command_id: Str, params: anytype) !u64 {
    const req = .{ .peer_id = d.catalog.tailnet.peer_id.get(), .method = method, .command_id = command_id, .params = params };
    if (t.bulkRead(method)) return d.submitWithTimeout(names.call, req, t.read_ipc_ms);
    return d.submit(names.call, req);
}

fn mutate(d: *D, method: Str, params: anytype, draft: ?Str) !u64 {
    const m = &d.catalog.tailnet;
    if (m.view().host() == null or !eq(m.thread_id.get(), params.ThreadID) or params.ThreadID.len == 0) return error.WrongTarget;
    if (m.unresolved() != null) return error.DeliveryUnknown;
    if (m.unconfirmed.items.len >= 128) return error.TooManyPending;
    try m.unconfirmed.ensureUnusedCapacity(d.a, 1);
    var key: [16]u8 = undefined;
    d.io.random(&key);
    const id = std.fmt.bytesToHex(key, .lower);
    const ticket = try remote(d, method, &id, params);
    clear(&m.receipt);
    m.command = .{ .peer = m.peer_id, .thread = m.thread_id, .draft_hash = if (draft) |str| settings.id(str) else null };
    m.command.id.set(&id);
    m.unconfirmed.appendAssumeCapacity(m.command);
    return ticket;
}

fn saveLocal(d: *D, p: t.RunParams) !void {
    const m = &d.catalog.tailnet;
    if (m.save_ticket != 0) return;
    if (!m.view().canQueue() or !eq(p.ThreadID, m.thread_id.get()) or p.RunID.len != 0) return error.WrongTarget;
    if (m.unresolved() != null) return error.DeliveryUnknown;
    if (m.unconfirmed.items.len >= 128) return error.TooManyPending;
    try m.unconfirmed.ensureUnusedCapacity(d.a, 1);
    var key: [16]u8 = undefined;
    d.io.random(&key);
    const id = std.fmt.bytesToHex(key, .lower);
    const ticket = try d.submit(names.enqueue, t.EnqueueParams{
        .peer_id = m.peer_id.get(),
        .thread_id = p.ThreadID,
        .command_id = &id,
        .text = p.Text,
    });
    m.saving = .{ .local = true, .peer = m.peer_id, .thread = m.thread_id, .draft_hash = settings.id(p.Text) };
    m.saving.id.set(&id);
    m.save_ticket = ticket;
    m.unconfirmed.appendAssumeCapacity(m.saving);
    m.outbox_error.len = 0;
    m.error_name.len = 0;
    clear(&m.receipt);
    m.command = .{};
    d.c.requestFrame();
}

fn clearDraft(d: *D, cmd: Pending) !void {
    const hash = cmd.draft_hash orelse return;
    const draft_key = root.wb.remote.draftKey(cmd.peer.get(), cmd.thread.get());
    const draft = d.work.compose.drafts.getPtr(draft_key) orelse return;
    const ed = &draft.editor;
    if (settings.id(ed.text()) == hash) try ed.setText("");
}

fn saved(d: *D, cmd: Pending, item: t.Delivery) !void {
    const m = &d.catalog.tailnet;
    if (!cmd.active(item.peer_id, item.thread_id) or !eq(cmd.id.get(), item.command_id)) return error.WrongTarget;
    m.forgetCommand(cmd);
    if (cmd.active(m.peer_id.get(), m.thread_id.get())) {
        m.next_outbox = 0;
        m.outbox_error.len = 0;
        m.error_name.len = 0;
    }
    if (item.pending() or item.state == .accepted) try clearDraft(d, cmd);
}

fn requestOutbox(d: *D, p: t.OutboxParams) !void {
    const m = &d.catalog.tailnet;
    if (!eq(p.peer_id, m.peer_id.get()) or !eq(p.thread_id, m.thread_id.get())) return error.WrongTarget;
    if (m.outbox_ticket != 0 and (m.outbox_action != .list or p.action == .list)) return;
    m.outbox_ticket = try d.submit(names.outbox, p);
    m.outbox_action = p.action;
    if (p.action != .list) {
        d.c.requestFrame();
        d.modal.tailnet_confirm = 0;
    }
}

fn checkReceipt(d: *D, idx: usize) !void {
    const m = &d.catalog.tailnet;
    const cmd = &m.unconfirmed.items[idx];
    if (m.ticket != 0 or m.save_ticket != 0) return;
    m.action = .receipt;
    m.command = cmd.*;
    clear(&m.receipt);
    m.ticket = if (cmd.local)
        try d.submit(names.outbox, t.OutboxParams{ .peer_id = cmd.peer.get(), .thread_id = cmd.thread.get(), .command_id = cmd.id.get() })
    else
        try remote(d, "command.receipt", "", t.ReceiptParams{ .CommandID = cmd.id.get() });
    cmd.checks +|= 1;
    cmd.next_check = d.c.now + @as(f64, @floatFromInt(cmd.checks)) * 2;
    d.c.requestFrame();
}

pub fn leave(d: *D) void {
    const m = &d.catalog.tailnet;
    m.requested = null;
    d.work.side.scope_open = false;
    d.work.side.machines.delivery_open = false;
    d.work.side.machines.projects_open = false;
    if (!m.on_stage) return;
    if (d.worker) |worker| worker.cancelTailnetReads();
    m.select("", "");
    d.c.layout.focused = null;
    d.c.requestFrame();
}

pub fn machine(d: *D, action: root.wb.machines.Action) !void {
    const m = &d.catalog.tailnet;
    switch (action) {
        .local => leave(d),
        .operate => |op| {
            const v = m.machines(d.c.now);
            const host = v.host orelse return error.WrongTarget;
            if (!eq(host.peer_id, op.peer) or !eq(op.thread, v.thread_id)) return error.WrongTarget;
            switch (op.intent) {
                .start => |msg| {
                    if (!v.can_send or msg.project.len == 0 or !eq(msg.project, m.new_project.get())) return error.WrongTarget;
                    try startSession(d, host, msg.project, msg.text);
                },
                .send => |msg| {
                    if (!v.can_send or (msg.run.len != 0 and !v.ready)) return error.WrongTarget;
                    try act(d, .{ .send = .{ .ThreadID = op.thread, .RunID = msg.run, .Text = msg.text } });
                },
                .cancel => |run| {
                    if (!host.control or !v.ready) return error.WrongTarget;
                    try act(d, .{ .cancel = .{ .ThreadID = op.thread, .RunID = run } });
                },
                .decide => |choice| {
                    if (!host.approve or !v.ready) return error.WrongTarget;
                    try act(d, .{ .decide = .{ .ThreadID = op.thread, .ID = choice.ID, .Digest = choice.Digest, .Decision = choice.Decision } });
                },
                .older => try act(d, .older),
                .retry => try act(d, .retry),
            }
        },
        .discover => {
            m.error_name.len = 0;
            m.next_status = 0;
            m.first_probe = true;
            try refresh(d);
        },
        .settings => {
            d.modal.remote_page = 0;
            try d.settingsTab(.relay);
        },
        .automatic => try act(d, .{ .config = .{ .mode = .lan, .enabled = true, .include_system = true } }),
        .enable => |mode| try act(d, .{ .config = .{ .mode = mode, .enabled = true } }),
        .match => |params| try act(d, .{ .match = params }),
        .new_current => try newCurrent(d),
        .expand => |peer| {
            if (m.groupIndex(peer)) |i| {
                if (d.worker) |worker| worker.cancelTailnetCatalog(m.groups.items[i].ticket);
                m.fold(d.a, i);
            } else {
                const host = try outgoing(m, peer);
                try m.expand(d.a, host);
                m.next_status = 0;
                m.first_probe = true;
            }
            d.c.requestFrame();
            try poll(d);
        },
        .retry_catalog => |peer| {
            const i = m.groupIndex(peer) orelse return;
            const g = &m.groups.items[i];
            if (!g.failed or g.ticket != 0) return;
            _ = try outgoing(m, peer);
            g.next_refresh = 0;
            m.next_status = 0;
            m.first_probe = true;
            d.c.requestFrame();
            try poll(d);
        },
        .create => |target| try newSession(d, target.peer_id, target.project_id),
        .select => |p| {
            if (p.thread_id.len == 0) return error.WrongTarget;
            try act(d, .{ .select = .{ .peer_id = p.peer_id, .thread_id = p.thread_id } });
        },
    }
}

fn outgoing(m: *const Model, peer: Str) !t.Peer {
    const status = m.status orelse return error.Offline;
    for (status.value.peers) |host| {
        if (!host.outgoing or host.pending or !eq(host.peer_id, peer)) continue;
        if (!enabled(status.value, host.mode)) return error.Offline;
        return host;
    }
    return error.Unpaired;
}

fn newSession(d: *D, peer: Str, project: Str) !void {
    const m = &d.catalog.tailnet;
    const host = try outgoing(m, peer);
    if (!host.control or host.thread_id.len != 0) return error.Forbidden;
    if (project.len == 0 or project.len > 240) return error.WrongTarget;
    const projects = if (eq(m.peer_id.get(), peer) and (m.snapshot != null or m.new_projects != null))
        m.catalog().projects
    else if (m.groupIndex(peer)) |i|
        (m.groups.items[i].snapshot orelse return error.Offline).value.Projects
    else
        return error.WrongTarget;
    for (projects) |row| {
        if (!row.Archived and eq(row.ID, project)) break;
    } else return error.WrongTarget;
    var target = Label{};
    target.set(project);
    // Closing the device in the sidebar must not remove the project or
    // invalidate the editor's project switcher while composing.
    const encoded = try std.json.Stringify.valueAlloc(d.a, projects, .{});
    defer d.a.free(encoded);
    const folders = try parse([]const t.Project, d.a, encoded);
    errdefer folders.deinit();
    try m.expand(d.a, host);
    try show(d, host.peer_id, "");
    m.new_projects = folders;
    m.new_project = target;
    d.c.layout.focused = root.wb.id("composer.editor");
}

pub fn newCurrent(d: *D) !void {
    const m = &d.catalog.tailnet;
    if (m.new_project.len != 0) return;
    for (m.catalog().threads) |thread| {
        if (eq(thread.ID, m.thread_id.get())) return newSession(d, m.peer_id.get(), thread.ProjectID);
    }
    return error.NoActiveProject;
}

fn startSession(d: *D, host: t.Peer, project: Str, text: Str) !void {
    const m = &d.catalog.tailnet;
    if (!host.control or host.thread_id.len != 0 or m.thread_id.len != 0) return error.Forbidden;
    if (std.mem.trim(u8, text, " \r\n\t").len == 0) return error.InvalidParams;
    if (text.len > 256 << 10) return error.TextTooLarge;
    const hash = settings.id(text);
    var cmd = Creation{ .text_hash = hash, .peer = m.peer_id, .project = m.new_project };
    cmd.node.set(host.node_id);
    var nonce: [16]u8 = undefined;
    d.io.random(&nonce);
    cmd.id = std.fmt.bytesToHex(nonce, .lower);
    // An explicit retry after a lost reply must reuse the original receipt.
    if (m.creation) |pending| {
        if (pending.ticket != 0) return error.Busy;
        if (pending.matches(host.peer_id, project) and eq(pending.node.get(), host.node_id) and pending.text_hash == hash) cmd.id = pending.id;
    }
    cmd.ticket = try remote(d, "thread.create", &cmd.id, t.CreateParams{ .ProjectID = project, .Text = text });
    m.creation = cmd;
    d.c.requestFrame();
}

fn show(d: *D, peer: Str, thread: Str) !void {
    const m = &d.catalog.tailnet;
    if (d.work.surface != .desktop) try d.setSurface(.desktop);
    if (d.work.mode != .chat or d.work.bot_active) try d.switchMode(.chat);
    if (d.worker) |worker| worker.cancelTailnetReads();
    m.select(peer, thread);
    m.on_stage = true;
    m.requested = null;
    m.error_name.len = 0;
    d.modal.tailnet_expand_queue = false;
    d.modal.tailnet_confirm = 0;
    d.modal.remote_controls = .{};
    d.work.side.machines.delivery_open = false;
    d.work.side.machines.projects_open = false;
    d.modal.open = false;
    d.modal.menu = null;
    d.work.side.scope_open = false;
    root.wb.sidebar.show(&d.work);
    if (d.work.side.compact and thread.len != 0) d.work.side.expand_in_compact = false;
    d.c.layout.focused = null;
    d.c.requestFrame();
}

fn followRequest(d: *D) !void {
    const m = &d.catalog.tailnet;
    const target = m.requested orelse return;
    const st = m.view().status;
    for (st.peers) |p| {
        if (p.outgoing and !p.pending and p.mode == target.mode and eq(p.node_id, target.node.get()) and eq(p.device_id, target.device.get())) {
            m.requested = null;
            try m.expand(d.a, p);
            d.c.requestFrame();
            return;
        }
    }
    for (st.matches) |p| {
        if (p.outgoing and !p.denied and p.mode == target.mode and eq(p.node_id, target.node.get()) and eq(p.device_id, target.device.get())) return;
    }
    m.requested = null;
}

pub fn act(d: *D, intent: settings.TailnetAction) !void {
    const m = &d.catalog.tailnet;
    if (intent == .send and intent.send.RunID.len == 0) return saveLocal(d, intent.send);
    if (intent == .outbox) return requestOutbox(d, intent.outbox);
    if (intent == .older) {
        if (m.history_ticket != 0 or m.ticket != 0) return;
        const snap = m.snapshot orelse return;
        const items = snap.value.Timeline;
        if (items.len == 0 or items.len >= max_messages or !snap.value.HasOlder) return;
        m.history_ticket = try remote(d, "history", "", t.HistoryParams{ .ThreadID = snap.value.ThreadID, .Before = items[0].Seq, .Limit = @intCast(@min(32, max_messages - items.len)) });
        m.history_error.len = 0;
        d.c.requestFrame();
        return;
    }
    if (m.ticket != 0 or m.save_ticket != 0) return;
    m.error_name.len = 0;
    m.action = std.meta.activeTag(intent);
    defer d.c.requestFrame();
    m.ticket = switch (intent) {
        .show_machines => {
            if (d.work.surface != .desktop) try d.setSurface(.desktop);
            d.modal.open = false;
            d.modal.menu = null;
            root.wb.sidebar.show(&d.work);
            d.work.side.scope_open = false;
            m.first_probe = true;
            try refresh(d);
            return;
        },
        .match => |params| blk: {
            const ticket = try d.submit(names.match, params);
            if (params.action == .request) {
                m.requested = .{ .mode = params.mode, .node = .{}, .device = .{} };
                m.requested.?.node.set(params.node_id);
                m.requested.?.device.set(params.device_id);
            } else if (params.action == .cancel) m.requested = null;
            break :blk ticket;
        },
        .config => |params| try d.submit(names.config, params),
        .login => try d.submit(names.login, .{}),
        .logout => try d.submit(names.logout, .{}),
        .revoke => |id| try d.submit(names.revoke, t.RevokeParams{ .peer_id = id }),
        .pair => |params| try d.submit(names.pair, params),
        .invite => |params| try d.submit(names.invite, params),
        .select => |p| {
            const host = try outgoing(m, p.peer_id);
            if (p.thread_id.len > 240 or (host.thread_id.len != 0 and p.thread_id.len != 0 and !eq(host.thread_id, p.thread_id))) return error.WrongTarget;
            if (p.thread_id.len == 0) {
                try m.expand(d.a, host);
                d.modal.open = false;
                root.wb.sidebar.show(&d.work);
                return;
            }
            return show(d, host.peer_id, settings.fallback(host.thread_id, p.thread_id));
        },
        .retry => {
            m.next_sync = 0;
            m.next_outbox = 0;
            try refresh(d);
            return;
        },
        .dismiss => {
            m.forgetCurrent();
            clear(&m.receipt);
            m.command = .{};
            return;
        },
        .older, .outbox => unreachable,
        .send => |p| try mutate(d, "run.steer", p, p.Text),
        .cancel => |p| try mutate(d, "run.cancel", p, null),
        .decide => |p| try mutate(d, "approval.decide", p, null),
        .receipt => return checkReceipt(d, m.unresolved() orelse return error.WrongTarget),
    };
}

fn pendingStatus(m: *Model) bool {
    const status = m.status orelse return false;
    for (status.value.networks) |network| {
        if (network.enabled and !eq(network.state, "online") and !eq(network.state, "failed")) return true;
    }
    for (status.value.peers) |peer| if (peer.pending) return true;
    return false;
}

fn catalogFailure(m: *Model, g: *Group, reason: Str, now: f64) void {
    g.ticket = 0;
    g.failed = true;
    g.next_refresh = now + 15;
    g.notice = if (eq(reason, "Timeout") or eq(reason, "DeliveryUnknown"))
        .no_reply
    else if (eq(reason, "Offline") or eq(reason, "NotConnected") or eq(reason, "PeerUnavailable") or eq(reason, "UnknownPeer"))
        .offline
    else if (eq(reason, "Unpaired") or eq(reason, "Forbidden") or eq(reason, "WrongTarget") or
        eq(reason, "LocalIdentityChanged") or eq(reason, "PeerChanged") or eq(reason, "NodeExpired"))
        .denied
    else
        .unavailable;
    if (g.notice == .denied) {
        clear(&g.snapshot);
        g.catalog = .{};
        m.purgeCache(g.peer_id);
    }
    m.tree_revision +%= 1;
}

fn pollCatalog(d: *D, g: *Group) void {
    const m = &d.catalog.tailnet;
    const c = d.c;
    const worker = d.worker orelse return;
    if (g.ticket == 0) {
        if (m.on_stage and m.snapshot != null and !m.cached and eq(m.peer_id.get(), g.peer_id) and g.snapshot != null and !g.failed) return;
        if (g.next_refresh > c.now) return c.scheduleRefresh(g.next_refresh - c.now);
        g.ticket = d.submitWithTimeout(names.call, .{
            .peer_id = g.peer_id,
            .method = "snapshot",
            .params = t.SyncParams{ .ThreadID = g.scope },
        }, t.read_ipc_ms) catch |err| {
            catalogFailure(m, g, @errorName(err), c.now);
            c.requestFrame();
            return c.scheduleRefresh(g.next_refresh - c.now);
        };
        g.started_at = c.now;
        g.notice = .loading;
        if (g.failed) {
            m.tree_revision +%= 1;
            c.requestFrame();
        }
    }

    // One wake for slow initial loads and a final guard for a stranded
    // queue entry. Progressing transfers keep the full IPC deadline.
    const elapsed = c.now - g.started_at;
    const deadline = @as(f64, t.read_ipc_ms) / 1000 + 1;
    if (elapsed >= deadline) {
        worker.cancelTailnetCatalog(g.ticket);
        catalogFailure(m, g, "Timeout", c.now);
        c.requestFrame();
        return c.scheduleRefresh(g.next_refresh - c.now);
    }
    if (g.snapshot == null and g.notice == .loading) {
        if (elapsed < 3) return c.scheduleRefresh(3 - elapsed);
        g.notice = .waiting;
        m.tree_revision +%= 1;
        c.requestFrame();
    }
    c.scheduleRefresh(deadline - elapsed);
}

pub fn poll(d: *D) !void {
    if (d.worker == null or !d.c.scheduler.window_visible) return;
    const m = &d.catalog.tailnet;
    const picker = d.work.side.scope_open and !d.modal.open;
    const admin = d.modal.open and d.modal.tab == .relay and d.modal.remote_page != 1;
    const status = if (m.status) |st| st.value else t.Status{};
    const searching = (picker or d.work.surface == .desktop) and status.anyNetworkEnabled();
    if (m.status_ticket == 0 and m.ticket == 0 and (searching or status.matches.len != 0 or (admin and pendingStatus(m)))) {
        if (m.next_status <= d.c.now) try refresh(d) else d.c.scheduleRefresh(m.next_status - d.c.now);
    }
    if (d.work.surface == .desktop and d.work.side.mode != .hidden) {
        for (m.groups.items) |*g| pollCatalog(d, g);
    }
    if (!m.on_stage or m.new_project.len != 0) return;
    const view = m.view();
    const host = view.host() orelse return;
    for (view.status.networks) |network| {
        if (network.mode == host.mode and network.enabled) break;
    } else return;
    if (m.save_ticket == 0 and m.ticket == 0) {
        if (m.unresolved()) |idx| {
            const cmd = &m.unconfirmed.items[idx];
            if (cmd.checks < 3) {
                if (cmd.next_check <= d.c.now) try checkReceipt(d, idx) else d.c.scheduleRefresh(cmd.next_check - d.c.now);
            }
        }
    }
    if (view.canQueue() and m.outbox_ticket == 0) {
        if (m.next_outbox <= d.c.now) {
            try requestOutbox(d, .{ .peer_id = view.peer_id, .thread_id = view.thread_id });
        } else if (m.hasPending() or m.outbox_error.len != 0) {
            d.c.scheduleRefresh(m.next_outbox - d.c.now);
        }
    }
    const timeline = &d.work.timeline;
    if (m.conversation.has_older and !m.cached and m.history_error.len == 0 and m.sync_error.len == 0 and
        timeline.thread == root.wb.keyId(root.wb.id("chat.thread"), m.conversation.key) and timeline.list.viewport_h > 0 and
        timeline.list.scroll_y < 180 and (!timeline.list.following_bottom or timeline.list.maxScroll() == 0))
        try act(d, .older);
    if (m.sync_ticket != 0) return;
    if (m.next_sync > d.c.now) {
        d.c.scheduleRefresh(m.next_sync - d.c.now);
        return;
    }
    const prev = if (!m.force_snapshot and m.snapshot != null) m.snapshot.?.value else t.Snapshot{};
    var hash: [64]u8 = undefined;
    m.sync_started = d.c.now;
    m.sync_ticket = try remote(d, "sync", "", t.SyncParams{
        .Reuse = reuseBase(prev, &hash),
        .ThreadID = m.thread_id.get(),
        .Cursor = prev.CutoffSeq,
        .CursorNodeID = prev.NodeID,
        .CursorThreadID = prev.ThreadID,
        .CursorPeerID = prev.PeerID,
        .WaitMillis = if (m.cached or m.failures != 0 or m.force_snapshot) 0 else 3200,
    });
}

fn response(node: *const Item, failure: *Label) ?Str {
    const rpc = node.outcome.rpc catch |err| {
        failure.set(@errorName(err));
        return null;
    };
    if (rpc.response.value.@"error") |err| {
        failure.set(settings.fallback(err.message, err.code));
        return null;
    }
    return rpc.response.value.result.bytes;
}

fn applyStatus(d: *D, bytes: Str) !void {
    const m = &d.catalog.tailnet;
    try m.updateStatus(d.a, bytes);
    if (!m.status.?.value.anyNetworkEnabled()) {
        m.requested = null;
        if (m.on_stage) leave(d);
    }
}

fn finish(d: *D, m: *Model, bytes: Str) !void {
    switch (m.action) {
        .config, .login, .logout, .revoke, .match => {
            m.status_ticket = 0;
            try applyStatus(d, bytes);
            m.first_probe = m.action == .config;
            m.next_status = d.c.now + 0.4;
            d.modal.tailnet_confirm = 0;
        },
        .invite => {
            const code = try parse(t.Invite, d.a, bytes);
            clear(&m.invite);
            m.invite = code;
            d.modal.tailnet_approve = false;
            d.modal.tailnet_control = false;
            m.status_ticket = 0;
            try refresh(d);
        },
        .pair => {
            const result = try parse(t.Peer, d.a, bytes);
            defer result.deinit();
            try (try d.modal.editor(settings.id("tn.code"), "", false)).setText("");
            try m.expand(d.a, result.value);
            d.modal.open = false;
            root.wb.sidebar.show(&d.work);
            m.status_ticket = 0;
            try refresh(d);
        },
        .send, .cancel, .decide, .receipt => {
            if (m.command.local) {
                const result = try parse(t.Outbox, d.a, bytes);
                defer result.deinit();
                if (!m.command.active(result.value.peer_id, result.value.thread_id)) return error.WrongTarget;
                if (result.value.items.len != 1) return error.LocalReceiptMissing;
                try saved(d, m.command, result.value.items[0]);
                m.command = .{};
                return;
            }
            const receipt = try parse(t.Receipt, d.a, bytes);
            const v = receipt.value;
            if (!eq(v.command_id, m.command.id.get()) or (v.thread_id.len != 0 and !eq(v.thread_id, m.command.thread.get()))) {
                receipt.deinit();
                return error.WrongTarget;
            }
            clear(&m.receipt);
            m.receipt = receipt;
            if (eq(v.state, "accepted") or eq(v.state, "applied") or eq(v.state, "rejected")) {
                m.forgetCommand(m.command);
                m.error_name.len = 0;
            }
            if ((eq(v.state, "accepted") or eq(v.state, "applied")) and m.command.draft_hash != null) {
                try clearDraft(d, m.command);
                m.command.draft_hash = null;
            }
        },
        else => unreachable,
    }
}

fn created(d: *D, node: *const Item) !void {
    const m = &d.catalog.tailnet;
    m.creation.?.ticket = 0;
    const cmd = m.creation.?;
    const host = try outgoing(m, cmd.peer.get());
    if (!eq(host.node_id, cmd.node.get()) or host.thread_id.len != 0 or !host.control) return error.WrongTarget;
    if (m.groupIndex(host.peer_id)) |idx| {
        const g = &m.groups.items[idx];
        if (d.worker) |worker| worker.cancelTailnetCatalog(g.ticket);
        g.ticket = 0;
        g.next_refresh = 0;
    }
    const bytes = response(node, &m.error_name) orelse return error.DeliveryUnknown;
    const parsed = try parse(t.Receipt, d.a, bytes);
    defer parsed.deinit();
    const result = parsed.value;
    if (!eq(result.method, "thread.create") or !eq(result.command_id, &cmd.id) or !eq(result.state, "accepted") or
        result.thread_id.len == 0 or result.thread_id.len > 240 or result.run_id.len == 0) return error.WrongTarget;
    m.creation = null;
    const key = root.wb.remote.newDraftKey(cmd.peer.get(), cmd.project.get());
    if (d.work.compose.drafts.getPtr(key)) |draft| {
        if (settings.id(draft.editor.text()) == cmd.text_hash) try draft.editor.setText("");
    }
    if (!cmd.follow or !m.on_stage or !cmd.matches(m.peer_id.get(), m.new_project.get())) return;
    try show(d, host.peer_id, result.thread_id);
    d.c.layout.focused = root.wb.id("composer.editor");
}

pub fn complete(d: *D, node: *const Item) !void {
    const m = &d.catalog.tailnet;
    if (node.ticket == 0) return;
    if (m.creation != null and node.ticket == m.creation.?.ticket) {
        defer d.c.requestFrame();
        created(d, node) catch {
            d.noticeKind(.err, d.work.tr("New session not confirmed. Your draft was kept.", "未确认新会话是否创建，已保留草稿。"));
        };
        return poll(d);
    }
    for (m.groups.items) |*g| {
        if (node.ticket != g.ticket) continue;
        g.ticket = 0;
        const revision = m.tree_revision;
        var failure = Label{};
        if (response(node, &failure)) |bytes| {
            m.updateGroup(d.a, g, bytes) catch |err| failure.set(@errorName(err));
        }
        if (failure.len != 0) {
            catalogFailure(m, g, failure.get(), d.c.now);
            if (g.notice == .denied) m.next_status = 0;
        } else {
            g.next_refresh = d.c.now + 8;
        }
        if (revision != m.tree_revision) d.c.requestFrame();
        return poll(d);
    }
    if (node.ticket == m.save_ticket) {
        m.save_ticket = 0;
        defer d.c.requestFrame();
        const cmd = m.saving;
        m.saving = .{};
        const bytes = response(node, &m.error_name) orelse {
            // A definitive rejection means the journal did not accept this
            // draft. A broken IPC response needs the original ID for lookup.
            if (node.outcome.rpc) |_| m.forgetCommand(cmd) else |_| {}
            return;
        };
        const parsed = parse(t.Delivery, d.a, bytes) catch |err| {
            m.error_name.set(@errorName(err));
            return;
        };
        defer parsed.deinit();
        saved(d, cmd, parsed.value) catch |err| m.error_name.set(@errorName(err));
        return poll(d);
    }
    if (node.ticket == m.outbox_ticket) {
        m.outbox_ticket = 0;
        const action = m.outbox_action != .list;
        const had_error = m.outbox_error.len != 0;
        const bytes = response(node, &m.outbox_error) orelse {
            m.next_outbox = d.c.now + 2;
            if (action or !had_error) d.c.requestFrame();
            if (eq(m.outbox_error.get(), "Unpaired") or eq(m.outbox_error.get(), "Forbidden")) {
                m.sync_error.set(m.outbox_error.get());
                _ = m.syncFailure(d.c.now);
                try refresh(d);
            }
            return poll(d);
        };
        const changed = m.applyOutbox(d.a, bytes) catch |err| {
            m.outbox_error.set(@errorName(err));
            m.next_outbox = d.c.now + 2;
            d.c.requestFrame();
            return;
        };
        m.outbox_error.len = 0;
        if (action or changed or had_error) d.c.requestFrame();
        m.next_outbox = d.c.now + @as(f64, if (m.hasPending()) 0.7 else 6);
        return poll(d);
    }
    if (node.ticket == m.history_ticket) {
        m.history_ticket = 0;
        defer d.c.requestFrame();
        const bytes = response(node, &m.history_error) orelse {
            if (eq(m.history_error.get(), "DeliveryUnknown")) m.history_error.set("Offline");
            if (eq(m.history_error.get(), "Unpaired") or eq(m.history_error.get(), "Forbidden")) {
                m.sync_error.set(m.history_error.get());
                _ = m.syncFailure(d.c.now);
                try refresh(d);
            }
            return;
        };
        m.applyHistory(d.a, bytes) catch |err| {
            m.history_error.set(@errorName(err));
            return;
        };
        m.history_error.len = 0;
        return;
    }
    if (node.ticket == m.sync_ticket) {
        m.sync_ticket = 0;
        const bytes = response(node, &m.sync_error) orelse {
            d.c.requestFrame();
            if (m.syncFailure(d.c.now)) try refresh(d);
            return poll(d);
        };
        const changed = m.applySnapshot(d.a, bytes) catch |err| {
            m.sync_error.set(@errorName(err));
            d.c.requestFrame();
            if (m.syncFailure(d.c.now)) try refresh(d);
            return poll(d);
        };
        if (changed or m.sync_error.len != 0 or m.cached or d.c.now - m.sync_started > 6) d.c.requestFrame();
        if (m.failures != 0) m.restored_at = d.c.now;
        m.last_synced = d.c.now;
        m.cached = false;
        m.failures = 0;
        m.force_snapshot = false;
        m.sync_error.len = 0;
        // A brand new daemon with no events cannot long poll from cursor 0.
        if (m.snapshot.?.value.CutoffSeq == 0) m.next_sync = d.c.now + 3;
        return poll(d);
    }
    if (node.ticket == m.status_ticket) {
        m.status_ticket = 0;
        m.next_status = d.c.now + @as(f64, if (m.first_probe) 0.45 else if (d.work.side.scope_open or m.requested != null or m.view().status.matches.len > 0) 2.5 else 8);
        m.first_probe = false;
        const bytes = response(node, &m.status_error) orelse {
            d.c.requestFrame();
            return;
        };
        if (m.status_hash != settings.id(bytes) or m.requested != null or m.status_error.len != 0) {
            try applyStatus(d, bytes);
            try followRequest(d);
            d.c.requestFrame();
        } else if (d.modal.open or d.work.side.scope_open) d.c.requestFrame();
        return poll(d);
    } else if (node.ticket == m.ticket) {
        m.ticket = 0;
        defer d.c.requestFrame();
        const bytes = response(node, &m.error_name) orelse {
            if (m.action == .match) m.requested = null;
            if (eq(m.error_name.get(), "Unpaired")) {
                m.select("", "");
                m.status_ticket = 0;
                try refresh(d);
            } else if (m.action == .logout or m.action == .revoke) try refresh(d);
            if (m.action == .send or m.action == .decide or m.action == .cancel) {
                // Only explicit pre-delivery rejections are safe to clear.
                for ([_]Str{ "Forbidden", "InvalidDecision", "CommandIdRequired", "InvalidParams", "BadDevice", "TextTooLarge", "WrongTarget", "CommandConflict", "RequestTooLarge", "DaemonRestarting", "NotFound", "Conflict" }) |code| {
                    if (!eq(code, m.error_name.get())) continue;
                    m.forgetCommand(m.command);
                    m.command = .{};
                    break;
                }
            }
            return;
        };
        finish(d, m, bytes) catch |err| m.error_name.set(@errorName(err));
    }
}

test "tailnet sync applies streamed edits, preserves history, rejects foreign deltas and discards late replies" {
    const a = std.testing.allocator;
    var model: Model = .{};
    defer model.deinit(std.testing.allocator);
    try model.updateStatus(a,
        \\{"peers":[{"peer_id":"a","node_id":"host","outgoing":true,"thread_id":"one"}]}
    );
    try std.testing.expect(model.view().host() != null);
    try std.testing.expect(try model.applySnapshot(a,
        \\{"NodeID":"host","PeerID":"a","ThreadID":"one","CutoffSeq":9,"HasOlder":true,
        \\ "Timeline":[{"ThreadID":"one","ID":"b","Seq":3,"Text":"partial"}]}
    ));
    try model.applyHistory(a,
        \\{"NodeID":"host","PeerID":"a","ThreadID":"one","Entries":[
        \\ {"ThreadID":"one","ID":"a","Seq":2,"Text":"earlier","Phase":"commentary"},
        \\ {"ThreadID":"one","ID":"b","Seq":3,"Text":"stale history"}]}
    );
    try std.testing.expectEqualStrings("partial", model.snapshot.?.value.Timeline[1].Text);
    try std.testing.expect(try model.applySnapshot(a,
        \\{"NodeID":"host","PeerID":"a","ThreadID":"one","CutoffSeq":11,"TimelineDelta":true,
        \\ "Timeline":[{"ThreadID":"one","ID":"b","Seq":3,"Text":"complete"},{"ThreadID":"one","ID":"c","Seq":4}]}
    ));
    const entries = model.snapshot.?.value.Timeline;
    try std.testing.expectEqual(3, entries.len);
    try std.testing.expectEqualStrings("earlier", entries[0].Text);
    try std.testing.expectEqualStrings("commentary", entries[0].Phase.?);
    try std.testing.expectEqualStrings("complete", entries[1].Text);
    try std.testing.expectEqualStrings("c", entries[2].ID);
    try std.testing.expect(!try model.applySnapshot(a,
        \\{"NodeID":"host","PeerID":"a","ThreadID":"one","CutoffSeq":11,"Unchanged":true}
    ));
    try std.testing.expectError(error.WrongTarget, model.applySnapshot(a,
        \\{"NodeID":"attacker","PeerID":"a","ThreadID":"one","CutoffSeq":12}
    ));
    try std.testing.expectError(error.WrongTarget, model.applySnapshot(a,
        \\{"NodeID":"host","PeerID":"a","ThreadID":"one","CutoffSeq":12,"Timeline":[{"ID":"bad","ThreadID":"two"}]}
    ));
    try std.testing.expectEqual(11, model.snapshot.?.value.CutoffSeq);
    model.sync_ticket = 9;
    model.history_ticket = 10;
    model.history_error.set("Offline");
    try std.testing.expect(model.view().history_loading and !model.view().busy);
    model.select("a", "two");
    try std.testing.expect(model.sync_ticket == 0 and model.snapshot == null);
    try std.testing.expect(model.history_ticket == 0 and model.view().history_error.len == 0);
    try std.testing.expectError(error.WrongTarget, model.applySnapshot(a,
        \\{"NodeID":"host","PeerID":"a","ThreadID":"one","CutoffSeq":13}
    ));
    try model.updateStatus(a, "{}");
    try std.testing.expect(model.peer_id.len == 0 and model.view().host() == null);
}

test "tailnet command receipts and drafts are keyed by pairing and thread" {
    var model: Model = .{};
    defer model.deinit(std.testing.allocator);
    model.select("a", "one");
    model.command = .{ .peer = model.peer_id, .thread = model.thread_id };
    model.command.id.set("123");
    try model.unconfirmed.append(std.testing.allocator, model.command);
    try std.testing.expectEqualStrings("123", model.view().command_id);
    model.select("a", "two");
    try std.testing.expectEqualStrings("", model.view().command_id);
    model.select("b", "one");
    try std.testing.expectEqualStrings("", model.view().command_id);
    model.command = .{ .peer = model.peer_id, .thread = model.thread_id };
    model.command.id.set("456");
    try model.unconfirmed.append(std.testing.allocator, model.command);
    model.select("a", "one");
    try std.testing.expectEqualStrings("123", model.view().command_id);
    model.forgetCurrent();
    try std.testing.expectEqualStrings("", model.view().command_id);
    model.select("b", "one");
    try std.testing.expectEqualStrings("456", model.view().command_id);
    try std.testing.expect(root.wb.remote.draftKey("a", "one") != root.wb.remote.draftKey("b", "one"));
    try std.testing.expect(root.wb.remote.draftKey("a", "one") != root.wb.remote.draftKey("a", "two"));
}

test "tailnet selection is explicit with multiple hosts and after a pairing disappears" {
    const a = std.testing.allocator;
    var model: Model = .{};
    defer model.deinit(a);
    try model.updateStatus(a,
        \\{"peers":[{"peer_id":"a","node_id":"host","outgoing":true,"thread_id":"one"},
        \\          {"peer_id":"b","node_id":"elsewhere","outgoing":true,"thread_id":"one"}]}
    );
    try std.testing.expect(model.view().host() == null);
    model.select("a", "one");
    try std.testing.expect(try model.applySnapshot(a,
        \\{"NodeID":"host","PeerID":"a","ThreadID":"one","CutoffSeq":3}
    ));
    model.sync_ticket = 44;
    const remaining =
        \\{"peers":[{"peer_id":"b","node_id":"elsewhere","outgoing":true,"thread_id":"one"}]}
    ;
    try model.updateStatus(a, remaining);
    try std.testing.expect(model.view().host() == null);
    try std.testing.expect(model.snapshot == null and model.sync_ticket == 0);
    try model.updateStatus(a, remaining);
    try std.testing.expect(model.peer_id.len == 0 and model.thread_id.len == 0);
}

test "tailnet a lost pairing clears the active transcript before the next status arrives" {
    const a = std.testing.allocator;
    var m: Model = .{};
    defer m.deinit(a);
    try m.updateStatus(a,
        \\{"peers":[{"peer_id":"a","node_id":"host","outgoing":true,"thread_id":"one"}]}
    );
    try std.testing.expect(try m.applySnapshot(a,
        \\{"NodeID":"host","PeerID":"a","ThreadID":"one","CutoffSeq":9}
    ));
    m.sync_error.set("DeliveryUnknown");
    try std.testing.expect(!m.syncFailure(1));
    try std.testing.expect(m.snapshot != null and m.next_sync > 1.4 and m.next_sync < 1.6 and eq(m.sync_error.get(), "Offline"));
    m.sync_error.set("Unpaired");
    try std.testing.expect(m.syncFailure(6));
    try std.testing.expect(m.snapshot == null and m.view().host() == null and m.peer_id.len == 0);
    try std.testing.expectEqualStrings("Unpaired", m.error_name.get());
}

test "tailnet disabling a transport drops its snapshot and pending watch while preserving the pairing" {
    const a = std.testing.allocator;
    var m: Model = .{};
    defer m.deinit(a);
    try m.updateStatus(a,
        \\{"networks":[{"mode":"system","enabled":true}],
        \\ "peers":[{"peer_id":"a","node_id":"host","outgoing":true,"thread_id":"one"}]}
    );
    try std.testing.expect(try m.applySnapshot(a,
        \\{"NodeID":"host","PeerID":"a","ThreadID":"one","CutoffSeq":2}
    ));
    m.sync_ticket = 91;
    try m.updateStatus(a,
        \\{"networks":[{"mode":"system","enabled":false},{"mode":"embedded","enabled":true}],
        \\ "peers":[{"peer_id":"a","node_id":"host","outgoing":true,"thread_id":"one"}]}
    );
    try std.testing.expect(m.snapshot == null and m.sync_ticket == 0);
    try std.testing.expectEqualStrings("a", m.view().host().?.peer_id);
}

test "tailnet offline snapshots are scoped, current within a thread and dropped on grant or transport changes" {
    const check = std.testing;
    const a = check.allocator;
    var m: Model = .{};
    defer m.deinit(a);
    const status =
        \\{"networks":[{"mode":"system","enabled":true}],"peers":[
        \\ {"peer_id":"a","node_id":"host","outgoing":true,"control":true},
        \\ {"peer_id":"b","node_id":"other","outgoing":true,"control":false}]}
    ;
    try m.updateStatus(a, status);
    m.select("a", "one");
    try check.expect(try m.applySnapshot(a,
        \\{"NodeID":"host","PeerID":"a","ThreadID":"one","CutoffSeq":9,"Threads":[{"ID":"one"},{"ID":"two"}],"Timeline":[{"ID":"1","ThreadID":"one","Seq":1,"Text":"private"}]}
    ));
    m.last_synced = 10;
    m.sync_error.set("NotConnected");
    try check.expect(!m.syncFailure(11));
    try check.expect(m.view().cached and m.view().canQueue());
    m.select("b", "one");
    try check.expect(m.snapshot == null and !m.view().canQueue());
    try check.expectEqual(0, m.view().catalog.threads.len);
    m.select("a", "two");
    try check.expect(m.view().snapshot == null);
    try check.expectEqual(2, m.view().catalog.threads.len);
    try check.expectEqualStrings("two", m.view().catalog.threads[1].ID);
    m.select("a", "one");
    try check.expectEqualStrings("private", m.snapshot.?.value.Timeline[0].Text);
    try check.expect(m.view().cached and m.last_synced == 10);
    try check.expect(!try m.applySnapshot(a,
        \\{"NodeID":"host","PeerID":"a","ThreadID":"one","CutoffSeq":9,"Unchanged":true}
    ));
    m.select("a", "two");
    try m.updateStatus(a,
        \\{"networks":[{"mode":"system","enabled":false}],"peers":[{"peer_id":"a","node_id":"host","outgoing":true,"control":true}]}
    );
    try m.updateStatus(a, status);
    m.select("a", "one");
    try check.expect(m.snapshot == null);
    try check.expect(try m.applySnapshot(a,
        \\{"NodeID":"host","PeerID":"a","ThreadID":"one","CutoffSeq":11}
    ));
    try m.updateStatus(a,
        \\{"networks":[{"mode":"system","enabled":true}],"peers":[{"peer_id":"a","node_id":"changed","outgoing":true,"control":true}]}
    );
    try check.expect(m.snapshot == null and m.peer_id.len == 0);
}

test "tailnet outbox rejects stale peers, handles local delivery and cannot be redirected by a late list" {
    const check = std.testing;
    const a = check.allocator;
    var m: Model = .{};
    defer m.deinit(a);
    try m.updateStatus(a,
        \\{"networks":[{"mode":"system","enabled":true}],"peers":[{"peer_id":"a","node_id":"host","outgoing":true,"control":true}]}
    );
    m.select("a", "one");
    const pending =
        \\{"peer_id":"a","thread_id":"one","items":[{"peer_id":"a","thread_id":"one","command_id":"c","text":"queued","created_ms":100,"expires_ms":200,"state":"queued"}]}
    ;
    try check.expect(try m.applyOutbox(a, pending));
    try check.expect(!try m.applyOutbox(a, pending));
    try check.expect(m.hasPending() and m.view().deliveries[0].cancelable());
    try check.expectError(error.WrongTarget, m.applyOutbox(a,
        \\{"peer_id":"a","thread_id":"one","items":[{"peer_id":"b","thread_id":"one","command_id":"c","text":"wrong","created_ms":100,"expires_ms":200,"state":"queued"}]}
    ));
    try check.expectEqualStrings("queued", m.view().deliveries[0].text);
    try check.expectError(error.InvalidResponse, m.applyOutbox(a,
        \\{"peer_id":"a","thread_id":"one","items":[{"peer_id":"a","thread_id":"one","command_id":"c","created_ms":100,"expires_ms":200,"state":"accepted"}]}
    ));
    m.outbox_ticket = 239;
    m.select("a", "two");
    try check.expectError(error.WrongTarget, m.applyOutbox(a, pending));
    try check.expect(m.outbox_ticket == 0 and !m.hasPending() and m.view().deliveries.len == 0);
    m.sync_error.set("Forbidden");
    try check.expect(!m.view().canQueue());
}

test "tailnet read retries use bounded jitter and force a baseline after a missing delta" {
    try std.testing.expect(retryDelay("phone", 1) >= 0.45);
    try std.testing.expect(retryDelay("phone", 8) <= 15);
    try std.testing.expect(retryDelay("phone", 255) <= 15);
    var m: Model = .{};
    defer m.deinit(std.testing.allocator);
    m.sync_error.set("MissingBase");
    try std.testing.expect(!m.syncFailure(30));
    try std.testing.expect(m.next_sync > 30 and m.force_snapshot);
}

test "tailnet text append restores UTF-8 and a retained catalog without borrowing the previous arena" {
    const check = std.testing;
    const a = check.allocator;
    var m: Model = .{};
    defer m.deinit(a);
    try m.updateStatus(a,
        \\{"peers":[{"peer_id":"a","node_id":"host","outgoing":true,"control":true,"thread_id":"one"}]}
    );
    const catalog: [64]u8 = @splat('b');
    const chunk: [3200]u8 = @splat('x');
    const prefix = try std.mem.concat(a, u8, &.{ &chunk, "继续" });
    defer a.free(prefix);
    const base = t.Snapshot{
        .NodeID = "host",
        .PeerID = "a",
        .ThreadID = "one",
        .CutoffSeq = 9,
        .StateID = &catalog,
        .Timeline = &.{.{ .ID = "m", .ThreadID = "one", .Seq = 3, .Text = prefix }},
        .Threads = &.{.{ .ID = "one", .Title = "Remote conversation" }},
        .Projects = &.{.{ .ID = "p", .Name = "Demo" }},
        .Runs = &.{.{ .ID = "r", .ThreadID = "one", .State = "running" }},
        .Approvals = &.{.{ .ID = "review", .ThreadID = "one", .Summary = "read only" }},
    };
    var hash: [64]u8 = undefined;
    try check.expect(reuseBase(.{}, &hash) == null);
    const bytes = try std.json.Stringify.valueAlloc(a, base, .{});
    defer a.free(bytes);
    try check.expect(try m.applySnapshot(a, bytes));
    const known = reuseBase(m.snapshot.?.value, &hash).?;
    var delta = t.Snapshot{
        .NodeID = "host",
        .PeerID = "a",
        .ThreadID = "one",
        .CutoffSeq = 10,
        .StateID = &catalog,
        .SameState = true,
        .TimelineDelta = true,
        .AppendTo = known.Tail,
        .Timeline = &.{.{ .ID = "m", .ThreadID = "one", .Seq = 3, .Text = "读取" }},
    };
    const update = try std.json.Stringify.valueAlloc(a, delta, .{});
    defer a.free(update);
    try check.expect(try m.applySnapshot(a, update));
    const v = m.snapshot.?.value;
    try check.expect(!v.SameState and v.AppendTo == null);
    try check.expectEqualStrings("继续读取", v.Timeline[0].Text[chunk.len..]);
    try check.expectEqualStrings("Remote conversation", v.Threads[0].Title);
    try check.expectEqualStrings("Demo", v.Projects[0].Name);
    try check.expectEqualStrings("running", v.Runs[0].State);
    try check.expectEqualStrings("read only", v.Approvals[0].Summary);
    // A replay must not append the same suffix twice, even if the clock
    // and peer IDs are unchanged.
    try check.expectError(error.MissingBase, m.applySnapshot(a, update));
    try check.expectEqual(10, m.snapshot.?.value.CutoffSeq);
    delta.AppendTo = null;
    delta.Timeline = &.{};
    delta.CutoffSeq = 11;
    const cursor_only = try std.json.Stringify.valueAlloc(a, delta, .{});
    defer a.free(cursor_only);
    const original = m.snapshot.?.arena;
    try check.expect(!try m.applySnapshot(a, cursor_only));
    try check.expectEqual(11, m.snapshot.?.value.CutoffSeq);
    try check.expect(original == m.snapshot.?.arena);
    try check.expectEqualStrings("继续读取", m.snapshot.?.value.Timeline[0].Text[chunk.len..]);
    delta.CutoffSeq = 12;
    delta.StateID = "unrelated";
    const wrong = try std.json.Stringify.valueAlloc(a, delta, .{});
    defer a.free(wrong);
    try check.expectError(error.MissingBase, m.applySnapshot(a, wrong));
    try check.expectEqual(11, m.snapshot.?.value.CutoffSeq);
}

test "tailnet a late page at capacity cannot evict the newest live message or roll back its cursor" {
    const a = std.testing.allocator;
    var model: Model = .{};
    defer model.deinit(a);
    model.snapshot = try parse(t.Snapshot, a,
        \\{"NodeID":"host","PeerID":"a","ThreadID":"one","CutoffSeq":9012}
    );
    const mem = model.snapshot.?.arena.allocator();
    const live = try mem.alloc(t.Message, max_messages);
    for (live, 2..) |*item, seq| {
        item.* = .{ .ThreadID = "one", .ID = try std.fmt.allocPrint(mem, "item-{d}", .{seq}), .Seq = @intCast(seq) };
    }
    live[live.len - 1].Text = "latest";
    model.snapshot.?.value.Timeline = live;
    try model.applyHistory(a,
        \\{"NodeID":"host","PeerID":"a","ThreadID":"one","Entries":[{"ThreadID":"one","ID":"older","Seq":1}]}
    );
    const view = model.snapshot.?.value;
    try std.testing.expectEqual(max_messages, view.Timeline.len);
    try std.testing.expectEqual(2, view.Timeline[0].Seq);
    try std.testing.expectEqualStrings("latest", view.Timeline[max_messages - 1].Text);
    try std.testing.expect(view.HasOlder);
    try std.testing.expectEqual(9012, view.CutoffSeq);
}

test "tailnet sidebar opens a remote thread, isolates same-ID drafts and restores local selection" {
    const check = std.testing;
    const wb = root.wb;
    const press = struct {
        fn click(desktop: *D, id: u64, now: f64) !void {
            const c = desktop.c;
            const r = for (c.layout.regions.items) |reg| {
                if (reg.id == id) break reg.rect;
            } else return error.ControlMissing;
            const x = r.x + r.w / 2;
            const y = r.y + r.h / 2;
            try check.expectEqual(id, c.layout.hitTest(x, y).?.id);
            try c.feed(.{ .down = .{ .x = x, .y = y } });
            _ = try desktop.frame(1280, 800, 1, now, false);
            try c.feed(.{ .up = .{ .x = x, .y = y } });
            _ = try desktop.frame(1280, 800, 1, now + 0.01, false);
            _ = try desktop.frame(1280, 800, 1, now + 0.05, false);
        }
    }.click;
    var d = try D.init(check.allocator, check.io, .{ .persist = false }, null);
    defer d.deinit();
    d.bind(null);
    d.prefs.value.ReduceMotion = true;
    try d.store.select("local", "one");
    try d.store.applySnapshot(try root.app.protocol.parse(root.app.protocol.Snapshot, d.a,
        \\{"Projects":[{"ID":"local","Name":"Kephal"}],"Threads":[{"ID":"one","ProjectID":"local","Title":"Local"}]}
    ), "one");
    const m = &d.catalog.tailnet;
    try m.updateStatus(d.a,
        \\{"networks":[{"mode":"lan","enabled":true,"state":"online"}],
        \\"peers":[{"mode":"lan","peer_id":"a","node_id":"first","name":"Desk","outgoing":true,"control":true},
        \\         {"mode":"lan","peer_id":"b","node_id":"second","name":"Laptop","outgoing":true,"control":true}]}
    );
    _ = try d.frame(1280, 800, 1, 1, false);
    const local = wb.keyId(wb.id("sidebar.row"), "one");
    const desk = wb.keyId(wb.keyId(wb.id("machine.row"), "lan"), "a");
    const laptop = wb.keyId(wb.keyId(wb.id("machine.row"), "lan"), "b");
    try press(&d, wb.id("machine.local"), 2);
    try check.expect(d.work.side.machines.local_closed);
    for (d.c.layout.regions.items) |reg| try check.expect(reg.id != local);
    try press(&d, desk, 2.2);
    try press(&d, laptop, 2.4);
    try check.expect(!m.on_stage and !d.work.side.scope_open and m.groups.items.len == 2);
    m.groups.items[0].ticket = 80;
    m.groups.items[1].ticket = 81;
    try complete(&d, &.{ .allocator = d.a, .ticket = 80, .method = names.call, .outcome = .{ .rpc = error.DeliveryUnknown } });
    try check.expect(m.groups.items[0].notice == .no_reply and m.groups.items[0].next_refresh > d.c.now);
    _ = try d.frame(1280, 800, 1, 2.6, false);
    try press(&d, wb.keyId(wb.id("machine.retry.catalog"), "a"), 2.7);
    try check.expectEqual(0, m.groups.items[0].next_refresh);
    try check.expectEqual(81, m.groups.items[1].ticket);
    try check.expect(!m.on_stage and eq(d.store.active_thread, "one"));
    m.groups.items[1].ticket = 0;
    try m.updateGroup(d.a, &m.groups.items[0],
        \\{"NodeID":"first","PeerID":"a","Projects":[{"ID":"p","Name":"Remote"}],"Threads":[{"ID":"one","ProjectID":"p","Title":"Test"}]}
    );
    try m.updateGroup(d.a, &m.groups.items[1],
        \\{"NodeID":"second","PeerID":"b","Projects":[{"ID":"p","Name":"Remote"}],"Threads":[{"ID":"one","ProjectID":"p","Title":"Other"}]}
    );
    _ = try d.frame(1280, 800, 1, 3, false);
    try press(&d, wb.id("machine.local"), 3.2);
    try check.expect(!d.work.side.machines.local_closed);
    const pen = wb.w.childId(wb.keyId(wb.id("side.project"), "remote.project/a/p"), 1);
    try press(&d, pen, 4);
    try check.expectEqualStrings("a", d.work.machines.host.?.peer_id);
    try check.expectEqualStrings("p", m.new_project.get());
    try check.expectEqual(wb.remote.newDraftKey("a", "p"), d.work.compose.current.?);
    try check.expect(d.work.machines.can_send);
    try press(&d, wb.keyId(wb.id("sidebar.row"), "remote/a/one"), 5);
    try check.expect(m.on_stage and m.new_project.len == 0);
    try check.expectEqualStrings("one", m.thread_id.get());
    _ = try m.applySnapshot(d.a,
        \\{"NodeID":"first","PeerID":"a","ThreadID":"one","Threads":[{"ID":"one","ProjectID":"p","Title":"Test","Runtime":"codex"}],
        \\"Timeline":[{"ID":"i","Seq":1,"ThreadID":"one","Kind":"input","Text":"hello"},{"ID":"a","Seq":2,"ThreadID":"one","Kind":"assistant","Text":"**Hello**"}]}
    );
    _ = try d.frame(1280, 800, 1, 6, false);
    inline for ([_]Str{ "chat.header", "composer.editor", "composer.dock", "header.session.actions", "new.thread", "side.scope.open", "side.board", "side.dag", "composer.attach", "composer.perm", "model.open" }) |key| {
        for (d.c.layout.regions.items) |reg| {
            if (reg.id == wb.id(key)) break;
        } else return error.ControlMissing;
    }
    try check.expectEqual(wb.keyId(wb.id("chat.thread"), m.conversation.key), d.work.timeline.thread);
    try check.expectEqual(2, m.conversation.entries.len);
    try check.expect(d.work.timeline.segments.items.len >= 2);
    try press(&d, wb.id("header.session.actions"), 6.1);
    try check.expect(d.work.side.machines.delivery_open);
    const draft = root.wb.remote.draftKey("a", "one");
    try check.expectEqual(draft, d.work.compose.current.?);
    try d.work.compose.drafts.getPtr(draft).?.editor.setText("first host only");
    m.sync_ticket = 92;
    try d.c.feed(.{ .key = .{ .code = .escape, .mods = .{} } });
    _ = try d.frame(1280, 800, 1, 6.3, false);
    _ = try d.frame(1280, 800, 1, 6.55, false);
    try check.expect(!d.work.side.machines.delivery_open);
    try press(&d, wb.keyId(wb.id("sidebar.row"), "remote/b/one"), 6.6);
    try check.expect(m.snapshot == null and m.sync_ticket == 0);
    try check.expectError(error.WrongTarget, m.applySnapshot(d.a,
        \\{"NodeID":"first","PeerID":"a","ThreadID":"one"}
    ));
    _ = try m.applySnapshot(d.a,
        \\{"NodeID":"second","PeerID":"b","ThreadID":"one","Threads":[{"ID":"one","Title":"Other"}]}
    );
    _ = try d.frame(1280, 800, 1, 7, false);
    const other = root.wb.remote.draftKey("b", "one");
    try check.expectEqual(other, d.work.compose.current.?);
    try check.expectEqualStrings("", d.work.compose.drafts.getPtr(other).?.editor.text());
    try check.expectEqualStrings("first host only", d.work.compose.drafts.getPtr(draft).?.editor.text());
    try check.expectError(error.WrongTarget, machine(&d, .{ .operate = .{ .peer = "a", .thread = "one", .intent = .{ .send = .{ .text = "stale" } } } }));
    try check.expect(!d.work.side.machines.delivery_open);
    var pending: Pending = .{ .draft_hash = settings.id("old draft") };
    pending.peer.set("a");
    pending.thread.set("one");
    try clearDraft(&d, pending);
    try check.expectEqualStrings("first host only", d.work.compose.drafts.getPtr(draft).?.editor.text());
    pending.draft_hash = settings.id("first host only");
    try clearDraft(&d, pending);
    try check.expectEqualStrings("", d.work.compose.drafts.getPtr(draft).?.editor.text());
    try press(&d, laptop, 8);
    try check.expect(m.on_stage and m.groups.items.len == 1 and eq("b", m.peer_id.get()));
    try press(&d, local, 8.3);
    try check.expect(!m.on_stage and d.work.machines.host == null);
    try check.expectEqualStrings("local", d.store.active_project);
    try check.expectEqualStrings("one", d.store.active_thread);
}

test "tailnet disabling the last network restores the local chat without forgetting the peer" {
    const check = std.testing;
    var d = try D.init(check.allocator, check.io, .{ .persist = false }, null);
    defer d.deinit();
    d.bind(null);
    d.prefs.value.ReduceMotion = true;
    try d.store.select("local", "one");
    try d.store.applySnapshot(try root.app.protocol.parse(root.app.protocol.Snapshot, d.a,
        \\{"Projects":[{"ID":"local","Name":"Kephal"}],"Threads":[{"ID":"one","ProjectID":"local","Title":"Local"}]}
    ), "one");
    const m = &d.catalog.tailnet;
    const online =
        \\{"networks":[{"mode":"lan","enabled":true}],"peers":[{"mode":"lan","peer_id":"a","node_id":"desk","outgoing":true,"control":true}]}
    ;
    try applyStatus(&d, online);
    try machine(&d, .{ .expand = "a" });
    try machine(&d, .{ .select = .{ .peer_id = "a", .thread_id = "one" } });
    d.work.side.machines.local_closed = true;
    _ = try d.frame(1280, 800, 1, 1, false);
    try check.expect(m.on_stage);
    m.action = .config;
    try finish(&d, m,
        \\{"networks":[{"mode":"lan","enabled":false}],"peers":[{"mode":"lan","peer_id":"a","node_id":"desk","outgoing":true,"control":true}]}
    );
    _ = try d.frame(1280, 800, 1, 2, false);
    try check.expect(!m.on_stage and d.work.machines.host == null);
    try check.expectEqual(0, m.groups.items.len);
    try check.expectEqual(1, m.view().status.peers.len);
    try check.expectEqualStrings("one", d.store.active_thread);
    try check.expectError(error.Offline, machine(&d, .{ .select = .{ .peer_id = "a", .thread_id = "one" } }));
    const wb = root.wb;
    const desk = wb.keyId(wb.keyId(wb.id("machine.row"), "lan"), "a");
    var local_visible = false;
    for (d.c.layout.regions.items) |reg| {
        try check.expect(reg.id != wb.id("machine.local") and reg.id != desk);
        if (reg.id == wb.keyId(wb.id("sidebar.row"), "one")) local_visible = true;
    }
    try check.expect(local_visible);
    try applyStatus(&d, online);
    _ = try d.frame(1280, 800, 1, 3, false);
    try check.expect(!m.on_stage);
    for (d.c.layout.regions.items) |reg| {
        if (reg.id == desk) break;
    } else return error.ControlMissing;
}

test "tailnet first connection expands only the requested transport without switching conversations" {
    const check = std.testing;
    var d = try D.init(check.allocator, check.io, .{ .persist = false }, null);
    defer d.deinit();
    d.bind(null);
    const m = &d.catalog.tailnet;
    m.requested = .{ .mode = .lan, .node = .{}, .device = .{} };
    m.requested.?.node.set("desk");
    m.requested.?.device.set("desk");
    d.work.side.scope_open = true;
    try m.updateStatus(d.a,
        \\{"matches":[{"mode":"lan","device_id":"desk","node_id":"desk","name":"Work","request_id":"id","outgoing":true,"verification":"12345 67890","expires":1000}],
        \\"peers":[{"mode":"system","peer_id":"wrong-net","node_id":"desk","device_id":"desk","outgoing":true}]}
    );
    try followRequest(&d);
    try check.expect(!m.on_stage and m.requested != null);
    const paired =
        \\{"peers":[{"mode":"system","peer_id":"wrong-net","node_id":"desk","device_id":"desk","outgoing":true},
        \\         {"mode":"lan","peer_id":"correct","node_id":"desk","device_id":"desk","outgoing":true}]}
    ;
    try m.updateStatus(d.a, paired);
    try followRequest(&d);
    try check.expect(!m.on_stage and m.requested == null);
    try check.expectEqualStrings("correct", m.groups.items[0].peer_id);
    leave(&d);
    try followRequest(&d);
    try check.expect(!m.on_stage and m.requested == null);
}

test "tailnet device expansion loads the catalog and leaves the active session unchanged" {
    const check = std.testing;
    var d = try D.init(check.allocator, check.io, .{ .persist = false }, null);
    defer d.deinit();
    d.bind(null);
    const m = &d.catalog.tailnet;
    try m.updateStatus(d.a,
        \\{"networks":[{"mode":"lan","enabled":true}],"peers":[{"mode":"lan","peer_id":"a","node_id":"desk","outgoing":true,"control":true}]}
    );
    try machine(&d, .{ .expand = "a" });
    m.groups.items[0].ticket = 91;
    const reply = try root.app.ipc_client.framing.decodeResponse(d.a,
        \\{"version":1,"request_id":"catalog","result":{"NodeID":"desk","PeerID":"a","Threads":[
        \\{"ID":"old","LastActiveAt":"2026-09-01T00:00:00Z"},
        \\{"ID":"new","LastActiveAt":"2026-09-02T00:00:00Z"},
        \\{"ID":"archived","Archived":true,"LastActiveAt":"2026-09-03T00:00:00Z"}]}}
    , "catalog");
    defer reply.deinit();
    try complete(&d, &.{ .allocator = d.a, .ticket = 91, .method = names.call, .outcome = .{ .rpc = reply } });
    try check.expect(!m.on_stage and m.thread_id.len == 0);
    try check.expectEqual(3, m.groups.items[0].catalog.threads.len);
    try machine(&d, .{ .select = .{ .peer_id = "a", .thread_id = "old" } });
    _ = try m.applySnapshot(d.a,
        \\{"NodeID":"desk","PeerID":"a","ThreadID":"old","Threads":[{"ID":"old"}],"Timeline":[{"ID":"m","ThreadID":"old","Seq":8,"Kind":"input","Text":"message"}]}
    );
    leave(&d);
    try machine(&d, .{ .select = .{ .peer_id = "a", .thread_id = "old" } });
    try check.expectEqualStrings("old", m.thread_id.get());
    try check.expectEqualStrings("message", m.conversation.entries[0].Text);
    try check.expect(m.cached and !m.machines(0).ready);
}

test "tailnet device catalogs recover on rediscovery and reject late replies across a fold" {
    const check = std.testing;
    var d = try D.init(check.allocator, check.io, .{ .persist = false }, null);
    defer d.deinit();
    d.bind(null);
    const m = &d.catalog.tailnet;
    const paired =
        \\{"networks":[{"mode":"system","enabled":true,"state":"online","peers":[{"id":"mac","usable":true,"online":true}]}],
        \\"peers":[{"mode":"system","peer_id":"grant","device_id":"mac","node_id":"host","outgoing":true}]}
    ;
    const reachable =
        \\{"networks":[{"mode":"system","enabled":true,"state":"online","peers":[{"id":"mac","node_id":"host","usable":true,"online":true}]}],
        \\"peers":[{"mode":"system","peer_id":"grant","device_id":"mac","node_id":"host","outgoing":true}]}
    ;
    try m.updateStatus(d.a, paired);
    try machine(&d, .{ .expand = "grant" });
    const g = &m.groups.items[0];
    g.ticket = 101;
    try complete(&d, &.{ .allocator = d.a, .ticket = 101, .method = names.call, .outcome = .{ .rpc = error.DeliveryUnknown } });
    try check.expect(g.failed and g.notice == .no_reply and g.snapshot == null);
    try m.updateStatus(d.a, paired);
    try check.expect(g.next_refresh > 0);
    try m.updateStatus(d.a, reachable);
    try check.expectEqual(0, g.next_refresh);
    g.ticket = 102;
    const reply = try root.app.ipc_client.framing.decodeResponse(d.a,
        \\{"version":1,"request_id":"new","result":{"NodeID":"host","PeerID":"grant","StateID":"same","Threads":[{"ID":"one","Title":"Loaded"}]}}
    , "new");
    defer reply.deinit();
    try complete(&d, &.{ .allocator = d.a, .ticket = 102, .method = names.call, .outcome = .{ .rpc = reply } });
    try check.expect(!g.failed and g.catalog.threads.len == 1);
    g.ticket = 103;
    try machine(&d, .{ .expand = "grant" });
    try check.expect(m.groups.items.len == 0 and m.folded[0] != null);
    try machine(&d, .{ .expand = "grant" });
    const reopened = &m.groups.items[0];
    try check.expect(reopened.failed and reopened.snapshot != null);
    try check.expectEqualStrings("Loaded", reopened.catalog.threads[0].Title);
    reopened.ticket = 104;
    try complete(&d, &.{ .allocator = d.a, .ticket = 103, .method = names.call, .outcome = .{ .rpc = error.Forbidden } });
    try check.expectEqual(104, reopened.ticket);
    try complete(&d, &.{ .allocator = d.a, .ticket = 104, .method = names.call, .outcome = .{ .rpc = reply } });
    try check.expect(!reopened.failed and reopened.catalog.threads.len == 1);
    catalogFailure(m, reopened, "Timeout", 30);
    try check.expect(reopened.failed and reopened.catalog.threads.len == 1);
    catalogFailure(m, reopened, "WrongTarget", 50);
    try check.expect(reopened.notice == .denied and reopened.snapshot == null and reopened.catalog.threads.len == 0);
    try check.expect(!m.on_stage);
}

test "tailnet folded device catalogs cannot outlive a grant or retain a scoped transcript" {
    const check = std.testing;
    var m: Model = .{};
    const a = check.allocator;
    defer m.deinit(a);
    try m.updateStatus(a,
        \\{"networks":[{"mode":"system","enabled":true}],"peers":[{"peer_id":"a","node_id":"old","outgoing":true}]}
    );
    try m.expand(a, m.status.?.value.peers[0]);
    try m.updateGroup(a, &m.groups.items[0],
        \\{"NodeID":"old","PeerID":"a","Threads":[{"ID":"one"}]}
    );
    m.fold(a, 0);
    try check.expect(m.folded[0] != null);
    try m.updateStatus(a,
        \\{"networks":[{"mode":"system","enabled":true}],"peers":[{"peer_id":"a","node_id":"old","thread_id":"one","outgoing":true}]}
    );
    try check.expect(m.folded[0] == null);
    try m.expand(a, m.status.?.value.peers[0]);
    try check.expect(m.groups.items[0].snapshot == null);
    try m.updateGroup(a, &m.groups.items[0],
        \\{"NodeID":"old","PeerID":"a","ThreadID":"one","Threads":[{"ID":"one"}],"Timeline":[{"ThreadID":"one","ID":"entry","Seq":2}]}
    );
    m.fold(a, 0);
    try check.expect(m.folded[0] == null);
}

test "tailnet new chats keep the original peer and draft across a fold and a late reply" {
    const check = std.testing;
    var d = try D.init(check.allocator, check.io, .{ .persist = false }, null);
    defer d.deinit();
    d.bind(null);
    const m = &d.catalog.tailnet;
    try m.updateStatus(d.a,
        \\{"networks":[{"mode":"lan","enabled":true}],"peers":[
        \\{"mode":"lan","peer_id":"a","node_id":"desk","outgoing":true,"control":true},
        \\{"mode":"lan","peer_id":"b","node_id":"other","outgoing":true,"control":false},
        \\{"mode":"lan","peer_id":"c","node_id":"scoped","outgoing":true,"control":true,"thread_id":"one"}]}
    );
    try check.expectError(error.Forbidden, newSession(&d, "b", "p"));
    try check.expectError(error.Forbidden, newSession(&d, "c", "p"));
    try machine(&d, .{ .expand = "a" });
    try check.expectError(error.WrongTarget, m.updateGroup(d.a, &m.groups.items[0],
        \\{"NodeID":"other","PeerID":"a","Projects":[{"ID":"p"}]}
    ));
    try m.updateGroup(d.a, &m.groups.items[0],
        \\{"NodeID":"desk","PeerID":"a","Projects":[{"ID":"p","Name":"Kephal"},{"ID":"old","Archived":true}]}
    );
    try check.expectError(error.WrongTarget, newSession(&d, "a", "old"));
    try newSession(&d, "a", "p");
    try machine(&d, .{ .expand = "a" });
    try check.expectEqual(0, m.groups.items.len);
    _ = try d.frame(1280, 800, 1, 1, false);
    try check.expectEqualStrings("Kephal", d.work.machines.projects[0].Name);
    const key = root.wb.remote.newDraftKey("a", "p");
    try d.work.compose.drafts.getPtr(key).?.editor.setText("first");
    var cmd = Creation{ .ticket = 31, .id = @splat('a'), .peer = m.peer_id, .project = m.new_project, .text_hash = settings.id("first") };
    cmd.node.set("desk");
    m.creation = cmd;
    const reply = try root.app.ipc_client.framing.decodeResponse(d.a,
        \\{"version":1,"request_id":"new","result":{"method":"thread.create","command_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","thread_id":"created","run_id":"r","state":"accepted"}}
    , "new");
    defer reply.deinit();
    try complete(&d, &.{ .allocator = d.a, .ticket = 31, .method = names.call, .outcome = .{ .rpc = reply } });
    try check.expectEqualStrings("created", m.thread_id.get());
    try check.expectEqualStrings("", d.work.compose.drafts.getPtr(key).?.editor.text());
    try d.work.compose.drafts.getPtr(key).?.editor.setText("edited while sending");
    cmd.ticket = 32;
    m.creation = cmd;
    try show(&d, "b", "one");
    try complete(&d, &.{ .allocator = d.a, .ticket = 32, .method = names.call, .outcome = .{ .rpc = reply } });
    try check.expectEqualStrings("b", m.peer_id.get());
    try check.expectEqualStrings("one", m.thread_id.get());
    try check.expectEqualStrings("edited while sending", d.work.compose.drafts.getPtr(key).?.editor.text());
    try machine(&d, .{ .expand = "a" });
    try m.updateStatus(d.a, "{}");
    try check.expectEqual(0, m.groups.items.len);
    try check.expect(!m.on_stage);
}
