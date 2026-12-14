const std = @import("std");
const builtin = @import("builtin");
const kit = @import("ui");
const app = @import("app");
const root = @import("desktop/desktop.zig");
const motion = @import("core").motion;
const Window = kit.platform.Window;
const Opts = struct {
    dir: ?[]const u8 = null,
    exe: ?[]const u8 = null,
    offline: bool = false,
    smoke: bool = false,
    /// `--mode`: wins over the saved surface for this window only.
    surface: ?root.wb.Surface = null,
    const usage = "usage: kephal-gui [--data-dir <dir>] [--daemon-exe <path>] [--mode desktop|tui|terminal] [--no-daemon] [--smoke-test]\n";
    fn parse(args: []const []const u8) !Opts {
        var o: Opts = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--no-daemon")) o.offline = true else if (std.mem.eql(u8, arg, "--smoke-test")) o.smoke = true else if (std.mem.eql(u8, arg, "--data-dir") or std.mem.eql(u8, arg, "--daemon-exe") or std.mem.eql(u8, arg, "--mode")) {
                i += 1;
                if (i >= args.len or args[i].len == 0 or std.mem.startsWith(u8, args[i], "--")) return error.MissingFlagValue;
                if (std.mem.eql(u8, arg, "--data-dir")) {
                    o.dir = args[i];
                } else if (std.mem.eql(u8, arg, "--daemon-exe")) {
                    o.exe = args[i];
                } else o.surface = root.wb.Surface.parse(args[i]) orelse return error.UnknownMode;
            } else return error.UnknownFlag;
        }
        return o;
    }
};
fn logGuiError(io: std.Io, dir: []const u8, where: []const u8, err: anyerror) void {
    const ts = std.Io.Clock.real.now(io).toSeconds();
    std.debug.print("[kephal-gui {d}] {s}: {s}\n", .{ ts, where, @errorName(err) });
    if (dir.len == 0) return;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const logs_path = std.fmt.bufPrint(&path_buf, "{s}/logs", .{dir}) catch return;
    var logs = std.Io.Dir.cwd().createDirPathOpen(io, logs_path, .{
        .permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700),
    }) catch return;
    defer logs.close(io);
    if (logs.statFile(io, "gui.log", .{})) |st| {
        if (st.size > 2 << 20) logs.rename("gui.log", logs, "gui.log.1", io) catch {};
    } else |_| {}
    const file = logs.createFile(io, "gui.log", .{
        .truncate = false,
        .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
    }) catch return;
    defer file.close(io);
    var write_buf: [512]u8 = undefined;
    var writer = file.writerStreaming(io, &write_buf);
    writer.seekTo(file.length(io) catch 0) catch {};
    writer.interface.print("[{d}] {s}: {s}\n", .{ ts, where, @errorName(err) }) catch {};
    writer.interface.flush() catch {};
}

const Host = struct {
    window: Window = undefined,
    desktop: ?*root.Desktop = null,
    input_serial: u64 = 0,
    frame_start: i64 = 0,
    sample_seconds: u32 = 1,
    idle_ms: u32 = 250,
    idle_probe: std.atomic.Value(bool) = .init(false),
    wake_ready: std.atomic.Value(bool) = .init(false),
    warmed_up: bool = false,
    immediate_followup: bool = false,
    smoke_mode: bool = false,
    in_frame: bool = false,
    in_live_paint: bool = false,
    consecutive_frame_errors: u32 = 0,
    bounds_dirty: bool = false,
    bounds_dirty_at: i64 = 0,
    needs_unfocused_paint: bool = false,
    last_insets_left: f32 = -1,
    profile_frames: u32 = 0,
    fn earlyWake(ptr: ?*anyopaque) void {
        const host: *Host = @ptrCast(@alignCast(ptr orelse return));
        if (host.wake_ready.load(.acquire)) host.window.postWake();
    }
    fn captureWindowBounds(host: *Host, d: *root.Desktop) void {
        if (host.window.isMinimized() or host.window.inLiveResize()) return;
        const p = &d.prefs.value;
        p.WindowMaximized = host.window.isMaximized();
        if (host.window.bounds()) |bounds| {
            p.WindowX = bounds.x;
            p.WindowY = bounds.y;
            p.WindowWidth = bounds.w;
            p.WindowHeight = bounds.h;
            if (host.window.dpi >= 48 and host.window.dpi <= 960) {
                p.WindowDPI = @intCast(host.window.dpi);
            }
            p.WindowCustomSize = true;
        }
    }
    fn paintLiveResize(h: *Host) void {
        if (h.smoke_mode or h.in_live_paint or h.frame_start == 0) return;
        const d = h.desktop orelse return;
        if (h.in_frame) {
            // Never re-enter d.frame() while an outer frame is running (e.g. during
            // synchronous AppKit [NSOpenPanel runModal] or [NSWindow zoom:nil]);
            // resetting c.arena underneath the outer frame corrupts action slices.
            d.c.requestFrame();
            return;
        }
        if (d.quit or h.window.isMinimized() or !h.window.drawable()) return;
        const size = h.window.size();
        if (size.w == 0 or size.h == 0) return;
        const scale = kit.scene.number(h.window.dpi) / 96;
        const insets_left = h.window.titlebarInsets().left;
        if (size.w == d.size.w and size.h == d.size.h and scale == d.dpi_scale and insets_left == h.last_insets_left and !d.c.renderer.?.present_deferred) return;
        h.in_live_paint = true;
        defer h.in_live_paint = false;
        h.last_insets_left = insets_left;
        h.needs_unfocused_paint = false;
        const before_serial = d.c.serial;
        // Re-anchor clock when waking from idle so live-resize frames have crisp dt.
        d.c.now = @as(f64, @floatFromInt(kit.platform.now())) / @as(f64, @floatFromInt(h.window.frequency));
        _ = h.frame() catch |err| {
            logGuiError(d.io, d.config.dir, "live_resize.frame", err);
            if (d.c.renderer) |r| {
                if (r.cb != null or r.backend.target.recording) r.abandon();
                r.present_deferred = false;
                r.backend.target.stale = true;
            }
            d.c.requestFrame();
            if (h.window.drawable() and err != error.GpuTimeout) d.noticeError(err);
            return;
        };
        if (d.c.serial != before_serial) d.c.requested = false;
    }
    fn event(ptr: *anyopaque, ev: kit.platform.Event) void {
        const host: *Host = @ptrCast(@alignCast(ptr));
        const d = host.desktop orelse return;
        if (ev != .wake) host.input_serial +%= 1;
        if ((ev == .resize or ev == .move or ev == .dpi_change) and d.config.persist and !host.window.isMinimized()) {
            // Defer atomic layout.json fsync until live drag/resize/zoom settles so
            // moving or zooming never stalls the GPU thread on disk I/O or saves
            // transient animation frames.
            if (!host.window.inLiveResize()) host.captureWindowBounds(d);
            host.bounds_dirty = true;
            host.bounds_dirty_at = kit.platform.now();
        } else if (ev == .close_requested and d.config.persist and !host.window.isMinimized()) {
            host.captureWindowBounds(d);
            host.bounds_dirty = false;
            d.changed();
        }
        if (ev == .resize or ev == .dpi_change) host.needs_unfocused_paint = true;
        d.event(ev) catch |err| {
            logGuiError(d.io, d.config.dir, "event", err);
            d.noticeError(err);
        };
        if (ev == .resize or ev == .dpi_change) host.paintLiveResize();
    }
    fn frame(h: *Host) !kit.scene.Mode {
        if (h.in_frame) return .unchanged;
        h.in_frame = true;
        defer h.in_frame = false;
        const d = h.desktop.?;
        const size = h.window.size();
        h.frame_start = kit.platform.now();
        h.window.beginFrame(h.frame_start);
        const now = @as(f64, @floatFromInt(h.frame_start)) / @as(f64, @floatFromInt(h.window.frequency));
        const renderer = d.c.renderer.?;
        if (renderer.present_deferred) {
            if (size.w != d.size.w or size.h != d.size.h) {
                renderer.present_deferred = false;
                renderer.backend.target.stale = true;
            } else if (!try renderer.retryPresent() or !d.frameRequested()) {
                return .unchanged;
            }
        }
        const mode = try d.frame(size.w, size.h, kit.scene.number(h.window.dpi) / 96, now, true);
        if (profile_enabled and h.profile_frames < 5) {
            h.profile_frames += 1;
            const elapsed_ms = @as(f64, @floatFromInt(kit.platform.now() - profile_t0)) * 1000.0 / @as(f64, @floatFromInt(h.window.frequency));
            const frame_ms = @as(f64, @floatFromInt(kit.platform.now() - h.frame_start)) * 1000.0 / @as(f64, @floatFromInt(h.window.frequency));
            const project_count: usize = if (d.store.snapshot) |s| (if (s.value.Projects) |ps| ps.len else 0) else 0;
            std.debug.print("[startup +{d:6.1}ms] frame#{d} took {d:5.1}ms mode={s} snap={any} projects={d} timeline={d}\n", .{
                elapsed_ms,
                h.profile_frames,
                frame_ms,
                @tagName(mode),
                d.store.snapshot != null,
                project_count,
                d.store.timeline.len,
            });
        }
        return mode;
    }

    fn frameRate(h: *const Host, d: *const root.Desktop) u32 {
        const cap = @min(h.window.refreshRate(), kit.platform.max_frame_hz);
        if (d.c.renderer.?.present_deferred or d.wave != null or d.wave_origin != null) return cap;
        const anim = d.c.animationRate();
        if (anim != 0) return @min(anim, cap);
        if (d.c.requested) return cap;
        return 0;
    }

    const Loop = struct {
        allow_followup: bool = true,
        was_visible: bool = false,
        was_idle: bool = true,
        last_unchanged: bool = false,
        input: u64 = 0,
        idle_trim_at: i64 = 0,
        idle_trimmed: bool = true,
    };

    fn dispatch(h: *Host, loop: *Loop, frame_due: bool) !u32 {
        const d = h.desktop.?;
        // On Frame 1 bootstrap, render and submit before the first OS event pump
        // (macOS AppKit's initial pump/updateWindows flushes WindowServer for ~60ms).
        if (h.frame_start != 0) h.window.pump();
        if (d.quit) return 0;
        if (h.window.takeAppearanceChanged()) {
            d.refreshSystemAppearance();
            h.needs_unfocused_paint = true;
        }
        if (h.bounds_dirty and !h.window.inLiveResize()) {
            const now_ticks = kit.platform.now();
            const quiet_ticks = @divTrunc(h.window.frequency * 3, 10);
            if (now_ticks - h.bounds_dirty_at >= quiet_ticks) {
                h.captureWindowBounds(d);
                h.bounds_dirty = false;
                d.prefs_dirty = true;
                d.flush() catch |err| {
                    logGuiError(d.io, d.config.dir, "dispatch.flush", err);
                    d.notice(@errorName(err));
                };
            } else {
                const remain_ms: u32 = @intCast(@max(@as(i64, 15), @divTrunc((quiet_ticks - (now_ticks - h.bounds_dirty_at)) * 1000, h.window.frequency)));
                h.window.scheduleWakeAfterMs(remain_ms);
            }
        }
        var drained_work = false;
        if (d.awakened or d.store.refresh_snapshot) {
            const before = d.store.dirty_any;
            const requested = d.c.requested;
            const term_seq_before = d.terminal_seq;
            d.drain() catch |err| {
                logGuiError(d.io, d.config.dir, "dispatch.drain", err);
                d.notice(@errorName(err));
            };
            if (d.store.dirty_any != before or (d.c.requested and !requested) or d.terminal_seq != term_seq_before) {
                loop.allow_followup = true;
                drained_work = true;
            }
        }
        // Present Frame 1 immediately on all platforms (without waiting for async
        // window-activation focus events) so cold-start shows the painted UI at T+0.
        // Keep rendering whenever the window is visible on screen (even if unfocused,
        // e.g. side-by-side or on a second display); pause whenever minimized, occluded,
        // screen-locked, or display-asleep (`!h.window.drawable()`).
        const surface_invalidated = h.window.takeSurfaceInvalidated();
        const bootstrap = h.frame_start == 0 or (h.window.needsInitialPresent() and (builtin.os.tag == .windows or d.c.renderer.?.present_deferred));
        const size = h.window.size();
        const drawable = h.window.drawable();
        const visible = (bootstrap or drawable) and size.w > 0 and size.h > 0;
        d.c.scheduler.window_visible = visible;
        const timer_fired = h.window.takeTimerFired();
        if (!visible) {
            if (loop.was_visible or surface_invalidated) {
                d.reclaimBackground();
                h.consecutive_frame_errors = 0;
            }
            loop.was_visible = false;
            loop.was_idle = true;
            loop.last_unchanged = false;
            loop.idle_trim_at = 0;
            loop.idle_trimmed = true;
            if (!h.bounds_dirty) h.window.cancelWake();
            return 0;
        }
        const now_ticks_for_trim = kit.platform.now();
        var consumed_idle_trim_timer = false;
        if (timer_fired and loop.idle_trim_at != 0 and now_ticks_for_trim >= loop.idle_trim_at) {
            loop.idle_trim_at = 0;
            loop.idle_trimmed = true;
            d.reclaimIdle();
            if (d.c.next_wake_at == 0) consumed_idle_trim_timer = true;
        }
        const became_visible = !loop.was_visible or surface_invalidated;
        if (became_visible) {
            if (d.c.renderer) |r| {
                r.present_deferred = false;
                r.present_whole = true;
                r.backend.target.stale = true;
            }
            h.consecutive_frame_errors = 0;
            d.c.requestFrame();
            loop.allow_followup = true;
        } else if ((timer_fired and !consumed_idle_trim_timer) or h.needs_unfocused_paint) {
            d.c.requestFrame();
            loop.allow_followup = true;
        }
        const had_input = h.input_serial != loop.input;
        if (had_input) {
            h.consecutive_frame_errors = 0;
            loop.allow_followup = true;
        }
        loop.input = h.input_serial;
        loop.was_visible = true;
        // Waking from 0-FPS idle on user input, timer wake, visibility restore, or incoming
        // daemon/terminal data should process & paint on this turn instead of sleeping a full
        // vsync period first. Likewise, if the previous frame was a no-op (.unchanged, e.g. a
        // terminal keydown frame that dispatched IPC without changing pixels), paint the
        // returning echo right away without waiting for another vsync interval.
        const immediate_wake = became_visible or (loop.was_idle and (had_input or drained_work or timer_fired or d.c.requested)) or (loop.last_unchanged and drained_work);
        if ((frame_due or immediate_wake) and h.frameRate(d) != 0) {
            if (loop.was_idle) {
                // Re-anchor the frame clock when waking from 0-FPS idle so newly
                // triggered modal/tab/hover animations never jump across idle time.
                d.c.now = @as(f64, @floatFromInt(kit.platform.now())) / @as(f64, @floatFromInt(h.window.frequency));
            }
            const serial = d.c.serial;
            const had_overlay = d.overlay();
            h.needs_unfocused_paint = false;
            h.last_insets_left = h.window.titlebarInsets().left;
            const mode = h.frame() catch |err| {
                logGuiError(d.io, d.config.dir, "dispatch.frame", err);
                if (d.c.renderer) |r| {
                    if (r.cb != null or r.backend.target.recording) r.abandon();
                    r.present_deferred = false;
                    r.backend.target.stale = true;
                }
                if (h.window.drawable() and err != error.GpuTimeout) d.noticeError(err);
                h.consecutive_frame_errors +|= 1;
                if (h.window.drawable() and h.consecutive_frame_errors <= 12) {
                    d.c.requestFrame();
                    h.window.scheduleWakeAfterMs(@min(500, 32 * h.consecutive_frame_errors));
                }
                return 0;
            };
            h.consecutive_frame_errors = 0;
            if (builtin.os.tag == .windows and h.window.needsInitialPresent() and !d.c.renderer.?.present_deferred) {
                h.window.showAfterFirstPresent();
                profMark(h.window.frequency, "window.show");
            }
            loop.last_unchanged = mode == .unchanged;
            if (d.c.serial != serial) {
                loop.was_idle = false;
                loop.idle_trimmed = false;
            }
            if (!had_overlay and d.overlay() and d.c.requested) {
                // An action emitted during this frame (e.g. clicking the Settings button)
                // just opened a modal/overlay. Present its first frame immediately instead
                // of sleeping a full vsync period before starting the modal transition.
                h.immediate_followup = true;
            }
            // Keep GPU work on demand so event handling can resume after the
            // first present. The exit path saves all pipelines used this session.
            if (!h.warmed_up and h.frame_start != 0 and d.config.persist) {
                h.warmed_up = true;
                d.warmupSettingsUi();
                d.c.text.fonts.saveFallbackCache(d.io, d.config.dir);
            }
            // A deferred present can retry without consuming pending layout or input.
            if (d.c.serial != serial and d.c.requested) {
                if (!loop.allow_followup) d.c.requested = false;
                loop.allow_followup = false;
            }
        }
        const rate = h.frameRate(d);
        if (rate == 0) {
            loop.was_idle = true;
            loop.last_unchanged = false;
            if (h.sample_seconds == 0 and d.wave == null and loop.idle_trim_at == 0 and d.c.next_wake_at == 0) {
                const needs_gpu_trim = if (d.c.renderer) |r| r.hasTransientMemory() else false;
                if (needs_gpu_trim or !loop.idle_trimmed) {
                    loop.idle_trim_at = kit.platform.now() + @divTrunc(h.window.frequency * 25, 10);
                    h.window.scheduleWakeAfterMs(2500);
                }
            }
        } else {
            loop.idle_trim_at = 0;
        }
        return rate;
    }

    fn run(h: *Host) !void {
        const d = h.desktop.?;
        var loop: Loop = .{};
        // Present Frame 1 immediately on loop entry instead of waiting one refresh period.
        var due = true;
        while (!d.quit) {
            const hz = h.dispatch(&loop, due) catch |err| blk: {
                logGuiError(d.io, d.config.dir, "run.dispatch", err);
                d.notice(@errorName(err));
                h.window.scheduleWakeAfterMs(60);
                break :blk 0;
            };
            if (d.quit) break;
            if (h.immediate_followup) {
                h.immediate_followup = false;
                due = true;
                continue;
            }
            due = h.window.waitRate(hz != 0, hz);
        }
        if (d.worker) |q| {
            // The CLI validator and its settings read-back may release a staged
            // provider/default edit. Flush that write before destroying the worker.
            while (true) {
                const staged = d.catalog.deferred_settings_save;
                q.flushPending();
                const next_ticket = q.next_ticket;
                d.drain() catch |err| {
                    logGuiError(d.io, d.config.dir, "exit.drain", err);
                    break;
                };
                if (!d.catalog.deferred_settings_save) {
                    if (staged) q.flushPending();
                    break;
                }
                if (q.next_ticket == next_ticket) {
                    logGuiError(d.io, d.config.dir, "exit.settings_save", error.SettingsSaveIncomplete);
                    break;
                }
            }
        }
        if (h.bounds_dirty) {
            h.captureWindowBounds(d);
            h.bounds_dirty = false;
            d.prefs_dirty = true;
        }
        d.flush() catch |err| logGuiError(d.io, d.config.dir, "exit.flush", err);
        d.flushBootstrapCache();
        if (d.config.persist) if (d.c.renderer) |r| r.savePipelineCache(std.heap.c_allocator, d.io, d.config.dir);
        if (!h.smoke_mode and d.worker != null) d.shutdownDaemonIfIdle();
    }
    fn sampleFrame(h: *Host) !kit.scene.Mode {
        const mode = try h.frame();
        const start = h.frame_start;
        const r = h.desktop.?.c.renderer.?;
        while (r.present_deferred) {
            const due = h.window.waitRate(true, kit.platform.max_frame_hz);
            h.window.pump();
            if (kit.platform.now() - start > 4 * h.window.frequency or h.desktop.?.quit) return error.PresentTimedOut;
            if (due) {
                h.window.beginFrame(kit.platform.now());
                _ = try r.retryPresent();
            }
        }
        return mode;
    }
    fn measure(h: *Host, label: []const u8, must_hit: bool) !void {
        const d = h.desktop.?;
        var mode = try h.sampleFrame();
        // A tween can first register at its old value. Sample its first
        // submitted visual change, then read the associated query pair.
        for (0..4) |_| {
            if (!must_hit or mode != .unchanged or !d.frameRequested()) break;
            try h.awaitAnimation();
            mode = try h.sampleFrame();
        }
        const r = d.c.renderer.?;
        const ns = r.gpuTime(true);
        std.debug.print("desktop {s} | {s} | {d}x{d} | {s} | GPU {d} ns | blur_passes {d}\n", .{ label, std.mem.sliceTo(&r.stats.adapter_name, 0), d.size.w, d.size.h, if (mode == .hit) "KEPHAL_VK_BACKDROP_HIT" else @tagName(mode), ns, r.stats.blur_passes });
        if (ns == 0 or (must_hit and (mode != .hit or r.stats.blur_passes != 0))) return error.SmokeTelemetryMismatch;
    }
    fn awaitAnimation(h: *Host) !void {
        const d = h.desktop.?;
        while (true) {
            h.window.pump();
            if (h.window.takeTimerFired() and d.c.scheduler.window_visible) d.c.requestFrame();
            const hz = h.frameRate(d);
            if (hz == 0 and d.c.next_wake_at == 0) return error.MissingAnimation;
            if (h.window.waitRate(hz != 0, hz)) return;
        }
    }

    const Samples = struct {
        meter: motion.GpuMeter = .{},
        frames: usize = 0,
        total_gpu: u64 = 0,
        max_gpu: u64 = 0,
        max_ticks: i64 = 0,
        passes: u64 = 0,
        start: i64,
        last: i64,

        fn init(at: i64) Samples {
            return .{ .start = at, .last = at };
        }

        fn record(s: *Samples, h: *Host) !void {
            const r = h.desktop.?.c.renderer.?;
            const ns = r.gpuTime(true);
            if (ns == 0) return error.SmokeTelemetryMismatch;
            const at = kit.platform.now();
            s.meter.record(at, h.window.frequency, ns);
            s.max_ticks = @max(s.max_ticks, at - s.last);
            s.last = at;
            s.frames += 1;
            s.total_gpu += ns;
            s.max_gpu = @max(s.max_gpu, ns);
            s.passes += r.stats.blur_passes;
        }

        fn report(s: *const Samples, h: *Host, label: []const u8) !void {
            if (s.frames == 0) return error.MissingAnimation;
            const freq: f64 = @floatFromInt(h.window.frequency);
            const elapsed = @as(f64, @floatFromInt(kit.platform.now() - s.start)) / freq;
            const fps = @as(f64, @floatFromInt(s.frames)) / elapsed;
            const mean_ns = 1e9 / fps;
            const max_ns = @as(f64, @floatFromInt(s.max_ticks)) * 1e9 / freq;
            const gpu_ms_per_second = @as(f64, @floatFromInt(s.total_gpu)) / elapsed / 1e6;
            std.debug.print("desktop {s} | target {d} Hz | {d} frames | {d:.3} FPS | mean {d:.0} ns/frame | max {d:.0} ns/frame | GPU mean {d} ns/frame | GPU max {d} ns/frame | {d:.4} ms GPU per second | busiest rolling second {d} ns GPU | blur passes {d}\n", .{
                label,                  h.window.refreshRate(), s.frames,          fps,                 mean_ns,  max_ns,
                s.total_gpu / s.frames, s.max_gpu,              gpu_ms_per_second, s.meter.peak_second, s.passes,
            });
        }
    };

    fn measureSpinner(h: *Host) !void {
        const d = h.desktop.?;
        const sample = bench_snapshot ++ ",\"Runs\":[{\"ThreadID\":\"t\",\"State\":\"running\"}]}";
        try d.store.applySnapshot(try app.protocol.parse(app.protocol.Snapshot, d.a, sample), "view");
        _ = try h.sampleFrame();
        for (0..8) |_| {
            try h.awaitAnimation();
            _ = try h.sampleFrame();
        }
        var samples = Samples.init(kit.platform.now());
        while (kit.platform.now() - samples.start < h.sample_seconds * h.window.frequency) {
            try h.awaitAnimation();
            const mode = try h.sampleFrame();
            if (mode == .unchanged) continue;
            if (mode != .hit) return error.MissingComposerCacheHit;
            try samples.record(h);
        }
        try samples.report(h, "sidebar spinner");
        if (samples.passes != 0) return error.SpinnerInvalidatesGlass;
        Host.event(h, .{ .focus_change = false });
        try h.awaitAnimation();
        if (try h.sampleFrame() == .unchanged) return error.MissingAnimation;
        Host.event(h, .{ .focus_change = true });
        const reconcile = bench_snapshot ++ ",\"Runs\":[{\"ThreadID\":\"t\",\"State\":\"needs_reconcile\"}]}";
        try d.store.applySnapshot(try app.protocol.parse(app.protocol.Snapshot, d.a, reconcile), "view");
        try h.checkParked("needs_reconcile", false);
        try d.store.applySnapshot(try app.protocol.parse(app.protocol.Snapshot, d.a, sample), "view");
        try d.store.consumeCompletion(&.{ .allocator = d.a, .outcome = .{ .connection = error.Disconnected } });
        try h.checkParked("disconnected", false);
        try d.store.consumeCompletion(&.{ .allocator = d.a, .outcome = .{ .connection = null } });
        try d.store.applySnapshot(try app.protocol.parse(app.protocol.Snapshot, d.a, bench_snapshot ++ "}"), "view");
        _ = try h.frame();
    }
    fn checkParked(h: *Host, label: []const u8, active_run: bool) !void {
        const d = h.desktop.?;
        if (d.c.scheduler.window_focused and !h.window.drawable()) return error.SmokeWindowOccluded;
        if ((d.store.active_runs.len != 0) != active_run) return error.StaleRun;
        // The injected snapshot follows the same repaint path as a worker completion.
        d.c.requestFrame();
        var loop: Loop = .{ .was_visible = true, .input = h.input_serial };
        for (0..8) |_| {
            const start = kit.platform.now();
            var due = false;
            while (true) {
                const rate = try h.dispatch(&loop, due);
                if (rate == 0 and (!loop.was_visible or d.c.next_wake_at == 0)) break;
                if (kit.platform.now() - start > h.window.frequency * 4) return error.DesktopDidNotSettle;
                due = h.window.waitRate(rate != 0, rate);
            }
            const input = h.input_serial;
            const submissions = d.c.renderer.?.queue_submissions;
            const wall_start = kit.platform.now();
            h.idle_probe.store(false, .release);
            const worker = try std.Thread.spawn(.{}, idleWake, .{h});
            defer worker.join();
            const cpu_start = try kit.platform.threadCpuNs();
            while (!h.idle_probe.load(.acquire)) {
                _ = h.window.wait(false);
                const rate = try h.dispatch(&loop, false);
                if (input != h.input_serial) break;
                if (rate != 0) return error.IdleFrameRequested;
            }
            if (input != h.input_serial) continue;
            if (d.c.renderer.?.queue_submissions != submissions) return error.IdleGpuWork;
            const cpu_ms = @as(f64, @floatFromInt((try kit.platform.threadCpuNs()) - cpu_start)) / 1e6;
            const wall_ms = @as(f64, @floatFromInt(kit.platform.now() - wall_start)) * 1000 / @as(f64, @floatFromInt(h.window.frequency));
            std.debug.print("desktop {s} | {d:.1} ms | 0.0 FPS | UI thread CPU {d:.3} ms | GPU submissions 0\n", .{ label, wall_ms, cpu_ms });
            return;
        }
        return error.NoQuietInterval;
    }
    fn idleWake(h: *Host) void {
        kit.platform.sleepMs(h.idle_ms);
        h.idle_probe.store(true, .release);
        h.window.postWake();
    }
    fn tabCenter(h: *const Host, tab: root.settings.SettingsTab) !kit.platform.Point {
        const c = h.desktop.?.c;
        const id = kit.widgets.childId(root.settings.id("settings.tab"), @backingInt(tab));
        for (c.layout.regions.items) |item| if (item.id == id) return .{
            .x = @intFromFloat((item.rect.x + item.rect.w / 2) * c.scale),
            .y = @intFromFloat((item.rect.y + item.rect.h / 2) * c.scale),
        };
        return error.MissingSettingsTab;
    }
    fn click(h: *Host, pt: kit.platform.Point) void {
        Host.event(h, .{ .pointer_down = .{ .at = pt, .button = .left } });
        Host.event(h, .{ .pointer_up = .{ .at = pt, .button = .left } });
    }
    fn measureSettingsInput(h: *Host) !void {
        const points = [_]kit.platform.Point{ try h.tabCenter(.appearance), try h.tabCenter(.projects) };
        var samples = Samples.init(kit.platform.now());
        var i: usize = 0;
        while (kit.platform.now() - samples.start < h.sample_seconds * h.window.frequency) : (i += 1) {
            const point = points[i % 2];
            Host.event(h, .{ .pointer_move = point });
            if (i % 7 == 0) h.click(point);
            try h.awaitAnimation();
            if (try h.sampleFrame() != .unchanged) try samples.record(h);
        }
        try samples.report(h, "sustained Settings input");
    }
    const bench_snapshot =
        \\{"CutoffSeq":1,"Projects":[{"ID":"p","Name":"Benchmark"}],"Threads":[{"ID":"view","ProjectID":"p","Title":"Finished thread"},{"ID":"t","ProjectID":"p","Title":"Background task"}]
    ;
    fn smoke(h: *Host) !void {
        const d = h.desktop.?;
        // The built-in terminal needs libghostty-vt: the smoke run fails when it does not load.
        try @import("desktop/data.zig").openTerminalLibrary(d);
        std.debug.print("desktop monitor refresh_hz {d}\n", .{h.window.refreshRate()});
        d.store.connected = true;
        try d.store.select("p", "view");
        try d.store.applySnapshot(try app.protocol.parse(app.protocol.Snapshot, d.a, bench_snapshot ++ "}"), "view");
        try h.measure("workbench", false);
        // The spinner sample is a thread row of the sidebar. TUI and terminal mode show sessions, not threads.
        if (d.work.surface.chrome().thread_list) try h.measureSpinner() else std.debug.print("desktop sidebar spinner | skipped: surface {s} has no thread list\n", .{d.work.surface.name()});
        try d.settingsTab(.appearance);
        try h.measure("settings", false);
        // Start the hover measurement from a known position outside the tab.
        Host.event(h, .{ .pointer_move = .{ .x = 0, .y = 0 } });
        _ = try h.frame();
        const settle = kit.platform.now();
        while (d.frameRequested() and kit.platform.now() - settle < h.window.frequency * 4) {
            try h.awaitAnimation();
            _ = try h.frame();
        }
        if (d.frameRequested()) return error.DesktopDidNotSettle;
        const projects = try h.tabCenter(.projects);
        Host.event(h, .{ .pointer_move = projects });
        try h.measure("hover projects", true);
        h.click(projects);
        try h.measure("switch tab", true);
        if (d.modal.tab != .projects) return error.TabDidNotSwitch;
        try h.measureSettingsInput();
        h.window.resize(d.size.w + 64, d.size.h + 36);
        h.window.pump();
        try h.measure("resize", false);
        Host.event(h, .{ .key_down = .{ .code = 27, .scan = 0, .extended = false, .repeated = false, .shift = false, .ctrl = false, .alt = false } });
        try h.measure("dismiss", false);
        if (d.modal.open) return error.ModalStillOpen;
        try h.checkParked("idle", false);
    }
};
var profile_enabled: bool = false;
var profile_t0: i64 = 0;

var profile_freq: i64 = 1;
var first_terminal_output = std.atomic.Value(bool).init(false);

fn profMark(freq: i64, label: []const u8) void {
    if (!profile_enabled) return;
    const ms = @as(f64, @floatFromInt(kit.platform.now() - profile_t0)) * 1000.0 / @as(f64, @floatFromInt(freq));
    std.debug.print("[startup +{d:6.1}ms] {s}\n", .{ ms, label });
}

/// Prints the `terminal.first_output` mark once: the first PTY bytes in terminal mode.
fn markFirstTerminalOutput() void {
    if (first_terminal_output.swap(true, .monotonic)) return;
    profMark(profile_freq, "terminal.first_output");
}

fn desktopConfig(opts: Opts, dir: []const u8, exe: []const u8) root.Config {
    var config: root.Config = .{ .dir = dir, .daemon_exe = exe, .persist = !opts.smoke, .surface = opts.surface };
    // The design's Config.on_first_terminal_output hook. Desktop calls it after the
    // first terminal feed in desktop/data.zig; until that field lands this is a no-op.
    if (comptime @hasField(root.Config, "on_first_terminal_output")) {
        if (profile_enabled) config.on_first_terminal_output = markFirstTerminalOutput;
    }
    return config;
}

/// Queues the bootstrap RPCs before the window opens. Terminal mode shows no
/// provider state, so it sends no probe before its first prompt (design decision f).
fn submitEarly(w: *app.worker.AsyncWorker, surface: root.wb.Surface, snap_body: []const u8) ?u64 {
    const ticket = w.submit("snapshot", "", snap_body, 10000) catch null;
    _ = w.submit("ping", "", "null", 3000) catch {};
    _ = w.submit("settings.get", "", "null", 5000) catch {};
    if (surface != .terminal) _ = w.submit("probe", "", "{\"CachedOnly\":true}", 20000) catch {};
    return ticket;
}

fn initialWindowFromPrefs(saved: app.prefs.Prefs, system_dark: bool) kit.platform.InitialWindow {
    var initial_win: kit.platform.InitialWindow = .{};
    if ((saved.WindowCustomSize or (saved.WindowWidth > 0 and saved.WindowHeight > 0)) and
        saved.WindowWidth > 0 and saved.WindowHeight > 0)
    {
        initial_win.width = @intCast(std.math.clamp(saved.WindowWidth, 740, 16384));
        initial_win.height = @intCast(std.math.clamp(saved.WindowHeight, 560, 16384));
    }
    if (saved.WindowX) |x| if (saved.WindowY) |y| {
        initial_win.x = x;
        initial_win.y = y;
    };
    if (saved.WindowDPI) |dpi| {
        if (dpi >= 48 and dpi <= 960) initial_win.dpi = @intCast(dpi);
    }
    initial_win.maximized = saved.WindowMaximized;
    if (std.mem.eql(u8, saved.Appearance, "dark")) {
        initial_win.dark = true;
    } else if (std.mem.eql(u8, saved.Appearance, "light")) {
        initial_win.dark = false;
    } else {
        initial_win.dark = system_dark;
    }
    return initial_win;
}

pub fn main(init: std.process.Init) !void {
    profile_enabled = init.environ_map.get("KEPHAL_PROFILE_STARTUP") != null;
    profile_t0 = kit.platform.now();
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const opts = Opts.parse(args[1..]) catch |err| {
        std.debug.print("kephal-gui: {s}\n" ++ Opts.usage, .{@errorName(err)});
        return err;
    };
    const self_exe = try std.process.executablePathAlloc(init.io, a);
    const dev_channel = app.daemon.devChannel(init.environ_map.*, self_exe);
    const dir = if (opts.dir) |override| try std.fs.path.resolveAlloc(a, &.{ try std.process.currentPathAlloc(init.io, a), override }) else try app.daemon.channelDataDir(a, init.io, init.environ_map.*, dev_channel);
    const exe_suffix = comptime builtin.target.exeFileExt();
    const daemon_name = if (dev_channel) "kephal-dev" ++ exe_suffix else "kephal" ++ exe_suffix;
    const exe = opts.exe orelse try std.fs.path.join(a, &.{ std.fs.path.dirname(self_exe) orelse ".", daemon_name });
    var host: Host = .{ .smoke_mode = opts.smoke };
    if (opts.smoke) if (init.environ_map.get("KEPHAL_SMOKE_SECONDS")) |raw| {
        const seconds = std.math.clamp(try std.fmt.parseInt(u32, raw, 10), 1, 120);
        host.sample_seconds = seconds;
        host.idle_ms = seconds * 1000;
    };
    var thread_init = kit.platform.initThread();
    defer thread_init.deinit();

    // Load saved layout prefs BEFORE window.open so:
    // 1) We open the OS window directly at its final bounds & theme background color
    //    (saving ~64ms post-open resize/move + zero blank-window flash).
    // 2) We immediately overlap daemon IPC (snapshot/settings/probe) with AppKit/OS
    //    window creation (~150ms) so live data is ALREADY in RAM before Frame 1.
    var initial_win: kit.platform.InitialWindow = .{};
    var saved_thread: []const u8 = "";
    var saved_prefs: ?std.json.Parsed(app.prefs.Prefs) = null;
    defer if (saved_prefs) |sp| sp.deinit();
    if (opts.smoke) {
        initial_win.width = 1440;
        initial_win.height = 900;
    } else if (app.prefs.load(a, init.io, dir)) |saved| {
        saved_prefs = saved;
        saved_thread = saved.value.Thread;
        initial_win = initialWindowFromPrefs(saved.value, kit.platform.systemPrefersDark());
    } else |err| {
        logGuiError(init.io, dir, "startup.prefs_load", err);
    }

    var early_worker: ?*app.worker.AsyncWorker = null;
    var early_snapshot_ticket: ?u64 = null;
    errdefer if (early_worker) |w| w.destroy();
    if (!opts.smoke and !opts.offline) {
        if (app.worker.AsyncWorker.create(std.heap.c_allocator, .{ .io = init.io, .data_dir = dir }, 0, Host.earlyWake, &host)) |w| {
            early_worker = w;
            // Pre-enqueue the home-screen bootstrap RPCs right now so they complete
            // in parallel while the OS creates the window and Vulkan initializes.
            const snap_body = std.json.Stringify.valueAlloc(a, app.protocol.ThreadParams{ .ThreadID = saved_thread }, .{ .emit_null_optional_fields = false }) catch "{\"ThreadID\":\"\"}";
            const launch = root.startSurface(opts.surface, if (saved_prefs) |sp| sp.value else .{});
            early_snapshot_ticket = submitEarly(w, launch, snap_body);
        } else |_| {}
    }

    // Load persisted Vulkan pipeline cache (if present) so cold shader compilation is skipped.
    var pipeline_cache_bytes: ?[]u8 = null;
    defer if (pipeline_cache_bytes) |b| std.heap.c_allocator.free(b);
    if (!opts.smoke) {
        if (std.fs.path.join(a, &.{ dir, "vk-pipeline-cache.bin" })) |cache_path| {
            pipeline_cache_bytes = std.Io.Dir.cwd().readFileAlloc(init.io, cache_path, std.heap.c_allocator, .limited(32 << 20)) catch null;
        } else |_| {}
    }

    initial_win.defer_show = builtin.os.tag == .windows and !opts.smoke;
    host.window.openConfigured(&host, Host.event, opts.smoke, initial_win) catch |err| {
        logGuiError(init.io, dir, "startup.window_open", err);
        return err;
    };
    defer {
        host.wake_ready.store(false, .release);
        host.window.close();
    }
    profile_freq = host.window.frequency;
    profMark(host.window.frequency, "window.openConfigured");
    const size = host.window.size();
    const renderer = kit.vk_renderer.Renderer.openWithCache(host.window.surface(), size.w, size.h, kit.scene.number(host.window.dpi) / 96, pipeline_cache_bytes) catch |err| {
        logGuiError(init.io, dir, "startup.renderer_open", err);
        return err;
    };
    defer renderer.close();
    // The Vulkan backends can retain individual swapchain images. Metal
    // drawables are reacquired with an undefined layout on every frame.
    renderer.direct_window = builtin.os.tag == .windows or builtin.os.tag == .linux;
    profMark(host.window.frequency, "Renderer.open");
    if (opts.smoke) if (init.environ_map.get("KEPHAL_SMOKE_PRESENT_MODE")) |value| {
        renderer.backend.target.mailbox = std.mem.eql(u8, value, "MAILBOX");
        renderer.backend.target.stale = true;
    };
    var d = root.Desktop.init(std.heap.c_allocator, init.io, desktopConfig(opts, dir, exe), renderer) catch |err| {
        logGuiError(init.io, dir, "startup.desktop_init", err);
        return err;
    };
    defer d.deinit();
    profMark(host.window.frequency, "Desktop.init");
    d.bind(&host.window);
    if (!opts.smoke) {
        d.c.scheduler.window_focused = host.window.focused();
        d.c.scheduler.window_visible = host.window.drawable();
        d.notifications.window_focused = d.c.scheduler.window_focused;
    }
    host.desktop = &d;
    defer host.desktop = null;
    if (opts.smoke) return host.smoke();
    if (!opts.offline) {
        if (early_worker) |w| {
            early_worker = null;
            d.attachEarlyWorker(w, early_snapshot_ticket) catch |err| {
                logGuiError(init.io, dir, "startup.attach_worker", err);
                d.notice(@errorName(err));
            };
        } else {
            d.connect() catch |err| {
                logGuiError(init.io, dir, "startup.connect", err);
                d.notice(@errorName(err));
            };
        }
        host.wake_ready.store(true, .release);
        // Drain any early RPC results that already completed during window.open + Renderer.open
        // so Frame 1 renders live daemon state immediately.
        d.drain() catch |err| {
            logGuiError(init.io, dir, "startup.drain", err);
            d.notice(@errorName(err));
        };
    } else {
        host.wake_ready.store(true, .release);
    }
    profMark(host.window.frequency, "Desktop.connect+drain");
    host.run() catch |err| {
        logGuiError(init.io, dir, "run", err);
        return err;
    };
}
test "desktop flags validate missing paths and support offline mode" {
    const opts = try Opts.parse(&.{ "--data-dir", "custom", "--daemon-exe", "daemon", "--no-daemon" });
    try std.testing.expectEqualStrings("custom", opts.dir.?);
    try std.testing.expect(opts.offline);
    try std.testing.expectError(error.MissingFlagValue, Opts.parse(&.{ "--daemon-exe", "--no-daemon" }));
}

test "kephal-gui --mode maps to the window surface, and a bad or missing value is an error" {
    const t = std.testing;
    const Surface = root.wb.Surface;
    try t.expectEqual(@as(?Surface, .desktop), (try Opts.parse(&.{ "--mode", "desktop" })).surface);
    try t.expectEqual(@as(?Surface, .cli), (try Opts.parse(&.{ "--mode", "tui" })).surface);
    try t.expectEqual(@as(?Surface, .terminal), (try Opts.parse(&.{ "--mode", "terminal" })).surface);
    try t.expectEqual(@as(?Surface, null), (try Opts.parse(&.{})).surface);
    try t.expectError(error.UnknownMode, Opts.parse(&.{ "--mode", "x" }));
    try t.expectError(error.UnknownMode, Opts.parse(&.{ "--mode", "cli" }));
    try t.expectError(error.MissingFlagValue, Opts.parse(&.{"--mode"}));
    try t.expectError(error.MissingFlagValue, Opts.parse(&.{ "--mode", "--no-daemon" }));
}

test "kephal-gui --mode wins over the saved surface for this window and is never saved" {
    const t = std.testing;
    const Case = struct { mode: []const u8, saved: []const u8, want: root.wb.Surface };
    for ([_]Case{
        .{ .mode = "terminal", .saved = "desktop", .want = .terminal },
        .{ .mode = "tui", .saved = "terminal", .want = .cli },
        .{ .mode = "desktop", .saved = "tui", .want = .desktop },
    }) |case| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const json = try std.fmt.allocPrint(t.allocator, "{{\"Surface\":\"{s}\"}}", .{case.saved});
        defer t.allocator.free(json);
        try tmp.dir.writeFile(t.io, .{ .sub_path = "layout.json", .data = json });
        const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
        defer t.allocator.free(path);
        {
            var d = try root.Desktop.init(t.allocator, t.io, desktopConfig(try Opts.parse(&.{ "--mode", case.mode }), path, ""), null);
            defer d.deinit();
            try t.expectEqual(case.want, d.work.surface);
            d.changed();
            try d.flush();
        }
        const saved = try app.prefs.load(t.allocator, t.io, path);
        defer saved.deinit();
        try t.expectEqualStrings(case.saved, saved.value.Surface);
    }
}

test "the early worker sends no probe before a terminal window opens" {
    const t = std.testing;
    for ([_]root.wb.Surface{ .desktop, .cli, .terminal }) |surface| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
        defer t.allocator.free(path);
        const w = try app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .data_dir = path, .io = t.io }, null, null);
        defer w.destroy();
        _ = submitEarly(w, surface, "{}");
        w.flushPending();
        var methods: usize = 0;
        var probes: usize = 0;
        while (w.take()) |req| {
            defer req.deinit();
            methods += 1;
            if (std.mem.eql(u8, req.method, "probe")) probes += 1;
        }
        try t.expectEqual(@as(usize, if (surface == .terminal) 3 else 4), methods);
        try t.expectEqual(@as(usize, @intFromBool(surface != .terminal)), probes);
    }
}

test "terminal.first_output mark latches after the first call" {
    first_terminal_output.store(false, .monotonic);
    defer first_terminal_output.store(false, .monotonic);
    markFirstTerminalOutput();
    try std.testing.expect(first_terminal_output.load(.monotonic));
    markFirstTerminalOutput();
}
test "embedded theme wave SPIR-V and uniform buffer interface" {
    try std.testing.expectEqual(@as(u32, 0x07230203), std.mem.readInt(u32, kit.vk_renderer.theme_wave_shader[0..4], .little));
    try std.testing.expectEqual(@as(usize, 272), @sizeOf(kit.scene.WaveUniforms));
    _ = root;
}
test "initialWindowFromPrefs restores saved bounds, negative multi-monitor coords, DPI, and maximized state" {
    const saved = app.prefs.Prefs{
        .WindowWidth = 3546,
        .WindowHeight = 2298,
        .WindowX = -3718,
        .WindowY = 186,
        .WindowDPI = 192,
        .WindowMaximized = true,
        .WindowCustomSize = true,
        .Appearance = "dark",
    };
    const init_win = initialWindowFromPrefs(saved, false);
    try std.testing.expectEqual(@as(?u32, 3546), init_win.width);
    try std.testing.expectEqual(@as(?u32, 2298), init_win.height);
    try std.testing.expectEqual(@as(?i32, -3718), init_win.x);
    try std.testing.expectEqual(@as(?i32, 186), init_win.y);
    try std.testing.expectEqual(@as(?u32, 192), init_win.dpi);
    try std.testing.expect(init_win.maximized);
    try std.testing.expectEqual(@as(?bool, true), init_win.dark);

    // Positive dimensions without explicit WindowCustomSize or WindowDPI still restore cleanly.
    const legacy = app.prefs.Prefs{
        .WindowWidth = 1400,
        .WindowHeight = 900,
        .WindowX = 0,
        .WindowY = 40,
        .WindowCustomSize = false,
        .Appearance = "system",
    };
    const legacy_win = initialWindowFromPrefs(legacy, true);
    try std.testing.expectEqual(@as(?u32, 1400), legacy_win.width);
    try std.testing.expectEqual(@as(?u32, 900), legacy_win.height);
    try std.testing.expectEqual(@as(?i32, 0), legacy_win.x);
    try std.testing.expectEqual(@as(?i32, 40), legacy_win.y);
    try std.testing.expectEqual(@as(?u32, null), legacy_win.dpi);
    try std.testing.expectEqual(@as(?bool, true), legacy_win.dark);
}

test "Windows wheel frames with changing glass present directly and restore the canvas on pause" {
    if (builtin.os.tag != .windows) return;
    const a = std.testing.allocator;
    var host: Host = .{ .smoke_mode = true };
    try host.window.openConfigured(&host, Host.event, true, .{ .width = 960, .height = 600, .defer_show = true });
    defer host.window.close();
    const size = host.window.size();
    const r = try kit.vk_renderer.Renderer.open(host.window.surface(), size.w, size.h, 1);
    defer r.close();
    r.direct_window = true;
    var cache = kit.scene.Cache{ .allocator = a };
    defer cache.deinit();
    const stride: usize = size.w * 4;
    const pixels = try a.alloc(u8, stride * size.h);
    defer a.free(pixels);
    const reference = try a.alloc(u8, pixels.len);
    defer a.free(reference);
    var direct: usize = 0;
    for (0..40) |j| {
        host.window.pump();
        var s = kit.scene.Scene.init(a, size.w, size.h, .{ 0.94, 0.95, 0.93, 1 });
        defer s.deinit();
        try s.box(.{ 12, 12, 912, 562 }, 10, .{ 0.4, 0.1, 0.6, 0.2 });
        const moving = j != 0 and j != 19 and j != 39;
        if (moving) s.scroll_base = s.items.items.len;
        for (0..14) |row| {
            const y = 30 + kit.scene.number(row) * 36 - kit.scene.number(j % 9) * 3.125;
            try s.box(.{ 180, y, if ((j + row) % 3 == 0) 60 else 194, 16 }, 2, .{ 0.2, 0.3, 0.4, 0.83 });
        }
        try s.backdropGlass(.{ 136, 393, 662, 132 }, 14, kit.theme.palette(.spring_missive, false), 1);
        try s.box(.{ 735, 464, 32, 32 }, 16, .{ 0.1, 0.2, 0.4, 0.5 });
        _ = try s.render(r, &cache, true);
        const start = kit.platform.now();
        while (r.present_deferred) {
            if (kit.platform.now() - start > host.window.frequency * 2) return error.PresentTimedOut;
            _ = try r.retryPresent();
        }
        if (r.pending_count != 0 or (@hasField(kit.vk_renderer.Renderer, "swapchain") and moving and r.prev_dirty_count > 0)) {
            try std.testing.expect(moving);
            try std.testing.expect(r.stats.blur_passes > 0 and r.stats.blur_passes <= 2);
            direct += 1;
        }
        if (j == 13 or !moving) {
            _ = try s.render(r, &cache, false);
            try std.testing.expectEqual(0, r.pending_count);
            try r.readback(pixels, stride);
            try r.begin();
            try s.renderWhole(r, false);
            try r.readback(reference, stride);
            try kit.scene.expectGlassPixels(reference, pixels, stride, .{ 136, 393, 662, 132 });
        }
        if (j == 19) r.backend.target.stale = true;
    }
    try std.testing.expect(direct > 0);
}

test "a moving context menu can present over a partially stale backdrop and close cleanly" {
    if (builtin.os.tag != .windows) return;
    const a = std.testing.allocator;
    var host: Host = .{ .smoke_mode = true };
    try host.window.openConfigured(&host, Host.event, true, .{ .width = 800, .height = 520, .defer_show = true });
    defer host.window.close();
    const size = host.window.size();
    const r = try kit.vk_renderer.Renderer.open(host.window.surface(), size.w, size.h, 1);
    defer r.close();
    r.direct_window = true;
    var cache = kit.scene.Cache{ .allocator = a };
    defer cache.deinit();
    const stride: usize = size.w * 4;
    const pixels = try a.alloc(u8, stride * size.h);
    defer a.free(pixels);
    const reference = try a.alloc(u8, pixels.len);
    defer a.free(reference);
    const palette = kit.theme.palette(.spring_missive, false);
    const glass = kit.theme.regularGlass(palette, 150, 1, .{ 0.8, 0.9, 1, 0.6 }, 0.5, @splat(0));
    const whole = try kit.vk_renderer.Renderer.open(null, size.w, size.h, 1);
    defer whole.close();
    var presented = false;
    for (0..32) |i| {
        host.window.pump();
        var s = kit.scene.Scene.init(a, size.w, size.h, .{ 0.9, 0.9, 0.9, 1 });
        defer s.deinit();
        try s.box(.{ 20, 60, 140, 26 }, 9, .{ 0.2, 0.8, 0.3, 0.6 });
        // A distant hover disappears just as the menu opens. It should
        // never force the animated menu back through the whole canvas.
        if (i == 0) try s.box(.{ 640, 22, 80, 28 }, 8, .{ 0.3, 0.5, 0.2, 1 });
        try s.backdropGlass(.{ 204, 380, 480, 89 }, 14, palette, 1);
        if (i < 31) {
            var menu = kit.scene.Scene.init(a, size.w, size.h, s.clear);
            defer menu.deinit();
            try menu.menuGlass(.{ 54, 65, 150, 230 }, 12, glass, 6);
            try menu.box(.{ 60, 80, 130, 24 }, 6, .{ 0.1, 0.3, 0.6, 0.3 });
            const p = kit.scene.number(i + 1) / 31;
            const scale = 0.94 + 0.06 * p;
            menu.applyPoseAndOpacity(0, 0, 0, (p - 1) * 6, scale, scale, 54, 65, p);
            try s.appendScene(&menu);
        }
        _ = try s.render(r, &cache, true);
        const start = kit.platform.now();
        while (r.present_deferred) {
            if (kit.platform.now() - start > host.window.frequency * 2) return error.PresentTimedOut;
            _ = try r.retryPresent();
        }
        if ((r.pending_count != 0 or (@hasField(kit.vk_renderer.Renderer, "swapchain") and r.prev_dirty_count > 0)) and !r.valid_backdrop) presented = true;
        if (i > 1 and i < 31) try std.testing.expectEqual(0, r.stats.blur_passes);
        if (i >= 30) {
            _ = try s.render(r, &cache, false);
            try r.readback(pixels, stride);
            try whole.begin();
            try s.renderWhole(whole, false);
            try whole.readback(reference, stride);
            try std.testing.expectEqualSlices(u8, reference, pixels);
        }
    }
    try std.testing.expect(presented);
}

test "Windows session animation presents directly and repairs the retained surface on handoff" {
    if (builtin.os.tag != .windows) return;
    const a = std.testing.allocator;
    var host: Host = .{ .smoke_mode = true };
    try host.window.openConfigured(&host, Host.event, true, .{ .width = 720, .height = 512 });
    defer host.window.close();
    const size = host.window.size();
    const r = try kit.vk_renderer.Renderer.open(host.window.surface(), size.w, size.h, 1);
    defer r.close();
    r.direct_window = true;
    var cache = kit.scene.Cache{ .allocator = a };
    defer cache.deinit();
    const stride: usize = size.w * 4;
    const pixels = try a.alloc(u8, stride * size.h);
    defer a.free(pixels);
    const reference = try a.alloc(u8, pixels.len);
    defer a.free(reference);
    var direct: usize = 0;
    for (0..40) |j| {
        host.window.pump();
        var s = kit.scene.Scene.init(a, size.w, size.h, .{ 0.2, 0.1, 0.4, 1 });
        defer s.deinit();
        try s.box(.{ 10, 10, 640, 430 }, 13, .{ 0.9, 0.7, 0.6, 0.95 });
        const moving = j > 0 and j != 20 and j != 39;
        if (moving) s.moving_column = .{ .first = 1, .right = 180 };
        const dy = kit.scene.number(j % 12) * 0.625;
        try s.box(.{ 30, 45 + dy, 125, 40 }, 9, .{ 0.25, 0.7, 0.3, 0.8 });
        try s.box(.{ 190, 24, 425, 390 }, 12, .{ 0.4, 0.2, 0.7, 0.5 });
        if (moving) s.scroll_base = s.items.items.len;
        try s.box(.{ 220, 30 + dy, 362, 328 }, 15, .{ 0.2, 0.3, 0.9, 0.25 + dy / 15 });
        _ = try s.render(r, &cache, true);
        const start = kit.platform.now();
        while (r.present_deferred) {
            if (kit.platform.now() - start > host.window.frequency * 2) return error.PresentTimedOut;
            _ = try r.retryPresent();
        }
        if (r.pending_count != 0 or (@hasField(kit.vk_renderer.Renderer, "swapchain") and moving and r.prev_dirty_count > 0)) {
            try std.testing.expect(moving);
            if (!@hasField(kit.vk_renderer.Renderer, "swapchain")) try std.testing.expectEqual(0, r.copy_regions.items.len);
            direct += 1;
        }
        if (j == 15 or j == 20 or j == 39) {
            // An offscreen request can also arrive halfway through a reveal.
            if (j == 15) _ = try s.render(r, &cache, false);
            try std.testing.expectEqual(0, r.pending_count);
            try r.readback(pixels, stride);
            try r.begin();
            try s.renderWhole(r, false);
            try r.readback(reference, stride);
            try std.testing.expectEqualSlices(u8, reference, pixels);
        }
        if (j == 20) r.backend.target.stale = true;
    }
    try std.testing.expect(direct > 0);
}

test "Windows session animation with live composer glass presents directly and matches whole" {
    if (builtin.os.tag != .windows) return;
    const a = std.testing.allocator;
    var host: Host = .{ .smoke_mode = true };
    try host.window.openConfigured(&host, Host.event, true, .{ .width = 720, .height = 512 });
    defer host.window.close();
    const size = host.window.size();
    const r = try kit.vk_renderer.Renderer.open(host.window.surface(), size.w, size.h, 1);
    defer r.close();
    r.direct_window = true;
    var cache = kit.scene.Cache{ .allocator = a };
    defer cache.deinit();
    const stride: usize = size.w * 4;
    const pixels = try a.alloc(u8, stride * size.h);
    defer a.free(pixels);
    const reference = try a.alloc(u8, pixels.len);
    defer a.free(reference);
    var direct: usize = 0;
    for (0..24) |j| {
        host.window.pump();
        var s = kit.scene.Scene.init(a, size.w, size.h, .{ 0.2, 0.1, 0.4, 1 });
        defer s.deinit();
        try s.box(.{ 10, 10, 640, 460 }, 13, .{ 0.9, 0.7, 0.6, 0.95 });
        const moving = j > 0 and j != 23;
        if (moving) s.moving_column = .{ .first = 1, .right = 180 };
        const dy = kit.scene.number(j % 12) * 0.75;
        try s.box(.{ 30, 45 + dy, 125, 40 }, 9, .{ 0.25, 0.7, 0.3, 0.8 });
        try s.box(.{ 190, 24, 425, 420 }, 12, .{ 0.4, 0.2, 0.7, 0.5 });
        if (moving) s.scroll_base = s.items.items.len;
        try s.box(.{ 220, 30 + dy, 362, 340 }, 15, .{ 0.2, 0.3, 0.9, 0.25 + dy / 15 });
        // Stationary liquid glass composer lens overlapping the bottom of the revealing chat.
        try s.backdropGlass(.{ 220, 340, 362, 92 }, 18, kit.theme.palette(.spring_missive, false), 1);
        _ = try s.render(r, &cache, true);
        const start = kit.platform.now();
        while (r.present_deferred) {
            if (kit.platform.now() - start > host.window.frequency * 2) return error.PresentTimedOut;
            _ = try r.retryPresent();
        }
        if (r.pending_count != 0 or (@hasField(kit.vk_renderer.Renderer, "swapchain") and moving and r.prev_dirty_count > 0)) {
            try std.testing.expect(moving);
            direct += 1;
        }
        if (j == 12 or j == 23) {
            if (j == 12) _ = try s.render(r, &cache, false);
            try std.testing.expectEqual(0, r.pending_count);
            try r.readback(pixels, stride);
            try r.begin();
            try s.renderWhole(r, false);
            try r.readback(reference, stride);
            try kit.scene.expectGlassPixels(reference, pixels, stride, .{ 220, 340, 362, 92 });
        }
    }
    try std.testing.expect(direct > 0);
}

test "minimize then maximize recovers cleanly without spinning or freezing" {
    if (builtin.os.tag != .windows) return;
    var host: Host = .{ .smoke_mode = false };
    try host.window.openConfigured(&host, Host.event, false, .{ .width = 960, .height = 640 });
    defer {
        host.wake_ready.store(false, .release);
        host.window.close();
    }
    host.window.bringToFront();
    const sz0 = host.window.size();
    const renderer = try kit.vk_renderer.Renderer.openWithCache(host.window.surface(), sz0.w, sz0.h, kit.scene.number(host.window.dpi) / 96, null);
    defer renderer.close();
    var d = try root.Desktop.init(std.heap.c_allocator, std.testing.io, .{ .persist = false }, renderer);
    defer d.deinit();
    d.bind(&host.window);
    host.desktop = &d;
    defer host.desktop = null;
    host.wake_ready.store(true, .release);

    // Inject a live snapshot with an active running thread so animationRate() != 0.
    d.store.connected = true;
    try d.store.select("p", "view");
    const sample = Host.bench_snapshot ++ ",\"Runs\":[{\"ThreadID\":\"t\",\"State\":\"running\"}]}";
    try d.store.applySnapshot(try app.protocol.parse(app.protocol.Snapshot, d.a, sample), "view");

    var loop: Host.Loop = .{};
    var due = true;
    for (0..3) |_| {
        const hz = try host.dispatch(&loop, due);
        due = host.window.waitRate(hz != 0, hz);
    }
    try std.testing.expect(loop.was_visible);

    // 1. Normal -> Minimize: rendering must pause at 0 Hz.
    host.window.caption(.minimize);
    kit.platform.sleepMs(100);
    const hz_min = try host.dispatch(&loop, false);
    try std.testing.expectEqual(@as(u32, 0), hz_min);
    try std.testing.expect(!loop.was_visible);

    // 2. Minimized -> Maximize: must become visible immediately and continue rendering frames.
    host.window.caption(.maximize);
    kit.platform.sleepMs(100);
    const sub_before_max = renderer.queue_submissions;
    const ser_before_max = d.c.serial;
    due = false;
    for (0..24) |_| {
        const hz = try host.dispatch(&loop, due);
        try std.testing.expect(loop.was_visible);
        try std.testing.expect(hz > 0);
        if (renderer.queue_submissions >= sub_before_max + 3 and d.c.serial >= ser_before_max + 3) break;
        due = host.window.waitRate(true, hz);
    }
    try std.testing.expect(d.c.serial >= ser_before_max + 3);
    try std.testing.expect(renderer.queue_submissions >= sub_before_max + 3);
    try std.testing.expect(!renderer.present_deferred);

    // 3. Maximized -> Minimize -> Restore back to maximized (same size): must force a fresh present and keep accepting input.
    host.window.caption(.minimize);
    kit.platform.sleepMs(100);
    try std.testing.expectEqual(@as(u32, 0), try host.dispatch(&loop, false));
    try std.testing.expect(!loop.was_visible);

    host.window.bringToFront();
    kit.platform.sleepMs(100);
    const sub_before_rst = renderer.queue_submissions;
    due = false;
    for (0..24) |_| {
        const hz = try host.dispatch(&loop, due);
        try std.testing.expect(loop.was_visible);
        try std.testing.expect(hz > 0);
        if (renderer.queue_submissions >= sub_before_rst + 3) break;
        due = host.window.waitRate(true, hz);
    }
    try std.testing.expect(renderer.queue_submissions >= sub_before_rst + 3);
    try std.testing.expect(!renderer.present_deferred);

    // 4. Subsequent input must process cleanly (not dropped with vis=false).
    const ser_before_move = d.c.serial;
    Host.event(&host, .{ .pointer_move = .{ .x = 200, .y = 200 } });
    _ = try host.dispatch(&loop, true);
    try std.testing.expect(loop.was_visible);
    try std.testing.expect(d.c.serial > ser_before_move);
}
