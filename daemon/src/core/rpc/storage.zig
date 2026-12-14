//! storage.maintain and the background storage maintenance pass.
//! The logic lives in store/maintenance.zig. storage.maintain runs with actor_mu
//! held (a normal registry method). The background pass locks actor_mu itself.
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

/// Runs one pass. The caller holds actor_mu. Emits ThreadUpdated for each archived
/// thread and for each thread whose native session was evicted.
pub fn runLocked(d: *Daemon, a: Allocator, p: maintenance.Params) !maintenance.Result {
    const cfg = maintenance.Config.fromSettingsJson(a, d.settings_json);
    var res = try maintenance.run(a, &d.store, cfg, p, nowSecs());
    errdefer res.deinit(a);
    var gc: native_cache.GcResult = .{};
    defer gc.deinit(a);
    if (p.RunNativeCacheGC) {
        gc = try native_cache.gcPass(a, &d.store, d.data_dir, native_cache.Config.fromSettingsJson(a, d.settings_json));
        res.native_sessions_evicted = gc.evicted;
        res.native_cache_freed_bytes = gc.freed_bytes;
    }
    if (res.archived_ids.len > 0 or gc.thread_ids.len > 0) {
        for (res.archived_ids) |tid| _ = try d.store.emitEvent("ThreadUpdated", "core", tid, "", 0, null);
        for (gc.thread_ids) |tid| _ = try d.store.emitEvent("ThreadUpdated", "core", tid, "", 0, null);
        d.event_cv.broadcast(io());
    }
    return res;
}

fn maintain(ctx: *const rpc.Ctx) ![]u8 {
    const p = try ctx.parse(maintenance.Params);
    defer p.deinit();
    var res = try runLocked(ctx.daemon, ctx.a, p.value);
    defer res.deinit(ctx.a);
    return res.jsonAlloc(ctx.a);
}

/// The periodic pass (Go storageMaintenanceLoop): first run 45 s after start, then
/// every 15 minutes. It skips a round while a run is active.
pub const Background = struct {
    d: *Daemon,
    stop_flag: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    initial_delay_ms: i64 = 45_000,
    period_ms: i64 = 15 * 60_000,

    pub fn start(a: Allocator, d: *Daemon) !*Background {
        const self = try a.create(Background);
        errdefer a.destroy(self);
        self.* = .{ .d = d };
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
        return self;
    }

    pub fn stop(self: *Background, a: Allocator) void {
        self.stop_flag.store(true, .release);
        if (self.thread) |t| t.join();
        a.destroy(self);
    }

    /// Sleeps in short steps so that stop() returns fast. False when stopping.
    fn wait(self: *Background, ms: i64) bool {
        var left = ms;
        while (left > 0) {
            if (self.stop_flag.load(.acquire) or self.d.stopping.load(.acquire)) return false;
            const step = @min(left, 250);
            io().sleep(.fromMilliseconds(step), .awake) catch {};
            left -= step;
        }
        return !self.stop_flag.load(.acquire) and !self.d.stopping.load(.acquire);
    }

    fn loop(self: *Background) void {
        var first = true;
        if (!self.wait(self.initial_delay_ms)) return;
        while (true) {
            if (self.d.active_runs.load(.acquire) + self.d.active_dag_runs.load(.acquire) == 0) {
                self.pass(first);
                first = false;
            }
            if (!self.wait(self.period_ms)) return;
        }
    }

    fn pass(self: *Background, first: bool) void {
        const a = self.d.allocator;
        self.d.actor_mu.lockUncancelable(io());
        defer self.d.actor_mu.unlock(io());
        var res = runLocked(self.d, a, .{
            .PruneNonTaskSnapshots = first,
            .CompactLegacyTimelines = true,
            .RunAutoArchive = true,
            .RunNativeCacheGC = true,
        }) catch |err| {
            std.log.debug("background storage maintenance failed: {s}", .{@errorName(err)});
            return;
        };
        defer res.deinit(a);
        if (!res.changedAnything()) return;
        std.log.info("background storage maintenance completed compacted_runs={d} pruned_events={d} artifacts_deleted={d} artifacts_freed_bytes={d} auto_archived={d} native_evicted={d} native_freed_bytes={d}", .{
            res.db.compacted_runs,         res.db.pruned_events,        res.artifacts_deleted,          res.artifacts_freed_bytes,
            res.auto_archived_threads,     res.native_sessions_evicted, res.native_cache_freed_bytes,
        });
    }
};

test {
    _ = @import("storage_tests.zig");
    _ = maintenance;
    _ = native_cache;
}
