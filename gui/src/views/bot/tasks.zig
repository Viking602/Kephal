//! The form owns its target IDs across IPC snapshots. Never target a row by its old index.
const std = @import("std");
const core = @import("core");
const ui = @import("ui");
const p = @import("app").protocol;
const bot = @import("mod.zig");
const w = ui.widgets;
const C = w.UiContext;
const Rect = w.Rect;
const rect = w.rect;
const id = bot.id;
const Str = []const u8;
const Editor = core.editor_core.EditorCore;
const List = core.virtual_list.VirtualList;
const agents = [_]Str{ "codex", "claude", "agy", "pi", "dim", "opencode" };
const names = [_]Str{ "Codex", "Claude Code", "AGY", "Pi", "DimAgent", "OpenCode" };

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn agentIndex(raw: Str) ?usize {
    const name = p.canonicalRuntimeId(raw);
    for (agents, 0..) |agent, i| if (eq(agent, name)) return i;
    return null;
}

fn installed(runtimes: []const p.RuntimeInfo, index: usize) bool {
    for (runtimes) |rt| {
        const rid = p.canonicalRuntimeId(if (rt.ID.len > 0) rt.ID else rt.Name);
        if (eq(rid, agents[index])) return rt.Available;
    }
    return runtimes.len == 0;
}

fn inScope(scope: Str, project: Str) bool {
    return project.len > 0 and (scope.len == 0 or eq(scope, project));
}

fn findProject(projects: []const p.Project, target: Str) ?p.Project {
    for (projects) |pr| if (bot.availableProject(pr) and eq(pr.ID, target)) return pr;
    return null;
}

fn canContinue(thread: p.BotThread) bool {
    return thread.id.len > 0 and !thread.managed and !thread.archived and agentIndex(thread.agent) != null;
}

fn submitKey(bot_id: Str, t: *const Tasks) u64 {
    const bot_key = std.hash.Wyhash.hash(id("bot.dispatch.submit"), bot_id);
    const project_key = std.hash.Wyhash.hash(bot_key, t.project_id);
    return w.childId(std.hash.Wyhash.hash(project_key, t.thread_id), t.agent);
}

pub const Tasks = struct {
    allocator: std.mem.Allocator,
    query: Editor,
    run_query: Editor,
    prompt: Editor,
    threads: List,
    runs: List,
    form: List,
    project_id: Str = "",
    thread_id: Str = "",
    agent: usize = 0,
    initialized: bool = false,
    project_menu: bool = false,
    agent_menu: bool = false,

    pub fn init(a: std.mem.Allocator) !Tasks {
        var query = try Editor.init(a, .{ .multiline = false });
        errdefer query.deinit();
        var run_query = try Editor.init(a, .{ .multiline = false });
        errdefer run_query.deinit();
        var threads = List.init(a);
        threads.setEstimatedHeight(62);
        var runs = List.init(a);
        runs.setEstimatedHeight(80);
        return .{
            .allocator = a,
            .query = query,
            .run_query = run_query,
            .prompt = try Editor.init(a, .{}),
            .threads = threads,
            .runs = runs,
            .form = List.init(a),
        };
    }

    pub fn deinit(t: *Tasks) void {
        t.allocator.free(t.project_id);
        t.allocator.free(t.thread_id);
        t.query.deinit();
        t.run_query.deinit();
        t.prompt.deinit();
        t.threads.deinit();
        t.runs.deinit();
        t.form.deinit();
    }

    fn clear(t: *Tasks) void {
        t.allocator.free(t.project_id);
        t.allocator.free(t.thread_id);
        t.project_id = "";
        t.thread_id = "";
        t.agent = 0;
        t.initialized = false;
        t.prompt.setText("") catch unreachable;
        t.project_menu = false;
        t.agent_menu = false;
        t.form.scrollTo(0);
    }

    pub fn newThread(t: *Tasks) void {
        if (t.thread_id.len > 0) t.clear();
    }

    pub fn succeeded(t: *Tasks) void {
        t.clear();
        t.run_query.setText("") catch unreachable;
        t.runs.scrollTo(0);
    }

    pub fn reset(t: *Tasks) void {
        t.succeeded();
        t.query.setText("") catch unreachable;
        t.threads.scrollTo(0);
    }

    fn choose(t: *Tasks, project: Str, thread: Str, index: usize) !void {
        const pid = try t.allocator.dupe(u8, project);
        errdefer t.allocator.free(pid);
        const tid = try t.allocator.dupe(u8, thread);
        t.allocator.free(t.project_id);
        t.allocator.free(t.thread_id);
        t.project_id = pid;
        t.thread_id = tid;
        t.agent = index;
        t.initialized = true;
    }

    fn prepare(t: *Tasks, scope: Str, data: bot.Data) !void {
        // Capture defaults once. A project switch must not retarget a pending draft.
        if (t.initialized) return;
        const fixed = scope.len > 0;
        const pid = if (fixed) scope else data.active_project;
        const project = findProject(data.projects, pid);
        try t.choose(if (fixed or project != null) pid else "", "", 0);
        if (project) |pr| t.agent = agentIndex(pr.DefaultRuntime) orelse 0;
        if (!installed(data.runtimes, t.agent)) {
            for (0..agents.len) |i| if (installed(data.runtimes, i)) {
                t.agent = i;
                break;
            };
        }
    }

    fn existing(t: *const Tasks, threads: []const p.BotThread) ?p.BotThread {
        for (threads) |th| {
            if (!eq(th.id, t.thread_id) or !eq(th.project_id, t.project_id)) continue;
            if (!canContinue(th) or agentIndex(th.agent) != t.agent) return null;
            return th;
        }
        return null;
    }

    fn valid(t: *const Tasks, scope: Str, projects: []const p.Project, threads: []const p.BotThread) bool {
        return inScope(scope, t.project_id) and findProject(projects, t.project_id) != null and
            (t.thread_id.len == 0 or t.existing(threads) != null);
    }
};

pub fn running(status: Str) bool {
    return eq(status, "running") or eq(status, "queued") or eq(status, "dispatching") or eq(status, "cancelling");
}

fn statusBadgeInfo(s: *bot.State, state: Str) struct { label: Str, tone: w.Tone } {
    const badge = struct { key: Str, en: Str, zh: Str, tone: w.Tone };
    for ([_]badge{
        .{ .key = "idle", .en = "Idle", .zh = "空闲", .tone = .neutral },
        .{ .key = "running", .en = "Running", .zh = "执行中", .tone = .run },
        .{ .key = "queued", .en = "Queued", .zh = "排队中", .tone = .accent },
        .{ .key = "dispatching", .en = "Starting", .zh = "启动中", .tone = .accent },
        .{ .key = "cancelling", .en = "Stopping", .zh = "取消中", .tone = .warning },
        .{ .key = "needs_reconcile", .en = "Review", .zh = "待核查", .tone = .warning },
        .{ .key = "completed", .en = "Done", .zh = "已完成", .tone = .success },
        .{ .key = "failed", .en = "Failed", .zh = "失败", .tone = .danger },
        .{ .key = "cancelled", .en = "Cancelled", .zh = "已取消", .tone = .neutral },
        .{ .key = "interrupted", .en = "Interrupted", .zh = "已中断", .tone = .warning },
        .{ .key = "archived", .en = "Archived", .zh = "已归档", .tone = .neutral },
        .{ .key = "managed", .en = "Workflow", .zh = "流程托管", .tone = .info },
    }) |item| {
        if (eq(item.key, state)) return .{ .label = s.tr(item.en, item.zh), .tone = item.tone };
    }
    return .{ .label = if (state.len > 0) state else "—", .tone = .neutral };
}

const Rows = struct {
    s: *bot.State,
    indices: []const usize,
    threads: bool,

    fn paintRow(c: *C, index: usize, bounds: Rect) !void {
        const ctx: *Rows = @ptrCast(@alignCast(c.user_data.?));
        const s = ctx.s;
        const snap = s.data.state;
        const i = ctx.indices[index];
        const run = if (!ctx.threads) snap.dispatches[i] else p.BotDispatch{};
        const thread = if (ctx.threads) snap.threads[i] else for (snap.threads) |th| {
            if (eq(th.id, run.thread_id) and eq(th.project_id, run.project_id)) break th;
        } else p.BotThread{};
        const pid = if (ctx.threads) thread.project_id else run.project_id;
        const tid = if (ctx.threads) thread.id else run.thread_id;
        const agent = if (ctx.threads) thread.agent else run.agent;
        const title = if (ctx.threads) thread.title else run.task;
        const state = if (!ctx.threads) run.state else if (thread.managed) "managed" else if (thread.archived) "archived" else thread.state;
        const key = std.hash.Wyhash.hash(id(if (ctx.threads) "bot.thread" else "bot.run"), if (ctx.threads) tid else run.run_id);
        const r = bounds.inset(.{ .top = 2, .bottom = 4, .right = 8 });
        try c.border(r, 12, w.glassCardFill(c.palette), w.glassCardBorder(c.palette), 1);
        const cy = r.y + (if (ctx.threads) @as(f32, 28) else 27);
        const mark = rect(r.x + 11, cy - 10, 20, 20);
        if (agentIndex(agent) != null) try c.runtimeBrand(agent, mark, null) else try c.icon(.message_square, mark, c.palette.icon_muted);
        const gap: f32 = w.ControlMetrics.glass_gap;
        const open = rect(r.right() - 36, cy - 14, 28, 28);
        const may_open = !thread.managed and thread.id.len > 0;
        if (may_open and (try w.iconButton(c, w.childId(key, 1), open, .external_link, .{ .tooltip = s.tr("Open thread", "打开线程") })).clicked) {
            s.emit(.{ .open_thread = .{ .project_id = pid, .thread_id = tid } });
        }
        const secondary = rect(if (may_open) open.x - gap - 28 else open.x, open.y, 28, 28);
        const may_cancel = !ctx.threads and running(state) and !eq(state, "cancelling") and run.run_id.len > 0;
        const may_continue = ctx.threads and canContinue(thread) and findProject(s.data.projects, pid) != null;
        if (may_cancel and (try w.iconButton(c, w.childId(key, 2), secondary, .circle_stop, .{
            .tooltip = s.tr("Cancel task", "取消任务"),
            .icon_color = c.palette.danger,
            .disabled = s.data.busy,
        })).clicked) s.emit(.{ .cancel = run.run_id });
        if (may_continue and (try w.iconButton(c, w.childId(key, 3), secondary, .send, .{
            .tooltip = s.tr("Send a task to this thread", "派单到此线程"),
            .disabled = s.data.busy,
        })).clicked) {
            const t = &s.tasks;
            if (!eq(t.thread_id, tid) or !eq(t.project_id, pid)) t.clear();
            try t.choose(pid, tid, agentIndex(agent).?);
            s.page = .dispatch;
            c.requestFrame();
        }
        const end = if (may_cancel or may_continue) secondary.x - gap else if (may_open) open.x - gap else r.right() - 10;
        const info = statusBadgeInfo(s, state);
        const badge_w = @max(54, @ceil((try c.text.measure(info.label, .{ .px = 11 * c.scale, .weight = .medium }, 0)).width / c.scale) + 18);
        const status = rect(end - badge_w, cy - 10, badge_w, 20);
        try w.badge(c, status, info.label, info.tone);
        const text = rect(mark.right() + 10, cy - 19, @max(0, status.x - mark.right() - 18), 19);
        try c.labelWeight(text, if (title.len > 0) title else tid, 13, .medium, c.palette.text, false);
        const name = if (agentIndex(agent)) |a| names[a] else agent;
        const sub = try std.fmt.allocPrint(c.temp(), "{s}  ·  {s}", .{ s.projectName(pid), name });
        try c.label(rect(text.x, cy + 1, text.w, 17), sub, 11.5, c.palette.text_muted, false);
        if (!ctx.threads) {
            const line = std.mem.trim(u8, run.result, " \t\r\n");
            const fallback = if (running(state)) s.tr("Waiting for a result…", "等待执行结果…") else s.tr("No result", "暂无结果");
            try c.label(rect(text.x, cy + 22, r.right() - text.x - 10, 17), if (line.len > 0) line else fallback, 12, if (eq(state, "failed")) c.palette.danger else c.palette.text_muted, false);
        }
    }
};

fn paintList(c: *C, r: Rect, s: *bot.State, scope: Str) !void {
    const t = &s.tasks;
    const threads = s.page == .threads;
    const list = if (threads) &t.threads else &t.runs;
    var rows: std.ArrayList(usize) = .empty;
    const field = rect(r.x, r.y, r.w - 8, 32);
    const editor = if (threads) &t.query else &t.run_query;
    const search = try w.textInput(c, id(if (threads) "bot.threads.filter" else "bot.runs.filter"), field, editor, .{
        .placeholder = if (threads) s.tr("Search projects, threads or agents", "搜索项目、线程或 Agent") else s.tr("Search tasks, results or projects", "搜索任务、结果或项目"),
        .font = .{ .px = 13 },
        .leading_inset = 20,
    });
    try c.icon(.search, rect(field.x + 10, field.y + 9, 14, 14), c.palette.icon_muted);
    if (search.changed) list.scrollTo(0);
    const view = r.inset(.{ .top = 42 });
    const filter = try core.search.Query.init(c.temp(), editor.text());
    const q = filter.literal;
    if (threads) {
        for (s.data.state.threads, 0..) |th, i| {
            if (!inScope(scope, th.project_id)) continue;
            if (q.len == 0 or filter.matches(th.title) or filter.matchesLiteral(th.id) or filter.matchesLiteral(th.agent) or
                filter.matchesLiteral(th.project_id) or filter.matches(s.projectName(th.project_id))) try rows.append(c.temp(), i);
        }
    } else {
        for (s.data.state.dispatches, 0..) |run, i| {
            if (!inScope(scope, run.project_id)) continue;
            if (q.len == 0 or filter.matches(run.task) or filter.matches(run.result) or filter.matchesLiteral(run.run_id) or
                filter.matchesLiteral(run.agent) or filter.matchesLiteral(run.thread_id) or filter.matchesLiteral(run.project_id) or
                filter.matches(s.projectName(run.project_id))) try rows.append(c.temp(), i);
        }
    }
    if (view.isEmpty()) return;
    if (rows.items.len == 0) {
        const empty = if (threads) s.tr("No matching threads", "没有符合条件的线程") else if (q.len != 0) s.tr("No matching tasks", "没有符合条件的任务") else s.tr("No tasks yet", "暂无任务");
        const hint = if (threads or q.len != 0) s.tr("Try a different search or start a new thread.", "可以更换关键词，或新建线程。") else s.tr("Dispatch a task to follow its progress here.", "派单后可在这里查看进度和结果。");
        if ((try w.emptyState(c, view, if (threads) .message_square else .list_checks, empty, hint, if (s.data.busy) "" else s.tr("New task", "新建任务"))).clicked) {
            t.newThread();
            s.page = .dispatch;
            c.requestFrame();
        }
        return;
    }
    const previous = c.user_data;
    defer c.user_data = previous;
    var context: Rows = .{ .s = s, .indices = rows.items, .threads = threads };
    c.user_data = &context;
    try w.virtualListView(c, id(if (threads) "bot.threads" else "bot.runs"), view, list, rows.items.len, Rows.paintRow);
}

fn chooseProject(c: *C, s: *bot.State, r: Rect) !void {
    const t = &s.tasks;
    var labels: std.ArrayList(Str) = .empty;
    var ids: std.ArrayList(Str) = .empty;
    var selected: usize = 0;
    var key = id("bot.dispatch.project");
    if (t.project_id.len == 0 or findProject(s.data.projects, t.project_id) == null) {
        try labels.append(c.temp(), if (t.project_id.len == 0) s.tr("Choose project", "选择项目") else s.tr("Project unavailable", "项目不可用"));
        try ids.append(c.temp(), "");
        key = w.childId(key, 0);
    }
    for (s.data.projects) |pr| {
        if (!bot.availableProject(pr)) continue;
        if (eq(t.project_id, pr.ID)) selected = ids.items.len;
        const detail = if (pr.Path.len > 0) pr.Path else pr.ID;
        try labels.append(c.temp(), try std.fmt.allocPrint(c.temp(), "{s}  ·  {s}", .{ pr.Name, detail }));
        try ids.append(c.temp(), pr.ID);
        key = std.hash.Wyhash.hash(key, pr.ID);
    }
    const choice = try w.dropdown(c, key, r, labels.items, selected, &t.project_menu);
    if (choice.changed and ids.items[choice.index].len > 0) {
        try t.choose(ids.items[choice.index], "", t.agent);
        c.requestFrame();
    }
}

fn paintForm(c: *C, _: usize, bounds: Rect) !void {
    const s: *bot.State = @ptrCast(@alignCast(c.user_data.?));
    const current = s.selected() orelse return;
    const t = &s.tasks;
    const r = bounds.inset(.{ .left = 3, .right = 9, .top = 3, .bottom = 3 });
    const existing = t.thread_id.len > 0;
    const title = if (existing) s.tr("Continue a thread", "继续已有线程") else s.tr("Start a new thread", "新建线程");
    const mode = if (existing) s.tr("New thread", "新建线程") else s.tr("Pick thread", "选择已有线程");
    const ctrl_h: f32 = w.ControlMetrics.regular;
    const ctrl_gap: f32 = w.ControlMetrics.glass_gap;
    const switch_width: f32 = if (s.language == .zh_CN) 112 else 122;
    if ((try w.iconButton(c, id("bot.dispatch.back"), rect(r.x, r.y, ctrl_h, ctrl_h), .arrow_left, .{
        .tooltip = s.tr("Back to tasks", "返回任务列表"),
    })).clicked) {
        s.page = .tasks;
        c.requestFrame();
        return;
    }
    try c.labelWeight(rect(r.x + ctrl_h + ctrl_gap, r.y, @max(0, r.w - switch_width - ctrl_h - ctrl_gap * 2), ctrl_h), title, 15, .semibold, c.palette.text, false);
    if ((try w.button(c, id("bot.dispatch.mode"), rect(r.right() - switch_width, r.y, switch_width, ctrl_h), .{
        .label = mode,
        .leading = if (existing) .plus else .message_square,
        .variant = .ghost,
        .disabled = s.data.busy,
    })).clicked) {
        if (existing) t.newThread() else s.page = .threads;
        c.requestFrame();
        return;
    }

    const agent_w = @min(194, r.w * 0.44);
    const project = rect(r.x, r.y + 42, r.w - agent_w - ctrl_gap, ctrl_h);
    const picker = rect(project.right() + ctrl_gap, project.y, agent_w, project.h);
    if (current.project_id.len == 0 and !existing) {
        try chooseProject(c, s, project);
    } else {
        try c.icon(.folder, rect(project.x + 3, project.y + 8, 16, 16), c.palette.icon_muted);
        try c.labelWeight(project.inset(.{ .left = 27 }), s.projectName(t.project_id), 13, .medium, c.palette.text, false);
    }
    if (!existing) {
        var options: [agents.len]Str = undefined;
        for (names, 0..) |label, i| {
            options[i] = if (installed(s.data.runtimes, i)) label else try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ label, s.tr("Unavailable", "不可用") });
        }
        const choice = try w.dropdownWithIcons(c, id("bot.dispatch.agent"), picker, &options, t.agent, &t.agent_menu, .{ .runtimes = &agents });
        if (choice.changed) {
            t.agent = choice.index;
            c.requestFrame();
        }
    } else {
        try c.runtimeBrand(agents[t.agent], rect(picker.x + 4, picker.y + 8, 16, 16), null);
        try c.labelWeight(picker.inset(.{ .left = 28 }), names[t.agent], 13, .medium, c.palette.text, false);
    }
    const th = if (existing) t.existing(s.data.state.threads) else null;
    const detail = if (th) |v| (if (v.title.len > 0) v.title else v.id) else if (existing) t.thread_id else s.tr("Task", "任务内容");
    try c.label(rect(r.x, r.y + 88, r.w, 19), detail, 12.5, c.palette.text_muted, false);
    _ = try w.textArea(c, id("bot.dispatch.task"), r.inset(.{ .top = 113, .bottom = 51 }), &t.prompt, .{
        .placeholder = s.tr("Describe the task for this agent…", "请描述要交给该 Agent 的任务…"),
        .read_only = s.data.busy,
        .font = .{ .px = 14 },
    });

    const available = installed(s.data.runtimes, t.agent);
    const valid = !current.invalidated and t.valid(current.project_id, s.data.projects, s.data.state.threads);
    const text = std.mem.trim(u8, t.prompt.text(), " \r\n\t");
    const oversize = text.len > bot.max_message_bytes;
    const hint = if (oversize)
        s.tr("Task exceeds 32 KB.", "任务内容超过 32 KB。")
    else if (!valid)
        (if (existing) s.tr("Thread changed. Select it again.", "线程已变更，请重新选择。") else s.tr("Select an available project.", "请选择可用项目。"))
    else if (!available)
        s.tr("This agent is unavailable.", "该 Agent 不可用。")
    else if (th != null and running(th.?.state))
        s.tr("Queues after the current run.", "将排在当前任务之后。")
    else
        s.tr("Sent directly to the agent.", "将直接交给 Agent 执行。");
    const send = rect(r.right() - 108, r.bottom() - ctrl_h, 108, ctrl_h);
    try c.label(rect(r.x, send.y, @max(0, r.w - send.w - ctrl_gap), send.h), hint, 12, if (valid and available and !oversize) c.palette.text_muted else c.palette.warning, false);
    if ((try w.button(c, submitKey(current.id, t), send, .{
        .variant = .primary,
        .label = s.tr("Dispatch", "派单"),
        .leading = .send,
        .disabled = !valid or !available or text.len == 0 or oversize or s.data.busy,
    })).clicked) s.emit(.{ .dispatch = .{ .project_id = t.project_id, .thread_id = t.thread_id, .agent = agents[t.agent], .task = text } });
}

pub fn paint(c: *C, bounds: Rect, s: *bot.State) !void {
    const current = s.selected() orelse return;
    const t = &s.tasks;
    const r = bounds.inset(.symmetric(16, 14));
    if (r.isEmpty()) return;
    if (current.invalidated) {
        _ = try w.emptyState(c, r, .folder, s.tr("Project unavailable", "项目不可用"), s.tr("Choose a new project in Bot settings.", "请在 Bot 设置中重新选择项目。"), "");
        return;
    }
    if (s.page != .dispatch) return paintList(c, r, s, current.project_id);
    try t.prepare(current.project_id, s.data);
    const previous = c.user_data;
    defer c.user_data = previous;
    c.user_data = s;
    t.form.setEstimatedHeight(std.math.clamp(r.h, 246, 472));
    try w.virtualListView(c, id("bot.dispatch.form"), r, &t.form, 1, paintForm);
}

test "a dispatch pins its project, thread and agent across refreshed snapshots" {
    var t = try Tasks.init(std.testing.allocator);
    defer t.deinit();
    var source = [_]u8{'a'};
    try t.choose(&source, "thread", 0);
    source[0] = 'b';
    const projects = [_]p.Project{ .{ .ID = "b" }, .{ .ID = "a" } };
    var th = p.BotThread{ .id = "thread", .project_id = "a", .agent = "codex" };
    try std.testing.expect(t.valid("", &projects, &.{th}));
    try std.testing.expect(t.valid("a", &projects, &.{th}));
    try std.testing.expect(!t.valid("b", &projects, &.{th}));
    try std.testing.expect(!t.valid("a", projects[0..1], &.{th}));
    try std.testing.expect(!t.valid("a", &projects, &.{}));
    th.agent = "pi";
    try std.testing.expect(!t.valid("", &projects, &.{th}));
    th.agent = "codex";
    th.archived = true;
    try std.testing.expect(!t.valid("", &projects, &.{th}));
    th.archived = false;
    th.managed = true;
    try std.testing.expect(!t.valid("", &projects, &.{th}));
    try t.prompt.setText("private");
    t.reset();
    try std.testing.expect(t.prompt.text().len == 0 and t.project_id.len == 0);
}

test "new threads accept all six agent IDs, reject unavailable or archived targets" {
    var t = try Tasks.init(std.testing.allocator);
    defer t.deinit();
    for (agents, 0..) |agent, i| {
        try std.testing.expectEqual(i, agentIndex(agent).?);
        try t.choose("a", "", i);
        try std.testing.expect(t.valid("", &.{.{ .ID = "a" }}, &.{}));
        try std.testing.expect(!t.valid("", &.{.{ .ID = "a", .Archived = true }}, &.{}));
        try std.testing.expect(!installed(&.{.{ .ID = agent, .Available = false }}, i));
    }
}

test "a draft with no project cannot silently acquire the active project" {
    var t = try Tasks.init(std.testing.allocator);
    defer t.deinit();
    const data = bot.Data{
        .projects = &.{ .{ .ID = "a" }, .{ .ID = "b", .DefaultRuntime = "pi" } },
        .active_project = "a",
    };
    try t.prepare("", .{});
    try t.prompt.setText("private");
    try t.prepare("", data);
    try std.testing.expect(!t.valid("", data.projects, &.{}));
    t.reset();
    try t.prepare("b", data);
    try std.testing.expectEqualStrings("b", t.project_id);
    try std.testing.expectEqualStrings("pi", agents[t.agent]);
    t.reset();
    try t.prepare("", data);
    try std.testing.expectEqualStrings("a", t.project_id);
    try std.testing.expectEqualStrings("codex", agents[t.agent]);
}

test "Bot narrow panel selects a thread, dispatches, opens the thread and cancels by run id" {
    const testkit = std.testing;
    const Harness = struct {
        dispatched: bool = false,
        opened: bool = false,
        cancelled: bool = false,

        fn emit(context: ?*anyopaque, action: bot.Action) void {
            const h: *@This() = @ptrCast(@alignCast(context.?));
            switch (action) {
                .dispatch => |d| h.dispatched = eq(d.project_id, "p") and eq(d.thread_id, "t") and eq(d.agent, "pi") and eq(d.task, "检查"),
                .open_thread => |o| h.opened = eq(o.project_id, "p") and eq(o.thread_id, "t"),
                .cancel => |run_id| h.cancelled = eq(run_id, "run"),
                else => {},
            }
        }
        fn draw(c: *C, r: Rect) !void {
            try paint(c, r, @ptrCast(@alignCast(c.user_data.?)));
        }
        fn click(tester: *ui.tester.Tester, key: u64) !void {
            for (tester.ctx.layout.hitRegions()) |hit| {
                if (hit.id != key) continue;
                const area = hit.rect.intersect(hit.clip);
                try testkit.expect(!area.isEmpty());
                try tester.click(area.x + area.w / 2, area.y + area.h / 2);
                try tester.frame();
                try tester.frame();
                return;
            }
            return error.MissingRegion;
        }
    };
    var h = Harness{};
    var s = try bot.State.init(testkit.allocator);
    defer s.deinit();
    s.page = .threads;
    s.action_context = &h;
    s.on_action = Harness.emit;
    s.data.projects = &.{.{ .ID = "p", .Name = "Sample" }};
    s.data.state = .{
        .bot_id = "b",
        .bots = &.{.{ .id = "b", .project_id = "p" }},
        .threads = &.{.{ .id = "t", .agent = "pi", .project_id = "p", .title = "Thread" }},
        .dispatches = &.{.{ .run_id = "run", .project_id = "p", .thread_id = "t", .agent = "pi", .state = "queued", .task = "检查" }},
    };
    const tester = try ui.tester.Tester.init(testkit.allocator, 360, 315, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    tester.setView(Harness.draw, &s);
    try tester.frame();
    try Harness.click(tester, w.childId(std.hash.Wyhash.hash(id("bot.thread"), "t"), 3));
    try testkit.expectEqual(bot.Page.dispatch, s.page);
    try Harness.click(tester, id("bot.dispatch.task"));
    try tester.textInput(" 检查 ");
    try tester.frame();
    try Harness.click(tester, submitKey("b", &s.tasks));
    try testkit.expect(h.dispatched);
    try Harness.click(tester, id("bot.dispatch.back"));
    try testkit.expectEqual(bot.Page.tasks, s.page);
    const run_key = std.hash.Wyhash.hash(id("bot.run"), "run");
    try Harness.click(tester, id("bot.runs.filter"));
    try tester.textInput("检查");
    try tester.frame();
    try testkit.expectEqualStrings("", s.tasks.query.text());
    try Harness.click(tester, w.childId(run_key, 1));
    try Harness.click(tester, w.childId(run_key, 2));
    try testkit.expect(h.opened and h.cancelled);

    // A global Bot offers the full project list and all agent choices.
    s.tasks.reset();
    s.page = .dispatch;
    s.data.state.bots = &.{.{ .id = "b" }};
    s.data.active_project = "p";
    s.data.projects = &.{ .{ .ID = "p" }, .{ .ID = "other" } };
    tester.ctx.requestFrame();
    try tester.frame();
    const project_key = std.hash.Wyhash.hash(std.hash.Wyhash.hash(id("bot.dispatch.project"), "p"), "other");
    try Harness.click(tester, project_key);
    try Harness.click(tester, w.childId(project_key, 1));
    try Harness.click(tester, id("bot.dispatch.agent"));
    try Harness.click(tester, w.childId(id("bot.dispatch.agent"), agents.len - 1));
    try testkit.expectEqualStrings("other", s.tasks.project_id);
    try testkit.expectEqualStrings("opencode", agents[s.tasks.agent]);
    try testkit.expectEqualStrings("", s.tasks.thread_id);
}
