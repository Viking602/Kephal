//! Lightweight local bootstrap cache for instant Frame 1 home-screen hydration.
//! Stores the latest full non-delta `snapshot`, `settings`, and `probe` raw JSON
//! payloads in a compact binary-framed file (`<dataDir>/ui-bootstrap-cache.bin`)
//! so cold start paints the real sidebar, projects, threads, conversation, and
//! model catalog on Frame 1 before the live daemon reconciles any delta.
const std = @import("std");

const magic: [4]u8 = .{ 'K', 'B', 'C', '1' };
const header_len: usize = 4 + 4 * 4;
pub const max_snapshot_bytes: usize = 4 << 20;
const max_file_bytes: usize = 8 << 20;

const SaveJob = struct {
    a: std.mem.Allocator,
    io: std.Io,
    dst_path: []u8,
    payload: ?[]u8,
    done: std.atomic.Value(bool) = .init(false),
    ok: std.atomic.Value(bool) = .init(false),

    fn destroy(job: *SaveJob) void {
        const a = job.a;
        a.free(job.dst_path);
        if (job.payload) |p| a.free(p);
        a.destroy(job);
    }
};

fn writePayloadAtomically(io: std.Io, dst_path: []const u8, payload: ?[]const u8) bool {
    const buf = payload orelse {
        std.Io.Dir.cwd().deleteFile(io, dst_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return false,
        };
        return true;
    };
    // The bootstrap snapshot includes runtime environment and provider settings.
    var tmp = std.Io.Dir.cwd().createFileAtomic(io, dst_path, .{
        .make_path = true,
        .replace = true,
        .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
    }) catch return false;
    defer tmp.deinit(io);
    tmp.file.writeStreamingAll(io, buf) catch return false;
    tmp.replace(io) catch return false;
    return true;
}

fn saveWorker(job: *SaveJob) void {
    const ok = writePayloadAtomically(job.io, job.dst_path, job.payload);
    // With an idle window there may be no next frame to poll this job.
    if (job.payload) |p| job.a.free(p);
    job.payload = null;
    job.ok.store(ok, .monotonic);
    job.done.store(true, .release);
}

pub const Cache = struct {
    thread_id: ?[]u8 = null,
    snapshot_json: ?[]u8 = null,
    settings_json: ?[]u8 = null,
    probe_json: ?[]u8 = null,
    dirty: bool = false,
    flushed_live: bool = false,
    last_save_at: f64 = -1000,
    save_thread: ?std.Thread = null,
    save_job: ?*SaveJob = null,

    pub fn isSaving(self: *const Cache) bool {
        return self.save_thread != null;
    }

    pub fn pollFinished(self: *Cache) void {
        const job = self.save_job orelse return;
        if (!job.done.load(.acquire)) return;
        if (self.save_thread) |th| {
            th.join();
            self.save_thread = null;
        }
        if (!job.ok.load(.monotonic)) self.dirty = true;
        job.destroy();
        self.save_job = null;
    }

    pub fn waitPending(self: *Cache) void {
        if (self.save_thread) |th| {
            th.join();
            self.save_thread = null;
        }
        if (self.save_job) |job| {
            if (!job.ok.load(.monotonic)) self.dirty = true;
            job.destroy();
            self.save_job = null;
        }
    }

    pub fn deinit(self: *Cache, a: std.mem.Allocator) void {
        self.waitPending();
        if (self.thread_id) |b| a.free(b);
        if (self.snapshot_json) |b| a.free(b);
        if (self.settings_json) |b| a.free(b);
        if (self.probe_json) |b| a.free(b);
        self.* = .{};
    }

    pub fn clearSnapshot(self: *Cache, a: std.mem.Allocator) void {
        const had = self.thread_id != null or self.snapshot_json != null;
        if (self.thread_id) |b| a.free(b);
        if (self.snapshot_json) |b| a.free(b);
        self.thread_id = null;
        self.snapshot_json = null;
        if (had) self.dirty = true;
    }

    pub fn updateSnapshot(self: *Cache, a: std.mem.Allocator, thread_id: []const u8, bytes: []const u8) void {
        if (bytes.len == 0 or bytes.len > max_snapshot_bytes) return;
        self.updateSnapshotOwned(a, thread_id, a.dupe(u8, bytes) catch return);
    }

    /// Consumes the serialized snapshot even when unchanged or on failure.
    pub fn updateSnapshotOwned(self: *Cache, a: std.mem.Allocator, thread_id: []const u8, bytes: []u8) void {
        if (bytes.len == 0 or bytes.len > max_snapshot_bytes) return a.free(bytes);
        const same_thread = if (self.thread_id) |old| std.mem.eql(u8, old, thread_id) else thread_id.len == 0;
        const same_snap = if (self.snapshot_json) |old| std.mem.eql(u8, old, bytes) else false;
        if (same_thread and same_snap) return a.free(bytes);
        const t_copy = if (thread_id.len > 0) (a.dupe(u8, thread_id) catch return a.free(bytes)) else null;
        if (self.thread_id) |old| a.free(old);
        if (self.snapshot_json) |old| a.free(old);
        self.thread_id = t_copy;
        self.snapshot_json = bytes;
        self.dirty = true;
    }

    pub fn updateSettings(self: *Cache, a: std.mem.Allocator, bytes: []const u8) void {
        if (bytes.len == 0 or bytes.len > max_snapshot_bytes) return;
        if (self.settings_json) |old| if (std.mem.eql(u8, old, bytes)) return;
        const copy = a.dupe(u8, bytes) catch return;
        if (self.settings_json) |old| a.free(old);
        self.settings_json = copy;
        self.dirty = true;
    }

    pub fn updateProbe(self: *Cache, a: std.mem.Allocator, bytes: []const u8) void {
        if (bytes.len == 0 or bytes.len > max_snapshot_bytes) return;
        if (self.probe_json) |old| if (std.mem.eql(u8, old, bytes)) return;
        const copy = a.dupe(u8, bytes) catch return;
        if (self.probe_json) |old| a.free(old);
        self.probe_json = copy;
        self.dirty = true;
    }

    fn encodePayloadAlloc(self: *const Cache, a: std.mem.Allocator) error{ OutOfMemory, TooLarge }!?[]u8 {
        const thread = self.thread_id orelse "";
        const snap = self.snapshot_json orelse "";
        const settings = self.settings_json orelse "";
        const probe = self.probe_json orelse "";
        if (snap.len == 0 and settings.len == 0 and probe.len == 0) return null;
        const total = header_len + thread.len + snap.len + settings.len + probe.len;
        if (total > max_file_bytes) return error.TooLarge;
        const buf = try a.alloc(u8, total);
        @memcpy(buf[0..4], &magic);
        std.mem.writeInt(u32, buf[4..8], @intCast(thread.len), .little);
        std.mem.writeInt(u32, buf[8..12], @intCast(snap.len), .little);
        std.mem.writeInt(u32, buf[12..16], @intCast(settings.len), .little);
        std.mem.writeInt(u32, buf[16..20], @intCast(probe.len), .little);
        var pos: usize = header_len;
        for ([_][]const u8{ thread, snap, settings, probe }) |part| {
            if (part.len > 0) {
                @memcpy(buf[pos..][0..part.len], part);
                pos += part.len;
            }
        }
        return buf;
    }

    fn prepareSave(self: *Cache, a: std.mem.Allocator, io: std.Io, dir: []const u8) !*SaveJob {
        const payload = try self.encodePayloadAlloc(a);
        errdefer if (payload) |p| a.free(p);
        const dst_path = try std.fs.path.join(a, &.{ dir, "ui-bootstrap-cache.bin" });
        errdefer a.free(dst_path);
        const job = try a.create(SaveJob);
        job.* = .{
            .a = a,
            .io = io,
            .dst_path = dst_path,
            .payload = payload,
        };
        return job;
    }

    /// Write `ui-bootstrap-cache.bin` on a background thread so NTFS atomic
    /// creation, write, rename, and AV scans never stall the GUI render thread.
    /// Returns true if a background write was launched.
    pub fn saveAsync(self: *Cache, a: std.mem.Allocator, io: std.Io, dir: []const u8) bool {
        self.pollFinished();
        if (self.save_thread != null or !self.dirty or dir.len == 0) return false;
        const job = self.prepareSave(a, io, dir) catch return false;
        const th = std.Thread.spawn(@import("app").worker_thread, saveWorker, .{job}) catch {
            job.destroy();
            return false;
        };
        self.save_job = job;
        self.save_thread = th;
        self.dirty = false;
        return true;
    }

    pub fn save(self: *Cache, a: std.mem.Allocator, io: std.Io, dir: []const u8) void {
        self.waitPending();
        if (!self.dirty or dir.len == 0) return;
        const payload = self.encodePayloadAlloc(a) catch return;
        defer if (payload) |p| a.free(p);
        const dst_path = std.fs.path.join(a, &.{ dir, "ui-bootstrap-cache.bin" }) catch return;
        defer a.free(dst_path);
        if (writePayloadAtomically(io, dst_path, payload)) {
            self.dirty = false;
        }
    }
};

pub const Loaded = struct {
    raw: []u8,
    thread_id: []const u8,
    snapshot_json: []const u8,
    settings_json: []const u8,
    probe_json: []const u8,

    pub fn deinit(self: Loaded, a: std.mem.Allocator) void {
        a.free(self.raw);
    }
};

pub fn load(a: std.mem.Allocator, io: std.Io, dir: []const u8) ?Loaded {
    if (dir.len == 0) return null;
    const path = std.fs.path.join(a, &.{ dir, "ui-bootstrap-cache.bin" }) catch return null;
    defer a.free(path);
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_file_bytes)) catch return null;
    errdefer a.free(raw);
    if (raw.len < header_len or !std.mem.eql(u8, raw[0..4], &magic)) {
        a.free(raw);
        return null;
    }
    const thread_len: usize = std.mem.readInt(u32, raw[4..8], .little);
    const snap_len: usize = std.mem.readInt(u32, raw[8..12], .little);
    const settings_len: usize = std.mem.readInt(u32, raw[12..16], .little);
    const probe_len: usize = std.mem.readInt(u32, raw[16..20], .little);
    const expected = header_len + thread_len + snap_len + settings_len + probe_len;
    if (expected != raw.len) {
        a.free(raw);
        return null;
    }
    var pos: usize = header_len;
    const thread_id = raw[pos..][0..thread_len];
    pos += thread_len;
    const snapshot_json = raw[pos..][0..snap_len];
    pos += snap_len;
    const settings_json = raw[pos..][0..settings_len];
    pos += settings_len;
    const probe_json = raw[pos..][0..probe_len];
    return .{
        .raw = raw,
        .thread_id = thread_id,
        .snapshot_json = snapshot_json,
        .settings_json = settings_json,
        .probe_json = probe_json,
    };
}

test "saveAsync writes and deletes bootstrap cache off-thread without leaks" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);

    var bc: Cache = .{};
    defer bc.deinit(a);
    bc.updateSnapshot(a, "thr-async", "{\"CutoffSeq\":42}");
    bc.updateSettings(a, "{\"Theme\":\"firefly\"}");
    try t.expect(bc.saveAsync(a, t.io, dir));
    bc.waitPending();
    try t.expect(!bc.dirty);

    const loaded = load(a, t.io, dir) orelse return error.ExpectedAsyncCache;
    defer loaded.deinit(a);
    try t.expectEqualStrings("thr-async", loaded.thread_id);
    try t.expectEqualStrings("{\"CutoffSeq\":42}", loaded.snapshot_json);
    try t.expectEqualStrings("{\"Theme\":\"firefly\"}", loaded.settings_json);

    // Clearing all sections and saving asynchronously deletes the stale file.
    var bc2: Cache = .{};
    defer bc2.deinit(a);
    bc2.dirty = true;
    try t.expect(bc2.saveAsync(a, t.io, dir));
    bc2.waitPending();
    try t.expect(load(a, t.io, dir) == null);
}
