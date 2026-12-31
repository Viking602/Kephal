//! Host-owned native cache grants. The agent chooses the tool-specific way
//! to consume a grant. No source directory, arbitrary user path, dependency
//! store, home directory or unknown build output is ever an eviction target.
const std = @import("std");
const afs = @import("mod.zig");
const fs = afs.fs;
const io = fs.io;
const Str = []const u8;
const Dir = std.Io.Dir;

pub const Grant = struct {
    owner: Str,
    inode: u64,
    epoch: u64,
    last_use: i64,
    idle: bool = false,
    bytes: u64 = 0,
};

pub fn open(p: afs.Project, w: afs.Workspace) !Str {
    const path = try afs.checkout.cachePath(p, w);
    if (try p.db.get(Grant, "cache", w.id)) |grant| {
        if (!fs.eq(grant.owner, w.id) or grant.epoch > w.lease_epoch or
            (try fs.exists(path) and try fs.inode(path) != grant.inode)) return error.CacheIdentityChanged;
        if (!grant.idle and grant.epoch == w.lease_epoch and try fs.exists(path)) return path;
    } else if (try fs.exists(path)) return error.CacheIdentityChanged;
    _ = try Dir.cwd().createDirPathStatus(io(), path, fs.private_dir);
    try p.db.put("cache", w.id, Grant{ .owner = w.id, .inode = try fs.inode(path), .epoch = w.lease_epoch, .last_use = afs.nowMs() });
    return path;
}

pub fn usage(a: std.mem.Allocator, path: Str) !u64 {
    var dir = try Dir.cwd().openDir(io(), path, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io());
    var walk = try dir.walk(a);
    defer walk.deinit(io());
    var total: u64 = 0;
    while (try walk.next(io())) |entry| {
        if (entry.kind == .file) total +|= (try entry.dir.statFile(io(), entry.basename, .{ .follow_symlinks = false })).size;
    }
    return total;
}

/// Called only after sealing, with the same exclusive writer proof used to
/// release source files. A retained/busy workspace never becomes evictable.
pub fn release(p: afs.Project, w: afs.Workspace) !void {
    if (w.state != .suspended) return error.WorkspaceBusy;
    var grant = try p.db.get(Grant, "cache", w.id) orelse return;
    const path = try afs.checkout.cachePath(p, w);
    if (grant.epoch >= w.lease_epoch or try fs.inode(path) != grant.inode) return error.CacheIdentityChanged;
    grant.bytes = try usage(p.a, path);
    grant.idle = true;
    grant.last_use = afs.nowMs();
    grant.epoch = w.lease_epoch;
    try p.db.put("cache", w.id, grant);
}

pub const Usage = struct {
    resident_bytes: u64 = 0,
    idle_bytes: u64 = 0,
    removed_bytes: u64 = 0,
    idle_budget: u64 = 0,
    unmeasured_active: usize = 0,
};

pub fn budget(p: afs.Project, collect: bool) !Usage {
    return inventory(p, collect, false);
}

/// Status is metadata-only. An explicit usage request measures active grants
/// without changing last-use times or turning a measurement into an eviction.
pub fn inventory(p: afs.Project, collect: bool, scan_active: bool) !Usage {
    return sweep(p, collect, scan_active, 0);
}

fn sweep(p: afs.Project, collect: bool, scan_active: bool, requested: u64) !Usage {
    const config = try p.policy();
    var summary = Usage{ .idle_budget = config.idle_cache_bytes };
    var idle: std.ArrayList(Grant) = .empty;
    for (try p.db.keys("cache")) |id| {
        const g = (try p.db.get(Grant, "cache", id)).?;
        const w = try p.get(id);
        if (!fs.eq(g.owner, w.id)) return error.CacheIdentityChanged;
        if (!g.idle or g.epoch != w.lease_epoch or w.state != .suspended) {
            if (scan_active) {
                const path = try afs.checkout.cachePath(p, w);
                if (try fs.exists(path)) {
                    if (try fs.inode(path) != g.inode) return error.CacheIdentityChanged;
                    const size = usage(p.a, path) catch |err| switch (err) {
                        error.FileNotFound => {
                            summary.unmeasured_active += 1;
                            continue;
                        },
                        else => return err,
                    };
                    if (try fs.inode(path) != g.inode) return error.CacheIdentityChanged;
                    summary.resident_bytes +|= size;
                }
            } else summary.unmeasured_active += 1;
            continue;
        }
        summary.idle_bytes +|= g.bytes;
        try idle.append(p.a, g);
    }
    if (!collect) return summary;
    std.mem.sort(Grant, idle.items, {}, struct {
        fn older(_: void, x: Grant, y: Grant) bool {
            return x.last_use < y.last_use;
        }
    }.older);
    for (idle.items) |g| {
        const available = freeBytes(p.a, p.db.root) catch null;
        if (summary.idle_bytes <= config.idle_cache_bytes and (available == null or available.? >= config.reserve_bytes +| requested)) break;
        summary.removed_bytes +|= try evict(p, g);
        summary.idle_bytes -|= g.bytes;
    }
    return summary;
}

/// Re-read the durable grant under its project lock. An old global sweep
/// never acquires authority over an already reactivated directory.
pub fn evict(p: afs.Project, expected: Grant) !u64 {
    const g = try p.db.get(Grant, "cache", expected.owner) orelse return 0;
    if (!g.idle or !expected.idle or g.epoch != expected.epoch or g.inode != expected.inode or
        g.last_use != expected.last_use or g.bytes != expected.bytes or !fs.eq(g.owner, expected.owner))
        return error.StaleCacheGrant;
    const w = try p.get(g.owner);
    if (w.state != .suspended or w.lease_epoch != g.epoch or !try p.db.has("seal", w.id))
        return error.StaleCacheGrant;
    const path = try afs.checkout.cachePath(p, w);
    const present = try fs.exists(path);
    if (present) {
        if (try fs.inode(path) != g.inode or !fs.eq(try fs.canonical(p.a, path), path)) return error.CacheIdentityChanged;
        try Dir.cwd().deleteTree(io(), path);
    }
    try p.db.remove("cache", g.owner);
    return if (present) g.bytes else 0;
}

pub fn freeBytes(a: std.mem.Allocator, path: Str) !u64 {
    if (fs.windows) {
        const W = struct {
            extern "kernel32" fn GetDiskFreeSpaceExW([*:0]const u16, *u64, ?*u64, ?*u64) callconv(.winapi) i32;
        };
        const raw = try std.unicode.utf8ToUtf16LeAllocZ(a, path);
        var free: u64 = 0;
        if (W.GetDiskFreeSpaceExW(raw, &free, null, null) == 0) return error.NoSpaceInformation;
        return free;
    }
    const out = try @import("../workspace/workspace.zig").runCommand(a, path, &.{ "/bin/df", "-Pk", "." });
    defer out.deinit(a);
    if (out.exit_code != 0) return error.NoSpaceInformation;
    var lines = std.mem.tokenizeScalar(u8, out.stdout, '\n');
    _ = lines.next();
    var fields = std.mem.tokenizeAny(u8, lines.next() orelse return error.NoSpaceInformation, " \t");
    var previous: Str = "";
    while (fields.next()) |field| {
        if (std.mem.endsWith(u8, field, "%")) return (try std.fmt.parseUnsigned(u64, previous, 10)) *| 1024;
        previous = field;
    }
    return error.NoSpaceInformation;
}

pub fn requireSpace(p: afs.Project, requested: u64) !void {
    _ = try ensureSpace(p, requested);
}

/// Return the remaining budget for optional temporary storage after the
/// requested bytes and the configured reserve. Unknown space permits no extra.
pub fn ensureSpace(p: afs.Project, requested: u64) !u64 {
    const policy = try p.policy();
    const required = requested +| policy.reserve_bytes;
    const free = freeBytes(p.a, p.db.root) catch |err| {
        if (policy.reserve_bytes == 0) return 0;
        return err;
    };
    if (free >= required) return free - required;
    // Called before taking the transaction for a new allocation. Never use
    // the logical eviction size to infer that a CoW volume freed any blocks.
    _ = try sweep(p, true, false, requested);
    const after = try freeBytes(p.a, p.db.root);
    if (after < required) return error.NoSpaceLeft;
    return after - required;
}

/// Tool-specific values are opaque. Kephal may partition caches, but cannot
/// infer a tool's dependency graph or declare a cache hit for it.
pub const Profile = struct {
    tool: Str,
    version: Str,
    target: Str,
    mode: Str,
    inputs: Str,
    fresh: bool = false,
};

const Slot = struct {
    directory: Str,
    inode: u64,
    parent_inode: u64,
};

pub const Location = struct {
    path: Str,
    key: Str,
    workspace_id: Str,
    lease_epoch: u64,
    existing: bool,
};

pub fn select(p: afs.Project, binding: afs.Binding, trust: Str, spec: Profile, request: Str) !Location {
    try p.checkBinding(binding);
    const w = try p.get(binding.workspace_id);
    if (!w.onDisk()) return error.WorkspaceNeedsActivation;
    _ = try afs.checkout.checkedPath(p, w);
    for ([_]Str{ spec.tool, spec.version, spec.target, spec.mode, spec.inputs }) |item| {
        if (item.len == 0 or item.len > 512 or std.mem.indexOfAny(u8, item, "\x00\r\n") != null)
            return error.InvalidCacheProfile;
    }
    // Neither the label nor any caller-chosen path component is used on disk.
    const key = try fs.signature(p.a, .{ p.id, w.id, trust, spec.tool, spec.version, spec.target, spec.mode, spec.inputs });
    const sig = try fs.signature(p.a, .{ "cache", binding, key, spec.fresh });
    const container = try open(p, w);
    const parent_inode = try fs.inode(container);
    const receipt = try p.replay(Location, request, sig);
    if (try p.db.get(Slot, "cache_slot", key)) |slot| {
        if (slot.parent_inode == parent_inode and (receipt != null or !spec.fresh)) {
            try fs.validate(slot.directory);
            if (std.mem.indexOfScalar(u8, slot.directory, '/') != null) return error.CacheIdentityChanged;
            const path = try fs.join(p.a, container, slot.directory);
            if (try fs.exists(path)) {
                if (try fs.inode(path) != slot.inode) return error.CacheIdentityChanged;
                if (receipt) |previous| {
                    if (!fs.eq(path, previous.path)) return error.StaleCacheGrant;
                    return previous;
                }
                const result = Location{ .path = path, .key = key, .workspace_id = w.id, .lease_epoch = binding.lease_epoch, .existing = true };
                try p.record(request, sig, result);
                return result;
            }
        }
    }
    if (receipt != null) return error.StaleCacheGrant;
    try requireSpace(p, 0);
    const name = try fs.newId(p.a);
    const path = try fs.join(p.a, container, name);
    var dir = try Dir.cwd().openDir(io(), container, .{ .follow_symlinks = false });
    defer dir.close(io());
    try dir.createDir(io(), name, fs.private_dir);
    if (try fs.inode(container) != parent_inode) return error.CacheIdentityChanged;
    const result = Location{ .path = path, .key = key, .workspace_id = w.id, .lease_epoch = binding.lease_epoch, .existing = false };
    try p.db.begin();
    errdefer p.db.rollback();
    try p.db.put("cache_slot", key, Slot{ .directory = name, .parent_inode = parent_inode, .inode = try fs.inode(path) });
    try p.record(request, sig, result);
    try p.db.commit();
    return result;
}
