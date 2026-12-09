//! Keep one WorkbenchState per window. Dispatch the returned intents before
//! replacing the store snapshot or beginning the next UI frame.
const std = @import("std");
pub const core = @import("core");
pub const ui = @import("ui");
pub const app = @import("app");
pub const rich = @import("rich");
pub const w = ui.widgets;
pub const p = app.protocol;
pub const Store = app.store.AppStore;
pub const C = w.UiContext;
pub const R = core.geometry.Rect;
pub const rect = w.rect;
pub const Point = core.geometry.Vec2;
pub const quota_popover = @import("quota_popover.zig");
pub const titlebar = @import("titlebar.zig");
pub const sidebar = @import("sidebar.zig");
pub const sidebar_dag_tree = @import("sidebar_dag_tree.zig");
pub const cli_stage = @import("cli_stage.zig");
pub const chat = @import("chat.zig");
pub const chat_navigator = @import("chat_navigator.zig");
pub const chat_annotations = @import("chat_annotations.zig");
pub const composer = @import("composer.zig");
pub const thinking_orb = @import("thinking_orb.zig");
pub const markdown_view = @import("markdown_view.zig");
pub const mermaid_view = @import("mermaid_view.zig");
pub const image_lightbox = @import("image_lightbox.zig");
pub const live_shimmer = @import("live_shimmer.zig");
pub const subagent_card = @import("subagent_card.zig");
pub const ask_card = @import("ask_card.zig");
const plan_card = @import("plan_card.zig");
const tool_classify = @import("tool_classify.zig");
pub const StudioMode = enum { chat, board, dag, hud, models, tern };
pub const Model = struct { runtime: []const u8, model: []const u8, provider: []const u8 = "" };
pub const SessionTelemetry = struct {
    total_tokens: i64 = 0,
    input_tokens: i64 = 0,
    output_tokens: i64 = 0,
    context_tokens: i64 = 0,
    context_window: i64 = 0,
    context_percent: f32 = 0,
    tok_per_sec: f32 = 0,
};
pub const MermaidBitmapLookup = *const fn (?*anyopaque, u64, bool) ?[]const u8;
pub const CliTab = struct {
    block_id: []const u8 = "",
    title: []const u8 = "",
    agent_kind: []const u8 = "shell",
    host_kind: []const u8 = "builtin",
    host_label: []const u8 = "",
    shell_label: []const u8 = "",
    cwd: []const u8 = "",
    live: bool = false,
    exited: bool = false,
    project_id: []const u8 = "",
};
pub const WorkbenchAction = union(enum) {
    select_project: []const u8,
    select_thread: struct { project: []const u8, thread: []const u8 },
    new_thread: []const u8,
    rename_thread: p.RenameThreadParams,
    archive_thread: p.ArchiveThreadParams,
    delete_thread: p.DeleteThreadParams,
    send_message: p.TextParams,
    steer_run: p.TextParams,
    cancel_run: p.RunParams,
    select_model: Model,
    set_favorite_model: struct { model: Model, favorite: bool },
    select_effort: []const u8,
    decide_approval: p.ApprovalParams,
    answer_ask_user: p.ApprovalParams,
    open_settings,
    open_command_palette,
    open_project_picker,
    toggle_theme_dark: Point,
    switch_theme_preset: ui.theme.Preset,
    toggle_workspace_pane,
    toggle_drawer,
    set_cli_mode: bool,
    cli_spawn: struct { agent: []const u8, prompt: []const u8, project_id: []const u8 },
    cli_select_tab: []const u8,
    cli_close_tab: []const u8,
    cli_reopen_tab: []const u8,
    open_terminal_settings,
    open_changes,
    switch_studio_mode: StudioMode,
    refresh_quotas,
    restart_daemon,
    minimize,
    maximize,
    close,
    copy_text: []const u8,
    open_link: []const u8,
    pick_attachments,
    unarchive_thread: p.ArchiveThreadParams,
    generate_thread_title: []const u8,
    open_project_settings: []const u8,
    filter_by_project: []const u8,
    checkout_branch: struct { thread_id: []const u8 = "", project_id: []const u8 = "", branch: []const u8, remote: bool = false },
    create_branch: struct { thread_id: []const u8 = "", project_id: []const u8 = "", branch: []const u8 },
    refresh_branches: struct { thread_id: []const u8 = "", project_id: []const u8 = "" },
    invoke_plugin_command: struct { plugin_id: []const u8, command: []const u8 },
    open_updater,
    open_dag_run: struct { run_id: []const u8, open_logs: bool = false },
    cancel_dag_run: []const u8,
    close_dag_run: []const u8,
    clear_dag_history,
    set_permission_mode: struct { thread_id: []const u8 = "", mode: []const u8 },
    set_service_tier: struct { thread_id: []const u8 = "", tier: []const u8 },
    set_orchestrator: struct { thread_id: []const u8 = "", config: p.OrchestratorConfig },
    set_workspace_mode: []const u8,
    save_draft: struct { thread_id: []const u8 = "", text: []const u8 },
    edit_queued_run: struct { run_id: []const u8, thread_id: []const u8 = "", text: []const u8 = "" },
    promote_queued_run: p.RunParams,
    retry_turn: struct { thread_id: []const u8 = "", run_id: []const u8 = "" },
    continue_turn: struct { thread_id: []const u8 = "", run_id: []const u8 = "" },
    install_runtime: []const u8,
    paste_clipboard_image,
    preview_local_web: []const u8,
    invoke_host_command: struct { action: []const u8, args: []const u8 = "" },
    request_mermaid_bitmap: struct { hash: u64, source: []const u8, dark: bool },
    nav_back,
    nav_forward,
};

pub fn id(comptime key: []const u8) u64 {
    return comptime std.hash.Wyhash.hash(0x776f726b, key);
}
pub fn keyId(parent: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(parent, key);
}
pub fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
pub fn contains(s: []const u8, q: []const u8) bool {
    return std.ascii.findIgnoreCase(s, q) != null;
}
pub fn fallback(s: []const u8, default: []const u8) []const u8 {
    return if (s.len > 0) s else default;
}
pub fn num(i: anytype) f32 {
    return @floatFromInt(i);
}

pub fn textWidth(c: *C, label: []const u8, px: f32, weight: w.FontWeight) !f32 {
    var line = try c.text.layoutLines(c.temp(), label, .{ .px = px * c.scale, .weight = weight }, 0, .none, false);
    defer line.deinit();
    return @ceil(line.metrics.width / c.scale);
}

pub fn searchField(c: *C, key: u64, r: R, editor: *core.editor_core.EditorCore, placeholder: []const u8, shortcut: bool) !w.EditorResult {
    const focused = c.layout.focused == key;
    try c.border(r, 9, c.palette.surface, if (focused) c.palette.focus else c.palette.border_subtle, 1 / c.scale);
    try c.icon(.search, rect(r.x + 10, r.y + (r.h - 15) / 2, 15, 15), c.palette.icon_muted);
    const badge_width: f32 = if (shortcut) 57 else 4;
    const input = rect(r.x + 25, r.y, @max(0, r.w - 25 - badge_width), r.h);
    if (shortcut) try w.keycap(c, rect(r.right() - 54, r.y + (r.h - 20) / 2, 47, 20), "Ctrl M");
    return w.textInput(c, key, input, editor, .{ .borderless = true, .placeholder = placeholder });
}

pub const WorkbenchState = struct {
    allocator: std.mem.Allocator,
    chat_font_size: f32 = 15,
    language: app.i18n.Language = .en,
    mode: StudioMode = .chat,
    wallpaper_visible: bool = false,
    quotas: []const p.ProviderQuotaInfo = &.{},
    quotas_loading: bool = false,
    now_unix: i64 = 0,
    quota_open: bool = false,
    quota_rect: R = .{},
    quota_list: core.virtual_list.VirtualList,
    cli_mode: bool = false,
    cli_tabs: []const CliTab = &.{},
    active_cli_block: []const u8 = "",
    cli_composing: bool = false,
    cli_agent: []const u8 = "shell",
    cli_host_label: []const u8 = "",
    cli_shell_label: []const u8 = "",
    cli_prompt: core.editor_core.EditorCore,
    cli_terminal_rect: R = .{},
    cli_launch_list: core.virtual_list.VirtualList,
    cli_tab_list: core.virtual_list.VirtualList,
    drawer_open: bool = false,
    drawer_rect: R = .{},
    stage_rect: R = .{},
    changes: struct { files: usize = 0, added: i64 = 0, removed: i64 = 0 } = .{},
    board_count: usize = 0,
    dag_count: usize = 0,
    workspace_open: bool = false,
    /// Share of the area to the right of the sidebar, from the user's split preference.
    workspace_fraction: f32 = 0.38,
    workspace_bottom: bool = false,
    workspace_rect: R = .{},
    /// Runtime catalog supplied by the host's runtime discovery response.
    runtimes: []const p.RuntimeInfo = &.{},
    dag_runs: []const p.DAGRunRecord = &.{},
    plugin_badges: []const p.PluginBadge = &.{},
    update_state: ?p.AppUpdateState = null,
    branches: []const p.GitBranchInfo = &.{},
    branches_loading: bool = false,
    branches_error: []const u8 = "",
    workspace_mode: []const u8 = "local",
    dragging_files: bool = false,
    needs_reconcile: bool = false,
    session_telemetry: SessionTelemetry = .{},
    draft_save_debounce_sec: f64 = 0.6,
    mermaid_bitmaps: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    mermaid_bitmap_lookup: ?MermaidBitmapLookup = null,
    mermaid_bitmap_ctx: ?*anyopaque = null,
    subagent_drawer: subagent_card.DrawerState = .{},
    images: ?image_lightbox.ImageCache = null,
    lightbox: image_lightbox.LightboxState = .{},
    mention_files: []const []const u8 = &.{},
    side: sidebar.State,
    timeline: chat.State,
    compose: composer.State,
    chrome: titlebar.State,
    content_rect: R = .{},
    prev_stage_mode: StudioMode = .chat,
    prev_stage_cli: bool = false,
    stage_inited: bool = false,
    stage_trans_dir: f32 = 1,
    stage_trans_horiz: bool = true,
    last_error: ?anyerror = null,
    scheduler: ?*core.motion.FrameScheduler = null,
    /// Initialize once and deinit before destroying the window's UiContext.
    pub fn init(a: std.mem.Allocator) !WorkbenchState {
        var side = try sidebar.State.init(a);
        errdefer side.deinit(a);
        var prompt = try core.editor_core.EditorCore.init(a, .{ .multiline = true });
        errdefer prompt.deinit();
        var chrome = try titlebar.State.init(a);
        errdefer chrome.deinit();
        var tabs = core.virtual_list.VirtualList.init(a);
        tabs.setEstimatedHeight(46);
        return .{
            .allocator = a,
            .quota_list = .init(a),
            .side = side,
            .timeline = chat.State.init(a),
            .compose = try composer.State.init(a),
            .chrome = chrome,
            .cli_tab_list = tabs,
            .cli_launch_list = .init(a),
            .cli_prompt = prompt,
        };
    }
    pub fn deinitImages(s: *WorkbenchState, renderer: *ui.scene.vk.Renderer) void {
        if (s.images) |*cache| cache.deinit(renderer) catch |err| std.log.err("Attachment texture cleanup failed: {s}", .{@errorName(err)});
        s.images = null;
    }
    pub fn deinit(s: *WorkbenchState) void {
        s.detach();
        s.cli_prompt.deinit();
        s.cli_launch_list.deinit();
        s.cli_tab_list.deinit();
        s.quota_list.deinit();
        s.mermaid_bitmaps.deinit(s.allocator);
        s.subagent_drawer.deinit(s.allocator);
        s.chrome.deinit();
        s.side.deinit(s.allocator);
        s.timeline.deinit(s.allocator);
        s.compose.deinit(s.allocator);
        s.* = undefined;
    }
    /// Call when removing the entire view from the window's paint tree.
    pub fn detach(s: *WorkbenchState) void {
        if (s.scheduler) |sched| sched.unregister(s.motionId());
        s.scheduler = null;
    }
    pub fn motionId(s: *WorkbenchState) u64 {
        return w.childId(id("orbit"), @intFromPtr(s));
    }
    pub fn tr(s: *const WorkbenchState, en: []const u8, zh: []const u8) []const u8 {
        return if (s.language == .en) en else zh;
    }
};

pub const Frame = struct {
    c: *C,
    s: *WorkbenchState,
    store: *const Store,
    actions: std.ArrayList(WorkbenchAction) = .empty,
    snap: p.Snapshot,
    thread: p.Thread = .{},
    quota_providers: []const p.ProviderQuotaInfo = &.{},
    thread_model: Model = .{ .runtime = "", .model = "" },
    project: p.Project = .{},
    run: ?p.Run = null,
    pub fn get(c: *C) *Frame {
        return @ptrCast(@alignCast(c.user_data.?));
    }
    pub fn emit(f: *Frame, action: WorkbenchAction) !void {
        try f.actions.append(f.c.temp(), action);
    }
};

pub fn stageColor(pal: ui.theme.Palette) ui.theme.Color {
    return switch (pal.preset) {
        .spring_missive => ui.theme.hex(if (pal.dark) 0x171E32 else 0xFCFBF8),
        .nebula => ui.theme.hex(if (pal.dark) 0x120F28 else 0xFFFFFF),
        .graphite => pal.surface,
    };
}

pub fn columnWidth(pane: R) f32 {
    return @min(780, @max(1, pane.w - 56));
}

pub fn computeSessionTelemetry(f: *Frame) !SessionTelemetry {
    var tel = f.s.session_telemetry;
    var window_max = tel.context_window;
    if (window_max <= 0) window_max = f.thread.ContextWindow;
    if (window_max <= 0) {
        const sel = composer.selection(f);
        for (f.s.runtimes) |rt| {
            if (!same(@import("model_catalog.zig").runtimeID(rt), sel.runtime)) continue;
            for (rt.Models orelse &.{}) |m| {
                if (same(m.id, sel.model) or same(m.resolved_id, sel.model)) {
                    if (m.context_window) |cw| window_max = if (cw.max > 0) cw.max else cw.default;
                    break;
                }
            }
            break;
        }
    }
    if (window_max <= 0 and (tel.total_tokens > 0 or f.store.timeline.len > 0)) {
        const rt = f.thread_model.runtime;
        window_max = if (same(rt, "claude") or same(rt, "agy")) 200_000 else if (same(rt, "codex") or same(rt, "pi") or same(rt, "dim")) 128_000 else 0;
    }

    if (tel.total_tokens == 0 and tel.context_tokens == 0) {
        var total_in: i64 = 0;
        var total_out: i64 = 0;
        var last_ctx: i64 = 0;
        var total_ms: i64 = 0;
        for (f.store.timeline) |e| {
            if (!same(e.Kind, "usage")) continue;
            const doc = try tool_classify.payload(f.c.temp(), e.Text);
            const nested = tool_classify.field(doc.args, &.{"usage"});
            const usage = if (nested == .object) nested else doc.args;
            const inp: i64 = @intCast(tool_classify.number(usage, &.{ "input_tokens", "prompt_tokens" }));
            const out: i64 = @intCast(tool_classify.number(usage, &.{ "output_tokens", "completion_tokens" }));
            const cache_r: i64 = @intCast(tool_classify.number(usage, &.{ "cache_read_input_tokens", "cache_read_tokens" }));
            const ms: i64 = @intCast(tool_classify.number(doc.args, &.{ "duration_ms", "durationMs" }));
            total_in += inp;
            total_out += out;
            if (inp + cache_r + out > 0) last_ctx = inp + cache_r + out;
            total_ms += ms;
        }
        tel.input_tokens = total_in;
        tel.output_tokens = total_out;
        tel.total_tokens = total_in + total_out;
        tel.context_tokens = last_ctx;
        if (total_ms > 0 and total_out > 0) {
            tel.tok_per_sec = @as(f32, @floatFromInt(total_out)) / (@as(f32, @floatFromInt(total_ms)) / 1000.0);
        }
    }
    if (tel.tok_per_sec <= 0 and f.run != null) {
        // Estimate live output rate on active turn from streamed assistant bytes.
        var live_bytes: usize = 0;
        for (f.store.timeline) |e| {
            if (same(e.Kind, "assistant") and (e.RunID.len == 0 or same(e.RunID, f.run.?.ID))) live_bytes += e.Text.len;
        }
        const elapsed_s: f64 = @max(1.0, @as(f64, @floatFromInt(f.s.timeline.displayed_seconds)));
        if (live_bytes >= 16) tel.tok_per_sec = @as(f32, @floatFromInt(live_bytes)) / 4.0 / @as(f32, @floatCast(elapsed_s));
    }
    tel.context_window = window_max;
    if (tel.context_window > 0 and tel.context_tokens > 0) {
        tel.context_percent = std.math.clamp(@as(f32, @floatFromInt(tel.context_tokens)) * 100.0 / @as(f32, @floatFromInt(tel.context_window)), 0, 100);
    }
    return tel;
}

pub fn formatCompactTokens(a: std.mem.Allocator, n: i64) ![]const u8 {
    if (n >= 1_000_000) return std.fmt.allocPrint(a, "{d:.1}M", .{@as(f64, @floatFromInt(n)) / 1_000_000.0});
    if (n >= 1_000) return std.fmt.allocPrint(a, "{d:.1}k", .{@as(f64, @floatFromInt(n)) / 1_000.0});
    return std.fmt.allocPrint(a, "{d}", .{n});
}

fn isWorkerRole(role: []const u8) bool {
    const r = std.mem.trim(u8, role, " \t\r\n");
    if (r.len == 0) return false;
    return !std.ascii.eqlIgnoreCase(r, "main") and !std.ascii.eqlIgnoreCase(r, "primary") and !std.ascii.eqlIgnoreCase(r, "user");
}

fn stageOrder(mode: StudioMode, cli: bool) i32 {
    return switch (mode) {
        .chat => if (cli) 1 else 0,
        .board => 2,
        .dag => 3,
        .hud => 4,
        .models => 5,
        .tern => 6,
    };
}

fn header(f: *Frame, r: R) !void {
    const c = f.c;
    const s = f.s;
    const p_pal = c.palette;
    // Translucent stage-tinted header bg matching MyGo `atelier-island-hdr` (0.30 glass tint + 1px bottom hairline).
    try c.box(r, 0, ui.theme.withAlpha(stageColor(p_pal), ui.theme.glassTint(0.30, p_pal.glass_level)));
    try c.box(rect(r.x, r.bottom() - 1, r.w, 1), 0, p_pal.border_subtle);
    if (s.mode != .chat) {
        if ((try w.button(c, id("studio.back"), rect(r.x + 6, r.y + 5, 84, 30), .{ .label = s.tr("Chat", "对话"), .leading = .arrow_left, .variant = .ghost })).clicked) try f.emit(.{ .switch_studio_mode = .chat });
        const label = switch (s.mode) {
            .board => s.tr("Task Board", "任务看板"),
            .dag => s.tr("DAG Studio", "DAG 编排"),
            .hud => "HUD",
            .tern => "Tern",
            .models => s.tr("Models", "模型"),
            .chat => unreachable,
        };
        try c.labelWeight(rect(r.x + 98, r.y, r.w - 114, r.h), label, 13, .semibold, p_pal.text, false);
        return;
    }
    var failed = false;
    var needs_reconcile = s.needs_reconcile;
    for (f.snap.Runs orelse &.{}) |run| {
        if (!same(run.ThreadID, f.thread.ID)) continue;
        if (same(run.State, "failed")) failed = true;
        if (same(run.State, "needs_reconcile")) needs_reconcile = true;
    }
    const ink = if (f.run != null) p_pal.run_accent else if (needs_reconcile) p_pal.wait_accent else if (failed) p_pal.danger else p_pal.accent_fill;
    const dot = rect(r.x + 16, r.y + (r.h - 7) / 2, 7, 7);
    // Static 7x7 status dot with crisp 2px spread c@0.18 halo (MyGo `atelier-island-hdr`).
    try c.box(rect(dot.x - 2, dot.y - 2, 11, 11), 5.5, ui.theme.withAlpha(ink, 0.18));
    try c.box(dot, 3.5, ink);
    var edge = r.right() - 14;
    if (s.changes.files > 0 and r.w > 230) {
        const labels = [_][]const u8{
            try std.fmt.allocPrint(c.temp(), "{d} {s}", .{ s.changes.files, s.tr(if (s.changes.files == 1) "file" else "files", "个文件") }),
            try std.fmt.allocPrint(c.temp(), "+{d}", .{s.changes.added}),
            try std.fmt.allocPrint(c.temp(), "-{d}", .{s.changes.removed}),
        };
        const weights = [_]w.FontWeight{ .medium, .semibold, .semibold };
        var widths: [3]f32 = undefined;
        var width: f32 = 30;
        for (labels, weights, &widths) |label, weight, *tw| {
            tw.* = try textWidth(c, label, 11, weight);
            width += tw.*;
        }
        const pill = rect(edge - width, r.y + (r.h - 24) / 2, width, 24);
        const v = try c.control(id("header.changes"), pill, true);
        const white = ui.theme.hex(0xffffff);
        const bg = if (p_pal.dark)
            ui.theme.withAlpha(white, if (v.hovered) 0.12 else 0.07)
        else
            ui.theme.withAlpha(white, if (v.hovered) 0.72 else 0.48);
        const bd = if (c.focus_visible and v.focused)
            p_pal.focus
        else if (p_pal.dark)
            ui.theme.withAlpha(white, if (v.hovered) 0.24 else 0.14)
        else
            ui.theme.withAlpha(white, if (v.hovered) 0.92 else 0.78);
        try c.border(pill, 8, bg, bd, 1);
        const inks = [_]ui.theme.Color{ p_pal.text_muted, p_pal.ok_text, p_pal.fail_accent };
        var x = pill.x + 9;
        for (labels, weights, widths, inks) |label, weight, tw, text_ink| {
            try c.labelWeight(rect(x, pill.y, tw + 1, pill.h), label, 11, weight, text_ink, false);
            x += tw + 6;
        }
        if (v.clicked) try f.emit(.open_changes);
        edge = pill.x - 7;
    }
    const subagent_count = subagent_card.countForThread(f);
    if (subagent_count > 0 and edge - r.x > 260) {
        const slbl = try std.fmt.allocPrint(c.temp(), "{s} · {d}", .{ s.tr("Agents", "子智能体"), subagent_count });
        const sw = 28 + try textWidth(c, slbl, 11.5, .medium);
        const sr = rect(edge - sw, r.y + 9, sw, 22);
        const hit = try c.control(id("header.subagents"), sr, true);
        const active = s.subagent_drawer.open;
        try c.border(sr, 11, if (active) c.palette.accent_surface else if (hit.hovered) c.palette.surface_hover else c.palette.surface, if (active) c.palette.accent else c.palette.border_subtle, 1);
        try c.icon(.users, rect(sr.x + 7, sr.y + 4.5, 13, 13), if (active) c.palette.accent else c.palette.icon_muted);
        try c.labelWeight(rect(sr.x + 23, sr.y, sw - 28, sr.h), slbl, 11.5, .medium, if (active) c.palette.accent else c.palette.text_muted, false);
        if (hit.clicked) {
            s.subagent_drawer.open = !s.subagent_drawer.open;
            c.requestFrame();
        }
        edge = sr.x - 6;
    }
    const tel = try computeSessionTelemetry(f);
    if ((tel.total_tokens > 0 or tel.tok_per_sec >= 1) and edge - r.x > 260) {
        const tok_str = if (tel.total_tokens > 0) try formatCompactTokens(c.temp(), tel.total_tokens) else "";
        const speed_str = if (tel.tok_per_sec >= 1) try std.fmt.allocPrint(c.temp(), "{d:.0} tok/s", .{tel.tok_per_sec}) else "";
        const ctx_str = if (tel.context_window > 0 and tel.context_tokens > 0) try std.fmt.allocPrint(c.temp(), "{d:.0}%", .{tel.context_percent}) else "";
        var parts: [3][]const u8 = undefined;
        var pn: usize = 0;
        if (tok_str.len > 0) {
            parts[pn] = tok_str;
            pn += 1;
        }
        if (speed_str.len > 0) {
            parts[pn] = speed_str;
            pn += 1;
        }
        if (ctx_str.len > 0) {
            parts[pn] = ctx_str;
            pn += 1;
        }
        if (pn > 0) {
            const label = try std.mem.join(c.temp(), " · ", parts[0..pn]);
            const tw = 16 + try textWidth(c, label, 11, .medium);
            if (edge - tw - r.x > 160) {
                const pill = rect(edge - tw, r.y + 10, tw, 20);
                const ctx_tone: ui.theme.Color = if (tel.context_percent >= 90) c.palette.danger else if (tel.context_percent >= 75) c.palette.warning else c.palette.text_muted;
                try c.border(pill, 10, if (tel.context_percent >= 75) ui.theme.withAlpha(ctx_tone, 0.12) else c.palette.surface, if (tel.context_percent >= 75) ui.theme.withAlpha(ctx_tone, 0.35) else c.palette.border_subtle, 1);
                try c.labelStyled(pill.inset(.symmetric(6, 0)), label, .{ .px = 11, .weight = .medium, .align_x = .center, .color = ctx_tone });
                edge = pill.x - 6;
            }
        }
    }
    if (needs_reconcile and edge - r.x > 190) {
        const lbl = s.tr("Needs reconcile", "待对账");
        const bw = 18 + try textWidth(c, lbl, 11, .medium);
        edge -= bw;
        try w.badge(c, rect(edge, r.y + 10, bw, 20), lbl, .warning);
        edge -= 6;
    }
    if (isWorkerRole(f.thread.Role) and edge - r.x > 170) {
        const lbl = if (std.ascii.eqlIgnoreCase(f.thread.Role, "worker")) s.tr("Worker", "工作线程") else f.thread.Role;
        const bw = 18 + try textWidth(c, lbl, 11, .medium);
        edge -= bw;
        try w.badge(c, rect(edge, r.y + 10, bw, 20), lbl, .info);
        edge -= 6;
    }
    if (edge - r.x > 135) {
        const label = if (f.run != null) s.tr("Running", "运行中") else if (failed) s.tr("Failed", "失败") else s.tr("Ready", "就绪");
        const width = 20 + try textWidth(c, label, 12, .medium);
        edge -= width;
        try w.badge(c, rect(edge, r.y + 10, width, 20), label, if (f.run != null) .run else if (failed) .danger else .neutral);
    }
    try c.labelWeight(rect(dot.right() + 8, r.y, @max(0, edge - dot.right() - 18), r.h), fallback(f.thread.Title, s.tr("New thread", "新会话")), 13, .semibold, c.palette.text, false);
}

/// Rectangles are in client DIPs. Apply them to caption candidates after
/// platform resize-border hit testing, using the same DPI scale as paint.
pub fn titlebarExclusions(s: *const WorkbenchState) []const R {
    return s.chrome.buttons[0..s.chrome.count];
}

pub fn paint(c: *C, s: *WorkbenchState, store: *const Store, viewport: R) []const WorkbenchAction {
    return paintChecked(c, s, store, viewport) catch |err| {
        s.last_error = err;
        return &.{};
    };
}
pub fn paintChecked(c: *C, s: *WorkbenchState, store: *const Store, viewport: R) ![]const WorkbenchAction {
    c.wallpaper_visible = s.wallpaper_visible;
    try ui.glass.paintThemeBackdrop(c, c.viewport, 0);
    return paintOnBackdrop(c, s, store, viewport);
}

/// Desktop has already composed the window backdrop and optional wallpaper.
pub fn paintOnBackdrop(c: *C, s: *WorkbenchState, store: *const Store, viewport: R) ![]const WorkbenchAction {
    s.cli_terminal_rect = .{};
    s.last_error = null;
    if (s.scheduler != &c.scheduler) s.detach();
    s.scheduler = &c.scheduler;
    c.scheduler.setActive(s.motionId(), false);
    var f = Frame{ .c = c, .s = s, .store = store, .snap = if (store.snapshot) |snap| snap.value else .{} };
    const caller = c.user_data;
    c.user_data = &f;
    defer c.user_data = caller;
    try sidebar.prepare(&f);
    try s.compose.bind(&f);
    if (c.layout.focus_trap == null) for (c.events.items) |event| {
        if (event.input == .key and event.input.key.mods.primary() and @backingInt(event.input.key.code) == 'K') try f.emit(.open_command_palette);
    };
    f.quota_providers = try quota_popover.providers(&f);
    const y = try titlebar.paint(&f, viewport);
    const body = rect(viewport.x + 10, y + 10, @max(0, viewport.w - 20), @max(0, viewport.bottom() - y - 20));
    const width = try sidebar.paint(&f, body);
    const side_space = if (width > 0) width + 10 else 0;
    var stage = rect(body.x + side_space, body.y, @max(0, body.w - side_space), body.h);

    // Coordinate Expand / Close chrome actions emitted by the Right Workspace Island header.
    const ws_chrome = try c.memory(id("ws.chrome"));
    if (ws_chrome.index == 1) {
        ws_chrome.index = 0;
        ws_chrome.flag = false;
        if (s.workspace_open) try f.emit(.toggle_workspace_pane);
    }
    if (!s.workspace_open) ws_chrome.flag = false;

    // Right Workspace Island Reveal: 280ms .workspaceOpen open / 175ms .softEase close.
    const ws_p = try c.tween(
        id("ws.reveal"),
        if (s.workspace_open) 1.0 else 0.0,
        if (s.workspace_open) 0.280 else 0.175,
        if (s.workspace_open) .workspaceOpen else .softEase,
    );
    const ws_exp = try c.tween(
        id("ws.expand"),
        if (s.workspace_open and ws_chrome.flag) 1.0 else 0.0,
        0.220,
        .softEase,
    );
    const ws_reveal_mem = try c.memory(id("ws.reveal"));
    ws_reveal_mem.scalar = 0;
    s.workspace_rect = .{};
    if (ws_p > 0.005) {
        const fraction = std.math.clamp(s.workspace_fraction, 0.18, 0.8);
        if (s.workspace_bottom and stage.h > 160) {
            const base_h = (stage.h - 10) * fraction;
            const full_h = base_h + (stage.h - base_h) * ws_exp;
            const cur_h = full_h * ws_p;
            const cur_gap = 10 * ws_p * (1 - ws_exp);
            s.workspace_rect = rect(stage.x, stage.bottom() - cur_h, stage.w, cur_h);
            stage.h = @max(0, stage.h - cur_h - cur_gap);
        } else if (stage.w > 10) {
            const available = stage.w - 10;
            const main_min = @min(280, available * 0.58);
            const base_w = @min(available - main_min, available * fraction);
            const full_w = base_w + (stage.w - base_w) * ws_exp;
            const cur_w = full_w * ws_p;
            const cur_gap = 10 * ws_p * (1 - ws_exp);
            s.workspace_rect = rect(stage.right() - cur_w, stage.y, cur_w, stage.h);
            stage.w = @max(0, stage.w - cur_w - cur_gap);
            ws_reveal_mem.scalar = full_w;
        }
    }
    if (!s.workspace_rect.isEmpty()) {
        const ws_first_item = c.scene.items.items.len;
        const ws_first_clip = c.scene.clips.items.len;
        try ui.glass.paintIslandGlass(c, s.workspace_rect, 14, .right_island);
        if (ws_p < 0.999) {
            c.scene.applyPoseAndOpacity(ws_first_item, ws_first_clip, 0, 0, 1, 1, 0, 0, std.math.clamp(ws_p, 0, 1));
        }
    }

    // Track (mode, cli_mode) transitions for 200ms .softEase directional 14px slide.
    const stage_tid = id("stage.trans");
    if (!s.stage_inited) {
        s.stage_inited = true;
        s.prev_stage_mode = s.mode;
        s.prev_stage_cli = s.cli_mode;
        (try c.memory(stage_tid)).tween = core.motion.Tween.init(1, 1, 0, .softEase);
    } else if (s.prev_stage_mode != s.mode or s.prev_stage_cli != s.cli_mode) {
        const prev_o = stageOrder(s.prev_stage_mode, s.prev_stage_cli);
        const cur_o = stageOrder(s.mode, s.cli_mode);
        s.stage_trans_horiz = (s.prev_stage_mode == .chat and s.mode == .chat);
        s.stage_trans_dir = if (cur_o >= prev_o) 1 else -1;
        s.prev_stage_mode = s.mode;
        s.prev_stage_cli = s.cli_mode;
        const tm = try c.memory(stage_tid);
        if (c.scheduler.reduce_motion or c.instant_transition) {
            tm.tween = core.motion.Tween.init(1, 1, 0, .softEase);
        } else {
            tm.tween = core.motion.Tween.init(0, 1, 0.200, .softEase);
            c.animate();
        }
    }
    const stage_p = try c.tween(stage_tid, 1.0, 0.200, .softEase);

    const stage_visible = stage.w >= 4 and stage.h >= 4;
    if (stage_visible) try ui.glass.paintIslandGlass(c, stage, 14, .stage);
    s.stage_rect = stage;
    s.content_rect = if (stage_visible) stage else .{};
    s.drawer_rect = .{};
    if (stage_visible) {
        try c.scene.pushClip(c.pixels(stage.inset(.all(1))), 13 * c.scale);
        defer c.scene.popClip() catch unreachable;
        const stage_first_item = c.scene.items.items.len;
        const stage_first_clip = c.scene.clips.items.len;
        var pane = stage;
        if (s.mode != .chat or (!s.cli_mode and f.thread.ID.len > 0)) {
            const h = @min(pane.h, 40);
            try header(&f, rect(pane.x, pane.y, pane.w, h));
            pane.y += h;
            pane.h -= h;
        }
        // Bottom Terminal Drawer Reveal: 220ms open / 175ms close .softEase; snap closed in CLI stage to avoid VT conflict.
        if (s.cli_mode and s.mode == .chat) {
            (try c.memory(id("drawer.reveal"))).tween = core.motion.Tween.init(0, 0, 0, .softEase);
        } else {
            const want_drawer = s.drawer_open and pane.h > 130;
            const drawer_p = try c.tween(
                id("drawer.reveal"),
                if (want_drawer) 1.0 else 0.0,
                if (want_drawer) 0.220 else 0.175,
                .softEase,
            );
            if (drawer_p > 0.005 and pane.h > 130) {
                const target_h = @min(260, pane.h * 0.38);
                const h = target_h * drawer_p;
                if (h > 2) {
                    s.drawer_rect = rect(pane.x + 1, pane.bottom() - h, @max(0, pane.w - 2), h - 1);
                    pane.h = @max(0, pane.h - h);
                    try c.box(rect(pane.x, pane.bottom(), pane.w, 1), 0, ui.theme.withAlpha(c.palette.border_subtle, drawer_p));
                }
            }
        }
        s.content_rect = pane;
        if (s.mode == .chat and s.cli_mode and !pane.isEmpty()) {
            try cli_stage.paint(&f, pane);
        } else if (s.mode == .chat and !pane.isEmpty()) {
            const dock = composer.bounds(&f, pane);
            const queued_h = chat.queuedStackHeight(&f);
            const anchor = try chat.prepare(&f);
            const plan = try chat.activePlan(&f);
            try chat.paint(&f, pane, pane.bottom() - dock.y + queued_h + 10, plan != null, anchor);
            if (queued_h > 0) try chat.paintQueuedStack(&f, rect(dock.x, dock.y - queued_h - 6, dock.w, queued_h));
            try composer.paint(&f, dock);
            if (plan) |data| _ = try plan_card.paintTopPulldown(&f, pane, data, &s.timeline.dock_expanded);
            try subagent_card.paintDrawer(&f, pane);
            try chat_annotations.paintContextMenu(&f);
        }
        if (stage_p < 0.999) {
            const offset = (1.0 - stage_p) * 14.0 * s.stage_trans_dir * c.scale;
            const tx: f32 = if (s.stage_trans_horiz) offset else 0;
            const ty: f32 = if (s.stage_trans_horiz) 0 else offset;
            const op = std.math.clamp(0.35 + 0.65 * stage_p, 0.35, 1.0);
            c.scene.applyPoseAndOpacity(stage_first_item, stage_first_clip, tx, ty, 1, 1, 0, 0, op);
        }
    }
    if (s.quota_open) try quota_popover.paint(&f);
    try titlebar.paintOverlays(&f);
    if (s.images) |*cache| try image_lightbox.paintLightbox(c, cache, &s.lightbox, viewport);
    return f.actions.items;
}
test {
    _ = @import("workbench_tests.zig");
    _ = @import("motion_effects_tests.zig");
    _ = @import("cards_tests.zig");
    _ = @import("markdown_media_tests.zig");
    _ = @import("parity_tests.zig");
}
