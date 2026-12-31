//! Optional macOS scroll input for the isolated live-memory fixture.
//! Compiled out of normal desktop builds. The sampler runs out-of-process.
const std = @import("std");
const kit = @import("ui");
const Desktop = @import("desktop/desktop.zig").Desktop;
const steps = @import("scroll_options").steps;
const second = std.time.ns_per_s;

pub const Replay = struct {
    progress: []const u8,
    result: []const u8,
    ready: i64 = 0,
    prepared: bool = false,
    start: i64 = 0,
    stop: i64 = 0,
    last_check: i64 = 0,
    finished: i64 = 0,
    step: u32 = 0,
    active: u32 = 0,
    low: f64 = std.math.inf(f64),
    high: f64 = 0,

    pub fn init(a: std.mem.Allocator, io: std.Io, dir: []const u8) !Replay {
        const fixture = try std.fs.path.join(a, &.{ dir, "memory-fixture.txt" });
        const progress = try std.fs.path.join(a, &.{ dir, "memory-progress.txt" });
        var buf: [64]u8 = undefined;
        const kind = try std.Io.Dir.cwd().readFile(io, fixture, &buf);
        if (!std.mem.startsWith(u8, kind, "live")) return error.ExpectedLiveMemoryFixture;
        _ = try std.Io.Dir.cwd().statFile(io, progress, .{});
        return .{ .progress = progress, .result = try std.fs.path.join(a, &.{ dir, "memory-scroll.txt" }) };
    }

    // Use the same physical point and event dispatch as a precise wheel.
    // Send MayBegin in a separate frame and alternate direction every 200.
    pub fn next(s: *Replay, d: *Desktop, now: i64) ?kit.platform.Event {
        if (s.step >= steps or d.c.serial < 3) return null;
        if (s.ready == 0) s.ready = now + 5 * second;
        if (now < s.ready - second / 10) return null;
        const view = d.c.renderer.?.compositor.scroll.view;
        const point = if (!view.empty()) kit.platform.Point{
            .x = view.left + @divTrunc(view.right - view.left, 2),
            .y = view.top + @divTrunc(view.bottom - view.top, 3),
        } else kit.platform.Point{ .x = @intCast(d.size.w * 3 / 8), .y = @intCast(d.size.h / 3) };
        if (!s.prepared) {
            s.prepared = true;
            return .{ .scroll = .{ .at = point, .dx = 0, .dy = 0, .precise = true } };
        }
        if (now < s.ready) return null;
        if (s.step == 0) s.start = now;
        const up = (s.step / 200) % 2 == 0;
        s.step += 1;
        return .{ .scroll = .{ .at = point, .dx = 0, .dy = if (up) 19.0 / 40.0 else -19.0 / 40.0, .precise = true, .ended = s.step == steps } };
    }

    pub fn after(s: *Replay, d: *Desktop, now: i64) !void {
        if (d.c.serial <= 3 or (s.prepared and s.step < steps)) d.c.animate();
        if (s.step == 0) return;
        if (s.stop == 0) {
            s.active += @intFromBool(d.store.connected and d.store.active_runs.len != 0);
            const y = d.work.timeline.list.scroll_y;
            s.low = @min(s.low, y);
            s.high = @max(s.high, y);
            if (s.step < steps) return;
            s.stop = now;
            // CLOCK_UPTIME_RAW nanoseconds, also used by the macOS sampler.
            var buf: [256]u8 = undefined;
            const row = try std.fmt.bufPrint(&buf, "{d} {d} {d} {d} {d} {d} {d} {d:.2}\n", .{
                std.c.getpid(), s.start, now, steps, s.active, d.size.w, d.size.h, s.high - s.low,
            });
            try std.Io.Dir.cwd().writeFile(d.io, .{ .sub_path = s.result, .data = row });
        }
        // Let the streaming peer and the post-gesture sample both finish.
        // Only use frames the live window would already have drawn.
        if (s.finished == 0 and now - s.last_check >= second) {
            s.last_check = now;
            var buf: [32]u8 = undefined;
            const value = try std.Io.Dir.cwd().readFile(d.io, s.progress, &buf);
            if (std.mem.eql(u8, std.mem.trim(u8, value, " \r\n"), "8192")) s.finished = now;
        }
        if (s.finished != 0 and now - s.finished >= 6 * second) d.quit = true;
    }
};
