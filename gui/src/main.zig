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
    fn parse(args: []const []const u8) !Opts {
        var o: Opts = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--no-daemon")) o.offline = true else if (std.mem.eql(u8, arg, "--smoke-test")) o.smoke = true else if (std.mem.eql(u8, arg, "--data-dir") or std.mem.eql(u8, arg, "--daemon-exe")) {
                i += 1;
                if (i >= args.len or args[i].len == 0 or std.mem.startsWith(u8, args[i], "--")) return error.MissingFlagValue;
                if (std.mem.eql(u8, arg, "--data-dir")) o.dir = args[i] else o.exe = args[i];
            } else return error.UnknownFlag;
        }
        return o;
    }
};
const Host = struct {
    window: Window = undefined,
    desktop: ?*root.Desktop = null,
    input_serial: u64 = 0,
    frame_start: i64 = 0,
    sample_seconds: u32 = 1,
    idle_ms: u32 = 250,
    idle_probe: std.atomic.Value(bool) = .init(false),
    fn event(ptr: *anyopaque, ev: kit.platform.Event) void {
        const host: *Host = @ptrCast(@alignCast(ptr));
        const d = host.desktop orelse return;
        if (ev != .wake) host.input_serial +%= 1;
        if ((ev == .resize or ev == .close_requested) and d.config.persist and !host.window.isMinimized()) {
            const p = &d.prefs.value;
            p.WindowMaximized = host.window.isMaximized();
            if (!p.WindowMaximized) if (host.window.bounds()) |bounds| {
                p.WindowX = bounds.x;
                p.WindowY = bounds.y;
                p.WindowWidth = bounds.w;
                p.WindowHeight = bounds.h;
                p.WindowCustomSize = true;
            };
            d.changed();
        }
        d.event(ev) catch |err| d.notice(@errorName(err));
    }
    fn frame(h: *Host) !kit.scene.Mode {
        const d = h.desktop.?;
        const size = h.window.size();
        h.frame_start = kit.platform.now();
        h.window.beginFrame(h.frame_start);
        const now = @as(f64, @floatFromInt(h.frame_start)) / @as(f64, @floatFromInt(h.window.frequency));
        const renderer = d.c.renderer.?;
        if (renderer.present_deferred) {
            if (!try renderer.retryPresent() or !d.frameRequested()) return .unchanged;
        }
        return d.frame(size.w, size.h, kit.scene.number(h.window.dpi) / 96, now, true);
    }

    fn frameRate(h: *const Host, d: *const root.Desktop) u32 {
        if (d.c.renderer.?.present_deferred or d.c.requested or d.wave != null or d.wave_origin != null or d.c.animationRate() != 0)
            return h.window.refreshRate();
        return 0;
    }

    const Loop = struct {
        allow_followup: bool = true,
        was_visible: bool = false,
        input: u64 = 0,
    };

    fn dispatch(h: *Host, loop: *Loop, frame_due: bool) !u32 {
        const d = h.desktop.?;
        h.window.pump();
        if (d.quit) return 0;
        if (h.window.takeAppearanceChanged()) d.refreshSystemAppearance();
        if (d.awakened or d.store.refresh_snapshot) {
            const before = d.store.dirty_any;
            const requested = d.c.requested;
            try d.drain();
            if (d.store.dirty_any != before or (d.c.requested and !requested)) loop.allow_followup = true;
        }
        // Wayland maps the toplevel (and can give it focus) after its first buffer.
        const bootstrap = h.window.needsInitialPresent() and (h.frame_start == 0 or d.c.renderer.?.present_deferred);
        const size = h.window.size();
        const visible = (bootstrap or (d.c.scheduler.window_focused and h.window.drawable())) and size.w > 0 and size.h > 0;
        const timer_fired = h.window.takeTimerFired();
        if (!visible) {
            loop.was_visible = false;
            h.window.cancelWake();
            return 0;
        }
        if (!loop.was_visible) {
            d.c.now = @as(f64, @floatFromInt(kit.platform.now())) / @as(f64, @floatFromInt(h.window.frequency));
        }
        if (!loop.was_visible or timer_fired) {
            d.c.requestFrame();
            loop.allow_followup = true;
        }
        if (h.input_serial != loop.input) loop.allow_followup = true;
        loop.input = h.input_serial;
        loop.was_visible = true;
        if (frame_due and h.frameRate(d) != 0) {
            const serial = d.c.serial;
            _ = try h.frame();
            // A deferred present can retry without consuming pending layout or input.
            if (d.c.serial != serial and d.c.requested) {
                if (!loop.allow_followup) d.c.requested = false;
                loop.allow_followup = false;
            }
            if (!d.c.scheduler.window_focused and !d.c.renderer.?.present_deferred) return 0;
        }
        return h.frameRate(d);
    }

    fn run(h: *Host) !void {
        const d = h.desktop.?;
        var loop: Loop = .{};
        var due = false;
        while (!d.quit) {
            const hz = try h.dispatch(&loop, due);
            if (d.quit) break;
            due = h.window.waitRate(hz != 0, hz);
        }
        if (d.worker) |q| {
            // The CLI validator and its settings read-back may release a staged
            // provider/default edit. Flush that write before destroying the worker.
            while (true) {
                const staged = d.catalog.deferred_settings_save;
                q.flushPending();
                const next_ticket = q.next_ticket;
                try d.drain();
                if (!d.catalog.deferred_settings_save) {
                    if (staged) q.flushPending();
                    break;
                }
                if (q.next_ticket == next_ticket) return error.SettingsSaveIncomplete;
            }
        }
        try d.flush();
    }
    fn sampleFrame(h: *Host) !kit.scene.Mode {
        const mode = try h.frame();
        const start = h.frame_start;
        const r = h.desktop.?.c.renderer.?;
        while (r.present_deferred) {
            const due = h.window.waitRate(true, 0);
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
            if (h.window.takeTimerFired() and d.c.scheduler.window_focused) d.c.requestFrame();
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
        try h.checkParked("unfocused live run", true);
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
        std.debug.print("desktop monitor refresh_hz {d}\n", .{h.window.refreshRate()});
        d.store.connected = true;
        try d.store.select("p", "view");
        try d.store.applySnapshot(try app.protocol.parse(app.protocol.Snapshot, d.a, bench_snapshot ++ "}"), "view");
        try h.measure("workbench", false);
        try h.measureSpinner();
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
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const opts = try Opts.parse(args[1..]);
    const dir = if (opts.dir) |override| try std.fs.path.resolveAlloc(a, &.{ try std.process.currentPathAlloc(init.io, a), override }) else try app.daemon.resolveDataDir(a, init.io, init.environ_map.*);
    const default_daemon = comptime "kephal" ++ builtin.target.exeFileExt();
    const exe = opts.exe orelse try std.fs.path.join(a, &.{ try std.process.executableDirPathAlloc(init.io, a), default_daemon });
    var host: Host = .{};
    if (opts.smoke) if (init.environ_map.get("KEPHAL_SMOKE_SECONDS")) |raw| {
        const seconds = std.math.clamp(try std.fmt.parseInt(u32, raw, 10), 1, 120);
        host.sample_seconds = seconds;
        host.idle_ms = seconds * 1000;
    };
    var thread_init = kit.platform.initThread();
    defer thread_init.deinit();
    try host.window.open(&host, Host.event, opts.smoke);
    defer host.window.close();
    if (opts.smoke) host.window.resize(1440, 900);
    const size = host.window.size();
    const renderer = try kit.vk_renderer.Renderer.open(host.window.surface(), size.w, size.h, kit.scene.number(host.window.dpi) / 96);
    defer renderer.close();
    if (opts.smoke) if (init.environ_map.get("KEPHAL_SMOKE_PRESENT_MODE")) |value| {
        renderer.backend.target.mailbox = std.mem.eql(u8, value, "MAILBOX");
        renderer.backend.target.stale = true;
    };
    var d = try root.Desktop.init(std.heap.c_allocator, init.io, .{ .dir = dir, .daemon_exe = exe, .persist = !opts.smoke }, renderer);
    defer d.deinit();
    d.bind(&host.window);
    if (d.prefs.value.WindowCustomSize) host.window.resize(@intCast(std.math.clamp(d.prefs.value.WindowWidth, 740, 16384)), @intCast(std.math.clamp(d.prefs.value.WindowHeight, 560, 16384)));
    if (d.prefs.value.WindowX) |x| {
        if (d.prefs.value.WindowY) |y| {
            host.window.setPosition(x, y);
        }
    }
    if (d.prefs.value.WindowMaximized) host.window.caption(.maximize);
    if (!opts.smoke) {
        d.c.scheduler.window_focused = host.window.focused();
        d.notifications.window_focused = d.c.scheduler.window_focused;
    }
    host.desktop = &d;
    defer host.desktop = null;
    if (opts.smoke) return host.smoke();
    if (!opts.offline) try d.connect();
    try host.run();
}
test "desktop flags validate missing paths and support offline mode" {
    const opts = try Opts.parse(&.{ "--data-dir", "custom", "--daemon-exe", "daemon", "--no-daemon" });
    try std.testing.expectEqualStrings("custom", opts.dir.?);
    try std.testing.expect(opts.offline);
    try std.testing.expectError(error.MissingFlagValue, Opts.parse(&.{ "--daemon-exe", "--no-daemon" }));
}
test "embedded theme wave SPIR-V and uniform buffer interface" {
    try std.testing.expectEqual(@as(u32, 0x07230203), std.mem.readInt(u32, kit.vk_renderer.theme_wave_shader[0..4], .little));
    try std.testing.expectEqual(@as(usize, 272), @sizeOf(kit.scene.WaveUniforms));
    _ = root;
}
