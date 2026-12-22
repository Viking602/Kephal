//! Low-overhead workspace filesystem auto-watcher for the Files and Changes panes.
//!
//! - Windows: native overlapped `ReadDirectoryChangesW` (`bWatchSubtree = TRUE`)
//!   multiplexed across up to 16 workspace roots in a single background thread.
//!   Zero CPU when idle (`WAIT_INFINITE`), instant cancel on shutdown (`CancelIoEx`
//!   + `GetOverlappedResult` before buffer free), and 200ms burst debouncing.
//! - POSIX fallback: lightweight periodic directory-entry fingerprint check on
//!   watched roots when the Files/Changes pane is visible.
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;

pub const max_targets: usize = 16;
const max_dirty_dirs: usize = 64;
const max_modified_files: usize = 48;
const debounce_ms: i64 = 200;
const max_coalesce_ms: i64 = 600;

pub const WakeFn = *const fn (?*anyopaque) void;

pub const WatchTarget = struct {
    /// Empty for the primary workspace root; folder alias (e.g. "backend") for bound multi-folders.
    prefix: []const u8 = "",
    /// Absolute disk path of the directory to watch.
    path: []const u8,
};

pub const Batch = struct {
    /// Too many paths changed at once (or OS buffer overflow): caller should refresh root + expanded dirs.
    tree_overflow: bool = false,
    /// At least one non-ignored file had content or tree changes (useful for Changes tab refresh).
    content_changed: bool = false,
    /// Relative parent directories whose child entries changed (`""` means workspace root).
    dirty_dirs: [][]u8 = &.{},
    /// Relative paths of files whose content/structure changed (for open-document auto-reload).
    modified_files: [][]u8 = &.{},

    pub fn deinit(self: Batch, a: Allocator) void {
        for (self.dirty_dirs) |d| a.free(d);
        if (self.dirty_dirs.len > 0) a.free(self.dirty_dirs);
        for (self.modified_files) |f| a.free(f);
        if (self.modified_files.len > 0) a.free(self.modified_files);
    }

    pub fn isEmpty(self: Batch) bool {
        return !self.tree_overflow and !self.content_changed and self.dirty_dirs.len == 0 and self.modified_files.len == 0;
    }

    pub fn containsModifiedFile(self: Batch, rel_path: []const u8) bool {
        if (rel_path.len == 0) return false;
        for (self.modified_files) |cand| {
            if (sameRelPath(cand, rel_path)) return true;
        }
        return false;
    }
};

fn sameRelPath(a: []const u8, b: []const u8) bool {
    const ta = std.mem.trim(u8, a, "/\\");
    const tb = std.mem.trim(u8, b, "/\\");
    if (ta.len != tb.len) return false;
    for (ta, tb) |ca, cb| {
        const na = if (ca == '\\') '/' else ca;
        const nb = if (cb == '\\') '/' else cb;
        if (builtin.os.tag == .windows) {
            if (std.ascii.toLower(na) != std.ascii.toLower(nb)) return false;
        } else {
            if (na != nb) return false;
        }
    }
    return true;
}

pub fn normalizeRelPathAlloc(a: Allocator, prefix: []const u8, raw_rel: []const u8) ![]u8 {
    const p = std.mem.trim(u8, prefix, "/\\");
    const r = std.mem.trim(u8, raw_rel, "/\\");
    const total = if (p.len > 0 and r.len > 0) p.len + 1 + r.len else if (p.len > 0) p.len else r.len;
    const out = try a.alloc(u8, total);
    var pos: usize = 0;
    if (p.len > 0) {
        for (p) |ch| {
            out[pos] = if (ch == '\\') '/' else ch;
            pos += 1;
        }
        if (r.len > 0) {
            out[pos] = '/';
            pos += 1;
        }
    }
    for (r) |ch| {
        out[pos] = if (ch == '\\') '/' else ch;
        pos += 1;
    }
    return out;
}

pub fn parentDir(rel: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, rel, "/\\");
    if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |idx| return trimmed[0..idx];
    return "";
}

fn segEql(seg: []const u8, target: []const u8) bool {
    return if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(seg, target) else std.mem.eql(u8, seg, target);
}

/// `.git` is excluded from the file tree (`listFilesJsonAlloc`), so events in `.git` are always ignored.
pub fn isGitPath(rel: []const u8) bool {
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, rel, "/\\"), '/');
    while (it.next()) |seg| {
        if (seg.len > 0 and segEql(seg, ".git")) return true;
    }
    return false;
}

/// True for files/folders nested *inside* heavy build/dependency caches (e.g. `.zig-cache/o/...`,
/// `node_modules/pkg/...`), while returning false for the top-level directory entry itself
/// (so creating/deleting `.zig-cache` at root still refreshes the root listing).
pub fn isInsideBuildCache(rel: []const u8) bool {
    const trimmed = std.mem.trim(u8, rel, "/\\");
    const last_slash = std.mem.lastIndexOfScalar(u8, trimmed, '/') orelse return false;
    // Inspect every ancestor directory segment (never the leaf name itself).
    var anc_it = std.mem.splitScalar(u8, trimmed[0..last_slash], '/');
    while (anc_it.next()) |seg| {
        if (seg.len == 0) continue;
        if (isBuildCacheName(seg)) return true;
    }
    return false;
}

fn isBuildCacheName(name: []const u8) bool {
    inline for (.{
        ".zig-cache",  "node_modules", "__pycache__", ".venv", ".pytest_cache",
        ".mypy_cache", ".ruff_cache",  ".gradle",     ".next", ".nuxt",
        ".turbo",
    }) |ignored| if (segEql(name, ignored)) return true;
    return false;
}

const OwnedTarget = struct {
    prefix: []u8,
    path: []u8,

    fn deinit(self: OwnedTarget, a: Allocator) void {
        a.free(self.prefix);
        a.free(self.path);
    }
};

const PendingAcc = struct {
    tree_overflow: bool = false,
    content_changed: bool = false,
    dirty_dirs: std.ArrayList([]u8) = .empty,
    modified_files: std.ArrayList([]u8) = .empty,

    fn clear(self: *PendingAcc, a: Allocator) void {
        self.tree_overflow = false;
        self.content_changed = false;
        for (self.dirty_dirs.items) |d| a.free(d);
        self.dirty_dirs.clearRetainingCapacity();
        for (self.modified_files.items) |f| a.free(f);
        self.modified_files.clearRetainingCapacity();
    }

    fn deinit(self: *PendingAcc, a: Allocator) void {
        self.clear(a);
        self.dirty_dirs.deinit(a);
        self.modified_files.deinit(a);
    }

    fn hasAny(self: *const PendingAcc) bool {
        return self.tree_overflow or self.content_changed or self.dirty_dirs.items.len > 0 or self.modified_files.items.len > 0;
    }

    fn addDir(self: *PendingAcc, a: Allocator, dir: []const u8) void {
        if (self.tree_overflow) return;
        for (self.dirty_dirs.items) |existing| {
            if (sameRelPath(existing, dir)) return;
        }
        if (self.dirty_dirs.items.len >= max_dirty_dirs) {
            self.tree_overflow = true;
            return;
        }
        const copy = a.dupe(u8, dir) catch {
            self.tree_overflow = true;
            return;
        };
        self.dirty_dirs.append(a, copy) catch {
            a.free(copy);
            self.tree_overflow = true;
        };
    }

    fn addFile(self: *PendingAcc, a: Allocator, path: []const u8) void {
        if (path.len == 0) return;
        for (self.modified_files.items) |existing| {
            if (sameRelPath(existing, path)) return;
        }
        if (self.modified_files.items.len >= max_modified_files) return;
        const copy = a.dupe(u8, path) catch return;
        self.modified_files.append(a, copy) catch a.free(copy);
    }

    fn recordEvent(self: *PendingAcc, a: Allocator, rel: []const u8, is_tree_change: bool) void {
        if (rel.len == 0 or isGitPath(rel) or isInsideBuildCache(rel)) return;
        self.content_changed = true;
        if (is_tree_change) {
            self.addDir(a, parentDir(rel));
        }
        self.addFile(a, rel);
    }

    fn mergeFrom(self: *PendingAcc, a: Allocator, src: *PendingAcc) void {
        if (src.tree_overflow) self.tree_overflow = true;
        if (src.content_changed) self.content_changed = true;
        for (src.dirty_dirs.items) |d| self.addDir(a, d);
        for (src.modified_files.items) |f| self.addFile(a, f);
        src.clear(a);
    }
};

const Shared = struct {
    allocator: Allocator,
    io: std.Io,
    targets: []OwnedTarget,
    wake_fn: ?WakeFn,
    wake_ctx: ?*anyopaque,
    ready: std.atomic.Value(bool) = .init(false),
    stopping: std.atomic.Value(bool) = .init(false),
    has_pending: std.atomic.Value(bool) = .init(false),
    mu: std.Io.Mutex = .init,
    pending: PendingAcc = .{},
    stop_event: if (builtin.os.tag == .windows) ?Win.Handle else void = if (builtin.os.tag == .windows) null else {},
    stop_cv: if (builtin.os.tag != .windows) std.Io.Condition else void = if (builtin.os.tag != .windows) .init else {},

    fn deinit(self: *Shared) void {
        const a = self.allocator;
        if (builtin.os.tag == .windows) {
            if (self.stop_event) |ev| _ = Win.CloseHandle(ev);
        }
        self.pending.deinit(a);
        for (self.targets) |t| t.deinit(a);
        a.free(self.targets);
        a.destroy(self);
    }

    fn publish(self: *Shared, local: *PendingAcc) void {
        if (!local.hasAny()) return;
        self.mu.lockUncancelable(self.io);
        self.pending.mergeFrom(self.allocator, local);
        self.has_pending.store(self.pending.hasAny(), .release);
        self.mu.unlock(self.io);
        if (self.wake_fn) |cb| cb(self.wake_ctx);
    }
};

pub const Watcher = struct {
    allocator: Allocator,
    io: std.Io,
    wake_fn: ?WakeFn = null,
    wake_ctx: ?*anyopaque = null,
    signature: u64 = 0,
    active: bool = false,
    state: ?*Shared = null,
    thread: ?std.Thread = null,

    pub fn init(a: Allocator, io: std.Io) Watcher {
        return .{ .allocator = a, .io = io };
    }

    pub fn deinit(self: *Watcher) void {
        self.stop();
    }

    pub fn setWake(self: *Watcher, wake_fn: ?WakeFn, wake_ctx: ?*anyopaque) void {
        self.wake_fn = wake_fn;
        self.wake_ctx = wake_ctx;
    }

    pub fn stop(self: *Watcher) void {
        const st = self.state orelse {
            self.active = false;
            self.signature = 0;
            return;
        };
        st.stopping.store(true, .release);
        if (builtin.os.tag == .windows) {
            if (st.stop_event) |ev| _ = Win.SetEvent(ev);
        } else {
            st.mu.lockUncancelable(self.io);
            st.stop_cv.broadcast(self.io);
            st.mu.unlock(self.io);
        }
        if (self.thread) |th| {
            th.join();
            self.thread = null;
        }
        st.deinit();
        self.state = null;
        self.active = false;
        self.signature = 0;
    }

    pub fn sync(self: *Watcher, targets: []const WatchTarget) !void {
        const count = @min(targets.len, max_targets);
        if (count == 0) {
            self.stop();
            return;
        }
        var h = std.hash.Wyhash.init(0x66737761);
        for (targets[0..count]) |t| {
            h.update(t.prefix);
            h.update(&.{0});
            h.update(t.path);
            h.update(&.{1});
        }
        const sig = h.final();
        if (self.active and self.signature == sig) return;

        self.stop();

        const owned = try self.allocator.alloc(OwnedTarget, count);
        var built: usize = 0;
        errdefer {
            for (owned[0..built]) |t| t.deinit(self.allocator);
            self.allocator.free(owned);
        }
        for (targets[0..count], 0..) |t, i| {
            const pdup = try self.allocator.dupe(u8, t.prefix);
            errdefer self.allocator.free(pdup);
            const pathdup = try self.allocator.dupe(u8, t.path);
            owned[i] = .{ .prefix = pdup, .path = pathdup };
            built += 1;
        }

        const st = try self.allocator.create(Shared);
        errdefer self.allocator.destroy(st);
        st.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .targets = owned,
            .wake_fn = self.wake_fn,
            .wake_ctx = self.wake_ctx,
        };
        if (builtin.os.tag == .windows) {
            st.stop_event = Win.CreateEventW(null, 1, 0, null) orelse return error.EventCreationFailed;
        }
        errdefer if (builtin.os.tag == .windows) {
            _ = Win.CloseHandle(st.stop_event.?);
        };
        self.thread = try std.Thread.spawn(@import("app").worker_thread, runThread, .{st});
        self.state = st;
        self.active = true;
        self.signature = sig;
    }

    pub fn takeBatch(self: *Watcher, a: Allocator) !?Batch {
        const st = self.state orelse return null;
        if (!st.has_pending.load(.acquire)) return null;
        st.mu.lockUncancelable(self.io);
        defer st.mu.unlock(self.io);
        if (!st.pending.hasAny()) {
            st.has_pending.store(false, .release);
            return null;
        }
        var out = Batch{
            .tree_overflow = st.pending.tree_overflow,
            .content_changed = st.pending.content_changed,
        };
        errdefer out.deinit(a);
        if (st.pending.dirty_dirs.items.len > 0) {
            out.dirty_dirs = try a.alloc([]u8, st.pending.dirty_dirs.items.len);
            var n_dirs: usize = 0;
            errdefer {
                for (out.dirty_dirs[0..n_dirs]) |d| a.free(d);
                a.free(out.dirty_dirs);
                out.dirty_dirs = &.{};
            }
            for (st.pending.dirty_dirs.items, 0..) |d, i| {
                out.dirty_dirs[i] = try a.dupe(u8, d);
                n_dirs += 1;
            }
        }
        if (st.pending.modified_files.items.len > 0) {
            out.modified_files = try a.alloc([]u8, st.pending.modified_files.items.len);
            var n_files: usize = 0;
            errdefer {
                for (out.modified_files[0..n_files]) |f| a.free(f);
                a.free(out.modified_files);
                out.modified_files = &.{};
            }
            for (st.pending.modified_files.items, 0..) |f, i| {
                out.modified_files[i] = try a.dupe(u8, f);
                n_files += 1;
            }
        }
        st.pending.clear(st.allocator);
        st.has_pending.store(false, .release);
        return out;
    }
};

fn runThread(st: *Shared) void {
    if (builtin.os.tag == .windows) {
        runWindows(st);
    } else {
        runPosixFallback(st);
    }
}

// ── Windows native ReadDirectoryChangesW implementation ─────────────────────

const Win = if (builtin.os.tag == .windows) struct {
    const Handle = *anyopaque;
    const invalid_handle: Handle = @ptrFromInt(std.math.maxInt(usize));

    const FILE_LIST_DIRECTORY: u32 = 0x0001;
    const FILE_SHARE_READ: u32 = 0x00000001;
    const FILE_SHARE_WRITE: u32 = 0x00000002;
    const FILE_SHARE_DELETE: u32 = 0x00000004;
    const OPEN_EXISTING: u32 = 3;
    const FILE_FLAG_BACKUP_SEMANTICS: u32 = 0x02000000;
    const FILE_FLAG_OVERLAPPED: u32 = 0x40000000;

    const FILE_NOTIFY_CHANGE_FILE_NAME: u32 = 0x00000001;
    const FILE_NOTIFY_CHANGE_DIR_NAME: u32 = 0x00000002;
    const FILE_NOTIFY_CHANGE_LAST_WRITE: u32 = 0x00000010;
    const watch_filter: u32 = FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_DIR_NAME | FILE_NOTIFY_CHANGE_LAST_WRITE;

    const FILE_ACTION_ADDED: u32 = 1;
    const FILE_ACTION_REMOVED: u32 = 2;
    const FILE_ACTION_MODIFIED: u32 = 3;
    const FILE_ACTION_RENAMED_OLD_NAME: u32 = 4;
    const FILE_ACTION_RENAMED_NEW_NAME: u32 = 5;

    const ERROR_IO_PENDING: u32 = 997;
    const ERROR_NOTIFY_ENUM_DIR: u32 = 1022;
    const WAIT_OBJECT_0: u32 = 0x00000000;
    const WAIT_TIMEOUT: u32 = 0x00000102;
    const INFINITE: u32 = 0xFFFFFFFF;

    const Overlapped = extern struct {
        internal: usize = 0,
        internal_high: usize = 0,
        offset: u32 = 0,
        offset_high: u32 = 0,
        event: ?Handle = null,
    };

    const FileNotifyInfo = extern struct {
        next_entry_offset: u32,
        action: u32,
        file_name_length: u32,
    };

    extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?Handle) callconv(.winapi) Handle;
    extern "kernel32" fn CreateEventW(?*anyopaque, i32, i32, ?[*:0]const u16) callconv(.winapi) ?Handle;
    extern "kernel32" fn SetEvent(Handle) callconv(.winapi) i32;
    extern "kernel32" fn ResetEvent(Handle) callconv(.winapi) i32;
    extern "kernel32" fn WaitForMultipleObjects(u32, [*]const Handle, i32, u32) callconv(.winapi) u32;
    extern "kernel32" fn ReadDirectoryChangesW(Handle, [*]u8, u32, i32, u32, ?*u32, *Overlapped, ?*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn GetOverlappedResult(Handle, *Overlapped, *u32, i32) callconv(.winapi) i32;
    extern "kernel32" fn CancelIoEx(Handle, *Overlapped) callconv(.winapi) i32;
    extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) i32;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
} else struct {};

fn runWindows(st: *Shared) void {
    if (builtin.os.tag != .windows) return;
    const a = st.allocator;
    const buf_size: usize = 32 * 1024;

    const Slot = struct {
        prefix: []const u8 = "",
        dir: ?Win.Handle = null,
        event: ?Win.Handle = null,
        ov: Win.Overlapped = .{},
        buf: []align(4) u8 = &.{},
        armed: bool = false,

        fn arm(self: *@This()) bool {
            const h = self.dir orelse return false;
            const ev = self.event orelse return false;
            _ = Win.ResetEvent(ev);
            self.ov = .{ .event = ev };
            var unused_bytes: u32 = 0;
            const ok = Win.ReadDirectoryChangesW(
                h,
                self.buf.ptr,
                @intCast(self.buf.len),
                1, // bWatchSubtree = TRUE
                Win.watch_filter,
                &unused_bytes,
                &self.ov,
                null,
            );
            if (ok != 0) {
                self.armed = true;
                return true;
            }
            const err = Win.GetLastError();
            if (err == Win.ERROR_IO_PENDING) {
                self.armed = true;
                return true;
            }
            self.armed = false;
            return false;
        }

        fn teardown(self: *@This(), alloc: Allocator) void {
            if (self.armed) {
                if (self.dir) |h| {
                    _ = Win.CancelIoEx(h, &self.ov);
                    var bytes: u32 = 0;
                    _ = Win.GetOverlappedResult(h, &self.ov, &bytes, 1);
                }
                self.armed = false;
            }
            if (self.dir) |h| {
                _ = Win.CloseHandle(h);
                self.dir = null;
            }
            if (self.event) |ev| {
                _ = Win.CloseHandle(ev);
                self.event = null;
            }
            if (self.buf.len > 0) {
                alloc.free(self.buf);
                self.buf = &.{};
            }
        }
    };

    var slots: [max_targets]Slot = @splat(.{});
    var active_count: usize = 0;
    defer {
        for (slots[0..active_count]) |*sl| sl.teardown(a);
    }

    for (st.targets) |t| {
        if (active_count >= max_targets) break;
        if (t.path.len == 0) continue;
        const wpath = std.unicode.utf8ToUtf16LeAllocZ(a, t.path) catch continue;
        defer a.free(wpath);
        const h = Win.CreateFileW(
            wpath.ptr,
            Win.FILE_LIST_DIRECTORY,
            Win.FILE_SHARE_READ | Win.FILE_SHARE_WRITE | Win.FILE_SHARE_DELETE,
            null,
            Win.OPEN_EXISTING,
            Win.FILE_FLAG_BACKUP_SEMANTICS | Win.FILE_FLAG_OVERLAPPED,
            null,
        );
        if (h == Win.invalid_handle) continue;
        const ev = Win.CreateEventW(null, 1, 0, null) orelse {
            _ = Win.CloseHandle(h);
            continue;
        };
        const buf = a.alignedAlloc(u8, .@"4", buf_size) catch {
            _ = Win.CloseHandle(ev);
            _ = Win.CloseHandle(h);
            continue;
        };
        slots[active_count] = .{
            .prefix = t.prefix,
            .dir = h,
            .event = ev,
            .buf = buf,
        };
        if (slots[active_count].arm()) {
            active_count += 1;
        } else {
            slots[active_count].teardown(a);
        }
    }

    if (active_count == 0) {
        st.ready.store(true, .release);
        return;
    }

    const stop_ev = st.stop_event orelse {
        st.ready.store(true, .release);
        return;
    };
    st.ready.store(true, .release);
    var local: PendingAcc = .{};
    defer local.deinit(a);
    var first_dirty_ms: u64 = 0;
    var flush_at_ms: u64 = 0;

    while (!st.stopping.load(.acquire)) {
        var handles: [max_targets + 1]Win.Handle = undefined;
        var slot_map: [max_targets]usize = undefined;
        handles[0] = stop_ev;
        var h_count: u32 = 1;
        for (0..active_count) |idx| {
            if (slots[idx].armed) {
                if (slots[idx].event) |ev| {
                    handles[h_count] = ev;
                    slot_map[h_count - 1] = idx;
                    h_count += 1;
                }
            }
        }
        if (h_count <= 1) break;

        const timeout_ms: u32 = if (local.hasAny()) blk: {
            const now = Win.GetTickCount64();
            const cap_at = first_dirty_ms + @as(u64, @intCast(max_coalesce_ms));
            const target_at = @min(flush_at_ms, cap_at);
            if (now >= target_at) break :blk 0;
            const rem = target_at - now;
            break :blk @intCast(@min(rem, @as(u64, 1000)));
        } else Win.INFINITE;

        const wait_res = Win.WaitForMultipleObjects(h_count, &handles, 0, timeout_ms);
        if (wait_res == Win.WAIT_OBJECT_0 or st.stopping.load(.acquire)) break;

        if (wait_res == Win.WAIT_TIMEOUT) {
            st.publish(&local);
            first_dirty_ms = 0;
            flush_at_ms = 0;
            continue;
        }

        if (wait_res > Win.WAIT_OBJECT_0 and wait_res < Win.WAIT_OBJECT_0 + h_count) {
            const si = slot_map[wait_res - Win.WAIT_OBJECT_0 - 1];
            var sl = &slots[si];
            sl.armed = false;
            var bytes: u32 = 0;
            const ok = Win.GetOverlappedResult(sl.dir.?, &sl.ov, &bytes, 0);
            const now = Win.GetTickCount64();
            if (ok != 0) {
                if (bytes == 0) {
                    // Win32 documents 0 transferred bytes as notification buffer overflow.
                    local.tree_overflow = true;
                    local.content_changed = true;
                } else {
                    parseWinNotifyBuffer(a, sl.prefix, sl.buf[0..bytes], &local);
                }
            } else {
                const err = Win.GetLastError();
                if (err == Win.ERROR_NOTIFY_ENUM_DIR) {
                    local.tree_overflow = true;
                    local.content_changed = true;
                } else {
                    // Directory vanished or access revoked: drop this slot cleanly.
                    sl.teardown(a);
                    continue;
                }
            }
            if (local.hasAny()) {
                if (first_dirty_ms == 0) first_dirty_ms = now;
                flush_at_ms = now + @as(u64, @intCast(debounce_ms));
            }
            if (!sl.arm()) {
                sl.teardown(a);
            }
            if (local.hasAny() and now >= first_dirty_ms + @as(u64, @intCast(max_coalesce_ms))) {
                st.publish(&local);
                first_dirty_ms = 0;
                flush_at_ms = 0;
            }
        } else {
            break;
        }
    }
}

fn parseWinNotifyBuffer(a: Allocator, prefix: []const u8, bytes: []const u8, acc: *PendingAcc) void {
    if (builtin.os.tag != .windows) return;
    var offset: usize = 0;
    while (offset + @sizeOf(Win.FileNotifyInfo) <= bytes.len) {
        const hdr_ptr: *const Win.FileNotifyInfo = @ptrCast(@alignCast(bytes.ptr + offset));
        const name_bytes = hdr_ptr.file_name_length;
        const name_start = offset + @sizeOf(Win.FileNotifyInfo);
        const name_end = name_start + name_bytes;
        if (name_end <= bytes.len and name_bytes >= 2 and (name_bytes & 1) == 0) {
            const u16_len = name_bytes / 2;
            const wslice: []const u16 = @as([*]const u16, @ptrCast(@alignCast(bytes.ptr + name_start)))[0..u16_len];
            if (std.unicode.utf16LeToUtf8Alloc(a, wslice)) |raw_utf8| {
                defer a.free(raw_utf8);
                if (normalizeRelPathAlloc(a, prefix, raw_utf8)) |rel| {
                    defer a.free(rel);
                    const is_tree = hdr_ptr.action == Win.FILE_ACTION_ADDED or
                        hdr_ptr.action == Win.FILE_ACTION_REMOVED or
                        hdr_ptr.action == Win.FILE_ACTION_RENAMED_OLD_NAME or
                        hdr_ptr.action == Win.FILE_ACTION_RENAMED_NEW_NAME;
                    acc.recordEvent(a, rel, is_tree);
                } else |_| {}
            } else |_| {}
        }
        if (hdr_ptr.next_entry_offset == 0) break;
        const next = offset + hdr_ptr.next_entry_offset;
        if (next <= offset or next >= bytes.len) break;
        offset = next;
    }
}

// ── POSIX fallback (bounded workspace fingerprint while visible) ──

fn fingerprintRoots(st: *Shared) u64 {
    const io = st.io;
    var h = std.hash.Wyhash.init(0x706f7378);
    for (st.targets) |t| {
        h.update(t.prefix);
        h.update(&.{0});
        var dir = std.Io.Dir.cwd().openDir(io, t.path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.walkSelectively(st.allocator) catch continue;
        defer {
            while (it.stack.items.len > 0) it.leave(io);
            it.deinit();
        }
        var count: usize = 0;
        while (it.next(io) catch null) |ent| {
            if (st.stopping.load(.acquire)) return 0;
            if (std.mem.eql(u8, ent.basename, ".git")) continue;
            h.update(ent.path);
            h.update(&.{@backingInt(ent.kind)});
            if (ent.kind == .directory and isBuildCacheName(ent.basename)) continue;
            if (count < 4096 and (ent.kind == .file or ent.kind == .directory)) {
                const info = ent.dir.statFile(io, ent.basename, .{ .follow_symlinks = false }) catch continue;
                const mtime: i128 = info.mtime.nanoseconds;
                h.update(std.mem.asBytes(&mtime));
                h.update(std.mem.asBytes(&info.size));
            }
            count += 1;
            // shortcut: bound nested scans, use native events for larger workspaces.
            if (count >= 4096) {
                while (it.stack.items.len > 1) it.leave(io);
            } else if (ent.kind == .directory) it.enter(io, ent) catch {};
        }
        h.update(std.mem.asBytes(&count));
    }
    return h.final();
}

fn runPosixFallback(st: *Shared) void {
    if (builtin.os.tag == .windows) return;
    var last_fp = fingerprintRoots(st);
    st.ready.store(true, .release);
    var local: PendingAcc = .{};
    defer local.deinit(st.allocator);
    while (!st.stopping.load(.acquire)) {
        st.mu.lockUncancelable(st.io);
        if (!st.stopping.load(.acquire)) {
            st.stop_cv.waitTimeout(st.io, &st.mu, .{
                .duration = .{ .raw = .fromMilliseconds(1500), .clock = .awake },
            }) catch {};
        }
        st.mu.unlock(st.io);
        if (st.stopping.load(.acquire)) break;
        const fp = fingerprintRoots(st);
        if (fp != last_fp) {
            last_fp = fp;
            local.tree_overflow = true;
            local.content_changed = true;
            st.publish(&local);
        }
    }
}

// ── Unit tests ──────────────────────────────────────────────────────────────

test "path helpers classify git, build caches, prefixes, and parent directories" {
    const t = std.testing;
    const p1 = try normalizeRelPathAlloc(t.allocator, "", "gui\\src\\main.zig");
    defer t.allocator.free(p1);
    try t.expectEqualStrings("gui/src/main.zig", p1);
    try t.expectEqualStrings("gui/src", parentDir(p1));
    try t.expectEqualStrings("", parentDir("README.md"));

    const p2 = try normalizeRelPathAlloc(t.allocator, "backend", "api\\routes.zig");
    defer t.allocator.free(p2);
    try t.expectEqualStrings("backend/api/routes.zig", p2);
    try t.expectEqualStrings("backend/api", parentDir(p2));

    try t.expect(isGitPath(".git"));
    try t.expect(isGitPath(".git/index"));
    try t.expect(isGitPath("sub/.git/HEAD"));
    try t.expect(!isGitPath(".gitignore"));

    try t.expect(!isInsideBuildCache(".zig-cache"));
    try t.expect(isInsideBuildCache(".zig-cache/o/abc/test.obj"));
    try t.expect(!isInsideBuildCache("node_modules"));
    try t.expect(isInsideBuildCache("web/node_modules/react/index.js"));
    try t.expect(!isInsideBuildCache("gui/src/views/workspace/files_diff.zig"));
}

test "Watcher detects real file creation, modification, deletion, and ignores build caches" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "sub");
    try tmp.dir.createDirPath(t.io, ".zig-cache/tmp");
    const root_path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root_path);

    const WakeState = struct {
        count: std.atomic.Value(usize) = .init(0),
        fn onWake(ptr: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            _ = self.count.fetchAdd(1, .release);
        }
    };
    var ws = WakeState{};

    var watcher = Watcher.init(t.allocator, t.io);
    defer watcher.deinit();
    watcher.setWake(WakeState.onWake, &ws);
    try watcher.sync(&.{.{ .path = root_path }});
    // Wait until the watcher thread has armed its OS watch handle.
    var arm_wait: usize = 0;
    while (arm_wait < 100 and !watcher.state.?.ready.load(.acquire)) : (arm_wait += 1) {
        t.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try t.expect(watcher.state.?.ready.load(.acquire));

    // Build cache writes inside `.zig-cache/tmp` must not wake the UI.
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".zig-cache/tmp/temp.o", .data = "ignored" });

    // Creating a file inside `sub` must report `sub` as a dirty directory and `sub/hello.txt` as modified.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "sub/hello.txt", .data = "v1" });

    var got_sub = false;
    var got_file = false;
    var tries: usize = 0;
    while (tries < 60 and (!got_sub or !got_file)) : (tries += 1) {
        if (try watcher.takeBatch(t.allocator)) |batch| {
            defer batch.deinit(t.allocator);
            if (batch.tree_overflow) {
                got_sub = true;
                got_file = true;
            }
            for (batch.dirty_dirs) |d| {
                if (std.mem.eql(u8, d, "sub")) got_sub = true;
            }
            if (batch.containsModifiedFile("sub/hello.txt")) got_file = true;
            if (got_sub and got_file) break;
        }
        t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    try t.expect(got_sub);
    try t.expect(got_file);
    try t.expect(ws.count.load(.acquire) >= 1);

    if (builtin.os.tag != .windows) {
        const before = fingerprintRoots(watcher.state.?);
        try tmp.dir.writeFile(t.io, .{ .sub_path = ".zig-cache/tmp/temp.o", .data = "still ignored" });
        try t.expectEqual(before, fingerprintRoots(watcher.state.?));
        try tmp.dir.writeFile(t.io, .{ .sub_path = "sub/hello.txt", .data = "modified" });
        try t.expect(before != fingerprintRoots(watcher.state.?));
    }

    // Deleting the file must also emit a tree change for `sub`.
    try tmp.dir.deleteFile(t.io, "sub/hello.txt");
    var got_del = false;
    tries = 0;
    while (tries < 60 and !got_del) : (tries += 1) {
        if (try watcher.takeBatch(t.allocator)) |batch| {
            defer batch.deinit(t.allocator);
            if (batch.tree_overflow) got_del = true;
            for (batch.dirty_dirs) |d| {
                if (std.mem.eql(u8, d, "sub")) got_del = true;
            }
            if (got_del) break;
        }
        t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    try t.expect(got_del);

    // Stopping shuts down cleanly and releases OS directory handles immediately.
    watcher.stop();
    try t.expect(!watcher.active);
}
