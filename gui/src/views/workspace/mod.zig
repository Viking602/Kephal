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
const Editor = @import("core").editor_core.EditorCore;

pub const WorkspaceTab = enum { files, changes, git_log, github, terminal, browser, runs, handoffs, subagents };

pub const FileLineTarget = struct { path: []const u8, line: i64, last: i64 = 0 };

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
    /// Open the last closed tab of the session again (Go "browser.reopen_tab").
    reopen_tab,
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
/// Answer of the page file chooser: open the system dialog (choose), or cancel.
pub const BrowserFilePickerReply = struct {
    tab_id: u64,
    picker_id: u64,
    choose: bool,
};
/// Load the site data of a tab (Go "browser.site_data"), after a permission
/// reset when reset_permissions is set ("browser.reset_site_permissions").
pub const BrowserSiteDataRequest = struct {
    tab_id: u64,
    reset_permissions: bool = false,
};
/// Answer of the open page menu (Go "browser.context_menu"): a menu command
/// or "dismiss".
pub const BrowserContextMenuReply = struct {
    tab_id: u64,
    menu_id: u64,
    action: []const u8,
};
pub const BrowserPermissionReply = struct {
    tab_id: u64,
    request_id: u64,
    allow: bool,
    persist: bool = false,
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
    refresh_files,
    delete_file: []const u8,
    reveal_file: []const u8,
    open_external_file: []const u8,
    preview_page: u64,
    open_file_line: FileLineTarget,
    select_change: []const u8,
    save_file: struct { path: []const u8, text: []const u8, digest: []const u8 = "" },
    toggle_diff_split: bool,
    cancel_run: []const u8,
    /// Run a verification command in the worktree of the active session
    /// (Go "run.check").
    run_check: []const u8,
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
    github_reopen_issue: i64,
    github_query: GitHubQuery,
    github_refresh: git_github.HubTab,
    github_detail: git_github.ItemKey,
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
    /// `pane` 0 = the active pane (docs/terminal-panes.md).
    terminal_resize: struct { cols: u16, rows: u16, pane: i32 = 0 },
    terminal_restart,
    terminal_close,
    terminal_open_settings,
    terminal_clear,
    terminal_split_h,
    terminal_split_v,
    terminal_close_pane: []const u8,
    terminal_focus_pane: []const u8,
    /// Divider drag on a split terminal: new share of the left or top child.
    terminal_split_ratio: struct { split: i32, ratio: f32 },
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
    browser_context_menu: BrowserContextMenuReply,
    browser_file_picker: BrowserFilePickerReply,
    browser_site_data: BrowserSiteDataRequest,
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
    // Keep the workspace editor (including unsaved edits and watcher updates)
    // alive behind an explicitly opened local file.
    external_preview: ?files_diff.State = null,
    git: git_github.State,
    terminal: terminal_view.State,
    browser: browser_view.State,
    /// Borrowed daemon snapshots for the Runs/Verification & Handoffs sub-panels.
    runs: []const protocol.Run = &.{},
    verification_checks: []const VerificationCheck = &.{},
    tasks: []const protocol.Task = &.{},
    run_runtime: []const u8 = "",
    /// Command of the Runs panel check bar (Go checkBar).
    check_input: Editor,
    /// A session is selected, so run.check has a target.
    check_session: bool = false,
    /// The active session is a task worker. The task runs its saved check.
    check_task_session: bool = false,
    reviews: []const protocol.Review = &.{},
    launcher_open: bool = false,
    panels: std.ArrayList(DockKey) = .empty,
    dock_scroll: f32 = 0,
    dock_bounds: w.Rect = .{},
    dock_max_scroll: f32 = 0,
    launcher_scroll: f32 = 0,
    last_active: ?DockKey = null,
    page_motion: PageMotion = .{},
    focus_dock: ?u64 = null,
    delegate_task: ?*const fn (?*anyopaque) void = null,
    expanded: bool = false,
    close_requested: bool = false,
    runs_scroll: f32 = 0,
    runs_content_h: f32 = 0,
    handoffs_scroll: f32 = 0,
    handoffs_content_h: f32 = 0,
    subagent_count: usize = 0,
    subagent_running: bool = false,
    paint_subagents: ?*const fn (?*anyopaque, *w.UiContext, w.Rect) anyerror!void = null,

    pub fn init(a: std.mem.Allocator) !WorkspaceState {
        var files = try files_diff.State.init(a);
        errdefer files.deinit();
        var git = try git_github.State.init(a);
        errdefer git.deinit();
        var terminal = try terminal_view.State.init(a);
        errdefer terminal.deinit();
        var check_input = try Editor.init(a, .{ .multiline = false });
        errdefer check_input.deinit();
        return .{ .files = files, .git = git, .terminal = terminal, .browser = try browser_view.State.init(a), .check_input = check_input };
    }

    pub fn closeExternalPreview(self: *WorkspaceState) void {
        if (self.external_preview) |*preview| preview.deinit();
        self.external_preview = null;
    }

    /// Release workspace textures while the UI renderer is still alive.
    pub fn deinit(self: *WorkspaceState) void {
        self.closeExternalPreview();
        self.panels.deinit(self.files.allocator);
        self.browser.deinit();
        self.check_input.deinit();
        self.terminal.deinit();
        self.git.deinit();
        self.files.deinit();
        self.* = undefined;
    }

    /// Call before UiContext.platformEvent for a visible workspace. The
    /// browser consumes native key releases and full-fidelity mouse events.
    pub fn forwardNative(self: *WorkspaceState, c: *w.UiContext, event: @import("ui").platform.Event) bool {
        if (event == .scroll and event.scroll.dx != 0 and c.layout.focus_trap == null) {
            const scroll = event.scroll;
            if (self.dock_bounds.contains(.{ .x = ui.scene.number(scroll.at.x) / c.scale, .y = ui.scene.number(scroll.at.y) / c.scale })) {
                const offset = std.math.clamp(self.dock_scroll + scroll.dx * 40, 0, self.dock_max_scroll);
                if (offset != self.dock_scroll) {
                    self.dock_scroll = offset;
                    c.requestFrame();
                }
                return true;
            }
        }
        return !self.launcher_open and self.tab == .browser and self.browser.forwardNative(c, event, self.sink);
    }
};

pub const tabs_id = std.hash.Wyhash.hash(0, "workspace.navigation");
pub const launcher_id = std.hash.Wyhash.hash(0, "workspace.launcher");
pub const launcher_menu_id = std.hash.Wyhash.hash(0, "workspace.launcher.menu");
pub const expand_id = std.hash.Wyhash.hash(0, "workspace.expand");
pub const close_id = std.hash.Wyhash.hash(0, "workspace.close");
const ws_reveal_id = std.hash.Wyhash.hash(0x776f726b, "ws.reveal");
const ws_chrome_id = std.hash.Wyhash.hash(0x776f726b, "ws.chrome");

const DockKey = struct { tab: WorkspaceTab, browser_id: u64 = 0, issues: bool = false };
const PageMotion = struct {
    page: ?DockKey = null,
    rank: u8 = 0,
    since: f64 = 0,
    direction: f32 = 0,
    active: bool = false,

    fn apply(m: *PageMotion, c: *w.UiContext, s: *WorkspaceState, first: usize, clips: usize) void {
        const page = activePanel(s);
        const rank: u8 = if (s.launcher_open) 10 else switch (page.tab) {
            .files => 0,
            .changes => 1,
            .runs => 2,
            .handoffs => 3,
            .subagents => 4,
            .browser => 5,
            .github => if (page.issues) @as(u8, 7) else 6,
            .terminal => 8,
            .git_log => 9,
        };
        const same_page = if (m.page) |old| (std.meta.eql(old, page) or (old.tab == .browser and page.tab == .browser and old.browser_id == 0)) else false;
        if (m.rank != rank or !same_page) {
            m.active = m.page != null;
            m.direction = if (rank < m.rank) -1 else 1;
            m.since = c.now;
        }
        m.page = page;
        m.rank = rank;
        if (!m.active) return;
        const t = if (c.paused() or c.instant_transition) 1 else std.math.clamp((c.now - m.since) / 0.210, 0, 1);
        if (t >= 1) {
            m.active = false;
            return;
        }
        const k: f32 = @floatCast(@import("core").motion.Easing.sample(.easeOutCubic, t));
        c.scene.applyPoseAndOpacity(first, clips, m.direction * (1 - k) * 16 * c.scale, 0, 1, 1, 0, 0, 0.2 + 0.8 * k);
        c.animate();
    }
};
const Entry = struct { key: DockKey, short: []const u8, zh_short: []const u8, en: []const u8, zh: []const u8, desc: []const u8, zh_desc: []const u8, icon: w.IconId };
const entries = [_]Entry{
    .{ .key = .{ .tab = .files }, .short = "Files", .zh_short = "文件", .en = "File explorer", .zh = "文件浏览器", .desc = "Browse files, edit code, and preview Markdown", .zh_desc = "浏览文件、编辑代码和预览 Markdown", .icon = .folder },
    .{ .key = .{ .tab = .changes }, .short = "Changes", .zh_short = "变更", .en = "Review & diff", .zh = "审查与差异", .desc = "Inspect working tree diffs and review changes", .zh_desc = "查看工作区差异并审查变更", .icon = .file_diff },
    .{ .key = .{ .tab = .github }, .short = "PR", .zh_short = "PR", .en = "Pull Requests", .zh = "拉取请求", .desc = "Review PRs, replies, CI monitor & repair, and merge", .zh_desc = "审查、回复与合并拉取请求", .icon = .git_pr },
    .{ .key = .{ .tab = .github, .issues = true }, .short = "Issues", .zh_short = "议题", .en = "Issues", .zh = "议题", .desc = "Browse, reply to, and dispatch GitHub Issues to Agent", .zh_desc = "查看、回复或委派 GitHub 议题", .icon = .circle_alert },
    .{ .key = .{ .tab = .browser }, .short = "Browser", .zh_short = "浏览器", .en = "Browser", .zh = "浏览器", .desc = "Preview local dev servers and web pages", .zh_desc = "预览本地开发服务和网页", .icon = .globe },
    .{ .key = .{ .tab = .runs }, .short = "Runs", .zh_short = "运行", .en = "Background runs", .zh = "后台运行", .desc = "Inspect agent turns and verification checks", .zh_desc = "查看智能体回合与验证检查", .icon = .activity },
    .{ .key = .{ .tab = .handoffs }, .short = "Handoffs", .zh_short = "移交", .en = "Handoffs", .zh = "任务移交", .desc = "Inspect delegated tasks and handoffs", .zh_desc = "查看委派的任务与移交", .icon = .git_fork },
    .{ .key = .{ .tab = .subagents }, .short = "Subagents", .zh_short = "子智能体", .en = "Subagents", .zh = "子智能体", .desc = "Inspect and chat with delegated subagents", .zh_desc = "查看并与委派的子智能体对话", .icon = .sparkles },
    .{ .key = .{ .tab = .terminal }, .short = "Terminal", .zh_short = "终端", .en = "Terminal", .zh = "终端", .desc = "Open integrated session terminal in right panel", .zh_desc = "打开内置会话终端", .icon = .terminal },
    .{ .key = .{ .tab = .git_log }, .short = "Git log", .zh_short = "Git 记录", .en = "Git log", .zh = "Git 记录", .desc = "Inspect branches and commit history", .zh_desc = "查看分支与提交历史", .icon = .git_branch },
};
fn activePanel(s: *WorkspaceState) DockKey {
    return .{ .tab = s.tab, .browser_id = if (s.tab == .browser) s.browser.active().snapshot.tab_id else 0, .issues = s.tab == .github and s.git.hub_tab == .issues };
}
fn ensurePanel(s: *WorkspaceState, key: DockKey) !void {
    for (s.panels.items) |item| if (std.meta.eql(item, key)) return;
    try s.panels.append(s.files.allocator, key);
}
fn selectPanel(c: *w.UiContext, s: *WorkspaceState, key: DockKey) void {
    s.tab = key.tab;
    s.launcher_open = false;
    if (key.tab == .browser) {
        if (key.browser_id != 0) {
            s.browser.select(c, key.browser_id, s.sink);
        } else if (s.browser.tabs.len != 0) {
            // The first empty panel already acts as a new tab. Create its
            // engine tab on navigation so a fast shortcut cannot open two.
            s.sink.emit(.browser_new_tab);
        }
    }
    if (key.tab == .github) {
        const target: git_github.HubTab = if (key.issues) .issues else .pull_requests;
        if (target != s.git.hub_tab) {
            s.git.clearPRLink();
            s.git.selected_item = null;
            s.git.parent_issue = null;
            s.git.clearSnippets();
            s.git.detail_load = .{};
            if (target == .issues and s.git.hub_state == .merged) s.git.hub_state = .open;
            s.git.hub_tab = target;
            s.git.hub_list.scrollTo(0);
            if (!s.git.listLoad(target).fresh(c.now, s.git.hub_state)) s.sink.emit(.{ .github_refresh = target });
        }
    }
    c.requestFrame();
}
const DockIndicator = struct {
    text: []const u8 = "",
    dot: ?w.Color = null,
    width: f32 = 0,
    fn make(c: *w.UiContext, s: *const WorkspaceState, key: DockKey, launcher: bool) !DockIndicator {
        const n = switch (key.tab) {
            .changes => if (s.files.changes.len > 0) s.files.changes.len else s.files.diff.counts.len,
            .handoffs => s.tasks.len,
            .subagents => s.subagent_count,
            .github => if (key.issues) s.git.issues.len else if (launcher) s.git.pull_requests.len else 0,
            else => 0,
        };
        if (n > 0) {
            const text = try std.fmt.allocPrint(c.temp(), "{d}", .{n});
            const size = try c.text.measure(text, .{ .px = 10.5 * c.scale, .mono = true, .weight = if (launcher) .medium else .regular }, 0);
            return .{ .text = text, .width = size.width / c.scale + if (launcher) @as(f32, 11) else 0 };
        }
        if (key.tab == .subagents and s.subagent_running) return .{ .dot = c.palette.run_accent, .width = 5 };
        if (!launcher and key.tab == .terminal and s.terminal.terminal != null and !s.terminal.exited) return .{ .dot = c.palette.success, .width = 5 };
        if (!launcher and key.tab == .github and !key.issues) {
            const status = blk: {
                if (s.git.pr_detail) |pr| if (pr.CheckSummary.len > 0) break :blk pr.CheckSummary;
                for (s.git.pull_requests) |pr| if (pr.is_current_branch and pr.check_summary.len > 0) break :blk pr.check_summary;
                break :blk "";
            };
            const has_branch_pr = for (s.git.pull_requests) |pr| {
                if (pr.is_current_branch) break true;
            } else false;
            const col = if (std.mem.eql(u8, status, "fail")) c.palette.danger else if (std.mem.eql(u8, status, "pending")) c.palette.warning else if (std.mem.eql(u8, status, "pass")) c.palette.success else if ((status.len > 0 and !std.mem.eql(u8, status, "none")) or s.git.watched_prs.count() != 0 or has_branch_pr) c.palette.accent else return .{};
            return .{ .dot = col, .width = 5 };
        }
        return .{};
    }
    fn paint(b: DockIndicator, c: *w.UiContext, x: f32, cy: f32, launcher: bool) !void {
        if (b.dot) |ink| return c.box(w.rect(x, cy - 2.5, 5, 5), 2.5, ink);
        if (b.text.len == 0) return;
        const r = w.rect(x, cy - 7.5, b.width, 15);
        if (launcher) try c.box(r, 7.5, ui.theme.withAlpha(c.palette.accent_surface, 0.85));
        try c.labelStyled(r, b.text, .{ .px = 10.5, .mono = true, .weight = if (launcher) .medium else .regular, .align_x = .center, .color = if (launcher) c.palette.accent else c.palette.text_subtle });
    }
};
fn paintLauncher(c: *w.UiContext, r: w.Rect, s: *WorkspaceState) !void {
    const clip = c.layer.clip;
    c.layer.clip = clip.intersect(r);
    defer c.layer.clip = clip;
    try c.scene.pushClip(c.pixels(r), 0);
    defer c.scene.popClip() catch unreachable;
    const width = @min(440, @max(0, r.w - 52));
    const x = r.x + (r.w - width) / 2;
    const wheel = c.layer.wheel;
    c.layer.wheel = launcher_menu_id;
    defer c.layer.wheel = wheel;
    try c.region(launcher_menu_id, r, false, .default);
    var description = try c.text.layoutLines(c.temp(), tr(s.language, "Work alongside your main thread — inspect files, review PRs, track issues, or preview pages.", "浏览文件、审查 PR、跟踪议题或预览网页。"), .{ .px = 12.5 * c.scale }, @max(1, (width - 12) * c.scale), .word, false);
    defer description.deinit();
    description.line_height = 18.75 * c.scale;
    const launcher_max = @max(0, (76 - 42) + 76 + 18.75 * ui.scene.number(description.lines.items.len) + entries.len * 54 + 36 - r.h);
    const lres = try c.smoothScroll(launcher_menu_id, &s.launcher_scroll, launcher_max, .{});
    var y = r.y + (76 - 42) - lres.snapped;
    try c.labelWeight(w.rect(x + 6, y, width - 12, 16), tr(s.language, "Right panel", "右侧面板"), 11.5, w.numericWeight(540), c.palette.text_subtle, false);
    var heading = try c.text.layoutLines(c.temp(), tr(s.language, "Add panel", "添加面板"), .{ .px = 21 * c.scale, .weight = w.numericWeight(650) }, (width - 12) * c.scale, .none, true);
    defer heading.deinit();
    var previous_cluster: ?usize = null;
    var tracking: f32 = 0;
    for (heading.cells.items) |*cell| {
        if (previous_cluster != null and previous_cluster != cell.start) tracking -= 0.35 * c.scale;
        cell.x += tracking;
        previous_cluster = cell.start;
    }
    try heading.emitGlyphs(c.scene, (x + 6) * c.scale, (y + 21 + 14) * c.scale - heading.line_height / 2, c.palette.text);
    try description.emitGlyphs(c.scene, (x + 6) * c.scale, (y + 54) * c.scale, c.palette.text_muted);
    y += 54 + 18.75 * ui.scene.number(description.lines.items.len) + 22;
    for (c.events.items) |event| if (event.input == .key and !event.input.key.mods.primary() and !event.input.key.mods.alt and c.layout.focus_trap == null) {
        const index: usize = switch (@backingInt(event.input.key.code)) {
            'F' => 0,
            'D' => 1,
            'P' => 2,
            'I' => 3,
            'B' => 4,
            'R' => 5,
            'H' => 6,
            'S' => 7,
            'T' => 8,
            else => continue,
        };
        selectPanel(c, s, entries[index].key);
        return;
    };
    var hover_rect: ?w.Rect = null;
    for (0..entries.len) |index| {
        const id = w.childId(launcher_menu_id, index);
        const row = w.rect(x, y + ui.scene.number(index) * 54, width, 54);
        if ((c.hovered == id or (c.focus_visible and c.layout.focused == id)) and !row.intersect(r).isEmpty()) {
            hover_rect = w.rect(0, ui.scene.number(index) * 54, width, 54);
            break;
        }
    }
    const highlight = try c.slidingHighlight(w.childId(launcher_menu_id, 99), hover_rect, c.focus_visible);
    if (highlight.alpha > 0) {
        const hl_r = w.rect(x + highlight.r.x, y + highlight.r.y, highlight.r.w, highlight.r.h);
        try ui.glass.paintGlassRowHighlight(c, hl_r, 11, 0, highlight.alpha);
    }
    for (entries, 0..) |entry, i| {
        const row = w.rect(x, y, width, 54);
        y += 54;
        if (row.intersect(r).isEmpty()) continue;
        const hit = try c.control(w.childId(launcher_menu_id, i), row, true);
        const open = for (s.panels.items) |panel| {
            if (panel.tab == entry.key.tab and panel.issues == entry.key.issues) break true;
        } else false;
        const tail = row.right() - 12;
        try c.icon(.chevron_right, w.rect(tail - 12.5, row.y + 20.75, 12.5, 12.5), c.palette.text_subtle);
        if (i < 9) {
            const hint = w.rect(tail - 47.5, row.y + 16, 22, 22);
            try c.border(hint, 6, ui.theme.withAlpha(c.palette.surface, 0.55), ui.theme.withAlpha(ui.glass.liquidGlassBorder(c.palette), 0.75), 1);
            try c.labelStyled(hint, "FDPIBRHST"[i..][0..1], .{ .px = 10.5, .weight = .medium, .mono = true, .align_x = .center, .color = c.palette.text_muted });
        }
        try c.icon(entry.icon, w.rect(x + 15, row.y + 19, 16, 16), if (hit.hovered) c.palette.accent else if (open) c.palette.text else c.palette.icon_muted);
        const title = tr(s.language, entry.en, entry.zh);
        const text_w = @max(0, width - 119);
        try c.labelStyled(w.rect(x + 47, row.y + 9, text_w, row.h - 35), title, .{ .px = 13.5, .weight = w.numericWeight(560), .color = c.palette.text, .ellipsis = true });
        const badge = try DockIndicator.make(c, s, entry.key, true);
        if (open or badge.width > 0) {
            var after = (try c.text.measure(title, .{ .px = 13.5 * c.scale, .weight = w.numericWeight(560) }, 0)).width / c.scale + 6;
            if (open and after + 5.5 <= text_w) {
                try c.box(w.rect(x + 47 + after, row.y + 15.75, 5.5, 5.5), 3, c.palette.accent);
                after += 11.5;
            }
            if (after + badge.width <= text_w) try badge.paint(c, x + 47 + after, row.y + 18.5, true);
        }
        try c.labelStyled(w.rect(x + 47, row.y + 29, text_w, 16), tr(s.language, entry.desc, entry.zh_desc), .{ .px = 11.5, .color = c.palette.text_subtle, .ellipsis = true });
        if (hit.clicked) selectPanel(c, s, entry.key);
    }
}

fn dockTabId(key: DockKey) u64 {
    return if (key.browser_id != 0) browser_view.tabId(key.browser_id) else w.childId(tabs_id, if (key.issues) 16 else @as(usize, @backingInt(key.tab)));
}
fn dockTrack(c: *w.UiContext, track: w.Rect, s: *WorkspaceState) !f32 {
    const selected = activePanel(s);
    var i: usize = 0;
    while (i < s.panels.items.len) {
        const key = s.panels.items[i];
        if (key.tab == .browser and key.browser_id == 0 and s.browser.tabs.len != 0) {
            s.panels.items[i].browser_id = s.browser.tabs[0].snapshot.tab_id;
            i += 1;
        } else if (key.tab == .browser and key.browser_id != 0 and s.browser.record(key.browser_id) == null) {
            _ = s.panels.orderedRemove(i);
        } else i += 1;
    }
    if (!s.launcher_open and s.tab != .git_log) try ensurePanel(s, selected);
    for (s.browser.tabs) |tab| try ensurePanel(s, .{ .tab = .browser, .browser_id = tab.snapshot.tab_id });
    // Pinning reorders browser slots while preserving neighboring tool panels.
    if (s.browser.tabs.len > 1) {
        var browsers: std.ArrayList(DockKey) = .empty;
        for ([_]bool{ true, false }) |pinned| for (s.panels.items) |key| {
            if (key.browser_id != 0) if (s.browser.record(key.browser_id)) |tab| {
                if (tab.pinned == pinned) try browsers.append(c.temp(), key);
            };
        };
        var n: usize = 0;
        for (s.panels.items) |*key| if (key.browser_id != 0) {
            key.* = browsers.items[n];
            n += 1;
        };
    }
    const clip = c.layer.clip;
    const wheel = c.layer.wheel;
    defer {
        c.layer.clip = clip;
        c.layer.wheel = wheel;
    }
    var pos: f32 = 0;
    var close: ?usize = null;
    const previous = s.last_active;
    s.last_active = selected;
    const TabLayout = struct { entry: Entry, label: []const u8, width: f32, label_w: f32, badge: DockIndicator };
    const measured_tabs = try c.temp().alloc(TabLayout, s.panels.items.len);
    for (s.panels.items, measured_tabs) |key, *tab_layout| {
        const entry = for (entries) |entry| {
            if (entry.key.tab == key.tab and entry.key.issues == key.issues) break entry;
        } else unreachable;
        const browser = if (key.tab == .browser) s.browser.record(key.browser_id) else null;
        const label = if (key.tab == .browser) blk: {
            if (browser) |tab| if (!browser_view.isNewTabUrl(tab.snapshot.url) and tab.snapshot.title.len != 0) break :blk tab.snapshot.title;
            break :blk tr(s.language, "New tab", "新标签页");
        } else tr(s.language, entry.short, entry.zh_short);
        const measured = (try c.text.measure(label, .{ .px = 12 * c.scale, .weight = w.numericWeight(580) }, 0)).width / c.scale;
        const pin_w: f32 = if (browser != null and browser.?.pinned) 16 else 0;
        const label_w = if (browser != null) @min(128, measured) else measured;
        const badge = try DockIndicator.make(c, s, key, false);
        const width = 9 + 12.5 + 6 + pin_w + label_w + if (badge.width > 0) badge.width + 6 + 3 + 20 + 4 else 4 + 20 + 4;
        tab_layout.* = .{ .entry = entry, .label = label, .width = width, .label_w = label_w, .badge = badge };
        if (!s.launcher_open and std.meta.eql(key, selected) and (previous == null or !std.meta.eql(previous.?, selected))) {
            s.dock_scroll = std.math.clamp(s.dock_scroll, @max(0, pos + width - track.w), @max(pos, pos + width - track.w));
        }
        pos += width + 4;
    }
    s.dock_max_scroll = @max(0, pos - 4 - track.w);
    const shadow_pad: f32 = if (s.dock_max_scroll <= 0.5) 5 else 0;
    const clip_rect = w.rect(track.x - shadow_pad, track.y, track.w + shadow_pad * 2, track.h);
    c.layer.clip = clip.intersect(clip_rect);
    c.layer.wheel = tabs_id;
    try c.region(tabs_id, track, false, .default);
    try c.scene.pushClip(c.pixels(clip_rect), 0);
    defer c.scene.popClip() catch unreachable;
    s.dock_bounds = track.intersect(c.layer.clip);
    _ = try c.smoothScroll(tabs_id, &s.dock_scroll, s.dock_max_scroll, .{});
    const tab_h: f32 = 28;
    const tab_y_off = @floor((track.h - tab_h) * 0.5);
    const tab_rad: f32 = 9;
    pos = 0;
    const track_first = c.scene.items.items.len;
    for (s.panels.items, measured_tabs, 0..) |key, layout, index| {
        const active = !s.launcher_open and std.meta.eql(key, selected);
        const tile = w.rect(track.x + pos - s.dock_scroll, track.y + tab_y_off, layout.width, tab_h);
        pos += layout.width + 4;
        const browser = if (key.tab == .browser) s.browser.record(key.browser_id) else null;
        const id = dockTabId(key);
        const hit = try c.control(id, tile.inset(.{ .right = 24 }), true);
        if (s.focus_dock == id and c.layout.setFocus(id)) s.focus_dock = null;
        if (hit.clicked) selectPanel(c, s, key);
        for (c.events.items) |ev| if (ev.target == id and ev.input == .key) {
            const next = switch (ev.input.key.code) {
                .left => (index + s.panels.items.len - 1) % s.panels.items.len,
                .right => (index + 1) % s.panels.items.len,
                else => continue,
            };
            s.focus_dock = dockTabId(s.panels.items[next]);
            selectPanel(c, s, s.panels.items[next]);
        };
        if (tile.intersect(clip_rect).isEmpty()) continue;
        if (!active and hit.hovered) try ui.glass.paintGlassRowHighlight(c, tile, tab_rad, 0, 1);
        if (c.focus_visible and hit.focused) try c.border(tile, tab_rad, .{ 0, 0, 0, 0 }, c.palette.focus, 1.25);
        if (browser != null and hit.hovered and layout.label.len > 0) {
            const elapsed = c.now - c.hover_since;
            if (elapsed >= 0.5) try w.tooltip(c, tile, layout.label) else c.scheduleWake(0.5 - elapsed);
        }
        const icon = w.rect(tile.x + 9, tile.y + (tab_h - 12.5) * 0.5, 12.5, 12.5);
        if (browser) |record|
            try browser_view.paintFavicon(c, &s.browser, record, icon)
        else if (key.tab == .subagents and s.subagent_running)
            try ui.kubai_motion.paintIcon(c, .kephal_spin, w.rect(tile.x + 7.5, tile.y + (tab_h - 15.5) * 0.5, 15.5, 15.5), c.workbench_time, ui.kubai_motion.resolveKephalSpinColors(c.palette), 1.0, !c.paused())
        else
            try c.icon(layout.entry.icon, icon, if (active) c.palette.accent else c.palette.icon_muted);
        const pin_w: f32 = if (browser != null and browser.?.pinned) 16 else 0;
        if (pin_w != 0) try c.icon(.pin, w.rect(icon.right() + 6, tile.y + 9, 10, 10), c.palette.icon_muted);
        const title_x = icon.right() + 6 + pin_w;
        try c.labelStyled(w.rect(title_x, tile.y, layout.label_w + 1.5, tab_h), layout.label, .{
            .px = 12,
            .weight = if (active) w.numericWeight(580) else w.numericWeight(500),
            .color = if (active or hit.hovered) c.palette.text else c.palette.text_muted,
        });
        try layout.badge.paint(c, title_x + layout.label_w + 6, tile.y + tab_h * 0.5, false);
        const cr = w.rect(tile.right() - 24, tile.y + 4, 20, 20);
        const ch = try c.control(if (browser != null) browser_view.closeId(key.browser_id) else w.childId(id, 99), cr, true);
        if (ch.hovered) try c.box(cr, 5, ui.glass.glassHoverBg(c.palette));
        if (active or hit.hovered or ch.hovered) try c.icon(.x, cr.inset(.all(5)), if (ch.hovered) c.palette.text else c.palette.text_subtle);
        if (ch.clicked) close = index;
    }
    if (!s.launcher_open) {
        const cur_sel = activePanel(s);
        var tab_x: f32 = 0;
        for (s.panels.items, measured_tabs) |key, layout| {
            if (std.meta.eql(key, cur_sel)) {
                var pill = try c.elasticPillFor(std.hash.Wyhash.hash(0, "ws.dock.pill"), dockTabId(cur_sel), w.rect(tab_x, tab_y_off, layout.width, tab_h), true, 0.08, c.focus_visible);
                pill.x += track.x - s.dock_scroll;
                pill.y += track.y;
                if (!pill.intersect(clip_rect).isEmpty()) {
                    const before_pill = c.scene.items.items.len;
                    try ui.glass.paintLiquidActivePill(c, pill, tab_rad, 1);
                    const slice = c.scene.items.items[track_first..];
                    std.mem.rotate(@TypeOf(slice[0]), slice, before_pill - track_first);
                }
                break;
            }
            tab_x += layout.width + 4;
        }
    }
    if (close) |idx| {
        const key = s.panels.orderedRemove(idx);
        if (key.browser_id != 0) s.sink.emit(.{ .browser_close_tab = key.browser_id });
        if (key.tab == .terminal) s.sink.emit(.terminal_close);
        if (std.meta.eql(key, selected)) {
            if (s.panels.items.len != 0) selectPanel(c, s, s.panels.items[@min(idx, s.panels.items.len - 1)]) else s.launcher_open = true;
        }
        c.requestFrame();
    }
    return std.math.clamp(pos - 4, 0, track.w);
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
    const btn_gap: f32 = 6;
    const btn_y = r.y + (r.h - btn_sz) / 2;
    const show_chrome = r.w >= 200;
    const show_launcher = r.w >= 140;
    const chrome_w: f32 = if (show_chrome) btn_sz * 2 + btn_gap + 6 else 0;
    const launcher_w: f32 = if (show_launcher) btn_sz + 6 else 0;
    const strip_x = r.x + pad_x;
    const strip_w = @max(0, r.w - pad_x * 2 - chrome_w - launcher_w);
    const occupied = try dockTrack(c, w.rect(strip_x, r.y, strip_w, r.h), state);
    if (show_launcher) {
        const anchor = w.rect(strip_x + occupied + 6, btn_y, btn_sz, btn_sz);
        const btn = try dockIconButton(
            c,
            launcher_id,
            anchor,
            .plus,
            state.launcher_open,
            tr(state.language, "Open panel", "打开面板"),
        );
        if (btn.clicked and (!state.launcher_open or state.panels.items.len > 0)) {
            state.launcher_open = !state.launcher_open;
            c.requestFrame();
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
            if (state.tab == .terminal) state.sink.emit(.terminal_close);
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

// Go formats the run's RFC 3339 instant in the operating system's local zone.
const LocalCalendar = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    day: c_int,
    month: c_int,
    year: c_int,
    weekday: c_int,
    yearday: c_int,
    dst: c_int,
    offset: c_long,
    zone: ?[*:0]const u8,
    extern "c" fn _localtime64_s(out: *LocalCalendar, stamp: *const i64) c_int;
    extern "c" fn localtime_r(stamp: *const std.c.time_t, out: *LocalCalendar) ?*LocalCalendar;
};
fn runClock(stamp: []const u8, buf: *[5]u8) []const u8 {
    if (stamp.len < 19 or stamp[4] != '-' or stamp[7] != '-' or stamp[10] != 'T' or stamp[13] != ':' or stamp[16] != ':') return stamp;
    const fallback = stamp[11..16];
    const instant = (@import("app").time.parse(stamp, .{ .allow_leap_second = true }) orelse return fallback).seconds;
    var t: LocalCalendar = undefined;
    if (@import("builtin").os.tag == .windows) {
        if (LocalCalendar._localtime64_s(&t, &instant) != 0) return fallback;
    } else {
        const raw = std.math.cast(std.c.time_t, instant) orelse return fallback;
        _ = LocalCalendar.localtime_r(&raw, &t) orelse return fallback;
    }
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ @as(u8, @intCast(t.hour)), @as(u8, @intCast(t.min)) }) catch fallback;
}
test "run clocks normalize offsets across midnight before applying the local time zone" {
    _ = files_diff;
    var a: [5]u8 = undefined;
    var b: [5]u8 = undefined;
    try std.testing.expectEqualStrings(runClock("2026-12-09T23:45:35Z", &a), runClock("2026-12-10T05:15:35.501+05:30", &b));
}

test "PR links stay in the sidebar before the list loads and Back opens the list" {
    const t = std.testing;
    const Test = struct {
        state: WorkspaceState,
        refresh: usize = 0,
        fn dispatch(ctx: ?*anyopaque, action: WorkspaceAction) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (action == .github_refresh and action.github_refresh == .pull_requests) self.refresh += 1;
        }
        fn draw(c: *w.UiContext, area: w.Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            try git_github.paintHub(c, area, &self.state.git, .{ .context = self, .dispatch = dispatch });
        }
    };
    var fixture = Test{ .state = try WorkspaceState.init(t.allocator) };
    defer fixture.state.deinit();
    const git = &fixture.state.git;
    git.selected_item = .{ .kind = .pull_requests, .number = 70 };
    git.pending_pr_link = try t.allocator.dupe(u8, "https://github.com/Viking602/Kephal/pull/70");
    git.detail_load.status = .loading;
    const tester = try ui.tester.Tester.init(t.allocator, 520, 700, false);
    defer tester.deinit();
    tester.setView(Test.draw, &fixture);
    try tester.frame();
    try t.expect(git.selected_item != null);
    git.clearPRLink();
    git.detail_load.status = .ready;
    git.pr_detail = .{ .Number = 70, .Title = "Target", .Body = "Review", .State = "OPEN" };
    tester.ctx.requestFrame();
    try tester.frame();
    try t.expect(git.selected_item != null and git.detail_height > 0);
    try tester.click(20, 20);
    try tester.frame();
    try t.expect(git.selected_item == null);
    try t.expectEqual(1, fixture.refresh);
}

test "browser shortcut opens one tab from the launcher and reuses an existing blank tab" {
    const t = std.testing;
    const Actions = struct {
        opens: usize = 0,
        navigated: u64 = 0,
        fn dispatch(ctx: ?*anyopaque, action: WorkspaceAction) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (action) {
                .browser_new_tab => self.opens += 1,
                .browser_command => |cmd| if (cmd.command == .open_link_new_tab) {
                    self.opens += 1;
                },
                .browser_navigate => |nav| if (std.mem.eql(u8, nav.url, "https://www.google.com")) {
                    self.navigated = nav.tab_id;
                },
                else => {},
            }
        }
        fn draw(c: *w.UiContext, area: w.Rect) !void {
            try paint(c, area, @ptrCast(@alignCast(c.user_data.?)));
        }
    };
    var state = try WorkspaceState.init(t.allocator);
    defer state.deinit();
    var actions: Actions = .{};
    state.sink = .{ .context = &actions, .dispatch = Actions.dispatch };
    const tester = try ui.tester.Tester.init(t.allocator, 520, 700, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    tester.setView(Actions.draw, &state);
    selectPanel(tester.ctx, &state, .{ .tab = .browser });
    try t.expectEqual(0, actions.opens);
    for (0..2) |i| {
        if (i == 1) state.browser.tabs = &.{.{ .snapshot = .{ .tab_id = 7, .url = "about:blank" } }};
        try tester.frame();
        const page = state.browser.viewport;
        try tester.click(page.x + page.w / 2 + 72, page.y + page.h / 2 + 55);
        try tester.frame();
        try t.expectEqual(1, actions.opens);
    }
    try t.expectEqual(7, actions.navigated);
}

test "subagents panel tab has unique dock ID, appears in Add Panel launcher, and invokes host renderer" {
    const t = std.testing;
    // Ensure .subagents tab ID never collides with Issues or any other dock tab.
    try t.expect(dockTabId(.{ .tab = .subagents }) != dockTabId(.{ .tab = .github, .issues = true }));
    for (entries) |entry| {
        if (entry.key.tab != .subagents) {
            try t.expect(dockTabId(.{ .tab = .subagents }) != dockTabId(entry.key));
        }
    }

    const Hook = struct {
        called: bool = false,
        got_rect: w.Rect = .{},
        fn paintSub(ctx: ?*anyopaque, _: *w.UiContext, r: w.Rect) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.called = true;
            self.got_rect = r;
        }
    };
    const View = struct {
        state: *WorkspaceState,
        fn draw(c: *w.UiContext, area: w.Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            try paint(c, area, self.state);
        }
    };

    var ws = try WorkspaceState.init(t.allocator);
    defer ws.deinit();
    var hook: Hook = .{};
    ws.sink.context = &hook;
    ws.paint_subagents = Hook.paintSub;
    ws.subagent_count = 2;
    ws.subagent_running = true;
    ws.launcher_open = true;

    const tester = try ui.tester.Tester.init(t.allocator, 460, 700, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    var v: View = .{ .state = &ws };
    tester.setView(View.draw, &v);
    try tester.frame();

    // Pressing 'S' in Add Panel launcher switches directly to .subagents and invokes paint_subagents.
    try tester.keyDown(@fromBackingInt('S'), .{});
    try tester.frame();
    try t.expectEqual(WorkspaceTab.subagents, ws.tab);
    try t.expect(!ws.launcher_open);
    try tester.frame();
    try t.expect(hook.called);
    try t.expect(hook.got_rect.w > 300 and hook.got_rect.h > 500);
}

fn paintRunsPanel(c: *w.UiContext, r: w.Rect, state: *WorkspaceState) !void {
    const p = c.palette;
    const lang = state.language;
    const bar_h: f32 = 48;
    try paintCheckBar(c, w.rect(r.x, r.y, r.w, @min(bar_h, r.h)), state);
    const body = w.rect(r.x, r.y + bar_h, r.w, @max(0, r.h - bar_h));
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
    const inner = body.inset(.symmetric(12, 10));
    const max_opt: ?f32 = if (state.runs_content_h > 0) @max(0, state.runs_content_h - inner.h) else null;
    const rres = try c.smoothScroll(scroll_id, &state.runs_scroll, max_opt, .{});
    const painted_scroll = rres.snapped;
    try c.scene.pushClip(c.pixels(body), 0);
    defer c.scene.popClip() catch unreachable;
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;

    var y = inner.y - painted_scroll;
    const start_y = y;

    if (state.runs.len == 0) {
        try c.label(w.rect(inner.x + 4, y, inner.w - 8, 22), tr(lang, "No recent runs.", "暂无运行记录。"), 12, p.text_muted, false);
        y += 28;
    } else {
        for (state.runs, 0..) |run, idx| {
            const queued = std.ascii.eqlIgnoreCase(run.State, "queued");
            var detail = try c.text.layoutLines(c.temp(), run.Detail, .{ .px = 12 * c.scale }, @max(1, (inner.w - 24) * c.scale), .word, false);
            defer detail.deinit();
            detail.line_height = 17.4 * c.scale;
            const detail_h: f32 = if (run.Detail.len > 0) 6 + 17.4 * ui.scene.number(detail.lines.items.len) else 0;
            const card = w.rect(inner.x, y, inner.w, 62 + detail_h + (if (queued) @as(f32, 30) else 0));
            y += card.h + 8;
            if (card.intersect(body).isEmpty()) continue;
            try c.border(card, 10, ui.glass.glassCardFill(p), ui.glass.glassCardBorder(p), 1);
            const name = if (std.mem.eql(u8, run.Kind, "check")) tr(lang, "Verification command", "验证命令") else if (std.mem.eql(u8, run.Kind, "browser")) tr(lang, "Browser check", "浏览器检查") else if (std.mem.eql(u8, run.Kind, "review")) tr(lang, "Claude review", "Claude 审查") else tr(lang, "Agent turn", "智能体回合");
            const icon = w.rect(card.x + 12, card.y + 12, 14, 14);
            if (std.mem.eql(u8, run.Kind, "check")) try c.icon(.terminal, icon, p.icon_muted) else if (std.mem.eql(u8, run.Kind, "browser")) try c.runtimeBrand("chrome", icon, null) else if (std.mem.eql(u8, run.Kind, "review")) try c.runtimeBrand("claude", icon, null) else if (state.run_runtime.len > 0) try c.runtimeBrand(state.run_runtime, icon, null) else try c.icon(.bot, icon, p.icon_muted);
            try c.labelWeight(w.rect(card.x + 33, card.y + 10, @max(0, card.w - 98), 18), name, 12.5, .semibold, p.text, false);
            var clock_buf: [5]u8 = undefined;
            const time = runClock(run.CreatedAt, &clock_buf);
            try c.labelStyled(w.rect(card.right() - 62, card.y + 10, 50, 18), time, .{ .px = 11, .mono = true, .align_x = .right, .color = p.text_subtle });
            const state_w = 14 + (try c.text.measure(run.State, .{ .px = 10.5 * c.scale }, 0)).width / c.scale;
            try w.badge(c, w.rect(icon.x, card.y + 34, state_w, 18), run.State, runTone(run.State));
            if (run.ArtifactID.len > 0) {
                const art = run.ArtifactID[0..@min(12, run.ArtifactID.len)];
                const art_w = @min(@max(0, card.w - state_w - 30), 10 + (try c.text.measure(art, .{ .px = 10.5 * c.scale, .mono = true }, 0)).width / c.scale);
                const art_r = w.rect(icon.x + state_w + 6, card.y + 34, art_w, 18);
                try c.border(art_r, 5, ui.theme.withAlpha(p.surface, 0.72), p.border_subtle, 1);
                try c.labelStyled(art_r.inset(.symmetric(5, 0)), art, .{ .px = 10.5, .mono = true, .color = p.text_subtle });
            }
            if (detail_h > 0) try detail.emitGlyphs(c.scene, icon.x * c.scale, (card.y + 58) * c.scale, p.text_muted);
            if (queued) {
                const wd_r = w.rect(icon.x, card.bottom() - 34, 80, 24);
                const wd_hit = try c.control(w.childId(std.hash.Wyhash.hash(0, "ws.run.cancel"), idx), wd_r, true);
                if (wd_hit.hovered) try c.border(wd_r, 6, p.danger_surface, ui.theme.withAlpha(p.danger, 0.35), 1);
                try c.labelWeight(wd_r, tr(lang, "Withdraw", "撤回"), 11.5, .medium, p.danger, true);
                if (wd_hit.clicked) state.sink.emit(.{ .cancel_run = run.ID });
            }
        }
    }
    if (state.verification_checks.len > 0) {
        try c.labelWeight(w.rect(inner.x, y, inner.w, 22), tr(lang, "Verification Checks", "验证检查列表"), 13, .semibold, p.text, false);
        y += 26;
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
    const content_h = y - start_y;
    state.runs_content_h = content_h;
    const max_scroll = @max(0, content_h - inner.h);
    if (state.runs_scroll > max_scroll) {
        const dy = (painted_scroll - max_scroll) * c.scale;
        if (@abs(dy) > 0.01) c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy, 1, 1, 0, 0, 1);
        state.runs_scroll = max_scroll;
        c.requestFrame();
    }
}

pub const run_check_input_id = std.hash.Wyhash.hash(0, "workspace.runs.check.input");
pub const run_check_button_id = std.hash.Wyhash.hash(0, "workspace.runs.check.run");
/// The largest run.check command (Go MaxInput).
pub const max_check_input: usize = 32 << 10;

/// Check bar of the Runs panel (Go workspace.go checkBar). Sends the command
/// as run.check for the active session. A task worker session shows a note:
/// its task runs the saved verification command.
fn paintCheckBar(c: *w.UiContext, r: w.Rect, state: *WorkspaceState) !void {
    const p = c.palette;
    const lang = state.language;
    const inner = r.inset(.symmetric(12, 8));
    if (inner.isEmpty()) return;
    if (state.check_task_session) {
        try c.labelStyled(inner, tr(lang, "This task runs its saved verification command automatically.", "此任务自动运行已保存的验证命令。"), .{ .px = 12, .color = p.text_muted });
        return;
    }
    const btn_w: f32 = if (lang == .zh_CN) 84 else 104;
    const field = w.rect(inner.x, inner.y, @max(60, inner.w - btn_w - 8), inner.h);
    const res = try w.textInput(c, run_check_input_id, field, &state.check_input, .{
        .placeholder = tr(lang, "Verification command, for example go test ./...", "验证命令，例如 go test ./..."),
        .font = .{ .px = 12.5 },
    });
    const text = std.mem.trim(u8, state.check_input.text(), " \t\r\n");
    const disabled = !state.check_session or text.len == 0 or text.len > max_check_input;
    const btn = try w.button(c, run_check_button_id, w.rect(field.right() + 8, inner.y, btn_w, inner.h), .{
        .variant = .primary,
        .label = tr(lang, "Run check", "运行检查"),
        .disabled = disabled,
    });
    if ((btn.clicked or res.submitted) and !disabled) {
        state.sink.emit(.{ .run_check = text });
        try state.check_input.setText("");
        c.requestFrame();
    }
}

fn paintHandoffsPanel(c: *w.UiContext, r: w.Rect, state: *WorkspaceState) !void {
    const p = c.palette;
    const lang = state.language;
    const hdr = w.rect(r.x, r.y, r.w, 38);
    try c.box(hdr, 0, ui.theme.withAlpha(p.toolbar, ui.theme.glassTint(0.44, p.glass_level)));
    try c.box(w.rect(hdr.x, hdr.bottom() - 1, hdr.w, 1), 0, ui.theme.withAlpha(ui.glass.liquidGlassBorder(p), 0.6));
    const title = try std.fmt.allocPrint(c.temp(), "{s} · {d}", .{ tr(lang, "Handoffs", "移交"), state.tasks.len });
    try c.labelWeight(w.rect(hdr.x + 12, hdr.y, hdr.w - 138, hdr.h), title, 12, w.numericWeight(560), p.text_muted, false);
    const action = try w.button(c, w.childId(tabs_id, 44), w.rect(hdr.right() - 118, hdr.y + 6, 108, 26), .{ .label = tr(lang, "Delegate task", "委派任务"), .variant = .secondary, .disabled = state.delegate_task == null });
    if (action.clicked) if (state.delegate_task) |delegate| delegate(state.sink.context);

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
    const inner = body.inset(.all(12));
    const max_opt: ?f32 = if (state.handoffs_content_h > 0) @max(0, state.handoffs_content_h - inner.h) else null;
    const hres = try c.smoothScroll(scroll_id, &state.handoffs_scroll, max_opt, .{});
    const painted_scroll = hres.snapped;
    try c.scene.pushClip(c.pixels(body), 0);
    defer c.scene.popClip() catch unreachable;
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;

    var y = inner.y - painted_scroll;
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
        const info_txt = if (task.Detail.len > 0) task.Detail else if (task.Check.len > 0) task.Check else if (task.Contract.len > 0) task.Contract else task.Request;
        var info_layout = try c.text.layoutLines(c.temp(), info_txt, .{ .px = 12 * c.scale }, @max(1, (inner.w - 24) * c.scale), .word, false);
        defer info_layout.deinit();
        info_layout.line_height = 17.0 * c.scale;
        const info_lines = @min(@max(1, info_layout.lines.items.len), 4);
        const info_h: f32 = ui.scene.number(info_lines) * 17.0 + 4;
        const card_h: f32 = 114 + info_h + findings_h;
        const card = w.rect(inner.x, y, inner.w, card_h);
        if (!card.intersect(body).isEmpty()) {
            const st_idx = protocol.taskPipelineStage(task.State);
            const is_blocked = std.ascii.eqlIgnoreCase(task.State, "blocked") or std.ascii.eqlIgnoreCase(task.State, "reconcile");
            const is_done = std.ascii.eqlIgnoreCase(task.State, "accepted") or std.ascii.eqlIgnoreCase(task.State, "ready");
            const border_col = if (is_done) ui.theme.withAlpha(p.success, 0.45) else if (is_blocked) ui.theme.withAlpha(p.warning, 0.45) else ui.glass.glassCardBorder(p);
            try c.border(card, 11, ui.glass.glassCardFill(p), border_col, 1);

            // Title row + Attempt + State pill
            const tile_tone: w.Tone = if (is_done) .success else if (is_blocked) .warning else .accent;
            const tile_ink = if (is_done) p.success else if (is_blocked) p.warning else p.accent;
            const tile_bg = if (is_done) p.success_surface else if (is_blocked) p.warning_surface else p.accent_surface;
            try c.border(w.rect(card.x + 10, card.y + 10, 24, 24), 7, tile_bg, ui.theme.withAlpha(tile_ink, 0.30), 1);
            try c.icon(.bot, w.rect(card.x + 15.75, card.y + 15.75, 12.5, 12.5), tile_ink);
            try c.labelWeight(w.rect(card.x + 42, card.y + 10, @max(0, card.w - 205), 22), if (task.Title.len > 0) task.Title else task.ID, 13.5, .semibold, p.text, false);
            var att_buf: [32]u8 = undefined;
            const att = try std.fmt.bufPrint(&att_buf, "{s} {d}", .{ tr(lang, "Attempt", "尝试"), @max(@as(i64, 1), task.Attempt) });
            try w.badge(c, w.rect(card.right() - 156, card.y + 12, 68, 19), att, .neutral);
            try w.badge(c, w.rect(card.right() - 82, card.y + 12, 72, 19), if (task.State.len > 0) task.State else "queued", tile_tone);

            // 5-stage pipeline strip
            const seg_gap: f32 = 3;
            const seg_w = (card.w - 20 - seg_gap * 4) / 5;
            const pipe_y = card.y + 42;
            for (0..5) |si| {
                const sx = card.x + 10 + ui.scene.number(si) * (seg_w + seg_gap);
                const reached = st_idx >= @as(i32, @intCast(si));
                const active = st_idx == @as(i32, @intCast(si));
                const bar_col = if (is_blocked and si == 2) p.warning else if (st_idx >= 5 or (reached and !active)) p.success else if (active) p.accent else p.border_subtle;
                const bar = w.rect(sx, pipe_y, seg_w, 3);
                if (active) {
                    const q = c.pixels(bar);
                    try c.scene.gradient(q, 1.5 * c.scale, false, .{ q[0], 0, q[0] + q[2], 0 }, &.{ .{ .at = 0, .color = p.send_grad[0] }, .{ .at = 1, .color = p.send_grad[1] } });
                } else try c.box(bar, 1.5, bar_col);
                const lbl = if (lang == .zh_CN) stages_zh[si] else stages_en[si];
                const lbl_col = if (active) p.accent else if (reached) p.text_muted else p.text_subtle;
                try c.labelWeight(w.rect(sx, pipe_y + 6, seg_w, 16), lbl, 9.5, w.numericWeight(480), lbl_col, true);
            }

            // Detail / Contract / Check summary (wrapped up to 4 lines)
            if (info_txt.len > 0) {
                const info_clip = w.rect(card.x + 12, card.y + 68, card.w - 24, info_h);
                const ic = c.layer.clip;
                c.layer.clip = ic.intersect(info_clip);
                try c.scene.pushClip(c.pixels(info_clip), 0);
                try info_layout.emitGlyphs(c.scene, info_clip.x * c.scale, info_clip.y * c.scale, p.text_muted);
                c.scene.popClip() catch unreachable;
                c.layer.clip = ic;
            }

            // Review findings if any
            var ay = card.y + 72 + info_h;
            if (findings.len > 0) {
                const verdict_txt = if (linked_review) |rev| rev.Verdict.decision else "";
                const rev_hdr = try std.fmt.allocPrint(c.temp(), "{s} ({d}) {s}", .{ tr(lang, "Review Findings", "审查发现"), findings.len, verdict_txt });
                try c.labelWeight(w.rect(card.x + 12, ay, card.w - 24, 20), rev_hdr, 11.5, .medium, p.warning, false);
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
            const is_ready = std.ascii.eqlIgnoreCase(task.State, "ready");
            const is_reviewing = std.ascii.eqlIgnoreCase(task.State, "reviewing");
            if (is_ready) {
                if ((try w.button(c, w.childId(std.hash.Wyhash.hash(0, "ws.task.accept"), ti), w.rect(bx, act_y, 82, 26), .{ .variant = .primary, .label = tr(lang, "Accept", "接受") })).clicked)
                    state.sink.emit(.{ .task_accept = task.ID });
                bx += 88;
            }
            if (is_ready or is_reviewing) {
                if ((try w.button(c, w.childId(std.hash.Wyhash.hash(0, "ws.task.revise"), ti), w.rect(bx, act_y, 98, 26), .{ .variant = .secondary, .label = tr(lang, "Revise", "请求修改") })).clicked)
                    state.sink.emit(.{ .task_request_revision = task.ID });
                bx += 104;
            }
            const rev_id = if (task.ReviewID.len > 0) task.ReviewID else if (linked_review) |rev| rev.ID else "";
            if (rev_id.len > 0) {
                if ((try w.button(c, w.childId(std.hash.Wyhash.hash(0, "ws.task.review"), ti), w.rect(bx, act_y, 96, 26), .{ .variant = .subtle, .label = tr(lang, "View review", "查看审查") })).clicked)
                    state.sink.emit(.{ .task_open_review = rev_id });
                bx += 102;
            }
            if (task.WorkerThreadID.len > 0) {
                if ((try w.button(c, w.childId(std.hash.Wyhash.hash(0, "ws.task.worker"), ti), w.rect(bx, act_y, 88, 26), .{ .variant = .subtle, .label = tr(lang, "Worker", "查看执行") })).clicked)
                    state.sink.emit(.{ .task_open_worker = task.WorkerThreadID });
                bx += 94;
            }
            if (!std.ascii.eqlIgnoreCase(task.State, "accepted") and !std.ascii.eqlIgnoreCase(task.State, "cancelled")) {
                if ((try w.button(c, w.childId(std.hash.Wyhash.hash(0, "ws.task.cancel"), ti), w.rect(card.right() - 78, act_y, 68, 26), .{ .variant = .ghost, .label = tr(lang, "Cancel", "取消") })).clicked)
                    state.sink.emit(.{ .task_cancel = task.ID });
            }
        }
        y += card_h + 10;
    }

    const content_h = y - start_y;
    state.handoffs_content_h = content_h;
    const max_scroll = @max(0, content_h - inner.h);
    if (state.handoffs_scroll > max_scroll) {
        const dy = (painted_scroll - max_scroll) * c.scale;
        if (@abs(dy) > 0.01) c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy, 1, 1, 0, 0, 1);
        state.handoffs_scroll = max_scroll;
        c.requestFrame();
    }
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
    if (state.tab == .terminal and !state.launcher_open) terminal_view.captureTabs(c);
    const nav = w.rect(bounds.x, bounds.y, layout_w, @min(bounds.h, 42));
    const previous_tab = state.tab;
    try navigation(c, nav, state, on_glass);
    try w.divider(c, w.rect(nav.x, nav.bottom() - 1, nav.w, 1), false);
    // Desktop switches the shared VT target when it handles this navigation.
    if (on_glass and state.tab == .terminal and previous_tab != .terminal) return;
    const pane = w.rect(bounds.x, nav.bottom(), layout_w, @max(0, bounds.h - nav.h));
    if (pane.isEmpty()) return;
    c.is_zh = state.language != .en;
    state.files.ui_language = state.language;
    state.git.language = state.language;
    state.browser.language = state.language;
    state.terminal.language = state.language;
    state.browser.viewport_visible = !state.launcher_open and state.tab == .browser;
    const content_first = c.scene.items.items.len;
    const content_clips = c.scene.clips.items.len;
    defer state.page_motion.apply(c, state, content_first, content_clips);
    if (state.launcher_open) return paintLauncher(c, pane, state);
    switch (state.tab) {
        .files => if (state.external_preview) |*preview| {
            preview.ui_language = state.language;
            try files_diff.paintFiles(c, pane, preview, state.sink);
            if (preview.file_list_visible) state.closeExternalPreview();
        } else try files_diff.paintFiles(c, pane, &state.files, state.sink),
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
        .subagents => if (state.paint_subagents) |paint_fn| {
            try paint_fn(state.sink.context, c, pane);
        } else {
            _ = try w.emptyState(c, pane, .sparkles, tr(state.language, "No subagents yet", "当前会话暂无子智能体"), tr(state.language, "Delegated subagent conversations appear here.", "委派的子智能体对话将显示在此处。"), "");
        },
    }
}

/// Widget entry point for hosts that bind state through UiContext.user_data.
pub fn view(c: *w.UiContext, bounds: w.Rect) !void {
    const state: *WorkspaceState = @ptrCast(@alignCast(c.user_data orelse return error.MissingWorkspaceState));
    try paint(c, bounds, state);
}
