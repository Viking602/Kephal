const std = @import("std");
pub const ui = @import("ui");
pub const app = @import("app");
pub const wb = @import("workbench");
pub const settings = @import("settings");
pub const workspace = @import("workspace");
pub const studio = @import("studio");
const bots = @import("bot.zig");
const rich = @import("rich");
const data = @import("data.zig");
const project_workspace = @import("project_workspace.zig");
const actions = @import("actions.zig");
pub const notifications = @import("notifications.zig");
pub const wallpapers = @import("wallpapers.zig");
pub const mermaid_sidecar = @import("mermaid_sidecar.zig");
pub const bootstrap_cache = @import("bootstrap_cache.zig");
pub const fs_watch = @import("fs_watch.zig");
const platform = ui.platform;
const w = ui.widgets;
const draw = ui.scene;
const num = draw.number;
const Window = ui.platform.Window;
pub const Str = []const u8;
pub const Config = struct {
    dir: Str = "",
    daemon_exe: Str = "",
    decode_allocator: ?std.mem.Allocator = null,
    persist: bool = true,
    /// Launch override for this window. It wins over prefs and is never written to prefs.
    surface: ?wb.Surface = null,
    /// Called once, at the first terminal output in `.terminal` (the `terminal.first_output` start mark).
    on_first_terminal_output: ?*const fn () void = null,
};

/// The surface of a new window: the launch override, then `Prefs.Surface`, then the `CLIMode` fallback.
pub fn startSurface(launch: ?wb.Surface, prefs: app.prefs.Prefs) wb.Surface {
    return launch orelse wb.Surface.parse(prefs.Surface) orelse if (prefs.CLIMode) .cli else .desktop;
}

pub fn daemonBuildId(io: std.Io, exe: Str, buf: *[96]u8) Str {
    const st = std.Io.Dir.cwd().statFile(io, exe, .{}) catch return "";
    return std.fmt.bufPrint(buf, "release:{d}:{d}", .{ st.size, st.mtime.nanoseconds }) catch "";
}

/// The launcher and its arguments live through Desktop.deinit. Window
/// creation and daemon startup run independently. Only the UI thread adopts
/// a completed worker, together with the tickets for its initial selection.
pub const EarlyStart = struct {
    project: Str,
    thread_id: Str,
    decode_allocator: ?std.mem.Allocator = null,
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,
    worker: ?*app.worker.AsyncWorker = null,
    snapshot: ?u64 = null,
    files: ?u64 = null,
};

const Wave = struct {
    old: u64,
    new: u64 = 0,
    new_canvas: u64 = 2,
    start: f64,
    origin: [2]f32,
    composited: bool = false,
    const duration = if (@hasDecl(draw.gpu.Renderer, "theme_wave_seconds")) draw.gpu.Renderer.theme_wave_seconds else 0.38;
};
// One outstanding rasterization at most. Only the UI thread touches AppKit.
// A subsequent palette change supersedes a pending result without blocking.
const DockIcon = struct {
    thread: ?std.Thread = null,
    ready: std.atomic.Value(bool) = .init(false),
    key: u32 = 0,
    pixels: ?[]u8 = null,

    fn start(job: *DockIcon, key: u32, pal: ui.theme.Palette, wnd: ?*Window) !void {
        std.debug.assert(job.thread == null and job.pixels == null);
        job.key = key;
        job.ready.store(false, .monotonic);
        job.thread = try std.Thread.spawn(app.worker_thread, rasterize, .{ job, pal, wnd });
    }

    fn rasterize(job: *DockIcon, pal: ui.theme.Palette, wnd: ?*Window) void {
        job.pixels = rich.kephal_brand.rasterizeAppIcon(
            std.heap.page_allocator,
            256,
            Desktop.colorToRgb(Desktop.brandAccent(pal)),
            Desktop.colorToRgb(pal.canvas),
            Desktop.colorToRgb(pal.bg2),
            pal.dark,
            true,
        ) catch null;
        job.ready.store(true, .release);
        Desktop.wake(wnd);
    }

    fn finish(job: *DockIcon, wanted: ?u32) ?[]u8 {
        const thread = job.thread orelse return null;
        thread.join();
        job.thread = null;
        const pixels = job.pixels orelse return null;
        job.pixels = null;
        if (wanted == job.key) return pixels;
        std.heap.page_allocator.free(pixels);
        return null;
    }
};
pub const Message = struct { project: Str, params: app.protocol.TextParams };
pub const Desktop = struct {
    messages: std.AutoHashMapUnmanaged(u64, std.json.Parsed(Message)) = .empty,
    async_answers: std.AutoHashMapUnmanaged(u64, std.json.Parsed(app.protocol.TextParams)) = .empty,
    a: std.mem.Allocator,
    io: std.Io,
    config: Config,
    store: app.AppStore,
    prefs: std.json.Parsed(app.prefs.Prefs),
    prefs_dirty: bool = false,
    prefs_writer: app.prefs.Writer = .{},
    worker: ?*app.worker.AsyncWorker = null,
    starter: ?std.Thread = null,
    external_opener: actions.ExternalOpener = .{},
    early_start: ?*EarlyStart = null,
    start_done: std.atomic.Value(bool) = .init(false),
    start_error: ?anyerror = null,
    restart_phase: enum { idle, shutdown, queued, launching, reconnecting } = .idle,
    restart_pid: i64 = 0,
    restart_ping_retried: bool = false,
    reconnect_deadline_ms: i64 = 0,
    restart_info_rev: u64 = 0,
    recovery_due: bool = false,
    recovering: bool = false,
    work: wb.WorkbenchState,
    modal: settings.SettingsState,
    pane: workspace.WorkspaceState,
    project_drafts: project_workspace.Drafts = .{},
    studio: studio.StudioState,
    bots: bots.Controller,
    c: *w.UiContext,
    window: ?*Window = null,
    catalog: data.Models = .{},
    bootstrap: bootstrap_cache.Cache = .{},
    wave: ?Wave = null,
    wave_origin: ?wb.Point = null,
    wave_frames: usize = 0,
    backdrop_items: usize = 0,
    last_mem_trim_at: f64 = 0,
    last_alloc_reclaim_at: f64 = 0,
    startup_trim_pending: bool = @import("builtin").os.tag == .linux,
    last_run_active_at: f64 = -1000,
    last_scroll_blit_at: f64 = -10,
    return_to_quota: bool = false,
    wallpaper: @import("wallpaper_cache.zig").Cache = .{},
    system_dark: bool,
    system_reduce_motion: bool,
    quit: bool = false,
    daemon_shutdown_requested: bool = false,
    awakened: bool = false,
    notifications: notifications.Engine,
    mermaid_cache: mermaid_sidecar.Cache,
    fs_watcher: fs_watch.Watcher,
    last_watch_changes_at: f64 = -10,
    os_fonts: []const Str = &.{},
    os_fonts_loaded: bool = false,
    settings_thread: ?std.Thread = null,
    settings_ready: std.atomic.Value(bool) = .init(false),
    os_fonts_pending: []const Str = &.{},
    settings_icons: [settings_icon_sizes.len]?ui.icon_renderer.BrandBitmap = @splat(null),
    custom_wallpapers: []settings.CustomWallpaper = &.{},
    was_connected: bool = false,
    /// Set at each entry to `.terminal` and at each connection in `.terminal`.
    /// The next `cli.status` reply clears it (see `ensureTerminalSession`).
    terminal_ensure: bool = false,
    /// A `cli.spawn` has no reply yet. While true, a `cli.status` reply with 0 tabs keeps `work.cli_starting`.
    cli_spawn_in_flight: bool = false,
    subagent_pane_jobs: []const wb.WorkbenchAction = &.{},
    workspace_link: ?Str = null,
    disconnect_retry_clicked: bool = false,
    toast: [384]u8 = undefined,
    toast_len: usize = 0,
    toast_until: f64 = 0,
    toast_active: bool = false,
    toast_kind: w.Toast.Kind = .info,
    toast_icon: ?w.IconId = null,
    size: ui.platform.Size = .{ .w = 0, .h = 0 },
    dpi_scale: f32 = 0,
    last_mode: draw.Mode = .unchanged,
    attachment: [32]u8,
    terminal_seq: i64 = 0,
    terminal_pane: i32 = 0,
    terminal_worker: ?*app.worker.AsyncWorker = null,
    terminal_ready: bool = false,
    terminal_target: Str = "",
    terminal_binding: Str = "",
    agentic: @import("agenticfs.zig").State = .{},
    terminal_is_cli: bool = false,
    terminal_attach_ticket: ?u64 = null,
    /// Follow one user-initiated open through spawn, status and attach.
    /// Background refreshes and reconnects must leave keyboard focus alone.
    terminal_focus_ticket: ?u64 = null,
    /// Ticket of the `*.attach` request that opened the current terminal attachment.
    /// Kept until `stopTerminal` so stale `NotFound` replies from an earlier attachment
    /// (even for the same block after reopen) cannot tear down the current session.
    terminal_session_ticket: u64 = 0,
    terminal_ended: bool = false,
    /// One stream per extra pane of a split terminal (docs/terminal-panes.md).
    /// The root stream (`terminal_worker`) carries the first pane.
    terminal_pane_streams: std.ArrayList(data.PaneStream) = .empty,
    /// Highest `layout_rev` that a layout request was sent for.
    terminal_layout_asked: i64 = -1,
    request_id: u64 = 0,
    // Incremented when changing workspace context, used to reject old replies.
    scope_start: u64 = 0,
    navigation_ticket: u64 = 0,
    files_refresh_ticket: u64 = 0,
    files_loaded_live: bool = false,
    pane_reload_pending: bool = false,
    pane_reload_retries: u8 = 0,
    pane_reload_after_ms: i64 = 0,
    file_request: ?struct { ticket: u64, first: usize = 0, last: usize = 0, reload: bool = false, discard_version: ?u64 = null } = null,
    refresh_change_summary: bool = true,
    // Pending new-session composer selections before the first message creates the thread (matches Go MyGo UI).
    new_perm_mode: Str = "",
    new_service_tier: Str = "",
    new_orchestrator: ?app.protocol.OrchestratorConfig = null,
    last_app_icon_key: ?u32 = null,
    dock_icon: DockIcon = .{},
    last_notify_icon_key: ?u32 = null,
    pub fn init(a: std.mem.Allocator, io: std.Io, config: Config, renderer: ?*draw.gpu.Renderer) !Desktop {
        return initWithPrefs(a, io, config, renderer, null);
    }

    /// Takes ownership of the preferences already read for window placement,
    /// including on initialization failure.
    pub fn initWithPrefs(a: std.mem.Allocator, io: std.Io, config: Config, renderer: ?*draw.gpu.Renderer, loaded: ?std.json.Parsed(app.prefs.Prefs)) !Desktop {
        var prefs = loaded orelse if (config.persist)
            (app.prefs.load(a, io, config.dir) catch try app.protocol.parse(app.prefs.Prefs, a, "{}"))
        else
            try app.protocol.parse(app.prefs.Prefs, a, "{}");
        errdefer prefs.deinit();
        var fingerprint: [96]u8 = undefined;
        const build_id = daemonBuildId(io, config.daemon_exe, &fingerprint);
        var store = try app.AppStore.init(a, build_id);
        errdefer store.deinit();
        try store.select(prefs.value.Project, prefs.value.Thread);
        var work = try wb.WorkbenchState.init(a);
        errdefer work.deinit();
        if (renderer != null) {
            work.images = wb.image_lightbox.ImageCache.init(a, io);
            work.images.?.compact_local = @hasDecl(draw.gpu.Renderer, "supports_ca_layers");
        }
        work.side.width = std.math.clamp(prefs.value.Sidebar, 160, 640);
        work.side.mode = if (prefs.value.SidebarHidden or prefs.value.SidebarRail) .rail else .expanded;
        try work.side.setCollapsedProjects(a, prefs.value.CollapsedProjects);
        work.surface = startSurface(config.surface, prefs.value);
        if (config.surface == null) {
            if (work.surface == .terminal) work.surface = .cli;
            prefs.value.Surface = work.surface.name();
            prefs.value.CLIMode = work.surface.usesSessions();
        }
        work.active_cli_block = prefs.value.ActiveCLIBlockID;
        work.drawer_open = prefs.value.ShowChecks and !work.surface.usesSessions();
        var pane = try workspace.WorkspaceState.init(a);
        errdefer pane.deinit();
        pane.files.split = prefs.value.DiffSplit;
        pane.git.layout = prefs.value.GitLog;
        var st = try studio.StudioState.init(a);
        errdefer st.deinit();
        var bot_controller = try bots.Controller.init(a);
        errdefer bot_controller.deinit();
        var nonce: [16]u8 = undefined;
        try io.randomSecure(&nonce);
        const c_ctx = try w.UiContext.init(a, renderer);
        errdefer c_ctx.deinit();
        if (std.c.getenv("KEPHAL_PERF_HUD")) |val| {
            const raw = std.mem.span(val);
            if (raw.len > 0 and !std.mem.eql(u8, raw, "0")) c_ctx.profiler.setEnabled(true);
        }
        var mermaid_cache = try mermaid_sidecar.Cache.init(a, io, config.dir);
        errdefer mermaid_cache.deinit();
        const appearance = platform.systemAppearance();
        ui.theme.system_high_contrast = appearance.high_contrast;
        var out = Desktop{
            .a = a,
            .io = io,
            .config = config,
            .store = store,
            .prefs = prefs,
            .modal = settings.SettingsState.init(a),
            .work = work,
            .pane = pane,
            .studio = st,
            .bots = bot_controller,
            .c = c_ctx,
            .system_dark = appearance.dark,
            .system_reduce_motion = appearance.reduce_motion,
            .attachment = std.fmt.bytesToHex(nonce, .lower),
            .terminal_ensure = work.surface == .terminal,
            .notifications = notifications.Engine.init(a),
            .mermaid_cache = mermaid_cache,
            .fs_watcher = fs_watch.Watcher.init(a, io),
        };
        out.modal.system_reduce_transparency = appearance.reduce_transparency;
        try project_workspace.restore(&out);
        out.refreshWallpapers();
        if (config.persist and config.dir.len > 0) {
            out.c.text.fonts.loadFallbackCache(io, config.dir);
            out.hydrateFromCache();
        }
        return out;
    }
    fn hydrateFromCache(d: *Desktop) void {
        const loaded = bootstrap_cache.load(d.a, d.io, d.config.dir) orelse return;
        defer loaded.deinit(d.a);
        if (loaded.snapshot_json.len > 0 and std.mem.eql(u8, loaded.thread_id, d.store.active_thread)) {
            if (app.protocol.parse(app.protocol.Snapshot, d.a, loaded.snapshot_json)) |parsed| {
                d.store.applySnapshot(parsed, d.store.active_thread) catch {};
                // Keep timeline_cutoff at 0 and mark bootstrap_hydrated so the first live
                // daemon snapshot fetches authoritative state and reconciles without replaying
                // arrival/streaming animations for messages added since the cache was saved.
                d.store.timeline_cutoff = 0;
                d.store.bootstrap_hydrated = true;
                d.store.refresh_snapshot = true;
                d.bootstrap.rememberPersisted(d.a, loaded.thread_id);
            } else |_| {}
        }
        if (loaded.settings_json.len > 0) {
            if (app.protocol.parse(app.protocol.SettingsState, d.a, loaded.settings_json)) |parsed| {
                if (d.store.settings) |old| old.deinit();
                d.store.settings = parsed;
                if (d.a.dupe(u8, loaded.settings_json)) |copy| {
                    d.catalog.replaceSettingsJson(d.a, copy);
                } else |_| {}
                d.bootstrap.updateSettings(d.a, loaded.settings_json);
            } else |_| {}
        }
        if (loaded.probe_json.len > 0) {
            data.applyCachedProbe(d, loaded.probe_json);
            d.bootstrap.updateProbe(d.a, loaded.probe_json);
        }
        d.bootstrap.dirty = false;
    }
    /// Serialize a compact cold-start bootstrap snapshot guaranteed to fit within
    /// `bootstrap_cache.max_snapshot_bytes`. Trims the cached timeline to the most
    /// recent tail entries (with `HasOlder = true`) so large historical tool outputs
    /// never freeze `ui-bootstrap-cache.bin` on an outdated snapshot.
    fn serializeBootstrapSnapshotAlloc(a: std.mem.Allocator, snap: app.protocol.Snapshot) !?[]u8 {
        var out = snap;
        out.TimelineDelta = false;
        const full_tl = out.Timeline orelse &.{};
        const max_keep: usize = @min(full_tl.len, 48);
        // Pre-size the tail window from raw entry byte lengths so large tool outputs
        // settle in a single stringify pass instead of repeatedly encoding >4 MiB buffers.
        const pre_budget: usize = (bootstrap_cache.max_snapshot_bytes * 3) / 4;
        var est_bytes: usize = 0;
        var keep: usize = 0;
        while (keep < max_keep) {
            const entry = full_tl[full_tl.len - 1 - keep];
            const strings = entry.ID.len + entry.Title.len + entry.Text.len + entry.OutputHead.len + entry.OutputTail.len;
            if (strings >= bootstrap_cache.max_snapshot_bytes) break;
            const entry_bytes = strings + 256;
            if (keep > 0 and est_bytes + entry_bytes > pre_budget) break;
            est_bytes += entry_bytes;
            keep += 1;
        }
        // Escaping and nested attachment fields can exceed the estimate by
        // many MiB. Bound the writer itself and reuse its storage when cutting
        // the tail, even when the very last entry cannot fit.
        const limit = bootstrap_cache.max_snapshot_bytes;
        var storage = try a.alloc(u8, @min(limit, est_bytes + 64 * 1024));
        errdefer a.free(storage);
        while (true) {
            if (keep < full_tl.len) {
                out.Timeline = full_tl[full_tl.len - keep ..];
                out.HasOlder = true;
            } else {
                out.Timeline = snap.Timeline;
                out.HasOlder = snap.HasOlder;
            }
            var writer = std.Io.Writer.fixed(storage);
            if (std.json.Stringify.value(out, .{ .emit_null_optional_fields = false }, &writer)) {
                return try a.realloc(storage, writer.end);
            } else |err| switch (err) {
                error.WriteFailed => if (storage.len < limit) {
                    storage = try a.realloc(storage, limit);
                    continue;
                },
            }
            if (keep == 0) {
                a.free(storage);
                return null;
            }
            keep = if (keep > 1) keep / 2 else 0;
        }
    }

    fn maybeFlushBootstrapAsync(d: *Desktop, force_idle: bool) void {
        d.bootstrap.pollFinished();
        if (d.bootstrap.isSaving()) return;
        const busy = d.store.active_runs.len > 0 or d.work.timeline.isCompletionAnimating(d.c.now);
        if (busy) {
            d.last_run_active_at = d.c.now;
            return;
        }
        if (!(d.config.persist and d.bootstrap.dirty and d.store.connected and !d.catalog.first_snapshot and
            !d.store.timeline_pending and !d.store.bootstrap_hydrated and d.store.settings != null and d.catalog.runtimes.len > 0))
            return;
        const first_flush = !d.bootstrap.flushed_live;
        const quiet_settled = force_idle or (d.c.now - d.last_run_active_at >= 2.5);
        const idle_flush = quiet_settled and (force_idle or d.c.now - d.bootstrap.last_save_at >= 15.0);
        if (first_flush or idle_flush) {
            d.syncBootstrapSnapshot();
            if (d.bootstrap.saveAsync(d.a, d.io, d.config.dir)) {
                d.bootstrap.flushed_live = true;
                d.bootstrap.last_save_at = d.c.now;
            }
        }
    }

    fn syncBootstrapSnapshot(d: *Desktop) void {
        if (!d.bootstrap.dirty or d.store.timeline_pending or d.store.bootstrap_hydrated) return;
        const snap = d.store.snapshot orelse return;
        if (serializeBootstrapSnapshotAlloc(d.a, snap.value)) |maybe_json| {
            if (maybe_json) |json_bytes| {
                d.bootstrap.updateSnapshotOwned(d.a, d.store.active_thread, json_bytes);
            } else {
                // Never retain an outdated snapshot from an earlier session when the
                // current live snapshot cannot fit within the bootstrap cache budget.
                d.bootstrap.clearSnapshot(d.a);
            }
        } else |_| {}
    }
    pub fn flushBootstrapCache(d: *Desktop) void {
        if (!d.config.persist or d.config.dir.len == 0) return;
        d.syncBootstrapSnapshot();
        d.bootstrap.save(d.a, d.io, d.config.dir);
        d.c.text.fonts.saveFallbackCache(d.io, d.config.dir);
    }
    pub fn refreshWallpapers(d: *Desktop) void {
        d.wallpaper.invalidate();
        for (d.custom_wallpapers) |wp| {
            d.a.free(wp.ref);
            d.a.free(wp.name);
        }
        if (d.custom_wallpapers.len > 0) d.a.free(d.custom_wallpapers);
        d.custom_wallpapers = &.{};
        if (d.config.dir.len == 0) return;
        const paths = wallpapers.listSaved(d.a, d.io, d.config.dir) catch return;
        defer d.a.free(paths);
        if (paths.len == 0) return;
        var list: std.ArrayList(settings.CustomWallpaper) = .empty;
        errdefer {
            for (list.items) |wp| {
                d.a.free(wp.ref);
                d.a.free(wp.name);
            }
            list.deinit(d.a);
        }
        for (paths, 0..) |path, idx| {
            const label = d.a.dupe(u8, std.fs.path.basename(path)) catch {
                for (paths[idx..]) |rem| d.a.free(rem);
                break;
            };
            list.append(d.a, .{ .ref = path, .name = label }) catch {
                d.a.free(label);
                for (paths[idx..]) |rem| d.a.free(rem);
                break;
            };
        }
        d.custom_wallpapers = list.toOwnedSlice(d.a) catch {
            for (list.items) |wp| {
                d.a.free(wp.ref);
                d.a.free(wp.name);
            }
            list.deinit(d.a);
            return;
        };
    }
    pub fn deinit(d: *Desktop) void {
        d.prefs_writer.finish(d.io) catch |err| std.log.warn("layout save failed: {s}", .{@errorName(err)});
        d.external_opener.jobs.cancel(d.io);
        d.clearWave();
        _ = d.dock_icon.finish(null);
        if (d.window != null) platform.setNotificationHandlers(null, null, null, null);
        d.fs_watcher.deinit();
        d.joinStarter();
        if (d.settings_thread) |t| t.join();
        for (d.settings_icons) |icon| if (icon) |bitmap| bitmap.deinit(d.a);
        if (d.worker) |worker| {
            worker.destroy();
            d.worker = null;
        }
        data.stopTerminal(d);
        d.studio.deinit();
        d.bots.deinit();
        d.project_drafts.deinit(d.a);
        d.agentic.deinit(d.a);
        d.pane.deinit();
        if (d.c.renderer) |renderer| d.work.deinitImages(renderer);
        d.work.deinit();
        d.modal.deinit();
        d.catalog.deinit(d.a);
        d.bootstrap.deinit(d.a);
        d.notifications.deinit();
        d.mermaid_cache.deinit();
        for (d.os_fonts) |f| d.a.free(f);
        if (d.os_fonts.len > 0) d.a.free(d.os_fonts);
        for (d.os_fonts_pending) |f| d.a.free(f);
        if (d.os_fonts_pending.len > 0) d.a.free(d.os_fonts_pending);
        for (d.custom_wallpapers) |wp| {
            d.a.free(wp.ref);
            d.a.free(wp.name);
        }
        if (d.custom_wallpapers.len > 0) d.a.free(d.custom_wallpapers);
        var messages = d.messages.valueIterator();
        while (messages.next()) |msg| msg.deinit();
        d.messages.deinit(d.a);
        var answers = d.async_answers.valueIterator();
        while (answers.next()) |st| st.deinit();
        d.async_answers.deinit(d.a);
        d.store.deinit();
        d.prefs.deinit();
        d.wallpaper.deinit(d.c.renderer);
        d.c.deinit();
    }
    pub fn bind(d: *Desktop, window: ?*Window) void {
        d.window = window;
        d.c.window = window;
        if (window) |wnd| {
            d.c.clipboard = .{ .context = wnd, .read = platform.clipboardRead, .write = platform.clipboardWrite };
            platform.setNotificationHandlers(wnd, d, onNotifyOutcome, onNotifyClick);
        }
        d.fs_watcher.setWake(wake, window);
        d.modal.prefs = d.prefs.value;
        d.store.on_result = data.completion;
        d.store.result_context = d;
        d.pane.sink = .{ .context = d, .dispatch = workspaceSink };
        d.pane.files.refresh_changes = refreshChanges;
        const ws_images = workspace.markdown_preview.ImageResolver{
            .context = d,
            .resolve = resolveWorkspaceImage,
            .open_lightbox = openWorkspaceLightbox,
            .open_link = openWorkspaceLink,
        };
        d.pane.files.images = ws_images;
        d.pane.git.images = ws_images;
        d.pane.git.reopen_issue = reopenIssue;
        d.pane.browser.remember_media = rememberMedia;
        d.studio.action_context = d;
        d.studio.on_action = studioSink;
        d.bots.view.action_context = d;
        d.bots.view.on_action = bots.sink;
        d.studio.dag.launch_flow = launchDagFlow;
        d.studio.dag.plugin_command = dagPluginCommand;
        d.studio.dag.save_plugin = saveDagPlugin;
        d.work.mermaid_bitmap_ctx = d;
        d.work.mermaid_bitmap_lookup = lookupMermaidBitmap;
    }
    fn lookupMermaidBitmap(ctx: ?*anyopaque, hash: u64, dark: bool) ?Str {
        const d: *Desktop = @ptrCast(@alignCast(ctx orelse return null));
        return d.mermaid_cache.paths.get(hash ^ @as(u64, @intFromBool(dark)));
    }
    pub fn activeWorkspaceRoot(d: *const Desktop) Str {
        const snap = (d.store.snapshot orelse return "").value;
        for (snap.Threads orelse &.{}) |thread| {
            if (wb.same(thread.ID, d.store.active_thread) and (thread.Worktree.len != 0 or wb.same(thread.WorkspaceMode, "agenticfs"))) return thread.Worktree;
        }
        for (snap.Projects orelse &.{}) |pr| {
            if (wb.same(pr.ID, d.store.active_project) and pr.Path.len != 0) return pr.Path;
        }
        return "";
    }
    fn resolveWorkspaceImagePath(d: *Desktop, a: std.mem.Allocator, doc_path: Str, raw_url: Str) !?Str {
        const trimmed = std.mem.trim(u8, raw_url, " \t\r\n");
        if (trimmed.len == 0) return null;
        if (std.ascii.startsWithIgnoreCase(trimmed, "https://")) return trimmed;
        if (std.mem.indexOf(u8, trimmed, "://") != null and !std.ascii.startsWithIgnoreCase(trimmed, "file://")) return null;
        const projects = if (d.store.snapshot) |snap| snap.value.Projects orelse &.{} else &.{};
        if (std.ascii.startsWithIgnoreCase(trimmed, "file://") or std.mem.startsWith(u8, trimmed, "~/") or std.fs.path.isAbsolute(trimmed)) {
            const ext = wb.markdown_view.externalFile(a, d.activeWorkspaceRoot(), projects, trimmed) catch return null;
            return ext.path;
        }
        var clean = trimmed;
        if (std.mem.indexOfAny(u8, clean, "?#")) |q| clean = clean[0..q];
        if (clean.len == 0) return null;
        const decoded = std.Uri.percentDecodeInPlace(try a.dupe(u8, clean));
        const root = d.activeWorkspaceRoot();
        if (root.len == 0) return null;
        // Support multi-folder workspace aliases if `doc_path` starts with `<alias>/...`.
        var base_root = root;
        var rel_doc = doc_path;
        if (d.store.snapshot) |snap| {
            for (snap.value.Projects orelse &.{}) |pr| {
                if (!wb.same(pr.ID, d.store.active_project)) continue;
                for (pr.Folders orelse &.{}) |folder| {
                    if (folder.Alias.len == 0 or folder.Path.len == 0) continue;
                    if (rel_doc.len > folder.Alias.len and std.mem.startsWith(u8, rel_doc, folder.Alias) and
                        (rel_doc[folder.Alias.len] == '/' or rel_doc[folder.Alias.len] == '\\'))
                    {
                        base_root = folder.Path;
                        rel_doc = rel_doc[folder.Alias.len + 1 ..];
                        break;
                    }
                }
                break;
            }
        }
        const doc_dir = std.fs.path.dirname(rel_doc) orelse "";
        const joined = if (doc_dir.len > 0)
            try std.fs.path.resolveAlloc(a, &.{ base_root, doc_dir, decoded })
        else
            try std.fs.path.resolveAlloc(a, &.{ base_root, decoded });
        return joined;
    }
    fn resolveWorkspaceImage(ctx: ?*anyopaque, c: *w.UiContext, doc_path: Str, raw_url: Str) anyerror!?workspace.markdown_preview.ImageTex {
        const d: *Desktop = @ptrCast(@alignCast(ctx orelse return null));
        const cache = if (d.work.images) |*im| im else return null;
        const path = (try d.resolveWorkspaceImagePath(c.temp(), doc_path, raw_url)) orelse return null;
        const tex = (try cache.get(c, path, .inline_view)) orelse return null;
        return .{
            .handle = tex.handle,
            .width = tex.width,
            .height = tex.height,
            .original_width = tex.original_width,
            .original_height = tex.original_height,
            .is_svg = tex.is_svg,
        };
    }
    fn openWorkspaceLightbox(ctx: ?*anyopaque, c: *w.UiContext, doc_path: Str, raw_url: Str, alt: Str, box: w.Rect, key: u64) void {
        const d: *Desktop = @ptrCast(@alignCast(ctx orelse return));
        const path = (d.resolveWorkspaceImagePath(c.temp(), doc_path, raw_url) catch return) orelse return;
        const title = if (alt.len > 0) alt else std.fs.path.basename(path);
        d.work.lightbox.openImageFrom(path, title, box, 8, key, 0);
        d.work.lightbox.setOpenInput(c.focus_visible);
        c.requestFrame();
    }
    fn openWorkspaceLink(ctx: ?*anyopaque, raw_url: Str) void {
        const d: *Desktop = @ptrCast(@alignCast(ctx orelse return));
        const trimmed = std.mem.trim(u8, raw_url, " \t\r\n");
        if (trimmed.len == 0) return;
        // Switching the panel can destroy the Markdown snippet being painted.
        // Dispatch after finishFrame, alongside links from the chat timeline.
        d.workspace_link = d.c.temp().dupe(u8, trimmed) catch |err| return d.noticeError(err);
    }
    fn workspaceSink(ptr: ?*anyopaque, action: workspace.WorkspaceAction) void {
        const d: *Desktop = @ptrCast(@alignCast(ptr.?));
        actions.workspaceAction(d, action) catch |err| d.noticeError(err);
    }
    fn refreshChanges(ptr: ?*anyopaque) void {
        const d: *Desktop = @ptrCast(@alignCast(ptr.?));
        d.pane.files.refreshing = true;
        d.rpc("changes", app.protocol.FileParams{ .ProjectID = d.store.active_project, .ThreadID = d.store.active_thread }) catch |err| {
            d.pane.files.refreshing = false;
            d.notice(@errorName(err));
        };
    }
    fn reopenIssue(ptr: ?*anyopaque, number: i64) void {
        workspaceSink(ptr, .{ .github_reopen_issue = number });
    }
    fn rememberMedia(ptr: ?*anyopaque, reply: workspace.BrowserPermissionReply) void {
        workspaceSink(ptr, .{ .browser_permission_reply = reply });
    }
    fn launchDagFlow(ptr: ?*anyopaque, wf: app.protocol.DagWorkflow, agent: []const u8, goal: []const u8) void {
        const d: *Desktop = @ptrCast(@alignCast(ptr.?));
        d.rpc("dag.run.start", .{
            .project_id = dagProjectId(d),
            .target = wf.id,
            .kind = "flow",
            .lead_agent = agent,
            .goal = goal,
            .caller_thread_id = d.store.active_thread,
        }) catch |err| d.notice(@errorName(err));
    }
    fn dagPluginCommand(ptr: ?*anyopaque, cmd: studio.dag_canvas.PluginCommand, plug: app.protocol.NodePlugin) void {
        const d: *Desktop = @ptrCast(@alignCast(ptr.?));
        switch (cmd) {
            .create => d.rpc("dag.node.save", .{
                .id = "custom_node",
                .name = "Custom Node",
                .category = "custom",
                .version = "0.1.0",
                .description = "",
            }) catch |err| d.notice(@errorName(err)),
            .test_run => d.rpc("dag.node.test", plug) catch |err| d.notice(@errorName(err)),
            .delete => d.rpc("dag.node.delete", .{ .id = plug.id }) catch |err| d.notice(@errorName(err)),
        }
    }
    fn saveDagPlugin(ptr: ?*anyopaque, plug: app.protocol.NodePlugin) void {
        const d: *Desktop = @ptrCast(@alignCast(ptr.?));
        d.rpc("dag.node.save", plug) catch |err| d.notice(@errorName(err));
    }
    fn studioSink(ptr: ?*anyopaque, action: studio.StudioAction) void {
        const d: *Desktop = @ptrCast(@alignCast(ptr.?));
        actions.studioAction(d, action) catch |err| d.notice(@errorName(err));
    }
    fn onNotifyOutcome(ptr: ?*anyopaque, tag: u64, outcome: platform.NotifyOutcome) void {
        const d: *Desktop = @ptrCast(@alignCast(ptr orelse return));
        d.notifications.recordOutcome(tag, outcome);
    }
    fn onNotifyClick(ptr: ?*anyopaque, notif_id: []const u8) void {
        const d: *Desktop = @ptrCast(@alignCast(ptr orelse return));
        d.notifications.recordClick(notif_id);
    }
    pub fn drainNotifications(d: *Desktop) void {
        var outcomes: std.ArrayList(notifications.DrainedOutcome) = .empty;
        defer outcomes.deinit(d.a);
        d.notifications.takePendingOutcomes(&outcomes, d.a);
        for (outcomes.items) |ev| {
            if (ev.denied_changed) {
                d.modal.data.notification_permission_denied = d.notifications.os_denied;
                d.c.requestFrame();
            }
            if (ev.is_test) {
                switch (ev.outcome) {
                    .ok => d.noticeKind(.info, d.modal.local("Test notification sent", "已发送测试通知")),
                    .denied => d.noticeKind(.err, d.modal.local("System notifications are disabled for Kephal", "系统已禁用 Kephal 通知权限")),
                    .unavailable => d.noticeKind(.err, d.modal.local("Desktop notifications are unavailable in this environment", "当前环境暂不支持系统桌面通知")),
                }
            }
        }
        var clicks: std.ArrayList([]u8) = .empty;
        defer {
            for (clicks.items) |tid| d.a.free(tid);
            clicks.deinit(d.a);
        }
        d.notifications.takePendingClicks(&clicks, d.a);
        for (clicks.items) |tid| {
            d.focusNotifiedThread(tid);
        }
    }
    pub fn focusNotifiedThread(d: *Desktop, thread_id: Str) void {
        if (d.window) |wnd| wnd.bringToFront();
        const trimmed = std.mem.trim(u8, thread_id, " \t\r\n");
        if (trimmed.len == 0) {
            d.c.requestFrame();
            return;
        }
        if (d.store.snapshot) |snap| {
            for (snap.value.Threads orelse &.{}) |t| {
                if (std.mem.eql(u8, t.ID, trimmed)) {
                    d.notifications.clearPendingThread(trimmed);
                    d.modal.palette.open = false;
                    d.modal.picker.open = false;
                    d.modal.open = false;
                    bots.leave(d);
                    d.work.mode = .chat;
                    d.work.surface = .desktop;
                    d.select(t.ProjectID, t.ID) catch {};
                    d.c.requestFrame();
                    return;
                }
            }
        }
        d.notifications.setPendingThread(trimmed);
        d.store.refresh_snapshot = true;
        d.c.requestFrame();
    }
    pub fn consumePendingNotifiedThread(d: *Desktop) void {
        const pending = d.notifications.peekPendingThread() orelse return;
        if (d.store.snapshot) |snap| {
            for (snap.value.Threads orelse &.{}) |t| {
                if (std.mem.eql(u8, t.ID, pending)) {
                    const tid_copy = d.a.dupe(u8, pending) catch return;
                    defer d.a.free(tid_copy);
                    d.focusNotifiedThread(tid_copy);
                    return;
                }
            }
        }
    }
    pub fn wake(ptr: ?*anyopaque) void {
        const wnd: *Window = @ptrCast(@alignCast(ptr orelse return));
        wnd.postWake();
    }
    pub fn connect(d: *Desktop) !void {
        d.worker = try app.worker.AsyncWorker.create(d.a, .{ .io = d.io, .data_dir = d.config.dir }, .{
            .decode_allocator = d.config.decode_allocator,
            .wake_fn = wake,
            .wake_context = d.window,
        });
        try d.ensure(.startup);
    }
    pub fn attachEarlyWorker(d: *Desktop, worker: *app.worker.AsyncWorker, snapshot_ticket: ?u64, files_ticket: ?u64) !void {
        d.adoptWorker(worker, snapshot_ticket, files_ticket);
        try d.ensure(.startup);
    }
    fn adoptWorker(d: *Desktop, worker: *app.worker.AsyncWorker, snapshot_ticket: ?u64, files_ticket: ?u64) void {
        d.worker = worker;
        if (snapshot_ticket) |ticket| {
            d.store.pending_snapshot = ticket;
            d.store.refresh_snapshot = false;
        }
        if (files_ticket) |ticket| {
            if (d.work.workspace_open and d.work.surface.chrome().workspace_pane and d.pane.tab == .files) {
                d.files_refresh_ticket = ticket;
                d.pane.files.files_refreshing = true;
            }
        }
    }
    fn joinStarter(d: *Desktop) void {
        const thread = d.starter orelse return;
        thread.join();
        d.starter = null;
        const early = d.early_start orelse return;
        d.early_start = null;
        d.start_error = early.err;
        if (early.worker) |worker| {
            early.worker = null;
            // A user can switch projects or threads while a slow daemon is
            // starting. Never let its original ticket replace that selection.
            const current = std.mem.eql(u8, d.store.active_thread, early.thread_id) and
                std.mem.eql(u8, d.store.active_project, early.project);
            d.adoptWorker(worker, if (current) early.snapshot else null, if (current) early.files else null);
        }
    }
    const Launch = enum { startup, restart, recover };

    pub fn ensure(d: *Desktop, mode: Launch) !void {
        if (d.quit or d.starter != null) return;
        d.start_done.store(false, .release);
        d.starter = try std.Thread.spawn(app.worker_thread, startDaemon, .{ d, mode });
    }
    fn startDaemon(d: *Desktop, mode: Launch) void {
        d.start_error = null;
        if (mode == .restart) {
            app.daemon.startAfterShutdown(d.a, d.config.daemon_exe, d.config.dir, d.restart_pid) catch |err| {
                d.start_error = err;
            };
        } else {
            // Reconnection must never replace a live daemon, even if it is older.
            const build = if (mode == .recover) "" else d.store.local_build;
            app.daemon.ensureDaemonWithBuild(d.a, d.config.daemon_exe, d.config.dir, build) catch |err| {
                d.start_error = err;
            };
        }
        d.start_done.store(true, .release);
        wake(d.window);
    }
    /// Close our worker/terminal sockets first, then shut down the backend daemon iff it has no
    /// active tasks/runs/terminals and no other connected clients.
    pub fn shutdownDaemonIfIdle(d: *Desktop) void {
        d.joinStarter();
        data.stopTerminal(d);
        if (d.worker) |worker| {
            worker.destroy();
            d.worker = null;
        }
        if (d.store.active_runs.len > 0) return;
        _ = app.daemon.shutdownIfIdle(d.a, d.io, d.config.dir);
    }
    pub fn drain(d: *Desktop) !void {
        d.awakened = false;
        if (d.wallpaper.ready()) d.c.requestFrame();
        if (d.external_opener.takeError()) |err| d.noticeError(err);
        if (@import("builtin").os.tag == .macos and d.dock_icon.thread != null and d.dock_icon.ready.load(.acquire)) {
            if (d.window) |wnd| d.syncAppIcon(wnd, d.c.palette);
        }
        if (d.work.images) |*cache| {
            if (cache.takeRedraw()) d.c.requestFrame();
        }
        if (d.starter != null and (if (d.early_start) |early| early.done.load(.acquire) else d.start_done.load(.acquire))) {
            d.joinStarter();
            if (d.start_error) |err| {
                if (d.restart_phase == .launching) {
                    d.restart_phase = .idle;
                    var nbuf: [256]u8 = undefined;
                    const prefix = app.i18n.tr(d.modal.language(), .restart_failed);
                    const msg = std.fmt.bufPrint(&nbuf, "{s}: {s}", .{ prefix, @errorName(err) }) catch prefix;
                    d.noticeKind(.err, msg);
                } else if (!d.recovering and !data.isTransientDaemonError(err)) {
                    d.notice(@errorName(err));
                }
            } else {
                if (d.restart_phase == .launching) {
                    d.restart_phase = .reconnecting;
                    d.restart_ping_retried = false;
                    d.restart_info_rev = d.store.info_revision;
                    d.reconnect_deadline_ms = std.Io.Clock.awake.now(d.io).toMilliseconds() + 15_000;
                }
                d.store.refresh_info = true;
                if (d.store.pending_snapshot == null) d.store.refresh_snapshot = true;
                d.store.refresh_settings = true;
                if (d.catalog.runtimes.len == 0) d.catalog.catalog_refresh = true;
                d.pane_reload_retries = 0;
                d.pane_reload_after_ms = 0;
                if (d.work.workspace_open and d.work.surface.chrome().workspace_pane and
                    (d.pane_reload_pending or (d.pane.tab == .files and !d.files_loaded_live and d.files_refresh_ticket == 0)))
                {
                    d.pane_reload_pending = true;
                }
            }
            d.c.requestFrame();
        }
        if (d.settings_thread != null and d.settings_ready.load(.acquire)) {
            d.adoptSettingsAssets();
            if (d.modal.open) d.c.requestFrame();
        }
        const drain_t0 = d.c.beginLap();
        d.drainNotifications();
        if (d.worker) |q| {
            const before = d.store.dirty_any;
            _ = try data.drainStore(d, q);
            d.warmSidebar(q);
            // A shutdown reply may race the startup/recovery launcher. Start
            // exactly once after the previous launcher has been joined.
            if (d.restart_phase == .queued and !d.quit and d.starter == null) {
                d.restart_phase = .launching;
                d.ensure(.restart) catch |err| {
                    d.restart_phase = .idle;
                    d.noticeKind(.err, app.i18n.tr(d.modal.language(), .restart_failed));
                    return err;
                };
            }
            // A successful poll in the same batch supersedes an earlier failure.
            if (d.recovery_due and !d.quit and !d.store.connected and d.restart_phase == .idle and d.starter == null) {
                if (!d.recovering) d.c.requestFrame();
                d.recovering = true;
                d.ensure(.recover) catch |err| d.notice(@errorName(err));
            }
            d.recovery_due = false;
            if (before != d.store.dirty_any) d.c.requestFrame();
        }
        data.syncSubagentTimeline(d) catch |err| d.notice(@errorName(err));
        d.drainNotifications();
        d.maybeFlushBootstrapAsync(false);
        try data.drainTerminal(d);
        try data.drainFileWatcher(d);
        data.syncFileWatcher(d);
        if (d.c.profiler.enabled) d.c.profiler.addPendingDrainTicks(platform.now() - drain_t0);
    }
    pub fn rpc(d: *Desktop, method: Str, value: anytype) !void {
        const ticket = d.submit(method, value) catch |err| {
            if (data.gitHubLoad(d, method)) |load| {
                load.* = .{ .status = .failed };
                d.c.requestFrame();
            }
            return err;
        };
        if (data.gitHubLoad(d, method)) |load| {
            load.* = .{ .ticket = ticket, .status = .loading, .started = d.c.now, .filter = d.pane.git.hub_state };
            d.c.requestFrame();
        }
        if (data.selectsOnReply(method)) d.navigation_ticket = ticket;
        if (wb.same(method, "providers.quotas")) data.quotaSubmitted(d);
    }
    pub fn generateTitle(d: *Desktop, thread_id: Str, first: ?struct { prompt: Str, title: Str }) !void {
        const jobs = &d.work.title_jobs;
        try jobs.ensureUnusedCapacity(d.a, 1);
        const ticket = try d.submit("thread.generate_title", .{
            .ThreadID = thread_id,
            .Prompt = if (first) |msg| msg.prompt else "",
            .ExpectedTitle = if (first) |msg| msg.title else "",
            .Force = first == null,
        });
        const key = wb.keyId(wb.id("title.job"), thread_id);
        jobs.putAssumeCapacity(ticket, key);
        if (first != null) d.work.new_title = .{ .key = key, .at = d.c.now };
        d.c.requestFrame();
    }
    pub fn submit(d: *Desktop, method: Str, value: anytype) !u64 {
        return d.submitWithTimeout(method, value, if (data.gitHubLoad(d, method) != null) 15000 else 45000);
    }

    pub fn submitWithTimeout(d: *Desktop, method: Str, value: anytype, timeout_ms: u32) !u64 {
        const q = d.worker orelse return error.DaemonOffline;
        const params = if (@TypeOf(value) == @TypeOf(.{})) struct {}{} else value;
        const json = try std.json.Stringify.valueAlloc(d.a, params, .{ .emit_null_optional_fields = false });
        defer d.a.free(json);
        var id: [64]u8 = undefined;
        d.request_id += 1;
        const cmd = try std.fmt.bufPrint(&id, "{s}-{d}", .{ d.attachment, d.request_id });
        const bound = try @import("agenticfs.zig").params(d, method, json);
        defer if (bound) |bytes| d.a.free(bytes);
        return q.submit(method, cmd, bound orelse json, timeout_ms);
    }
    pub fn projectName(d: *const Desktop, project_id: Str) Str {
        if (d.store.snapshot) |snap| {
            for (snap.value.Projects orelse &.{}) |proj| {
                if (std.mem.eql(u8, proj.ID, project_id)) return proj.Name;
            }
        }
        return "";
    }

    /// Exact Go UI `deriveSessionTitle` (`5a69be4:internal/ui/actions_session.go:1120`):
    /// first non-empty line with leading `#-*•> ` stripped, truncated at 36 UTF-8 codepoints + `…`.
    pub fn deriveSessionTitleAlloc(a: std.mem.Allocator, prompt: Str, fallback: Str) ![]u8 {
        var i: usize = 0;
        while (i < prompt.len) {
            var j = i;
            while (j < prompt.len and prompt[j] != '\n' and prompt[j] != '\r') : (j += 1) {}
            var line = std.mem.trim(u8, prompt[i..j], " \t");
            while (line.len > 0) {
                if (std.mem.startsWith(u8, line, "\xE2\x80\xA2")) {
                    line = line[3..];
                } else switch (line[0]) {
                    '#', '-', '*', '>', ' ' => line = line[1..],
                    else => break,
                }
            }
            line = std.mem.trim(u8, line, " \t");
            if (line.len > 0) {
                var cp_count: usize = 0;
                var idx: usize = 0;
                while (idx < line.len) {
                    const seq_len = std.unicode.utf8ByteSequenceLength(line[idx]) catch 1;
                    const step = if (idx + seq_len <= line.len) seq_len else 1;
                    if (cp_count == 36) {
                        return std.fmt.allocPrint(a, "{s}\xE2\x80\xA6", .{line[0..idx]});
                    }
                    cp_count += 1;
                    idx += step;
                }
                return a.dupe(u8, line);
            }
            i = j + 1;
            if (j + 1 < prompt.len and prompt[j] == '\r' and prompt[j + 1] == '\n') i = j + 2;
        }
        return a.dupe(u8, fallback);
    }

    fn resolvedNewThreadTarget(d: *Desktop, project: Str) data.ThreadTarget {
        if (d.work.compose.has_resolved) {
            return .{
                .runtime = d.work.compose.resolvedRuntime(),
                .model = d.work.compose.resolvedModel(),
                .provider = d.work.compose.resolvedProvider(),
                .effort = d.work.compose.resolvedEffort(),
            };
        }
        return data.newThreadDefaults(d, project);
    }

    fn syncNewThreadPrefs(d: *Desktop, project: Str, target: data.ThreadTarget) !void {
        if (!d.work.compose.has_resolved) return;
        // An inherited choice is local to this project. Explicit picker actions
        // already update the user's last selection.
        if (d.store.snapshot) |snap| for (snap.value.Projects orelse &.{}) |pr| {
            if (wb.same(pr.ID, project) and (pr.DefaultRuntime.len > 0 or pr.DefaultModel.len > 0 or pr.DefaultEffort.len > 0)) return;
        };
        const pref = &d.prefs.value;
        if (!wb.same(pref.LastRuntime, target.runtime) or
            !wb.same(pref.LastModel, target.model) or
            !wb.same(pref.LastProvider, target.provider) or
            !wb.same(pref.LastEffort, target.effort))
        {
            pref.LastRuntime = try d.own(target.runtime);
            pref.LastModel = try d.own(target.model);
            pref.LastProvider = try d.own(target.provider);
            pref.LastEffort = try d.own(target.effort);
            d.changed();
        }
    }

    pub fn createThread(d: *Desktop, project: Str) !void {
        const target = d.resolvedNewThreadTarget(project);
        try d.syncNewThreadPrefs(project, target);
        try d.rpc("thread.create", app.protocol.CreateParams{
            .ProjectID = project,
            .Runtime = target.runtime,
            .Model = target.model,
            .Effort = target.effort,
            .PermissionMode = d.new_perm_mode,
            .ServiceTier = d.new_service_tier,
            .Orchestrator = if (std.mem.eql(u8, target.runtime, "agy")) d.new_orchestrator else null,
            .WorkspaceMode = d.work.workspace_mode,
        });
    }

    pub fn createThreadForMessage(d: *Desktop, project: Str, msg: app.protocol.TextParams) !void {
        const text = std.mem.trim(u8, msg.Text, " \t\r\n");
        var fb_buf: [192]u8 = undefined;
        var title_fallback: Str = d.projectName(project);
        if (text.len == 0) {
            if (msg.Delegations != null and msg.Delegations.?.len > 0 and (msg.Skills == null or msg.Skills.?.len == 0) and (msg.Attachments == null or msg.Attachments.?.len == 0)) {
                title_fallback = std.fmt.bufPrint(&fb_buf, "@{s}", .{msg.Delegations.?[0].agent}) catch title_fallback;
            } else if (msg.Skills != null and msg.Skills.?.len > 0) {
                title_fallback = std.fmt.bufPrint(&fb_buf, "${s}", .{msg.Skills.?[0].name}) catch title_fallback;
            } else if (msg.Attachments != null and msg.Attachments.?.len > 0) {
                title_fallback = d.work.tr("Attachment message", "附件消息");
            }
        }
        const title = try deriveSessionTitleAlloc(d.a, text, title_fallback);
        defer d.a.free(title);
        const target = d.resolvedNewThreadTarget(project);
        try d.syncNewThreadPrefs(project, target);
        try d.rpc("thread.create", app.protocol.CreateParams{
            .ProjectID = project,
            .Title = title,
            .Runtime = target.runtime,
            .Model = target.model,
            .Effort = target.effort,
            .PermissionMode = d.new_perm_mode,
            .ServiceTier = d.new_service_tier,
            .Orchestrator = if (std.mem.eql(u8, target.runtime, "agy")) d.new_orchestrator else null,
            .WorkspaceMode = d.work.workspace_mode,
        });
    }

    pub fn send(d: *Desktop, project: Str, msg: app.protocol.TextParams, steer: bool) anyerror!void {
        errdefer d.work.compose.restore(d.a, project, msg) catch {};
        if (project.len == 0 and msg.ThreadID.len == 0) {
            try d.modal.showProjectPicker();
            return error.SelectProject;
        }
        const bytes = try std.json.Stringify.valueAlloc(d.a, Message{ .project = project, .params = msg }, .{});
        defer d.a.free(bytes);
        const saved = try app.protocol.parse(Message, d.a, bytes);
        errdefer saved.deinit();
        try d.messages.ensureUnusedCapacity(d.a, 1);
        if (msg.ThreadID.len == 0) try d.createThreadForMessage(project, msg) else try d.rpc(if (steer) "run.steer" else "run.send", msg);
        d.messages.putAssumeCapacity(d.worker.?.next_ticket - 1, saved);
    }
    /// Track both delivery modes so an error can reopen just this question.
    pub fn sendAsyncAskAnswer(d: *Desktop, answer: app.protocol.TextParams) anyerror!void {
        var params = answer;
        params.ThreadID = wb.fallback(answer.ThreadID, d.store.active_thread);
        params.Text = std.mem.trim(u8, answer.Text, " \t\r\n");
        errdefer d.finishAsyncAnswer(params, false);
        if (params.ThreadID.len == 0 or params.Text.len == 0) return error.InvalidParams;
        const bytes = try std.json.Stringify.valueAlloc(d.a, params, .{});
        defer d.a.free(bytes);
        const saved = try app.protocol.parse(app.protocol.TextParams, d.a, bytes);
        errdefer saved.deinit();
        try d.async_answers.ensureUnusedCapacity(d.a, 1);
        const ticket = try d.submit(if (params.RunID.len > 0) "run.steer" else "run.send", params);
        d.async_answers.putAssumeCapacity(ticket, saved);
    }

    pub fn finishAsyncAnswer(d: *Desktop, params: app.protocol.TextParams, ok: bool) void {
        const reply = params.AskReply orelse return;
        d.work.timeline.finishAsyncAnswer(params.ThreadID, reply, ok);
        d.c.requestFrame();
    }

    /// Edit and resend must always select a specific history entry.
    pub fn branchThread(d: *Desktop, thread_id: Str, entry_id: Str, title: Str, text: ?Str, attachments: ?[]const app.protocol.Attachment) !void {
        const tid = wb.fallback(thread_id, d.store.active_thread);
        if (tid.len == 0) return;
        if (entry_id.len == 0) {
            if (text != null) return error.InvalidParams;
            return d.rpc("thread.fork", .{ .ThreadID = tid, .Latest = true, .Title = title });
        }
        const params = .{ .ThreadID = tid, .EntryID = entry_id, .Before = text != null, .Title = title };
        const body = text orelse return d.rpc("thread.fork", params);
        const msg = app.protocol.TextParams{ .ThreadID = tid, .Text = body, .Attachments = attachments };
        const bytes = try std.json.Stringify.valueAlloc(d.a, Message{ .project = d.store.active_project, .params = msg }, .{});
        defer d.a.free(bytes);
        const saved = try app.protocol.parse(Message, d.a, bytes);
        errdefer saved.deinit();
        try d.messages.ensureUnusedCapacity(d.a, 1);
        try d.rpc("thread.fork", params);
        d.messages.putAssumeCapacity(d.worker.?.next_ticket - 1, saved);
    }
    pub fn notice(d: *Desktop, msg: Str) void {
        d.noticeKind(.err, msg);
    }
    pub fn noticeError(d: *Desktop, err: anyerror) void {
        const msg: Str = switch (err) {
            error.FileOutsideWorkspace => d.work.tr("File is outside the current workspace", "该文件不在当前工作区内"),
            error.InvalidFilePath => d.work.tr("Invalid file path", "无效的文件路径"),
            error.FileNotFound => d.work.tr("File not found", "文件不存在"),
            error.AccessDenied, error.PermissionDenied => d.work.tr("Permission denied to read this file", "没有权限读取该文件"),
            error.NoActiveProject => d.work.tr("No active project", "当前未选择项目"),
            error.OpenLinkFailed => d.work.tr("Failed to open link or file", "无法打开该链接或文件"),
            error.UnsupportedLink => d.work.tr("Unsupported link", "不支持的链接类型"),
            else => @errorName(err),
        };
        d.notice(msg);
    }
    pub fn noticeKind(d: *Desktop, kind: w.Toast.Kind, msg: Str) void {
        d.noticeKindIcon(kind, msg, null);
    }
    pub fn noticeKindIcon(d: *Desktop, kind: w.Toast.Kind, msg: Str, icon: ?w.IconId) void {
        d.toast_kind = kind;
        d.toast_icon = icon;
        d.toast_active = msg.len != 0;
        d.toast_len = @min(msg.len, d.toast.len);
        while (d.toast_len > 0 and !std.unicode.utf8ValidateSlice(msg[0..d.toast_len])) d.toast_len -= 1;
        @memcpy(d.toast[0..d.toast_len], msg[0..d.toast_len]);
        const hold_sec: f64 = switch (kind) {
            .info, .success => 2.3,
            .warning, .err => 3.8,
        };
        d.toast_until = d.c.now + 0.280 + hold_sec;
        d.c.requestFrame();
    }
    pub fn flush(d: *Desktop) !void {
        try d.savePrefs(false);
    }
    pub fn flushAtExit(d: *Desktop) !void {
        // Retry a failed background save with the current layout. Drain
        // first so a slow older replace cannot overwrite the final state.
        d.prefs_writer.finish(d.io) catch {
            d.prefs_dirty = true;
        };
        try d.savePrefs(true);
    }
    fn savePrefs(d: *Desktop, synchronous: bool) !void {
        if (!d.prefs_dirty) return;
        // Until the first live snapshot resolves a stale project, a legacy
        // layout still belongs to whichever project startup actually selects.
        if (!d.catalog.first_snapshot or d.prefs.value.ProjectWorkspaces != null) try project_workspace.save(d);
        if (d.config.persist) {
            if (synchronous)
                try app.prefs.save(d.a, d.io, d.config.dir, d.prefs.value)
            else
                try d.prefs_writer.submit(d.a, d.io, d.config.dir, d.prefs.value);
        }
        d.prefs_dirty = false;
    }
    pub fn own(d: *Desktop, s: Str) !Str {
        return d.prefs.arena.allocator().dupe(u8, s);
    }
    pub fn changed(d: *Desktop) void {
        d.prefs_dirty = true;
        d.c.requestFrame();
    }
    pub fn select(d: *Desktop, project: Str, thread: Str) !void {
        return d.selectImpl(project, thread, false);
    }
    fn warmSidebar(d: *Desktop, queue: *app.worker.AsyncWorker) void {
        if (d.quit or !d.c.scheduler.window_visible or d.overlay() or d.work.surface != .desktop or
            d.work.mode != .chat or d.work.side.list.isActivelyScrolling()) return;
        const rows = &d.work.side.preview_rows;
        d.store.warmTimelines(queue, rows.revision, rows.indices[0..rows.len]);
    }
    pub fn selectInitialProject(d: *Desktop, project: Str, thread: Str) !void {
        return d.selectImpl(project, thread, d.prefs.value.ProjectWorkspaces == null);
    }
    fn selectImpl(d: *Desktop, project: Str, thread: Str, adopt_legacy: bool) !void {
        @import("tailnet.zig").leave(d);
        bots.leave(d);
        if (wb.same(d.store.active_project, project) and wb.same(d.store.active_thread, thread)) {
            if (d.worker) |q| d.navigation_ticket = q.next_ticket;
            return;
        }
        d.terminal_focus_ticket = null;
        const same_workspace = d.store.sharesWorkspace(project, thread);
        const project_changed = !wb.same(d.store.active_project, project);
        if (project_changed and !adopt_legacy) try project_workspace.save(d);
        const prefs = &d.prefs.value;
        const next_project = try d.own(project);
        const next_thread = try d.own(thread);
        if (project_changed) try d.project_drafts.change(d, next_project);
        if (!same_workspace) try d.project_drafts.parkDocument(d);
        d.store.select(next_project, next_thread) catch |err| {
            if (!same_workspace) d.project_drafts.restoreDocument(d);
            return err;
        };
        prefs.Project = next_project;
        prefs.Thread = next_thread;
        d.scope_start = if (d.worker) |q| q.next_ticket else 0;
        if (d.worker) |q| {
            q.cancelSelection();
            d.store.submitPendingSelections(q) catch |err| if (err != error.Stopped) return err;
        }
        d.changed();
        if (project_changed) {
            try d.pane.browser.leaveProject(d.c, d.pane.sink);
            try project_workspace.restore(d);
        }
        try data.scopeChanged(d, same_workspace, project_changed);
    }
    pub fn loadOlderHistoryToSeq(d: *Desktop, target_seq: i64) !void {
        if (d.store.timeline_pending or target_seq >= d.store.oldest_seq) return;
        const queue = d.worker orelse return error.DaemonOffline;
        d.store.requestHistory(queue);
        d.c.requestFrame();
    }

    pub fn refreshSystemAppearance(d: *Desktop) void {
        const appearance = platform.systemAppearance();
        if (d.system_dark != appearance.dark or d.system_reduce_motion != appearance.reduce_motion or
            d.modal.system_reduce_transparency != appearance.reduce_transparency or ui.theme.system_high_contrast != appearance.high_contrast)
        {
            d.c.clearIslands();
            d.c.requestFrame();
        }
        ui.theme.system_high_contrast = appearance.high_contrast;
        d.system_reduce_motion = appearance.reduce_motion;
        d.modal.system_reduce_transparency = appearance.reduce_transparency;
        d.system_dark = appearance.dark;
    }
    fn colorToRgb(col: w.Color) rich.kephal_brand.Rgb {
        var out: rich.kephal_brand.Rgb = undefined;
        for (&out, col[0..3]) |*byte, ch| byte.* = @intFromFloat(@round(std.math.clamp(ch, 0, 1) * 255));
        return out;
    }
    fn brandAccent(pal: ui.theme.Palette) w.Color {
        if (pal.preset == .spring_missive) return if (pal.dark) pal.primary else pal.primary_fill;
        if (pal.primary_fill[3] > 0) return pal.primary_fill;
        if (pal.primary[3] > 0) return pal.primary;
        return pal.accent;
    }
    fn syncAppIcon(d: *Desktop, wnd: *Window, pal: ui.theme.Palette) void {
        const windows = @import("builtin").os.tag == .windows;
        const dpi: u32 = if (windows) wnd.dpi else 0;
        const key = (dpi << 8) | (@as(u32, @backingInt(pal.preset)) << 1) | @intFromBool(pal.dark);
        if (@import("builtin").os.tag == .macos) {
            if (d.dock_icon.thread != null) {
                if (!d.dock_icon.ready.load(.acquire)) return;
                if (d.dock_icon.finish(key)) |rgba| {
                    defer std.heap.page_allocator.free(rgba);
                    wnd.setAppIcon(rgba, 256, 256);
                    d.last_app_icon_key = key;
                    return;
                }
                // Don't retry a failed allocation on every wake.
                if (d.dock_icon.key == key) return;
            }
            if (d.last_app_icon_key == key) return;
            if (d.dock_icon.start(key, pal, wnd)) |_| return else |_| {}
            // If no thread could be started, use the synchronous path below.
        }
        if (d.last_app_icon_key == key) return;
        // The Dock icon's supersampled SVG uses three multi-MiB scratch
        // images just once per theme. Return their pages to macOS as soon
        // as AppKit has copied the final 256 px icon.
        const icon_allocator = if (@import("builtin").os.tag == .macos) std.heap.page_allocator else d.a;
        // Task Manager reads the small window icon independently of the
        // executable icon. Rasterize at both native sizes, including on DPI changes.
        for (0..if (windows) @as(usize, 2) else 1) |index| {
            const small = index == 1;
            const icon_size: u16 = if (windows) wnd.iconSize(small) else 256;
            const rgba = rich.kephal_brand.rasterizeAppIcon(
                icon_allocator,
                icon_size,
                colorToRgb(brandAccent(pal)),
                colorToRgb(pal.canvas),
                colorToRgb(pal.bg2),
                pal.dark,
                @import("builtin").os.tag == .macos,
            ) catch return;
            defer icon_allocator.free(rgba);
            if (windows) wnd.setWindowIcon(rgba, icon_size, small) else wnd.setAppIcon(rgba, icon_size, icon_size);
        }
        if (windows and !wnd.smoke) {
            const notify_key = (@as(u32, @backingInt(pal.preset)) << 1) | @intFromBool(pal.dark);
            if (d.last_notify_icon_key != notify_key) {
                if (rich.kephal_brand.rasterizeNotificationIcon(
                    d.a,
                    256,
                    colorToRgb(brandAccent(pal)),
                )) |rgba| {
                    defer d.a.free(rgba);
                    platform.registerNotificationIcon(rgba, 256, 256);
                    d.last_notify_icon_key = notify_key;
                } else |_| {}
            }
        }
        d.last_app_icon_key = key;
    }
    pub fn overlay(d: *Desktop) bool {
        return d.work.lightbox.open or d.work.subagent_drawer.modal_open or d.modal.open or d.modal.palette.open or d.modal.picker.open or d.bots.view.open;
    }
    // AGY's filtered SVG is expensive at Retina scale. Prepare the exact
    // Agent tiles (wide/compact), provider row and extension filter sizes.
    const settings_icon_sizes = [_]f32{ 26 * 0.62, 22 * 0.62, 26 * 0.56, 14 };

    fn loadSettingsAssets(d: *Desktop, scale: f32, dark: bool) void {
        d.os_fonts_pending = platform.enumerateFontFamilies(d.a) catch &.{};
        for (settings_icon_sizes, &d.settings_icons) |dip, *slot| {
            slot.* = ui.icon_renderer.BrandBitmap.prepare(d.a, "antigravity", dip, scale, dark) catch null;
        }
        d.settings_ready.store(true, .release);
        wake(d.window);
    }
    fn adoptSettingsAssets(d: *Desktop) void {
        if (d.settings_thread) |t| {
            t.join();
            d.settings_thread = null;
        }
        for (&d.settings_icons) |*slot| {
            const bitmap = slot.* orelse continue;
            d.c.icons.cacheBrand(bitmap) catch {};
            bitmap.deinit(d.a);
            slot.* = null;
        }
        if (d.os_fonts_pending.len > 0) {
            for (d.os_fonts) |f| d.a.free(f);
            if (d.os_fonts.len > 0) d.a.free(d.os_fonts);
            d.os_fonts = d.os_fonts_pending;
            d.os_fonts_pending = &.{};
        }
        d.os_fonts_loaded = true;
    }
    /// Share one startup worker for OS fonts and filtered settings icons.
    fn startSettingsPrefetch(d: *Desktop) void {
        if (d.os_fonts_loaded or d.settings_thread != null) return;
        d.settings_ready.store(false, .release);
        const scale = if (d.dpi_scale > 0) d.dpi_scale else 2.0;
        d.settings_thread = std.Thread.spawn(app.worker_thread, loadSettingsAssets, .{ d, scale, d.c.palette.dark }) catch null;
    }
    pub fn ensureOsFonts(d: *Desktop) void {
        if (d.os_fonts_loaded) return;
        if (d.settings_thread != null) {
            if (d.settings_ready.load(.acquire)) d.adoptSettingsAssets();
            return;
        }
        // In live GUI mode, never block the UI thread on first click; enumerate
        // asynchronously and let drain() adopt the list seamlessly.
        if (d.window != null) {
            d.startSettingsPrefetch();
            return;
        }
        d.os_fonts_loaded = true;
        d.os_fonts = platform.enumerateFontFamilies(d.a) catch &.{};
    }
    fn warmTextGlyphs(d: *Desktop, text: Str, px_dip: f32, weight: ui.text.FontWeight) void {
        const scale = if (d.dpi_scale > 0) d.dpi_scale else 2.0;
        const spec: ui.text.FontSpec = .{ .px = px_dip * scale, .weight = weight };
        const view = std.unicode.Utf8View.init(text) catch return;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            if (cp <= 0x20) continue;
            _ = d.c.text.glyph(cp, spec) catch {};
        }
    }
    /// Pre-rasterize model picker icons, brand logos, text glyphs, and transformed
    /// overlay shader pipelines off the Frame 1 critical path so opening the model
    /// list for the first time after cold start renders without a frame hitch.
    pub fn warmupModelPickerUi(d: *Desktop) void {
        const scale = if (d.dpi_scale > 0) d.dpi_scale else 2.0;
        const dark = d.c.palette.dark;
        const lang = d.modal.language();

        // Exact DIP sizes used by model_picker.zig and widgets.modelRow.
        d.c.icons.warmIcon(.history, 15, scale);
        d.c.icons.warmIcon(.star_filled, 14, scale);
        d.c.icons.warmIcon(.star_filled, 11.5, scale);
        d.c.icons.warmIcon(.star, 11.5, scale);
        d.c.icons.warmIcon(.plus, 13, scale);
        d.c.icons.warmIcon(.sliders_horizontal, 10.5, scale);
        d.c.icons.warmIcon(.check, 13, scale);
        d.c.icons.warmIcon(.search, 13.5, scale);
        d.c.icons.warmIcon(.x, 11, scale);

        // Core official runtime & brand logos at rail (19px tile), header (15px tile),
        // model row (18px), and effort badge (12px) sizes.
        for ([_]Str{ "codex", "agy", "claude", "dim", "pi", "opencode" }) |rt| {
            d.c.icons.warmAgentTileBrand(rt, 19, scale, dark);
            d.c.icons.warmAgentTileBrand(rt, 15, scale, dark);
            d.c.icons.warmRuntimeBrand(rt, 12, scale, dark);
            d.c.icons.warmRuntimeBrand(rt, 18, scale, dark);
        }
        for ([_]Str{ "gemini", "openai", "antigravity", "claude", "deepseek", "qwen", "magpie", "opencode" }) |slug| {
            d.c.icons.warmBrandSlug(slug, 18, scale, dark);
        }

        // Also warm currently loaded custom provider badges and top visible model slugs (bounded).
        var extra_warmed: usize = 0;
        if (d.store.settings) |sets| {
            for (sets.value.settings.model_providers orelse &.{}) |prov| {
                if (!prov.enabled or prov.id.len == 0) continue;
                d.c.icons.warmRuntimeBrand(prov.id, 19 * 0.56, scale, dark);
                d.c.icons.warmRuntimeBrand(prov.id, 15 * 0.56, scale, dark);
                for (prov.models orelse &.{}) |m| {
                    if (!m.enabled or m.is_group or m.id.len == 0) continue;
                    const slug = rich.ai_logo.catalogModelBrandSlug(prov.id, m.id, m.name);
                    d.c.icons.warmBrandSlug(slug, 18, scale, dark);
                    extra_warmed += 1;
                    if (extra_warmed >= 12) break;
                }
                if (extra_warmed >= 12) break;
            }
        }
        for (d.work.runtimes) |rt| {
            if (!rt.Available) continue;
            const rt_id = if (rt.ID.len > 0) rt.ID else rt.Name;
            for (rt.Models orelse &.{}) |m| {
                if (m.id.len == 0) continue;
                const prov = if (m.custom_provider_id.len > 0) m.custom_provider_id else rt_id;
                const slug = rich.ai_logo.catalogModelBrandSlug(prov, m.id, m.name);
                d.c.icons.warmBrandSlug(slug, 18, scale, dark);
                extra_warmed += 1;
                if (extra_warmed >= 20) break;
            }
            if (extra_warmed >= 20) break;
        }

        const picker_samples: []const Str = if (lang == .zh_CN) &.{
            "全部模型最近使用收藏搜索模型或供应商默认低中高极高最大双模规划执行",
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-_/() ·",
        } else &.{
            "All models Recent Favorites Search model or provider Default Low Medium High Extra Max Dual",
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-_/() ·",
        };
        for (picker_samples) |sample| {
            d.warmTextGlyphs(sample, 11.5, .medium);
            d.warmTextGlyphs(sample, 12.0, .medium);
            d.warmTextGlyphs(sample, 13.5, .medium);
            d.warmTextGlyphs(sample, 13.5, .semibold);
        }
        // Group count badges use 11 DIP tabular numerals (`tnum = true`).
        var tnum_layout = d.c.text.layoutLines(d.c.temp(), "· 0123456789", .{ .px = 11 * scale, .tnum = true }, 0, .none, false) catch null;
        if (tnum_layout) |*l| l.deinit();

        if (@hasDecl(draw.gpu.Renderer, "prewarmOverlayPipelines")) {
            if (d.c.renderer) |r| r.prewarmOverlayPipelines();
        }
    }
    /// Post-Frame-1 warmup off the critical startup path: starts async OS font
    /// enumeration and pre-rasterizes Settings nav/Appearance and Model Picker
    /// icons, brand logos, glyphs, and overlay pipelines so the very first click
    /// renders with near-zero CPU stall.
    pub fn warmupSettingsUi(d: *Desktop) void {
        d.startSettingsPrefetch();
        wb.cli_stage.warmLaunchpad(d.c);
        const scale = if (d.dpi_scale > 0) d.dpi_scale else 2.0;
        const lang = d.modal.language();
        for (std.enums.values(settings.SettingsTab)) |tab| {
            d.c.icons.warmIcon(tab.icon(), 14.5, scale);
            d.warmTextGlyphs(tab.label(lang), 12.5, .medium);
        }
        for ([_]rich.icons.IconId{ .search, .x, .chevron_down, .image, .upload, .rotate_ccw, .check }) |ic| {
            d.c.icons.warmIcon(ic, 14, scale);
        }
        const common_samples: []const Str = if (lang == .zh_CN) &.{
            "设置应用自定义主题预设浅色深色外观字体排版界面语言与默认工作区行为跟随系统亮色暗色",
            "无壁纸自定义壁纸选择图片粘贴重置玻璃透明模糊度清晰度文字界面字体代码字体语言",
        } else &.{
            "Settings App Agents Appearance System Light Dark Theme Preset Custom wallpaper Language Fonts",
        };
        for (common_samples) |sample| {
            d.warmTextGlyphs(sample, 12.0, .regular);
            d.warmTextGlyphs(sample, 12.5, .medium);
            d.warmTextGlyphs(sample, 14.5, .semibold);
        }
        d.warmupModelPickerUi();
    }
    pub fn settingsTab(d: *Desktop, tab: settings.SettingsTab) !void {
        d.ensureOsFonts();
        d.modal.show(tab);
        d.c.requestFrame();
        try data.loadTab(d, tab);
    }
    pub fn switchMode(d: *Desktop, mode: wb.StudioMode) !void {
        if (mode == .models) return d.settingsTab(.model_providers);
        @import("tailnet.zig").leave(d);
        const mode_changed = d.work.mode != mode;
        bots.leave(d);
        d.work.mode = mode;
        d.studio.deactivate();
        d.c.requestFrame();
        try data.syncTerminal(d);
        d.studio.mode = switch (mode) {
            .dag => .dag_canvas,
            .board => .kanban_board,
            .hud => .hud_dashboard,
            else => return,
        };
        if (mode_changed) {
            d.studio.painted_mode = d.studio.mode;
            d.studio.motion_context = d.c;
            d.studio.mode_enter_at = d.c.now;
        }
        try data.loadStudio(d);
    }
    pub fn stageTerminal(d: *const Desktop) bool {
        return d.work.mode == .chat and d.work.surface.usesSessions();
    }
    pub fn activeCliTab(d: *const Desktop) ?wb.CliTab {
        for (d.work.cli_tabs) |tab| if (wb.same(tab.block_id, d.work.active_cli_block)) return tab;
        return null;
    }
    pub fn activeCliPtyBlock(d: *const Desktop) ?Str {
        if (!d.stageTerminal() or d.work.cli_composing) return null;
        const tab = d.activeCliTab() orelse return null;
        if (wb.same(tab.host_kind, "external") or std.mem.startsWith(u8, tab.block_id, "ext-")) return null;
        return if (wb.same(tab.host_kind, "builtin") or std.mem.startsWith(u8, tab.block_id, "vpty-")) tab.block_id else null;
    }
    pub fn setActiveCliBlock(d: *Desktop, id: Str) !void {
        if (!wb.same(d.prefs.value.ActiveCLIBlockID, id)) {
            d.prefs.value.ActiveCLIBlockID = try d.own(id);
            d.changed();
        }
        d.work.active_cli_block = d.prefs.value.ActiveCLIBlockID;
    }
    pub fn terminalVisible(d: *const Desktop) bool {
        return d.activeCliPtyBlock() != null or (d.work.workspace_open and d.pane.tab == .terminal);
    }
    pub fn focusTerminal(d: *Desktop) void {
        const c = d.c;
        d.terminal_focus_ticket = null;
        if (!c.scheduler.window_focused or d.overlay() or c.layout.focus_trap != null) return;
        const cli = d.activeCliPtyBlock();
        if (cli == null and (!d.terminalVisible() or d.pane.launcher_open)) return;
        if (d.terminal_is_cli != (cli != null) or !wb.same(d.terminal_target, cli orelse data.sessionTerminalTarget(d))) return;
        if (!d.terminal_ready) {
            d.terminal_focus_ticket = d.terminal_attach_ticket;
            return;
        }
        // The first frame with this viewport may not have registered its hit region yet.
        d.pane.terminal.focus_find = false;
        d.pane.terminal.focus_claim = true;
        c.layout.focused = workspace.terminal_view.viewport_id;
        c.requestFrame();
    }
    pub fn subagentPanelOpen(d: *const Desktop) bool {
        return d.work.workspace_open and d.pane.tab == .subagents and !d.pane.launcher_open;
    }
    pub fn subagentInspecting(d: *const Desktop) bool {
        return d.subagentPanelOpen() or d.work.subagent_drawer.modal_open;
    }
    pub fn fileExplorerOpen(d: *const Desktop) bool {
        return !d.work.bot_active and d.work.workspace_open and d.pane.tab == .files and !d.pane.launcher_open;
    }
    fn paintSubagentsInWorkspace(ctx: ?*anyopaque, c: *w.UiContext, bounds: w.Rect) anyerror!void {
        const d: *Desktop = @ptrCast(@alignCast(ctx orelse return));
        d.subagent_pane_jobs = try wb.paintSubagentPanel(c, &d.work, &d.store, bounds);
    }
    // All terminal surfaces share one session, stream and native input region.
    fn releaseWorkspaceTerminal(d: *Desktop) bool {
        if (d.pane.tab == .terminal) {
            d.pane.tab = .files;
            d.prefs.value.WorkspacePage = @backingInt(d.pane.tab);
            return d.work.workspace_open;
        }
        return false;
    }
    /// The only writer of the surface prefs. A launch override (Config.surface) does not come here.
    fn storeSurface(d: *Desktop, next: wb.Surface) void {
        d.work.surface = next;
        d.prefs.value.Surface = next.name();
        d.prefs.value.CLIMode = next.usesSessions();
    }
    pub fn setSurface(d: *Desktop, next: wb.Surface) !void {
        d.terminal_focus_ticket = null;
        const cli = next.usesSessions();
        const reload_files = cli and d.releaseWorkspaceTerminal();
        d.terminal_ensure = next == .terminal and (d.terminal_ensure or d.work.surface != .terminal);
        if (cli) {
            d.work.drawer_open = false;
            d.prefs.value.ShowChecks = false;
        }
        d.storeSurface(next);
        d.changed();
        if (cli) {
            data.stopTerminal(d);
            try data.refreshCliGated(d);
        }
        try d.switchMode(.chat);
        if (reload_files) try data.loadPane(d);
    }
    /// Starts 1 shell when terminal mode has no session. Only an armed `terminal_ensure`
    /// starts it, so a shell exit that leaves 0 tabs shows the empty state.
    pub fn ensureTerminalSession(d: *Desktop) !void {
        if (!d.terminal_ensure) return;
        d.terminal_ensure = false;
        // A spawn that is in flight (the empty card or an earlier start) already gives the session.
        if (d.work.surface == .terminal and d.work.cli_tabs.len == 0 and !d.work.cli_starting) try d.spawnShell();
    }
    fn spawnShell(d: *Desktop) !void {
        try actions.workAction(d, .{ .cli_spawn = .{ .project_id = "", .agent = "shell", .prompt = "" } });
    }
    pub fn toggleDrawer(d: *Desktop) !void {
        d.work.drawer_open = !d.work.drawer_open;
        d.prefs.value.ShowChecks = d.work.drawer_open;
        if (d.work.drawer_open) {
            d.storeSurface(.desktop);
            if (d.worker != null) try d.rpc("git.log", app.protocol.GitLogParams{ .ThreadID = d.store.active_thread, .ProjectID = d.store.active_project, .Dir = d.pane.git.activeRepoDir(), .IncludeBranches = true });
        }
        d.changed();
    }
    pub fn togglePane(d: *Desktop) !void {
        if (d.work.bot_active) {
            d.work.bot_details = !d.work.bot_details_visible;
            d.c.requestFrame();
            return;
        }
        d.work.workspace_open = !d.work.workspace_open;
        d.prefs.value.ShowWorkspace = d.work.workspace_open;
        d.changed();
        try data.loadPane(d);
        if (d.work.workspace_open and d.pane.tab == .terminal) d.focusTerminal();
    }
    fn appChord(key: ui.platform.Key) bool {
        return if (@import("builtin").os.tag == .macos) key.super else key.shift;
    }
    pub fn shortcut(d: *Desktop, key: ui.platform.Key) !bool {
        if (key.code == 27) {
            if (d.work.lightbox.open) d.work.lightbox.close() else if (d.modal.picker.open) d.modal.dismissProjectPicker() else if (d.modal.palette.open) d.modal.palette.open = false else if (d.modal.menu != null) d.modal.menu = null else if (d.modal.open) {
                d.modal.open = false;
                d.modal.confirm_restart = false;
            } else return false;
        } else if (key.primary() and !key.alt and !d.work.lightbox.open) {
            if (d.bots.view.open and !d.modal.open) return false;
            if (key.repeated) return false;
            if (d.catalog.tailnet.on_stage) switch (key.code) {
                'N' => {
                    try @import("tailnet.zig").newCurrent(d);
                    return true;
                },
                'K', 'J', 0xdc => return true,
                else => {},
            };
            // Terminal mode gives a plain Ctrl chord to the shell. App chords need Shift (Cmd on macOS).
            const pty_keys = d.work.surface.chrome().plain_ctrl_to_pty;
            if (pty_keys and !appChord(key)) switch (key.code) {
                'K', 'B', 'J', 'N', 0xdc => return false,
                else => {},
            };
            switch (key.code) {
                'K' => try d.modal.showPalette(),
                0xbc => try d.settingsTab(.appearance),
                'B' => d.work.side.toggle(),
                // Terminal mode has no drawer and no workspace pane.
                'J' => if (!pty_keys) try d.toggleDrawer(),
                0xdc => if (!pty_keys) try d.togglePane(),
                'N' => if (pty_keys) try d.spawnShell() else if (d.work.surface.usesSessions()) return false else try actions.workAction(d, .{ .new_thread = d.store.active_project }),
                // Ctrl+Shift+M (Cmd+Shift+M) toggles between Desktop and Terminal. Plain Ctrl+M stays with the view.
                'M' => if (key.shift) try d.setSurface(if (d.work.surface.usesSessions()) .desktop else .cli) else return false,
                else => return false,
            }
        } else return false;
        d.c.requestFrame();
        return true;
    }
    pub fn browserOwnsKeyboard(d: *Desktop) bool {
        return !d.overlay() and !d.work.bot_active and d.work.workspace_open and !d.work.workspace_rect.isEmpty() and
            d.pane.tab == .browser and !d.pane.launcher_open and d.pane.browser.ownsKeyboard(d.c);
    }

    pub fn event(d: *Desktop, ev: ui.platform.Event) !void {
        const c = d.c;
        switch (ev) {
            .close_requested => {
                if (d.prefs.value.CloseToTray) {
                    if (d.window) |wnd| {
                        if (ui.platform.hideToTray(wnd)) return;
                    }
                }
                d.quit = true;
                return;
            },
            .tray_quit => {
                d.daemon_shutdown_requested = true;
                d.rpc("shutdown", null) catch {};
                d.quit = true;
                return;
            },
            .wake => {
                d.awakened = true;
                return;
            },
            .move => return,
            .resize, .dpi_change => {
                c.requestFrame();
                return;
            },
            .focus_change => |focused| {
                if (focused) d.wallpaper.invalidate();
                if (!focused) d.terminal_focus_ticket = null;
                if (focused and !d.notifications.window_focused) d.catalog.branches_dirty = true;
                d.notifications.window_focused = focused;
                c.scheduler.window_focused = focused;
                c.requestFrame();
            },
            .pointer_down => d.terminal_focus_ticket = null,
            .key_down => |k| {
                if (k.code == @backingInt(w.Key.tab) or k.code == @backingInt(w.Key.escape)) d.terminal_focus_ticket = null;
                if (k.ctrl and k.shift and k.code == @backingInt(w.Key.f12)) {
                    c.profiler.setEnabled(!c.profiler.enabled);
                    c.requestFrame();
                    return;
                }
                if (try d.shortcut(k)) return;
            },
            .file_drop => |paths| {
                if (d.catalog.tailnet.on_stage or d.work.bot_active or d.bots.view.open) return;
                try actions.attachFilePaths(d, paths, d.work.timeline.queue_edit.isActive());
                c.requestFrame();
                return;
            },
            else => {},
        }
        if (d.overlay() and c.layout.focus_trap == null) return;
        if (!d.overlay()) {
            if (!d.work.workspace_rect.isEmpty() and d.pane.forwardNative(c, ev)) return;
            if (d.work.mode != .chat and d.studio.handlePlatformEvent(c, ev)) return;
        }
        try c.platformEvent(ev);
    }
    pub fn needsWaveFrame(d: *const Desktop) bool {
        if (d.wave_origin != null) return true;
        const wave = d.wave orelse return false;
        return !wave.composited or wave.new == 0;
    }
    pub fn frameRequested(d: *Desktop) bool {
        return d.c.needsFrame() or d.needsWaveFrame();
    }
    fn wallpaperPaint(d: *Desktop) !void {
        const c = d.c;
        const artwork = c.wallpaper;
        if (artwork.base == 0) return;
        try c.scene.image(c.pixels(artwork.bounds), 0, artwork.base, .{ 0, 0, 1, 1 }, artwork.revision);
        // Keep colour in the gutters. Readability is resolved independently
        // for each panel, and the clarity slider affects only ink.
        try c.box(c.viewport, 0, ui.theme.withAlpha(c.palette.canvas, 0.20));
        try ui.glass.paintBackdropAtmosphere(c, c.viewport, 0, true);
    }

    fn splitter(d: *Desktop) !void {
        const c = d.c;
        const r = d.work.workspace_rect;
        const bottom = r.y > d.work.stage_rect.y;
        const id = wb.id("desktop.workspace.split");
        const strip = if (bottom) w.rect(r.x, r.y - 10, r.w, 10) else w.rect(r.x - 10, r.y, 10, r.h);
        try c.region(id, strip, true, if (bottom) .resize_vertical else .resize_horizontal);
        var dragging = false;
        const mem = try c.memory(id);
        for (c.events.items) |ev| if (ev.target == id) {
            switch (ev.input) {
                .down => |pt| {
                    if (c.now - mem.stamp <= 0.35) {
                        mem.stamp = -10;
                        mem.flag = false;
                        d.work.workspace_fraction = 0.38;
                        d.prefs.value.Main = 62;
                        d.changed();
                    } else {
                        mem.stamp = c.now;
                        mem.flag = false;
                        mem.scalar = if (bottom) pt.y else pt.x;
                    }
                },
                .move => |pt| if (ev.dragging) {
                    const axis = if (bottom) pt.y else pt.x;
                    if (!mem.flag and @abs(axis - mem.scalar) < 3.0) continue;
                    mem.flag = true;
                    dragging = true;
                    mem.stamp = -10;
                    const denom = @max(@as(f32, 1), if (bottom) r.h + d.work.stage_rect.h else r.w + d.work.stage_rect.w);
                    d.work.workspace_fraction = std.math.clamp(if (bottom) (r.bottom() - pt.y) / denom else (r.right() - pt.x) / denom, 0.18, 0.8);
                    d.prefs.value.Main = (1 - d.work.workspace_fraction) * 100;
                    d.changed();
                },
                .up => mem.flag = false,
                else => {},
            }
        };
        if (c.pressed != id) mem.flag = false;
        const active = dragging or mem.flag or c.pressed == id;
        const hov = c.hovered == id;
        const foc = c.layout.focused == id and c.focus_visible;
        const thick: f32 = 3.0;
        const len: f32 = if (active) 58.0 else 44.0;
        const col = if (active)
            c.palette.accent_fill
        else if (foc)
            ui.theme.withAlpha(c.palette.accent_fill, 0.85)
        else if (hov)
            ui.theme.withAlpha(c.palette.border_strong, 0.85)
        else
            ui.theme.withAlpha(c.palette.border_strong, 0.48);
        if (bottom) {
            const pw = @min(len, @max(@as(f32, 0), strip.w - 24));
            if (pw > 0) try c.box(w.rect(strip.x + (strip.w - pw) / 2, strip.y + (strip.h - thick) / 2, pw, thick), thick / 2, col);
        } else {
            const ph = @min(len, @max(@as(f32, 0), strip.h - 24));
            if (ph > 0) try c.box(w.rect(strip.x + (strip.w - thick) / 2, strip.y + (strip.h - ph) / 2, thick, ph), thick / 2, col);
        }
    }
    fn workspaceCanCache(d: *const Desktop) bool {
        if (!d.store.connected or d.catalog.first_snapshot or d.pane_reload_pending or d.starter != null) return false;
        if (d.pane.tab != .files or d.pane.launcher_open or d.pane.external_preview != null or d.pane.subagent_running) return false;
        if (d.pane.page_motion.active) return false;
        if (d.c.state.get(wb.id("ws.reveal"))) |rm| if (rm.tween) |tw| if (tw.active or tw.value < 0.999) return false;
        if (d.c.state.get(wb.id("ws.expand"))) |em| if (em.tween) |tw| if (tw.active) return false;
        const f = &d.pane.files;
        const detail = f.path.len != 0 and !f.file_list_visible;
        if (f.files_nav.isActive(d.c.now, detail)) return false;
        if (f.refreshing or f.files_refreshing or f.tree_ctx_open or f.pending_open_path != null) return false;
        if (f.tree_scroll_anim.motion != .idle or f.code_scroll_anim.motion != .idle) return false;
        if (f.diff.scroll_anim.motion != .idle or f.changes_scroll_anim.motion != .idle or f.md_scroll_anim.motion != .idle) return false;
        if (f.editor.hasSelection() or f.filter.hasSelection()) return false;
        return true;
    }

    fn workspaceIslandSig(d: *const Desktop) u64 {
        const f = &d.pane.files;
        var h = std.hash.Wyhash.init(0x7059ace1);
        const diff_ptr: usize = @intFromPtr(f.diff.raw.ptr);
        const nodes_ptr: usize = @intFromPtr(f.nodes.ptr);
        const changes_ptr: usize = @intFromPtr(f.changes.ptr);
        h.update(&.{
            @backingInt(d.pane.tab),
            @backingInt(d.pane.language),
            @intFromBool(f.has_workspace),
            @intFromBool(f.file_list_visible),
            @intFromBool(f.split),
            @intFromBool(f.markdown_preview),
            @intFromBool(f.binary),
            @intFromBool(f.pending_delete_path != null),
            @intFromBool(f.change_detail orelse false),
            @intFromBool(d.pane.launcher_open),
        });
        h.update(std.mem.asBytes(&d.pane.subagent_count));
        h.update(std.mem.asBytes(&d.pane.subagent_running));
        h.update(d.store.active_project);
        for (d.pane.panels.items) |panel| {
            h.update(&.{ @backingInt(panel.tab), @intFromBool(panel.issues) });
            h.update(std.mem.asBytes(&panel.browser_id));
        }
        h.update(std.mem.asBytes(&d.pane.dock_scroll));
        h.update(std.mem.asBytes(&nodes_ptr));
        h.update(std.mem.asBytes(&f.nodes.len));
        if (f.nodes.len > 0) {
            h.update(f.nodes[0].Path);
            h.update(&.{0});
            h.update(f.nodes[f.nodes.len - 1].Path);
            h.update(&.{0});
        }
        h.update(std.mem.asBytes(&f.collapsed_version));
        h.update(std.mem.asBytes(&f.loaded_dirs_version));
        h.update(std.mem.asBytes(&changes_ptr));
        h.update(std.mem.asBytes(&f.changes.len));
        h.update(std.mem.asBytes(&f.editor_version));
        h.update(std.mem.asBytes(&f.tree_scroll));
        h.update(std.mem.asBytes(&f.editor.scroll_y));
        h.update(std.mem.asBytes(&f.horizontal));
        h.update(std.mem.asBytes(&f.changes_scroll));
        h.update(std.mem.asBytes(&f.md_scroll));
        h.update(std.mem.asBytes(&f.selected_change));
        h.update(std.mem.asBytes(&diff_ptr));
        h.update(std.mem.asBytes(&f.diff.raw.len));
        h.update(std.mem.asBytes(&f.diff.scroll));
        h.update(std.mem.asBytes(&f.image_hash));
        h.update(std.mem.asBytes(&f.image_tex_handle));
        h.update(f.path);
        h.update(&.{0});
        h.update(f.digest);
        h.update(&.{0});
        const filter_parts = f.filter.parts();
        h.update(filter_parts[0]);
        h.update(filter_parts[1]);
        return h.final();
    }

    fn backdropIslandSig(d: *const Desktop) u64 {
        var h = std.hash.Wyhash.init(0xba0cd409);
        const artwork = d.c.wallpaper;
        h.update(std.mem.asBytes(&artwork.revision));
        h.update(std.mem.asBytes(&artwork.bounds));
        h.update(std.mem.asBytes(&d.c.palette.wallpaper_blur));
        h.update(d.prefs.value.WallpaperFit);
        return h.final();
    }

    fn paintSurface(d: *Desktop, bounds: wb.R, clip: wb.R, surface: enum { studio, terminal, workspace, git_log }) !void {
        if (bounds.isEmpty()) return;
        const c = d.c;
        const previous_clip = c.layer.clip;
        c.layer.clip = previous_clip.intersect(bounds);
        defer c.layer.clip = previous_clip;
        try c.scene.pushClip(c.pixels(clip.inset(.all(1))), 13 * c.scale);
        defer c.scene.popClip() catch {};
        const canvas = c.palette.canvas;
        if (surface == .workspace or surface == .git_log) c.palette.canvas = .{ 0, 0, 0, 0 };
        defer c.palette.canvas = canvas;
        switch (surface) {
            .studio => try studio.paintOnGlass(c, bounds, &d.studio),
            .workspace => {
                const ws_t0 = c.beginLap();
                const pane_start = c.scene.items.items.len;
                const can_cache = d.workspaceCanCache();
                const ws_sig = if (can_cache) d.workspaceIslandSig() else 0;
                if (!(can_cache and try c.tryReplayIsland(wb.id("island.workspace"), bounds, ws_sig))) {
                    const rec = if (can_cache) c.beginIslandRecord(wb.id("island.workspace"), bounds, ws_sig) else w.IslandRecorder{};
                    try workspace.paintOnGlass(c, bounds, &d.pane);
                    try c.finishIslandRecord(rec);
                }
                if (c.scene.scroll_blit) |*scroll| {
                    const pane_end = c.scene.items.items.len;
                    if (!scroll.sidebar and !d.work.workspace_overlay and pane_start >= scroll.end and pane_end > pane_start)
                        scroll.workspace = .{ .first = pane_start, .end = pane_end };
                }
                c.endLap(.workspace, ws_t0);
            },
            .git_log => try workspace.git_github.paintLog(c, bounds, &d.pane.git, d.pane.sink),
            .terminal => {
                workspace.terminal_view.captureTabs(c);
                try workspace.terminal_view.paintOnGlass(c, bounds, &d.pane.terminal, d.pane.sink);
            },
        }
    }

    pub fn clearWave(d: *Desktop) void {
        if (d.wave) |w_state| {
            if (d.c.renderer) |r| {
                if (w_state.old != 0) r.resources.drop(w_state.old) catch {};
                if (w_state.new != 0) r.resources.drop(w_state.new) catch {};
            }
            d.wave = null;
        }
    }

    fn effect(c: *w.UiContext) !void {
        const d: *Desktop = @ptrCast(@alignCast(c.user_data.?));
        const tr = &d.wave.?;
        if (tr.new == 0) tr.new = try c.scene.captureThemeBackdrop(c.renderer.?, tr.new_canvas);
        const t: f32 = @floatCast(std.math.clamp((c.now - tr.start) / Wave.duration, 0, 1));
        if (t >= 1) {
            d.clearWave();
            return;
        }
        // The root survives the frame arena. Reuse its lists after capturing
        // the new canvas so the next frame can safely reset them again.
        c.scene.reset(d.size.w, d.size.h, c.palette.canvas);
        const dx = @max(tr.origin[0], num(d.size.w) - tr.origin[0]);
        const dy = @max(tr.origin[1], num(d.size.h) - tr.origin[1]);
        // A native reveal animates the mask itself. Keep the draw command
        // stable on intervening frames and wake once to retire the two trees.
        if (tr.composited) c.scheduleRefresh(tr.start + Wave.duration - c.now);
        const alpha = if (tr.composited) 1 else (1 - t) * (1 - t) * @min(1, t * 8);
        const progress = if (tr.composited) 1 else ui.theme.themeWaveEase(t);
        const ring_k: f32 = if (c.palette.dark) 0.34 else 0.30;
        try c.scene.themeWave(tr.new, tr.old, tr.origin, progress * (@sqrt(dx * dx + dy * dy) + 28 * c.scale), alpha, ui.theme.withAlpha(c.palette.accent, ring_k * alpha), ui.theme.withAlpha(c.palette.accent, 0.09 * alpha), if (tr.composited) tr.new else c.serial, c.scale);
        d.wave_frames += 1;
    }
    /// Reclaim idle GPU scratch and stale off-screen text flows. A mounted
    /// chat still needs the displayed prefix and its visible ring.
    /// Keep `c.arena` and `c.input_arena` intact while visible so interactive
    /// text selection hit-testing and queued events never dangle.
    pub fn reclaimIdle(d: *Desktop) void {
        d.pane.browser.trimFrames(true);
        if (d.c.renderer) |r| {
            if (d.wave == null) {
                if (d.work.images) |*cache| cache.trim(r, d.c);
                r.trimIdle(2, true);
                const mounted = if (@hasDecl(ui.scene.gpu.Renderer, "retainsChatBase")) r.retainsChatBase() else false;
                if (!mounted) r.releaseIdleBackdrop();
                if (!mounted or !r.hasScrollLayer()) d.c.cache.scroll_blit_valid = false;
            }
        }
        d.c.text.trimIdle();
        d.work.timeline.markdown.trimStaleFlows(d.c.serial, 1);
        d.work.timeline.markdown.trimColdLayouts(d.a, d.c.serial, 2 << 20);
        d.work.timeline.trimDocuments(d.a, d.c.serial, 2 << 20);
        d.maybeFlushBootstrapAsync(true);
        platform.reclaimAllocatorMemory();
        d.startup_trim_pending = false;
    }

    /// Reclaim recreatable GPU targets and CPU layout caches when the window is
    /// minimized, occluded, hidden, or screen-locked.
    pub fn reclaimBackground(d: *Desktop) void {
        d.clearWave();
        if (d.pane.browser.sent_visible_tab != 0) data.syncBrowserVisibility(d);
        if (d.c.renderer) |r| r.reclaimBackground();
        d.pane.browser.trimFrames(true);
        d.c.cache.scroll_blit_valid = false;
        d.c.clearIslands();
        d.c.text.trimShapeCache();
        d.work.timeline.markdown.clearFlowCache();
        d.work.timeline.markdown.trimColdLayouts(d.a, d.c.serial, 0);
        d.work.timeline.trimDocuments(d.a, d.c.serial, 0);
        d.c.releaseFrameArenas();
        // Selection has detached from the recorded frame, so it is safe to
        // release its last references to evicted glyph runs and text flows.
        d.work.timeline.shapes.deinit(d.a);
        d.work.timeline.shapes = .{};
        platform.reclaimBackgroundMemory();
        d.startup_trim_pending = false;
    }

    pub fn frame(d: *Desktop, width: u32, height: u32, scale: f32, now: f64, present: bool) !draw.Mode {
        if (width == 0 or height == 0) return .unchanged;
        const c = d.c;
        const r = c.renderer;
        errdefer {
            _ = c.input_arena.reset(.{ .retain_with_limit = 64 * 1024 });
            c.events = .empty;
            c.copy_request = null;
            if (r) |renderer| if (renderer.cb != null) renderer.abandon();
            c.requestFrame();
        }
        const resized = d.size.w != 0 and (width != d.size.w or height != d.size.h or scale != d.dpi_scale);
        if (width != d.size.w or height != d.size.h or scale != d.dpi_scale) {
            if (r) |renderer| try renderer.resize(width, height, scale);
            c.clearIslands();
            d.clearWave();
            d.wave_origin = null;
            d.size = .{ .w = width, .h = height };
            d.dpi_scale = scale;
        }
        const reduce_motion = d.prefs.value.ReduceMotion or d.system_reduce_motion;
        if (reduce_motion or d.modal.system_reduce_transparency or d.prefs.value.ReduceTransparency or
            ui.theme.system_high_contrast or d.prefs.value.GlassTransparency == 0)
        {
            d.clearWave();
            d.wave_origin = null;
        }
        if (d.wave_origin) |p| {
            if (c.serial != 0 and !reduce_motion and r != null) {
                if (r.?.cb == null) try r.?.begin();
                var previous = c.root.scene;
                previous.items.items = previous.items.items[0..@min(d.backdrop_items, previous.items.items.len)];
                const new_canvas: u64 = if (d.wave) |current| 3 - current.new_canvas else 2;
                const composited = @hasDecl(draw.gpu.Renderer, "compositesThemeWave") and r.?.compositesThemeWave();
                const old = if (d.wave) |current| blk: {
                    // A second click promotes the current destination. Keep
                    // its handle alive and discard the superseded source.
                    if (current.new == 0) break :blk current.old;
                    if (current.old != current.new) r.?.resources.drop(current.old) catch {};
                    break :blk current.new;
                } else try previous.captureThemeBackdrop(r.?, 1);
                const ox = std.math.clamp(if (p.x >= 0) p.x else 28.0, 1.0, @max(1.0, num(width) / scale - 1.0));
                const oy = std.math.clamp(if (p.y >= 0) p.y else @max(1.0, num(height) / scale - 56.0), 1.0, @max(1.0, num(height) / scale - 1.0));
                d.wave = .{ .old = old, .new_canvas = new_canvas, .start = now, .origin = .{ ox * scale, oy * scale }, .composited = composited };
            }
            d.wave_origin = null;
        }
        c.instant_transition = d.wave != null or resized;
        d.modal.prefs = d.prefs.value;
        d.modal.data.supports_tray = ui.platform.supports_system_tray;
        d.modal.data.tray_available = if (d.window) |wnd| ui.platform.trayAvailable(wnd) else false;
        d.modal.data.reduce_transparency = d.prefs.value.ReduceTransparency;
        c.palette = d.modal.appearancePalette(d.system_dark);
        const active_lang = d.modal.language();
        if (d.window) |wnd| ui.platform.setTrayLanguage(wnd, active_lang != .en);
        d.work.language = active_lang;
        d.pane.language = active_lang;
        d.pane.git.language = active_lang;
        d.pane.browser.language = active_lang;
        d.pane.files.ui_language = active_lang;
        d.pane.files.has_workspace = d.store.active_project.len > 0 or d.store.active_thread.len > 0;
        d.pane.terminal.language = active_lang;
        d.studio.language = active_lang;
        // Sync active Workspace bound folders to the Git drawer for multi-repo switching.
        var ws_folders: []const app.protocol.WorkspaceFolder = &.{};
        if (d.store.snapshot) |snap| {
            for (snap.value.Projects orelse &.{}) |pr| {
                if (wb.same(pr.ID, d.store.active_project) and pr.isWorkspace()) {
                    ws_folders = pr.Folders orelse &.{};
                    break;
                }
            }
        }
        d.pane.git.workspace_folders = ws_folders;
        if (ws_folders.len == 0 or d.pane.git.active_repo_index >= ws_folders.len) d.pane.git.active_repo_index = 0;
        c.is_zh = d.modal.language() != .en;
        d.work.chat_font_size = num(d.prefs.value.chatFontSize());
        d.work.auto_fold = d.prefs.value.AutoFoldSteps;
        d.work.stream_config = wb.streamConfigFromPrefs(d.prefs.value);
        c.text.preferred_sans = c.text.familyIndex(d.prefs.value.UIFont);
        c.text.preferred_mono = c.text.familyIndex(d.prefs.value.CodeFont);
        c.scheduler.reduce_motion = reduce_motion;
        try c.beginFrame(width, height, scale, now);
        // Route input correctly even before the first paint of a new modal.
        // Composition will replace this hint with the actual mounted layers.
        c.has_modal = d.overlay();
        c.user_data = d;
        // Commit replacements before a cached surface can replay old handles.
        if (r) |renderer| if (d.work.images) |*cache| try cache.drainDecoded(c, renderer);
        const proj_t0 = c.beginLap();
        data.refreshBranchesIfNeeded(d) catch |err| d.notice(@errorName(err));
        data.syncFileWatcher(d);
        data.project(d);
        data.pollAgentJobs(d) catch |err| d.noticeError(err);
        @import("tailnet.zig").poll(d) catch |err| d.noticeError(err);
        data.pollComputerInstall(d) catch |err| d.noticeError(err);
        c.endLap(.project, proj_t0);
        if (d.refresh_change_summary and d.worker != null and d.store.snapshot != null and d.store.active_thread.len > 0) {
            d.rpc("changes", app.protocol.FileParams{ .ProjectID = d.store.active_project, .ThreadID = d.store.active_thread }) catch |err| d.notice(@errorName(err));
            d.refresh_change_summary = false;
        }
        const old_wallpaper = c.wallpaper;
        c.wallpaper = d.wallpaper.update(d.io, c, d.prefs.value.Wallpaper, wb.same(d.prefs.value.WallpaperFit, "contain")) catch |err| blk: {
            d.noticeError(err);
            break :blk .{};
        };
        c.wallpaper_visible = c.wallpaper.base != 0;
        if (old_wallpaper.revision != c.wallpaper.revision or !std.meta.eql(old_wallpaper.bounds, c.wallpaper.bounds)) {
            c.clearIslands();
            if (d.wave != null and d.wave.?.new != 0) d.clearWave();
        }
        const needs_backdrop = if (d.wave) |wave| wave.new == 0 or now >= wave.start + Wave.duration else true;
        const bk_t0 = c.beginLap();
        if (needs_backdrop) {
            const bk_sig = d.backdropIslandSig();
            // Backdrop has no interactive regions; replay directly whenever wave is inactive and wallpaper is settled.
            const can_bk_cache = d.wave == null;
            if (!(can_bk_cache and try c.tryReplayIsland(wb.id("island.backdrop"), .{}, bk_sig))) {
                const rec = if (can_bk_cache) c.beginIslandRecord(wb.id("island.backdrop"), .{}, bk_sig) else w.IslandRecorder{};
                try ui.glass.paintThemeBackdrop(c, c.viewport, 0);
                d.wallpaperPaint() catch |err| d.notice(@errorName(err));
                try c.finishIslandRecord(rec);
            }
        }
        c.endLap(.backdrop, bk_t0);
        if (d.wave != null) {
            if (r.?.cb == null and d.wave.?.new == 0) try r.?.begin();
            try effect(c);
        }
        d.backdrop_items = c.scene.items.items.len;
        d.work.wallpaper_visible = c.wallpaper_visible;
        if (c.wallpaper_visible) ui.wallpaper.adaptInk(&c.palette);
        d.work.settings_open = d.modal.open;
        d.work.palette_open = d.modal.palette.open;
        d.work.file_explorer_open = d.fileExplorerOpen();
        d.work.subagent_drawer.setOpen(d.subagentPanelOpen());
        const sa_stats = d.work.subagent_drawer.stats(&d.store);
        d.pane.subagent_count = sa_stats.count;
        d.pane.subagent_running = sa_stats.running;
        d.pane.paint_subagents = paintSubagentsInWorkspace;
        d.subagent_pane_jobs = &.{};
        d.workspace_link = null;
        d.work.bots = d.bots.chatView();
        d.work.bots.data_dir = d.config.dir;
        defer d.work.bots = .{};
        d.work.timeline.wanted_details = .empty;
        const work_jobs = try wb.paintOnBackdrop(c, &d.work, &d.store, c.viewport);
        const remote_jobs: []const settings.SettingsAction = if (d.work.machines.host != null and d.work.machines.thread_id.len != 0)
            try settings.paintDeliveryPopover(c, &d.modal, d.work.side.machines.delivery_anchor, &d.work.side.machines.delivery_open)
        else
            &.{};
        d.work.timeline.read_cards.releaseHidden(c.serial);
        if (d.worker) |queue| {
            const thread = if (!d.catalog.tailnet.on_stage and d.store.connected and !d.store.timeline_pending) d.store.active_thread else "";
            try d.store.details.sync(d.store.allocator, queue, thread, d.work.timeline.wanted_details.items);
            if (work_jobs.len == 0) d.warmSidebar(queue);
        }
        if (d.terminal_is_cli and d.activeCliPtyBlock() == null) data.syncTerminal(d) catch |err| d.notice(@errorName(err));
        if (d.work.mode != .chat) try d.paintSurface(d.work.content_rect, d.work.stage_rect, .studio);
        d.pane.terminal.viewport = .{};
        d.pane.terminal.hide_header = d.stageTerminal() and !d.work.cli_terminal_rect.isEmpty();
        if (d.pane.terminal.hide_header and d.activeCliPtyBlock() != null)
            try d.paintSurface(d.work.cli_terminal_rect, d.work.stage_rect, .terminal);
        if (d.pane.tab == .terminal) d.pane.terminal.hide_header = false;
        if (!d.work.drawer_rect.isEmpty()) try d.paintSurface(d.work.drawer_rect, d.work.stage_rect, .git_log);
        const old_tab = d.pane.tab;
        const old_launcher = d.pane.launcher_open;
        const old_panels = d.pane.panels.items.len;
        const old_expanded = d.pane.expanded;
        const old_hub = d.pane.git.hub_tab;
        if (!d.work.workspace_rect.isEmpty()) {
            if (d.work.workspace_overlay and try wb.paintDrawer(c, wb.id("workspace.scrim"), d.work.stage_rect, d.work.workspace_rect)) {
                if (d.work.workspace_open) try d.togglePane();
            }
            try d.paintSurface(d.work.workspace_rect.inset(.all(1)), d.work.workspace_rect, .workspace);
            if (!d.work.workspace_overlay) try d.splitter();
        }
        const workspace_navigation = old_tab != d.pane.tab;
        if (old_launcher != d.pane.launcher_open or old_panels != d.pane.panels.items.len or
            old_expanded != d.pane.expanded or old_hub != d.pane.git.hub_tab) d.prefs_dirty = true;
        const ov_t0 = c.beginLap();
        try bots.paintDialog(d);
        const modal_jobs = try settings.paintSettingsModal(c, c.viewport, &d.modal);
        const palette_jobs = try settings.paintCommandPalette(c, c.viewport, &d.modal);
        const picker_jobs = try settings.paintProjectPicker(c, c.viewport, &d.modal);
        c.endLap(.overlays, ov_t0);
        d.disconnect_retry_clicked = false;
        var toast_buf: [4]w.Toast = undefined;
        var toast_count: usize = 0;
        const restart_busy = d.restart_phase != .idle;
        if (restart_busy) {
            toast_buf[toast_count] = .{
                .text = app.i18n.tr(d.modal.language(), .restarting),
                .id = wb.id("toast.restarting"),
                .kind = .info,
                .icon = .refresh_cw,
                .loading = true,
                .persistent = true,
            };
            toast_count += 1;
        } else if (d.worker != null and !d.store.connected and d.recovering) {
            toast_buf[toast_count] = .{
                .text = if (d.was_connected)
                    d.work.tr("Restoring backend connection…", "正在恢复后端连接…")
                else
                    d.work.tr("Retrying backend startup…", "正在重新启动后端…"),
                .id = wb.id("toast.disconnect"),
                .kind = .warning,
                .persistent = true,
                .action_label = d.work.tr("Retry", "重试"),
                .action_clicked = &d.disconnect_retry_clicked,
            };
            toast_count += 1;
        }
        if (d.catalog.storage_maintaining) {
            toast_buf[toast_count] = .{
                .text = d.modal.local("Maintaining & compacting database…", "正在维护并压缩数据库…"),
                .id = wb.id("toast.maintaining"),
                .kind = .info,
                .icon = .loader_circle,
                .loading = true,
                .persistent = true,
            };
            toast_count += 1;
        }
        if (d.toast_active) {
            toast_buf[toast_count] = .{ .text = d.toast[0..d.toast_len], .expires_at = d.toast_until, .kind = d.toast_kind, .icon = d.toast_icon, .active = &d.toast_active };
            toast_count += 1;
        }
        if (toast_count > 0) try w.toastOverlay(c, c.viewport, toast_buf[0..toast_count]);
        try c.paintPerfHud(c.viewport);
        // A busy swapchain can defer presentation after paint has consumed a click.
        // Deliver this frame's intents once and retry only the presentation.
        if (c.scene.scroll_blit != null) d.last_scroll_blit_at = now;
        if (d.last_mem_trim_at == 0) d.last_mem_trim_at = now;
        if (d.last_alloc_reclaim_at == 0) d.last_alloc_reclaim_at = now;
        // Linux can retain the initial Vulkan and snapshot scratch allocations
        // for the entire first run. If we never reached idle, give those pages
        // back once, after submission, on an existing non-interactive frame.
        // An unmoving chat still sets scroll_blit so its chrome can be reused.
        const trim_startup = d.startup_trim_pending and present and now - d.last_alloc_reclaim_at >= 5 and
            !resized and d.wave == null and c.pressed == null and c.events.items.len == 0 and
            !d.work.timeline.list.isActivelyScrolling() and d.work.timeline.navigator.scroll == null;
        // Texture uploads can start a command buffer during paint. Wait until
        // it has been submitted so a busy live feed still reaches the sweep.
        const mode = try c.finishFrame(present);
        if (present and d.catalog.browser_reveal != null) {
            if (r != null and r.?.present_deferred) c.requestFrame() else data.browserFrameSubmitted(d);
        }
        if (d.return_to_quota and !d.modal.open and c.layout.focus_trap == null) {
            d.return_to_quota = false;
            if (c.layout.setFocus(wb.id("hud.open")) and c.focus_visible) c.requestFrame();
            d.modal.usage_target = null;
            d.modal.usage_highlight = null;
        }
        // Periodically reclaim stale offscreen clip masks, scroll-blit caches,
        // and transient blur/upload buffers without invalidating caller-owned textures.
        if (r) |renderer| if (renderer.cb == null and d.wave == null) {
            if (d.work.images) |*cache| cache.trimLocal(renderer, c);
            if (c.serial % 60 == 0 or now - d.last_mem_trim_at >= 2.0) {
                const interactive_anim = c.animationRate() >= 60;
                const scroll_idle = !interactive_anim and c.scene.scroll_blit == null and now - d.last_scroll_blit_at >= 2.5;
                d.pane.browser.trimFrames(false);
                if (d.work.images) |*cache| cache.trim(renderer, c);
                // Age by recently rendered frames, including during a live run.
                // A 1 Hz status update should not pin old full-size masks for minutes,
                // while an active 60/120 Hz transition avoids forced cache/pool flushes.
                renderer.trimIdle(30, scroll_idle);
                d.work.timeline.markdown.trimStaleFlows(c.serial, if (@import("builtin").os.tag == .macos) 12 else 30);
                if (@import("builtin").os.tag == .macos and renderer.retainsChatBase() and
                    now - d.last_alloc_reclaim_at >= 1.8)
                {
                    platform.reclaimAllocatorMemory();
                    d.last_alloc_reclaim_at = now;
                }
                d.last_mem_trim_at = now;
            }
        };
        if (d.store.active_runs.len > 0 or d.work.timeline.isCompletionAnimating(now)) {
            d.last_run_active_at = now;
        }
        if (trim_startup or (now - d.last_run_active_at >= 2.5 and now - d.last_alloc_reclaim_at >= 15.0)) {
            platform.reclaimAllocatorMemory();
            d.startup_trim_pending = false;
            d.last_alloc_reclaim_at = now;
        }
        if (d.window) |wnd| {
            wnd.setBackgroundDark(c.palette.dark);
            d.syncAppIcon(wnd, c.palette);
            wnd.caption_exclusions = wb.titlebarExclusions(&d.work);
            if (@hasField(Window, "maximize_rect")) wnd.maximize_rect = d.work.chrome.maximize_rect;
            wnd.title_height = 10 + wb.titlebar.height;
            wnd.caption_buttons_width = 0;
            wnd.modal = d.overlay();
            if (c.layout.hitTest(c.pointer.x, c.pointer.y)) |hit| wnd.setCursor(switch (hit.cursor) {
                .pointer => .hand,
                .text => .ibeam,
                .resize_horizontal => .resize_ew,
                .resize_vertical => .resize_ns,
                else => .arrow,
            }) else wnd.setCursor(.arrow);
        }
        // Remote controls borrow the current grant and snapshot. Consume
        // them before a sidebar action can change the destination or free it.
        for (remote_jobs) |job| actions.settingsAction(d, job) catch |err| d.noticeError(err);
        for (work_jobs) |job| actions.workAction(d, job) catch |err| d.noticeError(err);
        if (d.workspace_link) |url| {
            d.workspace_link = null;
            actions.workAction(d, .{ .open_link = url }) catch |err| d.noticeError(err);
        }
        const subagent_jobs = d.subagent_pane_jobs;
        d.subagent_pane_jobs = &.{};
        for (subagent_jobs) |job| actions.workAction(d, job) catch |err| d.noticeError(err);
        data.syncSubagentTimeline(d) catch |err| d.notice(@errorName(err));
        for ([_][]const settings.SettingsAction{ modal_jobs, palette_jobs, picker_jobs }) |jobs| for (jobs) |job| actions.settingsAction(d, job) catch |err| d.noticeError(err);
        if (d.disconnect_retry_clicked) {
            d.store.refresh_info = true;
            d.store.refresh_snapshot = true;
            d.ensure(.recover) catch |err| d.notice(@errorName(err));
        }
        if (workspace_navigation) {
            if (d.pane.tab == .terminal) {
                d.storeSurface(.desktop);
            }
            d.prefs.value.WorkspacePage = @backingInt(d.pane.tab);
            d.changed();
            data.loadPane(d) catch |err| d.notice(@errorName(err));
        }
        if ((workspace_navigation or old_launcher) and d.pane.tab == .terminal and !d.pane.launcher_open) d.focusTerminal();
        const p = &d.prefs.value;
        if (d.c.pressed == null and !std.meta.eql(p.GitLog, d.pane.git.layout)) {
            p.GitLog = d.pane.git.layout;
            d.changed();
        }
        const side_collapsed = d.work.side.mode != .expanded;
        const side_rail = d.work.side.mode == .rail;
        if (p.Sidebar != d.work.side.width or p.SidebarHidden != side_collapsed or p.SidebarRail != side_rail) {
            p.Sidebar = d.work.side.width;
            p.SidebarHidden = side_collapsed;
            p.SidebarRail = side_rail;
            d.changed();
        }
        if (d.c.pressed == null) d.flush() catch |err| d.notice(@errorName(err));
        d.last_mode = mode;
        return mode;
    }
};

test "first click on a visible running session paints its own messages and queue before the snapshot arrives" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    const q = try app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = dir }, null, null);
    defer q.destroy();
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.bind(null);
    d.c.scheduler.window_visible = true;
    d.store.connected = true;
    try d.store.select("p", "a");
    const catalog =
        \\{"CutoffSeq":12,"Projects":[{"ID":"p","Name":"Local"}],
        \\"Threads":[{"ID":"a","ProjectID":"p","Title":"A"},{"ID":"b","ProjectID":"p","Title":"B"}],
        \\"Runs":[{"ThreadID":"b","ID":"next","State":"queued","Input":"Next question"},
        \\{"ThreadID":"b","ID":"live","State":"running","Runtime":"codex","Epoch":2}],
    ;
    const tail =
        \\[{"ID":"in","RunID":"live","Seq":1,"Kind":"input","Text":"Question"},
        \\{"ID":"out","RunID":"live","Seq":2,"Kind":"assistant","Text":"Already here","Status":"completed"}]
    ;
    try d.store.applySnapshot(try app.protocol.parse(app.protocol.Snapshot, t.allocator, catalog ++
        \\"Timeline":[{"ID":"unrelated","Seq":1,"Kind":"input","Text":"Previous conversation"}]}
    ), "a");
    d.store.refresh_snapshot = false;
    d.store.refresh_nav_markers = false;
    _ = try d.frame(1280, 800, 1, 1, false);
    d.warmSidebar(q);
    q.flushPending();
    const request = q.take() orelse return error.MissingPreview;
    q.putBackFront(request);
    try t.expect(request.preview);
    request.decoded = .{ .preview = try app.worker.PreviewPage.decode(t.allocator, "{\"Entries\":" ++ tail ++ "}") };
    _ = try d.store.drainAsyncResults(q);
    try d.store.select("p", "b");
    const timeline = &d.work.timeline;
    _ = try d.frame(1280, 800, 1, 1.016, false);
    try t.expect(d.store.refresh_snapshot and !d.store.timeline_pending);
    try t.expect(timeline.loading_since == null and timeline.rows_painted > 0);
    try t.expectEqualStrings("Already here", d.store.timeline[1].Text);
    try t.expectEqual(1, timeline.queued_runs.items.len);
    const painted = timeline.segments.items.len;
    try d.store.applySnapshot(try app.protocol.parse(app.protocol.Snapshot, t.allocator, catalog ++ "\"Timeline\":" ++ tail ++ "}"), "b");
    _ = try d.frame(1280, 800, 1, 1.24, false);
    try t.expectEqual(painted, timeline.segments.items.len);
    try t.expect(timeline.known_seeded and timeline.list.following_bottom and timeline.loading_since == null);
}

test "theme waves keep the root draw lists alive across frame arena resets" {
    const t = std.testing;
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.size = .{ .w = 800, .h = 600 };
    d.wave = .{ .old = 101, .new = 102, .origin = .{ 70, 30 }, .start = 1 };
    const c = d.c;
    c.user_data = &d;
    for ([_]f64{ 1.01, 1.13, 1.34, 1.41 }, 0..) |now, i| {
        try c.beginFrame(800, 600, 1, now);
        try c.box(c.viewport, 0, c.palette.surface);
        const original = c.scene.items.items.ptr;
        try Desktop.effect(c);
        try t.expect(c.scene.items.items.ptr == original);
        try t.expect(c.scene.a.ptr == c.a.ptr and c.scene.a.vtable == c.a.vtable);
        try t.expectEqual(1, c.scene.items.items.len);
        try t.expectEqual(@as(usize, if (i < 3) 1 else 0), c.scene.waves.items.len);
        _ = try c.finishFrame(false);
    }
    try t.expect(d.wave == null);
    try t.expectEqual(3, d.wave_frames);
}

test "Dock icon worker discards superseded palettes and joins on shutdown" {
    if (@import("builtin").os.tag != .macos) return;
    const t = std.testing;
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    try d.dock_icon.start(1, d.c.palette, null);
    try t.expect(d.dock_icon.finish(2) == null);
    try t.expect(d.dock_icon.pixels == null);
    try d.dock_icon.start(2, d.c.palette, null);
    const pixels = d.dock_icon.finish(2) orelse return error.MissingIcon;
    defer std.heap.page_allocator.free(pixels);
    try t.expectEqual(256 * 256 * 4, pixels.len);
    try d.dock_icon.start(3, d.c.palette, null);
}

test "composited theme waves wait for one cleanup deadline while retaining a stable scene" {
    const t = std.testing;
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.size = .{ .w = 800, .h = 600 };
    d.wave = .{ .old = 101, .new = 102, .origin = .{ 70, 30 }, .start = 1, .composited = true };
    const c = d.c;
    c.user_data = &d;
    c.scheduler.window_visible = true;
    try t.expect(!d.needsWaveFrame());
    for ([_]f64{ 1, 1.2, 1.4 }, 0..) |now, i| {
        try c.beginFrame(800, 600, 1, now);
        try Desktop.effect(c);
        if (i < 2) {
            try t.expectApproxEqAbs(1 + Wave.duration, c.next_wake_at, 1e-6);
            try t.expectEqual(@as(u64, 102), c.scene.items.items[0].revision);
            try t.expect(c.scene.waves.items[0].radius > 800);
        } else {
            try t.expect(d.wave == null);
            try t.expectEqual(@as(f64, 0), c.next_wake_at);
        }
        _ = try c.finishFrame(false);
    }
}

test "settings keeps running indicators and live replies moving until the run settles" {
    try checkLiveBackdrop(.settings);
}

test "an open image lightbox keeps running indicators and live replies moving until the run settles" {
    try checkLiveBackdrop(.lightbox);
}

fn checkLiveBackdrop(overlay: enum { settings, lightbox }) !void {
    const t = std.testing;
    const Snapshot = app.protocol.Snapshot;
    const renderer = draw.gpu.Renderer.open(null, 1280, 800, 1) catch null;
    defer if (renderer) |r| r.close();
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, renderer);
    defer d.deinit();
    d.bind(null);
    d.system_reduce_motion = false;
    d.prefs.value.ReduceMotion = false;
    d.store.connected = true;
    try d.store.select("p", "thread");
    const head =
        \\{"Projects":[{"ID":"p","Name":"Project"}],"Threads":[{"ID":"thread","ProjectID":"p","Title":"Test"}],
        \\"Runs":[{"ThreadID":"thread","ID":"run","State":"
    ;
    const body =
        \\"}],"Timeline":[{"Seq":1,"ID":"input","Kind":"input","RunID":"run","Text":"Check the project"},
        \\{"Seq":2,"ID":"reply","Kind":"assistant","RunID":"run","Text":"
    ;
    const prefix = head ++ "running" ++ body;
    const tail = "\"}]}";
    const seed = "Checking ";
    const reply = seed ++ "the project files and the current branch. I found three files that changed during the latest build.";
    try d.store.applySnapshot(try app.protocol.parse(Snapshot, t.allocator, prefix ++ seed ++ tail), "thread");
    var now: f64 = 1;
    _ = try d.frame(1280, 800, 1, now, false);
    const key = wb.chat.entryKey("thread", d.store.timeline[1]);
    switch (overlay) {
        .settings => d.modal.show(.agents),
        .lightbox => {
            const cache = if (d.work.images) |*images| images else return error.SkipZigTest;
            const key_png = "mem://preview.png";
            const encoded = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
            var png: [68]u8 = undefined;
            try std.base64.standard.Decoder.decode(&png, encoded);
            try t.expect(try cache.putMemoryImageBytes(d.c, key_png, &png) != null);
            d.work.lightbox.openImage(key_png, "preview.png");
        },
    }
    for (0..24) |_| {
        now += 0.04;
        _ = try d.frame(1280, 800, 1, now, false);
    }
    try t.expect(d.c.has_modal and !d.c.scheduler.isPaused(.workbench) and d.c.layout.focus_trap != null);
    try t.expectApproxEqAbs(now, d.c.workbench_time, 0.0001);
    try t.expectEqual(seed.len, d.work.timeline.streams.get(key).?.shown);
    try t.expect(d.c.animationRate() > 0 and d.c.animationRate() <= 30);
    if (overlay == .lightbox) {
        // The entrance is over. Only the running indicators can change pixels.
        try t.expect(!d.work.lightbox.morph.active);
        now += 0.04;
        try t.expect(try d.frame(1280, 800, 1, now, false) != .unchanged);
    }

    // One IPC update must drive several visible frames without mouse input.
    try d.store.applySnapshot(try app.protocol.parse(Snapshot, t.allocator, prefix ++ reply ++ tail), "thread");
    now += 0.04;
    _ = try d.frame(1280, 800, 1, now, false);
    const first = d.work.timeline.streams.get(key).?.shown;
    try t.expect(first < reply.len);
    try t.expect(d.c.animationRate() > 0 and d.c.animationRate() <= 30);
    try t.expect(!d.c.scheduler.isPaused(.workbench) and d.c.layout.focus_trap != null);
    const stride = 1280 * 4;
    const start_pixels = if (renderer) |r| blk: {
        const pixels = try t.allocator.alloc(u8, stride * 800);
        errdefer t.allocator.free(pixels);
        try r.readback(pixels, stride);
        break :blk pixels;
    } else null;
    defer if (start_pixels) |pixels| t.allocator.free(pixels);
    for (0..4) |_| {
        now += 0.04;
        _ = try d.frame(1280, 800, 1, now, false);
    }
    try t.expect(d.work.timeline.streams.get(key).?.shown > first);
    // Changes underneath the settled overlay must reach the composited pixels.
    if (renderer) |r| {
        const pixels = try t.allocator.alloc(u8, stride * 800);
        defer t.allocator.free(pixels);
        try r.readback(pixels, stride);
        try t.expect(!std.mem.eql(u8, start_pixels.?[100 * stride .. 500 * stride], pixels[100 * stride .. 500 * stride]));
    }

    try d.store.applySnapshot(try app.protocol.parse(Snapshot, t.allocator, head ++ "completed" ++ body ++ reply ++ tail), "thread");
    for (0..100) |i| {
        now += 0.04;
        _ = try d.frame(1280, 800, 1, now, false);
        if (i > 0 and !d.frameRequested()) break;
    }
    try t.expect(d.overlay() and d.c.layout.focus_trap != null);
    try t.expectEqual(reply.len, d.work.timeline.streams.get(key).?.shown);
    try t.expect(!d.frameRequested());
}

test "settings preserves consecutive tool flips and respects Reduce Motion" {
    const t = std.testing;
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.bind(null);
    d.system_reduce_motion = false;
    d.prefs.value.ReduceMotion = false;
    d.prefs.value.AutoFoldSteps = true;
    d.store.connected = true;
    try d.store.select("p", "thread");
    const head =
        \\{"Projects":[{"ID":"p","Name":"Project"}],"Threads":[{"ID":"thread","ProjectID":"p"}],
        \\"Runs":[{"ThreadID":"thread","ID":"run","State":"running"}],"Timeline":[
        \\{"Seq":1,"ID":"input","Kind":"input","RunID":"run","Text":"Check the project"},
        \\{"Seq":2,"ID":"one","Kind":"tool","RunID":"run","Title":"shell","Text":"zig version","Status":"completed"}
    ;
    const next = head ++
        \\,{"Seq":3,"ID":"two","Kind":"tool","RunID":"run","Title":"shell","Text":"zig env","Status":"completed"}
    ;
    const last = next ++
        \\,{"Seq":4,"ID":"three","Kind":"tool","RunID":"run","Title":"shell","Text":"zig build","Status":"running"}
    ;
    try d.store.applySnapshot(try app.protocol.parse(app.protocol.Snapshot, t.allocator, head ++ "]}"), "thread");
    _ = try d.frame(1280, 800, 1, 1, false);
    d.modal.show(.agents);
    for (0..24) |i| _ = try d.frame(1280, 800, 1, 1.04 + @as(f64, @floatFromInt(i)) * 0.04, false);
    const shell_time = d.c.workbench_time;
    try d.store.applySnapshot(try app.protocol.parse(app.protocol.Snapshot, t.allocator, next ++ "]}"), "thread");
    _ = try d.frame(1280, 800, 1, 2.04, false);
    try t.expectEqual(1, d.work.timeline.tool_flips.count());
    try t.expect(d.c.animationRate() > 0 and d.c.animationRate() <= 30);
    _ = try d.frame(1280, 800, 1, 2.13, false);
    try t.expect(d.c.animationRate() > 0);
    _ = try d.frame(1280, 800, 1, 2.55, false);
    try t.expectEqual(0, d.work.timeline.tool_flips.count());
    try t.expect(d.c.workbench_time > shell_time);
    try t.expect(!d.c.paused() and d.c.hasModal());
    d.prefs.value.ReduceMotion = true;
    try d.store.applySnapshot(try app.protocol.parse(app.protocol.Snapshot, t.allocator, last ++ "]}"), "thread");
    _ = try d.frame(1280, 800, 1, 2.6, false);
    try t.expectEqual(0, d.work.timeline.tool_flips.count());
    try t.expectEqual(0, d.c.animationRate());
}

test "first terminal transition animates and settles after a delayed paint" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const renderer = try draw.gpu.Renderer.open(null, 2000, 1420, 2);
    defer renderer.close();
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, renderer);
    defer d.deinit();
    d.bind(null);
    d.system_reduce_motion = false;
    _ = try d.frame(2000, 1420, 2, 0, false);
    d.warmupSettingsUi();
    _ = try d.frame(2000, 1420, 2, 1, false);
    try d.setSurface(.cli);
    // The 240 ms transition starts at the first paint, even when that paint is late.
    const first_paint = 1.350;
    for ([_]f64{ first_paint, 1.414, 1.494, 1.574, 1.606, 1.67, 1.9 }, 0..) |now, i| {
        _ = try d.frame(2000, 1420, 2, now, false);
        const stage = (try d.c.memory(wb.id("stage.trans"))).tween.?;
        if (i == 0) {
            try t.expect(stage.value == 0 and d.c.animationRate() > 0);
        } else if (now < first_paint + 0.240) {
            try t.expect(stage.value > 0 and stage.value < 1 and d.c.animationRate() > 0);
        } else {
            try t.expectEqual(1, stage.value);
        }
    }
    try t.expectEqual(0, d.c.animationRate());
}

test "Windows runtime monitor samples real D3D11 GPU utilization, adapter name, and VRAM" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const t = std.testing;
    const renderer = draw.gpu.Renderer.open(null, 1280, 720, 1) catch return error.SkipZigTest;
    defer renderer.close();

    var sampler: platform.process_metrics.Sampler = .{};
    defer sampler.deinit(t.allocator);

    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, renderer);
    defer d.deinit();
    d.bind(null);
    _ = try d.frame(1280, 720, 1, 1.0, false);

    var first = try sampler.sample(t.allocator, null);
    defer first.deinit(t.allocator);
    if (first.device_gpu_name.len == 0) return error.SkipZigTest; // Software-only WARP runner.
    try t.expect(first.has_proc_gpu);
    try t.expect(first.self_gpu_mem_bytes > 0);
    try t.expect(first.device_gpu_mem_bytes > 0);

    // Render a burst of real GPU frames over >= 60 ms so D3DKMT per-process RunningTime advances.
    const start_ns = std.Io.Clock.awake.now(t.io).nanoseconds;
    var now: f64 = 1.016;
    while (std.Io.Clock.awake.now(t.io).nanoseconds - start_ns < 80 * std.time.ns_per_ms) {
        d.c.cache.full = null;
        _ = try d.frame(1280, 720, 1, now, false);
        now += 0.016;
    }

    var second = try sampler.sample(t.allocator, null);
    defer second.deinit(t.allocator);
    try t.expect(second.has_rate_delta);
    try t.expect(second.has_proc_gpu);
    try t.expect(second.device_gpu_percent != null);
    try t.expect(second.device_gpu_percent.? >= 0 and second.device_gpu_percent.? <= 100.0);
    try t.expect(second.total_gpu_percent > 0 and second.total_gpu_percent <= 100.0);
}

test "a late startup cannot attach old snapshot and explorer tickets to a new selection" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    var early = EarlyStart{ .project = "p", .thread_id = "first", .snapshot = 123, .files = 456 };
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false, .dir = dir }, null);
    defer d.deinit();
    d.work.workspace_open = true;
    d.pane.tab = .files;
    try d.store.select("p", "second");
    early.worker = try app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = dir }, null, null);
    defer if (early.worker) |worker| worker.destroy();
    d.starter = try std.Thread.spawn(app.worker_thread, struct {
        fn finish(state: *EarlyStart) void {
            state.done.store(true, .release);
        }
    }.finish, .{&early});
    d.early_start = &early;
    d.joinStarter();
    try t.expect(d.worker != null and early.worker == null);
    try t.expect(d.store.pending_snapshot == null and d.store.refresh_snapshot);
    try t.expectEqual(0, d.files_refresh_ticket);
    try t.expectEqualStrings("second", d.store.active_thread);
}

test "desktop restart waits for a new daemon and leaves other clients' replacement running" {
    const t = std.testing;
    const exe = std.mem.span(std.c.getenv("KEPHAL_TEST_DAEMON_EXE") orelse return error.SkipZigTest);
    if (exe.len == 0) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    defer _ = app.daemon.shutdownIfIdle(t.allocator, t.io, dir);
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false, .daemon_exe = exe, .dir = dir }, null);
    defer d.deinit();
    d.bind(null);
    try d.connect();

    const waitReady = struct {
        fn wait(desk: *Desktop) !i64 {
            const deadline = std.Io.Clock.awake.now(t.io).toMilliseconds() + 15_000;
            while (std.Io.Clock.awake.now(t.io).toMilliseconds() < deadline) {
                try desk.drain();
                if (desk.starter == null and desk.store.connected and desk.restart_phase == .idle) {
                    if (desk.store.daemon) |pong| return pong.value.PID;
                }
                try t.io.sleep(.fromMilliseconds(10), .awake);
            }
            return error.DaemonStartTimeout;
        }
    }.wait;
    const old = try waitReady(&d);
    try t.expect(old > 0);
    data.beginManualQuotaRefresh(&d, 1);
    try actions.workAction(&d, .restart_daemon);
    try actions.workAction(&d, .restart_daemon);
    data.finishManualQuotaRequest(&d, "Canceled");
    try t.expect(!d.work.quotas_loading and !d.catalog.quotas_refresh_ok and d.catalog.quotas_refresh_error.len == 0);
    // Simulate a long delay before the launcher completes. The reconnect
    // deadline must be relative to readiness, independent of frame time.
    d.c.now += 60;
    const current = try waitReady(&d);
    try t.expect(current > 0 and current != old);
    try t.expect(d.reconnect_deadline_ms > 0);
    try app.daemon.startAfterShutdown(t.allocator, "invalid-exe", dir, old);
    // Simulate a previous Windows ping with PID 0 and no observable lock gap.
    try app.daemon.startAfterShutdown(t.allocator, "invalid-exe", dir, 0);
    const client: app.ipc_client.Client = .{ .io = t.io, .data_dir = dir };
    const info = try client.ping(t.allocator);
    defer info.deinit();
    try t.expectEqual(current, info.value.PID);
}

test "cold start with file explorer open loads, recovers from startup races, and renders files cleanly" {
    const t = std.testing;
    const raw_exe = std.c.getenv("KEPHAL_TEST_DAEMON_EXE") orelse return error.SkipZigTest;
    const daemon_exe = std.mem.span(raw_exe);
    if (daemon_exe.len == 0) return error.SkipZigTest;

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "repo/src");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/README.md", .data = "# Hello\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/Makefile", .data = "all:\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/src/main.zig", .data = "pub fn main() void {}\n" });
    try tmp.dir.createDirPath(t.io, "data");

    const repo_dir = try tmp.dir.realPathFileAlloc(t.io, "repo", t.allocator);
    defer t.allocator.free(repo_dir);
    const data_dir = try tmp.dir.realPathFileAlloc(t.io, "data", t.allocator);
    defer t.allocator.free(data_dir);

    // Seed project + thread in daemon DB and capture snapshot JSON for ui-bootstrap-cache.bin.
    try app.daemon.ensureDaemon(t.allocator, daemon_exe, data_dir);
    const client: app.ipc_client.Client = .{ .io = t.io, .data_dir = data_dir };
    const proj = try client.typed(app.protocol.Project, t.allocator, "project.import", "", .{ .Path = repo_dir }, 5000);
    defer proj.deinit();
    const thr = try client.typed(app.protocol.Thread, t.allocator, "thread.create", "", .{ .ProjectID = proj.value.ID, .Title = "cold" }, 5000);
    defer thr.deinit();
    const snap_p = try std.json.Stringify.valueAlloc(t.allocator, app.protocol.ThreadParams{ .ThreadID = thr.value.ID }, .{ .emit_null_optional_fields = false });
    defer t.allocator.free(snap_p);
    const snap_res = try client.call(t.allocator, "snapshot", "", snap_p, 5000);
    defer snap_res.deinit();
    const snap_bytes = try t.allocator.dupe(u8, snap_res.response.value.result.bytes);
    defer t.allocator.free(snap_bytes);

    var bc = bootstrap_cache.Cache{};
    defer bc.deinit(t.allocator);
    bc.updateSnapshot(t.allocator, thr.value.ID, snap_bytes);
    bc.save(t.allocator, t.io, data_dir);

    const layout_json = try std.fmt.allocPrint(
        t.allocator,
        "{{\"LayoutVersion\":4,\"Project\":\"{s}\",\"Thread\":\"{s}\",\"ShowWorkspace\":true,\"WorkspacePage\":0,\"Surface\":\"desktop\"}}",
        .{ proj.value.ID, thr.value.ID },
    );
    defer t.allocator.free(layout_json);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "data/layout.json", .data = layout_json });

    const files_body = try std.json.Stringify.valueAlloc(t.allocator, app.protocol.FileParams{
        .ProjectID = proj.value.ID,
        .ThreadID = thr.value.ID,
    }, .{ .emit_null_optional_fields = false });
    defer t.allocator.free(files_body);

    const renderer = draw.gpu.Renderer.open(null, 1440, 900, 1) catch null;
    defer if (renderer) |r| r.close();

    const assertWorkspacePixels = struct {
        fn check(r: *draw.gpu.Renderer, d: *Desktop, now_ptr: *f64) !void {
            _ = try d.frame(1440, 900, 1, now_ptr.*, false);
            now_ptr.* += 0.016;
            _ = try d.frame(1440, 900, 1, now_ptr.*, false);
            now_ptr.* += 0.016;
            const stride: usize = 1440 * 4;
            const cached_px = try t.allocator.alloc(u8, stride * 900);
            defer t.allocator.free(cached_px);
            try r.readback(cached_px, stride);

            d.c.clearIslands();
            d.c.cache.full = null;
            _ = try d.frame(1440, 900, 1, now_ptr.*, false);
            const fresh_px = try t.allocator.alloc(u8, stride * 900);
            defer t.allocator.free(fresh_px);
            try r.readback(fresh_px, stride);

            const ws = d.work.workspace_rect;
            const x0: usize = @intFromFloat(@max(0, ws.x));
            const y0: usize = @intFromFloat(@max(0, ws.y));
            const x1: usize = @min(@as(usize, 1440), @as(usize, @intFromFloat(@ceil(ws.right()))));
            const y1: usize = @min(@as(usize, 900), @as(usize, @intFromFloat(@ceil(ws.bottom()))));
            var mismatches: usize = 0;
            for (y0..y1) |py| {
                for (x0..x1) |px| {
                    const off = py * stride + px * 4;
                    var diff: u8 = 0;
                    for (0..4) |ch| {
                        const a_c = cached_px[off + ch];
                        const b_c = fresh_px[off + ch];
                        const dc = if (a_c > b_c) a_c - b_c else b_c - a_c;
                        if (dc > diff) diff = dc;
                    }
                    if (diff > 2) mismatches += 1;
                }
            }
            try t.expectEqual(@as(usize, 0), mismatches);
        }
    }.check;

    // Case 1: daemon already running + early "files" prefetch loads before Frame 1.
    {
        const early_w = try app.worker.AsyncWorker.create(std.heap.c_allocator, .{ .io = t.io, .data_dir = data_dir }, .{});
        const snap_ticket = try early_w.submit("snapshot", "", snap_p, 10000);
        const files_ticket = try early_w.submit("files", "", files_body, 10000);
        _ = try early_w.submit("ping", "", "null", 3000);
        _ = try early_w.submit("settings.get", "", "null", 5000);
        t.io.sleep(.fromMilliseconds(120), .awake) catch {};

        var d = try Desktop.init(t.allocator, t.io, .{ .dir = data_dir, .daemon_exe = daemon_exe, .persist = true }, renderer);
        defer d.deinit();
        d.bind(null);
        try d.attachEarlyWorker(early_w, snap_ticket, files_ticket);
        try d.drain();

        var now: f64 = 1.0;
        for (0..80) |_| {
            try d.drain();
            _ = try d.frame(1440, 900, 1, now, false);
            now += 0.016;
            if (d.pane.files.nodes.len >= 3 and d.pane.files.tree_visible.items.len >= 3 and d.files_loaded_live) break;
            t.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
        try t.expect(d.files_loaded_live);
        try t.expect(d.pane.files.nodes.len >= 3);
        try t.expect(d.pane.files.tree_visible.items.len >= 3);
        if (renderer) |r| try assertWorkspacePixels(r, &d, &now);

        // Simulate a transient "files" failure after first_snapshot has already been consumed
        // (e.g. daemon restart mid-startup): must arm pane_reload_pending and reload on reconnect.
        d.pane.files.resetTree();
        d.files_loaded_live = false;
        d.files_refresh_ticket = 9999;
        d.pane.files.files_refreshing = true;
        d.store.connected = false;
        var failed = app.worker.Completion{
            .allocator = t.allocator,
            .ticket = 9999,
            .method = "files",
            .outcome = .{ .rpc = error.DaemonUnavailable },
        };
        data.completion(&d, &failed);
        try t.expect(d.pane_reload_pending);
        try t.expect(!d.pane.files.files_refreshing);

        // Reconnect signal must automatically re-fetch the open file explorer.
        var online_ev = app.worker.Completion{
            .allocator = t.allocator,
            .outcome = .{ .connection = null },
        };
        try d.store.consumeCompletion(&online_ev);
        d.store.connected = false; // Trigger !prev_connected in drainStore via a live worker reconnect.
        const q = d.worker.?;
        const re_ev = try std.heap.c_allocator.create(app.worker.Completion);
        re_ev.* = .{ .allocator = std.heap.c_allocator, .outcome = .{ .connection = null } };
        q.putBackFront(re_ev);
        for (0..80) |_| {
            try d.drain();
            _ = try d.frame(1440, 900, 1, now, false);
            now += 0.016;
            if (d.pane.files.nodes.len >= 3 and d.files_loaded_live) break;
            t.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
        try t.expect(d.files_loaded_live);
        try t.expect(d.pane.files.nodes.len >= 3);
    }

    // Case 2: stale/deleted Project ID in layout.json falls back cleanly to live project and loads files.
    {
        const stale_layout = "{\"LayoutVersion\":4,\"Project\":\"DELETED_PROJECT_ID\",\"Thread\":\"DELETED_THREAD_ID\",\"ShowWorkspace\":true,\"WorkspacePage\":0,\"Surface\":\"desktop\"}";
        try tmp.dir.writeFile(t.io, .{ .sub_path = "data/layout.json", .data = stale_layout });

        const early_w = try app.worker.AsyncWorker.create(std.heap.c_allocator, .{ .io = t.io, .data_dir = data_dir }, .{});
        const snap_ticket = try early_w.submit("snapshot", "", "{\"ThreadID\":\"DELETED_THREAD_ID\"}", 10000);
        const files_ticket = try early_w.submit("files", "", "{\"ProjectID\":\"DELETED_PROJECT_ID\",\"ThreadID\":\"DELETED_THREAD_ID\"}", 10000);
        t.io.sleep(.fromMilliseconds(80), .awake) catch {};

        var d = try Desktop.init(t.allocator, t.io, .{ .dir = data_dir, .daemon_exe = daemon_exe, .persist = true }, renderer);
        defer d.deinit();
        d.bind(null);
        try d.attachEarlyWorker(early_w, snap_ticket, files_ticket);
        try d.drain();

        var now: f64 = 1.0;
        for (0..100) |_| {
            try d.drain();
            _ = try d.frame(1440, 900, 1, now, false);
            now += 0.016;
            if (d.pane.files.nodes.len >= 3 and d.files_loaded_live and std.mem.eql(u8, d.store.active_project, proj.value.ID)) break;
            t.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
        try t.expectEqualStrings(proj.value.ID, d.store.active_project);
        try t.expect(d.files_loaded_live);
        try t.expect(d.pane.files.nodes.len >= 3);
    }

    // Restore valid layout.json for Case 3: true cold start (daemon stopped BEFORE GUI launches).
    try tmp.dir.writeFile(t.io, .{ .sub_path = "data/layout.json", .data = layout_json });
    _ = app.daemon.shutdownIfIdle(t.allocator, t.io, data_dir);
    for (0..60) |_| {
        const pong = client.typed(app.protocol.ConnectInfo, t.allocator, "ping", "", null, 150) catch break;
        pong.deinit();
        t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    defer _ = app.daemon.shutdownIfIdle(t.allocator, t.io, data_dir);
    {
        const early_w = try app.worker.AsyncWorker.create(std.heap.c_allocator, .{ .io = t.io, .data_dir = data_dir }, .{});
        const snap_ticket = try early_w.submit("snapshot", "", snap_p, 10000);
        const files_ticket = try early_w.submit("files", "", files_body, 10000);
        _ = try early_w.submit("ping", "", "null", 3000);
        _ = try early_w.submit("settings.get", "", "null", 5000);
        t.io.sleep(.fromMilliseconds(40), .awake) catch {};

        var d = try Desktop.init(t.allocator, t.io, .{ .dir = data_dir, .daemon_exe = daemon_exe, .persist = true }, renderer);
        defer d.deinit();
        d.bind(null);
        try d.attachEarlyWorker(early_w, snap_ticket, files_ticket);
        try d.drain();

        var now: f64 = 1.0;
        for (0..250) |_| {
            try d.drain();
            _ = try d.frame(1440, 900, 1, now, false);
            now += 0.016;
            if (d.pane.files.nodes.len >= 3 and d.pane.files.tree_visible.items.len >= 3 and d.files_loaded_live) break;
            t.io.sleep(.fromMilliseconds(25), .awake) catch {};
        }
        try t.expect(d.files_loaded_live);
        try t.expect(d.pane.files.nodes.len >= 3);
        try t.expect(d.pane.files.tree_visible.items.len >= 3);
        if (renderer) |r| try assertWorkspacePixels(r, &d, &now);
    }
}

test "bootstrap serialization bounds escaped output even when the latest tool entry alone exceeds the budget" {
    const t = std.testing;
    const limit = bootstrap_cache.max_snapshot_bytes;
    const storage = try t.allocator.alloc(u8, limit);
    defer t.allocator.free(storage);
    var bounded = std.heap.FixedBufferAllocator.init(storage);
    const bytes = try t.allocator.alloc(u8, limit / 4);
    defer t.allocator.free(bytes);
    @memset(bytes, 1); // Each byte encodes as six JSON bytes.
    const encoded = (try Desktop.serializeBootstrapSnapshotAlloc(bounded.allocator(), .{
        .Timeline = &.{.{ .Kind = "tool", .OutputTail = bytes }},
    })) orelse return error.ExpectedCompactBootstrap;
    const parsed = try app.protocol.parse(app.protocol.Snapshot, t.allocator, encoded);
    defer parsed.deinit();
    try t.expect(parsed.value.HasOlder);
    try t.expectEqual(0, parsed.value.Timeline.?.len);
}

test "serializeBootstrapSnapshotAlloc trims oversized timelines to compact recent tail under max_snapshot_bytes" {
    const t = std.testing;
    const a = t.allocator;
    const big = try a.alloc(u8, 256 * 1024);
    defer a.free(big);
    @memset(big, 'x');

    var entries: [60]app.protocol.Entry = undefined;
    var ids: [60][12]u8 = undefined;
    for (&entries, 0..) |*e, i| {
        const id_slice = std.fmt.bufPrint(&ids[i], "e-{d}", .{i + 1}) catch unreachable;
        e.* = .{
            .ID = id_slice,
            .Seq = @intCast(i + 1),
            .Kind = if (i + 1 == 60) "assistant" else "tool",
            .Status = "completed",
            .Text = if (i + 1 >= 55) "compact latest message" else big,
        };
    }

    const snap: app.protocol.Snapshot = .{
        .CutoffSeq = 999,
        .Timeline = &entries,
        .TimelineDelta = true,
        .HasOlder = false,
    };
    const encoded = (try Desktop.serializeBootstrapSnapshotAlloc(a, snap)) orelse return error.ExpectedCompactBootstrap;
    defer a.free(encoded);
    try t.expect(encoded.len <= bootstrap_cache.max_snapshot_bytes);

    const parsed = try app.protocol.parse(app.protocol.Snapshot, a, encoded);
    defer parsed.deinit();
    try t.expect(!parsed.value.TimelineDelta);
    try t.expect(parsed.value.HasOlder);
    const tl = parsed.value.Timeline orelse return error.ExpectedTimeline;
    try t.expect(tl.len >= 1 and tl.len <= 48);
    try t.expectEqualStrings("e-60", tl[tl.len - 1].ID);
    try t.expectEqualStrings("compact latest message", tl[tl.len - 1].Text);

    // Clearing the only stored section in a snapshot-only cache removes the stale disk file on save.
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    var bc: bootstrap_cache.Cache = .{};
    defer bc.deinit(a);
    bc.updateSnapshot(a, "t1", encoded);
    bc.save(a, t.io, dir);
    const loaded1 = bootstrap_cache.load(a, t.io, dir) orelse return error.ExpectedSavedCache;
    loaded1.deinit(a);
    bc.clearSnapshot(a);
    bc.save(a, t.io, dir);
    try t.expect(bootstrap_cache.load(a, t.io, dir) == null);
}

/// The project of a DAG run started from the GUI. The sidebar scope wins over the
/// active project, so the run starts in the project that the user sees.
pub fn dagProjectId(d: *const Desktop) []const u8 {
    const projects: []const app.protocol.Project = if (d.store.snapshot) |snap| (snap.value.Projects orelse &.{}) else &.{};
    return wb.sidebar.scopedProjectId(&d.work.side, projects, d.store.active_project);
}

test {
    _ = bootstrap_cache;
    _ = data;
    _ = bots;
    _ = fs_watch;
}

test "legacy workspace migrates once and project dock order survives restart without stale browser IDs" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "layout.json", .data =
        \\{"Project":"a","Thread":"a1","ShowWorkspace":true,"WorkspacePage":3,"Main":55,"WorkspaceBottom":true}
    });
    {
        var d = try Desktop.init(t.allocator, t.io, .{ .dir = dir }, null);
        defer d.deinit();
        try t.expect(d.work.workspace_open and d.work.workspace_bottom and d.pane.tab == .github);
        d.pane.git.hub_tab = .issues;
        d.pane.browser.active_tab = 117;
        try d.pane.panels.append(d.a, .{ .tab = .browser, .browser_id = 117 });
        try d.pane.panels.append(d.a, .{ .tab = .github, .issues = true });
        try d.select("b", "b1");
        try t.expect(!d.work.workspace_open);
        d.pane.tab = .changes;
        try d.togglePane();
        try d.flush();
    }
    {
        var d = try Desktop.init(t.allocator, t.io, .{ .dir = dir }, null);
        defer d.deinit();
        try t.expectEqualStrings("b", d.store.active_project);
        try t.expect(d.work.workspace_open and !d.work.workspace_bottom and d.pane.tab == .changes);
        try d.select("a", "a2");
        try t.expect(d.work.workspace_open and d.work.workspace_bottom and d.pane.tab == .github);
        try t.expectApproxEqAbs(@as(f32, 0.45), d.work.workspace_fraction, 0.0001);
        try t.expectEqual(2, d.pane.panels.items.len);
        try t.expectEqual(0, d.pane.browser.active_tab);
        try t.expect(d.pane.panels.items[0].tab == .browser and d.pane.panels.items[0].browser_id == 0);
        try t.expect(d.pane.panels.items[1].issues and d.pane.git.hub_tab == .issues);
        try d.select("c", "c1");
        try t.expect(!d.work.workspace_open and d.pane.panels.items.len == 0);
    }
}

test "macOS native layer tree switches tabs, modals, and sessions smoothly" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const Snapshot = app.protocol.Snapshot;
    const Obj = ?*anyopaque;
    const objc = struct {
        extern "c" fn objc_getClass(name: [*:0]const u8) Obj;
        extern "c" fn sel_registerName(name: [*:0]const u8) usize;
        extern "c" fn objc_msgSend() void;
        extern "c" fn objc_retain(obj: Obj) Obj;
        extern "c" fn objc_release(obj: Obj) void;
        fn makeRoot(scale: f64) Obj {
            const cls = objc_getClass("CALayer");
            const get_fn: *const fn (Obj, usize) callconv(.c) Obj = @ptrCast(&objc_msgSend);
            const layer = objc_retain(get_fn(cls, sel_registerName("layer")));
            const set_scale: *const fn (Obj, usize, f64) callconv(.c) void = @ptrCast(&objc_msgSend);
            set_scale(layer, sel_registerName("setContentsScale:"), scale);
            return layer;
        }
    };
    const root_layer = objc.makeRoot(2.0) orelse return error.SkipZigTest;
    defer objc.objc_release(root_layer);
    const renderer = try draw.gpu.Renderer.open(.{ .display = root_layer, .window = root_layer }, 1920, 1200, 2.0);
    defer renderer.close();

    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, renderer);
    defer d.deinit();
    d.bind(null);
    d.system_reduce_motion = false;
    d.prefs.value.ReduceMotion = false;
    d.store.connected = true;

    const snap1 =
        \\{"CutoffSeq":1,"Projects":[{"ID":"p","Name":"Benchmark"}],"Threads":[{"ID":"t1","ProjectID":"p","Title":"Session One"},{"ID":"t2","ProjectID":"p","Title":"Session Two"}],
        \\"Timeline":[{"Seq":1,"ID":"m1","Kind":"input","Text":"Compare macOS and Linux rendering paths"},
        \\{"Seq":2,"ID":"m2","Kind":"assistant","Text":"Analyzed the Core Animation retained layer tree and Vulkan fragment shader pipelines across light and dark modes."}]}
    ;
    const snap2 =
        \\{"CutoffSeq":1,"Projects":[{"ID":"p","Name":"Benchmark"}],"Threads":[{"ID":"t1","ProjectID":"p","Title":"Session One"},{"ID":"t2","ProjectID":"p","Title":"Session Two"}],
        \\"Timeline":[{"Seq":1,"ID":"m3","Kind":"input","Text":"Optimize switching animations and image loading reveal"},
        \\{"Seq":2,"ID":"m4","Kind":"assistant","Text":"Profiling tab transitions, modal open/dismiss animations, and asynchronous image decode transitions across sessions."},
        \\{"Seq":3,"ID":"m5","Kind":"input","Text":"Verify zero frame drops at 120 Hz ProMotion"},
        \\{"Seq":4,"ID":"m6","Kind":"assistant","Text":"Confirmed glyph run batching stays intact during scale and slide reveals, keeping frame times well within the 8.33 ms budget."}]}
    ;

    try d.store.select("p", "t1");
    try d.store.applySnapshot(try app.protocol.parse(Snapshot, t.allocator, snap1), "t1");
    var now: f64 = 1.0;
    _ = try d.frame(1920, 1200, 2.0, now, false);

    // 1. Switch directly to the final session page and reuse its glyphs.
    try d.store.select("p", "t2");
    try d.store.applySnapshot(try app.protocol.parse(Snapshot, t.allocator, snap2), "t2");
    var max_switch_misses: u32 = 0;
    for (0..12) |i| {
        now += 1.0 / 120.0;
        _ = try d.frame(1920, 1200, 2.0, now, false);
        if (i == 0) {
            try t.expectEqual(4, d.work.timeline.segments.items.len);
            try t.expect(!d.work.timeline.isCompletionAnimating(now));
            try t.expectEqual(0, d.c.animationRate());
        }
        if (i != 0) max_switch_misses = @max(max_switch_misses, renderer.text_cache.frame_misses);
    }
    try t.expect(max_switch_misses <= 8);

    // 2. Let the sheet finish opening before measuring page switches.
    d.modal.show(.appearance);
    for (0..40) |_| {
        now += 1.0 / 60.0;
        _ = try d.frame(1920, 1200, 2.0, now, false);
    }

    // 3. Switching pages snaps the rail and content without invalidating the workbench.
    var max_return_misses: u32 = 0;
    for ([_]settings.SettingsTab{ .projects, .appearance, .projects }, 0..) |tab, ti| {
        const key = w.childId(settings.id("settings.tab"), @backingInt(tab));
        for (d.c.layout.regions.items) |region| {
            if (region.id != key) continue;
            const rect = region.rect;
            const center = @import("core").geometry.Vec2{ .x = rect.x + rect.w / 2, .y = rect.y + rect.h / 2 };
            try d.c.feed(.{ .down = center });
            try d.c.feed(.{ .up = center });
            break;
        } else return error.MissingSettingsTab;
        for (0..10) |i| {
            now += 1.0 / 120.0;
            const mode = try d.frame(1920, 1200, 2.0, now, false);
            try t.expectEqual(tab, d.modal.tab);
            try t.expectEqual(0, d.c.animationRate());
            if (i >= 2) try t.expectEqual(draw.Mode.unchanged, mode);
            if (ti == 2) max_return_misses = @max(max_return_misses, renderer.text_cache.frame_misses);
        }
    }
    // Returning to an already-visited tab should hit the warm text cache instead of re-rasterizing.
    try t.expect(max_return_misses <= 8);

    // 4. Dismiss Settings modal (sheet slide-down + fade); must not wipe warm cache mid-dismiss.
    const cached_before_dismiss = renderer.text_cache.entries.count();
    d.modal.open = false;
    for (0..14) |_| {
        now += 1.0 / 120.0;
        _ = try d.frame(1920, 1200, 2.0, now, false);
    }
    try t.expect(!d.modal.open);
    try t.expect(renderer.text_cache.entries.count() * 2 >= cached_before_dismiss);
}

test "wallpaper changes reuse the source, clarity changes only ink, solid mode releases textures" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const renderer = try draw.gpu.Renderer.open(null, 960, 640, 1);
    defer renderer.close();
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, renderer);
    defer d.deinit();
    d.bind(null);
    const hc = ui.theme.system_high_contrast;
    defer ui.theme.system_high_contrast = hc;
    ui.theme.system_high_contrast = false;
    d.modal.system_reduce_transparency = false;
    const prefs = &d.prefs.value;
    prefs.ReduceMotion = true;
    prefs.GlassTransparency = 100;
    prefs.Wallpaper = "preset:mist_forest";
    prefs.WallpaperBlur = 0;
    prefs.WallpaperTextClarity = 0;
    _ = try d.frame(960, 640, 1, 0, false);
    const sharp = d.c.wallpaper;
    try t.expect(sharp.base != 0 and sharp.panel == sharp.base);
    const pixels = d.wallpaper.source.?.pixels.ptr;
    const before = d.c.palette.text_subtle;
    prefs.WallpaperTextClarity = 100;
    _ = try d.frame(960, 640, 1, 1, false);
    try t.expectEqual(sharp.revision, d.c.wallpaper.revision);
    try t.expect(!std.meta.eql(before, d.c.palette.text_subtle));
    prefs.WallpaperBlur = 90;
    _ = try d.frame(960, 640, 1, 2, false);
    const soft = d.c.wallpaper;
    try t.expect(soft.revision > sharp.revision and soft.base != soft.panel);
    try t.expectEqual(pixels, d.wallpaper.source.?.pixels.ptr);
    _ = try d.frame(960, 640, 1, 3, false);
    try t.expectEqual(soft.revision, d.c.wallpaper.revision);
    prefs.ReduceTransparency = true;
    _ = try d.frame(960, 640, 1, 4, false);
    try t.expect(!d.c.wallpaper_visible and d.wallpaper.source == null);
    prefs.ReduceTransparency = false;
    ui.theme.system_high_contrast = true;
    _ = try d.frame(960, 640, 1, 5, false);
    try t.expect(!d.c.wallpaper_visible and d.c.palette.glass_level == 0);
    ui.theme.system_high_contrast = false;
    _ = try d.frame(960, 640, 1, 6, false);
    try t.expect(d.c.wallpaper_visible and d.c.wallpaper.revision > soft.revision);
    prefs.Wallpaper = "";
    _ = try d.frame(960, 640, 1, 7, false);
    try t.expect(!d.c.wallpaper_visible and d.wallpaper.published == null);
}
