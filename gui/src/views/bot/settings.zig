//! Bot drafts outlive IPC snapshots. Persist only a model reference, never the provider's credentials.
const std = @import("std");
const ui = @import("ui");
const core = @import("core");
const settings = @import("settings");
const controls = settings.controls;
const wb = @import("workbench");
const p = @import("app").protocol;
const bot = @import("mod.zig");
const w = ui.widgets;
const C = w.UiContext;
const Rect = w.Rect;
const rect = w.rect;
const id = bot.id;
const Str = []const u8;
const Editor = core.editor_core.EditorCore;

pub const Form = struct {
    pool: std.heap.ArenaAllocator,
    name: Editor,
    instructions: Editor,
    search: Editor,
    list: core.virtual_list.VirtualList,
    draft: p.Bot = .{},
    photo_path: Str = "",
    avatar_open: bool = false,
    scope_open: bool = false,
    remove_open: bool = false,
    focus_input: bool = false,
    cursor: ?usize = null,
    effort_open: bool = false,
    tested: bool = false,

    pub fn init(a: std.mem.Allocator) !Form {
        var name = try Editor.init(a, .{ .multiline = false });
        errdefer name.deinit();
        var instructions = try Editor.init(a, .{});
        errdefer instructions.deinit();
        var list = core.virtual_list.VirtualList.init(a);
        list.setEstimatedHeight(42);
        return .{
            .pool = .init(a),
            .name = name,
            .instructions = instructions,
            .search = try Editor.init(a, .{ .multiline = false }),
            .list = list,
        };
    }

    pub fn deinit(f: *Form) void {
        f.pool.deinit();
        f.name.deinit();
        f.instructions.deinit();
        f.search.deinit();
        f.list.deinit();
    }

    pub fn open(f: *Form, current: ?p.Bot) !void {
        _ = f.pool.reset(.retain_capacity);
        const origin = current orelse p.Bot{};
        const a = f.pool.allocator();
        f.draft = .{
            .id = try a.dupe(u8, origin.id),
            .name = try a.dupe(u8, origin.name),
            .avatar = try a.dupe(u8, origin.avatar),
            .project_id = try a.dupe(u8, origin.project_id),
            .invalidated = origin.invalidated,
            .version = origin.version,
        };
        try f.chooseModel(origin.model);
        f.draft.effort = try a.dupe(u8, origin.effort);
        try f.name.setText(origin.name);
        try f.instructions.setText(origin.instructions);
        f.photo_path = "";
        f.scope_open = false;
        f.avatar_open = false;
        f.remove_open = false;
        f.focus_input = current == null;
        f.effort_open = false;
        f.tested = false;
    }

    fn choice(f: *Form) p.Bot {
        var result = f.draft;
        result.name = std.mem.trim(u8, f.name.text(), " \r\n\t");
        result.instructions = f.instructions.text();
        return result;
    }

    fn chooseModel(f: *Form, ref: p.BotModelRef) !void {
        if (f.draft.model.eql(ref)) return;
        const a = f.pool.allocator();
        f.draft.model = .{
            .source = try a.dupe(u8, ref.source),
            .provider_id = try a.dupe(u8, ref.provider_id),
            .model_id = try a.dupe(u8, ref.model_id),
        };
        f.draft.effort = "";
        f.effort_open = false;
        f.tested = false;
    }

    fn selectProject(f: *Form, project: p.Project, c: *C) !void {
        f.draft.project_id = try f.pool.allocator().dupe(u8, project.ID);
        f.draft.invalidated = false;
        f.scope_open = false;
        c.requestFrame();
    }
};

const Projects = struct { s: *bot.State, rows: []const p.Project };

fn paintProject(c: *C, index: usize, bounds: Rect) !void {
    const data: *const Projects = @ptrCast(@alignCast(c.user_data.?));
    const s = data.s;
    const f = &s.form;
    const pr = data.rows[index];
    const key = std.hash.Wyhash.hash(id("bot.picker.project"), pr.ID);
    const r = bounds.inset(.{ .top = 1, .bottom = 1, .right = 5 });
    const selected = std.mem.eql(u8, f.draft.project_id, pr.ID);
    const all = pr.ID.len == 0;
    const hit = try controls.shellButton(c, key, r);
    const highlight = try c.tween(w.childId(key, 780), if (f.cursor == index or selected) 1 else 0, 0.14, .softEase);
    if (highlight > 0) try c.box(r, 8, ui.theme.withAlpha(c.palette.accent, 0.11 * highlight));
    try c.icon(if (all) .globe else .folder, rect(r.x + 8, r.y + 12, 16, 16), if (selected) c.palette.accent else c.palette.icon_muted);
    const label = r.inset(.{ .left = 31, .right = 26 });
    try c.labelStyled(rect(label.x, label.y + 2, label.w, 19), if (all) s.tr("All projects", "全部项目") else pr.Name, .{ .px = 12.5, .color = c.palette.text, .ellipsis = true });
    try c.labelStyled(rect(label.x, label.y + 20, label.w, 17), if (all) s.tr("Allow tasks across projects", "允许跨项目调度") else pr.Path, .{ .px = 11, .color = c.palette.text_muted, .ellipsis = true });
    if (selected) try c.icon(.check, rect(r.right() - 21, r.y + 13, 14, 14), c.palette.accent);
    if (hit.clicked) try f.selectProject(pr, c);
}

fn projects(c: *C, bounds: Rect) !void {
    const s: *bot.State = @ptrCast(@alignCast(c.user_data.?));
    const f = &s.form;
    const search_id = id("bot.picker.search");
    if (c.layer.interactive and c.layer.trap != c.layout.focus_trap) c.layer.initial_focus = search_id;
    const r = bounds.inset(.all(7));
    const input = rect(r.x, r.y, r.w, 30);
    try inputBackground(c, search_id, input, input.h * 0.5);
    const result = try w.textInput(c, search_id, input, &f.search, .{
        .placeholder = s.tr("Search projects or paths", "搜索项目或路径"),
        .leading_inset = 24,
        .borderless = true,
        .font = .{ .px = 12.5 },
    });
    try c.icon(.search, rect(input.x + 11, input.y + 8, 14, 14), c.palette.icon_muted);
    const query = std.mem.trim(u8, f.search.text(), " \r\n\t");
    var rows: std.ArrayList(p.Project) = .empty;
    if (!f.draft.invalidated and std.ascii.findIgnoreCase(s.tr("All projects", "全部项目"), query) != null) try rows.append(c.temp(), .{});
    for (s.data.projects) |pr| {
        if (!bot.availableProject(pr)) continue;
        if (std.ascii.findIgnoreCase(pr.Name, query) != null or std.ascii.findIgnoreCase(pr.Path, query) != null)
            try rows.append(c.temp(), pr);
    }
    const area = r.inset(.{ .top = 35 });
    const n = rows.items.len;
    if (result.changed or (f.cursor orelse 0) >= n) {
        f.list.scrollTo(0);
        f.cursor = null;
    }
    if (n == 0) return c.label(area, s.tr("No matching projects", "暂无匹配的项目"), 12.5, c.palette.text_muted, true);
    try f.list.setItemCount(n);
    f.list.setViewportHeight(area.h);
    for (c.events.items) |ev| {
        if (ev.target != search_id or ev.input != .key or f.search.ime_range != null) continue;
        const cursor = switch (ev.input.key.code) {
            .down => if (f.cursor) |i| (i + 1) % n else 0,
            .up => if (f.cursor) |i| (i + n - 1) % n else n - 1,
            else => continue,
        };
        f.cursor = cursor;
        const top = f.list.rowOffset(cursor);
        const bottom = f.list.rowOffset(cursor + 1);
        if (top < f.list.scroll_y) f.list.scrollTo(top) else if (bottom > f.list.scroll_y + area.h) f.list.scrollTo(bottom - area.h);
        c.requestFrame();
    }
    if (result.submitted) try f.selectProject(rows.items[f.cursor orelse 0], c);
    var options = Projects{ .s = s, .rows = rows.items };
    const saved = c.user_data;
    c.user_data = &options;
    defer c.user_data = saved;
    try w.virtualListView(c, id("bot.picker.results"), area, &f.list, n, paintProject);
}

fn capabilities(c: *C, s: *bot.State, model: ?p.BotModel) !Str {
    const m = model orelse return if (s.form.draft.model.model_id.len == 0)
        s.tr("No model · manual dispatch only", "未选模型，仅支持手动派单")
    else
        s.tr("Model no longer available", "模型已下架或停用");
    if (std.mem.eql(u8, m.unavailable, "InvalidEndpoint")) return s.tr("Check the provider URL", "请检查供应商的接口地址");
    if (m.unavailable.len != 0) return std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ s.tr("Unavailable", "不可用"), m.unavailable });
    const tools = if (m.tool_calling) |ok| (if (ok) s.tr("Tools", "工具调用") else s.tr("Chat only", "仅对话")) else s.tr("Tools unverified", "工具能力待验证");
    const window = if (m.context_window > 0) try std.fmt.allocPrint(c.temp(), "  ·  {d}K", .{@max(1, @divTrunc(m.context_window, 1000))}) else "";
    return std.fmt.allocPrint(c.temp(), "{s}{s}{s}", .{ tools, if (m.input_images) s.tr("  ·  Vision", "  ·  图片") else "", window });
}

fn effortLabel(s: *const bot.State, effort: Str) Str {
    inline for (.{
        .{ "default", "Default", "默认" },
        .{ "none", "Off", "关闭" },
        .{ "minimal", "Minimal", "最低" },
        .{ "low", "Low", "低" },
        .{ "medium", "Medium", "中" },
        .{ "high", "High", "高" },
        .{ "xhigh", "Extra high", "极高" },
        .{ "max", "Max", "最大" },
        .{ "ultra", "Ultra", "极致" },
        .{ "persistent", "Persistent", "持续" },
    }) |level| if (std.ascii.eqlIgnoreCase(effort, level[0])) return s.tr(level[1], level[2]);
    return effort;
}

fn inputBackground(c: *C, key: u64, r: Rect, radius: f32) !void {
    const pal = c.palette;
    const hover = try c.tween(w.childId(key, 777), if (c.hovered == key) 1 else 0, 0.14, .softEase);
    const focus = try c.tween(w.childId(key, 778), if (c.layout.focused == key) 1 else 0, 0.16, .softEase);
    const fill = ui.theme.mixSurface(ui.glass.glassControlBg(pal, false), ui.glass.glassHoverBg(pal), @max(hover, focus));
    const edge = ui.theme.mix(ui.theme.mix(controls.rim(pal), pal.border_strong, hover), pal.focus, focus);
    if (focus > 0) try c.box(r.inset(.all(-2)), radius + 2, ui.theme.withAlpha(pal.focus, 0.13 * focus));
    try c.border(r, radius, fill, edge, 1);
}

fn field(c: *C, r: Rect, y: f32, label_w: f32, label: Str) !Rect {
    const field_h: f32 = w.ControlMetrics.regular;
    try c.labelWeight(rect(r.x, y, label_w - 6, field_h), label, 12, .medium, c.palette.text_muted, false);
    return rect(r.x + label_w, y, r.w - label_w, field_h);
}

fn iconButton(c: *C, key: u64, r: Rect, icon: w.IconId, tip: Str) !bool {
    const hit = try controls.shellButton(c, key, r);
    const ink = if (icon == .trash and hit.hovered) c.palette.danger else c.palette.icon_muted;
    try c.icon(icon, controls.centered(r, 15, 15), ink);
    if (hit.hovered) try hintAfterHover(c, r, tip);
    return hit.clicked;
}

fn hintAfterHover(c: *C, r: Rect, tip: Str) !void {
    const elapsed = c.now - c.hover_since;
    if (elapsed >= 0.5) try w.tooltip(c, r, tip) else c.scheduleWake(0.5 - elapsed);
}

fn modelField(c: *C, r: Rect, s: *bot.State) !void {
    const f = &s.form;
    const picker = s.data.picker_state orelse return;
    var frame = settings.Frame{ .s = picker, .c = c };
    const ref = f.draft.model;
    const key = id("bot.settings.model");
    const choice = try settings.model_picker.field(&frame, key, r, .{
        .source = ref.source,
        .provider = ref.provider_id,
        .model = ref.model_id,
    }, .{ .empty_label = s.tr("Choose model", "选择模型"), .direct_models = s.data.state.models });
    if (choice) |pick| {
        try f.chooseModel(pick.directRef());
        c.requestFrame();
    }
    for (frame.actions.items) |action| switch (action) {
        .toggle_favorite_model => |pick| s.emit(.{ .toggle_favorite = pick.directRef() }),
        .select_tab => s.emit(.manage_providers),
        else => {},
    };
}

fn edits(c: *C, r: Rect, s: *bot.State, model: ?p.BotModel, unavailable: bool) !void {
    const f = &s.form;
    const levels: []const Str = if (model) |m| m.efforts orelse &.{} else &.{};
    const label_w: f32 = if (s.language == .zh_CN) 73 else 88;
    const row_h: f32 = 42;
    var y = r.y;
    const name_id = id("bot.settings.name");
    if (f.focus_input and s.open) {
        f.focus_input = false;
        c.layer.initial_focus = name_id;
        if (c.layer.trap == null) c.layout.focused = name_id;
    }
    const name = try field(c, r, y, label_w, s.tr("Name", "名称"));
    try inputBackground(c, name_id, name, name.h * 0.5);
    _ = try w.textInput(c, name_id, name.inset(.symmetric(4, 0)), &f.name, .{
        .placeholder = s.tr("e.g. Code reviewer", "例如，代码审查助手"),
        .font = .{ .px = 12.5 },
        .borderless = true,
        .read_only = s.data.busy,
    });
    y += row_h;
    const scope = try field(c, r, y, label_w, s.tr("Scope", "管理范围"));
    const scope_label = if (f.draft.invalidated) s.tr("Choose a new project", "原项目已移除，请重选") else s.projectName(f.draft.project_id);
    const mark: settings.model_picker.Mark = .{ .icon = if (f.draft.invalidated) .circle_alert else if (f.draft.project_id.len == 0) .globe else .folder };
    if (try settings.model_picker.trigger(c, id("bot.settings.scope"), scope, scope_label, mark, f.scope_open)) {
        try f.search.setText("");
        f.list.scrollTo(0);
        f.cursor = null;
        f.scope_open = !f.scope_open;
        c.requestFrame();
    }
    var count: usize = @intFromBool(!f.draft.invalidated);
    for (s.data.projects) |pr| {
        if (bot.availableProject(pr)) count += 1;
        if (count >= 5) break;
    }
    _ = try w.popover(c, id("bot.scope.popup"), scope, .{
        .w = scope.w,
        .h = 49 + 42 * wb.num(@max(1, count)),
        .manual_navigation = true,
    }, &f.scope_open, projects);
    y += row_h;
    const model_r = try field(c, r, y, label_w, s.tr("Model", "决策模型"));
    const with_model = f.draft.model.model_id.len > 0;
    const progress = try c.tweenInteractive(id("bot.model.reveal"), if (with_model) 1 else 0, 0.18, .softEase);
    const gap: f32 = w.ControlMetrics.glass_gap;
    const clear_s: f32 = w.ControlMetrics.regular;
    const test_w: f32 = if (model_r.w > 280) 70 else 52;
    try modelField(c, model_r.inset(.{ .right = (test_w + clear_s + gap * 2) * progress }), s);
    if (with_model and progress > 0.05) {
        const first = c.scene.items.items.len;
        const clips = c.scene.clips.items.len;
        const test_r = model_r.inset(.{ .left = model_r.w - test_w });
        if (try iconButton(c, id("bot.settings.clear"), rect(test_r.x - gap - clear_s, y, clear_s, clear_s), .x, s.tr("Clear model and use manual dispatch", "清除模型，仅手动派单"))) {
            try f.chooseModel(.{});
            c.requestFrame();
        }
        const testing = f.tested and s.data.busy and !s.data.saving and !s.data.loading;
        if (try controls.glassButtonState(c, id("bot.settings.test"), test_r, s.tr("Test", "测试"), if (test_w >= 70) .flask_conical else null, !unavailable and !s.data.busy and !s.data.loading, testing)) {
            f.tested = true;
            s.emit(.{ .test_model = f.choice() });
        }
        if (progress < 1) c.scene.applyPoseAndOpacity(first, clips, 0, 0, 1, 1, 0, 0, progress);
        if (c.hovered == id("bot.settings.test")) try hintAfterHover(c, test_r, s.tr("Test with a short request. Model usage may be billed.", "发送简短测试请求，可能消耗模型额度。"));
    }
    const has_result = f.tested and s.data.test_ref != null and s.data.test_ref.?.eql(f.draft.model) and s.data.test_message.len > 0;
    const feedback = try c.tweenFade(id("bot.test.feedback"), if (has_result) 1 else 0, 0.16, .softEase);
    const hint = rect(model_r.x, y + 34, model_r.w, 19);
    const ink = if (unavailable) c.palette.warning else c.palette.text_muted;
    const result_ink = if (s.data.test_ok) c.palette.success else c.palette.danger;
    const info = if (has_result) s.data.test_message else try capabilities(c, s, model);
    try c.labelStyled(hint, info, .{ .px = 11.5, .color = ui.theme.mix(ink, result_ink, feedback), .ellipsis = true });
    if (has_result and hint.contains(c.pointer) and c.layer.trap == c.layout.focus_trap) try hintAfterHover(c, hint, info);
    y += row_h + 20;
    const reveal = try c.tweenInteractive(id("bot.effort.reveal"), if (levels.len > 0) 1 else 0, 0.18, .softEase);
    if (levels.len > 0 and reveal > 0.01) {
        const names = try c.temp().alloc(Str, levels.len + 1);
        names[0] = s.tr("Automatic", "自动");
        var selected: usize = 0;
        for (levels, 1..) |effort, i| {
            names[i] = effortLabel(s, effort);
            if (std.mem.eql(u8, effort, f.draft.effort)) selected = i;
        }
        const first = c.scene.items.items.len;
        const clips = c.scene.clips.items.len;
        const effort_r = try field(c, r, y, label_w, s.tr("Reasoning", "推理强度"));
        const key = id("bot.settings.effort");
        if (try settings.model_picker.trigger(c, key, effort_r, names[selected], .{ .icon = .brain }, f.effort_open)) {
            f.effort_open = !f.effort_open;
            c.requestFrame();
        }
        const result = try w.contextMenu(c, key, effort_r, names, selected, &f.effort_open);
        if (result.changed) {
            f.draft.effort = if (result.index == 0) "" else try f.pool.allocator().dupe(u8, levels[result.index - 1]);
            f.tested = false;
            c.requestFrame();
        }
        if (reveal < 1) c.scene.applyPoseAndOpacity(first, clips, 0, 0, 1, 1, 0, 0, reveal);
    }
    y += row_h * reveal;
    var instruction_r = try field(c, r, y, label_w, s.tr("Instructions", "工作指令"));
    instruction_r.h = @max(32, r.bottom() - y);
    const instruction_id = id("bot.settings.instructions");
    try inputBackground(c, instruction_id, instruction_r, 12);
    _ = try w.textArea(c, instruction_id, instruction_r, &f.instructions, .{
        .placeholder = s.tr("How should this bot plan tasks and report results?", "希望 Bot 如何安排任务、汇总结果？"),
        .font = .{ .px = 12.5 },
        .borderless = true,
        .read_only = s.data.busy,
    });
}

fn avatarPicker(c: *C, r: Rect) !void {
    const s: *bot.State = @ptrCast(@alignCast(c.user_data.?));
    const f = &s.form;
    const grid = r.inset(.all(9));
    const size = grid.w / 6;
    for (std.enums.values(p.Bot.Symbol), 0..) |symbol, index| {
        const name = if (symbol == .bot) "" else @tagName(symbol);
        const current = std.mem.eql(u8, f.draft.avatar, name) or (symbol == .bot and std.mem.eql(u8, f.draft.avatar, "bot"));
        const key = w.childId(id("bot.avatar.symbol"), index);
        const tile = rect(grid.x + wb.num(index % 6) * size, grid.y + wb.num(index / 6) * size, size, size).inset(.all(1));
        const hit = try controls.shellButton(c, key, tile);
        const bump = try c.springWith(w.childId(key, 778), 0.20, 0.08, 0.01, if (hit.pressed) -1 else if (hit.hovered or current) 1 else 0);
        if (current) try ui.glass.paintGlassRowHighlight(c, tile, 8, 1, 1);
        const icon = std.meta.stringToEnum(w.IconId, @tagName(symbol)).?;
        try c.icon(icon, controls.centered(tile, 18 + 2 * bump, 18 + 2 * bump), if (current) c.palette.accent else c.palette.icon_muted);
        if (hit.clicked) {
            f.draft.avatar = name;
            f.photo_path = "";
            f.avatar_open = false;
            c.requestFrame();
        }
    }
    if (try controls.glassButton(c, id("bot.avatar.file"), rect(grid.x, grid.bottom() - 30, grid.w, 30), s.tr("Choose local image…", "选择本地图片…"), .image, !s.data.busy)) {
        f.avatar_open = false;
        s.emit(.choose_avatar);
        c.requestFrame();
    }
}

fn avatar(c: *C, r: Rect, s: *bot.State) !void {
    const f = &s.form;
    const key = id("bot.settings.avatar");
    const hit = try c.control(key, r, true);
    const hot = try c.springWith(w.childId(key, 1), 0.22, 0.10, 0.01, if (hit.pressed) -1 else if (hit.hovered or f.avatar_open) 1 else 0);
    const changed = try c.memory(w.childId(key, 2));
    const hash: usize = @truncate(id(f.draft.avatar));
    if (changed.index != hash) {
        changed.index = hash;
        if (changed.flag) changed.tween = .init(0, 1, 0.18, .softEase);
    }
    changed.flag = true;
    const reveal = try c.tweenInteractive(w.childId(key, 2), 1, 0.18, .softEase);
    if (hit.focused and c.focus_visible) try c.border(r.inset(.all(-3)), 19, @splat(0), c.palette.focus, 1.5);
    try wb.bot.paintAvatar(c, r.inset(.all(3 * (1 - reveal) - hot)), .{ .state = s.data.state, .data_dir = s.data.data_dir }, f.draft, s.data.images, f.photo_path);
    const badge = rect(r.right() - 11, r.bottom() - 11, 14, 14);
    try c.border(badge, 7, c.palette.panel_opaque, controls.rim(c.palette), 1 / c.scale);
    try c.icon(.pencil, badge.inset(.all(3)), c.palette.text);
    if (hit.hovered and !f.avatar_open) try hintAfterHover(c, r, s.tr("Change avatar", "更换头像"));
    if (hit.clicked and !s.data.busy) {
        f.avatar_open = !f.avatar_open;
        c.requestFrame();
    }
    _ = try w.popover(c, id("bot.avatar.popup"), r, .{ .w = 234, .h = 128 }, &f.avatar_open, avatarPicker);
}

fn removePrompt(c: *C, r: Rect) !void {
    const s: *bot.State = @ptrCast(@alignCast(c.user_data.?));
    const body = r.inset(.all(20));
    const badge = rect(body.x, body.y, 28, 28);
    try c.border(badge, 8, ui.theme.withAlpha(c.palette.danger, if (c.palette.dark) 0.18 else 0.12), ui.theme.withAlpha(c.palette.danger, 0.34), 1 / c.scale);
    try c.icon(.trash, controls.centered(badge, 15, 15), c.palette.danger);
    try c.labelWeight(rect(badge.right() + 10, body.y, @max(0, body.right() - badge.right() - 10), 28), s.tr("Delete this bot?", "删除这个 Bot？"), 15, w.numericWeight(640), c.palette.text, false);
    try c.label(rect(body.x, body.y + 38, body.w, 34), s.tr("Projects and their threads will be kept.", "项目及项目中的线程会保留。"), 12.5, c.palette.text_muted, false);
    const actions = rect(body.x, body.bottom() - w.ControlMetrics.regular, body.w, w.ControlMetrics.regular);
    if (try controls.glassButton(c, id("bot.delete.cancel"), controls.column(actions, 0, 2, 8), s.tr("Cancel", "取消"), null, !s.data.busy)) {
        s.form.remove_open = false;
        c.requestFrame();
    }
    if (try controls.dangerGlassButton(c, id("bot.delete.confirm"), controls.column(actions, 1, 2, 8), s.tr("Delete", "确认删除"), .trash, !s.data.busy))
        s.emit(.{ .delete = s.form.draft.id });
}

pub fn paint(c: *C, bounds: Rect, s: *bot.State) !void {
    const f = &s.form;
    const r = bounds.inset(.symmetric(18, 0));
    const editing = f.draft.id.len > 0;
    const running = editing and s.running();
    if (!s.open) {
        f.avatar_open = false;
        f.scope_open = false;
        f.remove_open = false;
        f.effort_open = false;
        if (s.data.picker_state) |picker| {
            if (picker.menu == id("bot.settings.model")) picker.menu = null;
        }
    }
    const hdr_gap: f32 = w.ControlMetrics.glass_gap;
    const close_r = rect(r.right() - 28, r.y + 13, 28, 28);
    const remove_r = rect(close_r.x - hdr_gap - 28, r.y + 13, 28, 28);
    try avatar(c, rect(r.x, r.y + 12, 30, 30), s);
    const title_right = if (editing) remove_r.x - 8 else close_r.x - 8;
    try c.labelWeight(rect(r.x + 42, r.y, @max(0, title_right - (r.x + 42)), 54), if (editing) s.tr("Bot settings", "Bot 设置") else s.tr("New bot", "新建 Bot"), 14.5, .semibold, c.palette.text, false);
    if (editing) {
        if (!s.data.busy and !running and try iconButton(c, id("bot.settings.delete"), remove_r, .trash, s.tr("Delete bot", "删除 Bot"))) {
            f.remove_open = !f.remove_open;
            c.requestFrame();
        }
        if (running) f.remove_open = false;
        const rm_r = controls.centered(c.viewport, @min(420, c.viewport.w - 24), 166);
        _ = try w.glassModal(c, c.viewport, rm_r, .{
            .id = id("bot.remove.modal"),
            .open = &f.remove_open,
            .radius = 14,
            .dialog_material = true,
            .content = removePrompt,
        });
    }
    if (try iconButton(c, id("bot.settings.close"), close_r, .x, s.tr("Close", "关闭"))) {
        s.open = false;
        c.requestFrame();
    }
    const selected = for (s.data.state.models) |model| {
        if (model.ref.eql(f.draft.model)) break model;
    } else null;
    const unavailable = if (selected) |m| m.unavailable.len > 0 else f.draft.model.model_id.len > 0;
    const initial = f.choice();
    const changed_scope = if (s.selected()) |saved| editing and
        (saved.invalidated or !std.mem.eql(u8, saved.project_id, initial.project_id)) else false;
    const status: Str = if (running)
        s.tr("Wait for active tasks before saving.", "任务进行中，请等任务结束后再保存。")
    else if (initial.name.len > 200)
        s.tr("Name exceeds 200 bytes.", "名称超过 200 字节。")
    else if (initial.instructions.len > 16384)
        s.tr("Instructions exceed 16 KB.", "工作指令超过 16 KB。")
    else if (changed_scope and !initial.invalidated)
        s.tr("Changing scope starts a new chat and stops the old routines.", "更改管理范围将开启新对话，并停止原对话的例行任务。")
    else
        "";
    const footer_y = r.bottom() - 52;
    const extra = 22 * try c.tweenInteractive(id("bot.status.reveal"), if (status.len > 0) 1 else 0, 0.16, .softEase);
    try edits(c, r.inset(.{ .top = 61, .bottom = 66 + extra }), s, selected, unavailable);
    if (status.len > 0) try c.label(rect(r.x, footer_y - 26, r.w, 21), status, 11.5, c.palette.warning, false);
    try w.divider(c, rect(r.x, footer_y, r.w, 1), false);
    const btn_h: f32 = w.ControlMetrics.regular;
    const y = footer_y + (52 - btn_h) * 0.5;
    const save_r = rect(r.right() - 76, y, 76, btn_h);
    const cancel_r = rect(save_r.x - hdr_gap - 68, y, 68, btn_h);
    const providers = rect(r.x, y, @min(108, @max(0, cancel_r.x - r.x - hdr_gap)), btn_h);
    const manage = try controls.shellButton(c, id("bot.settings.providers"), providers);
    try c.icon(.layers, rect(providers.x + 8, y + (btn_h - 14) * 0.5, 14, 14), c.palette.icon_muted);
    try c.label(providers.inset(.{ .left = 28, .right = 6 }), s.tr("Providers", "管理供应商"), 12, c.palette.text_muted, false);
    if (manage.clicked) s.emit(.manage_providers);
    if (try controls.glassButton(c, id("bot.settings.cancel"), cancel_r, s.tr("Cancel", "取消"), null, !s.data.busy)) {
        s.open = false;
        c.requestFrame();
    }
    const value = f.choice();
    const enabled = !s.data.busy and !s.data.loading and !running and value.name.len > 0 and value.name.len <= 200 and
        value.instructions.len <= 16384 and !value.invalidated and !unavailable;
    const label = if (editing) s.tr("Save", "保存") else s.tr("Create", "创建");
    if (try controls.accentButtonState(c, id("bot.settings.save"), save_r, label, null, enabled, s.data.saving))
        s.emit(.{ .save = value });
}

test "Bot settings retain their own model, project and editor data across snapshots" {
    const t = std.testing;
    var f = try Form.init(t.allocator);
    defer f.deinit();
    var memory = "source".*;
    try f.open(.{
        .id = &memory,
        .avatar = &memory,
        .project_id = &memory,
        .name = &memory,
        .instructions = &memory,
        .model = .{ .provider_id = &memory, .model_id = "org/coder" },
        .effort = "high",
        .version = 4,
        .invalidated = true,
    });
    @memset(&memory, 0);
    const draft = f.choice();
    for ([_]Str{ draft.id, draft.avatar, draft.name, draft.project_id, draft.instructions, draft.model.provider_id }) |value| try t.expectEqualStrings("source", value);
    try t.expect(draft.invalidated and draft.version == 4);
    try f.chooseModel(draft.model);
    try t.expectEqualStrings("high", f.choice().effort);
    try f.chooseModel(.{ .provider_id = "another", .model_id = "org/coder" });
    try t.expectEqualStrings("", f.choice().effort);
    try f.open(null);
    try t.expect(f.choice().model.model_id.len == 0 and !f.choice().invalidated);
}

const Harness = struct {
    saved: bool = false,
    deleted: bool = false,

    fn draw(c: *C, r: Rect) !void {
        const state: *bot.State = @ptrCast(@alignCast(c.user_data.?));
        try paint(c, r, state);
    }
    fn modal(c: *C, r: Rect) !void {
        const s: *bot.State = @ptrCast(@alignCast(c.user_data.?));
        _ = try w.glassModal(c, r, controls.centered(r, 512, 376), .{
            .id = id("bot.dialog"),
            .open = &s.open,
            .dialog_material = true,
            .content = bot.body,
        });
    }
    fn click(tester: *ui.tester.Tester, key: u64) !void {
        for (tester.ctx.layout.hitRegions()) |hit| {
            if (hit.id != key) continue;
            const target = hit.rect.intersect(hit.clip);
            try std.testing.expect(!target.isEmpty());
            try tester.click(target.x + target.w / 2, target.y + target.h / 2);
            try tester.frame();
            try tester.frame();
            return;
        }
        return error.MissingRegion;
    }
    fn action(ctx: ?*anyopaque, event: bot.Action) void {
        const h: *Harness = @ptrCast(@alignCast(ctx.?));
        switch (event) {
            .save => |value| h.saved = std.mem.eql(u8, value.project_id, "new") and !value.invalidated and value.model.model_id.len == 0,
            .delete => |key| h.deleted = std.mem.eql(u8, key, "bot1"),
            else => {},
        }
    }
};

test "Bot model picker accepts keyboard search and distinguishes providers in a narrow panel" {
    const t = std.testing;
    var s = try bot.State.init(t.allocator);
    defer s.deinit();
    s.language = .zh_CN;
    var picker_state = settings.SettingsState.init(t.allocator);
    defer picker_state.deinit();
    s.data.picker_state = &picker_state;
    const models = [_]p.BotModel{
        .{ .ref = .{ .provider_id = "one", .model_id = "team/model" } },
        .{ .ref = .{ .provider_id = "two", .model_id = "team/model" }, .efforts = &.{"high"} },
    };
    s.data.state.models = &models;
    try s.edit(null);
    const tester = try ui.tester.Tester.init(t.allocator, 360, 410, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    tester.setView(Harness.draw, &s);
    try tester.frame();
    try tester.textInput("测试 Bot");
    try tester.frame();
    try Harness.click(tester, id("bot.settings.model"));
    try t.expect(picker_state.menu == id("bot.settings.model"));
    try tester.textInput("TWO");
    try tester.frame();
    try tester.keyDown(.enter, .{});
    try tester.frame();
    try tester.frame();
    try t.expect(picker_state.menu == null);
    try t.expect(s.form.choice().model.eql(models[1].ref));
    try t.expectEqualStrings("测试 Bot", s.form.choice().name);
    try Harness.click(tester, id("bot.settings.effort"));
    try tester.keyDown(.down, .{});
    try tester.frame();
    try tester.keyDown(.enter, .{});
    try tester.frame();
    try t.expectEqualStrings("high", s.form.choice().effort);
    try Harness.click(tester, id("bot.settings.clear"));
    try t.expect(s.form.choice().model.model_id.len == 0 and s.form.choice().effort.len == 0);
    try Harness.click(tester, id("bot.settings.model"));
    try tester.textInput("not-in-the-catalog");
    try tester.frame();
    try tester.keyDown(.enter, .{});
    try tester.frame();
    try t.expect(s.form.choice().model.model_id.len == 0);
}

test "Bot avatar and searchable popovers are scoped to the draft and settle at rest" {
    const t = std.testing;
    var s = try bot.State.init(t.allocator);
    defer s.deinit();
    var picker = settings.SettingsState.init(t.allocator);
    defer picker.deinit();
    s.data.picker_state = &picker;
    const tester = try ui.tester.Tester.init(t.allocator, 740, 560, false);
    defer tester.deinit();
    tester.setView(Harness.modal, &s);
    try tester.frame();
    const original = p.Bot{ .id = "b", .name = "Review", .avatar = "code" };
    try s.edit(original);
    try tester.advance(16);
    try t.expect(tester.frameRequested());
    for (0..20) |_| try tester.advance(16);
    try Harness.click(tester, id("bot.settings.avatar"));
    try t.expect(s.form.avatar_open and tester.frameRequested());
    for (0..20) |_| try tester.advance(16);
    try Harness.click(tester, w.childId(id("bot.avatar.symbol"), @backingInt(p.Bot.Symbol.rocket)));
    try t.expectEqualStrings("rocket", s.form.choice().avatar);
    try t.expect(!s.form.avatar_open);
    for (0..20) |_| try tester.advance(16);
    for ([_]u64{ id("bot.settings.scope"), id("bot.settings.model"), id("bot.settings.avatar") }) |key| {
        try Harness.click(tester, key);
        for (0..20) |_| try tester.advance(16);
        try tester.keyDown(.escape, .{});
        for (0..20) |_| try tester.advance(16);
        try t.expect(s.open and !s.form.scope_open and !s.form.avatar_open and picker.menu == null);
        try t.expect(tester.ctx.layout.focused == key);
    }
    try tester.moveMouse(1, 1);
    for (0..40) |_| try tester.advance(16);
    try t.expect(!tester.frameRequested() and tester.ctx.next_wake_at == 0);
    try Harness.click(tester, id("bot.settings.cancel"));
    try t.expect(!s.open and tester.frameRequested());
    for (0..20) |_| try tester.advance(16);
    try t.expect(!tester.frameRequested());
    try s.edit(original);
    try t.expectEqualStrings("code", s.form.choice().avatar);
}

test "Invalidated Bot must choose an active project, can save without a model and must confirm deletion" {
    const t = std.testing;
    var s = try bot.State.init(t.allocator);
    defer s.deinit();
    var h = Harness{};
    s.on_action = Harness.action;
    s.action_context = &h;
    s.data.projects = &.{
        .{ .ID = "old", .Name = "Archived", .Archived = true },
        .{ .ID = "__dag_headless__", .Name = "Headless" },
        .{ .ID = "new", .Name = "Active" },
    };
    try s.edit(.{ .id = "bot1", .name = "Engineering", .project_id = "gone", .invalidated = true });
    const tester = try ui.tester.Tester.init(t.allocator, 640, 500, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    tester.setView(Harness.draw, &s);
    try tester.frame();
    try Harness.click(tester, id("bot.settings.scope"));
    try t.expect(s.form.choice().invalidated);
    try tester.keyDown(.enter, .{});
    try tester.frame();
    try tester.frame();
    try t.expectEqualStrings("new", s.form.choice().project_id);
    s.data.state.busy = true;
    try tester.frame();
    try t.expectError(error.MissingRegion, Harness.click(tester, id("bot.settings.save")));
    try t.expect(!h.saved);
    s.data.state.busy = false;
    try tester.frame();
    try Harness.click(tester, id("bot.settings.save"));
    try t.expect(h.saved);
    try Harness.click(tester, id("bot.settings.delete"));
    try Harness.click(tester, id("bot.delete.cancel"));
    try t.expect(!h.deleted);
    try Harness.click(tester, id("bot.settings.delete"));
    try Harness.click(tester, id("bot.delete.confirm"));
    try t.expect(h.deleted);
}
