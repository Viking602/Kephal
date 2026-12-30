//! Write-ahead undo data for the real filesystem. No reset, checkout, staging,
//! or "best effort" overwrite of a path that has acquired a third value.
const std = @import("std");
const afs = @import("mod.zig");
const tree = afs.tree;
const files = afs.files;
const fs = afs.fs;
const db_t = afs.Db;
const Entry = tree.Entry;
const Str = []const u8;
const eq = fs.eq;

pub const Patch = struct {
    path: Str,
    before: ?Entry,
    after: ?Entry,
    before_bits: ?u16 = null,
    after_bits: ?u16 = null,
};

pub fn diff(db: db_t, old: Str, new: Str) ![]Patch {
    var changes: std.ArrayList(Patch) = .empty;
    try diffLevel(db, old, new, "", &changes);
    std.mem.sort(Patch, changes.items, {}, struct {
        fn less(_: void, x: Patch, y: Patch) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.less);
    return changes.items;
}

/// Merkle nodes shared by both versions require no I/O, even when a sibling
/// changed. The flat patch remains sorted in the same order as tree.list.
fn diffLevel(db: db_t, old: Str, new: Str, parent: Str, changes: *std.ArrayList(Patch)) !void {
    if (eq(old, new)) return;
    const left = if (old.len == 0) &.{} else try db.load([]const Entry, "tree", old);
    const right = if (new.len == 0) &.{} else try db.load([]const Entry, "tree", new);
    var i: usize = 0;
    var j: usize = 0;
    while (i < left.len or j < right.len) {
        const order = if (i == left.len) std.math.Order.gt else if (j == right.len) std.math.Order.lt else std.mem.order(u8, left[i].path, right[j].path);
        const before = if (order == .gt) null else left[i];
        const after = if (order == .lt) null else right[j];
        if (order != .gt) i += 1;
        if (order != .lt) j += 1;
        if (Entry.matches(before, after)) continue;
        const name = if (before) |e| e.path else after.?.path;
        const path = if (parent.len == 0) name else try std.fmt.allocPrint(db.a, "{s}/{s}", .{ parent, name });
        try fs.validate(path);
        const left_dir = before != null and before.?.mode == .directory;
        const right_dir = after != null and after.?.mode == .directory;
        if (left_dir or right_dir) {
            try diffLevel(db, if (left_dir) before.?.id else "", if (right_dir) after.?.id else "", path, changes);
        }
        const from = if (before != null and !left_dir) before.?.renamed(path) else null;
        const to = if (after != null and !right_dir) after.?.renamed(path) else null;
        if (from != null or to != null) try changes.append(db.a, .{ .path = path, .before = from, .after = to });
    }
}

pub fn matches(db: db_t, file: ?files.File, entry: ?Entry) !bool {
    const f = file orelse return entry == null;
    const e = entry orelse return false;
    if (f.stat.nlink != 1 or (!fs.windows and f.mode != e.mode)) return false;
    return e.contentMatches(db.a, f.bytes);
}

pub fn preflight(db: db_t, path: Str, patches: []Patch) !void {
    for (patches) |*patch| {
        const cur = try files.read(std.heap.smp_allocator, path, patch.path);
        defer if (cur) |file| std.heap.smp_allocator.free(file.bytes);
        if (cur != null and patch.before == null) return error.UntrackedPathCollision;
        if (!try matches(db, cur, patch.before)) return error.ConcurrentWorkspaceChange;
        patch.before_bits = try files.metadata(db, path, patch.path, cur);
        patch.after_bits = files.replacementBits(patch.before_bits, patch.after);
    }
}

const Observed = struct { before: bool, after: bool };

fn observe(db: db_t, path: Str, patch: Patch) !Observed {
    const cur = try files.read(std.heap.smp_allocator, path, patch.path);
    defer if (cur) |file| std.heap.smp_allocator.free(file.bytes);
    const bits = try files.metadata(db, path, patch.path, cur);
    return .{
        .before = bits == patch.before_bits and try matches(db, cur, patch.before),
        .after = bits == patch.after_bits and try matches(db, cur, patch.after),
    };
}

pub const Log = struct {
    id: Str,
    owner: Str,
    target: Str,
    base_id: Str,
    checkout: afs.git.Identity,
    index_digest: Str,
    patch_object: Str,
    written: usize = 0,
    in_flight: bool = false,
    state: enum { writing, applied, rolling_back, rolled_back } = .writing,

    pub fn pending(log: Log) bool {
        return log.state == .writing or log.state == .rolling_back;
    }

    fn check(log: Log, db: db_t) !void {
        if (log.checkout.git_dir.len > 0) {
            const actual = if (eq(log.checkout.format, "unborn")) try afs.native.selectedIdentity(db.a, log.checkout.path) else try afs.git.identify(db.a, log.checkout.path);
            if (!log.checkout.sameCheckout(actual) or !eq(log.checkout.commit, actual.commit)) return error.TargetCheckoutChanged;
            if (try fs.exists(try fs.join(db.a, actual.git_dir, "index.lock"))) return error.WorkspaceBusy;
            if (!eq(log.index_digest, try files.indexDigest(db.a, actual))) return error.TargetIndexChanged;
        } else if (eq(log.checkout.format, "native")) {
            if (!log.checkout.sameCheckout(try afs.native.plainIdentity(db.a, log.checkout.path))) return error.TargetCheckoutChanged;
        } else if (try fs.inode(log.checkout.path) != log.checkout.inode) return error.TargetCheckoutChanged;
    }

    pub fn finish(log: *Log, db: db_t) !void {
        try log.check(db);
        const changes = try db.load([]const Patch, "patch", log.patch_object);
        if (log.written != changes.len) return error.IncompleteWrite;
        for (changes) |patch| {
            if (!(try observe(db, log.checkout.path, patch)).after) return error.ConcurrentWorkspaceChange;
        }
        log.state = .applied;
        try db.put("journal", log.id, log.*);
    }

    /// Kept separate from finish so tests and recovery can stop exactly
    /// between a file rename and the final publication transaction.
    pub fn write(log: *Log, db: db_t, limit: usize) !void {
        if (log.state != .writing) return error.InvalidJournalState;
        try log.check(db);
        const changes = try db.load([]const Patch, "patch", log.patch_object);
        const base = try db.get(afs.git.Base, "base", log.base_id) orelse return error.AgenticBaseUnavailable;
        while (log.written < @min(limit, changes.len)) {
            if (log.written != 0) try log.check(db);
            const patch = changes[log.written];
            log.in_flight = true;
            try db.put("journal", log.id, log.*);
            try files.replaceChecked(db, base, log.checkout.path, patch.path, patch.before, patch.after, .{ .before = patch.before_bits, .after = patch.after_bits });
            log.in_flight = false;
            log.written += 1;
            try db.put("journal", log.id, log.*);
        }
    }
};

pub fn checkAvailable(db: db_t, target: Str) !void {
    for (try db.keys("journal")) |id| {
        const log = (try db.get(Log, "journal", id)).?;
        if (eq(log.target, target) and log.pending()) return error.WorkspaceRecoveryRequired;
    }
}

/// Backup bytes are independent of borrowed Git objects and committed before
/// the first rename. Even the to-be-deleted values are pinned for recovery.
pub fn begin(db: db_t, id: Str, owner: Str, target: Str, base: afs.git.Base, state: files.State, patches: []Patch) !Log {
    return beginChecked(db, id, owner, target, base, state, patches, null);
}

pub fn beginChecked(db: db_t, id: Str, owner: Str, target: Str, base: afs.git.Base, state: files.State, patches: []Patch, expected: ?Str) !Log {
    try checkAvailable(db, target);
    if (try db.has("journal", id)) return error.OperationIdReused;
    try preflight(db, state.identity.path, patches);
    if (expected) |digest| if (!eq(digest, try fs.signature(db.a, patches))) return error.StaleCandidate;
    try db.begin();
    errdefer db.rollback();
    for (patches) |*patch| {
        if (patch.before) |*e| try backup(db, base, e);
        if (patch.after) |*e| try backup(db, base, e);
    }
    const log: Log = .{
        .id = id,
        .owner = owner,
        .target = target,
        .base_id = base.id,
        .checkout = state.identity,
        .index_digest = state.index_digest,
        .patch_object = try db.save("patch", patches),
    };
    try log.check(db);
    try db.put("journal", id, log);
    try db.commit();
    return log;
}

fn backup(db: db_t, base: afs.git.Base, entry: *Entry) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    // Verify both sides before the first write, including already-interned values.
    const bytes = try entry.read(db.withAllocator(arena.allocator()), base);
    if (entry.blob.len == 0) entry.blob = try db.intern("blob", bytes);
}

/// Never replay a partially completed operation. Roll back only where every
/// affected file still matches one of the exact two expected states.
pub fn rollback(db: db_t, id: Str, owner: Str) !void {
    var log = try db.get(Log, "journal", id) orelse return error.JournalNotFound;
    if (!eq(log.owner, owner)) return error.Forbidden;
    if (log.state == .rolled_back) return;
    if (!log.pending()) return error.InvalidJournalState;
    const writer = if (log.target.len == 0) try @import("writer.zig").acquire(db, log.checkout.path) else null;
    defer if (writer) |guard| guard.close();
    try log.check(db);
    const base = try db.get(afs.git.Base, "base", log.base_id) orelse return error.AgenticBaseUnavailable;
    const changes = try db.load([]const Patch, "patch", log.patch_object);
    const count = @min(changes.len, log.written + @as(usize, @intFromBool(log.in_flight)));
    for (changes[0..count]) |patch| {
        const observed = try observe(db, log.checkout.path, patch);
        if (!observed.before and !observed.after) return error.RecoveryConflict;
    }
    log.state = .rolling_back;
    try db.put("journal", id, log);
    var i = count;
    while (i > 0) {
        i -= 1;
        try log.check(db);
        const patch = changes[i];
        const observed = try observe(db, log.checkout.path, patch);
        if (observed.before) continue;
        if (!observed.after) return error.RecoveryConflict;
        try files.replaceChecked(db, base, log.checkout.path, patch.path, patch.after, patch.before, .{ .before = patch.after_bits, .after = patch.before_bits });
    }
    try log.check(db);
    for (changes[0..count]) |patch| {
        if (!(try observe(db, log.checkout.path, patch)).before) return error.RecoveryConflict;
    }
    log.state = .rolled_back;
    try db.put("journal", id, log);
    if (writer) |guard| guard.finished();
}
