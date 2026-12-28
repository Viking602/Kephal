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

pub const Model = struct {
    status: ?std.json.Parsed(t.Status) = null,
    snapshot: ?std.json.Parsed(t.Snapshot) = null,
    cache: [3]?Cached = @splat(null),
    cached: bool = false,
    last_synced: f64 = 0,
    restored_at: f64 = 0,
    last_arrival: f64 = 0,
    arrival_seq: i64 = 0,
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
    next_sync: f64 = 0,
    sync_started: f64 = 0,

    pub fn deinit(m: *Model, a: A) void {
        m.unconfirmed.deinit(a);
        m.purgeCache("");
        clear(&m.outbox);
        clear(&m.status);
        clear(&m.snapshot);
        clear(&m.invite);
        clear(&m.receipt);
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
        const st = m.status orelse return .{};
        // Keep the picker usable while a new conversation is downloading.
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
            .last_arrival = m.last_arrival,
            .arrival_seq = m.arrival_seq,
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
        for (&m.cache) |*slot| if (slot.*) |entry| {
            if (peer.len != 0 and !eq(entry.snapshot.value.PeerID, peer)) continue;
            entry.snapshot.deinit();
            slot.* = null;
        };
    }

    fn clearSelection(m: *Model) void {
        clear(&m.snapshot);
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
        m.last_arrival = 0;
        m.arrival_seq = 0;
        m.restored_at = 0;
        m.force_snapshot = false;
    }

    fn select(m: *Model, peer: Str, thread: Str) void {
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
                    restore = .{ .snapshot = snap, .synced = m.last_synced };
                } else {
                    var at: usize = 0;
                    while (at < m.cache.len - 1 and m.cache[at] != null) at += 1;
                    if (m.cache[at]) |old| old.snapshot.deinit();
                    while (at != 0) : (at -= 1) m.cache[at] = m.cache[at - 1];
                    m.cache[0] = .{ .snapshot = snap, .synced = m.last_synced };
                }
                m.snapshot = null;
            }
        }
        m.clearSelection();
        m.sync_error.len = 0;
        m.failures = 0;
        if (restore) |copy| {
            m.snapshot = copy.snapshot;
            m.last_synced = copy.synced;
            m.cached = true;
        }
    }

    fn updateStatus(m: *Model, a: A, bytes: Str) !void {
        const result = try parse(t.Status, a, bytes);
        const initial = m.status == null;
        m.status_error.len = 0;
        clear(&m.status);
        m.status = result;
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
        clear(&m.snapshot);
        m.snapshot = result;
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
        clear(&m.snapshot);
        m.snapshot = result;
    }
};

pub fn refresh(d: *D) !void {
    const m = &d.catalog.tailnet;
    if (m.status_ticket != 0) return;
    m.status_ticket = try d.submit(names.status, t.StatusParams{ .include_login = true });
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
    const draft_key = settings.tailnetDraftKey(cmd.peer.get(), cmd.thread.get());
    const ed = try d.modal.editor(draft_key, "", true);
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
        .config => |params| try d.submit(names.config, params),
        .login => try d.submit(names.login, .{}),
        .logout => try d.submit(names.logout, .{}),
        .revoke => |id| try d.submit(names.revoke, t.RevokeParams{ .peer_id = id }),
        .pair => |params| try d.submit(names.pair, params),
        .invite => |params| try d.submit(names.invite, params),
        .select => |p| {
            const status = m.status orelse return error.Offline;
            for (status.value.peers) |host| {
                if (!host.outgoing or host.pending or !eq(host.peer_id, p.peer_id)) continue;
                if (p.thread_id.len > 240 or (host.thread_id.len != 0 and p.thread_id.len != 0 and !eq(host.thread_id, p.thread_id))) return error.WrongTarget;
                if (d.worker) |worker| worker.cancelTailnetReads();
                m.select(host.peer_id, settings.fallback(host.thread_id, p.thread_id));
                d.modal.tailnet_messages = 24;
                d.modal.tailnet_expand_queue = false;
                d.modal.tailnet_confirm = 0;
                d.modal.remote_page = 1;
                return;
            }
            return error.Unpaired;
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

pub fn poll(d: *D) !void {
    if (!d.modal.open or d.modal.tab != .relay or d.worker == null or !d.c.scheduler.window_visible) return;
    const m = &d.catalog.tailnet;
    const page = d.modal.remote_page orelse 0;
    if (page == 2) return;
    if (m.status_ticket == 0 and m.ticket == 0 and pendingStatus(m)) {
        if (m.next_status <= d.c.now) try refresh(d) else d.c.scheduleRefresh(m.next_status - d.c.now);
    }
    if (page != 1) return;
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

fn finish(d: *D, m: *Model, bytes: Str) !void {
    switch (m.action) {
        .config, .login, .logout, .revoke => {
            m.status_ticket = 0;
            try m.updateStatus(d.a, bytes);
            m.next_status = d.c.now + 0.75;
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
            if (d.worker) |worker| worker.cancelTailnetReads();
            m.select(result.value.peer_id, result.value.thread_id);
            m.status_ticket = 0;
            try refresh(d);
            d.modal.remote_page = 1;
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

pub fn complete(d: *D, node: *const Item) !void {
    const m = &d.catalog.tailnet;
    if (node.ticket == 0) return;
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
        d.modal.tailnet_messages += 32;
        return;
    }
    if (node.ticket == m.sync_ticket) {
        m.sync_ticket = 0;
        const bytes = response(node, &m.sync_error) orelse {
            d.c.requestFrame();
            if (m.syncFailure(d.c.now)) try refresh(d);
            return poll(d);
        };
        const tail = if (m.snapshot) |snap| snap.value.Timeline else &.{};
        const last_seq = if (tail.len > 0) tail[tail.len - 1].Seq else 0;
        const animate = m.snapshot != null;
        const changed = m.applySnapshot(d.a, bytes) catch |err| {
            m.sync_error.set(@errorName(err));
            d.c.requestFrame();
            if (m.syncFailure(d.c.now)) try refresh(d);
            return poll(d);
        };
        if (changed or m.sync_error.len != 0 or m.cached or d.c.now - m.sync_started > 6) d.c.requestFrame();
        const fresh = m.snapshot.?.value.Timeline;
        if (changed and animate and fresh.len > 0 and fresh[fresh.len - 1].Seq > last_seq) {
            m.last_arrival = d.c.now;
            m.arrival_seq = last_seq;
        }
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
        m.next_status = d.c.now + 2.5;
        defer d.c.requestFrame();
        const bytes = response(node, &m.status_error) orelse return;
        try m.updateStatus(d.a, bytes);
    } else if (node.ticket == m.ticket) {
        m.ticket = 0;
        defer d.c.requestFrame();
        const bytes = response(node, &m.error_name) orelse {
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
    try std.testing.expect(settings.tailnetDraftKey("a", "one") != settings.tailnetDraftKey("b", "one"));
    try std.testing.expect(settings.tailnetDraftKey("a", "one") != settings.tailnetDraftKey("a", "two"));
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
