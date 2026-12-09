const std = @import("std");
const builtin = @import("builtin");
const kit = @import("ui");
const app = @import("app");
const root = @import("desktop/desktop.zig");
const is_windows = builtin.os.tag == .windows;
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
        while (true) {
            const size = h.window.size();
            const now = @as(f64, @floatFromInt(kit.platform.now())) / @as(f64, @floatFromInt(h.window.frequency));
            return d.frame(size.w, size.h, kit.scene.number(h.window.dpi) / 96, now, true) catch |err| {
                if (err != error.SwapchainBusy) return err;
                _ = h.window.wait(true);
                h.window.pump();
                if (d.quit) return .unchanged;
                continue;
            };
        }
    }
    fn run(h: *Host) !void {
        const d = h.desktop.?;
        var tick = true;
        while (!d.quit) {
            h.window.pump();
            if (d.quit) break;
            if (h.window.takeTimerFired()) d.c.requestFrame();
            // A system settings broadcast wakes the native message pump even when idle.
            if (!tick) d.refreshSystemAppearance();
            if (d.awakened or d.store.refresh_snapshot) try d.drain();
            const size = h.window.size();
            const visible = size.w > 0 and size.h > 0 and !h.window.isMinimized();
            if (visible and (d.c.requested or (tick and d.frameRequested()))) _ = try h.frame();
            if (d.quit) break;
            if (visible and d.c.requested) continue;
            tick = h.window.waitRate(visible and d.frameRequested(), if (d.wave != null) 60 else 0);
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
    fn measure(h: *Host, label: []const u8, must_hit: bool) !void {
        const mode = try h.frame();
        const d = h.desktop.?;
        const r = d.c.renderer.?;
        const ns = r.gpuTime(true);
        std.debug.print("desktop {s} | {s} | {d}x{d} | {s} | GPU {d} ns | blur_passes {d}\n", .{ label, std.mem.sliceTo(&r.stats.adapter_name, 0), d.size.w, d.size.h, if (mode == .hit) "KEPHAL_VK_BACKDROP_HIT" else @tagName(mode), ns, r.stats.blur_passes });
        if (ns == 0 or (must_hit and (mode != .hit or r.stats.blur_passes != 0))) return error.SmokeTelemetryMismatch;
    }
    fn idleWake(h: *Host) void {
        kit.platform.sleepMs(250);
        h.idle_probe.store(true, .release);
        h.window.postWake();
    }
    fn smoke(h: *Host) !void {
        const d = h.desktop.?;
        try h.measure("workbench", false);
        try d.settingsTab(.appearance);
        try h.measure("settings", false);
        const id = kit.widgets.childId(root.settings.id("settings.tab"), @backingInt(root.settings.SettingsTab.projects));
        const region = for (d.c.layout.regions.items) |item| {
            if (item.id == id) break item.rect;
        } else return error.MissingSettingsTab;
        const x_i: i32 = @intFromFloat((region.x + region.w / 2) * d.c.scale);
        const y_i: i32 = @intFromFloat((region.y + region.h / 2) * d.c.scale);
        Host.event(h, .{ .pointer_move = .{ .x = x_i, .y = y_i } });
        try h.measure("hover projects", true);
        Host.event(h, .{ .pointer_down = .{ .at = .{ .x = x_i, .y = y_i }, .button = .left } });
        Host.event(h, .{ .pointer_up = .{ .at = .{ .x = x_i, .y = y_i }, .button = .left } });
        try h.measure("switch tab", true);
        if (d.modal.tab != .projects) return error.TabDidNotSwitch;
        h.window.resize(d.size.w + 64, d.size.h + 36);
        h.window.pump();
        try h.measure("resize", false);
        Host.event(h, .{ .key_down = .{ .code = 27, .scan = 0, .extended = false, .repeated = false, .shift = false, .ctrl = false, .alt = false } });
        try h.measure("dismiss", false);
        if (d.modal.open) return error.ModalStillOpen;
        for (0..8) |_| {
            const settle_start = kit.platform.now();
            while (true) {
                h.window.pump();
                if (!d.frameRequested()) break;
                _ = try h.frame();
                if (kit.platform.now() - settle_start > h.window.frequency * 4) return error.DesktopDidNotSettle;
                if (d.frameRequested()) _ = h.window.wait(true);
            }
            const input = h.input_serial;
            h.idle_probe.store(false, .release);
            const submissions = d.c.renderer.?.submission_id;
            const start = kit.platform.now();
            const worker = try std.Thread.spawn(.{}, idleWake, .{h});
            defer worker.join();
            const cpu = try kit.platform.threadCpuNs();
            while (!h.idle_probe.load(.acquire)) {
                _ = h.window.wait(false);
                h.window.pump();
                if (h.input_serial != input) break;
                if (d.frameRequested()) return error.IdleFrameRequested;
            }
            if (h.input_serial != input) continue;
            const cpu_ms = @as(f64, @floatFromInt((try kit.platform.threadCpuNs()) - cpu)) / 1_000_000;
            const wall_ms = @as(f64, @floatFromInt(kit.platform.now() - start)) * 1000 / @as(f64, @floatFromInt(h.window.frequency));
            if (d.c.renderer.?.submission_id != submissions) return error.IdleGpuWork;
            std.debug.print("desktop idle | {d:.1} ms observed | 0.0 FPS | UI thread CPU {d:.3} ms | GPU submissions 0\n", .{ wall_ms, cpu_ms });
            return;
        }
        return error.NoQuietInterval;
    }
};
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const opts = try Opts.parse(args[1..]);
    const dir = if (opts.dir) |override| try std.fs.path.resolveAlloc(a, &.{ try std.process.currentPathAlloc(init.io, a), override }) else try app.daemon.resolveDataDir(a, init.io, init.environ_map.*);
    const default_daemon = if (is_windows) "kephal.exe" else "kephal";
    const exe = opts.exe orelse try std.fs.path.join(a, &.{ try std.process.executableDirPathAlloc(init.io, a), default_daemon });
    var host: Host = .{};
    var thread_init = kit.platform.initThread();
    defer thread_init.deinit();
    try host.window.open(&host, Host.event, opts.smoke);
    defer host.window.close();
    if (opts.smoke) host.window.resize(1440, 900);
    const size = host.window.size();
    const renderer = try kit.vk_renderer.Renderer.open(host.window.surface(), size.w, size.h, kit.scene.number(host.window.dpi) / 96);
    defer renderer.close();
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
    host.desktop = &d;
    defer host.desktop = null;
    if (opts.smoke) return host.smoke();
    _ = try host.frame();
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
