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
pub const min_conversation_width: f32 = 652;
const min_workspace_width: f32 = 252;
pub const min_split_width = min_conversation_width + 10 + min_workspace_width;
pub const Point = core.geometry.Vec2;
pub const quota_popover = @import("quota_popover.zig");
pub const titlebar = @import("titlebar.zig");
pub const remote = @import("remote.zig");
pub const machines = @import("machines.zig");
pub const sidebar = @import("sidebar.zig");
pub const sidebar_dag_tree = @import("sidebar_dag_tree.zig");
pub const sidebar_subagent_tree = @import("sidebar_subagent_tree.zig");
pub const cli_stage = @import("cli_stage.zig");
pub const chat = @import("chat.zig");
pub const chat_navigator = @import("chat_navigator.zig");
pub const chat_annotations = @import("chat_annotations.zig");
pub const composer = @import("composer.zig");
pub const thinking_orb = @import("thinking_orb.zig");
pub const markdown_view = @import("markdown_view.zig");
pub const mermaid_view = ui.mermaid;
pub const image_lightbox = @import("image_lightbox.zig");
pub const live_shimmer = @import("live_shimmer.zig");
pub const subagent_card = @import("subagent_card.zig");
pub const read_card = @import("read_card.zig");
pub const cua_card = @import("cua_card.zig");
pub const tool_classify = @import("tool_classify.zig");
pub const ask_card = @import("ask_card.zig");
const plan_card = @import("plan_card.zig");
pub const telemetry = @import("telemetry.zig");
pub const runtime_monitor = @import("runtime_monitor.zig");
pub const attachment_names = @import("attachment_names.zig");
pub const StudioMode = enum { chat, board, dag, hud, models };
pub const bot = @import("bot.zig");
pub const Model = struct { runtime: []const u8, model: []const u8, provider: []const u8 = "" };
pub const SessionTelemetry = telemetry.SessionTelemetry;
pub const MermaidBitmapLookup = *const fn (?*anyopaque, u64, bool) ?[]const u8;
pub const CliTab = struct {
    block_id: []const u8 = "",
    title: []const u8 = "",
    agent_kind: []const u8 = "shell",
    live_agent: []const u8 = "",
    host_kind: []const u8 = "builtin",
    host_label: []const u8 = "",
    shell_label: []const u8 = "",
    cwd: []const u8 = "",
    live: bool = false,
    exited: bool = false,
    program_status_color: ?w.Color = null,
    project_id: []const u8 = "",
};
/// Which workbench the window shows. One value, never a second boolean.
pub const Surface = enum(u8) {
    /// Harness GUI: project and thread.
    desktop,
    /// TUI: sessions and launchpad. A project is optional.
    cli,
    /// Sessions only. Never a project.
    terminal,

    /// Reads the prefs and launch text: "desktop", "tui" or "terminal".
    pub fn parse(text: []const u8) ?Surface {
        for (std.enums.values(Surface)) |s| if (std.mem.eql(u8, text, s.name())) return s;
        return null;
    }
    pub fn name(self: Surface) []const u8 {
        return switch (self) {
            .desktop => "desktop",
            .cli => "tui",
            .terminal => "terminal",
        };
    }
    pub fn usesSessions(self: Surface) bool {
        return self != .desktop;
    }
    pub fn chrome(self: Surface) Chrome {
        return chrome_table[@backingInt(self)];
    }
    /// The only source of `project_id` for `cli.spawn`. A terminal session never has a project.
    pub fn spawnProject(self: Surface, active_project: []const u8) []const u8 {
        return if (self == .terminal) "" else active_project;
    }
};
/// Which pref holds the sidebar state.
pub const SidebarSlot = enum { shared, terminal };
/// The window parts that each surface shows.
pub const Chrome = struct {
    project_chip: bool,
    branch_chip: bool,
    drawer: bool,
    workspace_pane: bool,
    quota_pill: bool,
    studio_nav: bool,
    thread_list: bool,
    launchpad: bool,
    sidebar_slot: SidebarSlot,
    /// A plain Ctrl chord goes to the shell; app chords need Shift (Cmd on macOS).
    plain_ctrl_to_pty: bool,
};
const chrome_table = std.enums.directEnumArray(Surface, Chrome, 0, .{
    .desktop = .{ .project_chip = true, .branch_chip = true, .drawer = true, .workspace_pane = true, .quota_pill = true, .studio_nav = true, .thread_list = true, .launchpad = false, .sidebar_slot = .shared, .plain_ctrl_to_pty = false },
    .cli = .{ .project_chip = true, .branch_chip = true, .drawer = false, .workspace_pane = true, .quota_pill = true, .studio_nav = true, .thread_list = false, .launchpad = true, .sidebar_slot = .shared, .plain_ctrl_to_pty = false },
    .terminal = .{ .project_chip = false, .branch_chip = false, .drawer = false, .workspace_pane = false, .quota_pill = false, .studio_nav = false, .thread_list = false, .launchpad = false, .sidebar_slot = .terminal, .plain_ctrl_to_pty = true },
});
pub const PasteTarget = enum { composer, queue_edit };
pub const WorkbenchAction = union(enum) {
    machine: machines.Action,
    select_bot: []const u8,
    bot_panel: bot.Panel,
    bot_send: struct { id: []const u8, conversation: []const u8, text: []const u8 },
    select_project: []const u8,
    toggle_project_collapsed: struct { project_id: []const u8, collapsed: bool },
    select_thread: struct { project: []const u8, thread: []const u8 },
    new_thread: []const u8,
    rename_thread: p.RenameThreadParams,
    archive_thread: p.ArchiveThreadParams,
    delete_thread: p.DeleteThreadParams,
    send_message: p.TextParams,
    send_subagent_followup: struct { thread_id: []const u8, text: []const u8 },
    steer_run: p.TextParams,
    cancel_run: p.RunParams,
    select_model: Model,
    set_favorite_model: struct { model: Model, favorite: bool },
    select_effort: []const u8,
    decide_approval: p.ApprovalParams,
    answer_ask_user: p.ApprovalParams,
    answer_async_ask: p.TextParams,
    open_settings,
    open_command_palette,
    open_project_picker,
    open_workspace_modal: ?[]const u8,
    toggle_theme_dark: Point,
    switch_theme_preset: ui.theme.Preset,
    toggle_workspace_pane,
    toggle_file_explorer,
    set_subagents_pane: bool,
    toggle_drawer,
    set_surface: Surface,
    cli_spawn: struct { agent: []const u8, prompt: []const u8, project_id: []const u8 },
    cli_select_tab: []const u8,
    cli_close_tab: []const u8,
    cli_reopen_tab: []const u8,
    open_terminal_settings,
    open_changes: []const u8,
    switch_studio_mode: StudioMode,
    refresh_quotas: bool,
    set_context_window: struct { thread_id: []const u8 = "", tokens: i64 },
    restart_daemon,
    minimize,
    maximize,
    close,
    copy_text: []const u8,
    open_link: []const u8,
    play_video: struct { file: markdown_view.ExternalFile, title: []const u8 },
    open_external_link: []const u8,
    reveal_link: []const u8,
    pick_attachments,
    pick_queue_edit_attachments,
    unarchive_thread: p.ArchiveThreadParams,
    generate_thread_title: []const u8,
    open_project_settings: []const u8,
    filter_by_project: []const u8,
    checkout_branch: struct { thread_id: []const u8 = "", project_id: []const u8 = "", branch: []const u8, remote: bool = false },
    create_branch: struct { thread_id: []const u8 = "", project_id: []const u8 = "", branch: []const u8 },
    refresh_branches: struct { thread_id: []const u8 = "", project_id: []const u8 = "" },
    open_updater,
    open_usage_settings,
    open_provider_usage: u64,
    open_dag_run: struct { run_id: []const u8 },
    cancel_dag_run: []const u8,
    close_dag_run: []const u8,
    clear_dag_history,
    set_permission_mode: struct { thread_id: []const u8 = "", mode: []const u8 },
    set_service_tier: struct { thread_id: []const u8 = "", tier: []const u8 },
    set_orchestrator: struct { thread_id: []const u8 = "", config: p.OrchestratorConfig },
    set_workspace_mode: []const u8,
    workspace_action: struct { kind: enum { status, create, worktree, select, preview, preview_main, retain, activate }, id: []const u8 = "" },
    save_draft: struct { thread_id: []const u8 = "", text: []const u8 },
    edit_queued_run: struct { run_id: []const u8, thread_id: []const u8 = "", text: []const u8 = "", attachments: ?[]const p.Attachment = null },
    /// An empty entry selects the full session. With text, fork before the
    /// selected message and send the replacement on the new branch.
    branch_thread: struct { thread_id: []const u8 = "", entry_id: []const u8 = "", title: []const u8 = "", text: ?[]const u8 = null, attachments: ?[]const p.Attachment = null },
    promote_queued_run: p.PromoteRunParams,
    reorder_queued_runs: p.ReorderQueuedRunsParams,
    retry_turn: struct { thread_id: []const u8 = "", run_id: []const u8 = "" },
    continue_turn: struct { thread_id: []const u8 = "", run_id: []const u8 = "" },
    install_runtime: []const u8,
    paste_clipboard_files: PasteTarget,
    paste_clipboard_image,
    preview_local_web: []const u8,
    invoke_host_command: struct { action: []const u8, args: []const u8 = "" },
    /// The slash menu needs the command catalog of this runtime (Go commandsFor
    /// calls "runtime.commands"). The host answers through runtime_commands.
    load_runtime_commands: []const u8,
    request_mermaid_bitmap: struct { hash: u64, source: []const u8, dark: bool },
    load_history_to_seq: i64,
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

/// Resolve the design weight to a face supported by the active text engine.
pub fn weight(comptime n: u16) w.FontWeight {
    return w.numericWeight(n);
}

pub const RunMotion = enum { activity, stream };

pub fn isAnimatingRun(f: *const Frame, maybe_run: ?p.Run) bool {
    return runAllowsMotion(f, maybe_run, .activity);
}

pub fn runAllowsMotion(f: *const Frame, maybe_run: ?p.Run, kind: RunMotion) bool {
    const run = maybe_run orelse return false;
    if (!f.store.connected or !(same(run.State, "dispatching") or same(run.State, "running") or same(run.State, "cancelling"))) return false;
    if (f.s.machines.host == null and f.s.needs_reconcile and same(f.thread.ID, run.ThreadID)) return false;
    // A question parks activity indicators, but received text can still
    // finish revealing. The text pacer alone requests frames until it settles.
    return switch (sidebar.currentWaitPhase(f, run)) {
        .none => true,
        .answer => kind == .stream,
        .approval, .confirmation, .tool => false,
    };
}

pub fn textWidth(c: *C, label: []const u8, px: f32, face_weight: w.FontWeight) !f32 {
    return specWidth(c, label, .{ .px = px, .weight = face_weight });
}

/// Width of a label that is drawn with tabular figures (drawTnumLabel, the
/// live shimmer label, numeric quota labels). Fonts such as Inter and SF use
/// proportional digits by default, so textWidth is too narrow for these labels
/// and the draw call truncates them with an ellipsis.
pub fn tnumWidth(c: *C, label: []const u8, px: f32, face_weight: w.FontWeight) !f32 {
    return specWidth(c, label, .{ .px = px, .weight = face_weight, .tnum = true });
}

fn specWidth(c: *C, label: []const u8, spec: ui.text.FontSpec) !f32 {
    if (label.len == 0) return 0;
    var scaled = spec;
    scaled.px *= c.scale;
    const m = try c.text.measure(label, scaled, 0);
    return @ceil(m.width / c.scale);
}

/// Filter auto-worktree branches (e.g. `kephal/<tid>`, `wt-<tid>`) like Go's `displayThreadBranch`.
pub fn displayThreadBranch(thread_branch: []const u8, thread_id: []const u8, project_branch: []const u8) []const u8 {
    const b = std.mem.trim(u8, thread_branch, " \t\r\n");
    if (b.len == 0) return std.mem.trim(u8, project_branch, " \t\r\n");
    const is_auto = std.mem.startsWith(u8, b, "kephal/") or
        std.mem.startsWith(u8, b, "kephal-") or
        std.mem.startsWith(u8, b, "wt/") or
        (thread_id.len >= 6 and std.mem.indexOf(u8, b, thread_id[0..@min(thread_id.len, 8)]) != null and
            (std.mem.startsWith(u8, b, "wt-") or std.mem.startsWith(u8, b, "worktree/") or std.mem.startsWith(u8, b, "thread/")));
    if (is_auto and project_branch.len > 0) return std.mem.trim(u8, project_branch, " \t\r\n");
    return b;
}

pub fn searchField(c: *C, key: u64, r: R, editor: *core.editor_core.EditorCore, placeholder: []const u8, shortcut: bool) !w.EditorResult {
    const focused = c.layout.focused == key;
    const hovered = c.hovered == key or r.contains(c.pointer);
    const pal = c.palette;
    const has_text = editor.text().len > 0;
    const clear_id = w.childId(key, 0xC1EA);
    const reveal = w.searchClearReveal(c, clear_id, has_text);
    const drop_d = @min(r.h, 30);
    const pull = (drop_d + 6) * reveal;
    const pill_r = rect(r.x, r.y, @max(56, r.w - pull), r.h);
    try ui.glass.paintSearchPill(c, pill_r, hovered, focused);
    try c.icon(.search, rect(pill_r.x + 11, pill_r.y + (pill_r.h - 13) / 2, 13, 13), if (focused) pal.accent else pal.icon_muted);
    const shortcut_w: f32 = if (!has_text and shortcut) 57 else 10;
    const input = rect(pill_r.x + 28, pill_r.y, @max(0, pill_r.w - 28 - shortcut_w), pill_r.h);
    const clear_slot = rect(r.right() - drop_d, r.y + (r.h - drop_d) * 0.5, drop_d, drop_d);
    const cleared = try w.searchClearAt(c, clear_id, pill_r.right(), clear_slot, has_text, if (shortcut) "Ctrl M" else null, true);
    if (cleared) {
        try editor.setText("");
        _ = c.layout.setFocus(key);
        c.requestFrame();
    }
    var res = try w.textInput(c, key, input, editor, .{ .borderless = true, .placeholder = placeholder, .font = .{ .px = 12.5 } });
    res.changed = res.changed or cleared;
    return res;
}

pub const ChangesFx = struct {
    pub const Tone = enum { neutral, added, removed };

    scope_key: u64 = 0,
    seeded: bool = false,
    files: usize = 0,
    added: i64 = 0,
    removed: i64 = 0,
    disp_files: core.motion.Tween = .init(0, 0, 0, .disclosureOpen),
    disp_added: core.motion.Tween = .init(0, 0, 0, .disclosureOpen),
    disp_removed: core.motion.Tween = .init(0, 0, 0, .disclosureOpen),
    vis: core.motion.Tween = .init(0, 0, 0, .disclosureOpen),
    pulse: core.motion.Tween = .init(0, 0, 0, .softEase),
    tone: Tone = .neutral,

    fn snapTo(self: *ChangesFx, scope_key: u64, files: usize, added: i64, removed: i64) void {
        const ff: f64 = @floatFromInt(files);
        const fa: f64 = @floatFromInt(@max(@as(i64, 0), added));
        const fr: f64 = @floatFromInt(@max(@as(i64, 0), removed));
        const vis_v: f64 = if (files > 0) 1 else 0;
        self.* = .{
            .scope_key = scope_key,
            .seeded = true,
            .files = files,
            .added = added,
            .removed = removed,
            .disp_files = .init(ff, ff, 0, .disclosureOpen),
            .disp_added = .init(fa, fa, 0, .disclosureOpen),
            .disp_removed = .init(fr, fr, 0, .disclosureOpen),
            .vis = .init(vis_v, vis_v, 0, .disclosureOpen),
            .pulse = .init(0, 0, 0, .softEase),
            .tone = .neutral,
        };
    }

    pub fn update(self: *ChangesFx, f: *const Frame) void {
        const c = f.c;
        const ch = f.s.changes;
        const scope_key = keyId(keyId(id("header.changes.scope"), f.project.ID), f.thread.ID);
        const snap = c.scheduler.reduce_motion or c.instant_transition or c.paused() or c.serial <= 1 or f.store.timeline_pending;
        if (!self.seeded or self.scope_key != scope_key or snap) {
            self.snapTo(scope_key, ch.files, ch.added, ch.removed);
            return;
        }
        var starting = false;
        const changed = self.files != ch.files or self.added != ch.added or self.removed != ch.removed;
        if (changed) {
            const d_add = ch.added - self.added;
            const d_rem = ch.removed - self.removed;
            const was_hidden = self.files == 0;
            const now_hidden = ch.files == 0;
            if (was_hidden and !now_hidden) {
                const ff: f64 = @floatFromInt(ch.files);
                const fa: f64 = @floatFromInt(@max(@as(i64, 0), ch.added));
                const fr: f64 = @floatFromInt(@max(@as(i64, 0), ch.removed));
                // Seed near the settled value (72%) so large workspaces glide cleanly
                // into focus instead of scrambling through 0->N digit widths on reveal.
                self.disp_files = .init(ff * 0.72, ff, 0.28, .disclosureOpen);
                self.disp_added = .init(fa * 0.72, fa, 0.28, .disclosureOpen);
                self.disp_removed = .init(fr * 0.72, fr, 0.28, .disclosureOpen);
                self.vis.retargetProportional(1, 0.28, 0.06, .disclosureOpen);
                self.tone = if (ch.added >= ch.removed and ch.added > 0) .added else if (ch.removed > 0) .removed else .neutral;
                // Keep initial appearance calm (soft rim breath); reserve full semantic pulse for live edits.
                self.pulse = .init(0.42, 0, 0.46, .softEase);
                starting = true;
            } else if (!was_hidden and now_hidden) {
                self.vis.retargetProportional(0, 0.21, 0.05, .softEase);
                self.pulse = .init(0, 0, 0, .softEase);
                starting = true;
            } else if (!now_hidden) {
                self.disp_files.retargetProportional(@floatFromInt(ch.files), 0.32, 0.08, .disclosureOpen);
                self.disp_added.retargetProportional(@floatFromInt(@max(@as(i64, 0), ch.added)), 0.36, 0.08, .disclosureOpen);
                self.disp_removed.retargetProportional(@floatFromInt(@max(@as(i64, 0), ch.removed)), 0.36, 0.08, .disclosureOpen);
                self.vis.retargetProportional(1, 0.20, 0.05, .disclosureOpen);
                self.tone = if (d_add > 0 and d_add >= d_rem) .added else if (d_rem > 0) .removed else .neutral;
                self.pulse = .init(1, 0, 0.62, .softEase);
                starting = true;
            }
            self.files = ch.files;
            self.added = ch.added;
            self.removed = ch.removed;
        }
        const dt: f64 = if (starting) @min(c.dt, 1.0 / 60.0) else c.dt;
        var active = false;
        if (self.disp_files.step(dt)) active = true;
        if (self.disp_added.step(dt)) active = true;
        if (self.disp_removed.step(dt)) active = true;
        if (self.vis.step(dt)) active = true;
        if (self.pulse.step(dt)) active = true;
        if (active) c.animate();
    }

    pub fn isAnimating(self: *const ChangesFx) bool {
        return self.disp_files.active or self.disp_added.active or self.disp_removed.active or self.vis.active or self.pulse.active;
    }
};

pub const WorkbenchState = struct {
    allocator: std.mem.Allocator,
    chat_font_size: f32 = 15,
    /// Fold finished reasoning and tool steps while a turn runs (prefs AutoFoldSteps).
    auto_fold: bool = true,
    stream_config: ui.stream_text.Config = .{},
    title_jobs: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    new_title: struct { key: u64 = 0, at: f64 = -10 } = .{},
    language: app.i18n.Language = .en,
    mode: StudioMode = .chat,
    bot_active: bool = false,
    bots: bot.View = .{},
    bot_details: ?bool = null,
    bot_details_visible: bool = false,
    bot_library: bool = false,
    bot_list: core.virtual_list.VirtualList,
    last_runtime: []const u8 = "",
    last_model: []const u8 = "",
    last_provider: []const u8 = "",
    last_effort: []const u8 = "",
    wallpaper_visible: bool = false,
    quotas: []const p.ProviderQuotaInfo = &.{},
    quotas_loading: bool = false,
    now_unix: i64 = 0,
    stats_pop_open: bool = false,
    stats_rect: R = .{},
    monitor: runtime_monitor.State = .{},
    quota_open: bool = false,
    session_menu_open: bool = false,
    quota_rect: R = .{},
    quota_list: core.virtual_list.VirtualList,
    surface: Surface = .desktop,
    cli_tabs: []const CliTab = &.{},
    active_cli_block: []const u8 = "",
    cli_composing: bool = false,
    /// A `cli.spawn` is sent and its session is not in `cli_tabs` yet. The terminal empty card waits.
    cli_starting: bool = false,
    cli_agent: []const u8 = "shell",
    cli_host_label: []const u8 = "",
    cli_shell_label: []const u8 = "",
    cli_prompt: core.editor_core.EditorCore,
    cli_terminal_rect: R = .{},
    cli_launch_list: core.virtual_list.VirtualList,
    cli_tab_list: core.virtual_list.VirtualList,
    drawer_open: bool = false,
    drawer_height: f32 = 260,
    drawer_rect: R = .{},
    stage_rect: R = .{},
    changes: struct { files: usize = 0, added: i64 = 0, removed: i64 = 0 } = .{},
    changes_fx: ChangesFx = .{},
    board_count: usize = 0,
    dag_count: usize = 0,
    workspace_open: bool = false,
    file_explorer_open: bool = false,
    /// Share of the area to the right of the sidebar, from the user's split preference.
    workspace_fraction: f32 = 0.38,
    workspace_bottom: bool = false,
    workspace_rect: R = .{},
    workspace_overlay: bool = false,
    /// Runtime catalog supplied by the host's runtime discovery response.
    runtimes: []const p.RuntimeInfo = &.{},
    /// Provider OAuth statuses (e.g. OpenCode Go) for expiry filtering in the picker/composer.
    provider_oauth: []const p.ProviderOAuthStatus = &.{},
    /// runtime.commands catalog (plugins, skills, project commands) for
    /// runtime_commands_runtime in the active session. Empty runtime: none yet.
    runtime_commands: []const p.AgentCommand = &.{},
    runtime_commands_runtime: []const u8 = "",
    dag_runs: []const p.DAGRunRecord = &.{},
    update_state: ?p.AppUpdateState = null,
    restarting: bool = false,
    settings_open: bool = false,
    palette_open: bool = false,
    branches: []const p.GitBranchInfo = &.{},
    branch_head: ?p.GitHead = null,
    branches_loading: bool = false,
    branches_error: []const u8 = "",
    workspace_mode: []const u8 = "local",
    workspace_status: p.AgenticFSStatus = .{},
    dragging_files: bool = false,
    needs_reconcile: bool = false,
    session_telemetry: SessionTelemetry = .{},
    telemetry_cache: telemetry.Cache = .{},
    context_fx: telemetry.ContextFx = .{},
    draft_save_debounce_sec: f64 = 0.6,
    mermaid_bitmaps: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    mermaid_bitmap_lookup: ?MermaidBitmapLookup = null,
    mermaid_bitmap_ctx: ?*anyopaque = null,
    subagent_drawer: subagent_card.DrawerState,
    images: ?image_lightbox.ImageCache = null,
    lightbox: image_lightbox.LightboxState = .{},
    mention_files: []const []const u8 = &.{},
    side: sidebar.State,
    machines: machines.View = .{},
    timeline: chat.State,
    compose: composer.State,
    chrome: titlebar.State,
    content_rect: R = .{},
    prev_stage_mode: StudioMode = .chat,
    prev_stage_cli: bool = false,
    stage_inited: bool = false,
    stage_trans_dir: f32 = 1,
    stage_trans_horiz: bool = true,
    cached_titlebar_y: f32 = 0,
    cached_sidebar_w: f32 = 0,
    last_error: ?anyerror = null,
    scheduler: ?*core.motion.FrameScheduler = null,
    /// Initialize once and deinit before destroying the window's UiContext.
    pub fn init(a: std.mem.Allocator) !WorkbenchState {
        var side = try sidebar.State.init(a);
        errdefer side.deinit(a);
        var prompt = try core.editor_core.EditorCore.init(a, .{ .multiline = false });
        errdefer prompt.deinit();
        var chrome = try titlebar.State.init(a);
        errdefer chrome.deinit();
        var timeline = try chat.State.init(a);
        errdefer timeline.deinit(a);
        var subagent_drawer = try subagent_card.DrawerState.init(a);
        errdefer subagent_drawer.deinit(a);
        var tabs = core.virtual_list.VirtualList.init(a);
        tabs.setEstimatedHeight(46);
        var bot_list = core.virtual_list.VirtualList.init(a);
        bot_list.setEstimatedHeight(54);
        return .{
            .allocator = a,
            .quota_list = .init(a),
            .side = side,
            .timeline = timeline,
            .subagent_drawer = subagent_drawer,
            .compose = try composer.State.init(a),
            .chrome = chrome,
            .cli_tab_list = tabs,
            .bot_list = bot_list,
            .cli_launch_list = .init(a),
            .cli_prompt = prompt,
        };
    }
    pub fn deinitImages(s: *WorkbenchState, renderer: *ui.scene.gpu.Renderer) void {
        if (s.images) |*cache| cache.deinit(renderer) catch |err| std.log.err("Attachment texture cleanup failed: {s}", .{@errorName(err)});
        s.images = null;
    }
    pub fn deinit(s: *WorkbenchState) void {
        s.detach();
        s.monitor.deinit(s.allocator);
        s.title_jobs.deinit(s.allocator);
        s.telemetry_cache.tier.deinit(s.allocator);
        s.cli_prompt.deinit();
        s.bot_list.deinit();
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
    measured_telemetry: ?SessionTelemetry = null,
    remote_chat: bool = false,
    computers: []const machines.Choice = &.{},
    actions: std.ArrayList(WorkbenchAction) = .empty,
    context_link: []const u8 = "",
    bot_activity: []const bot.Activity = &.{},
    snap: p.Snapshot,
    thread: p.Thread = .{},
    quota_providers: []const p.ProviderQuotaInfo = &.{},
    thread_model: Model = .{ .runtime = "", .model = "" },
    project: p.Project = .{},
    /// The project that a new terminal session starts in. On a session surface it is
    /// the one project of the sidebar scope; otherwise it is `project`.
    launch_project: p.Project = .{},
    run: ?p.Run = null,
    pub fn get(c: *C) *Frame {
        return @ptrCast(@alignCast(c.user_data.?));
    }
    pub fn branchHead(f: *const Frame) p.GitHead {
        if (f.s.machines.host != null) return .{ .name = fallback(f.thread.Branch, f.project.Branch) };
        if (f.s.branch_head) |head| return head;
        if (f.s.branches.len > 0) return p.GitHead.resolve("", false, "", f.s.branches);
        if (f.s.branches_loading) return .{};
        return .{ .name = if (f.s.mode == .chat)
            displayThreadBranch(f.thread.Branch, f.thread.ID, f.project.Branch)
        else
            std.mem.trim(u8, f.project.Branch, " \t\r\n") };
    }

    pub fn branchTitle(f: *Frame, t: p.Thread) ![]const u8 {
        const suffix = f.s.tr(" (branch)", "（分支）");
        const base = fallback(t.Title, f.s.tr("New thread", "新会话"));
        var len = @min(base.len, 240 - suffix.len);
        while (len < base.len and len > 0 and (base[len] & 0xc0) == 0x80) len -= 1;
        return std.mem.concat(f.c.temp(), u8, &.{ base[0..len], suffix });
    }

    pub fn sessionActions(f: *Frame) [2][]const u8 {
        return .{ f.s.tr("Branch session", "创建分支会话"), f.s.tr("Copy session ID", "复制会话 ID") };
    }

    pub fn sessionAction(f: *Frame, t: p.Thread, index: usize) !void {
        switch (index) {
            0 => try f.emit(.{ .branch_thread = .{ .thread_id = t.ID, .title = try f.branchTitle(t) } }),
            1 => try f.emit(.{ .copy_text = t.ID }),
            else => unreachable,
        }
    }

    pub fn emit(f: *Frame, input: WorkbenchAction) !void {
        const action = if (f.remote_chat) (try remote.route(f, input)) orelse return else input;
        // Link targets can belong to Markdown caches evicted later in this frame.
        const a = f.c.temp();
        try f.actions.append(a, switch (action) {
            .open_link => |url| .{ .open_link = try a.dupe(u8, url) },
            .play_video => |v| .{ .play_video = .{
                .file = .{ .path = try a.dupe(u8, v.file.path), .project_root_len = v.file.project_root_len },
                .title = try a.dupe(u8, v.title),
            } },
            .preview_local_web => |url| .{ .preview_local_web = try a.dupe(u8, url) },
            else => action,
        });
    }

    pub fn setContextLink(f: *Frame, url: []const u8) !void {
        f.context_link = try f.c.temp().dupe(u8, url);
    }
};

pub fn streamConfigFromPrefs(p_val: app.prefs.Prefs) ui.stream_text.Config {
    const st = p_val.streamText();
    return .{
        .effect = ui.stream_text.Effect.parse(st.effect),
        .unit = ui.stream_text.Unit.parse(st.unit),
        .smart_context = st.smart_context,
        .pace_cps = st.pace_cps,
        .buffer_ms = st.buffer_ms,
        .transition_ms = st.transition_ms,
        .wait_figure = st.wait_figure,
    };
}

pub fn isDefaultThreadTitle(raw: []const u8) bool {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    return t.len == 0 or same(t, "New thread") or same(t, "新会话") or same(t, "New session");
}

/// A new thread can already have a title in the first snapshot. Only a local
/// creation or a change to an existing label should animate, never a cold load.
pub fn applyGeneratedTitleRise(f: *Frame, scope: u64, thread: p.Thread, first_item: usize) !void {
    const c = f.c;
    const items = c.scene.items.items[first_item..];
    if (thread.ID.len == 0 or items.len == 0) return;
    const key = keyId(id("title.job"), thread.ID);
    const mem = try c.memory(keyId(scope, thread.ID));
    const hash: usize = @max(1, @as(usize, @truncate(keyId(scope, thread.Title))));
    const dur = f.s.stream_config.transitionSec() + 0.14;
    if (mem.first != hash) {
        const created = f.s.new_title;
        const fresh = created.key == key and c.now - created.at < dur;
        const changed = mem.first != 0 and (mem.flag or f.store.connected);
        mem.first = hash;
        mem.flag = isDefaultThreadTitle(thread.Title);
        mem.stamp = if (!mem.flag and (changed or fresh)) c.now else -10;
    }
    if (c.paused() or c.instant_transition) {
        mem.stamp = -10;
        return;
    }
    const age = c.now - mem.stamp;
    if (age >= 0 and age < dur) {
        ui.stream_text.applyRiseToRange(c, first_item, @floatCast(age / dur));
        c.requestFrameRate(.init(30, 60, 60));
        return;
    }
    if (!f.store.connected) return;
    var jobs = f.s.title_jobs.valueIterator();
    while (jobs.next()) |job| {
        if (job.* != key) continue;
        const center = live_shimmer.shimmerCenter(live_shimmer.shimmerPhaseAt(c.workbench_time));
        for (items, 0..) |*item, i| {
            item.i.color[3] *= live_shimmer.shimmerAlpha((num(i) + 0.5) / num(items.len), center, 0.8);
        }
        c.animateSubtle();
        break;
    }
}

test "generated titles shimmer only for their request, rise in order and park after settling" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    var state = try WorkbenchState.init(t.allocator);
    defer state.deinit();
    var store = try Store.init(t.allocator, "title-test");
    defer store.deinit();
    store.connected = true;
    var f = Frame{ .c = c, .s = &state, .store = &store, .snap = .{} };
    const view = struct {
        fn paint(frame: *Frame, now: f64, tid: []const u8, title: []const u8) !void {
            const ctx = frame.c;
            try ctx.beginFrame(340, 60, 1, now);
            try ctx.label(rect(4, 0, 320, 40), title, 13, ctx.palette.text, false);
            try applyGeneratedTitleRise(frame, id("header.title.rise"), .{ .ID = tid, .Title = title }, 0);
            _ = try ctx.finishFrame(false);
        }
    };
    try view.paint(&f, 1, "old", "Existing");
    try t.expectEqual(0, c.animationRate());
    const key = keyId(id("title.job"), "new");
    try state.title_jobs.put(t.allocator, 7, key);
    state.new_title = .{ .key = key, .at = 2 };
    try view.paint(&f, 2, "new", "First message");
    try t.expect(c.animationRate() > 0);
    try view.paint(&f, 2.6, "new", "First message");
    try t.expect(c.animationRate() > 0 and c.animationRate() <= 30);
    try view.paint(&f, 2.7, "other", "Other");
    try t.expectEqual(0, c.animationRate());
    try view.paint(&f, 3, "new", "First message");
    try t.expect(state.title_jobs.remove(7));
    try view.paint(&f, 4, "new", "切换主分支");
    try view.paint(&f, 4.18, "new", "切换主分支");
    const glyphs = c.scene.items.items;
    try t.expect(glyphs.len >= 2);
    try t.expect(glyphs[0].i.color[3] > glyphs[glyphs.len - 1].i.color[3]);
    try t.expect(c.animationRate() > 0);
    try view.paint(&f, 4.8, "new", "切换主分支");
    try t.expectEqual(0, c.animationRate());
    c.scheduler.reduce_motion = true;
    try view.paint(&f, 5, "new", "Another title");
    try t.expectEqual(0, c.animationRate());
}

pub const max_column_width: f32 = 780;
pub fn columnWidth(pane: R) f32 {
    return @min(max_column_width, @max(1, pane.w - 56));
}

pub fn computeSessionTelemetry(f: *Frame) !SessionTelemetry {
    if (f.measured_telemetry) |stats| return stats;
    const stats = try telemetry.measure(f);
    f.measured_telemetry = stats;
    return stats;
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
    };
}

/// Return the latest executed run for `thread_id`.
/// Daemon snapshots return `Runs` in `ORDER BY ordinal DESC` (newest first), so earlier
/// entries win when timestamps are absent, while ISO-8601 `FinishedAt`/`StartedAt`/`CreatedAt`
/// resolves actual execution order and skips queued items cancelled before they ever started.
pub fn latestThreadRun(runs: []const p.Run, thread_id: []const u8) ?p.Run {
    if (thread_id.len == 0) return null;
    var best: ?p.Run = null;
    var best_ts: []const u8 = "";
    for (runs) |run| {
        if (!same(run.ThreadID, thread_id)) continue;
        if (same(run.State, "queued")) continue;
        if (same(run.State, "cancelled") and run.StartedAt.len == 0 and run.FinishedAt.len == 0 and run.CreatedAt.len > 0) continue;
        const ts = fallback(run.FinishedAt, fallback(run.StartedAt, run.CreatedAt));
        if (best == null or (ts.len > 0 and best_ts.len > 0 and std.mem.order(u8, ts, best_ts) == .gt)) {
            best = run;
            best_ts = ts;
        }
    }
    return best;
}

fn header(f: *Frame, r: R, live_glass: bool) !void {
    try f.c.region(id("chat.header"), r, false, .default);
    if (f.s.bot_active) return bot.header(f, r, live_glass);
    const c = f.c;
    const s = f.s;
    const p_pal = c.palette;
    try ui.glass.paintIslandHeaderGlass(c, r, live_glass);
    // Align controls to the 42 DIP visible interior (below the 1px stage border and above the 1px divider).
    const bar = rect(r.x, r.y + 1, r.w, @max(@as(f32, 0), r.h - 2));
    if (s.mode != .chat) {
        if ((try w.button(c, id("studio.back"), rect(bar.x + 6, bar.y + (bar.h - 30) / 2, 84, 30), .{ .label = s.tr("Chat", "对话"), .leading = .arrow_left, .variant = .ghost })).clicked) try f.emit(.{ .switch_studio_mode = .chat });
        const label = switch (s.mode) {
            .board => s.tr("Task Board", "任务看板"),
            .dag => s.tr("DAG Studio", "DAG 编排"),
            .hud => "HUD",
            .models => s.tr("Models", "模型"),
            .chat => unreachable,
        };
        try c.labelWeight(rect(bar.x + 98, bar.y, bar.w - 114, bar.h), label, 13, .medium, p_pal.text, false);
        return;
    }
    var needs_reconcile = s.machines.host == null and s.needs_reconcile;
    for (f.snap.Runs orelse &.{}) |run| {
        if (same(run.ThreadID, f.thread.ID) and same(run.State, "needs_reconcile")) {
            needs_reconcile = true;
            break;
        }
    }
    // An active turn takes precedence over older runs in the snapshot.
    const waiting = if (f.run) |run| sidebar.currentWaitPhase(f, run) != .none else needs_reconcile;
    const latest = if (f.run == null) latestThreadRun(f.snap.Runs orelse &.{}, f.thread.ID) else null;
    const failed = latest != null and same(latest.?.State, "failed");
    const ink = if (waiting) p_pal.wait_accent else if (failed) p_pal.danger else p_pal.marker;
    const dot = rect(bar.x + 16, bar.y + (bar.h - 7) / 2, 7, 7);
    // Keep the preset hue stable as a turn starts and ends. A stronger halo signals activity.
    const halo: f32 = if (f.run != null or waiting or failed) 0.18 else 0.08;
    try c.box(rect(dot.x - 2, dot.y - 2, 11, 11), 5.5, ui.theme.withAlpha(ink, halo));
    try c.box(dot, 3.5, ink);
    var edge = bar.right() - 14;
    const stats_first = c.scene.items.items.len;
    edge = try telemetry.paintSessionPill(f, bar, edge);
    if (s.machines.host == null) {
        s.changes_fx.update(f);
        const ch_vis: f32 = @floatCast(std.math.clamp(s.changes_fx.vis.value, 0, 1));
        if ((ch_vis > 0.005 or s.changes.files > 0) and bar.w > 230) {
            const shown_files: usize = @max(@as(usize, 1), @as(usize, @intFromFloat(@round(@max(0, s.changes_fx.disp_files.value)))));
            const shown_added: i64 = @intFromFloat(@round(@max(0, s.changes_fx.disp_added.value)));
            const shown_removed: i64 = @intFromFloat(@round(@max(0, s.changes_fx.disp_removed.value)));
            const labels = [_][]const u8{
                try std.fmt.allocPrint(c.temp(), "{d} {s}", .{ shown_files, s.tr(if (shown_files == 1) "file" else "files", "个文件") }),
                try std.fmt.allocPrint(c.temp(), "+{d}", .{shown_added}),
                try std.fmt.allocPrint(c.temp(), "-{d}", .{shown_removed}),
            };
            const weights = [_]w.FontWeight{ .medium, .semibold, .semibold };
            var widths: [3]f32 = undefined;
            var shown_w: f32 = 30;
            for (labels, weights, &widths) |label, face_weight, *tw| {
                tw.* = try tnumWidth(c, label, 11, face_weight);
                shown_w += tw.*;
            }
            // Measure target width and fixed column widths from settled change counts so the
            // capsule unfolds cleanly and digits never wobble sideways while rolling.
            var goal_widths = widths;
            var target_w = shown_w;
            if (s.changes.files > 0) {
                const goal_labels = [_][]const u8{
                    try std.fmt.allocPrint(c.temp(), "{d} {s}", .{ s.changes.files, s.tr(if (s.changes.files == 1) "file" else "files", "个文件") }),
                    try std.fmt.allocPrint(c.temp(), "+{d}", .{@max(@as(i64, 0), s.changes.added)}),
                    try std.fmt.allocPrint(c.temp(), "-{d}", .{@max(@as(i64, 0), s.changes.removed)}),
                };
                target_w = 30;
                for (goal_labels, weights, &goal_widths) |label, face_weight, *gw| {
                    gw.* = try tnumWidth(c, label, 11, face_weight);
                    target_w += gw.*;
                }
            }
            const width_key = id("header.changes.width");
            const live_w: f32 = if (ch_vis < 0.995 and s.changes.files > 0) blk: {
                (try c.memory(width_key)).tween = .init(target_w, target_w, 0, .disclosureOpen);
                break :blk target_w;
            } else try c.tweenInteractive(width_key, target_w, 0.22, .disclosureOpen);
            const width = @max(shown_w, live_w);
            const edge_key = id("header.changes.edge");
            const raw_edge: f32 = if (ch_vis < 0.995 or c.scheduler.reduce_motion or c.instant_transition) blk: {
                (try c.memory(edge_key)).tween = .init(edge, edge, 0, .disclosureOpen);
                break :blk edge;
            } else try c.tweenInteractive(edge_key, edge, 0.18, .disclosureOpen);
            const live_edge = @min(raw_edge, edge);
            if (live_edge - width >= bar.x + 80) {
                const entering = s.changes.files > 0;
                const anim_unfold = ch_vis < 0.999 and !c.scheduler.reduce_motion;
                const min_w: f32 = if (entering) @min(width, 36.0) else @min(width, width * 0.68);
                const vis_w: f32 = if (anim_unfold) min_w + (width - min_w) * ch_vis else width;
                const pill = rect(live_edge - width, bar.y + (bar.h - 24) / 2, width, 24);
                const pill_vis = rect(live_edge - vis_w, pill.y, vis_w, pill.h);
                const interactive = s.changes.files > 0;
                const v: w.Interaction = if (interactive) try c.control(id("header.changes"), pill, true) else .{};
                if (ch_vis > 0.005) {
                    const press = try w.ButtonPress.begin(c, id("header.changes"), v);
                    defer press.apply(c, pill_vis);
                    if (interactive) press.trackPointer(c, pill_vis);
                    // Layer 1: true-radius Liquid Glass capsule shell unfolding leftward from `live_edge`
                    // (never squashes semicircular endcaps or blurs the 1px hairline border).
                    const shell_first = c.scene.items.items.len;
                    const shell_clip = c.scene.clips.items.len;
                    try ui.glass.paintLiquidButtonEx(
                        c,
                        pill_vis,
                        pill_vis.h * 0.5,
                        .glass,
                        v.hovered,
                        v.pressed,
                        v.focused,
                        false,
                        press.hover,
                        press.lean(c, pill_vis),
                        std.math.clamp(press.amount, 0, 1),
                        press.light,
                    );
                    const pulse_v: f32 = @floatCast(std.math.clamp(s.changes_fx.pulse.value, 0, 1));
                    if (pulse_v > 0.005) {
                        const pulse_ink = switch (s.changes_fx.tone) {
                            .added => p_pal.ok_text,
                            .removed => p_pal.fail_accent,
                            .neutral => p_pal.accent,
                        };
                        const fill_a: f32 = (if (p_pal.dark) @as(f32, 0.11) else 0.08) * pulse_v;
                        const edge_a: f32 = (if (p_pal.dark) @as(f32, 0.42) else 0.30) * pulse_v;
                        try c.border(pill_vis, pill_vis.h * 0.5, ui.theme.withAlpha(pulse_ink, fill_a), ui.theme.withAlpha(pulse_ink, edge_a), 1 / c.scale);
                        if (p_pal.glass_level > 0.005 and !ui.theme.system_high_contrast) {
                            const sheen = if (p_pal.dark) ui.theme.rgba(255, 255, 255, 0.09 * pulse_v) else ui.theme.rgba(255, 255, 255, 0.34 * pulse_v);
                            try ui.glass.paintGlassOpticalSheen(c, pill_vis, pill_vis.h * 0.5, sheen, ui.theme.withAlpha(pulse_ink, edge_a * 0.70));
                        }
                    }
                    if (ch_vis < 0.999) {
                        const shell_op: f32 = if (entering) std.math.clamp(ch_vis / 0.44, 0, 1) else std.math.clamp(ch_vis / 0.85, 0, 1);
                        const sy: f32 = if (c.scheduler.reduce_motion) 1.0 else 0.94 + 0.06 * ch_vis;
                        c.scene.applyPoseAndOpacity(shell_first, shell_clip, 0, 0, 1.0, sy, (pill_vis.x + pill_vis.w * 0.5) * c.scale, (pill_vis.y + pill_vis.h * 0.5) * c.scale, shell_op);
                    }

                    // Layer 2: staggered, jitter-free tabular counters clipped strictly inside the unfolding capsule.
                    const text_op: f32 = if (ch_vis >= 0.999) 1.0 else if (entering)
                        std.math.clamp(std.math.clamp((ch_vis - 0.16) / 0.84, 0, 1) / 0.52, 0, 1)
                    else
                        std.math.clamp((ch_vis - 0.25) / 0.75, 0, 1);
                    if (text_op > 0.005) {
                        if (anim_unfold) try c.scene.pushClip(c.pixels(pill_vis.inset(.symmetric(5, 0))), 0);
                        defer if (anim_unfold) c.scene.popClip() catch unreachable;
                        const text_first = c.scene.items.items.len;
                        const text_clip = c.scene.clips.items.len;
                        const inks = [_]ui.theme.Color{ p_pal.text_muted, p_pal.ok_text, p_pal.fail_accent };
                        const slot_total: f32 = 30 + goal_widths[0] + goal_widths[1] + goal_widths[2];
                        var slot_x = pill.x + (pill.w - slot_total) * 0.5 + 9;
                        for (labels, weights, widths, goal_widths, inks) |label, face_weight, tw, gw, text_ink| {
                            const slot_w = @max(tw, gw);
                            const draw_x = slot_x + (slot_w - tw);
                            try composer.drawTnumLabel(c, rect(draw_x, pill.y, tw + 1, pill.h), label, 11, face_weight, false, text_ink);
                            slot_x += slot_w + 6;
                        }
                        if (ch_vis < 0.999) {
                            if (c.scheduler.reduce_motion) {
                                c.scene.applyPoseAndOpacity(text_first, text_clip, 0, 0, 1, 1, 0, 0, text_op);
                            } else if (entering) {
                                const content_u: f32 = std.math.clamp((ch_vis - 0.16) / 0.84, 0, 1);
                                const sc: f32 = 0.965 + 0.035 * content_u;
                                const dx: f32 = (1.0 - content_u) * 5.0 * c.scale;
                                c.scene.applyPoseAndOpacity(text_first, text_clip, dx, 0, sc, sc, (pill.x + pill.w * 0.5) * c.scale, (pill.y + pill.h * 0.5) * c.scale, text_op);
                            } else {
                                c.scene.applyPoseAndOpacity(text_first, text_clip, 0, 0, 1, 1, 0, 0, text_op);
                            }
                        }
                    }
                    if (v.hovered and !v.pressed) {
                        const hover_age = c.now - c.hover_since;
                        if (hover_age >= 0.45) try w.tooltip(c, pill_vis, s.tr("View changed files", "查看变更文件")) else c.scheduleWake(0.45 - hover_age);
                    }
                }
                if (v.clicked) try f.emit(.{ .open_changes = "" });
                edge = pill_vis.x - 7;
            }
        }
    }
    if (c.scene.scroll_blit) |*scroll| {
        if (scroll.live and !scroll.sidebar and stats_first < c.scene.items.items.len)
            scroll.header_stats = .{ .first = stats_first, .end = c.scene.items.items.len };
    }
    if (needs_reconcile and edge - bar.x > 190) {
        const lbl = s.tr("Needs reconcile", "待对账");
        const bw = 18 + try textWidth(c, lbl, 11, .medium);
        edge -= bw;
        try w.badge(c, rect(edge, bar.y + (bar.h - 20) / 2, bw, 20), lbl, .warning);
        edge -= 6;
    }
    if ((isWorkerRole(f.thread.Role) or f.thread.TaskID.len > 0) and edge - bar.x > 170) {
        const lbl = if (f.thread.TaskID.len > 0 or std.ascii.eqlIgnoreCase(f.thread.Role, "worker")) s.tr("Worker", "工作线程") else f.thread.Role;
        const bw = 18 + try textWidth(c, lbl, 11, .medium);
        edge -= bw;
        try w.badge(c, rect(edge, bar.y + (bar.h - 20) / 2, bw, 20), lbl, .info);
        edge -= 6;
    }
    const name = fallback(f.thread.Title, s.tr("New thread", "新会话"));
    const title_x = dot.right() + 8;
    const available = @max(0, edge - title_x - 6);
    const show_menu = f.thread.ID.len != 0 and available >= 26;
    const title_w = if (show_menu) @min(available - 26, @ceil(try textWidth(c, name, 13, weight(620))) + 2) else available;
    const title_first_item = c.scene.items.items.len;
    try c.labelWeight(rect(title_x, bar.y, title_w, bar.h), name, 13, weight(620), c.palette.text, false);
    try applyGeneratedTitleRise(f, id("header.title.rise"), f.thread, title_first_item);
    if (show_menu and s.machines.host != null) {
        s.session_menu_open = false;
        try remote.delivery(f, rect(title_x + title_w + 2, bar.y + (bar.h - 24) / 2, 24, 24));
    } else if (show_menu) {
        const button = rect(title_x + title_w + 2, bar.y + (bar.h - 24) / 2, 24, 24);
        const hit = try w.iconButton(c, id("header.session.actions"), button, .ellipsis, .{ .active = s.session_menu_open });
        if (hit.clicked) s.session_menu_open = !s.session_menu_open;
        if (hit.hovered and !s.session_menu_open) try w.tooltip(c, button, s.tr("Session actions", "会话操作"));
        const actions = f.sessionActions();
        const session_items = [_]w.RichMenuItem{
            .{ .label = actions[0], .icon = .git_fork },
            .{ .label = actions[1], .icon = .copy },
        };
        const choice = try w.richContextMenu(c, id("header.session.menu"), button, &session_items, &s.session_menu_open, .{
            .opened_this_frame = hit.clicked,
        });
        if (choice.changed) try f.sessionAction(f.thread, choice.index);
    } else s.session_menu_open = false;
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

pub fn subagentStats(store: *const Store) subagent_card.Stats {
    return subagent_card.statsForStore(store);
}

/// Paints the ChatGPT-style subagent conversation panel inside the Right Workspace Pane.
pub fn paintSubagentPanel(c: *C, s: *WorkbenchState, store: *const Store, bounds: R) ![]const WorkbenchAction {
    if (bounds.isEmpty()) return &.{};
    c.is_zh = s.language != .en;
    var f = Frame{ .c = c, .s = s, .store = store, .snap = if (store.snapshot) |snap| snap.value else .{} };
    const caller = c.user_data;
    c.user_data = &f;
    defer c.user_data = caller;
    try sidebar.prepare(&f);
    try subagent_card.paintPanel(&f, bounds);
    return f.actions.items;
}

pub fn paintDrawer(c: *C, key: u64, bounds: R, panel: R) !bool {
    try c.box(bounds, 14, ui.glass.modalScrim(c.palette));
    try c.region(key, bounds, false, .default);
    try c.region(w.childId(key, 1), panel, false, .default);
    try ui.glass.paintOverlayGlass(c, panel, 14, .popover);
    for (c.events.items) |e| if (e.target == key and e.input == .up and e.clicked) return true;
    return false;
}

fn titlebarIslandSig(f: *const Frame) u64 {
    const s = f.s;
    const c = f.c;
    var h = std.hash.Wyhash.init(0x7171eba4);
    if (s.machines.host) |host| {
        h.update(host.peer_id);
        h.update(host.name);
        h.update(f.project.Name);
        h.update(&.{ @intFromBool(s.machines.busy), @intFromBool(s.side.compact) });
    }
    const insets = if (c.window) |win| win.titlebarInsets() else ui.platform.TitlebarInsets{};
    const insets_h: f32 = if (@hasField(@TypeOf(insets), "height")) insets.height else 0;
    const max_flag: u8 = if (c.window) |win| @intFromBool(win.isMaximized()) else 0;
    const win_focused: u8 = if (c.window) |win| @intFromBool(win.focused()) else 1;
    const daemon = if (f.store.daemon) |d| d.value else p.ConnectInfo{};
    var cli_live: u8 = 0;
    var cli_ink: ui.theme.Color = @splat(0);
    for (s.cli_tabs) |tab| if (tab.live and !tab.exited) {
        cli_live = 1;
        if (tab.program_status_color) |col| cli_ink = col;
    };
    const branch_head = f.branchHead().name;
    const quota_pct: f32 = if (f.quota_providers.len > 0) (quota_popover.summary(@constCast(f)) orelse -1.0) else -2.0;
    h.update(&.{
        @backingInt(s.surface),
        @backingInt(s.mode),
        @backingInt(s.side.mode),
        @intFromBool(s.workspace_open),
        @intFromBool(s.drawer_open),
        @intFromBool(s.settings_open),
        @intFromBool(s.palette_open),
        @intFromBool(s.bot_active),
        @intFromBool(s.bot_details_visible),
        @intFromBool(s.file_explorer_open),
        @intFromBool(s.quotas_loading),
        @intFromBool(s.quota_open),
        @intFromBool(s.monitor.open),
        @intFromBool(s.chrome.branch_open),
        @intFromBool(s.branches_loading),
        @intFromBool(s.restarting),
        @intFromBool(f.store.connected),
        @intFromBool(f.store.outdated_version),
        @intFromBool(f.project.isWorkspace()),
        @intFromBool(s.side.terminal_open),
        @intFromBool(s.side.search_open),
        @intFromBool(insets.native_window_controls),
        max_flag,
        win_focused,
        cli_live,
    });
    h.update(std.mem.asBytes(&[3]f32{ insets.left, insets.right, insets_h }));
    h.update(std.mem.asBytes(&cli_ink));
    h.update(std.mem.asBytes(&quota_pct));
    h.update(std.mem.asBytes(&daemon.ActiveJobs));
    h.update(std.mem.asBytes(&daemon.ActiveRuns));
    h.update(std.mem.asBytes(&daemon.ActiveDAGRuns));
    h.update(std.mem.asBytes(&f.store.active_runs.len));
    h.update(std.mem.asBytes(&f.store.dirty_sidebar));
    h.update(std.mem.asBytes(&f.quota_providers.len));
    h.update(std.mem.asBytes(&s.side.nav_index));
    h.update(std.mem.asBytes(&s.side.nav_history.items.len));
    if (s.update_state) |upd| {
        const pct: u32 = @intFromFloat(std.math.clamp(@round(upd.job.progress * 100.0), 0, 100));
        h.update(&.{ @intFromBool(upd.check.update_available), @intFromBool(upd.job.can_restart) });
        h.update(std.mem.asBytes(&pct));
        h.update(upd.job.status);
        h.update(&.{0});
        if (upd.check.latest) |rel| {
            h.update(rel.version);
            h.update(&.{0});
            h.update(rel.tag_name);
        }
    }
    if (s.bot_active) if (s.bots.current()) |item| {
        h.update(&.{@intFromBool(item.invalidated)});
        h.update(std.mem.asBytes(&s.bots.state.bots.len));
        h.update(item.id);
        h.update(&.{0});
        h.update(item.project_id);
        h.update(&.{0});
        h.update(item.avatar);
    };
    h.update(f.project.ID);
    h.update(&.{0});
    h.update(f.project.Name);
    h.update(&.{0});
    h.update(f.project.GitRoot);
    h.update(&.{0});
    h.update(f.project.Branch);
    h.update(&.{0});
    h.update(f.thread.ID);
    h.update(&.{0});
    h.update(f.thread.Branch);
    h.update(&.{0});
    h.update(branch_head);
    return h.final();
}

fn sidebarCanCache(f: *const Frame) bool {
    const s = f.s;
    if (s.machines.host != null or s.machines.pending() != null or s.machines.groups.len != 0) return false;
    if (s.bot_active or s.surface.usesSessions()) return false;
    if (s.side.runs.count() != 0 or s.side.active_run_count != 0) return false;
    if (s.title_jobs.count() != 0 or s.side.wait_phases.count() != 0) return false;
    if (s.side.drag_active or s.side.menu or s.side.renaming or s.side.scope_open) return false;
    if (s.side.archive_confirm_open or s.side.delete_confirm_open or s.side.presets_open) return false;
    if (s.side.rail_flyout_project != null or s.side.search_open or s.side.focus_search) return false;
    if (s.side.project_folds.count() != 0 or s.side.overflow_folds.count() != 0) return false;
    if (s.side.subagent_tree.folds.count() != 0 or s.side.subagent_tree.menu_open) return false;
    if (s.side.list.motion != .idle or s.side.companions.motion != .idle) return false;
    if (s.side.list.fade_remaining > 0 or s.side.list.scrollbar_alpha > 0.001) return false;
    // Allow global sidebar shortcuts (e.g. Ctrl+F / Cmd+F) to bypass replay immediately.
    for (f.c.events.items) |ev| {
        if (ev.input == .key and ev.input.key.mods.primary()) return false;
    }
    return true;
}

fn sidebarIslandSig(f: *const Frame, body_w: f32) u64 {
    const s = f.s;
    var h = std.hash.Wyhash.init(0x51deba41);
    h.update(std.mem.asBytes(&s.machines.status.anyNetworkEnabled()));
    h.update(std.mem.asBytes(&s.machines.tree_revision));
    h.update(std.mem.asBytes(&s.side.machines.local_closed));
    const minute_bucket: i64 = @divFloor(@as(i64, @intFromFloat(@max(0, f.c.now))), 60);
    h.update(&.{
        @backingInt(s.side.mode),
        @backingInt(s.surface),
        @backingInt(s.mode),
        @intFromBool(s.side.expand_in_compact),
        @intFromBool(s.side.compact),
        @intFromBool(s.side.running_only),
        @intFromBool(s.side.companions_closed),
        @intFromBool(s.side.suppress_row_hover),
        @intFromBool(s.workspace_open),
        @intFromBool(s.workspace_bottom),
        @intFromBool(f.store.connected),
        @intFromBool(s.subagent_drawer.modal_open),
    });
    const sub_fp = s.side.subagent_tree.fingerprint();
    h.update(std.mem.asBytes(&sub_fp));
    h.update(std.mem.asBytes(&s.subagent_drawer.modal_key));
    h.update(std.mem.asBytes(&f.store.dirty_chat));
    h.update(std.mem.asBytes(&body_w));
    h.update(std.mem.asBytes(&s.side.width));
    h.update(std.mem.asBytes(&s.side.list.scroll_y));
    h.update(std.mem.asBytes(&s.side.companions.scroll_y));
    h.update(std.mem.asBytes(&f.store.dirty_sidebar));
    h.update(std.mem.asBytes(&s.side.filter_hash));
    h.update(std.mem.asBytes(&s.side.rows.items.len));
    h.update(std.mem.asBytes(&s.side.seen.count()));
    h.update(std.mem.asBytes(&minute_bucket));
    h.update(f.store.active_project);
    h.update(&.{0});
    h.update(f.store.active_thread);
    return h.final();
}

/// Desktop has already composed the window backdrop and optional wallpaper.
pub fn paintOnBackdrop(c: *C, s: *WorkbenchState, store: *const Store, viewport: R) ![]const WorkbenchAction {
    s.cli_terminal_rect = .{};
    s.last_error = null;
    c.is_zh = s.language != .en;
    if (s.scheduler != &c.scheduler) s.detach();
    s.scheduler = &c.scheduler;
    // While a modal is mounted the scheduler parks this request. Dismissing
    // the last modal releases one frame so visible indicators can resume,
    // even when neither focus nor hover has changed.
    if (c.scheduler.modal_occludes_workbench and !c.scheduler.reduce_motion)
        try c.scheduler.register(s.motionId(), .workbench, true)
    else
        c.scheduler.setActive(s.motionId(), false);
    var f = Frame{ .c = c, .s = s, .store = store, .snap = if (store.snapshot) |snap| snap.value else .{} };
    const caller = c.user_data;
    c.user_data = &f;
    defer c.user_data = caller;
    // Keep selection, history, provider data and drafts isolated by host.
    // Layout, timeline rendering and editor event handling are shared.
    var conversation: Store = undefined;
    const on_host = s.machines.host != null;
    f.quota_providers = try quota_popover.providers(&f);
    try sidebar.prepare(&f);
    // The shelf always owns the local project tree, even with a remote
    // editor. A local row click must reach the local dispatcher unchanged.
    var shelf = f;
    if (on_host) try remote.bind(&f, &conversation) else if (!s.bot_active) try s.compose.bind(&f);
    // Resolve session-bound controls in place, including the sidebar selection,
    // composer, header metrics and any in-flight stage transition. Keep this
    // local to the workbench so overlays and subsequent deltas retain motion.
    const was_instant = c.instant_transition;
    defer c.instant_transition = was_instant;
    if (on_host or !s.bot_active) c.instant_transition = was_instant or chat.snapSession(&f);
    if (c.layout.focus_trap == null) for (c.events.items) |event| {
        if (s.machines.host == null and event.input == .key and event.input.key.mods.primary() and @backingInt(event.input.key.code) == 'K') try f.emit(.open_command_palette);
    };
    const tb_t0 = c.beginLap();
    const tb_bounds = rect(viewport.x, viewport.y, viewport.w, 10 + titlebar.height);
    const tb_sig = titlebarIslandSig(&f);
    const y: f32 = if (!s.chrome.branch_open and s.cached_titlebar_y > 0 and try c.tryReplayIsland(id("island.titlebar"), tb_bounds, tb_sig))
        s.cached_titlebar_y
    else blk: {
        const rec = c.beginIslandRecord(id("island.titlebar"), tb_bounds, tb_sig);
        const painted_y = try titlebar.paint(&f, viewport);
        s.cached_titlebar_y = painted_y;
        if (f.actions.items.len == 0) try c.finishIslandRecord(rec) else c.island_recording = false;
        break :blk painted_y;
    };
    c.endLap(.titlebar, tb_t0);
    const body = rect(viewport.x + 10, y + 10, @max(0, viewport.w - 20), @max(0, viewport.bottom() - y - 20));
    const sb_t0 = c.beginLap();
    const sb_can_cache = sidebarCanCache(&f);
    const sb_w_hint: f32 = if (s.side.mode == .rail) 48 else @max(s.cached_sidebar_w, s.side.width);
    const sb_bounds = rect(body.x, body.y, sb_w_hint, body.h);
    const sb_sig = if (sb_can_cache) sidebarIslandSig(&f, body.w) else 0;
    const width: f32 = if (sb_can_cache and s.cached_sidebar_w > 0 and try c.tryReplayIsland(id("island.sidebar"), sb_bounds, sb_sig))
        s.cached_sidebar_w
    else blk: {
        const rec = if (sb_can_cache) c.beginIslandRecord(id("island.sidebar"), sb_bounds, sb_sig) else w.IslandRecorder{};
        shelf.actions = f.actions;
        c.user_data = &shelf;
        const painted_w = try sidebar.paint(&shelf, body);
        c.user_data = &f;
        f.actions = shelf.actions;
        s.cached_sidebar_w = painted_w;
        if (f.actions.items.len == 0 and painted_w > 0 and @abs(painted_w - sb_w_hint) < 0.5) {
            try c.finishIslandRecord(rec);
        } else if (rec.active) {
            c.island_recording = false;
        }
        break :blk painted_w;
    };
    c.endLap(.sidebar, sb_t0);
    if (!on_host and s.bot_active) {
        try bot.bind(&f, &conversation);
        try s.compose.bind(&f);
        c.instant_transition = was_instant or chat.snapSession(&f);
    }
    const side_space = if (width > 0) width + 10 else 0;
    var stage = rect(body.x + side_space, body.y, @max(0, body.w - side_space), body.h);

    // Coordinate Expand / Close chrome actions emitted by the Right Workspace Island header.
    const ws_chrome = try c.memory(id("ws.chrome"));
    if (!on_host and ws_chrome.index == 1) {
        ws_chrome.index = 0;
        ws_chrome.flag = false;
        if (s.workspace_open) try f.emit(.toggle_workspace_pane);
    }
    if (!s.workspace_open) ws_chrome.flag = false;
    s.bot_details_visible = s.bot_active and (s.bot_details orelse (stage.w >= min_split_width));
    const ws_open = if (s.bot_active) s.bot_details_visible else s.workspace_open;
    const ws_expanded = !s.bot_active and s.workspace_open and ws_chrome.flag;

    // Right Workspace Island Reveal: 280ms .workspaceOpen open / 175ms .softEase close.
    const ws_p = try c.tween(
        if (s.bot_active) id("bot.reveal") else id("ws.reveal"),
        if (ws_open) 1.0 else 0.0,
        if (ws_open) 0.280 else 0.175,
        if (ws_open) .workspaceOpen else .softEase,
    );
    const ws_exp = try c.tween(
        id("ws.expand"),
        if (ws_expanded) 1.0 else 0.0,
        0.220,
        .softEase,
    );
    const ws_reveal_mem = try c.memory(id("ws.reveal"));
    ws_reveal_mem.scalar = 0;
    s.workspace_rect = .{};
    s.workspace_overlay = false;
    if (!on_host and ws_p > 0.005) {
        const fraction = if (s.bot_active) std.math.clamp(stage.w * 0.27, 280, 348) / @max(stage.w - 10, 1) else std.math.clamp(s.workspace_fraction, 0.18, 0.8);
        if (!s.bot_active and s.workspace_bottom and stage.h > 160) {
            const base_h = (stage.h - 10) * fraction;
            const full_h = base_h + (stage.h - base_h) * ws_exp;
            const cur_h = full_h * ws_p;
            const cur_gap = 10 * ws_p * (1 - ws_exp);
            s.workspace_rect = rect(stage.x, stage.bottom() - cur_h, stage.w, cur_h);
            stage.h = @max(0, stage.h - cur_h - cur_gap);
        } else if (stage.w > 10) {
            const available = stage.w - 10;
            const desktop_chat = s.surface == .desktop and s.mode == .chat;
            s.workspace_overlay = desktop_chat and stage.w < min_split_width;
            const base_w = if (s.workspace_overlay)
                @min(stage.w, @max(min_workspace_width, available * fraction))
            else if (desktop_chat)
                std.math.clamp(available * fraction, min_workspace_width, available - min_conversation_width)
            else
                @min(available - @min(280, available * 0.58), available * fraction);
            const full_w = base_w + (stage.w - base_w) * ws_exp;
            const cur_w = full_w * ws_p;
            const cur_gap = 10 * ws_p * (1 - ws_exp);
            s.workspace_rect = rect(stage.right() - cur_w, stage.y, cur_w, stage.h);
            if (!s.workspace_overlay) stage.w = @max(0, stage.w - cur_w - cur_gap);
            ws_reveal_mem.scalar = full_w;
        }
    }
    if (!s.workspace_overlay and !s.workspace_rect.isEmpty()) {
        const ws_first_item = c.scene.items.items.len;
        const ws_first_clip = c.scene.clips.items.len;
        try ui.glass.paintIslandGlass(c, s.workspace_rect, 14, .right_island);
        if (ws_p < 0.999) {
            c.scene.applyPoseAndOpacity(ws_first_item, ws_first_clip, 0, 0, 1, 1, 0, 0, std.math.clamp(ws_p, 0, 1));
        }
    }

    // Track (mode, surface sessions) transitions for 200ms .softEase directional 14px slide.
    const stage_tid = id("stage.trans");
    var stage_started = false;
    if (!s.stage_inited) {
        s.stage_inited = true;
        s.prev_stage_mode = s.mode;
        s.prev_stage_cli = s.surface.usesSessions();
        (try c.memory(stage_tid)).tween = core.motion.Tween.init(1, 1, 0, .disclosureOpen);
    } else if (s.prev_stage_mode != s.mode or s.prev_stage_cli != s.surface.usesSessions()) {
        const prev_o = stageOrder(s.prev_stage_mode, s.prev_stage_cli);
        const cur_o = stageOrder(s.mode, s.surface.usesSessions());
        s.stage_trans_horiz = (s.prev_stage_mode == .chat and s.mode == .chat);
        s.stage_trans_dir = if (cur_o >= prev_o) 1 else -1;
        s.prev_stage_mode = s.mode;
        s.prev_stage_cli = s.surface.usesSessions();
        const tm = try c.memory(stage_tid);
        if (c.paused() or c.instant_transition) {
            tm.tween = core.motion.Tween.init(1, 1, 0, .disclosureOpen);
        } else {
            tm.tween = core.motion.Tween.init(0, 1, 0.240, .disclosureOpen);
            stage_started = true;
            c.animate();
        }
    }
    // The first frame's dt belongs to the previous surface.
    const stage_p: f32 = if (stage_started) 0 else try c.tween(stage_tid, 1.0, 0.240, .disclosureOpen);

    const stage_visible = stage.w >= 4 and stage.h >= 4;
    if (stage_visible) try ui.glass.paintIslandGlass(c, stage, 14, .stage);
    s.stage_rect = stage;
    s.content_rect = if (stage_visible) stage else .{};
    s.drawer_rect = .{};
    s.stats_rect = .{};
    if (stage_visible) {
        try c.scene.pushClip(c.pixels(stage.inset(.all(1))), 13 * c.scale);
        defer c.scene.popClip() catch unreachable;
        const stage_first_item = c.scene.items.items.len;
        const stage_first_clip = c.scene.clips.items.len;
        var pane = stage;
        var chat_header_rect: R = .{};
        if (s.mode != .chat or (!s.surface.usesSessions() and f.thread.ID.len > 0)) {
            // 1px outer stage top border + 42 DIP visible header = 43 DIP, matching the
            // right Workspace island's 42 DIP navigation bar inside `workspace_rect.inset(1)`.
            const h = @min(pane.h, @as(f32, 43));
            const hdr = rect(pane.x, pane.y, pane.w, h);
            if (s.mode == .chat and !s.surface.usesSessions() and f.thread.ID.len > 0) {
                // Paint Chat/Bot headers after chat.paint so scrolled messages pass softly
                // behind the translucent Liquid Glass header bar with zero prefix blur stalls.
                chat_header_rect = hdr;
            } else {
                try header(&f, hdr, false);
            }
            pane.y += h;
            pane.h -= h;
        }
        // Bottom Terminal Drawer Reveal: 220ms open / 175ms close .softEase; snap closed in CLI stage to avoid VT conflict.
        if (on_host or (!s.surface.chrome().drawer and s.mode == .chat)) {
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
                const max_drawer_h = @max(@as(f32, 120), pane.h - 140);
                const target_h = std.math.clamp(s.drawer_height, 120, max_drawer_h);
                const h = target_h * drawer_p;
                if (h > 2) {
                    const pane_bottom = pane.bottom();
                    s.drawer_rect = rect(pane.x + 1, pane_bottom - h, @max(0, pane.w - 2), h - 1);
                    pane.h = @max(0, pane.h - h);
                    // Interactive vertical splitter handle on the top edge of the bottom Git drawer.
                    const split_id = id("drawer.split");
                    const split_hit = rect(pane.x, pane.bottom() - 5, pane.w, 10);
                    try c.region(split_id, split_hit, false, .resize_vertical);
                    for (c.events.items) |ev| {
                        if (ev.target == split_id and ev.input == .move and c.pressed == split_id) {
                            s.drawer_height = std.math.clamp(pane_bottom - ev.input.move.y, 120, max_drawer_h);
                            c.requestFrame();
                        }
                    }
                    const dragging = c.pressed == split_id;
                    const hovering = c.hovered == split_id;
                    const line_col = if (dragging) c.palette.accent else if (hovering) c.palette.border_strong else ui.theme.withAlpha(c.palette.border_subtle, drawer_p);
                    try c.box(rect(pane.x, pane.bottom(), pane.w, if (dragging or hovering) @as(f32, 2) else 1), 0, line_col);
                    if (dragging or hovering) {
                        const gw: f32 = @min(44, pane.w * 0.2);
                        try c.box(rect(pane.x + (pane.w - gw) / 2, pane.bottom() - 1, gw, 3), 1.5, if (dragging) c.palette.accent else c.palette.text_subtle);
                    }
                }
            }
        }
        s.content_rect = pane;
        if (s.mode == .chat and s.surface.usesSessions() and !pane.isEmpty()) {
            s.compose.resetTransition();
            try cli_stage.paint(&f, pane);
        } else if (s.mode == .chat and !pane.isEmpty() and f.project.ID.len == 0 and composer.isNewSessionCanvas(&f)) {
            s.compose.resetTransition();
            try chat.paintOpenProject(&f, pane);
        } else if (s.mode == .chat and !pane.isEmpty()) {
            const rest_dock = composer.restBounds(&f, pane);
            const dock = composer.animatedBounds(&f, pane, rest_dock);
            s.compose.dock_rect = dock;
            const live = f.store;
            if (!on_host and !s.bot_active) f.store = try live.historyView(&conversation);
            defer f.store = live;
            const anchor = try chat.prepare(&f);
            const plan = try chat.activePlan(&f);
            const ask_gap: f32 = 10;
            const top_guard: f32 = (if (plan != null) @as(f32, 42) else 14) + (if (f.thread.Archived) @as(f32, 42) else 0);
            const avail_ask = @max(@as(f32, 0), (rest_dock.y - ask_gap) - (pane.y + top_guard));
            const max_ask_h = @min(avail_ask, @max(@as(f32, 220), pane.h * 0.62));
            const ask_h = try chat.askDockHeight(&f, rest_dock.w, max_ask_h);
            const bottom_inset = (pane.bottom() - rest_dock.y + 10) + (if (ask_h > 0) ask_h + ask_gap else 0);
            const top_inset: f32 = if (!chat_header_rect.isEmpty()) chat_header_rect.h else 0;
            const chat_t0 = c.beginLap();
            try chat.paintWithHeader(&f, pane, top_inset, bottom_inset, plan != null, anchor);
            c.endLap(.chat, chat_t0);
            const dock_first = c.scene.items.items.len;
            if (ask_h > 0) try chat.paintAskDock(&f, rect(rest_dock.x, rest_dock.y - ask_gap - ask_h, rest_dock.w, ask_h));
            const comp_t0 = c.beginLap();
            try composer.paint(&f, dock);
            c.endLap(.composer, comp_t0);
            if (!chat_header_rect.isEmpty()) {
                const header_first = c.scene.items.items.len;
                try header(&f, chat_header_rect, !f.thread.Archived);
                // Reduce Transparency removes the glass effects that
                // normally delimit these two independently updated areas.
                if (c.scene.scroll_blit) |*scroll| {
                    if (!scroll.sidebar and dock_first >= scroll.end and header_first < c.scene.items.items.len)
                        scroll.foreground = .{ .dock = dock_first, .header = header_first };
                }
            }
            if (plan) |data| _ = try plan_card.paintTopPulldown(&f, pane, data, &s.timeline.dock_expanded);
            if (!s.bot_active and !on_host) {
                try chat_annotations.paintSelectionPill(&f);
                try chat_annotations.paintContextMenu(&f);
            }
        } else {
            if (!chat_header_rect.isEmpty()) try header(&f, chat_header_rect, false);
            s.compose.resetTransition();
        }
        if (stage_p < 0.999) {
            const op = std.math.clamp(0.14 + (stage_p / 0.62) * 0.86, 0.14, 1.0);
            if (c.scheduler.reduce_motion) {
                c.scene.applyPoseAndOpacity(stage_first_item, stage_first_clip, 0, 0, 1, 1, 0, 0, op);
            } else {
                const sc: f32 = 0.972 + 0.028 * stage_p;
                const offset = (1.0 - stage_p) * 5.0 * s.stage_trans_dir * c.scale;
                const tx: f32 = if (s.stage_trans_horiz) offset else 0;
                const ty: f32 = if (s.stage_trans_horiz) 0 else offset;
                const px: f32 = (stage.x + stage.w * (if (s.stage_trans_horiz) 0.5 + 0.10 * s.stage_trans_dir else 0.5)) * c.scale;
                const py: f32 = (stage.y + stage.h * 0.48) * c.scale;
                c.scene.applyPoseAndOpacity(stage_first_item, stage_first_clip, tx, ty, sc, sc, px, py, op);
            }
        }
    }
    if (s.bot_active and !s.workspace_rect.isEmpty()) {
        if (s.workspace_overlay and try paintDrawer(c, id("bot.scrim"), s.stage_rect, s.workspace_rect))
            s.bot_details = false;
        if (s.workspace_rect.w >= 210) try bot.details(&f, s.workspace_rect);
        // The right island belongs to the selected Bot during this frame.
        s.workspace_rect = .{};
        s.workspace_overlay = false;
    }
    if (s.stats_rect.isEmpty()) s.stats_pop_open = false else try telemetry.sessionPopover(&f);
    try quota_popover.paint(&f);
    try runtime_monitor.popover(&f);
    try titlebar.paintOverlays(&f);
    try subagent_card.paintModal(&f, viewport);
    if (s.images) |*cache| try image_lightbox.paintLightbox(c, cache, &s.lightbox, viewport);
    return f.actions.items;
}
test "compact drawers preserve the conversation and wide windows dock both panes" {
    const a = std.testing.allocator;
    const c = try C.init(a, null);
    defer c.deinit();
    c.scheduler.reduce_motion = true;
    var s = try WorkbenchState.init(a);
    defer s.deinit();
    var store = try Store.init(a, "narrow-layout");
    defer store.deinit();
    for ([_]u32{ 740, 740, 898, 740, 1160 }, 0..) |width, i| {
        if (i == 1) {
            s.side.toggle();
            try std.testing.expect(s.side.expand_in_compact);
        }
        s.workspace_open = i >= 3;
        try c.beginFrame(width, 560, 1, @floatFromInt(i + 1));
        _ = try paintOnBackdrop(c, &s, &store, c.viewport);
        try std.testing.expect(s.stage_rect.w >= min_conversation_width);
        try std.testing.expectEqual(i == 3, s.workspace_overlay);
        if (i == 4) try std.testing.expectEqual(min_workspace_width, s.workspace_rect.w);
        if (i == 0 or i == 1) try std.testing.expectEqual(@as(f32, 662), s.stage_rect.w);
        _ = try c.finishFrame(false);
    }
}

test "ChangesFx animates enter, live diff deltas, exit, caps idle dt, snaps on thread switch, and settles to 0 FPS" {
    const t = std.testing;
    const a = t.allocator;
    const c = try C.init(a, null);
    defer c.deinit();
    var s = try WorkbenchState.init(a);
    defer s.deinit();
    var store = try Store.init(a, "changes-fx");
    defer store.deinit();
    store.connected = true;
    try store.select("p1", "t1");
    store.timeline_pending = false;

    const step = struct {
        fn run(ctx: *C, st: *WorkbenchState, st_store: *Store, tid: []const u8, now: f64) !void {
            try ctx.beginFrame(900, 600, 1, now);
            var f = Frame{ .c = ctx, .s = st, .store = st_store, .snap = .{}, .project = .{ .ID = "p1" }, .thread = .{ .ID = tid } };
            st.changes_fx.update(&f);
            _ = try ctx.finishFrame(false);
        }
    }.run;

    // 1. Initial mount with 0 changes snaps cleanly to 0 FPS.
    try step(c, &s, &store, "t1", 1.0);
    try step(c, &s, &store, "t1", 1.016);
    try t.expect(!s.changes_fx.isAnimating());
    try t.expectEqual(@as(u32, 0), c.animationRate());

    // 2. After a 5s idle pause, changes appear (0 -> 3 files, +120, -14): must animate smoothly,
    //    seed calmly near target (avoiding 0->N scramble), and use a soft initial rim breath.
    s.changes = .{ .files = 3, .added = 120, .removed = 14 };
    try step(c, &s, &store, "t1", 6.016);
    try t.expect(s.changes_fx.isAnimating());
    try t.expect(s.changes_fx.vis.value > 0.0 and s.changes_fx.vis.value < 0.75);
    try t.expect(s.changes_fx.disp_added.value >= 86.0 and s.changes_fx.disp_added.value < 100.0);
    try t.expect(s.changes_fx.pulse.value > 0.0 and s.changes_fx.pulse.value <= 0.45);
    try t.expectEqual(ChangesFx.Tone.added, s.changes_fx.tone);
    try t.expect(c.animationRate() > 0);

    // Settle cleanly to 0 FPS.
    var now: f64 = 6.016;
    for (0..45) |_| {
        now += 0.016;
        try step(c, &s, &store, "t1", now);
    }
    try t.expect(!s.changes_fx.isAnimating());
    try t.expectApproxEqAbs(@as(f64, 120.0), s.changes_fx.disp_added.value, 0.01);
    try t.expectEqual(@as(u32, 0), c.animationRate());

    // 3. Live deletion update after another 5s idle gap: triggers `.removed` pulse & smooth number roll.
    s.changes = .{ .files = 4, .added = 125, .removed = 88 };
    now += 5.0;
    try step(c, &s, &store, "t1", now);
    try t.expect(s.changes_fx.isAnimating());
    try t.expectEqual(ChangesFx.Tone.removed, s.changes_fx.tone);
    try t.expect(s.changes_fx.disp_removed.value > 14.0 and s.changes_fx.disp_removed.value < 88.0);
    try t.expect(s.changes_fx.pulse.value > 0.5);

    // 4. Thread switch mid-animation snaps immediately with zero stale flash.
    s.changes = .{ .files = 1, .added = 7, .removed = 0 };
    now += 0.016;
    try step(c, &s, &store, "t2", now);
    try t.expect(!s.changes_fx.isAnimating());
    try t.expectApproxEqAbs(@as(f64, 7.0), s.changes_fx.disp_added.value, 0.001);
    try t.expectEqual(@as(u32, 0), c.animationRate());

    // 5. Clearing all changes (1 -> 0) fades smoothly out and settles to 0 FPS.
    s.changes = .{ .files = 0, .added = 0, .removed = 0 };
    now += 3.0;
    try step(c, &s, &store, "t2", now);
    try t.expect(s.changes_fx.vis.active and s.changes_fx.vis.value > 0.2 and s.changes_fx.vis.value < 1.0);
    for (0..25) |_| {
        now += 0.016;
        try step(c, &s, &store, "t2", now);
    }
    try t.expect(!s.changes_fx.isAnimating());
    try t.expectApproxEqAbs(@as(f64, 0.0), s.changes_fx.vis.value, 0.001);
    try t.expectEqual(@as(u32, 0), c.animationRate());
}

test "session header follows the current theme and distinguishes blocking approvals and failures" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    var work = try WorkbenchState.init(t.allocator);
    defer work.deinit();
    var store = try Store.init(t.allocator, "session-marker");
    defer store.deinit();
    try store.select("p", "t");
    var f = Frame{ .c = c, .s = &work, .store = &store, .thread = .{ .ID = "t" }, .snap = .{}, .measured_telemetry = .{} };
    c.user_data = &f;
    const draw = struct {
        fn check(frame: *Frame, ink: w.Color, strength: f32) !void {
            const ctx = frame.c;
            try ctx.beginFrame(700, 80, 1, ctx.now + 0.1);
            try header(frame, rect(0, 0, 700, 44), false);
            const items = ctx.scene.items.items;
            for (items, 0..) |item, i| {
                if (item.i.rect[2] != 7 or item.i.rect[3] != 7) continue;
                try t.expectEqual(ink, item.i.color);
                try t.expect(i > 0);
                try t.expectEqual(ui.theme.withAlpha(ink, strength), items[i - 1].i.color);
                break;
            } else return error.MissingSessionMarker;
            _ = try ctx.finishFrame(false);
        }
    }.check;
    for (std.enums.values(ui.theme.Preset)) |preset| {
        for ([_]bool{ false, true }) |dark| {
            c.palette = ui.theme.palette(preset, dark);
            f.run = null;
            f.snap = .{};
            try draw(&f, c.palette.marker, 0.08);
            f.run = .{ .ID = "r", .ThreadID = "t", .State = "running" };
            try draw(&f, c.palette.marker, 0.18);
            f.snap.Approvals = &.{.{ .ThreadID = "t", .RunID = "r", .State = "pending" }};
            try draw(&f, c.palette.wait_accent, 0.18);
            f.run = null;
            f.snap = .{ .Runs = &.{.{ .ThreadID = "t", .ID = "r", .State = "failed" }} };
            try draw(&f, c.palette.danger, 0.18);
        }
    }
}

test "scrolled replies show through the glass without moving the workspace selector" {
    const a = std.testing.allocator;
    const View = struct {
        fn draw(c: *C, area: R) !void {
            const f = Frame.get(c);
            _ = try paintChecked(c, f.s, f.store, area);
        }
    };
    for ([_]bool{ false, true }) |dark| {
        var store = try Store.init(a, "glass");
        defer store.deinit();
        store.connected = true;
        try store.select("p", "t");
        const reply = comptime blk: {
            var body: []const u8 = "";
            for (0..24) |_| body = body ++ "Scrolling underneath the composer must preserve both text contrast and glass transparency.\\n\\n";
            break :blk body;
        };
        const snapshot =
            \\{"Projects":[{"ID":"p","Name":"Project","Branch":"main"}],"Threads":[{"ID":"t","ProjectID":"p","Runtime":"codex"}],
            \\"Timeline":[{"Seq":1,"Kind":"assistant","ID":"a","Text":"
        ;
        try store.applySnapshot(try p.parse(p.Snapshot, a, snapshot ++ reply ++ "\"}]}"), "t");
        store.settings = try p.parse(p.SettingsState, a,
            \\{"agenticfs":{"enabled":true,"revision":1}}
        );
        const t = try ui.tester.Tester.init(a, 740, 560, true);
        defer t.deinit();
        var work = try WorkbenchState.init(a);
        defer work.deinit();
        var f = Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
        t.setView(View.draw, &f);
        t.ctx.palette = ui.theme.palette(.spring_missive, dark);
        t.ctx.scheduler.reduce_motion = true;
        try t.frame();
        try t.advance(500);
        const selector = work.compose.worktree_rect;
        const dock = work.compose.dock_rect;
        const before = try t.readbackBGRA(a);
        defer a.free(before);
        try t.trackpad(dock.x + dock.w / 2, dock.y - 100, -260);
        try t.advance(16);
        try std.testing.expect(!work.timeline.list.following_bottom);
        try std.testing.expectEqual(dock, work.compose.dock_rect);
        try std.testing.expectEqual(selector, work.compose.worktree_rect);
        const after = try t.readbackBGRA(a);
        defer a.free(after);
        // Sample the glass between the selector and branch, away from their labels.
        const x: usize = @intFromFloat(dock.x + dock.w / 2 - 60);
        const y: usize = @intFromFloat(selector.y + 4);
        var changed: usize = 0;
        for (y..y + 20) |row| {
            for (x..x + 120) |col| {
                const i = (row * t.width + col) * 4 + 1;
                if (@abs(@as(i16, before[i]) - after[i]) > 2) changed += 1;
            }
        }
        try std.testing.expect(changed > 120);
        const px = selector.x + selector.w / 2;
        const py = selector.y + selector.h / 2;
        try std.testing.expectEqual(id("composer.worktree"), t.hitIdAt(px, py).?);
        try t.click(px, py);
        try t.advance(16);
        try std.testing.expect(work.compose.worktree_open);
    }
}

test "running chat completion repaints only the changing parts of the workbench" {
    const a = std.testing.allocator;
    var store = try Store.init(a, "render-transition");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "a");
    const Host = struct {
        fn load(st: *Store, state: []const u8) !void {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(a);
            const running = std.mem.eql(u8, state, "running");
            try buf.print(a,
                \\{{"CutoffSeq":{d},"Projects":[{{"ID":"p","Name":"Project"}}],"Threads":[{{"ID":"a","ProjectID":"p","Title":"Chat","Runtime":"codex"}}],
                \\"Runs":[{{"ID":"r","ThreadID":"a","State":"{s}","Runtime":"codex","StartedAt":"2026-12-26T10:00:00Z"}}],
                \\"Timeline":[{{"Seq":1,"ID":"input","Kind":"input","RunID":"r","Text":"Review the implementation"}}
            , .{ if (running) @as(usize, 82) else 83, state });
            for (0..40) |i| {
                try buf.print(a,
                    \\,{{"Seq":{d},"ID":"a{d}","RunID":"r","Kind":"assistant","Phase":"commentary","Status":"completed","Text":"Inspect the changes to the files, check that the content fits and compare step {d}."}}
                    \\,{{"Seq":{d},"ID":"t{d}","RunID":"r","Kind":"tool","Title":"shell","Status":"completed","Text":"Inspect file number {d}"}}
                , .{ 2 * i + 2, i, i, 2 * i + 3, i, i });
            }
            try buf.print(a,
                \\,{{"Seq":82,"ID":"final","RunID":"r","Kind":"assistant","Phase":"final_answer","Status":"{s}","Text":"The changes are ready for review."}}]}}
            , .{state});
            try st.applySnapshot(try p.parse(p.Snapshot, a, buf.items), "a");
        }
    };
    const width = 1600;
    const height = 900;
    const renderer = try ui.gpu.Renderer.open(null, width, height, 1);
    defer renderer.close();
    const c = try C.init(a, renderer);
    defer c.deinit();
    var work = try WorkbenchState.init(a);
    defer work.deinit();
    try Host.load(&store, "running");
    const list = &work.timeline.list;
    var marker: usize = 0;
    var baseline: f64 = 0;
    var now: f64 = 0;
    for (0..36) |i| {
        if (i == 6) try Host.load(&store, "completed");
        now += if (i < 5) 0.25 else 1.0 / 60.0;
        try c.beginFrame(width, height, 1, now);
        _ = try paintChecked(c, &work, &store, c.viewport);
        const mode = try c.finishFrame(false);
        if (i == 5) {
            try std.testing.expect(list.following_bottom and list.scroll_y > 2 * list.viewport_h);
            // Last commentary row above the final tool, reply and end padding.
            marker = list.itemCount() - 4;
            baseline = list.rowOffset(marker) - list.scroll_y;
            try std.testing.expect(baseline > 0 and baseline < list.viewport_h);
        }
        if (i >= 6 and i <= 9) {
            try std.testing.expect(work.timeline.turn_folds.count() > 0);
            try std.testing.expect(list.rowHeight(marker) > 0);
            try std.testing.expectApproxEqAbs(baseline, list.rowOffset(marker) - list.scroll_y, 5);
        }
        if (!ui.gpu.tracks_drawables and i >= 5 and mode != .unchanged) {
            try std.testing.expect(mode != .whole and c.cache.last_damage_rects > 0);
            var pixels: i64 = 0;
            for (renderer.damage.items) |area| pixels += area.pixels();
            try std.testing.expect(pixels < width * height / 2);
            if (i == 5) try std.testing.expect(pixels < width * height / 10);
        }
        if (i == 35) try std.testing.expectEqual(ui.scene.Mode.unchanged, mode);
    }
    try std.testing.expectEqual(0, work.timeline.turn_folds.count());
    try std.testing.expect(list.following_bottom and list.scroll_y == list.maxScroll());
}

test {
    _ = chat;
    _ = cua_card;
    _ = tool_classify;
    _ = runtime_monitor;
    _ = attachment_names;
    _ = sidebar_subagent_tree;
}
