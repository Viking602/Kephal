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
pub const files_diff = @import("files_diff.zig");
pub const git_github = @import("git_github.zig");
pub const terminal_view = @import("terminal_view.zig");
pub const browser_view = @import("browser_view.zig");

pub const WorkspaceTab = enum { files, changes, git_log, github, terminal, browser };

pub const WorkspaceAction = union(enum) {
    open_file: []const u8,
    save_file: struct { path: []const u8, text: []const u8, digest: []const u8 = "" },
    toggle_diff_split: bool,
    git_checkout: protocol.GitBranchInfo,
    git_sync: enum { push, pull, fetch },
    git_action: union(enum) { inspect_commit: []const u8 },
    github_comment: struct { item: git_github.ItemKey, text: []const u8 },
    github_merge_pr: i64,
    github_approve_pr: i64,
    github_close: git_github.ItemKey,
    terminal_input: []const u8,
    terminal_resize: struct { cols: u16, rows: u16 },
    terminal_restart,
    terminal_open_settings,
    terminal_clear,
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

    pub fn init(a: std.mem.Allocator) !WorkspaceState {
        var files = try files_diff.State.init(a);
        errdefer files.deinit();
        var git = git_github.State.init(a);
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
const tabs = [_]struct { en: []const u8, zh: []const u8, icon: w.IconId }{
    .{ .en = "Files", .zh = "文件", .icon = .folder_tree },
    .{ .en = "Changes", .zh = "变更", .icon = .file_diff },
    .{ .en = "Git log", .zh = "Git 记录", .icon = .git_branch },
    .{ .en = "GitHub", .zh = "GitHub", .icon = .git_pr },
    .{ .en = "Terminal", .zh = "终端", .icon = .terminal },
    .{ .en = "Browser", .zh = "浏览器", .icon = .globe },
};

fn navigation(c: *w.UiContext, r: w.Rect, state: *WorkspaceState) !void {
    const p = c.palette;
    try c.box(r, 0, ui.theme.withAlpha(p.toolbar, ui.theme.glassTint(0.46, p.glass_level)));
    try ui.glass.paintLiquidGlassBevel(c, r, 0, false);
    const width = r.w / tabs.len;
    var tiles: [tabs.len]w.Rect = undefined;
    var widths: [tabs.len]f32 = undefined;
    var widest: f32 = 0;
    for (tabs, &tiles, &widths, 0..) |tab, *tile, *text_width, i| {
        text_width.* = (try c.text.measure(tr(state.language, tab.en, tab.zh), .{ .px = 13 * c.scale }, 0)).width / c.scale;
        widest = @max(widest, text_width.*);
        tile.* = w.rect(r.x + ui.scene.number(i) * width, r.y, width, r.h).inset(.all(3));
        const id = w.childId(tabs_id, i);
        if ((try c.control(id, tile.*, true)).clicked) state.tab = @fromBackingInt(@intCast(i));
        for (c.events.items) |event| if (event.target == id and event.input == .key) {
            const next = switch (event.input.key.code) {
                .left => (i + tabs.len - 1) % tabs.len,
                .right => (i + 1) % tabs.len,
                else => continue,
            };
            state.tab = @fromBackingInt(@intCast(next));
            _ = c.layout.setFocus(w.childId(tabs_id, next));
        };
    }
    const show_label = tiles[0].w >= widest + 3;
    const show_icon = !show_label or tiles[0].w >= widest + 29;
    for (tabs, tiles, widths, 0..) |tab, tile, text_width, i| {
        const id = w.childId(tabs_id, i);
        const selected = i == @backingInt(state.tab);
        if (selected) try ui.glass.paintLiquidActivePill(c, tile, 9, 1) else if (c.hovered == id) try c.box(tile, 9, p.surface_hover);
        if (c.focus_visible and c.layout.focused == id) try c.border(tile, 9, .{ 0, 0, 0, 0 }, p.focus, 1);
        const label = tr(state.language, tab.en, tab.zh);
        const ink = if (selected) p.accent else p.text_muted;
        if (show_icon) {
            const x = tile.x + (tile.w - 16 - (if (show_label) text_width + 5 else 0)) / 2;
            try c.icon(tab.icon, w.rect(x, tile.y + (tile.h - 16) / 2, 16, 16), ink);
        }
        if (show_label) {
            const label_area = if (show_icon) tile.inset(.{ .left = 21 }) else tile;
            try c.label(label_area, label, 13, ink, true);
        } else if (c.hovered == id) {
            if (c.now - c.hover_since >= 0.5) try w.tooltip(c, tile, label) else c.animate();
        }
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
    const clip = c.layer.clip;
    c.layer.clip = clip.intersect(bounds);
    defer c.layer.clip = clip;
    try c.scene.pushClip(c.pixels(bounds), 0);
    defer c.scene.popClip() catch unreachable;
    if (!on_glass) try ui.glass.paintIslandGlass(c, bounds, 0, .right_island);
    if (state.tab == .terminal) terminal_view.captureTabs(c);
    const nav = w.rect(bounds.x, bounds.y, bounds.w, @min(bounds.h, 38));
    const previous_tab = state.tab;
    try navigation(c, nav, state);
    try w.divider(c, w.rect(nav.x, nav.bottom(), nav.w, 1), false);
    // Desktop switches the shared VT target when it handles this navigation.
    if (on_glass and state.tab == .terminal and previous_tab != .terminal) return;
    const pane = w.rect(bounds.x, nav.bottom() + 1, bounds.w, bounds.h - nav.h - 1);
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
