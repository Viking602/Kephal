//! storage.maintain and the background storage maintenance pass.
//! The RPC dispatcher and background worker serialize on storage_mu, then
//! use actor_mu only for settings, validated commits and event publication.
const std = @import("std");
const rpc = @import("registry.zig");
const maintenance = @import("../../store/maintenance.zig");
const native_cache = @import("../../runtime/native_cache.zig");
const Daemon = @import("../actor.zig").Daemon;
const Allocator = std.mem.Allocator;

pub const methods = [_]rpc.Method{
    .{ .method = "storage.maintain", .handle = maintain },
};

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn nowSecs() i64 {
    return std.Io.Clock.real.now(io()).toSeconds();
}

const nowMs = @import("shared").time.awakeMs;

fn stopBackground(ctx: *anyopaque) bool {
    const d: *Daemon = @ptrCast(@alignCast(ctx));
    return !d.isMaintenanceIdle();
}

fn stopManual(ctx: *anyopaque) bool {
    const d: *Daemon = @ptrCast(@alignCast(ctx));
    return d.stopping.load(.acquire) or d.draining.load(.acquire);
}

/// Enter and return with both locks held. File-backed stores always run
/// preparation and filesystem work off the actor, even for the manual RPC.
pub fn runLocked(d: *Daemon, a: Allocator, p: maintenance.Params, should_stop: *const fn (*anyopaque) bool) !maintenance.Result {
    const cfg = maintenance.Config.fromSettingsJson(a, d.settings_json);
    const cache_cfg = native_cache.Config.fromSettingsJson(a, d.settings_json);
    const disk = !std.mem.eql(u8, d.data_dir, ":memory:");
    if (disk) d.actor_mu.unlock(io());
    defer if (disk) d.actor_mu.lockUncancelable(io());

    var worker = if (disk) try @import("../../store/db.zig").Store.openMaintenance(a, d.data_dir) else null;
    defer if (worker) |*st| st.close();
    const pass: maintenance.Pass = .{
        .st = if (worker) |*st| st else &d.store,
        .event_cv = &d.event_cv,
        .gate = if (disk) .{
            .actor = &d.store,
            .mu = &d.actor_mu,
            .ctx = d,
            .should_stop = should_stop,
        } else null,
    };
    if (pass.stopped()) return .{};
    var res = try maintenance.runPass(a, pass, cfg, p, nowSecs());
    errdefer res.deinit(a);
    if (p.RunNativeCacheGC and !pass.stopped()) {
        const gc = try native_cache.gcPass(a, pass, cache_cfg);
        res.native_sessions_evicted = gc.evicted;
        res.native_cache_freed_bytes = gc.freed_bytes;
    }
    return res;
}

fn maintain(ctx: *const rpc.Ctx) ![]u8 {
    const p = try ctx.parse(maintenance.Params);
    defer p.deinit();
    var res = try runLocked(ctx.daemon, ctx.a, p.value, stopManual);
    defer res.deinit(ctx.a);
    return res.jsonAlloc(ctx.a);
}

/// Periodic maintenance + idle auto-compaction loop:
/// - Runs full maintenance 30s after startup (once idle), then every 15 minutes when idle.
/// - Between full passes, polls every 15s and—once the daemon has been continuously idle
///   (no active runs/DAG runs/auth/installs) for `idle_dwell_ms` (30s)—checks every 60s
///   whether SQLite has substantial reclaimable space or a large WAL and automatically
///   compacts/vacuums it (with a 10-minute cooldown so it never thrashes).
pub const Background = struct {
    d: *Daemon,
    stop_event: std.Io.Event = .unset,
    thread: ?std.Thread = null,
    initial_delay_ms: i64 = 30_000,
    poll_interval_ms: i64 = 15_000,
    idle_dwell_ms: i64 = 30_000,
    period_ms: i64 = 15 * 60_000,
    compact_check_interval_ms: i64 = 60_000,
    auto_compact_cooldown_ms: i64 = 10 * 60_000,

    pub fn start(a: Allocator, d: *Daemon) !*Background {
        const self = try a.create(Background);
        errdefer a.destroy(self);
        self.* = .{ .d = d };
        self.thread = try std.Thread.spawn(@import("shared").worker_thread, loop, .{self});
        return self;
    }

    pub fn stop(self: *Background, a: Allocator) void {
        self.stop_event.set(io());
        if (self.thread) |t| t.join();
        a.destroy(self);
    }

    fn loop(self: *Background) void {
        const started = nowMs();
        var first = true;
        var idle_since: i64 = 0;
        var last_full_pass: i64 = 0;
        var last_compact_check: i64 = 0;
        var last_auto_compact: i64 = 0;

        if (!self.d.waitBackgroundInterval(&self.stop_event, @min(self.initial_delay_ms, self.poll_interval_ms))) return;
        while (true) {
            const now = nowMs();
            if (!self.d.isMaintenanceIdle()) {
                idle_since = 0;
            } else {
                if (idle_since == 0) idle_since = now;
                const idle_elapsed = now - idle_since;
                const full_due = (first and now - started >= self.initial_delay_ms) or
                    (!first and now - last_full_pass >= self.period_ms);
                if (full_due and (first or idle_elapsed >= self.idle_dwell_ms)) {
                    const vacuumed = self.pass(first);
                    first = false;
                    last_full_pass = nowMs();
                    last_compact_check = last_full_pass;
                    if (vacuumed) last_auto_compact = last_full_pass;
                } else if (idle_elapsed >= self.idle_dwell_ms and
                    now - last_compact_check >= self.compact_check_interval_ms and
                    (last_auto_compact == 0 or now - last_auto_compact >= self.auto_compact_cooldown_ms))
                {
                    last_compact_check = now;
                    if (self.compactIfNeeded()) {
                        last_auto_compact = nowMs();
                    }
                }
            }
            if (!self.d.waitBackgroundInterval(&self.stop_event, self.poll_interval_ms)) return;
        }
    }

    fn pass(self: *Background, first: bool) bool {
        const a = self.d.allocator;
        if (!self.d.storage_mu.tryLock()) return false;
        defer self.d.storage_mu.unlock(io());
        self.d.actor_mu.lockUncancelable(io());
        defer self.d.actor_mu.unlock(io());
        if (!self.d.isMaintenanceIdle()) return false;
        var res = runLocked(self.d, a, .{
            .PruneNonTaskSnapshots = first,
            .CompactLegacyTimelines = true,
            .RunAutoArchive = true,
            .RunNativeCacheGC = true,
        }, stopBackground) catch |err| {
            std.log.debug("background storage maintenance failed: {s}", .{@errorName(err)});
            return false;
        };
        defer res.deinit(a);
        if (!res.changedAnything()) return false;
        _ = self.d.store.emitEvent("StorageMaintained", "core", "", "", 0, null) catch 0;
        self.d.event_cv.broadcast(io());
        std.log.info("background storage maintenance completed compacted_runs={d} pruned_events={d} freed_bytes={d} reclaimed_pages={d} artifacts_deleted={d} artifacts_freed_bytes={d} auto_archived={d} native_evicted={d} native_freed_bytes={d}", .{
            res.db.compacted_runs,     res.db.pruned_events,        res.db.freed_bytes,
            res.db.reclaimed_pages,    res.artifacts_deleted,       res.artifacts_freed_bytes,
            res.auto_archived_threads, res.native_sessions_evicted, res.native_cache_freed_bytes,
        });
        return res.db.vacuumed;
    }

    /// Automatic idle compaction pass: runs only when the daemon is idle and
    /// SQLite reports substantial reclaimable space or WAL bloat.
    pub fn compactIfNeeded(self: *Background) bool {
        const a = self.d.allocator;
        if (!self.d.storage_mu.tryLock()) return false;
        defer self.d.storage_mu.unlock(io());
        self.d.actor_mu.lockUncancelable(io());
        defer self.d.actor_mu.unlock(io());
        if (!self.d.isMaintenanceIdle()) return false;
        if (!maintenance.needsAutoCompaction(&self.d.store)) return false;
        var res = runLocked(self.d, a, .{
            .CompactLegacyTimelines = true,
        }, stopBackground) catch |err| {
            std.log.debug("auto idle database compaction failed: {s}", .{@errorName(err)});
            return false;
        };
        defer res.deinit(a);
        if (!res.changedAnything()) return false;
        _ = self.d.store.emitEvent("StorageMaintained", "core", "", "", 0, null) catch 0;
        self.d.event_cv.broadcast(io());
        std.log.info("auto idle database compaction completed db_before={d} db_after={d} freed_bytes={d} reclaimed_pages={d}", .{
            res.db.db_bytes_before, res.db.db_bytes_after, res.db.freed_bytes, res.db.reclaimed_pages,
        });
        return true;
    }
};

test {
    _ = @import("storage_tests.zig");
    _ = maintenance;
    _ = native_cache;
}
