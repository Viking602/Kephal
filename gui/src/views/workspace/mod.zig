//! Pane state belongs to the workspace host. Apply new snapshots between frames
//! and request a frame when background data, a terminal stream or a browser
//! frame arrives. The view itself never starts a render loop.
const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
pub const Language = @import("app").i18n.Language;

pub fn tr(lang: Language, en: []const u8, zh: []const u8) []const u8 {
    return if (lang == .zh_CN) zh else en;
}

const protocol = @import("app").protocol;
pub const markdown_preview = @import("markdown_preview.zig");
pub const files_diff = @import("files_diff.zig");
pub const git_github = @import("git_github.zig");
pub const terminal_view = @import("terminal_view.zig");
pub const browser_view = @import("browser_view.zig");

pub const WorkspaceTab = enum { files, changes, git_log, github, terminal, browser, runs, handoffs };

pub const FileLineTarget = struct { path: []const u8, line: i64 };

pub const GitLogQuery = struct {
    branch: []const u8 = "",
    query: []const u8 = "",
    skip: i64 = 0,
    first_parent: bool = false,
};

pub const GitOpKind = enum {
    create_branch,
    rename_branch,
    delete_branch,
    merge,
    rebase,
    cherry_pick,
    revert,
    reset_soft,
    reset_mixed,
    reset_hard,
    amend,
    create_tag,
    delete_tag,
    restore_file,
};

pub const GitOp = struct {
    op: GitOpKind,
    target: []const u8 = "",
    name: []const u8 = "",
};

pub const GitHubQuery = struct {
    kind: git_github.HubTab,
    state: []const u8 = "open",
    query: []const u8 = "",
};

pub const GitHubCreatePR = struct {
    title: []const u8,
    body: []const u8,
    base: []const u8,
    head: []const u8,
    draft: bool = false,
};

pub const GitHubReviewEvent = enum { approve, request_changes, comment };
pub const GitHubReviewPR = struct {
    number: i64,
    event: GitHubReviewEvent,
    body: []const u8 = "",
};

pub const GitHubMergeMethod = enum { squash, merge, rebase };
pub const GitHubMergePROpts = struct {
    number: i64,
    method: GitHubMergeMethod = .squash,
    delete_branch: bool = false,
};

pub const GitHubPRActionKind = enum { ready, draft, close, reopen };
pub const GitHubPRAction = struct {
    number: i64,
    action: GitHubPRActionKind,
};

pub const GitHubReplyThread = struct {
    number: i64,
    thread_id: []const u8,
    body: []const u8,
};

pub const GitHubResolveThread = struct {
    number: i64,
    thread_id: []const u8,
    resolved: bool,
};

pub const GitHubCheckLogQuery = struct {
    pr_number: i64,
    name: []const u8,
    run_id: []const u8 = "",
};

pub const GitHubFixKind = enum { check, review, conflict, issue };
pub const GitHubAgentFix = struct {
    pr_number: i64,
    check_name: []const u8 = "",
    run_id: []const u8 = "",
    kind: GitHubFixKind = .check,
};

pub const GitHubWatchPR = struct {
    number: i64,
    watch: bool,
};

pub const BrowserEngineAction = enum { install, retry, restart };
pub const BrowserClearData = struct {
    tab_id: u64 = 0,
    cache: bool = true,
    cookies: bool = true,
};
pub const BrowserCommandKind = enum {
    incognito,
    pin,
    unpin,
    mute,
    unmute,
    fullscreen,
    print,
    save_pdf,
    devtools,
    open_external,
    open_link_new_tab,
    open_download,
    reveal_download,
    cancel_download,
    delete_bookmark,
    clear_history,
};
pub const BrowserCommand = struct {
    tab_id: u64,
    command: BrowserCommandKind,
    url: []const u8 = "",
    extra: []const u8 = "",
};
pub const BrowserDialogReply = struct {
    tab_id: u64,
    dialog_id: u64,
    accept: bool,
    text: []const u8 = "",
};
pub const BrowserPermissionReply = struct {
    tab_id: u64,
    request_id: u64,
    allow: bool,
};

pub const VerificationCheck = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    command: []const u8 = "",
    status: []const u8 = "", // passed, failed, running, pending
    summary: []const u8 = "",
    duration_ms: i64 = 0,
};

pub const WorkspaceAction = union(enum) {
    open_file: []const u8,
    open_dir: []const u8,
    reveal_file: []const u8,
    open_external_file: []const u8,
    open_file_line: FileLineTarget,
    select_change: []const u8,
    save_file: struct { path: []const u8, text: []const u8, digest: []const u8 = "" },
    toggle_diff_split: bool,
    cancel_run: []const u8,
    inspect_run: []const u8,
    task_accept: []const u8,
    task_request_revision: []const u8,
    task_cancel: []const u8,
    task_open_worker: []const u8,
    task_open_review: []const u8,
    git_checkout: protocol.GitBranchInfo,
    git_sync: enum { push, pull, fetch },
    git_action: union(enum) { inspect_commit: []const u8 },
    git_log_query: GitLogQuery,
    git_op: GitOp,
    github_comment: struct { item: git_github.ItemKey, text: []const u8 },
    github_merge_pr: i64,
    github_approve_pr: i64,
    github_close: git_github.ItemKey,
    github_query: GitHubQuery,
    github_refresh: git_github.HubTab,
    github_select_pr: i64,
    github_create_pr: GitHubCreatePR,
    github_review_pr: GitHubReviewPR,
    github_merge_pr_opts: GitHubMergePROpts,
    github_pr_action: GitHubPRAction,
    github_reply_thread: GitHubReplyThread,
    github_resolve_thread: GitHubResolveThread,
    github_check_log: GitHubCheckLogQuery,
    github_agent_fix: GitHubAgentFix,
    github_watch_pr: GitHubWatchPR,
    terminal_input: []const u8,
    terminal_resize: struct { cols: u16, rows: u16 },
    terminal_restart,
    terminal_open_settings,
    terminal_clear,
    terminal_split_h,
    terminal_split_v,
    terminal_close_pane: []const u8,
    terminal_focus_pane: []const u8,
    browser_navigate: browser_view.Navigate,
    browser_back: u64,
    browser_forward: u64,
    browser_reload: u64,
    browser_stop: u64,
    browser_bookmark: u64,
    browser_new_tab,
    browser_close_tab: u64,
    browser_select_tab: u64,
    browser_pointer: browser_view.Pointer,
    browser_wheel: browser_view.Wheel,
    browser_key: browser_view.KeyEvent,
    browser_find: browser_view.Find,
    browser_zoom: browser_view.Zoom,
    browser_resize: browser_view.Resize,
    browser_frame_read: @import("rich").browser_shm.FrameRead,
    browser_engine_action: BrowserEngineAction,
    browser_clear_data: BrowserClearData,
    browser_command: BrowserCommand,
    browser_dialog_reply: BrowserDialogReply,
    browser_permission_reply: BrowserPermissionReply,
};

/// Called synchronously on the UI thread. Copy borrowed slices before queuing
/// asynchronous work. Apply model replacements after paint returns.
pub const ActionSink = struct {
    context: ?*anyopaque = null,
    dispatch: ?*const fn (?*anyopaque, WorkspaceAction) void = null,

    pub fn emit(self: ActionSink, action: WorkspaceAction) void {
        if (self.dispatch) |callback| callback(self.context, action);
    }
};

pub const WorkspaceState = struct {
    language: Language = .en,
    tab: WorkspaceTab = .files,
    sink: ActionSink = .{},
    files: files_diff.State,
    git: git_github.State,
    terminal: terminal_view.State,
    browser: browser_view.State,
    /// Borrowed daemon snapshots for the Runs/Verification & Handoffs sub-panels.
    runs: []const protocol.Run = &.{},
    verification_checks: []const VerificationCheck = &.{},
    tasks: []const protocol.Task = &.{},
    reviews: []const protocol.Review = &.{},
    launcher_open: bool = false,
    expanded: bool = false,
    close_requested: bool = false,
    runs_scroll: f32 = 0,
    handoffs_scroll: f32 = 0,

    pub fn init(a: std.mem.Allocator) !WorkspaceState {
        var files = try files_diff.State.init(a);
        errdefer files.deinit();
        var git = try git_github.State.init(a);
        errdefer git.deinit();
        var terminal = try terminal_view.State.init(a);
        errdefer terminal.deinit();
        return .{ .files = files, .git = git, .terminal = terminal, .browser = try browser_view.State.init(a) };
    }

    /// Release workspace textures while the UI renderer is still alive.
    pub fn deinit(self: *WorkspaceState) void {
        self.browser.deinit();
        self.terminal.deinit();
        self.git.deinit();
        self.files.deinit();
        self.* = undefined;
    }

    /// Call before UiContext.platformEvent for a visible workspace. The
    /// browser consumes native key releases and full-fidelity mouse events.
    pub fn forwardNative(self: *WorkspaceState, c: *w.UiContext, event: @import("ui").platform.Event) bool {
        return self.tab == .browser and self.browser.forwardNative(c, event, self.sink);
    }
};

pub const tabs_id = std.hash.Wyhash.hash(0, "workspace.navigation");
pub const launcher_id = std.hash.Wyhash.hash(0, "workspace.launcher");
pub const launcher_menu_id = std.hash.Wyhash.hash(0, "workspace.launcher.menu");
pub const expand_id = std.hash.Wyhash.hash(0, "workspace.expand");
pub const close_id = std.hash.Wyhash.hash(0, "workspace.close");
const ws_reveal_id = std.hash.Wyhash.hash(0x776f726b, "ws.reveal");
const ws_chrome_id = std.hash.Wyhash.hash(0x776f726b, "ws.chrome");

const core_tabs = [_]struct { en: []const u8, zh: []const u8, icon: w.IconId }{
    .{ .en = "Files", .zh = "文件", .icon = .folder_tree },
    .{ .en = "Changes", .zh = "变更", .icon = .file_diff },
    .{ .en = "Git log", .zh = "Git 记录", .icon = .git_branch },
    .{ .en = "GitHub", .zh = "GitHub", .icon = .git_pr },
    .{ .en = "Terminal", .zh = "终端", .icon = .terminal },
    .{ .en = "Browser", .zh = "浏览器", .icon = .globe },
};

const LauncherEntry = struct {
    tab: WorkspaceTab,
    en: []const u8,
    zh: []const u8,
    desc_en: []const u8,
    desc_zh: []const u8,
    icon: w.IconId,
};

const launcher_entries = [_]LauncherEntry{
    .{ .tab = .runs, .en = "Background Runs & Checks", .zh = "后台运行与校验", .desc_en = "Inspect agent turns and verification checks", .desc_zh = "查看智能体运行状态与验证检查", .icon = .activity },
    .{ .tab = .handoffs, .en = "Handoffs & Tasks", .zh = "任务移交与审查", .desc_en = "Cross-session task handoffs and review findings", .desc_zh = "跨会话委派任务、流水线进度与审查发现", .icon = .git_fork },
    .{ .tab = .files, .en = "File Explorer", .zh = "文件浏览器", .desc_en = "Browse files, edit code, and preview Markdown", .desc_zh = "浏览文件、编辑代码与预览 Markdown", .icon = .folder_tree },
    .{ .tab = .changes, .en = "Changes & Diff", .zh = "变更与差异", .desc_en = "Inspect working tree diffs in unified or split view", .desc_zh = "在统一或分栏视图中检查工作区差异", .icon = .file_diff },
    .{ .tab = .git_log, .en = "Git Topology & Ops", .zh = "Git 拓扑与操作", .desc_en = "Branch lanes, commit graph and 14 Git operations", .desc_zh = "多分支提交拓扑图与 14 项 Git 操作", .icon = .git_branch },
    .{ .tab = .github, .en = "GitHub PRs & Issues", .zh = "GitHub PR 与议题", .desc_en = "Review PRs, CI logs, agent fixes and issues", .desc_zh = "审查 PR、CI 日志、一键修复与议题", .icon = .git_pr },
    .{ .tab = .terminal, .en = "Session Terminal", .zh = "会话终端", .desc_en = "Integrated Ghostty VT terminal with split panes", .desc_zh = "内置 Ghostty VT 终端与分屏控制", .icon = .terminal },
    .{ .tab = .browser, .en = "Built-in Browser", .zh = "内置浏览器", .desc_en = "Preview local dev servers and web pages", .desc_zh = "预览本地开发服务与网页", .icon = .globe },
};

fn launcherItemCount(state: *const WorkspaceState, tab: WorkspaceTab) usize {
    return switch (tab) {
        .runs => state.runs.len + state.verification_checks.len,
        .handoffs => state.tasks.len,
        .changes => state.files.changes.len,
        .github => state.git.pull_requests.len + state.git.issues.len,
        .browser => state.browser.tabs.len,
        else => 0,
    };
}

fn paintLauncherPopover(c: *w.UiContext, r: w.Rect) !void {
    const state: *WorkspaceState = @ptrCast(@alignCast(c.user_data.?));
    const p = c.palette;
    const inner = r.inset(.all(8));
    try c.labelWeight(w.rect(inner.x + 6, inner.y, inner.w - 12, 24), tr(state.language, "Workspace Panels", "工作区面板"), 13, .semibold, p.text, false);
    var y = inner.y + 28;
    for (launcher_entries, 0..) |entry, i| {
        const row = w.rect(inner.x, y, inner.w, 42);
        const id = w.childId(launcher_menu_id, i);
        const hit = try c.control(id, row, true);
        const selected = state.tab == entry.tab;
        if (selected) {
            try c.box(row, 8, p.accent_surface);
        } else if (hit.hovered) {
            try c.box(row, 8, p.surface_hover);
        }
        try c.icon(entry.icon, w.rect(row.x + 10, row.y + 13, 16, 16), if (selected) p.accent else p.icon_muted);
        const count = launcherItemCount(state, entry.tab);
        var badge_w: f32 = 0;
        if (count > 0) {
            var buf: [16]u8 = undefined;
            const cs = try std.fmt.bufPrint(&buf, "{d}", .{count});
            badge_w = ui.scene.number(cs.len) * 7 + 14;
            try w.badge(c, w.rect(row.right() - badge_w - 6, row.y + 12, badge_w, 18), cs, if (selected) .accent else .neutral);
        }
        try c.labelWeight(w.rect(row.x + 34, row.y + 3, row.w - 44 - badge_w, 18), tr(state.language, entry.en, entry.zh), 12.5, .medium, p.text, false);
        try c.label(w.rect(row.x + 34, row.y + 21, row.w - 44 - badge_w, 16), tr(state.language, entry.desc_en, entry.desc_zh), 11, p.text_muted, false);
        if (hit.clicked) {
            state.tab = entry.tab;
            state.launcher_open = false;
            c.requestFrame();
        }
        y += 44;
    }
}

fn dockIconButton(c: *w.UiContext, id: u64, r: w.Rect, icon: w.IconId, active: bool, tooltip: []const u8) !w.Interaction {
    const p = c.palette;
    const v = try c.control(id, r, true);
    if (active or v.hovered) {
        const bg = if (p.glass_level <= 0.005)
            (if (active) p.accent_surface else p.surface_raised)
        else blk: {
            const tint = ui.glass.floatingDockGlassTint(p, active);
            break :blk ui.theme.withAlpha(tint, ui.theme.glassTint(tint[3], p.glass_level));
        };
        const bd = if (c.focus_visible and v.focused) p.focus else ui.glass.floatingDockGlassBorder(p);
        try c.border(r, 7.5, bg, bd, 1);
    } else if (c.focus_visible and v.focused) {
        try c.border(r, 7.5, .{ 0, 0, 0, 0 }, p.focus, 1);
    }
    const ink = if (active) p.accent else if (v.hovered) p.text else p.icon_muted;
    const sz: f32 = 13.5;
    try c.icon(icon, w.rect(r.x + (r.w - sz) / 2, r.y + (r.h - sz) / 2, sz, sz), ink);
    if (tooltip.len > 0 and v.hovered) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.5) try w.tooltip(c, r, tooltip) else c.scheduleWake(0.5 - elapsed);
    }
    return v;
}

fn navigation(c: *w.UiContext, r: w.Rect, state: *WorkspaceState, on_glass: bool) !void {
    const p = c.palette;
    if (on_glass) {
        if (c.state.get(ws_chrome_id)) |cm| state.expanded = cm.flag;
    }
    try c.box(r, 0, ui.theme.withAlpha(p.toolbar, ui.theme.glassTint(0.44, p.glass_level)));
    try ui.glass.paintLiquidGlassBevel(c, r, 0, false);

    const pad_x: f32 = if (r.w >= 260) 10 else 6;
    const btn_sz: f32 = 26;
    const btn_gap: f32 = 4;
    const btn_y = r.y + (r.h - btn_sz) / 2;
    const show_chrome = r.w >= 200;
    const show_launcher = r.w >= 140;
    const chrome_w: f32 = if (show_chrome) btn_sz * 2 + btn_gap + 6 else 0;
    const launcher_w: f32 = if (show_launcher) btn_sz + 4 else 0;
    const strip_x = r.x + pad_x;
    const strip_w = @max(0, r.w - pad_x * 2 - chrome_w - launcher_w);
    const width = strip_w / core_tabs.len;
    const tile_h = @min(@as(f32, 28), @max(0, r.h - 4));
    const tile_y = r.y + (r.h - tile_h) / 2;

    var tiles: [core_tabs.len]w.Rect = undefined;
    var widths: [core_tabs.len]f32 = undefined;
    var widest: f32 = 0;
    for (core_tabs, &tiles, &widths, 0..) |tab, *tile, *text_width, i| {
        const selected = i == @backingInt(state.tab);
        text_width.* = (try c.text.measure(tr(state.language, tab.en, tab.zh), .{ .px = 12.5 * c.scale, .weight = if (selected) .semibold else .medium }, 0)).width / c.scale;
        widest = @max(widest, text_width.*);
        tile.* = w.rect(strip_x + ui.scene.number(i) * width, tile_y, width, tile_h).inset(.symmetric(1.5, 0));
        const id = w.childId(tabs_id, i);
        if ((try c.control(id, tile.*, true)).clicked) state.tab = @fromBackingInt(@intCast(i));
        for (c.events.items) |event| if (event.target == id and event.input == .key) {
            const next = switch (event.input.key.code) {
                .left => (i + core_tabs.len - 1) % core_tabs.len,
                .right => (i + 1) % core_tabs.len,
                else => continue,
            };
            state.tab = @fromBackingInt(@intCast(next));
            _ = c.layout.setFocus(w.childId(tabs_id, next));
        };
    }

    // Horizontal elastic active tab pill + 1px bottom accent bar (accent@0.65).
    const active_idx = @backingInt(state.tab);
    if (active_idx < core_tabs.len and !tiles[active_idx].isEmpty()) {
        const pill = try c.elasticPill(tabs_id, tiles[active_idx], true, 0.15, c.focus_visible);
        try ui.glass.paintLiquidActivePill(c, pill, 7.5, 1);
        const bar_inset = @min(@as(f32, 6), pill.w * 0.15);
        const bar_w = @max(0, pill.w - bar_inset * 2);
        if (bar_w > 4) {
            try c.box(w.rect(pill.x + bar_inset, pill.bottom() - 1, bar_w, 1), 0.5, ui.theme.withAlpha(p.accent, 0.65));
        }
    }

    const show_label = tiles[0].w >= widest + 4;
    const show_icon = !show_label or tiles[0].w >= widest + 27;
    for (core_tabs, tiles, widths, 0..) |tab, tile, text_width, i| {
        const id = w.childId(tabs_id, i);
        const selected = i == active_idx;
        if (!selected and c.hovered == id) try c.box(tile, 7.5, p.surface_hover);
        if (c.focus_visible and c.layout.focused == id) try c.border(tile, 7.5, .{ 0, 0, 0, 0 }, p.focus, 1);
        const label = tr(state.language, tab.en, tab.zh);
        const ink = if (selected) p.accent else p.text_muted;
        if (show_icon) {
            const icon_sz: f32 = 15;
            const x = tile.x + (tile.w - icon_sz - (if (show_label) text_width + 5 else 0)) / 2;
            try c.icon(tab.icon, w.rect(x, tile.y + (tile.h - icon_sz) / 2, icon_sz, icon_sz), ink);
        }
        if (show_label) {
            const label_area = if (show_icon) tile.inset(.{ .left = 20 }) else tile;
            try c.labelWeight(label_area, label, 12.5, if (selected) .semibold else .medium, ink, true);
        } else if (c.hovered == id) {
            const elapsed = c.now - c.hover_since;
            if (elapsed >= 0.5) try w.tooltip(c, tile, label) else c.scheduleWake(0.5 - elapsed);
        }
    }

    if (show_launcher) {
        const anchor = w.rect(strip_x + strip_w + 4, btn_y, btn_sz, btn_sz);
        const extra_active = state.tab == .runs or state.tab == .handoffs;
        const btn = try dockIconButton(
            c,
            launcher_id,
            anchor,
            .plus,
            state.launcher_open or extra_active,
            tr(state.language, "More workspace panels (Runs, Checks, Handoffs)", "更多工作区面板（运行、校验、任务移交）"),
        );
        if (btn.clicked) {
            state.launcher_open = !state.launcher_open;
            c.requestFrame();
        }
        if (state.launcher_open) {
            const prev_ud = c.user_data;
            c.user_data = state;
            defer c.user_data = prev_ud;
            _ = try w.popover(c, launcher_menu_id, anchor, .{ .w = 310, .h = 44 * launcher_entries.len + 44 }, &state.launcher_open, paintLauncherPopover);
        }
    }

    if (show_chrome) {
        const close_r = w.rect(r.right() - pad_x - btn_sz, btn_y, btn_sz, btn_sz);
        const expand_r = w.rect(close_r.x - btn_gap - btn_sz, btn_y, btn_sz, btn_sz);
        const exp_btn = try dockIconButton(
            c,
            expand_id,
            expand_r,
            if (state.expanded) .minimize_2 else .maximize_2,
            state.expanded,
            if (state.expanded) tr(state.language, "Restore split", "还原分栏") else tr(state.language, "Expand panel", "展开面板"),
        );
        if (exp_btn.clicked) {
            state.expanded = !state.expanded;
            const chrome = try c.memory(ws_chrome_id);
            chrome.flag = state.expanded;
            c.requestFrame();
        }
        const close_tip = if (state.tab == .terminal)
            tr(state.language, "Close terminal and workspace", "关闭终端和工作区")
        else
            tr(state.language, "Hide workspace", "隐藏工作区");
        const close_btn = try dockIconButton(c, close_id, close_r, .x, false, close_tip);
        if (close_btn.clicked) {
            state.close_requested = true;
            state.expanded = false;
            const chrome = try c.memory(ws_chrome_id);
            chrome.flag = false;
            chrome.index = 1;
            c.requestFrame();
        }
    }
}

fn runTone(state_name: []const u8) w.Tone {
    if (std.ascii.eqlIgnoreCase(state_name, "running") or std.ascii.eqlIgnoreCase(state_name, "dispatching")) return .run;
    if (std.ascii.eqlIgnoreCase(state_name, "completed") or std.ascii.eqlIgnoreCase(state_name, "passed") or std.ascii.eqlIgnoreCase(state_name, "succeeded")) return .success;
    if (std.ascii.eqlIgnoreCase(state_name, "failed") or std.ascii.eqlIgnoreCase(state_name, "error")) return .danger;
    if (std.ascii.eqlIgnoreCase(state_name, "queued") or std.ascii.eqlIgnoreCase(state_name, "pending") or std.ascii.eqlIgnoreCase(state_name, "cancelling")) return .warning;
    return .neutral;
}

fn taskStageIndex(state_name: []const u8) i32 {
    if (std.ascii.eqlIgnoreCase(state_name, "queued")) return 0;
    if (std.ascii.eqlIgnoreCase(state_name, "implementing")) return 1;
    if (std.ascii.eqlIgnoreCase(state_name, "verifying")) return 2;
    if (std.ascii.eqlIgnoreCase(state_name, "reviewing")) return 3;
    if (std.ascii.eqlIgnoreCase(state_name, "ready")) return 4;
    if (std.ascii.eqlIgnoreCase(state_name, "accepted")) return 5;
    return -1;
}

fn paintRunsPanel(c: *w.UiContext, r: w.Rect, state: *WorkspaceState) !void {
    const p = c.palette;
    const lang = state.language;
    try c.box(r, 0, p.canvas);
    const hdr = w.rect(r.x, r.y, r.w, 40);
    try c.box(hdr, 0, ui.theme.withAlpha(p.toolbar, 0.65));
    try c.box(w.rect(hdr.x, hdr.bottom() - 1, hdr.w, 1), 0, p.border_subtle);
    try c.icon(.activity, w.rect(hdr.x + 12, hdr.y + 11, 18, 18), p.accent);
    const title = try std.fmt.allocPrint(c.temp(), "{s} ({d}) · {s} ({d})", .{
        tr(lang, "Background Runs", "后台运行"),
        state.runs.len,
        tr(lang, "Checks", "校验"),
        state.verification_checks.len,
    });
    try c.labelWeight(w.rect(hdr.x + 36, hdr.y, hdr.w - 48, hdr.h), title, 13.5, .semibold, p.text, false);

    const body = w.rect(r.x, hdr.bottom(), r.w, @max(0, r.bottom() - hdr.bottom()));
    if (body.isEmpty()) return;
    if (state.runs.len == 0 and state.verification_checks.len == 0) {
        _ = try w.emptyState(c, body, .activity, tr(lang, "No background runs or checks", "暂无后台运行或校验"), tr(lang, "Active turns and verification results appear here.", "运行中的智能体回合与验证结果将显示在此处。"), "");
        return;
    }
    const scroll_id = std.hash.Wyhash.hash(0, "workspace.runs.scroll");
    const prev_wheel = c.layer.wheel;
    const prev_clip = c.layer.clip;
    c.layer.wheel = scroll_id;
    c.layer.clip = prev_clip.intersect(body);
    defer {
        c.layer.wheel = prev_wheel;
        c.layer.clip = prev_clip;
    }
    try c.region(scroll_id, body, false, .default);
    for (c.events.items) |ev| if (ev.target == scroll_id and ev.input == .scroll) {
        state.runs_scroll = @max(0, state.runs_scroll + ev.input.scroll.dy);
    };
    try c.scene.pushClip(c.pixels(body), 0);
    defer c.scene.popClip() catch unreachable;

    const inner = body.inset(.all(12));
    var y = inner.y - state.runs_scroll;
    const start_y = y;

    // Background Runs section
    try c.labelWeight(w.rect(inner.x, y, inner.w, 22), tr(lang, "Background Runs", "后台运行摘要"), 13, .semibold, p.text, false);
    y += 26;
    if (state.runs.len == 0) {
        try c.label(w.rect(inner.x + 4, y, inner.w - 8, 22), tr(lang, "No recent runs.", "暂无运行记录。"), 12, p.text_muted, false);
        y += 28;
    } else {
        for (state.runs, 0..) |run, idx| {
            const card = w.rect(inner.x, y, inner.w, 72);
            if (!card.intersect(body).isEmpty()) {
                try c.border(card, 10, p.panel_opaque, p.border_subtle, 1);
                const tone = runTone(run.State);
                try w.badge(c, w.rect(card.x + 10, card.y + 10, 78, 20), if (run.State.len > 0) run.State else "idle", tone);
                const heading = if (run.Kind.len > 0) run.Kind else run.ID;
                try c.labelWeight(w.rect(card.x + 96, card.y + 8, @max(0, card.w - 230), 22), heading, 13, .semibold, p.text, false);
                const detail = if (run.Detail.len > 0) run.Detail else run.Input;
                try c.label(w.rect(card.x + 10, card.y + 38, card.w - 20, 22), if (detail.len > 0) detail else run.ID, 12, p.text_muted, false);
                const active = std.ascii.eqlIgnoreCase(run.State, "running") or std.ascii.eqlIgnoreCase(run.State, "queued") or std.ascii.eqlIgnoreCase(run.State, "dispatching");
                if (active) {
                    const cancel_r = w.rect(card.right() - 74, card.y + 8, 64, 24);
                    if ((try w.button(c, w.childId(std.hash.Wyhash.hash(0, "ws.run.cancel"), idx), cancel_r, .{ .variant = .danger, .label = tr(lang, "Stop", "停止") })).clicked)
                        state.sink.emit(.{ .cancel_run = run.ID });
                } else {
                    const insp_r = w.rect(card.right() - 78, card.y + 8, 68, 24);
                    if ((try w.button(c, w.childId(std.hash.Wyhash.hash(0, "ws.run.inspect"), idx), insp_r, .{ .variant = .subtle, .label = tr(lang, "Inspect", "查看") })).clicked)
                        state.sink.emit(.{ .inspect_run = run.ID });
                }
            }
            y += 80;
        }
    }

    y += 8;
    try c.labelWeight(w.rect(inner.x, y, inner.w, 22), tr(lang, "Verification Checks", "验证检查列表"), 13, .semibold, p.text, false);
    y += 26;
    if (state.verification_checks.len == 0) {
        try c.label(w.rect(inner.x + 4, y, inner.w - 8, 22), tr(lang, "No verification checks recorded.", "暂无验证检查记录。"), 12, p.text_muted, false);
        y += 28;
    } else {
        for (state.verification_checks) |chk| {
            const card = w.rect(inner.x, y, inner.w, 60);
            if (!card.intersect(body).isEmpty()) {
                try c.border(card, 9, p.panel_opaque, p.border_subtle, 1);
                const tone = runTone(chk.status);
                try w.badge(c, w.rect(card.x + 10, card.y + 10, 74, 20), if (chk.status.len > 0) chk.status else "pending", tone);
                try c.labelWeight(w.rect(card.x + 92, card.y + 8, @max(0, card.w - 170), 22), if (chk.name.len > 0) chk.name else chk.command, 13, .medium, p.text, false);
                if (chk.duration_ms > 0) {
                    var dbuf: [32]u8 = undefined;
                    const ds = try std.fmt.bufPrint(&dbuf, "{d}ms", .{chk.duration_ms});
                    try c.labelStyled(w.rect(card.right() - 72, card.y + 8, 62, 22), ds, .{ .px = 11, .mono = true, .align_x = .right, .color = p.text_muted });
                }
                const sub = if (chk.summary.len > 0) chk.summary else chk.command;
                try c.labelStyled(w.rect(card.x + 10, card.y + 34, card.w - 20, 18), sub, .{ .px = 11.5, .mono = true, .color = p.text_muted });
            }
            y += 68;
        }
    }
    const max_scroll = @max(0, (y - start_y) - inner.h);
    if (state.runs_scroll > max_scroll) state.runs_scroll = max_scroll;
}

fn paintHandoffsPanel(c: *w.UiContext, r: w.Rect, state: *WorkspaceState) !void {
    const p = c.palette;
    const lang = state.language;
    try c.box(r, 0, p.canvas);
    const hdr = w.rect(r.x, r.y, r.w, 40);
    try c.box(hdr, 0, ui.theme.withAlpha(p.toolbar, 0.65));
    try c.box(w.rect(hdr.x, hdr.bottom() - 1, hdr.w, 1), 0, p.border_subtle);
    try c.icon(.git_fork, w.rect(hdr.x + 12, hdr.y + 11, 18, 18), p.accent);
    const title = try std.fmt.allocPrint(c.temp(), "{s} · {d}", .{ tr(lang, "Handoffs & Tasks", "任务移交与审查"), state.tasks.len });
    try c.labelWeight(w.rect(hdr.x + 36, hdr.y, hdr.w - 48, hdr.h), title, 13.5, .semibold, p.text, false);

    const body = w.rect(r.x, hdr.bottom(), r.w, @max(0, r.bottom() - hdr.bottom()));
    if (body.isEmpty()) return;
    if (state.tasks.len == 0) {
        _ = try w.emptyState(c, body, .git_fork, tr(lang, "No handoffs yet", "暂无任务移交"), tr(lang, "Delegated tasks and Claude review findings appear here.", "跨会话委派的任务与审查结果将显示在此处。"), "");
        return;
    }

    const scroll_id = std.hash.Wyhash.hash(0, "workspace.handoffs.scroll");
    const prev_wheel = c.layer.wheel;
    const prev_clip = c.layer.clip;
    c.layer.wheel = scroll_id;
    c.layer.clip = prev_clip.intersect(body);
    defer {
        c.layer.wheel = prev_wheel;
        c.layer.clip = prev_clip;
    }
    try c.region(scroll_id, body, false, .default);
    for (c.events.items) |ev| if (ev.target == scroll_id and ev.input == .scroll) {
        state.handoffs_scroll = @max(0, state.handoffs_scroll + ev.input.scroll.dy);
    };
    try c.scene.pushClip(c.pixels(body), 0);
    defer c.scene.popClip() catch unreachable;

    const inner = body.inset(.all(12));
    var y = inner.y - state.handoffs_scroll;
    const start_y = y;

    const stages_en = [_][]const u8{ "Queued", "Impl", "Verify", "Review", "Ready" };
    const stages_zh = [_][]const u8{ "排队", "实现", "校验", "审查", "就绪" };

    for (state.tasks, 0..) |task, ti| {
        // Match linked review
        var linked_review: ?protocol.Review = null;
        for (state.reviews) |rev| {
            if ((task.ReviewID.len > 0 and std.mem.eql(u8, rev.ID, task.ReviewID)) or std.mem.eql(u8, rev.TaskID, task.ID)) {
                linked_review = rev;
                break;
            }
        }
        const findings: []const protocol.Finding = if (linked_review) |rev| (rev.Verdict.findings orelse &.{}) else &.{};
        const findings_h: f32 = if (findings.len > 0) 24 + ui.scene.number(@min(findings.len, 6)) * 26 else 0;
        const card_h: f32 = 136 + findings_h;
        const card = w.rect(inner.x, y, inner.w, card_h);
        if (!card.intersect(body).isEmpty()) {
            const st_idx = taskStageIndex(task.State);
            const is_blocked = std.ascii.eqlIgnoreCase(task.State, "blocked") or std.ascii.eqlIgnoreCase(task.State, "reconcile");
            const is_done = std.ascii.eqlIgnoreCase(task.State, "accepted") or std.ascii.eqlIgnoreCase(task.State, "ready");
            const border_col = if (is_done) ui.theme.withAlpha(p.success, 0.45) else if (is_blocked) ui.theme.withAlpha(p.warning, 0.45) else p.border_subtle;
            try c.border(card, 11, p.panel_opaque, border_col, 1);

            // Title row + Attempt + State pill
            const tile_tone: w.Tone = if (is_done) .success else if (is_blocked) .warning else .accent;
            try c.box(w.rect(card.x + 10, card.y + 10, 24, 24), 7, p.accent_surface);
            try c.icon(.bot, w.rect(card.x + 15, card.y + 15, 14, 14), p.accent);
            try c.labelWeight(w.rect(card.x + 42, card.y + 10, @max(0, card.w - 205), 22), if (task.Title.len > 0) task.Title else task.ID, 13.5, .semibold, p.text, false);
            var att_buf: [32]u8 = undefined;
            const att = try std.fmt.bufPrint(&att_buf, "{s} {d}", .{ tr(lang, "Attempt", "尝试"), @max(@as(i64, 1), task.Attempt) });
            try w.badge(c, w.rect(card.right() - 156, card.y + 12, 68, 19), att, .neutral);
            try w.badge(c, w.rect(card.right() - 82, card.y + 12, 72, 19), if (task.State.len > 0) task.State else "queued", tile_tone);

            // 5-stage pipeline strip
            const seg_gap: f32 = 4;
            const seg_w = (card.w - 20 - seg_gap * 4) / 5;
            const pipe_y = card.y + 42;
            for (0..5) |si| {
                const sx = card.x + 10 + ui.scene.number(si) * (seg_w + seg_gap);
                const reached = st_idx >= @as(i32, @intCast(si));
                const active = st_idx == @as(i32, @intCast(si));
                const bar_col = if (is_blocked and si == 2) p.warning else if (st_idx >= 5 or (reached and !active)) p.success else if (active) p.accent else p.surface_raised;
                try c.box(w.rect(sx, pipe_y, seg_w, 4), 2, bar_col);
                const lbl = if (lang == .zh_CN) stages_zh[si] else stages_en[si];
                try c.label(w.rect(sx, pipe_y + 6, seg_w, 16), lbl, 10.5, if (active or reached) p.text else p.text_subtle, true);
            }

            // Detail / Contract / Check summary
            const info_txt = if (task.Detail.len > 0) task.Detail else if (task.Check.len > 0) task.Check else task.Contract;
            try c.labelStyled(w.rect(card.x + 12, card.y + 68, card.w - 24, 20), if (info_txt.len > 0) info_txt else task.Request, .{ .px = 12, .color = p.text_muted });

            // Review findings if any
            var ay = card.y + 94;
            if (findings.len > 0) {
                const verdict_txt = if (linked_review) |rev| rev.Verdict.decision else "";
                const rev_hdr = try std.fmt.allocPrint(c.temp(), "{s} ({d}) {s}", .{ tr(lang, "Review Findings", "审查发现"), findings.len, verdict_txt });
                try c.labelWeight(w.rect(card.x + 12, ay, card.w - 24, 20), rev_hdr, 11.5, .semibold, p.warning, false);
                ay += 22;
                for (findings[0..@min(findings.len, 6)], 0..) |fnd, fi| {
                    const fr = w.rect(card.x + 12, ay, card.w - 24, 22);
                    const loc = try std.fmt.allocPrint(c.temp(), "{s}:{d}", .{ fnd.file, fnd.line });
                    const loc_w = @min(160, ui.scene.number(loc.len) * 6.5 + 14);
                    const fid = w.childId(std.hash.Wyhash.hash(ti, "ws.finding"), fi);
                    const fhit = try c.control(fid, w.rect(fr.x, fr.y, loc_w, 20), fnd.file.len > 0);
                    try c.box(w.rect(fr.x, fr.y, loc_w, 20), 5, if (fhit.hovered) p.accent_surface else p.surface);
                    try c.labelStyled(w.rect(fr.x + 5, fr.y, loc_w - 10, 20), loc, .{ .px = 11, .mono = true, .color = p.accent });
                    if (fhit.clicked and fnd.file.len > 0) {
                        state.sink.emit(.{ .open_file_line = .{ .path = fnd.file, .line = fnd.line } });
                    }
                    try c.label(w.rect(fr.x + loc_w + 8, fr.y, @max(0, fr.w - loc_w - 8), 20), fnd.issue, 11.5, p.text_muted, false);
                    ay += 26;
                }
            }

            // Action strip
            var bx = card.x + 10;
            const act_y = card.bottom() - 34;
            if (std.ascii.eqlIgnoreCase(task.State, "ready") or std.ascii.eqlIgnoreCase(task.State, "reviewing")) {
                if ((try w.button(c, w.childId(std.hash.Wyhash.hash(0, "ws.task.accept"), ti), w.rect(bx, act_y, 82, 26), .{ .variant = .primary, .label = tr(lang, "Accept", "接受") })).clicked)
                    state.sink.emit(.{ .task_accept = task.ID });
                bx += 88;
                if ((try w.button(c, w.childId(std.hash.Wyhash.hash(0, "ws.task.revise"), ti), w.rect(bx, act_y, 108, 26), .{ .variant = .secondary, .label = tr(lang, "Revise", "请求修改") })).clicked)
                    state.sink.emit(.{ .task_request_revision = task.ID });
                bx += 114;
            }
            if (task.WorkerThreadID.len > 0) {
                if ((try w.button(c, w.childId(std.hash.Wyhash.hash(0, "ws.task.worker"), ti), w.rect(bx, act_y, 92, 26), .{ .variant = .subtle, .label = tr(lang, "Worker", "查看执行") })).clicked)
                    state.sink.emit(.{ .task_open_worker = task.WorkerThreadID });
                bx += 98;
            }
            if (!std.ascii.eqlIgnoreCase(task.State, "accepted") and !std.ascii.eqlIgnoreCase(task.State, "cancelled")) {
                if ((try w.button(c, w.childId(std.hash.Wyhash.hash(0, "ws.task.cancel"), ti), w.rect(card.right() - 78, act_y, 68, 26), .{ .variant = .ghost, .label = tr(lang, "Cancel", "取消") })).clicked)
                    state.sink.emit(.{ .task_cancel = task.ID });
            }
        }
        y += card_h + 10;
    }

    const max_scroll = @max(0, (y - start_y) - inner.h);
    if (state.handoffs_scroll > max_scroll) state.handoffs_scroll = max_scroll;
}

pub fn paint(c: *w.UiContext, bounds: w.Rect, state: *WorkspaceState) !void {
    return paintWorkspace(c, bounds, state, false);
}

/// The desktop workbench already painted its rounded right island.
pub fn paintOnGlass(c: *w.UiContext, bounds: w.Rect, state: *WorkspaceState) !void {
    return paintWorkspace(c, bounds, state, true);
}

fn paintWorkspace(c: *w.UiContext, bounds: w.Rect, state: *WorkspaceState, on_glass: bool) !void {
    if (bounds.isEmpty()) return;
    // Keep workspace layout pinned to full docked width during Right Island reveal so inner content never re-wraps.
    var reveal_alpha: f32 = 1.0;
    var layout_w = bounds.w;
    if (on_glass) {
        if (c.state.get(ws_reveal_id)) |rm| {
            if (rm.tween) |tw| {
                const p_val: f32 = @floatCast(tw.value);
                if (p_val < 0.999) {
                    reveal_alpha = std.math.clamp(p_val, 0, 1);
                    if (rm.scalar > bounds.w + 2) {
                        layout_w = @max(bounds.w, rm.scalar - 2);
                    }
                }
            }
        }
    }
    const clip = c.layer.clip;
    c.layer.clip = clip.intersect(bounds);
    defer c.layer.clip = clip;
    try c.scene.pushClip(c.pixels(bounds), 0);
    defer c.scene.popClip() catch unreachable;
    const reveal_first_item = c.scene.items.items.len;
    const reveal_first_clip = c.scene.clips.items.len;
    defer if (reveal_alpha < 0.999) {
        c.scene.applyPoseAndOpacity(reveal_first_item, reveal_first_clip, 0, 0, 1, 1, 0, 0, reveal_alpha);
    };
    if (!on_glass) try ui.glass.paintIslandGlass(c, bounds, 0, .right_island);
    if (state.tab == .terminal) terminal_view.captureTabs(c);
    const nav = w.rect(bounds.x, bounds.y, layout_w, @min(bounds.h, 42));
    const previous_tab = state.tab;
    try navigation(c, nav, state, on_glass);
    try w.divider(c, w.rect(nav.x, nav.bottom(), nav.w, 1), false);
    // Desktop switches the shared VT target when it handles this navigation.
    if (on_glass and state.tab == .terminal and previous_tab != .terminal) return;
    const pane = w.rect(bounds.x, nav.bottom() + 1, layout_w, @max(0, bounds.h - nav.h - 1));
    if (pane.isEmpty()) return;
    state.files.ui_language = state.language;
    state.git.language = state.language;
    state.browser.language = state.language;
    state.terminal.language = state.language;
    switch (state.tab) {
        .files => try files_diff.paintFiles(c, pane, &state.files, state.sink),
        .changes => try files_diff.paintChanges(c, pane, &state.files, state.sink),
        .git_log => try git_github.paintLog(c, pane, &state.git, state.sink),
        .github => try git_github.paintHub(c, pane, &state.git, state.sink),
        .terminal => if (on_glass) {
            state.terminal.hide_header = false;
            try terminal_view.paintOnGlass(c, pane, &state.terminal, state.sink);
        } else try terminal_view.paint(c, pane, &state.terminal, state.sink),
        .browser => try browser_view.paint(c, pane, &state.browser, state.sink),
        .runs => try paintRunsPanel(c, pane, state),
        .handoffs => try paintHandoffsPanel(c, pane, state),
    }
}

/// Widget entry point for hosts that bind state through UiContext.user_data.
pub fn view(c: *w.UiContext, bounds: w.Rect) !void {
    const state: *WorkspaceState = @ptrCast(@alignCast(c.user_data orelse return error.MissingWorkspaceState));
    try paint(c, bounds, state);
}

comptime {
    if (@import("builtin").is_test) _ = @import("workspace_tests.zig");
}
