//! Bot dialogs only. The conversation lives in the workbench.
const std = @import("std");
const ui = @import("ui");
const app = @import("app");
const p = app.protocol;
const w = ui.widgets;
const rect = w.rect;
const Str = []const u8;
const settings = @import("settings.zig");
const tasks = @import("tasks.zig");
const routines = @import("routines.zig");

pub const Data = struct {
    state: p.BotState = .{},
    projects: []const p.Project = &.{},
    active_project: Str = "",
    runtimes: []const p.RuntimeInfo = &.{},
    picker_state: ?*@import("settings").SettingsState = null,
    images: ?*@import("workbench").image_lightbox.ImageCache = null,
    data_dir: Str = "",
    saving: bool = false,
    loading: bool = false,
    busy: bool = false,
    error_message: Str = "",
    test_message: Str = "",
    test_ref: ?p.BotModelRef = null,
    test_ok: bool = false,
};

pub const Action = union(enum) {
    select: Str,
    refresh: void,
    open_thread: struct { project_id: Str, thread_id: Str },
    save: p.Bot,
    delete: Str,
    test_model: p.Bot,
    send: Str,
    dispatch: struct { project_id: Str, thread_id: Str, agent: Str, task: Str },
    routine: struct { action: p.BotRoutine.Action, value: p.BotRoutine },
    cancel: Str,
    decide: struct { id: Str, decision: Str },
    stop: void,
    manage_providers: void,
    choose_avatar: void,
    toggle_favorite: p.BotModelRef,
};

pub fn id(key: Str) u64 {
    return std.hash.Wyhash.hash(0x424f5456494557, key);
}
pub fn availableProject(project: p.Project) bool {
    return !project.Archived and project.ID.len > 0 and !std.mem.eql(u8, project.ID, "__dag_headless__");
}
pub const max_message_bytes = 32 * 1024;
pub const Page = enum { threads, tasks, dispatch, settings, routines };

pub const State = struct {
    language: app.i18n.Language = .en,
    data: Data = .{},
    action_context: ?*anyopaque = null,
    on_action: ?*const fn (?*anyopaque, Action) void = null,
    open: bool = false,
    page: Page = .settings,
    form: settings.Form,
    tasks: tasks.Tasks,
    routines: routines.Form,

    pub fn init(a: std.mem.Allocator) !State {
        var form = try settings.Form.init(a);
        errdefer form.deinit();
        var jobs = try routines.Form.init(a);
        errdefer jobs.deinit();
        return .{ .form = form, .tasks = try tasks.Tasks.init(a), .routines = jobs };
    }
    pub fn deinit(s: *State) void {
        s.routines.deinit();
        s.tasks.deinit();
        s.form.deinit();
    }
    pub fn tr(s: *const State, en: Str, zh: Str) Str {
        return if (s.language == .zh_CN) zh else en;
    }
    pub fn selected(s: *const State) ?p.Bot {
        for (s.data.state.bots) |item| if (std.mem.eql(u8, item.id, s.data.state.bot_id)) return item;
        return null;
    }
    pub fn projectName(s: *const State, project_id: Str) Str {
        if (project_id.len == 0) return s.tr("All projects", "全部项目");
        for (s.data.projects) |project| if (std.mem.eql(u8, project.ID, project_id)) return project.Name;
        return project_id;
    }
    pub fn running(s: *const State) bool {
        if (s.data.state.busy or s.data.state.queued != 0) return true;
        for (s.data.state.dispatches) |run| if (tasks.running(run.state)) return true;
        return false;
    }
    pub fn emit(s: *State, action: Action) void {
        if (s.on_action) |handler| handler(s.action_context, action);
    }
    pub fn edit(s: *State, current: ?p.Bot) !void {
        try s.form.open(current);
        s.open = true;
        s.page = .settings;
    }
};

pub fn body(c: *w.UiContext, bounds: w.Rect) !void {
    const s: *State = @ptrCast(@alignCast(c.user_data.?));
    var r = bounds;
    if (s.data.error_message.len != 0 and s.data.test_ref == null) {
        const banner = rect(r.x + 14, r.y + 8, r.w - 28, 30);
        try c.box(banner, 8, c.palette.danger_surface);
        try c.label(banner.inset(.{ .left = 12, .right = 12 }), s.data.error_message, 12, c.palette.danger, false);
        r = r.inset(.{ .top = 40 });
    }
    if (s.page == .settings) return settings.paint(c, r, s);
    if (s.page == .routines) return routines.paint(c, r, s);
    const item = s.selected() orelse return;
    const top = r.inset(.{ .top = 12, .left = 16, .right = 16 });
    const btn_s: f32 = w.ControlMetrics.compact;
    const gap: f32 = w.ControlMetrics.glass_gap;
    const close_r = rect(top.right() - btn_s, top.y, btn_s, btn_s);
    const refresh_r = rect(close_r.x - gap - btn_s, top.y, btn_s, btn_s);
    const tabs_r = rect(refresh_r.x - gap - 232, top.y, 232, btn_s);
    try c.labelWeight(rect(top.x, top.y, @max(0, tabs_r.x - top.x - 12), btn_s), item.name, 16, .semibold, c.palette.text, false);
    const tabs = try w.segmentedControl(c, id("tabs"), tabs_r, &.{
        s.tr("Threads", "线程"),
        s.tr("Tasks", "任务"),
        s.tr("Delegate", "派单"),
    }, switch (s.page) {
        .threads => 0,
        .tasks => 1,
        else => 2,
    });
    if (tabs.changed) {
        s.page = ([_]Page{ .threads, .tasks, .dispatch })[tabs.index];
        if (s.page == .dispatch) s.tasks.newThread();
        c.requestFrame();
    }
    if ((try w.iconButton(c, id("refresh"), refresh_r, .refresh, .{
        .tooltip = s.tr("Refresh", "刷新"),
        .disabled = s.data.busy,
    })).clicked) s.emit(.refresh);
    if ((try w.iconButton(c, id("close"), close_r, .x, .{ .tooltip = s.tr("Close", "关闭") })).clicked) {
        s.open = false;
        c.requestFrame();
    }
    try c.divider(rect(r.x, r.y + 49, r.w, 1));
    try tasks.paint(c, r.inset(.{ .top = 50 }), s);
}

test {
    _ = settings;
    _ = tasks;
    _ = routines;
}
