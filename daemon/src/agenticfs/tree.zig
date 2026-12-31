//! Persistent directory nodes. A fork copies a root id. A write interns only
//! changed blobs and ancestors. Unchanged files reference exact Git blob ids.
const std = @import("std");
const fs = @import("path.zig");
const Db = @import("db.zig");
const git = @import("git.zig");
const Str = []const u8;
const A = std.mem.Allocator;
const eq = fs.eq;

pub const Mode = enum {
    file,
    executable,
    link,
    directory,

    pub fn gitMode(self: Mode) Str {
        return switch (self) {
            .file => "100644",
            .executable => "100755",
            .link => "120000",
            .directory => "040000",
        };
    }

    pub fn decode(mode: Str) !Mode {
        if (eq(mode, "100644")) return .file;
        if (eq(mode, "100755")) return .executable;
        if (eq(mode, "120000")) return .link;
        if (eq(mode, "160000")) return error.AgenticSubmoduleUnsupported;
        return error.UnsupportedAgenticFile;
    }
};

/// A directory names a local node. Native leaves tag the raw SHA-256 digest
/// explicitly, including in undo logs. Untagged IDs are legacy Git blob OIDs.
pub const Entry = struct {
    path: Str,
    mode: Mode = .file,
    id: Str,
    blob: Str = "",

    pub fn less(_: void, lhs: Entry, rhs: Entry) bool {
        return std.mem.lessThan(u8, lhs.path, rhs.path);
    }

    pub fn matches(lhs: ?Entry, rhs: ?Entry) bool {
        const x = lhs orelse return rhs == null;
        const y = rhs orelse return false;
        return x.mode == y.mode and eq(x.id, y.id);
    }

    pub fn renamed(self: Entry, path: Str) Entry {
        var result = self;
        result.path = path;
        return result;
    }

    pub fn read(self: Entry, db: Db, base: git.Base) !Str {
        if (self.mode == .directory) return error.IsDir;
        if (base.protection == .native and (!std.mem.startsWith(u8, self.id, prefix) or
            self.blob.len != 64 or !eq(self.id[prefix.len..], self.blob))) return error.CorruptAgenticObject;
        if (self.blob.len != 0) return db.object("blob", self.blob);
        return base.read(db, self.id);
    }

    const prefix = "sha256:";

    pub fn native(a: A, path: Str, mode: Mode, hash: Str) !Entry {
        const id = try std.mem.concat(a, u8, &.{ prefix, hash });
        return .{ .path = path, .mode = mode, .id = id, .blob = id[prefix.len..] };
    }

    pub fn contentMatches(self: Entry, a: A, bytes: Str) !bool {
        if (std.mem.startsWith(u8, self.id, prefix))
            return eq(self.blob, self.id[prefix.len..]) and eq(self.blob, &fs.hash(bytes));
        if (!git.oidValid(self.id)) return error.CorruptAgenticObject;
        return eq(self.id, try git.blobId(a, bytes, self.id.len == 64));
    }

    pub fn digest(self: Entry, db: Db, base: git.Base) !Str {
        if (self.blob.len != 0) return self.blob;
        if (self.mode == .directory) return self.id;
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        return fs.digest(db.a, try self.read(db.withAllocator(scratch.allocator()), base));
    }
};

pub fn store(db: Db, base: git.Base, path: Str, mode: Mode, bytes: Str) !Entry {
    try fs.validate(path);
    try authorize(db, path);
    if (mode == .directory) return error.IsDir;
    if (mode == .link) try fs.validateLink(path, bytes);
    if (base.protection == .native) return Entry.native(db.a, path, mode, try db.intern("blob", bytes));
    return .{ .path = path, .mode = mode, .id = try git.blobId(db.a, bytes, base.isSha256()), .blob = try db.intern("blob", bytes) };
}

const pack = @import("pack.zig");

pub const Listing = struct {
    entries: []Entry,
    sizes: []const u64,
    bytes: u64,
    objects: []pack.Object = &.{},
};

/// Include intermediate trees only when creating an independent Git base.
/// The object list and the paths checked for inheritance come from one tree.
pub fn forCopy(a: A, src: git.Identity, max_bytes: u64) !Listing {
    const listing = try git.raw(a, src.path, &.{ "ls-tree", "-rzlt", "--full-tree", src.tree });
    return parseListing(a, listing, max_bytes, true);
}

pub fn fromGit(a: A, listing: Str, max_bytes: u64) !Listing {
    return parseListing(a, listing, max_bytes, false);
}

fn parseListing(a: A, listing: Str, max_bytes: u64, collect: bool) !Listing {
    var sizes: std.ArrayList(u64) = .empty;
    var objects: std.ArrayList(pack.Object) = .empty;
    var it = std.mem.tokenizeScalar(u8, listing, 0);
    var result: std.ArrayList(Entry) = .empty;
    var bytes: u64 = 0;
    while (it.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.InvalidGitTree;
        const path = line[tab + 1 ..];
        try fs.validate(path);
        var fields = std.mem.tokenizeScalar(u8, line[0..tab], ' ');
        const bits = fields.next() orelse return error.InvalidGitTree;
        const kind = fields.next() orelse return error.InvalidGitTree;
        const oid = fields.next() orelse return error.InvalidGitTree;
        if (!git.oidValid(oid)) return error.InvalidGitTree;
        if (collect and eq(bits, "040000") and eq(kind, "tree")) {
            try objects.append(a, .{ .id = oid, .bytes = 0 });
            continue;
        }
        const mode = try Mode.decode(bits);
        if (!eq(kind, "blob")) return error.InvalidGitTree;
        const size = try std.fmt.parseUnsigned(u64, fields.next() orelse return error.InvalidGitTree, 10);
        if (size > Db.object_limit) return error.AgenticObjectTooLarge;
        bytes += size;
        if (bytes > max_bytes) return error.AgenticBaseBudgetExceeded;
        try result.append(a, .{ .path = path, .mode = mode, .id = oid });
        try sizes.append(a, size);
        if (collect) try objects.append(a, .{ .id = oid, .bytes = size });
    }
    return .{ .entries = result.items, .sizes = sizes.items, .bytes = bytes, .objects = objects.items };
}

pub fn find(entries: []const Entry, path: Str) ?Entry {
    var low: usize = 0;
    var high = entries.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        switch (std.mem.order(u8, entries[mid].path, path)) {
            .eq => return entries[mid],
            .gt => high = mid,
            .lt => low = mid + 1,
        }
    }
    return null;
}

pub fn under(path: Str, parent_path: Str) bool {
    return path.len > parent_path.len and path[parent_path.len] == '/' and std.mem.startsWith(u8, path, parent_path);
}

/// Conservative names are an extra guard, never an implicit permission to
/// inherit another untracked file. Only the host can grant *exact* paths.
pub fn restricted(path: Str) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        for ([_]Str{ ".ssh", ".aws", ".gnupg", ".netrc", ".npmrc", ".pypirc", ".env", ".envrc", "private-config.json", "credentials.json", "id_rsa", "id_ed25519", "id_ecdsa", "local.db", "local.db-shm", "local.db-wal" }) |name| {
            if (std.ascii.eqlIgnoreCase(part, name)) return true;
        }
        if (std.ascii.startsWithIgnoreCase(part, ".env.") or std.ascii.endsWithIgnoreCase(part, ".key") or
            std.ascii.endsWithIgnoreCase(part, ".p12") or std.ascii.endsWithIgnoreCase(part, ".pfx")) return true;
    }
    return false;
}

pub fn setApprovals(db: Db, paths: []const Str) !void {
    if (paths.len > 1024) return error.InvalidAgenticPolicy;
    for (paths) |path| {
        try fs.validate(path);
        if (!restricted(path)) return error.InvalidAgenticPolicy;
    }
    try db.put("meta", "approved_sources", paths);
}

pub fn authorize(db: Db, path: Str) !void {
    if (!restricted(path)) return;
    const approved = try db.get([]const Str, "meta", "approved_sources") orelse return error.SourceApprovalRequired;
    for (approved) |allowed| if (eq(path, allowed)) return;
    return error.SourceApprovalRequired;
}

/// A normal fork stays independent of the number of files. Remember only
/// restricted paths, so revoking an approval also protects old checkpoints.
pub fn checkInheritance(db: Db, root: Str) !void {
    const paths = try db.get([]const Str, "restricted", root) orelse return;
    for (paths) |path| try authorize(db, path);
}

pub fn save(db: Db, entries: []Entry) !Str {
    std.mem.sort(Entry, entries, {}, Entry.less);
    var sensitive: std.ArrayList(Str) = .empty;
    for (entries) |e| {
        try fs.validate(e.path);
        if (restricted(e.path)) {
            try authorize(db, e.path);
            try sensitive.append(db.a, e.path);
        }
    }
    const root = try saveLevel(db, entries, 0);
    if (sensitive.items.len > 0) try db.put("restricted", root, sensitive.items);
    return root;
}

fn saveLevel(db: Db, entries: []const Entry, offset: usize) !Str {
    var nodes: std.ArrayList(Entry) = .empty;
    var folded: std.StringHashMapUnmanaged(void) = .empty;
    var i: usize = 0;
    while (i < entries.len) {
        const e = entries[i];
        const suffix = e.path[offset..];
        const end = std.mem.indexOfScalar(u8, suffix, '/') orelse suffix.len;
        const name = suffix[0..end];
        const alias = try std.ascii.allocLowerString(db.a, name);
        if ((try folded.getOrPut(db.a, alias)).found_existing) return error.AgenticPathCollision;
        var next = i + 1;
        if (end != suffix.len) {
            const parent = e.path[0 .. offset + end];
            while (next < entries.len and under(entries[next].path, parent)) next += 1;
            const id = try saveLevel(db, entries[i..next], parent.len + 1);
            try nodes.append(db.a, .{ .path = name, .mode = .directory, .id = id });
        } else {
            try nodes.append(db.a, e.renamed(name));
        }
        i = next;
    }
    std.mem.sort(Entry, nodes.items, {}, Entry.less);
    return db.save("tree", nodes.items);
}

pub fn lookup(db: Db, root: Str, path: Str) !?Entry {
    var r = Reader{ .db = db };
    return r.get(root, path);
}

pub fn list(db: Db, root: Str) ![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    try listLevel(db, root, "", &entries);
    std.mem.sort(Entry, entries.items, {}, Entry.less);
    return entries.items;
}

fn listLevel(db: Db, id: Str, prefix: Str, entries: *std.ArrayList(Entry)) !void {
    const nodes = try db.load([]const Entry, "tree", id);
    for (nodes) |n| {
        const path = if (prefix.len == 0) n.path else try std.fmt.allocPrint(db.a, "{s}/{s}", .{ prefix, n.path });
        try fs.validate(path);
        if (n.mode == .directory) try listLevel(db, n.id, path, entries) else try entries.append(db.a, n.renamed(path));
    }
}

/// The digest is mandatory. Empty means the caller observed a missing path.
/// The revision provided by the caller separately protects against A→B→A.
pub const Change = struct {
    path: Str,
    expected_digest: Str,
    action: enum { write, delete, rename } = .write,
    content: Str = "",
    to: Str = "",
    mode: ?Mode = null,
};

/// Request-local directory cache. Validate every precondition against the
/// original root, then publish the entire edit in one bottom-up pass.
pub const Reader = struct {
    db: Db,
    dirs: std.StringHashMapUnmanaged([]const Entry) = .empty,

    fn children(r: *Reader, root: Str) ![]const Entry {
        if (root.len == 0) return &.{};
        if (r.dirs.get(root)) |nodes| return nodes;
        const nodes = try r.db.load([]const Entry, "tree", root);
        try r.dirs.put(r.db.a, root, nodes);
        return nodes;
    }

    pub fn get(r: *Reader, root: Str, path: Str) !?Entry {
        try fs.validate(path);
        var it = std.mem.splitScalar(u8, path, '/');
        var id = root;
        while (it.next()) |name| {
            const node = find(try r.children(id), name) orelse return null;
            if (it.peek() == null) return node.renamed(path);
            if (node.mode != .directory) return error.NotDir;
            id = node.id;
        }
        return null;
    }
};

const Update = struct {
    explicit: bool = false,
    after: ?Entry = null,
    changed_descendant: bool = false,
    children: std.StringHashMapUnmanaged(*Update) = .empty,

    fn stage(self: *Update, a: A, path: Str, before: bool, after: ?Entry) !void {
        var at = self;
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |name| {
            if (before) at.changed_descendant = true;
            const item = try at.children.getOrPut(a, name);
            if (!item.found_existing) {
                const child = try a.create(Update);
                child.* = .{};
                item.value_ptr.* = child;
            }
            at = item.value_ptr.*;
        }
        if (at.explicit) return error.OverlappingChanges;
        at.explicit = true;
        at.after = after;
    }

    fn rebuild(self: Update, r: *Reader, root: Str, top: bool) !Str {
        const db = r.db;
        var next: std.ArrayList(Entry) = .empty;
        const nodes = try r.children(root);
        for (nodes) |entry| if (!self.children.contains(entry.path)) try next.append(db.a, entry);
        var iter = self.children.iterator();
        while (iter.next()) |pair| {
            const name = pair.key_ptr.*;
            const op = pair.value_ptr.*;
            if (op.children.count() == 0) {
                if (op.after) |value| try next.append(db.a, value.renamed(name));
                continue;
            }
            // A removed directory can be re-created with new children. Its
            // former descendants must never resurface under the new name.
            if (op.explicit and (op.after != null or op.changed_descendant)) return error.OverlappingChanges;
            const old = if (op.explicit) null else find(nodes, name);
            if (old != null and old.?.mode != .directory) return error.NotDir;
            const id = try op.rebuild(r, if (old) |e| e.id else "", false);
            if (id.len != 0) try next.append(db.a, .{ .path = name, .id = id, .mode = .directory });
        }
        if (!top and next.items.len == 0) return "";
        var aliases: std.StringHashMapUnmanaged(void) = .empty;
        for (next.items) |e| {
            const folded = try std.ascii.allocLowerString(db.a, e.path);
            if ((try aliases.getOrPut(db.a, folded)).found_existing) return error.AgenticPathCollision;
        }
        std.mem.sort(Entry, next.items, {}, Entry.less);
        return db.save("tree", next.items);
    }
};

const Paths = std.StringHashMapUnmanaged(void);

pub const Replacement = struct { path: Str, value: ?Entry };

/// Graft immutable leaves without re-encoding their payloads or walking the
/// rest of the tree. Every touched directory still goes through alias checks.
pub fn overlay(db: Db, root: Str, changes: []const Replacement) !Str {
    if (changes.len == 0) return root;
    var r = Reader{ .db = db };
    var update = Update{};
    var sensitive: Paths = .empty;
    for (try db.get([]const Str, "restricted", root) orelse &.{}) |path| try sensitive.put(db.a, path, {});
    for (changes) |change| {
        try authorize(db, change.path);
        const old = try r.get(root, change.path);
        if (old != null and old.?.mode == .directory) return error.AgenticPathCollision;
        if (change.value) |e| {
            if (e.mode == .directory or !eq(e.path, change.path)) return error.InvalidAgenticPath;
            if (restricted(change.path)) try sensitive.put(db.a, change.path, {});
        } else _ = sensitive.remove(change.path);
        try update.stage(db.a, change.path, old != null, change.value);
    }
    const result = try update.rebuild(&r, root, true);
    if (sensitive.count() > 0) {
        var paths: std.ArrayList(Str) = .empty;
        var it = sensitive.keyIterator();
        while (it.next()) |path| {
            try authorize(db, path.*);
            try paths.append(db.a, path.*);
        }
        try db.put("restricted", result, paths.items);
    }
    return result;
}

fn checkMoved(db: Db, base: git.Base, paths: *Paths, entry: Entry, dest: Str) !void {
    try fs.validate(dest);
    if (entry.mode == .link) try fs.validateLink(dest, try entry.read(db, base));
    if (restricted(dest)) try paths.put(db.a, dest, {});
}

pub fn edit(db: Db, base: git.Base, root: Str, changes: []const Change) !Str {
    if (changes.len == 0 or changes.len > 4096) return error.InvalidChangeBatch;
    var r = Reader{ .db = db };
    var update: Update = .{};
    var sensitive: Paths = .empty;
    for (try db.get([]const Str, "restricted", root) orelse &.{}) |path| try sensitive.put(db.a, path, {});
    for (changes) |change| {
        const path = change.path;
        const old = try r.get(root, path);
        // Moving a leaf retains its bytes even if the new name is unrestricted.
        if (change.action == .rename and old != null and old.?.mode != .directory)
            try authorize(db, path);
        if (old) |entry| {
            if (!eq(change.expected_digest, try entry.digest(db, base))) return error.DigestMismatch;
        } else if (change.expected_digest.len != 0) return error.DigestMismatch;
        switch (change.action) {
            .write => {
                if (old != null and old.?.mode == .directory) return error.IsDir;
                const mode = change.mode orelse if (old) |file| file.mode else Mode.file;
                const file = try store(db, base, path, mode, change.content);
                if (restricted(path)) try sensitive.put(db.a, path, {});
                try update.stage(db.a, path, old != null, if (Entry.matches(old, file)) old else file);
            },
            .delete, .rename => {
                const entry = old orelse return error.FileNotFound;
                try update.stage(db.a, path, true, null);
                if (change.action != .rename) continue;
                if (under(change.to, path) or try r.get(root, change.to) != null) return error.AgenticPathCollision;
                if (entry.mode == .directory) {
                    // Only a directory move needs to inspect the descendants.
                    // A relative link may now have too few parent components.
                    for (try list(db, entry.id)) |leaf| {
                        try authorize(db, try std.fmt.allocPrint(db.a, "{s}/{s}", .{ path, leaf.path }));
                        const to = try std.fmt.allocPrint(db.a, "{s}/{s}", .{ change.to, leaf.path });
                        try checkMoved(db, base, &sensitive, leaf, to);
                    }
                } else try checkMoved(db, base, &sensitive, entry, change.to);
                try update.stage(db.a, change.to, false, entry);
            },
        }
    }
    const result = try update.rebuild(&r, root, true);
    if (sensitive.count() > 0) {
        var paths: std.ArrayList(Str) = .empty;
        var it = sensitive.keyIterator();
        while (it.next()) |path| {
            const file = (r.get(result, path.*) catch |err| switch (err) {
                error.NotDir => continue,
                else => return err,
            }) orelse continue;
            if (file.mode == .directory) continue;
            try authorize(db, path.*);
            try paths.append(db.a, path.*);
        }
        if (paths.items.len > 0) try db.put("restricted", result, paths.items);
    }
    return result;
}
