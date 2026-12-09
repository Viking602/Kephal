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
pub const cli_stage = @import("cli_stage.zig");
pub const chat = @import("chat.zig");
pub const composer = @import("composer.zig");
pub const thinking_orb = @import("thinking_orb.zig");
pub const markdown_view = @import("markdown_view.zig");
pub const image_lightbox = @import("image_lightbox.zig");
pub const live_shimmer = @import("live_shimmer.zig");
const plan_card = @import("plan_card.zig");
pub const StudioMode = enum { chat, board, dag, hud, models, tern };
pub const Model = struct { runtime: []const u8, model: []const u8, provider: []const u8 = "" };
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
    images: ?image_lightbox.ImageCache = null,
    lightbox: image_lightbox.LightboxState = .{},
    mention_files: []const []const u8 = &.{},
    side: sidebar.State,
    timeline: chat.State,
    compose: composer.State,
    chrome: titlebar.State = .{},
    content_rect: R = .{},
    last_error: ?anyerror = null,
    scheduler: ?*core.motion.FrameScheduler = null,
    /// Initialize once and deinit before destroying the window's UiContext.
    pub fn init(a: std.mem.Allocator) !WorkbenchState {
        var side = try sidebar.State.init(a);
        errdefer side.deinit(a);
        var prompt = try core.editor_core.EditorCore.init(a, .{ .multiline = true });
        errdefer prompt.deinit();
        var tabs = core.virtual_list.VirtualList.init(a);
        tabs.setEstimatedHeight(46);
        return .{
            .allocator = a,
            .quota_list = .init(a),
            .side = side,
            .timeline = chat.State.init(a),
            .compose = try composer.State.init(a),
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

fn header(f: *Frame, r: R) !void {
    const c = f.c;
    const s = f.s;
    try c.box(r, 0, ui.theme.withAlpha(c.palette.toolbar, 0.46));
    try c.box(rect(r.x, r.bottom() - 1, r.w, 1), 0, c.palette.border_subtle);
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
        try c.labelWeight(rect(r.x + 98, r.y, r.w - 114, r.h), label, 13, .semibold, c.palette.text, false);
        return;
    }
    const failed = for (f.snap.Runs orelse &.{}) |run| {
        if (same(run.ThreadID, f.thread.ID)) break same(run.State, "failed");
    } else false;
    const ink = if (f.run != null) c.palette.run_accent else if (failed) c.palette.danger else ui.theme.hex(if (c.palette.dark) 0x4AC2B2 else 0x117A6D);
    const dot = rect(r.x + 16, r.y + 16.5, 7, 7);
    try live_shimmer.paintPulseDot(f, dot.x + 3.5, dot.y + 3.5, 3.5, ink, f.run != null);
    var edge = r.right() - 14;
    if (s.changes.files > 0 and r.w > 230) {
        const labels = [_][]const u8{
            try std.fmt.allocPrint(c.temp(), "{d} {s}", .{ s.changes.files, s.tr(if (s.changes.files == 1) "file" else "files", "个文件") }),
            try std.fmt.allocPrint(c.temp(), "+{d}", .{s.changes.added}),
            try std.fmt.allocPrint(c.temp(), "-{d}", .{s.changes.removed}),
        };
        var widths: [3]f32 = undefined;
        var width: f32 = 28;
        for (labels, &widths) |label, *tw| {
            tw.* = try textWidth(c, label, 12, .medium);
            width += tw.*;
        }
        const pill = rect(edge - width, r.y + 8, width, 24);
        const v = try c.control(id("header.changes"), pill, true);
        try c.border(pill, 8, if (v.hovered) c.palette.surface_hover else c.palette.surface, c.palette.border_subtle, 1);
        const inks = [_]ui.theme.Color{ c.palette.text_muted, c.palette.ok_text, c.palette.fail_accent };
        var x = pill.x + 9;
        for (labels, widths, inks) |label, tw, text_ink| {
            try c.labelWeight(rect(x, pill.y, tw + 1, pill.h), label, 12, .medium, text_ink, false);
            x += tw + 5;
        }
        if (v.clicked) try f.emit(.open_changes);
        edge = pill.x - 7;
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
        if (event.input == .key and event.input.key.mods.ctrl and @backingInt(event.input.key.code) == 'K') try f.emit(.open_command_palette);
    };
    f.quota_providers = try quota_popover.providers(&f);
    const y = try titlebar.paint(&f, viewport);
    const body = rect(viewport.x + 10, y + 10, @max(0, viewport.w - 20), @max(0, viewport.bottom() - y - 20));
    const width = try sidebar.paint(&f, body);
    const side_space = if (width > 0) width + 10 else 0;
    var stage = rect(body.x + side_space, body.y, @max(0, body.w - side_space), body.h);
    s.workspace_rect = .{};
    if (s.workspace_open) {
        const fraction = std.math.clamp(s.workspace_fraction, 0.18, 0.8);
        if (s.workspace_bottom and stage.h > 160) {
            const h = (stage.h - 10) * fraction;
            s.workspace_rect = rect(stage.x, stage.bottom() - h, stage.w, h);
            stage.h -= h + 10;
        } else if (stage.w > 10) {
            const available = stage.w - 10;
            const main_min = @min(280, available * 0.58);
            const ww = @min(available - main_min, available * fraction);
            s.workspace_rect = rect(stage.right() - ww, stage.y, ww, stage.h);
            stage.w -= ww + 10;
        }
    }
    try ui.glass.paintIslandGlass(c, s.workspace_rect, 14, .right_island);
    try ui.glass.paintIslandGlass(c, stage, 14, .stage);
    s.stage_rect = stage;
    s.content_rect = stage;
    s.drawer_rect = .{};
    if (!stage.isEmpty()) {
        try c.scene.pushClip(c.pixels(stage.inset(.all(1))), 13 * c.scale);
        defer c.scene.popClip() catch unreachable;
        var pane = stage;
        if (s.mode != .chat or (!s.cli_mode and f.thread.ID.len > 0)) {
            const h = @min(pane.h, 40);
            try header(&f, rect(pane.x, pane.y, pane.w, h));
            pane.y += h;
            pane.h -= h;
        }
        if (s.drawer_open and !(s.cli_mode and s.mode == .chat) and pane.h > 130) {
            const h = @min(260, pane.h * 0.38);
            s.drawer_rect = rect(pane.x + 1, pane.bottom() - h, pane.w - 2, h - 1);
            pane.h -= h;
        }
        s.content_rect = pane;
        if (s.mode == .chat and s.cli_mode and !pane.isEmpty()) {
            try cli_stage.paint(&f, pane);
        } else if (s.mode == .chat and !pane.isEmpty()) {
            const dock = composer.bounds(&f, pane);
            const anchor = try chat.prepare(&f);
            const plan = try chat.activePlan(&f);
            try chat.paint(&f, pane, pane.bottom() - dock.y + 10, plan != null, anchor);
            try composer.paint(&f, dock);
            if (plan) |data| _ = try plan_card.paintTopPulldown(&f, pane, data, &s.timeline.dock_expanded);
        }
    }
    if (s.quota_open) try quota_popover.paint(&f);
    if (s.lightbox.open) if (s.images) |*cache| try image_lightbox.paintLightbox(c, cache, &s.lightbox, viewport);
    return f.actions.items;
}
test {
    _ = @import("workbench_tests.zig");
    _ = @import("motion_effects_tests.zig");
    _ = @import("cards_tests.zig");
    _ = @import("markdown_media_tests.zig");
}
