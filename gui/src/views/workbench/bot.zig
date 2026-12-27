//! A Bot is a chat selection. No additional studio surface or project thread.
const std = @import("std");
const b = @import("mod.zig");
const w = b.w;
const rect = b.rect;
const Str = []const u8;

pub const Panel = enum { create, settings, threads, tasks, dispatch, routines, create_routine };

pub fn preview(ar: std.mem.Allocator, text: Str) !Str {
    var line = std.mem.trimStart(u8, text, " #\t\r\n");
    for ([_]Str{ "**", "\x60", "~~" }) |marker| {
        if (std.mem.indexOf(u8, line, marker) != null) line = try std.mem.replaceOwned(u8, ar, line, marker, "");
    }
    return line;
}

test "Bot bubbles filter live streaming previews and preserve completed replies, Markdown, and delegated receipts" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "## **Alpha** \x60proof.txt\x60";
    const timeline = try entries(a, &.{
        .{ .id = "a", .role = "user", .content = "read", .created_at = "2026-01-01T13:00:00Z" },
        .{ .id = "b", .role = "assistant", .content = "Checking" },
        .{ .id = "c", .role = "tool", .tool = "read_file" },
        .{ .id = "a/live", .role = "assistant", .status = "running", .content = "Partial" },
        .{ .id = "d", .role = "assistant", .content = source },
        .{ .id = "e", .role = "assistant", .tool = "pi", .status = "queued" },
        .{ .id = "s", .turn_id = "a", .role = "steer", .content = "only Zig" },
    });
    try t.expectEqual(5, timeline.len);
    try t.expectEqualStrings("2026-01-01T13:00:00Z", timeline[0].StartedAt);
    try t.expectEqualStrings(source, timeline[2].Text);
    try t.expectEqualStrings("Alpha proof.txt", try preview(a, timeline[2].Text));
    try t.expectEqualStrings("pi", timeline[3].Title);
    try t.expect(!b.chat.hiddenEntry(timeline[3]));
    try t.expectEqualStrings("user", timeline[4].Kind);
    try t.expectEqualStrings("a", timeline[4].RunID);
}

pub const View = struct {
    data_dir: Str = "",
    state: b.p.BotState = .{},
    timeline: []const b.p.Entry = &.{},
    revision: u64 = 0,
    pending: bool = false,
    has_older: bool = false,
    loading_older: bool = false,

    pub fn current(v: View) ?b.p.Bot {
        for (v.state.bots) |item| if (b.same(item.id, v.state.bot_id)) return item;
        return null;
    }

    pub fn canSend(v: View) bool {
        const item = v.current() orelse return false;
        return !v.pending and !item.invalidated and item.model.model_id.len != 0;
    }

    fn scope(v: View, f: *b.Frame) Str {
        const item = v.current() orelse return "";
        if (item.invalidated) return f.s.tr("Project removed", "项目已移除");
        if (item.project_id.len == 0) return f.s.tr("All projects", "全部项目");
        return b.fallback(f.project.Name, item.project_id);
    }
};

pub fn entries(a: std.mem.Allocator, messages: []const b.p.BotMessage) ![]b.p.Entry {
    const rows = try a.alloc(b.p.Entry, messages.len);
    var n: usize = 0;
    for (messages) |msg| {
        if (b.same(msg.role, "tool")) continue;
        // Bot chat delivers complete replies (iMessage-style) rather than streaming token previews.
        if (b.same(msg.role, "assistant") and msg.tool.len == 0 and b.same(msg.status, "running")) continue;
        rows[n] = .{
            .ID = msg.id,
            .Seq = @intCast(n + 1),
            .RunID = msg.turn_id,
            .Runtime = "bot",
            .Kind = if (b.same(msg.role, "steer")) "user" else msg.role,
            .Title = b.fallback(msg.routine_name, msg.tool),
            .StartedAt = msg.created_at,
            .Text = b.fallback(msg.content, msg.tool),
            .Status = if (msg.routine_id.len == 0) msg.status else if (msg.scheduled_for > 0) "scheduled" else "triggered",
        };
        n += 1;
    }
    return rows[0..n];
}

pub fn taskStatus(s: *const b.WorkbenchState, status: Str) Str {
    if (b.same(status, "completed")) return s.tr("Done", "已完成");
    if (b.same(status, "queued")) return s.tr("Queued", "排队中");
    if (b.same(status, "skipped")) return s.tr("Skipped", "已跳过");
    if (b.same(status, "running") or b.same(status, "dispatching")) return s.tr("Running", "进行中");
    if (b.same(status, "failed")) return s.tr("Failed", "执行失败");
    if (b.same(status, "cancelling")) return s.tr("Stopping", "取消中");
    if (b.same(status, "needs_reconcile")) return s.tr("Review needed", "待核查");
    return s.tr("Stopped", "已停止");
}

fn agentName(raw: Str) Str {
    return if (b.same(raw, "pi")) "Pi" else @import("model_catalog.zig").runtimeName(raw);
}

pub fn taskText(f: *b.Frame, e: b.p.Entry) !Str {
    const name = agentName(e.Title);
    const label = try std.fmt.allocPrint(f.c.temp(), "**{s} · {s}**", .{ name, taskStatus(f.s, e.Status) });
    return if (b.same(e.Text, e.Title)) label else std.mem.concat(f.c.temp(), u8, &.{ label, "\n\n", e.Text });
}

pub fn bind(f: *b.Frame, store: *b.Store) !void {
    const v = f.s.bots;
    const item = v.current() orelse return error.BotNotFound;
    const conversation = b.fallback(item.conversation_id, item.id);
    f.project = .{};
    for (f.snap.Projects orelse &.{}) |project| if (b.same(project.ID, item.project_id)) {
        f.project = project;
        break;
    };
    f.thread = .{ .ID = conversation, .ProjectID = item.project_id, .Title = item.name, .Runtime = "bot", .Model = item.model.model_id, .Effort = item.effort };
    f.run = if (v.state.busy) .{ .ID = b.fallback(v.state.active_message, conversation), .ThreadID = conversation, .Runtime = "bot", .State = "running" } else null;
    f.snap = .{ .Timeline = v.timeline };
    if (v.state.approval) |edit| {
        const ar = f.c.temp();
        const before = if (edit.old_text.len == 0) "" else try std.fmt.allocPrint(ar, "\n- {s}", .{try std.mem.replaceOwned(u8, ar, edit.old_text, "\n", "\n- ")});
        const after = if (edit.new_text.len == 0) "" else try std.fmt.allocPrint(ar, "\n+ {s}", .{try std.mem.replaceOwned(u8, ar, edit.new_text, "\n", "\n+ ")});
        const description = try std.fmt.allocPrint(ar, "{s}  /  {s}\n{s}{s}", .{ edit.project, edit.path, before, after });
        f.snap.Approvals = try ar.dupe(b.p.Approval, &.{.{
            .ID = edit.id,
            .ThreadID = conversation,
            .RunID = v.state.active_message,
            .State = "pending",
            .Method = "bot.edit_file",
            .Summary = try std.json.Stringify.valueAlloc(ar, .{ .description = description }, .{}),
        }});
    }
    store.* = .{
        .allocator = f.c.temp(),
        .local_build = "",
        .connected = f.store.connected,
        .active_project = item.project_id,
        .active_thread = conversation,
        .timeline = v.timeline,
        .has_older = v.has_older,
        .loading_older = v.loading_older,
        .dirty_chat = v.revision,
        .dirty_any = v.revision,
    };
    f.store = store;
}

const theme = b.ui.theme;

pub fn color(c: *b.C, view: View, id: Str) w.Color {
    const p = c.palette;
    const swatches = [_]w.Color{ p.info, p.danger, p.accent, p.warning, p.text_muted, p.accent2, p.success };
    // New Bots are appended to the sidebar in creation order.
    const index = if (id.len == 0) view.state.bots.len else for (view.state.bots, 0..) |item, i| {
        if (b.same(item.id, id)) break i;
    } else 0;
    var fill = swatches[index % swatches.len];
    fill[3] = 1;
    const white = theme.hex(0xffffff);
    while (theme.contrastRatio(fill, white) < 4.6) fill = theme.mix(fill, theme.hex(0), 0.08);
    return fill;
}

pub fn avatar(f: *b.Frame, r: b.R, item: b.p.Bot) !void {
    try paintAvatar(f.c, r, f.s.bots, item, if (f.s.images) |*cache| cache else null, "");
}

pub fn paintAvatar(c: *b.C, r: b.R, view: View, item: b.p.Bot, images: ?*b.image_lightbox.ImageCache, preview_path: Str) !void {
    if (r.intersect(c.layer.clip).isEmpty()) return;
    const radius = r.h / 2;
    if (images) |cache| {
        if (b.p.Bot.isPhoto(item.avatar) and (preview_path.len > 0 or view.data_dir.len > 0)) {
            const path = if (preview_path.len > 0) preview_path else try std.fs.path.join(c.temp(), &.{ view.data_dir, "bot-avatars", item.avatar });
            if (try cache.get(c, path, .thumbnail)) |img| {
                const aspect = b.num(img.original_width) / b.num(img.original_height);
                const u = @min(1, 1 / aspect);
                const v = @min(1, aspect);
                return c.scene.image(c.pixels(r), radius * c.scale, img.handle, .{ (1 - u) / 2, (1 - v) / 2, (1 + u) / 2, (1 + v) / 2 }, img.handle);
            }
        }
    }
    const symbol = std.meta.stringToEnum(b.p.Bot.Symbol, item.avatar) orelse .bot;
    const icon: w.IconId = switch (symbol) {
        inline else => |tag| @field(w.IconId, @tagName(tag)),
    };
    try c.box(r, radius, color(c, view, item.id));
    try c.icon(icon, r.inset(.all(r.h * 0.185)), theme.hex(0xffffff));
}

pub fn panelButton(c: *b.C, key: u64, r: b.R, icon: w.IconId, tip: Str) !bool {
    const hit = try c.control(key, r, true);
    const hover = try c.tween(w.childId(key, 777), if (hit.hovered) 1 else 0, 0.14, .softEase);
    const inset = try c.springWith(w.childId(key, 778), 0.20, 0.06, 0.01, if (hit.pressed) 1 else if (hit.hovered) -0.5 else 0);
    const bg = b.ui.glass.glassHoverBg(c.palette);
    const radius = r.h / 2;
    try c.border(r, radius, theme.withAlpha(bg, bg[3] * hover), if (hit.focused and c.focus_visible) c.palette.focus else @splat(0), 1.5);
    try c.icon(icon, r.inset(.all(radius - 7.5 + inset)), theme.mix(c.palette.icon_muted, c.palette.text, hover));
    if (hit.hovered) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.5) try w.tooltip(c, r, tip) else c.scheduleWake(0.5 - elapsed);
    }
    return hit.clicked;
}

pub fn header(f: *b.Frame, r: b.R, scroll_y: f64, live_glass: bool) !void {
    const c = f.c;
    const p = c.palette;
    const s = f.s;
    try b.ui.glass.paintIslandHeaderGlass(c, r, scroll_y, live_glass);
    const item = s.bots.current().?;
    const inner_y = r.y + 1;
    const inner_h = @max(@as(f32, 0), r.h - 2);
    const tw = @min(r.w * 0.46, 2 + try b.textWidth(c, item.name, 13.5, .semibold));
    const pill_h: f32 = @min(30, inner_h);
    const pill_r = pill_h / 2;
    const pill = rect(r.x + (r.w - tw - 44) / 2, inner_y + (inner_h - pill_h) * 0.5, tw + 44, pill_h);
    const hit = try c.control(b.id("bot.identity"), pill, true);
    // Zero-blur optical capsule on top of the header's Liquid Glass bar (avoids nested blur / GPU spikes).
    const q = c.pixels(pill);
    try c.scene.shadow(.{ q[0], q[1] + 2.0 * c.scale, q[2], q[3] }, pill_r * c.scale, b.ui.theme.rgba(16, 22, 34, if (p.dark) 0.26 else 0.075), 6 * c.scale, q, false);
    const pill_bg = if (p.glass_level > 0.005)
        b.ui.glass.glassTintColor(p, if (hit.hovered) 0.72 else 0.52, if (hit.hovered) 0.56 else 0.42)
    else if (hit.hovered)
        p.surface_hover
    else
        p.surface_raised;
    const pill_bd = if (hit.focused and c.focus_visible) p.focus else if (hit.hovered) b.ui.glass.glassHoverBorder(p) else b.ui.glass.liquidGlassBorder(p);
    try c.border(pill, pill_r, pill_bg, pill_bd, if (hit.focused and c.focus_visible) 1.5 else 1);
    try b.ui.glass.paintLiquidGlassBevel(c, pill, pill_r, hit.hovered);
    const av: f32 = @min(20, @max(14, pill_h - 10));
    try avatar(f, rect(pill.x + 6, pill.y + (pill.h - av) * 0.5, av, av), item);
    try c.labelWeight(rect(pill.x + 12 + av, pill.y, tw, pill.h), item.name, 13.5, .semibold, p.text, false);
    if (hit.clicked) try f.emit(.toggle_workspace_pane);
    if (hit.hovered) try w.tooltip(c, pill, s.tr("Bot details", "Bot 详情"));
    const btn_sz: f32 = @min(30, inner_h);
    const btn_y = inner_y + (inner_h - btn_sz) * 0.5;
    const copy = rect(r.right() - btn_sz - 12, btn_y, btn_sz, btn_sz);
    if ((try w.iconButton(c, b.id("bot.copy.chat"), copy, .copy, .{
        .pill = true,
        .disabled = f.store.timeline.len == 0,
        .tooltip = s.tr("Copy conversation", "复制对话"),
    })).clicked) {
        var chat: std.ArrayList(u8) = .empty;
        for (f.store.timeline) |msg| {
            const speaker = if (b.same(msg.Kind, "user")) b.fallback(msg.Title, s.tr("You", "我")) else item.name;
            try chat.print(c.temp(), "{s}\n{s}\n\n", .{ speaker, msg.Text });
        }
        try f.emit(.{ .copy_text = chat.items });
    }
    if (!s.bot_details_visible and try panelButton(c, b.id("bot.settings"), rect(copy.x - btn_sz - 4, btn_y, btn_sz, btn_sz), .settings, s.tr("Bot settings", "Bot 设置"))) try f.emit(.{ .bot_panel = .settings });
}

pub fn welcome(f: *b.Frame, r: b.R) !void {
    if (r.h < 145) return;
    const c = f.c;
    const x = r.x + r.w / 2;
    const y = r.y + (r.h - 130) * 0.44;
    const item = f.s.bots.current().?;
    try avatar(f, rect(x - 30, y, 60, 60), item);
    try c.labelWeight(rect(r.x + 20, y + 72, r.w - 40, 30), item.name, 22, .semibold, c.palette.text, true);
    const hint = if (item.invalidated)
        f.s.tr("Choose an available project in Bot settings.", "请在 Bot 设置里重新选择项目。")
    else if (item.model.model_id.len == 0)
        f.s.tr("Choose a model in Bot settings or assign a task directly.", "在 Bot 设置里选择模型，或直接派单。")
    else
        f.s.tr("Ask about a project, review a thread or delegate work.", "查看项目进展、回顾线程，或安排 Agent 执行任务。");
    try c.label(rect(r.x + 10, y + 108, r.w - 20, 24), hint, 13, c.palette.text_muted, true);
}

pub const Activity = struct {
    start: *const b.p.BotMessage,
    step: ?*const b.p.BotMessage = null,
    answer: ?*const b.p.BotMessage = null,
    steering: bool = false,
    failed: bool = false,
    declined: bool = false,

    fn description(a: Activity, f: *b.Frame) !Str {
        const s = f.s;
        const ar = f.c.temp();
        if (b.same(a.start.id, s.bots.state.active_message)) {
            if (s.bots.state.approval) |edit| return std.fmt.allocPrint(ar, "{s} {s}", .{ s.tr("Approve changes to", "等待确认修改"), edit.path });
            if (a.steering) return s.tr("Reading your update", "正在处理补充说明");
            if (a.step) |step| {
                if (b.same(step.status, "completed")) return s.tr("Preparing a reply", "正在整理结果");
                if (b.same(step.status, "failed")) return s.tr("Reviewing a failed step", "正在检查未完成的步骤");
                if (b.same(step.tool, "dispatch")) return std.fmt.allocPrint(ar, "{s}{s}{s}", .{ s.tr("Waiting for ", "正在等待 "), agentName(step.content), s.tr("", " 返回结果") });
                if (b.same(step.tool, "list_projects")) return s.tr("Checking available projects", "正在查看可用项目");
                if (b.same(step.tool, "list_threads")) return s.tr("Searching project threads", "正在查找项目线程");
                if (b.same(step.tool, "read_thread")) return s.tr("Reviewing thread history", "正在回顾线程记录");
                if (b.same(step.tool, "list_files")) return s.tr("Browsing project files", "正在浏览项目文件");
                if (b.same(step.tool, "search_files")) return std.fmt.allocPrint(ar, "{s}{s}", .{ s.tr("Searching ", "正在搜索 "), step.content });
                if (b.same(step.tool, "run_command")) return std.fmt.allocPrint(ar, "{s}{s}", .{ s.tr("Running ", "正在执行 "), step.content });
                if (b.same(step.tool, "edit_file")) return std.fmt.allocPrint(ar, "{s}{s}", .{ s.tr("Updating ", "正在修改 "), step.content });
                return std.fmt.allocPrint(ar, "{s}{s}", .{ s.tr("Checking ", "正在查看 "), step.content });
            }
            return s.tr("Working on your request", "正在处理请求");
        }
        if (a.declined) return b.chat.botError(f, "Declined");
        if (a.answer) |msg| {
            if (b.same(msg.role, "error")) return b.chat.botError(f, msg.content);
            if (msg.tool.len > 0 and !b.same(msg.status, "completed")) {
                return std.fmt.allocPrint(ar, "{s} · {s}", .{ agentName(msg.tool), taskStatus(s, msg.status) });
            }
            if (a.failed) return s.tr("Some steps failed. Open the conversation to review.", "部分步骤未完成，点击查看详情");
            if (msg.content.len > 0) return summaryText(ar, msg.content);
        }
        if (a.failed) return s.tr("Could not finish. Open the conversation for details.", "未能完成，点击查看对话");
        if (a.step) |step| return taskStatus(s, step.status);
        return s.tr("Waiting for a reply", "等待回复");
    }
};

fn summaryText(ar: std.mem.Allocator, raw: Str) !Str {
    var n = @min(raw.len, 360);
    while (n < raw.len and n != 0 and raw[n] & 0xc0 == 0x80) n -= 1;
    return preview(ar, raw[0..n]);
}

// A turn can contain many reads, model notes and an agent hand-off.
fn activities(ar: std.mem.Allocator, state: b.p.BotState) ![]const Activity {
    var result: std.ArrayList(Activity) = .empty;
    var i = state.messages.len;
    while (i != 0) {
        const end = i;
        i -= 1;
        while (i > 0 and !b.same(state.messages[i].role, "user")) i -= 1;
        const user = &state.messages[i];
        if (!b.same(user.role, "user")) break;
        var activity = Activity{ .start = user, .steering = b.same(state.messages[end - 1].role, "steer") };
        for (state.messages[i + 1 .. end]) |*msg| {
            if (!b.same(msg.turn_id, user.id)) continue;
            if (b.same(msg.role, "tool")) {
                activity.step = msg;
                if (b.same(msg.content, "Declined")) activity.declined = true;
            } else if (b.same(msg.role, "error") or (b.same(msg.role, "assistant") and (msg.tool.len > 0 or msg.status.len == 0))) {
                activity.answer = msg;
            }
            if (b.same(msg.role, "error") or b.same(msg.status, "failed") or b.same(msg.status, "interrupted") or
                b.same(msg.status, "needs_reconcile") or b.same(msg.status, "canceled") or b.same(msg.status, "cancelled")) activity.failed = true;
        }
        if (activity.step != null or activity.failed or user.routine_id.len != 0 or b.same(user.id, state.active_message) or
            (activity.answer != null and activity.answer.?.tool.len != 0)) try result.append(ar, activity);
    }
    return result.items;
}

fn detailRow(c: *b.C, i: usize, area: b.R) !void {
    const f = b.Frame.get(c);
    const s = f.s;
    const p = c.palette;
    const tile = area.inset(.{ .right = 6, .top = 2, .bottom = 2 });
    var title: Str = "";
    var subtitle: Str = "";
    var icon: w.IconId = .message_square;
    var tint = p.text_muted;
    var right: f32 = 6;
    if (s.bot_library) {
        const thread = s.bots.state.threads[i];
        title = b.fallback(thread.title, s.tr("Untitled thread", "未命名线程"));
        subtitle = thread.agent;
        const hit = try c.control(b.keyId(b.id("bot.source"), thread.id), tile, true);
        if (hit.hovered or hit.focused) try c.box(tile, 9, p.surface_hover);
        if (hit.clicked) try f.emit(.{ .select_thread = .{ .project = thread.project_id, .thread = thread.id } });
    } else {
        const a = f.bot_activity[i];
        const intent = if (a.start.routine_name.len != 0) a.start.routine_name else try summaryText(c.temp(), a.start.content);
        title = intent[0 .. std.mem.indexOfAny(u8, intent, "\r\n") orelse intent.len];
        subtitle = try a.description(f);
        const active = b.same(a.start.id, s.bots.state.active_message);
        const waiting = active and s.bots.state.approval != null;
        const running = active or (a.step != null and (b.same(a.step.?.status, "running") or b.same(a.step.?.status, "queued") or b.same(a.step.?.status, "dispatching") or b.same(a.step.?.status, "cancelling")));
        const issue = a.failed or a.declined;
        tint = if (waiting) p.warning else if (running) p.run_accent else if (issue) p.warning else p.ok_text;
        icon = if (waiting) .circle_pause else if (running) .history else if (issue) .x else if (a.start.routine_id.len != 0) .clock else .check;
        const hit = try c.control(b.keyId(b.id("bot.activity.turn"), a.start.id), tile, true);
        if (hit.hovered or hit.focused) {
            try c.box(tile, 9, p.surface_hover);
            try w.tooltip(c, tile, try std.fmt.allocPrint(c.temp(), "{s}\n{s}", .{ title, subtitle }));
        }
        if (hit.clicked) {
            for (s.bots.timeline) |entry| if (b.same(entry.ID, a.start.id)) {
                for (s.timeline.navigator.markers.items) |marker| if (marker.seq == entry.Seq) {
                    b.chat_navigator.jumpTo(f, marker);
                    if (s.workspace_overlay) s.bot_details = false;
                    break;
                };
                break;
            };
        }
        const clock = try b.chat.botTime(f, a.start.created_at);
        right += 10 + try b.tnumWidth(c, clock, 11, .regular);
        try b.composer.drawTnumLabel(c, rect(tile.right() - right + 8, tile.y + 4, right - 8, 22), clock, 11, .regular, false, p.text_muted);
    }
    try c.icon(icon, rect(tile.x + 8, tile.y + (if (s.bot_library) @as(f32, 16) else 7), 17, 17), tint);
    try c.labelWeight(rect(tile.x + 34, tile.y + 4, tile.w - 34 - right, 22), title, 13, .medium, p.text, false);
    var lines = std.mem.tokenizeAny(u8, subtitle, "\r\n");
    const first = lines.next() orelse "";
    try c.label(rect(tile.x + 34, tile.y + 25, tile.w - 40, 19), first, 12, p.text_muted, false);
    if (!s.bot_library) {
        if (lines.next()) |second| try c.label(rect(tile.x + 34, tile.y + 43, tile.w - 40, 19), second, 12, p.text_muted, false);
    }
}

pub fn details(f: *b.Frame, r: b.R) !void {
    const s = f.s;
    const c = f.c;
    const p = c.palette;
    const item = s.bots.current().?;
    const inner = r.inset(.all(1));
    try c.scene.pushClip(c.pixels(inner), 13 * c.scale);
    defer c.scene.popClip() catch unreachable;
    const x = r.x + r.w / 2;
    if (try panelButton(c, b.id("bot.info.settings"), rect(r.x + 12, r.y + 11, 34, 34), .settings, s.tr("Bot settings", "Bot 设置"))) try f.emit(.{ .bot_panel = .settings });
    if (try panelButton(c, b.id("bot.info.close"), rect(r.right() - 46, r.y + 11, 34, 34), .x, s.tr("Close details", "关闭详情"))) try f.emit(.toggle_workspace_pane);
    const small = r.h < 560;
    const size: f32 = if (small) 48 else 64;
    const top = r.y + if (small) @as(f32, 34) else 60;
    try avatar(f, rect(x - size / 2, top, size, size), item);
    const name = rect(r.x + 15, top + size + 10, r.w - 30, 26);
    try c.labelWeight(name, item.name, 18, .semibold, p.text, true);
    try c.label(rect(name.x, name.bottom() + 2, name.w, 20), s.bots.scope(f), 12, p.text_muted, true);
    const y = name.bottom() + 36;
    const tw: f32 = if (s.language == .en) 81 else 68;
    const tabs = [_]b.R{ rect(x - tw - 1, y, tw, 28), rect(x + 1, y, tw, 28) };
    const track_r = tabs[0].united(tabs[1]).outset(.all(2.5));
    var hits: [2]w.Interaction = undefined;
    const choice = try w.liquid.choose(c, b.id("bot.sections"), &tabs, @intFromBool(s.bot_library), .{ .bar = true, .ids = &.{ b.id("bot.activity"), b.id("bot.library") }, .hits = &hits });
    try choice.paintTrack(c, track_r, track_r.h / 2);
    try choice.lens.paint(c, choice.lens.bounds, 14, 1);
    const hov_bg = b.ui.theme.withAlpha(p.text, if (p.dark) 0.06 else 0.045);
    for (tabs, hits, 0..) |tab, hit, index| {
        const lib = index == 1;
        const active = index == choice.index;
        if (!active and hit.hovered and c.pressed == null) try c.box(tab, 14, hov_bg);
        if (hit.focused and c.focus_visible) try c.border(tab, 14, @splat(0), p.focus, 1.5);
        const content_mark = c.scene.items.items.len;
        const content_clip = c.scene.clips.items.len;
        try c.labelWeight(tab, if (lib) s.tr("Library", "资料库") else s.tr("Activity", "动态"), 13, if (active) .semibold else .medium, if (active or hit.hovered) p.text else p.text_muted, true);
        choice.lens.magnify(c, tab, content_mark, content_clip);
        if (active and choice.changed) {
            s.bot_library = lib;
            s.bot_list.scrollTo(0);
            c.requestFrame();
        }
    }
    const content = rect(r.x + 16, y + 50, r.w - 32, r.bottom() - y - 62);
    var section_y = content.y;
    if (!s.bot_library) {
        const jobs = s.bots.state.routines;
        const first = if (jobs.len == 0) null else jobs[0];
        const heading = if (first == null) s.tr("Suggestions", "建议") else try std.fmt.allocPrint(c.temp(), "{s}  {d}", .{ s.tr("Routines", "例行任务"), jobs.len });
        try c.labelWeight(rect(content.x + 6, content.y, content.w - 74, 24), heading, 12, .medium, p.text_muted, false);
        if (first != null and (try w.button(c, b.id("bot.manage.routines"), rect(content.right() - 70, content.y - 3, 74, 30), .{
            .variant = .ghost,
            .label = s.tr("Manage", "管理"),
        })).clicked) try f.emit(.{ .bot_panel = .routines });
        const ready = !item.invalidated and item.model.model_id.len != 0;
        const card = rect(content.x, content.y + 32, content.w, if (first != null) 54 else 46);
        const hit = try c.control(b.id("bot.routine"), card, true);
        try c.border(card, 12, if (hit.hovered) p.surface_hover else p.surface_raised, if (hit.focused and c.focus_visible) p.focus else p.border_subtle, 1);
        try c.icon(.clock, rect(card.x + 12, card.y + card.h / 2 - 9, 18, 18), p.text_muted);
        if (first) |job| {
            const last = b.app.i18n.routineStatus(s.language, job.last_status, s.bots.state.approval != null);
            const status = switch (job.state) {
                .active => try std.fmt.allocPrint(c.temp(), "{s} {s}", .{ s.tr("Next", "下次执行"), job.next_local }),
                .paused => s.tr("Paused", "已暂停"),
                .finished => try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ last, job.last_local }),
            };
            try c.labelWeight(rect(card.x + 40, card.y + 5, card.w - 50, 22), job.name, 13, .medium, p.text, false);
            try b.composer.drawTnumLabel(c, rect(card.x + 40, card.y + 27, card.w - 50, 20), status, 12, .regular, false, p.text_muted);
        } else {
            try c.labelWeight(rect(card.x + 40, card.y, card.w - 50, card.h), if (ready) s.tr("Create routine", "创建例行任务") else s.tr("Choose a model for routines", "选择模型以创建例行任务"), 13, .medium, p.text, false);
        }
        if (hit.clicked) try f.emit(.{ .bot_panel = if (first != null) .routines else if (ready) .create_routine else .settings });
        section_y = card.bottom() + 15;
        f.bot_activity = try activities(c.temp(), s.bots.state);
    }
    const section = rect(content.x + 6, section_y, content.w - 12, 30);
    const caption = if (s.bot_library) s.tr("Project threads", "项目线程") else s.tr("Recent activity", "最近动态");
    try c.labelWeight(section.inset(.{ .right = 72 }), caption, 12, .medium, p.text_muted, false);
    const panel: Panel = if (s.bot_library) .threads else .tasks;
    if ((try w.button(c, b.id("bot.open.tasks"), rect(section.right() - 70, section.y, 76, 30), .{
        .variant = .ghost,
        .label = if (s.bot_library) s.tr("Browse", "查看全部") else s.tr("Delegated", "派单记录"),
    })).clicked) try f.emit(.{ .bot_panel = panel });
    const count = if (s.bot_library) s.bots.state.threads.len else f.bot_activity.len;
    const list = rect(content.x, section.bottom() + 4, content.w + 6, @max(0, content.bottom() - section.bottom() - 4));
    s.bot_list.setEstimatedHeight(if (s.bot_library) 54 else 70);
    if (count != 0) {
        try w.virtualListView(c, b.id("bot.activity.list"), list, &s.bot_list, count, detailRow);
    } else if (list.h > 38) {
        try c.label(rect(list.x, list.y + 12, list.w - 6, 24), if (s.bot_library) s.tr("No threads yet", "还没有线程") else s.tr("Task results will appear here", "执行任务后，进展和结果会显示在这里"), 12, p.text_muted, true);
    }
}

test "Activity groups related steps, preserves outcomes and distinguishes a scheduled turn from a user bubble" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const state = b.p.BotState{ .active_message = "d", .messages = &.{
        .{ .id = "a", .role = "user", .content = "hello" },
        .{ .turn_id = "a", .role = "assistant", .content = "hi" },
        .{ .id = "b", .role = "user", .routine_id = "r", .routine_name = "Daily", .scheduled_for = 42 },
        .{ .turn_id = "b", .role = "tool", .tool = "list_files" },
        .{ .turn_id = "b", .role = "tool", .tool = "read_file" },
        .{ .turn_id = "b", .role = "assistant", .content = "**Passed**\nSee details" },
        .{ .id = "c", .role = "user" },
        .{ .turn_id = "c", .role = "error", .content = "Forbidden" },
        .{ .id = "d", .role = "user" },
        .{ .turn_id = "d", .role = "tool", .tool = "edit_file", .status = "skipped" },
        .{ .turn_id = "d", .role = "steer", .content = "Just review it." },
    } };
    const recent = try activities(ar, state);
    try t.expectEqual(3, recent.len);
    try t.expectEqualStrings("d", recent[0].start.id);
    try t.expect(recent[0].steering and !recent[0].failed);
    try t.expect(recent[1].failed);
    try t.expectEqualStrings("Passed\nSee details", try summaryText(ar, recent[2].answer.?.content));
    const timeline = try entries(ar, state.messages);
    try t.expectEqualStrings("scheduled", timeline[2].Status);
    try t.expectEqualStrings("Daily", timeline[2].Title);
}
