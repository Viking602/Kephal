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
    thread_id: []u8,
    snapshot: ?[]u8,
    settings: []u8,
    probe: []u8,
    from_disk: bool,
    generation: u64,
    done: std.atomic.Value(bool) = .init(false),
    ok: std.atomic.Value(bool) = .init(false),

    fn destroy(job: *SaveJob) void {
        const a = job.a;
        a.free(job.dst_path);
        a.free(job.thread_id);
        if (job.snapshot) |bytes| a.free(bytes);
        a.free(job.settings);
        a.free(job.probe);
        a.destroy(job);
    }
};

// Write the original KBC1 sections in order. The snapshot already belongs
// to the job, so there is no second concatenated multi-megabyte allocation.
fn writePayloadAtomically(job: *SaveJob) bool {
    const io = job.io;
    const dst_path = job.dst_path;
    // An offline or switching desktop may only have new settings. Reuse the
    // persisted snapshot in the writer rather than pinning JSON in the GUI.
    const saved: ?Loaded = if (job.from_disk) loadPath(job.a, io, dst_path) orelse return false else null;
    defer if (saved) |old| old.deinit(job.a);
    if (saved) |old| if (!std.mem.eql(u8, old.thread_id, job.thread_id)) return false;
    const snap: []const u8 = if (saved) |old| old.snapshot_json else job.snapshot orelse "";
    if (snap.len == 0 and job.settings.len == 0 and job.probe.len == 0) {
        std.Io.Dir.cwd().deleteFile(io, dst_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return false,
        };
        return true;
    }
    const parts = [_][]const u8{ job.thread_id, snap, job.settings, job.probe };
    var header: [header_len]u8 = undefined;
    @memcpy(header[0..4], &magic);
    var total: usize = header_len;
    for (parts, 0..) |part, i| {
        if (part.len > max_file_bytes - total) return false;
        total += part.len;
        std.mem.writeInt(u32, header[4 + i * 4 ..][0..4], @intCast(part.len), .little);
    }
    // The bootstrap snapshot includes runtime environment and provider settings.
    var tmp = std.Io.Dir.cwd().createFileAtomic(io, dst_path, .{
        .make_path = true,
        .replace = true,
        .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
    }) catch return false;
    defer tmp.deinit(io);
    tmp.file.writeStreamingAll(io, &header) catch return false;
    for (parts) |part| {
        if (part.len != 0) tmp.file.writeStreamingAll(io, part) catch return false;
    }
    tmp.replace(io) catch return false;
    return true;
}

fn saveWorker(job: *SaveJob) void {
    const ok = writePayloadAtomically(job);
    // A successful write must release the large buffer even if no future
    // frame polls this job. Keep failed writes available for a retry.
    if (ok) {
        if (job.snapshot) |bytes| job.a.free(bytes);
        job.snapshot = null;
    }
    job.ok.store(ok, .monotonic);
    job.done.store(true, .release);
}

pub const Cache = struct {
    thread_id: ?[]u8 = null,
    snapshot_json: ?[]u8 = null,
    snapshot_on_disk: bool = false,
    generation: u64 = 0,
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
        self.waitPending();
    }

    fn finish(self: *Cache, job: *SaveJob) void {
        if (!job.ok.load(.monotonic)) {
            self.dirty = true;
            if (self.generation == job.generation and job.snapshot != null) {
                self.snapshot_json = job.snapshot;
                job.snapshot = null;
                self.snapshot_on_disk = false;
            }
        }
        job.destroy();
    }

    pub fn waitPending(self: *Cache) void {
        if (self.save_thread) |th| th.join();
        self.save_thread = null;
        if (self.save_job) |job| self.finish(job);
        self.save_job = null;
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
        const had = self.thread_id != null or self.snapshot_json != null or self.snapshot_on_disk;
        self.generation +%= 1;
        self.snapshot_on_disk = false;
        if (self.thread_id) |b| a.free(b);
        if (self.snapshot_json) |b| a.free(b);
        self.thread_id = null;
        self.snapshot_json = null;
        if (had) self.dirty = true;
    }

    pub fn rememberPersisted(self: *Cache, a: std.mem.Allocator, thread_id: []const u8) void {
        const id = a.dupe(u8, thread_id) catch return;
        self.clearSnapshot(a);
        self.thread_id = id;
        self.snapshot_on_disk = true;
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
        self.generation +%= 1;
        self.snapshot_on_disk = false;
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

    fn prepareSave(self: *Cache, a: std.mem.Allocator, io: std.Io, dir: []const u8) !*SaveJob {
        const dst_path = try std.fs.path.join(a, &.{ dir, "ui-bootstrap-cache.bin" });
        errdefer a.free(dst_path);
        const id = try a.dupe(u8, self.thread_id orelse "");
        errdefer a.free(id);
        const settings = try a.dupe(u8, self.settings_json orelse "");
        errdefer a.free(settings);
        const probe = try a.dupe(u8, self.probe_json orelse "");
        errdefer a.free(probe);
        const job = try a.create(SaveJob);
        job.* = .{
            .a = a,
            .io = io,
            .dst_path = dst_path,
            .thread_id = id,
            .snapshot = self.snapshot_json,
            .settings = settings,
            .probe = probe,
            .generation = self.generation,
            .from_disk = self.snapshot_on_disk,
        };
        // No other save starts before finish() has joined this worker.
        if (self.snapshot_json != null) self.snapshot_on_disk = true;
        self.snapshot_json = null;
        self.dirty = false;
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
            self.finish(job);
            return false;
        };
        self.save_job = job;
        self.save_thread = th;
        return true;
    }

    pub fn save(self: *Cache, a: std.mem.Allocator, io: std.Io, dir: []const u8) void {
        self.waitPending();
        if (!self.dirty or dir.len == 0) return;
        const job = self.prepareSave(a, io, dir) catch return;
        saveWorker(job);
        self.finish(job);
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
    return loadPath(a, io, path);
}

fn loadPath(a: std.mem.Allocator, io: std.Io, path: []const u8) ?Loaded {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_file_bytes)) catch return null;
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

test "settings-only writes keep the saved thread without retaining serialized history" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    var cache: Cache = .{};
    defer cache.deinit(a);
    cache.updateSnapshot(a, "t", "{\"CutoffSeq\":91}");
    try t.expect(cache.saveAsync(a, t.io, dir));
    try t.expect(cache.snapshot_json == null);
    cache.updateSettings(a, "{\"Theme\":\"graphite\"}");
    cache.save(a, t.io, dir);
    try t.expect(!cache.dirty and cache.snapshot_json == null and cache.snapshot_on_disk);

    var next: Cache = .{};
    defer next.deinit(a);
    next.rememberPersisted(a, "t");
    next.updateSettings(a, "{\"Theme\":\"firefly\"}");
    try t.expect(next.saveAsync(a, t.io, dir));
    next.waitPending();
    try t.expect(!next.dirty and next.snapshot_json == null);
    const loaded = load(a, t.io, dir) orelse return error.MissingCache;
    defer loaded.deinit(a);
    try t.expectEqualStrings("t", loaded.thread_id);
    try t.expectEqualStrings("{\"CutoffSeq\":91}", loaded.snapshot_json);
    try t.expectEqualStrings("{\"Theme\":\"firefly\"}", loaded.settings_json);
    next.clearSnapshot(a);
    next.save(a, t.io, dir);
    const cleared = load(a, t.io, dir) orelse return error.MissingCache;
    defer cleared.deinit(a);
    try t.expectEqual(@as(usize, 0), cleared.snapshot_json.len);
}

test "failed writes retry the original snapshot without reviving a stale generation" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "blocked", .data = "file" });
    const blocked = try std.fs.path.join(a, &.{ dir, "blocked" });
    defer a.free(blocked);
    var cache: Cache = .{};
    defer cache.deinit(a);
    cache.updateSnapshot(a, "first", "snapshot-1");
    try t.expect(cache.saveAsync(a, t.io, blocked));
    cache.waitPending();
    try t.expect(cache.dirty and !cache.snapshot_on_disk);
    try t.expectEqualStrings("snapshot-1", cache.snapshot_json.?);
    try t.expect(cache.saveAsync(a, t.io, blocked));
    cache.updateSnapshot(a, "second", "snapshot-2");
    cache.waitPending();
    try t.expect(cache.dirty);
    try t.expectEqualStrings("snapshot-2", cache.snapshot_json.?);
    cache.save(a, t.io, dir);
    const loaded = load(a, t.io, dir) orelse return error.MissingCache;
    defer loaded.deinit(a);
    try t.expectEqualStrings("second", loaded.thread_id);
    try t.expectEqualStrings("snapshot-2", loaded.snapshot_json);
}
