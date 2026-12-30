//! Optional aggregate budget for dormant grants in one Kephal data root.
//! Acquire the budget lock first, then try at most one project at a time.
//! A busy or newly activated grant is deferred, never forcibly evicted.
const std = @import("std");
const afs = @import("mod.zig");
const fs = afs.fs;
const io = fs.io;
const Str = []const u8;
const A = std.mem.Allocator;
const Dir = std.Io.Dir;
const Item = struct {
    dir: Str,
    grant: afs.cache.Grant,
    fn older(_: void, x: Item, y: Item) bool {
        if (x.grant.last_use != y.grant.last_use) return x.grant.last_use < y.grant.last_use;
        return std.mem.lessThan(u8, x.grant.owner, y.grant.owner);
    }
};

pub const Request = struct { idle_cache_bytes: ?u64 = null, reset: bool = false };
pub const Report = struct {
    dry_run: bool,
    idle_budget: ?u64 = null,
    idle_bytes: u64 = 0,
    removed_bytes: u64 = 0,
    projects: usize = 0,
    skipped_projects: usize = 0,
    skipped_grants: usize = 0,
};

fn policyDir(a: A, data: Str) !Str {
    const root = try fs.canonical(a, data);
    const dir = try std.fs.path.join(a, &.{ root, "agenticfs", "cache-policy" });
    if (!fs.eq(dir, try fs.prospective(a, dir))) return error.InvalidProjectRoot;
    return dir;
}

fn project(a: A, path: Str) !afs.Project {
    if (!fs.eq(path, try fs.canonical(a, path))) return error.InvalidProjectRoot;
    const db = try afs.Db.tryExisting(a, path);
    errdefer db.close();
    const id = try db.get(Str, "meta", "project") orelse return error.InvalidProjectRoot;
    if (!fs.eq(&fs.hash(id), std.fs.path.basename(path))) return error.InvalidProjectRoot;
    // Inventory only uses the managed cache and never opens a source tree.
    return .{ .a = a, .id = id, .db = db, .source = "" };
}

fn list(a: A, path: Str, items: *std.ArrayList(Item)) !void {
    const p = try project(a, path);
    defer p.close();
    const start = items.items.len;
    errdefer items.shrinkRetainingCapacity(start);
    for (try p.db.keys("cache")) |id| {
        const grant = try p.db.get(afs.cache.Grant, "cache", id) orelse continue;
        if (!grant.idle or !fs.eq(id, grant.owner)) continue;
        const w = try p.get(id);
        if (w.state != .suspended or grant.epoch != w.lease_epoch or !try p.db.has("seal", id)) continue;
        try items.append(a, .{ .dir = path, .grant = grant });
    }
}

fn scan(a: A, data: Str, limit: ?u64, collect: bool) !Report {
    var result = Report{ .dry_run = !collect, .idle_budget = limit };
    const projects = try std.fs.path.join(a, &.{ try fs.canonical(a, data), "agenticfs", "projects" });
    var root = Dir.cwd().openDir(io(), projects, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return result;
        return err;
    };
    defer root.close(io());
    var items: std.ArrayList(Item) = .empty;
    var dirs = root.iterate();
    while (try dirs.next(io())) |entry| {
        if (entry.kind != .directory or entry.name.len != 64 or std.mem.indexOfNone(u8, entry.name, "0123456789abcdef") != null) continue;
        list(a, try fs.join(a, projects, entry.name), &items) catch |err| {
            if (err == error.OutOfMemory) return err;
            result.skipped_projects += 1;
            continue;
        };
        result.projects += 1;
    }
    for (items.items) |item| result.idle_bytes +|= item.grant.bytes;
    if (!collect or limit == null) return result;
    std.mem.sort(Item, items.items, {}, Item.older);
    for (items.items) |item| {
        if (result.idle_bytes <= limit.?) break;
        const p = project(a, item.dir) catch {
            result.skipped_grants += 1;
            continue;
        };
        defer p.close();
        result.removed_bytes +|= afs.cache.evict(p, item.grant) catch {
            result.skipped_grants += 1;
            continue;
        };
        result.idle_bytes -|= item.grant.bytes;
    }
    return result;
}

/// The caller holds no project lock. Installing or clearing a global policy
/// is an explicit host request. A read-only inventory creates no policy file.
pub fn maintain(a: A, data: Str, request: Request, collect: bool) !Report {
    if ((request.reset and request.idle_cache_bytes != null) or (!collect and (request.reset or request.idle_cache_bytes != null)))
        return error.InvalidMaintenanceRequest;
    const path = try policyDir(a, data);
    if (request.idle_cache_bytes == null and !try fs.exists(try fs.join(a, path, "agenticfs.sqlite")))
        return scan(a, data, null, collect);
    const policy = try afs.Db.open(a, path);
    defer policy.close();
    if (request.reset) try policy.remove("meta", "idle_budget");
    if (request.idle_cache_bytes) |n| try policy.put("meta", "idle_budget", n);
    return scan(a, data, try policy.get(u64, "meta", "idle_budget"), collect);
}

/// Called only after a successful exclusive suspension releases its project.
pub fn afterSuspend(a: A, data: Str) !?Report {
    const path = try policyDir(a, data);
    if (!try fs.exists(try fs.join(a, path, "agenticfs.sqlite"))) return null;
    const policy = try afs.Db.tryExisting(a, path);
    defer policy.close();
    const limit = try policy.get(u64, "meta", "idle_budget") orelse return null;
    return try scan(a, data, limit, true);
}
