const std = @import("std");
const builtin = @import("builtin");
const kit = @import("ui");
const app = @import("app");
const root = @import("desktop/desktop.zig");
const motion = @import("core").motion;
const Window = kit.platform.Window;

// Darwin materializes Zig's 256 KiB alternate signal stack as thread-local
// storage on every worker. Keep it when Zig installs its crash handler.
pub const std_options: std.Options = if (builtin.os.tag == .macos and !std.debug.default_enable_segfault_handler)
    .{ .signal_stack_size = null }
else
    .{};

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

const replay_scroll = !builtin.is_test and @import("scroll_options").steps != 0;
const Host = struct {
    replay: if (replay_scroll) @import("memory_scroll.zig").Replay else void = undefined,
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
    deferred_present_retries: u32 = 0,
    bounds_dirty: bool = false,
    bounds_dirty_at: i64 = 0,
    needs_unfocused_paint: bool = false,
    last_insets_left: f32 = -1,
    profile_frames: u32 = 0,
    profiled_history: bool = false,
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
        // Rebuild the surface on the main loop after display reconfiguration.
        if (h.window.hasSurfaceInvalidated()) {
            d.c.requestFrame();
            h.window.postWake();
            return;
        }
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
    fn event(ptr: *anyopaque, input: kit.platform.Event) void {
        const host: *Host = @ptrCast(@alignCast(ptr));
        const d = host.desktop orelse return;
        if (builtin.os.tag == .macos and input == .scroll and !input.scroll.ended) {
            const scroll = input.scroll;
            // NSEventPhaseMayBegin carries no movement. Keep hover, focus,
            // animation state and the frame scheduler untouched.
            if (scroll.dx == 0 and scroll.dy == 0) return;
        }
        const ev: kit.platform.Event = if (builtin.os.tag == .macos and input == .key_down and
            input.key_down.code == 'W' and input.key_down.super and !input.key_down.ctrl and
            !input.key_down.alt and !input.key_down.shift and !d.browserOwnsKeyboard())
            .close_requested
        else
            input;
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
        if (replay_scroll) if (h.replay.next(h.desktop.?, kit.platform.now())) |ev| event(h, ev);
        h.in_frame = true;
        defer h.in_frame = false;
        const d = h.desktop.?;
        const size = h.window.size();
        h.frame_start = kit.platform.now();
        h.window.beginFrame(h.frame_start);
        const now = @as(f64, @floatFromInt(h.frame_start)) / @as(f64, @floatFromInt(h.window.frequency));
        const renderer = d.c.renderer.?;
        const scale = kit.scene.number(h.window.dpi) / 96;
        if (renderer.present_deferred) {
            if (size.w != d.size.w or size.h != d.size.h or scale != d.dpi_scale) {
                renderer.present_deferred = false;
                renderer.backend.target.stale = true;
                h.deferred_present_retries = 0;
            } else {
                const presented = try renderer.retryPresent();
                if (!presented) {
                    // Never starve pending UI clicks/keys or spin indefinitely on
                    // a busy swapchain (e.g. after unplugging/switching a display).
                    h.deferred_present_retries +|= 1;
                    if (d.c.events.items.len == 0 and h.deferred_present_retries < 3) {
                        return .unchanged;
                    }
                    renderer.present_deferred = false;
                    renderer.backend.target.stale = true;
                    h.deferred_present_retries = 0;
                } else {
                    h.deferred_present_retries = 0;
                    if (!d.frameRequested() and d.c.events.items.len == 0) return .unchanged;
                }
            }
        }
        const mode = try d.frame(size.w, size.h, scale, now, true);
        if (replay_scroll) try h.replay.after(d, kit.platform.now());
        if (builtin.os.tag == .macos) renderer.recycleFrameSurfaces();
        if (profile_enabled and !h.profiled_history) {
            if (d.store.history_cache) |cache| {
                h.profiled_history = true;
                const ms = @as(f64, @floatFromInt(kit.platform.now() - profile_t0)) * 1000.0 / @as(f64, @floatFromInt(h.window.frequency));
                std.debug.print("[startup +{d:6.1}ms] complete history rows={d} live={d} transport={s}\n", .{
                    ms, cache.count + d.store.timeline.len, d.store.timeline.len, if (cache.index != null) "whole" else "compact",
                });
            }
        }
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

    fn frameRateRange(h: *const Host, d: *const root.Desktop) motion.FrameRateRange {
        const cap = @min(h.window.refreshRate(), kit.platform.max_frame_hz);
        if (d.c.renderer.?.present_deferred or d.needsWaveFrame()) {
            return motion.FrameRateRange.interactive(cap);
        }
        var range = d.c.animationRateRange().clamp(cap);
        if (d.c.requested) range = range.merge(motion.FrameRateRange.interactive(cap));
        return range;
    }

    fn frameRate(h: *const Host, d: *const root.Desktop) u32 {
        return h.frameRateRange(d).preferred;
    }

    const Loop = struct {
        allow_followup: bool = true,
        was_visible: bool = false,
        was_idle: bool = true,
        last_unchanged: bool = false,
        input: u64 = 0,
        trim: IdleTrim = .{},
        arbiter: motion.ProMotionArbiter = .{},
    };

    // One wake per settled frame sequence. Some compositor surfaces must
    // remain live while visible, so their presence cannot re-arm this timer.
    const IdleTrim = struct {
        dirty: bool = false,
        deadline: i64 = 0,
        const delay_ms = 2500;

        fn arm(t: *IdleTrim, now: i64, frequency: i64) bool {
            if (!t.dirty or t.deadline != 0) return false;
            t.deadline = now + @divTrunc(frequency * delay_ms, 1000);
            return true;
        }

        fn take(t: *IdleTrim, now: i64) bool {
            if (t.deadline == 0 or now < t.deadline) return false;
            t.* = .{};
            return true;
        }
    };

    fn dispatch(h: *Host, loop: *Loop, frame_due: bool) !u32 {
        return (try h.dispatchRange(loop, frame_due)).preferred;
    }

    fn dispatchRange(h: *Host, loop: *Loop, frame_due: bool) !motion.FrameRateRange {
        const d = h.desktop.?;
        // On Frame 1 bootstrap, render and submit before the first OS event pump
        // (macOS AppKit's initial pump/updateWindows flushes WindowServer for ~60ms).
        if (h.frame_start != 0) h.window.pump();
        if (d.quit) return .idle;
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
        const waiting_for_timeline = d.store.timeline_pending;
        if (d.awakened or d.store.refresh_snapshot or d.store.refresh_nav_markers or (d.pane_reload_pending and d.store.connected and d.starter == null)) {
            const before = d.store.dirty_any;
            const requested = d.c.requested;
            const term_seq_before = d.terminal_seq;
            const files_ticket_before = d.files_refresh_ticket;
            d.drain() catch |err| {
                logGuiError(d.io, d.config.dir, "dispatch.drain", err);
                d.notice(@errorName(err));
            };
            if (d.store.dirty_any != before or (d.c.requested and !requested) or d.terminal_seq != term_seq_before or d.files_refresh_ticket != files_ticket_before) {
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
            loop.trim = .{};
            loop.arbiter.reset();
            if (!h.bounds_dirty) h.window.cancelWake();
            return .idle;
        }
        // The trim and data refresh share a timer. A data deadline always
        // wins if it was scheduled since the last idle frame.
        const consumed_idle_trim_timer = timer_fired and loop.trim.take(kit.platform.now()) and d.c.next_wake_at == 0;
        if (consumed_idle_trim_timer) d.reclaimIdle();
        const became_visible = !loop.was_visible or surface_invalidated;
        if (became_visible) {
            if (d.c.renderer) |r| {
                if (surface_invalidated) {
                    r.markSurfaceInvalidated();
                } else {
                    if (r.cb != null or r.backend.target.recording) r.abandon();
                    r.present_deferred = false;
                    r.present_whole = true;
                    r.backend.target.stale = true;
                }
            }
            h.deferred_present_retries = 0;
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
        const selection_ready = waiting_for_timeline and !d.store.timeline_pending;
        const immediate_wake = became_visible or selection_ready or
            (loop.was_idle and (had_input or drained_work or timer_fired or d.c.requested)) or (loop.last_unchanged and drained_work);
        if ((frame_due or immediate_wake) and h.frameRate(d) != 0) {
            if (loop.was_idle) {
                // Re-anchor the frame clock when waking from 0-FPS idle so newly
                // triggered modal/tab/hover animations never jump across idle time.
                d.c.now = @as(f64, @floatFromInt(kit.platform.now())) / @as(f64, @floatFromInt(h.window.frequency));
            }
            const serial = d.c.serial;
            const had_overlay = d.overlay();
            const was_cli = d.work.surface.usesSessions();
            const selection = d.store.selection_generation;
            h.needs_unfocused_paint = false;
            h.last_insets_left = h.window.titlebarInsets().left;
            const mode = h.frame() catch |err| {
                logGuiError(d.io, d.config.dir, "dispatch.frame", err);
                h.deferred_present_retries = 0;
                h.consecutive_frame_errors +|= 1;
                if (d.c.renderer) |r| {
                    if (h.consecutive_frame_errors >= 2) {
                        r.markSurfaceInvalidated();
                    } else {
                        if (r.cb != null or r.backend.target.recording) r.abandon();
                        r.present_deferred = false;
                        r.backend.target.stale = true;
                    }
                }
                if (h.window.drawable() and err != error.GpuTimeout) d.noticeError(err);
                if (h.window.drawable() and h.consecutive_frame_errors <= 12) {
                    d.c.requestFrame();
                    h.window.scheduleWakeAfterMs(@min(500, 32 * h.consecutive_frame_errors));
                }
                loop.arbiter.reset();
                return .idle;
            };
            h.consecutive_frame_errors = 0;
            if (builtin.os.tag == .windows and h.window.needsInitialPresent() and !d.c.renderer.?.present_deferred) {
                h.window.showAfterFirstPresent();
                profMark(h.window.frequency, "window.show");
            }
            loop.last_unchanged = mode == .unchanged;
            if (d.c.serial != serial) {
                loop.was_idle = false;
                // endFrame can cancel the previous wake even when the new
                // frame immediately settles (e.g. one pointer move).
                loop.trim = .{ .dirty = true };
            }
            // Selection actions run after paint. Present a ready tail immediately.
            // On a cold miss let the IPC wake race the next normal frame instead
            // of forcing an empty chat to the display in this same turn.
            const surface_changed = was_cli != d.work.surface.usesSessions() or (!had_overlay and d.overlay());
            if (d.c.requested and (selection != d.store.selection_generation or surface_changed)) {
                h.immediate_followup = surface_changed or !d.store.timeline_pending or d.store.pending_snapshot == null;
                loop.allow_followup = true;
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
        const raw_range = h.frameRateRange(d);
        const now_s = @as(f64, @floatFromInt(kit.platform.now())) / @as(f64, @floatFromInt(h.window.frequency));
        const display_cap = @min(h.window.refreshRate(), kit.platform.max_frame_hz);
        const range = loop.arbiter.resolve(raw_range, now_s, display_cap, h.window.lowPowerMode(), h.window.focused());
        if (range.isIdle()) {
            loop.was_idle = true;
            loop.last_unchanged = false;
            if (!h.smoke_mode and d.wave == null and d.c.next_wake_at == 0 and
                loop.trim.arm(kit.platform.now(), h.window.frequency))
            {
                h.window.scheduleWakeAfterMs(IdleTrim.delay_ms);
            }
        } else {
            loop.trim.deadline = 0;
        }
        return range;
    }

    fn run(h: *Host) !void {
        const d = h.desktop.?;
        var loop: Loop = .{};
        // Present Frame 1 immediately on loop entry instead of waiting one refresh period.
        var due = true;
        while (!d.quit) {
            const pool = if (builtin.os.tag == .macos) Window.DispatchPool.init();
            defer if (builtin.os.tag == .macos) pool.deinit();
            const range = h.dispatchRange(&loop, due) catch |err| blk: {
                logGuiError(d.io, d.config.dir, "run.dispatch", err);
                d.notice(@errorName(err));
                h.window.scheduleWakeAfterMs(60);
                break :blk motion.FrameRateRange.idle;
            };
            if (d.quit) break;
            if (h.immediate_followup) {
                h.immediate_followup = false;
                due = true;
                continue;
            }
            due = h.window.waitRange(range);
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
        d.flushAtExit() catch |err| logGuiError(d.io, d.config.dir, "exit.flush", err);
        d.flushBootstrapCache();
        if (builtin.os.tag == .linux and d.config.persist) if (d.c.renderer) |r| r.savePipelineCache(std.heap.c_allocator, d.io, d.config.dir);
        if (!h.smoke_mode and (d.worker != null or d.early_start != null) and !d.daemon_shutdown_requested) d.shutdownDaemonIfIdle();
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
    // Core Animation reports app-side drawing and commit time. The
    // compositor runs separately and does not publish GPU timestamps here.
    const render_timing = if (builtin.os.tag == .macos) "CA draw + commit" else "GPU";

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
        std.debug.print("desktop {s} | {s} | {d}x{d} | {s} | " ++ render_timing ++ " {d} ns | blur_passes {d}\n", .{ label, std.mem.sliceTo(&r.stats.adapter_name, 0), d.size.w, d.size.h, @tagName(mode), ns, r.stats.blur_passes });
        if (ns == 0 or (must_hit and (mode != .hit or r.stats.blur_passes != 0))) return error.SmokeTelemetryMismatch;
    }
    fn awaitAnimation(h: *Host) !void {
        const d = h.desktop.?;
        while (true) {
            h.window.pump();
            if (h.window.takeTimerFired() and d.c.scheduler.window_visible) d.c.requestFrame();
            const range = h.frameRateRange(d);
            if (range.isIdle() and d.c.next_wake_at == 0) return error.MissingAnimation;
            if (h.window.waitRange(range)) return;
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
            std.debug.print("desktop {s} | target {d} Hz | {d} frames | {d:.3} FPS | mean {d:.0} ns/frame | max {d:.0} ns/frame | " ++ render_timing ++ " mean {d} ns/frame | " ++ render_timing ++ " max {d} ns/frame | {d:.4} ms " ++ render_timing ++ " per second | busiest rolling second {d} ns " ++ render_timing ++ " | blur passes {d}\n", .{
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
                const range = try h.dispatchRange(&loop, due);
                if (range.isIdle() and (!loop.was_visible or d.c.next_wake_at == 0)) break;
                if (kit.platform.now() - start > h.window.frequency * 4) return error.DesktopDidNotSettle;
                due = h.window.waitRange(range);
            }
            const input = h.input_serial;
            const submissions = d.c.renderer.?.queue_submissions;
            const wall_start = kit.platform.now();
            h.idle_probe.store(false, .release);
            const worker = try std.Thread.spawn(.{}, idleWake, .{h});
            defer worker.join();
            const cpu_start = try kit.platform.threadCpuNs();
            while (!h.idle_probe.load(.acquire)) {
                _ = h.window.waitRange(.idle);
                const rate = try h.dispatch(&loop, false);
                if (input != h.input_serial) break;
                if (rate != 0) return error.IdleFrameRequested;
            }
            if (input != h.input_serial) continue;
            if (d.c.renderer.?.queue_submissions != submissions) return error.IdleGpuWork;
            const cpu_ms = @as(f64, @floatFromInt((try kit.platform.threadCpuNs()) - cpu_start)) / 1e6;
            const wall_ms = @as(f64, @floatFromInt(kit.platform.now() - wall_start)) * 1000 / @as(f64, @floatFromInt(h.window.frequency));
            std.debug.print("desktop {s} | {d:.1} ms | 0.0 FPS | UI thread CPU {d:.3} ms | " ++ render_timing ++ " submissions 0\n", .{ label, wall_ms, cpu_ms });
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
        // Both measured widgets need their expanded rails, including at Retina DPI.
        const scale = kit.scene.number(h.window.dpi) / 96;
        if (kit.scene.number(h.window.size().w) < 960 * scale) {
            h.window.resize(@intFromFloat(960 * scale), @intFromFloat(600 * scale));
            h.window.pump();
        }
        try h.measure("workbench", false);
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

const EarlyTickets = struct {
    snapshot: ?u64 = null,
    files: ?u64 = null,
};

// Ask for every domain using the same segmented snapshot as a thread
// switch. V2 returns the recent page without scanning the entire archive for
// navigation markers. AppStore requests those separately on connection. A V1
// daemon can still return its usual JSON snapshot.
fn submitInitialSnapshot(w: *app.worker.AsyncWorker, thread_id: []const u8) !u64 {
    const params = app.protocol.ThreadParams.selectedSnapshot(thread_id, @splat(0));
    const body = try std.json.Stringify.valueAlloc(w.allocator, params, .{ .emit_null_optional_fields = false });
    defer w.allocator.free(body);
    return w.submitSelection(.snapshot, body);
}

/// Queues the bootstrap RPCs before the window opens. Terminal mode shows no
/// provider state, so it sends no probe before its first prompt (design decision f).
fn submitEarly(w: *app.worker.AsyncWorker, surface: root.wb.Surface, thread_id: []const u8, files_body: ?[]const u8) EarlyTickets {
    const ticket = submitInitialSnapshot(w, thread_id) catch null;
    _ = w.submit("ping", "", "null", 3000) catch {};
    _ = w.submit("settings.get", "", "null", 5000) catch {};
    const files_ticket = if (surface.chrome().workspace_pane)
        if (files_body) |body| w.submit("files", "", body, 10000) catch null else null
    else
        null;
    if (surface != .terminal) _ = w.submit("probe", "", "{\"CachedOnly\":true}", 20000) catch {};
    return .{ .snapshot = ticket, .files = files_ticket };
}

fn startEarly(
    early: *root.EarlyStart,
    host: *Host,
    heap: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    exe: []const u8,
    surface: root.wb.Surface,
    files_body: ?[]const u8,
) void {
    defer {
        early.done.store(true, .release);
        Host.earlyWake(host);
    }
    var fingerprint: [96]u8 = undefined;
    const build = root.daemonBuildId(io, exe, &fingerprint);
    // Connecting before a cold daemon has bound its socket sends the first
    // page into the reconnect backoff. Keep this wait off the window thread.
    app.daemon.ensureDaemonWithBuild(heap, exe, dir, build) catch |err| {
        early.err = err;
    };
    const w = app.worker.AsyncWorker.create(heap, .{ .io = io, .data_dir = dir }, .{
        .decode_allocator = early.decode_allocator,
        .wake_fn = Host.earlyWake,
        .wake_context = host,
    }) catch |err| {
        early.err = err;
        return;
    };
    early.worker = w;
    const tickets = submitEarly(w, surface, early.thread_id, files_body);
    early.snapshot = tickets.snapshot;
    early.files = tickets.files;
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
    const heap = kit.platform.desktop_allocator;
    app.worker.enableJsonAcceleration(init.io);
    // AppStore may retain a completed result across worker restarts.
    var pages = app.worker.DecodePages.init(heap);
    defer pages.deinit();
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
    if (replay_scroll) {
        if (opts.dir == null or opts.offline or opts.smoke) return error.ExpectedLiveMemoryFixture;
        host.replay = try .init(a, init.io, dir);
    }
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
    var saved_prefs: ?std.json.Parsed(app.prefs.Prefs) = null;
    defer if (saved_prefs) |sp| sp.deinit();
    if (opts.smoke) {
        initial_win.width = 1440;
        initial_win.height = 900;
    } else if (app.prefs.load(heap, init.io, dir)) |saved| {
        saved_prefs = saved;
        initial_win = initialWindowFromPrefs(saved.value, kit.platform.systemPrefersDark());
    } else |err| {
        logGuiError(init.io, dir, "startup.prefs_load", err);
    }

    var early: root.EarlyStart = undefined;
    var starter: ?std.Thread = null;
    defer if (starter) |t| {
        t.join();
        if (early.worker) |w| w.destroy();
    };
    if (!opts.smoke and !opts.offline) {
        const pv = if (saved_prefs) |sp| sp.value else app.prefs.Prefs{};
        const launch = root.startSurface(opts.surface, pv);
        const files_body = if (launch.chrome().workspace_pane and pv.ShowWorkspace and pv.WorkspacePage == 0 and (pv.Project.len > 0 or pv.Thread.len > 0))
            std.json.Stringify.valueAlloc(a, app.protocol.FileParams{
                .ProjectID = pv.Project,
                .ThreadID = pv.Thread,
            }, .{ .emit_null_optional_fields = false }) catch null
        else
            null;
        // Preferences transfer to Desktop and can change before startup ends.
        early = .{ .project = try a.dupe(u8, pv.Project), .thread_id = try a.dupe(u8, pv.Thread), .decode_allocator = pages.allocator() };
        starter = std.Thread.spawn(app.worker_thread, startEarly, .{ &early, &host, heap, init.io, dir, exe, launch, files_body }) catch null;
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
    const renderer = blk: {
        // vkCreatePipelineCache consumes its initial data synchronously.
        var pipeline_cache_bytes: ?[]u8 = null;
        defer if (pipeline_cache_bytes) |b| std.heap.c_allocator.free(b);
        if (!opts.smoke and builtin.os.tag == .linux) {
            if (std.fs.path.join(a, &.{ dir, "vk-pipeline-cache.bin" })) |cache_path| {
                pipeline_cache_bytes = std.Io.Dir.cwd().readFileAlloc(init.io, cache_path, std.heap.c_allocator, .limited(32 << 20)) catch null;
            } else |_| {}
        }
        break :blk kit.gpu.Renderer.openWithCache(host.window.surface(), size.w, size.h, kit.scene.number(host.window.dpi) / 96, pipeline_cache_bytes) catch |err| {
            logGuiError(init.io, dir, "startup.renderer_open", err);
            return err;
        };
    };
    defer renderer.close();
    renderer.direct_window = switch (builtin.os.tag) {
        .windows, .linux, .macos => true,
        else => false,
    };
    profMark(host.window.frequency, "Renderer.open");
    if (builtin.os.tag == .linux and opts.smoke) if (init.environ_map.get("KEPHAL_SMOKE_PRESENT_MODE")) |value| {
        renderer.backend.target.mailbox = std.mem.eql(u8, value, "MAILBOX");
        renderer.backend.target.stale = true;
    };
    const prefs = saved_prefs;
    saved_prefs = null;
    var config = desktopConfig(opts, dir, exe);
    config.decode_allocator = pages.allocator();
    var d = root.Desktop.initWithPrefs(heap, init.io, config, renderer, prefs) catch |err| {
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
        if (starter) |t| {
            d.starter = t;
            d.early_start = &early;
            starter = null;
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
test "idle trim runs once per settled sequence, including after a replacement frame" {
    const t = std.testing;
    var trim: Host.IdleTrim = .{};
    try t.expect(!trim.arm(10, 1000));
    trim = .{ .dirty = true };
    try t.expect(trim.arm(100, 1000));
    try t.expect(!trim.arm(200, 1000));
    try t.expect(!trim.take(2599));
    trim = .{ .dirty = true };
    try t.expect(trim.arm(2600, 1000));
    try t.expect(!trim.take(2600));
    try t.expect(trim.take(5100));
    try t.expect(!trim.take(5101));
    try t.expect(!trim.arm(5102, 1000));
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

test "cold daemon starts before the selection worker and hands off a live snapshot" {
    const t = std.testing;
    const exe = std.mem.span(std.c.getenv("KEPHAL_TEST_DAEMON_EXE") orelse return error.SkipZigTest);
    if (exe.len == 0) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    defer _ = app.daemon.shutdownIfIdle(t.allocator, t.io, dir);
    var host = Host{};
    var early = root.EarlyStart{ .project = "", .thread_id = "" };
    var d = try root.Desktop.init(t.allocator, t.io, .{ .dir = dir, .daemon_exe = exe, .persist = false }, null);
    defer d.deinit();
    d.bind(null);
    d.starter = try std.Thread.spawn(app.worker_thread, startEarly, .{ &early, &host, t.allocator, t.io, dir, exe, root.wb.Surface.terminal, null });
    d.early_start = &early;
    const deadline = std.Io.Clock.awake.now(t.io).toMilliseconds() + 15_000;
    while (d.starter != null or !d.store.connected or d.store.snapshot == null) {
        if (std.Io.Clock.awake.now(t.io).toMilliseconds() >= deadline) return error.DaemonStartTimeout;
        try d.drain();
        try t.io.sleep(.fromMilliseconds(5), .awake);
    }
    try t.expect(d.worker != null and d.early_start == null and early.worker == null);
    try t.expect(early.err == null and early.snapshot != null and early.files == null);
    try t.expect(d.store.daemon == null or !d.store.outdated_version);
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
        _ = submitEarly(w, surface, "", null);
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
    // With an open file explorer on a workspace-capable surface, submitEarly prefetches "files".
    {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
        defer t.allocator.free(path);
        const w = try app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .data_dir = path, .io = t.io }, null, null);
        defer w.destroy();
        const tickets = submitEarly(w, .desktop, "t1", "{\"ProjectID\":\"p1\",\"ThreadID\":\"t1\"}");
        try t.expect(tickets.snapshot != null);
        try t.expect(tickets.files != null);
        w.flushPending();
        var files_reqs: usize = 0;
        var snapshots: usize = 0;
        while (w.take()) |req| {
            defer req.deinit();
            if (std.mem.eql(u8, req.method, "files")) files_reqs += 1;
            if (std.mem.eql(u8, req.method, "snapshot")) {
                snapshots += 1;
                try t.expect(req.selection_read);
                const parsed = try app.protocol.parse(app.protocol.ThreadParams, t.allocator, req.params_json);
                defer parsed.deinit();
                try t.expectEqualStrings("t1", parsed.value.ThreadID);
                try t.expectEqual([_]u64{ 0, 0, 0, 0, 0, 0 }, parsed.value.KnownRevs.?);
                try t.expect(parsed.value.Summaries == true);
            }
        }
        try t.expectEqual(@as(usize, 1), files_reqs);
        try t.expectEqual(@as(usize, 1), snapshots);
    }
}

test "terminal.first_output mark latches after the first call" {
    first_terminal_output.store(false, .monotonic);
    defer first_terminal_output.store(false, .monotonic);
    markFirstTerminalOutput();
    try std.testing.expect(first_terminal_output.load(.monotonic));
    markFirstTerminalOutput();
}
test "native theme wave and uniform buffer interface" {
    switch (builtin.os.tag) {
        .macos => try std.testing.expect(kit.gpu.Renderer.theme_wave_seconds > 0),
        .windows => try std.testing.expectEqualStrings("DXBC", kit.gpu.theme_wave_shader[0..4]),
        .linux => try std.testing.expectEqual(@as(u32, 0x07230203), std.mem.readInt(u32, kit.gpu.theme_wave_shader[0..4], .little)),
        else => unreachable,
    }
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

test "desktop sends reload and Cmd+W only to the focused browser pane" {
    const t = std.testing;
    const Events = struct {
        reload: u64 = 0,
        close: u64 = 0,
        fn dispatch(ptr: ?*anyopaque, action: root.workspace.WorkspaceAction) void {
            const calls: *@This() = @ptrCast(@alignCast(ptr.?));
            switch (action) {
                .browser_reload => |id| calls.reload = id,
                .browser_close_tab => |id| calls.close = id,
                else => {},
            }
        }
    };
    var d = try root.Desktop.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.bind(null);
    var host = Host{ .desktop = &d };
    var calls: Events = .{};
    d.pane.sink = .{ .context = &calls, .dispatch = Events.dispatch };
    d.work.workspace_open = true;
    d.pane.tab = .browser;
    d.pane.browser.engine = .{ .cef = true, .status = "ready" };
    d.pane.browser.tabs = &.{.{ .snapshot = .{ .tab_id = 7, .url = "https://example.org" } }};
    _ = try d.frame(1600, 900, 1, 0, false);
    const browser = root.workspace.browser_view;
    try t.expect(d.c.layout.setFocus(browser.page_id));
    try t.expect(d.browserOwnsKeyboard());
    const mac = builtin.os.tag == .macos;
    var key = kit.platform.Key{ .code = 'R', .scan = 0, .extended = false, .repeated = false, .ctrl = !mac, .super = mac, .alt = false, .shift = false };
    Host.event(&host, .{ .key_down = key });
    Host.event(&host, .{ .key_up = key });
    _ = try d.frame(1600, 900, 1, 0.1, false);
    try t.expectEqual(7, calls.reload);
    calls.reload = 0;
    key.code = 'W';
    Host.event(&host, .{ .key_down = key });
    _ = try d.frame(1600, 900, 1, 0.2, false);
    try t.expect(!d.quit);
    try t.expectEqual(7, calls.close);
    d.modal.open = true;
    try t.expect(!d.browserOwnsKeyboard());
    d.modal.open = false;
    d.pane.launcher_open = true;
    try t.expect(!d.browserOwnsKeyboard());
    d.pane.launcher_open = false;
    d.c.layout.focused = null;
    try t.expect(!d.browserOwnsKeyboard());
    key.code = 'R';
    Host.event(&host, .{ .key_down = key });
    _ = try d.frame(1600, 900, 1, 0.3, false);
    try t.expectEqual(0, calls.reload);
    if (mac) {
        key.code = 'W';
        Host.event(&host, .{ .key_down = key });
        try t.expect(d.quit);
    }
}
