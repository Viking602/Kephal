//! A scheduled prompt belongs to the selected Bot conversation.
const std = @import("std");
const core = @import("core");
const ui = @import("ui");
const Routine = @import("app").protocol.BotRoutine;
const bot = @import("mod.zig");
const w = ui.widgets;
const C = w.UiContext;
const Rect = w.Rect;
const rect = w.rect;
const id = bot.id;
const Str = []const u8;
const Editor = core.editor_core.EditorCore;
const List = core.virtual_list.VirtualList;
const fmt = std.fmt.allocPrint;
const units = [_]i64{ 1, 60, 3600 };

fn durationUnit(seconds: i64) usize {
    return if (@mod(seconds, 3600) == 0) 2 else if (@mod(seconds, 60) == 0) 1 else 0;
}

fn weekdays(s: *const bot.State) []const Str {
    return if (s.language == .zh_CN) &.{ "周一", "周二", "周三", "周四", "周五", "周六", "周日" } else &.{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" };
}

pub const Form = struct {
    allocator: std.mem.Allocator,
    list: List,
    mode: enum { list, edit, remove } = .list,
    name: Editor,
    prompt: Editor,
    when: Editor,
    target: Str = "",
    version: i64 = 0,
    kind: Routine.Kind = .daily,
    unit: usize = 1,
    day: usize = 0,
    menu: bool = false,
    focus_name: bool = false,

    pub fn init(a: std.mem.Allocator) !Form {
        var name = try Editor.init(a, .{ .multiline = false });
        errdefer name.deinit();
        var when = try Editor.init(a, .{ .multiline = false });
        errdefer when.deinit();
        var list = List.init(a);
        list.setEstimatedHeight(96);
        return .{ .allocator = a, .name = name, .when = when, .prompt = try Editor.init(a, .{}), .list = list };
    }

    pub fn deinit(f: *Form) void {
        f.allocator.free(f.target);
        f.list.deinit();
        f.name.deinit();
        f.when.deinit();
        f.prompt.deinit();
    }

    pub fn showList(f: *Form) void {
        f.mode = .list;
        f.menu = false;
    }

    pub fn open(f: *Form, current: ?Routine) !void {
        const job = current orelse Routine{ .time = "09:00" };
        const target = try f.allocator.dupe(u8, job.id);
        errdefer f.allocator.free(target);
        try f.name.setText(job.name);
        try f.prompt.setText(job.prompt);
        f.kind = job.kind;
        f.day = std.math.clamp(job.weekday, 1, 7) - 1;
        f.unit = durationUnit(job.seconds);
        var buffer: [24]u8 = undefined;
        try f.when.setText(if (f.interval()) try std.fmt.bufPrint(&buffer, "{d}", .{@divTrunc(job.seconds, units[f.unit])}) else job.time);
        f.allocator.free(f.target);
        f.target = target;
        f.version = job.version;
        f.menu = false;
        f.focus_name = true;
        f.mode = .edit;
    }

    fn interval(f: *const Form) bool {
        return f.kind == .after or f.kind == .every;
    }

    fn choice(f: *Form) Routine {
        const text = std.mem.trim(u8, f.when.text(), " \t");
        return .{
            .id = f.target,
            .version = f.version,
            .name = std.mem.trim(u8, f.name.text(), " \t"),
            .prompt = std.mem.trim(u8, f.prompt.text(), " \t\r\n"),
            .kind = f.kind,
            .seconds = if (f.interval()) (std.fmt.parseInt(i64, text, 10) catch 0) *| units[f.unit] else 0,
            .time = if (f.interval()) "" else text,
            .weekday = if (f.kind == .weekly) @intCast(1 + f.day) else 1,
        };
    }
};

fn cadence(s: *const bot.State, ar: std.mem.Allocator, job: Routine) !Str {
    const u = durationUnit(job.seconds);
    const suffix = ([_]Str{ s.tr("s", " 秒"), s.tr("min", " 分钟"), s.tr("h", " 小时") })[u];
    const n = @divTrunc(job.seconds, units[u]);
    return switch (job.kind) {
        .at => job.time,
        .after => fmt(ar, "{s}{d}{s}{s}", .{ s.tr("After ", ""), n, suffix, s.tr("", "后执行一次") }),
        .every => fmt(ar, "{s}{d}{s}", .{ s.tr("Every ", "每 "), n, suffix }),
        .daily => fmt(ar, "{s} {s}", .{ s.tr("Daily", "每天"), job.time }),
        .weekly => fmt(ar, "{s} {s}", .{ weekdays(s)[std.math.clamp(job.weekday, 1, 7) - 1], job.time }),
    };
}

fn row(c: *C, i: usize, area: Rect) !void {
    const s: *bot.State = @ptrCast(@alignCast(c.user_data.?));
    const job = s.data.state.routines[i];
    const p = c.palette;
    const r = area.inset(.{ .left = 4, .right = 10, .top = 5, .bottom = 5 });
    const key = std.hash.Wyhash.hash(id("bot.routine.row"), job.id);
    const ar = c.temp();
    const eq = std.mem.eql;
    const active = job.state == .active;
    const running = eq(u8, job.last_status, "running") or eq(u8, job.last_status, "queued");
    const failed = eq(u8, job.last_status, "failed") or eq(u8, job.last_status, "partial") or eq(u8, job.last_status, "interrupted");
    const last = @import("app").i18n.routineStatus(s.language, job.last_status, s.data.state.approval != null);
    const status = switch (job.state) {
        .active => try fmt(ar, "{s} {s}", .{ s.tr("Next", "下次执行"), job.next_local }),
        .paused => s.tr("Paused", "已暂停"),
        .finished => last,
    };
    const last_run = if (job.last_local.len == 0) last else if (job.state == .finished)
        try fmt(ar, "{s} {s}", .{ s.tr("Triggered", "触发时间"), job.last_local })
    else
        try fmt(ar, "{s} {s} · {s}", .{ s.tr("Last trigger", "上次触发"), job.last_local, last });
    try c.icon(.clock, rect(r.x + 2, r.y + 5, 18, 18), if (active or running) p.accent else p.icon_muted);
    const btn_h: f32 = w.ControlMetrics.compact;
    const btn_gap: f32 = w.ControlMetrics.glass_gap;
    const del_r = rect(r.right() - btn_h, r.y, btn_h, btn_h);
    const edit_r = rect(del_r.x - btn_gap - btn_h, r.y, btn_h, btn_h);
    var next_right = edit_r.x - btn_gap;
    const pause_w: f32 = 68;
    const pause_r = rect(next_right - pause_w, r.y, pause_w, btn_h);
    if (job.state != .finished) next_right = pause_r.x - btn_gap;
    const run_w: f32 = 86;
    const run_r = rect(next_right - run_w, r.y, run_w, btn_h);
    const name = rect(r.x + 30, r.y, @max(0, run_r.x - (r.x + 30) - btn_gap), btn_h);
    try c.labelWeight(name, job.name, 14, .semibold, p.text, false);
    if (c.layout.focus_trap == null and name.contains(c.pointer)) try w.tooltip(c, name, job.prompt);
    const schedule = if (job.state == .finished) s.tr("One-time task", "单次任务") else try cadence(s, ar, job);
    try c.labelStyled(rect(name.x, r.y + 30, r.w - 35, 21), try fmt(ar, "{s}  ·  {s}", .{ schedule, status }), .{ .px = 13, .color = p.text, .tnum = true, .ellipsis = true });
    const result = rect(name.x, r.y + 54, r.w - 35, 20);
    try c.labelStyled(result, last_run, .{ .px = 12, .color = if (failed) p.warning else p.text_muted, .tnum = true, .ellipsis = true });
    if (c.layout.focus_trap == null and eq(u8, job.last_status, "completed") and job.last_result.len != 0 and result.contains(c.pointer)) try w.tooltip(c, result, job.last_result);
    if ((try w.button(c, w.childId(key, 0), run_r, .{
        .label = s.tr("Run now", "立即运行"),
        .variant = .ghost,
        .disabled = running or s.data.busy,
    })).clicked) s.emit(.{ .routine = .{ .action = .run, .value = job } });
    if (job.state != .finished and (try w.button(c, w.childId(key, 1), pause_r, .{
        .label = if (active) s.tr("Pause", "暂停") else s.tr("Resume", "恢复"),
        .variant = .ghost,
        .disabled = s.data.busy,
    })).clicked) s.emit(.{ .routine = .{ .action = if (active) .pause else .@"resume", .value = job } });
    if ((try w.iconButton(c, w.childId(key, 2), edit_r, .pencil, .{
        .tooltip = s.tr("Edit routine", "编辑例行任务"),
        .disabled = s.data.busy,
    })).clicked) {
        try s.routines.open(job);
        c.requestFrame();
    }
    if ((try w.iconButton(c, w.childId(key, 3), del_r, .trash, .{
        .tooltip = s.tr("Delete routine", "删除例行任务"),
        .disabled = s.data.busy,
    })).clicked) {
        try s.routines.open(job);
        s.routines.mode = .remove;
        c.requestFrame();
    }
    try w.divider(c, rect(r.x, r.bottom(), r.w, 1), false);
}

fn fields(c: *C, r: Rect, s: *bot.State) !void {
    const f = &s.routines;
    const p = c.palette;
    const label: f32 = if (s.language == .zh_CN) 76 else 96;
    const x = r.x + label;
    const width = r.w - label;
    const gap: f32 = if (r.h < 275) 42 else 52;
    const field_h: f32 = w.ControlMetrics.regular;
    const names = [_]Str{ s.tr("Name", "任务名称"), s.tr("Schedule", "执行方式"), if (f.interval()) s.tr("Duration", "时长") else s.tr("Local time", "本机时间"), s.tr("Instructions", "任务内容") };
    for (names, 0..) |name, i| try c.label(rect(r.x, r.y + @as(f32, @floatFromInt(i)) * gap, label - 6, field_h), name, 13, p.text_muted, false);
    if (f.focus_name) {
        f.focus_name = false;
        c.layout.focused = id("bot.routine.name");
    }
    _ = try w.textInput(c, id("bot.routine.name"), rect(x, r.y, width, field_h), &f.name, .{
        .placeholder = s.tr("e.g. Project digest", "例如，项目进展简报"),
        .font = .{ .px = 13 },
        .read_only = s.data.busy,
    });
    const kind = try w.segmentedControl(c, id("bot.routine.kind"), rect(x, r.y + gap, width, field_h), &.{
        s.tr("After", "延时一次"),
        s.tr("Once at", "指定时间"),
        s.tr("Interval", "每隔"),
        s.tr("Daily", "每天"),
        s.tr("Weekly", "每周"),
    }, @backingInt(f.kind));
    if (kind.changed and !s.data.busy) {
        const interval = f.interval();
        const fixed = f.kind == .at;
        f.kind = @fromBackingInt(@intCast(kind.index));
        f.menu = false;
        if (interval != f.interval() or fixed != (f.kind == .at)) {
            f.unit = 1;
            try f.when.setText(if (f.interval()) "10" else if (f.kind == .at) "" else "09:00");
        }
        c.requestFrame();
    }
    const when_y = r.y + 2 * gap;
    const unit_width: f32 = if (f.interval() or f.kind == .weekly) 132 else 0;
    _ = try w.textInput(c, id("bot.routine.when"), rect(x, when_y, width - unit_width, field_h), &f.when, .{
        .placeholder = if (f.interval()) s.tr("Amount", "输入数值") else if (f.kind == .at) "YYYY-MM-DD HH:MM" else "HH:MM",
        .font = .{ .px = 13 },
        .read_only = s.data.busy,
    });
    if (unit_width != 0) {
        const selected = if (f.interval()) &f.unit else &f.day;
        const options: []const Str = if (f.interval()) &.{ s.tr("Seconds", "秒"), s.tr("Minutes", "分钟"), s.tr("Hours", "小时") } else weekdays(s);
        const pick = try w.dropdown(c, id("bot.routine.unit"), rect(r.right() - 124, when_y, 124, field_h), options, selected.*, &f.menu);
        if (pick.changed and !s.data.busy) selected.* = pick.index;
    }
    _ = try w.textArea(c, id("bot.routine.prompt"), rect(x, r.y + 3 * gap, width, r.h - 3 * gap), &f.prompt, .{
        .placeholder = s.tr("What should this Bot do each time?", "例如，检查项目里正在进行的线程，汇报需要我确认的事项。"),
        .font = .{ .px = 14 },
        .read_only = s.data.busy,
    });
}

pub fn paint(c: *C, bounds: Rect, s: *bot.State) !void {
    const f = &s.routines;
    const item = s.selected() orelse return;
    const p = c.palette;
    const r = bounds.inset(.symmetric(@max(18, (bounds.w - 670) / 2), if (bounds.h < 460) 12 else 24));
    const heading = switch (f.mode) {
        .list => s.tr("Routines", "例行任务"),
        .edit => if (f.target.len == 0) s.tr("Create routine", "创建例行任务") else s.tr("Edit routine", "编辑例行任务"),
        .remove => s.tr("Delete routine?", "删除例行任务？"),
    };
    const ctrl_h: f32 = w.ControlMetrics.regular;
    const ctrl_gap: f32 = w.ControlMetrics.glass_gap;
    const close_r = rect(r.right() - ctrl_h, r.y, ctrl_h, ctrl_h);
    const add_w: f32 = 156;
    const add_r = rect(close_r.x - ctrl_gap - add_w, r.y, add_w, ctrl_h);
    try c.box(rect(r.x, r.y, ctrl_h, ctrl_h), 10, p.accent_surface);
    try c.icon(.clock, rect(r.x + 7, r.y + 7, 18, 18), p.accent);
    const title_right = if (f.mode == .list) add_r.x - 10 else close_r.x - 10;
    try c.labelWeight(rect(r.x + 42, r.y, @max(0, title_right - (r.x + 42)), ctrl_h), try fmt(c.temp(), "{s}  ·  {s}", .{ heading, item.name }), 17, .semibold, p.text, false);
    if ((try w.iconButton(c, id("bot.routines.close"), close_r, .x, .{ .tooltip = s.tr("Close", "关闭") })).clicked) {
        s.open = false;
        c.requestFrame();
    }
    const hint = s.tr("Uses local time and your model quota. Results appear in this chat.", "按本机时间执行，使用此 Bot 的模型额度，结果会发到当前对话。");
    if (f.mode == .list) {
        if ((try w.button(c, id("bot.routines.add"), add_r, .{
            .label = s.tr("Create routine", "创建例行任务"),
            .leading = .plus,
            .variant = .primary,
            .disabled = s.data.busy,
        })).clicked) {
            try f.open(null);
            c.requestFrame();
        }
        try c.label(rect(r.x, r.y + 51, r.w, 21), hint, 12, p.text_muted, false);
        const list = r.inset(.{ .top = 90 });
        if (s.data.state.routines.len == 0) return c.label(list, s.tr("No routines yet", "还没有例行任务"), 14, p.text_muted, true);
        return w.virtualListView(c, id("bot.routines.list"), list, &f.list, s.data.state.routines.len, row);
    }
    const remove = f.mode == .remove;
    if (remove) {
        const y = r.y + r.h * 0.38;
        try c.labelWeight(rect(r.x, y, r.w, 32), f.name.text(), 17, .semibold, p.text, true);
        try c.label(rect(r.x, y + 39, r.w, 26), s.tr("Stops future runs. Existing messages and runs are kept.", "删除后不再自动运行，已开始的任务和历史消息会保留。"), 13, p.text_muted, true);
    } else try fields(c, r.inset(.{ .top = if (r.h < 425) 48 else 65, .bottom = 90 }), s);
    const job = f.choice();
    const oversized = job.name.len > 160 or job.prompt.len > bot.max_message_bytes;
    const invalid = if (f.interval()) job.seconds < (if (job.kind == .every) @as(i64, 10) else 1) or job.seconds > 366 * 86400 else job.time.len != (if (job.kind == .at) @as(usize, 16) else 5);
    const note = if (oversized) s.tr("Name or instructions too long.", "名称不能超过 160 字节，任务内容不能超过 32 KB。") else if (invalid and job.kind == .at) s.tr("Format YYYY-MM-DD HH:MM", "请按 YYYY-MM-DD HH:MM 填写未来时间") else if (invalid and f.interval()) s.tr("Minimum 1 s once or 10 s repeating. Maximum 366 days.", "延时最短 1 秒，重复间隔最短 10 秒，最长 366 天。") else if (invalid) s.tr("Use 24-hour time HH:MM", "请使用 24 小时制 HH:MM") else hint;
    const y = r.bottom() - ctrl_h;
    if (!remove) try c.label(rect(r.x, y - 44, r.w, 23), note, 12, if (oversized or invalid) p.warning else p.text_muted, false);
    try w.divider(c, rect(r.x, y - 12, r.w, 1), false);
    const confirm_r = rect(r.right() - 100, y, 100, ctrl_h);
    const cancel_r = rect(confirm_r.x - ctrl_gap - 82, y, 82, ctrl_h);
    if ((try w.button(c, id("bot.routine.cancel"), cancel_r, .{ .label = s.tr("Cancel", "取消"), .disabled = s.data.busy })).clicked) {
        if (s.data.state.routines.len == 0) s.open = false else f.showList();
        if (s.data.error_message.len != 0) s.emit(.refresh);
        c.requestFrame();
    }
    if ((try w.button(c, id("bot.routine.confirm"), confirm_r, .{
        .label = if (remove) s.tr("Delete", "确认删除") else if (f.target.len == 0) s.tr("Create", "创建") else s.tr("Save", "保存"),
        .variant = if (remove) .danger else .primary,
        .disabled = s.data.busy or (!remove and (oversized or invalid or job.name.len == 0 or job.prompt.len == 0)),
    })).clicked) s.emit(.{ .routine = .{ .action = if (remove) .delete else .save, .value = job } });
}

test "Routine editor owns the original ID, validates intervals and submits the selected schedule" {
    const t = std.testing;
    const Check = struct {
        event: ?Routine.Action = null,
        fn record(ptr: ?*anyopaque, action: bot.Action) void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            if (action == .routine) {
                const job = action.routine.value;
                if (std.mem.eql(u8, job.id, "job") and job.version == 3 and job.seconds == 15 and job.kind == .every)
                    self.event = action.routine.action;
            }
        }
        fn click(tester: *ui.tester.Tester, key: u64) !void {
            for (tester.ctx.layout.hitRegions()) |hit| {
                if (hit.id != key) continue;
                const target = hit.rect.intersect(hit.clip);
                if (target.isEmpty()) return error.Clipped;
                try tester.click(target.x + target.w / 2, target.y + target.h / 2);
                try tester.frame();
                try tester.frame();
                return;
            }
            return error.MissingButton;
        }
    };
    var s = try bot.State.init(t.allocator);
    defer s.deinit();
    var check = Check{};
    s.page = .routines;
    s.action_context = &check;
    s.on_action = Check.record;
    s.data.state = .{ .bot_id = "one", .bots = &.{.{ .id = "one", .name = "Test" }} };
    var key = "job".*;
    try s.routines.open(.{ .id = &key, .version = 3, .name = "Check", .prompt = "Review", .kind = .every, .seconds = 10 });
    key[0] = 'X';
    try t.expectEqualStrings("job", s.routines.choice().id);
    const tester = try ui.tester.Tester.init(t.allocator, 620, 398, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    tester.setView(bot.body, &s);
    try s.routines.when.setText("9");
    try tester.frame();
    try Check.click(tester, id("bot.routine.confirm"));
    try t.expect(check.event == null);
    try s.routines.when.setText("15");
    try tester.frame();
    try Check.click(tester, id("bot.routine.confirm"));
    try t.expect(check.event == .save);
    const saved = s.routines.choice();
    s.data.state.routines = &.{saved};
    s.language = .zh_CN;
    s.routines.showList();
    try tester.frame();
    const row_key = std.hash.Wyhash.hash(id("bot.routine.row"), "job");
    try Check.click(tester, w.childId(row_key, 1));
    try t.expect(check.event == .pause);
    try Check.click(tester, w.childId(row_key, 3));
    try t.expect(check.event == .pause);
    try Check.click(tester, id("bot.routine.confirm"));
    try t.expect(check.event == .delete);
    try t.expectEqualStrings("等待确认", @import("app").i18n.routineStatus(.zh_CN, "running", true));
    try t.expectEqualStrings("Declined", @import("app").i18n.routineStatus(.en, "declined", false));
}
