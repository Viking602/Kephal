const std = @import("std");
const core = @import("core");
const p = @import("app").protocol;
const g = @import("drawing.zig");
const studio = @import("mod.zig");
const tr = studio.tr;
const rect = g.rect;
const Rect = g.Rect;
const Editor = core.editor_core.EditorCore;

pub const Column = enum { backlog, in_progress, review, done };
pub const BoardTab = enum { board, issues, handoffs };
const columns = [_]Column{ .backlog, .in_progress, .review, .done };

fn colName(lang: studio.Language, col: Column) []const u8 {
    return switch (col) {
        .backlog => tr(lang, "Backlog", "待办"),
        .in_progress => tr(lang, "In Progress", "进行中"),
        .review => tr(lang, "Review", "审查中"),
        .done => tr(lang, "Done", "已完成"),
    };
}

pub const Card = struct {
    item: p.BoardItem,
    priority: []const u8 = "",
    pr: []const u8 = "",
    local: bool = false,

    fn release(card: Card, a: std.mem.Allocator) void {
        if (card.local) {
            a.free(card.item.id);
            a.free(card.item.title);
        }
    }
    fn priorityLabel(card: Card) []const u8 {
        if (card.priority.len != 0) return card.priority;
        for (card.item.labels orelse &.{}) |label| {
            if (std.ascii.startsWithIgnoreCase(label, "priority:"))
                return std.mem.trim(u8, label["priority:".len..], " ");
            for ([_][]const u8{ "Urgent", "High", "Normal", "Medium", "Low", "P0", "P1", "P2", "P3" }) |level|
                if (std.ascii.eqlIgnoreCase(level, label)) return level;
        }
        return "Normal";
    }

    pub fn column(card: Card) Column {
        return std.meta.stringToEnum(Column, card.item.column) orelse .backlog;
    }
};

pub fn cardId(id: []const u8) u64 {
    return g.itemId(g.id("board.card"), id);
}

pub const State = struct {
    project_id: []const u8 = "",
    tab: BoardTab = .board,
    cards: std.ArrayList(Card) = .empty,
    board_issues: []const p.GitHubIssue = &.{},
    tasks: []const p.Task = &.{},
    reviews: []const p.Review = &.{},
    string_pool: std.ArrayList([]u8) = .empty,
    label_pool: std.ArrayList([][]const u8) = .empty,
    filter: Editor,
    draft: Editor,
    ai_prompt: Editor,
    ed_title: Editor,
    ed_desc: Editor,
    ed_agent: Editor,
    ed_workflow: Editor,
    ed_labels: Editor,
    composing: bool = false,
    focus_draft: bool = false,
    ai_open: bool = false,
    selected_card: ?u64 = null,
    synced_card: ?u64 = null,
    serial: usize = 0,
    scroll: [4]f32 = @splat(0),
    prev_scroll: [4]f32 = @splat(0),
    issues_scroll: f32 = 0,
    handoffs_scroll: f32 = 0,
    bounds: [4]Rect = @splat(.{}),
    prev_body: Rect = .{},
    drag: ?struct { card: u64, start: g.Point, moving: bool = false } = null,
    just_dropped: ?u64 = null,

    pub fn init(a: std.mem.Allocator) !State {
        var filter = try Editor.init(a, .{ .multiline = false });
        errdefer filter.deinit();
        var draft = try Editor.init(a, .{ .multiline = false });
        errdefer draft.deinit();
        var ai_prompt = try Editor.init(a, .{ .multiline = false });
        errdefer ai_prompt.deinit();
        var ed_title = try Editor.init(a, .{ .multiline = false });
        errdefer ed_title.deinit();
        var ed_desc = try Editor.init(a, .{});
        errdefer ed_desc.deinit();
        var ed_agent = try Editor.init(a, .{ .multiline = false });
        errdefer ed_agent.deinit();
        var ed_workflow = try Editor.init(a, .{ .multiline = false });
        errdefer ed_workflow.deinit();
        return .{
            .filter = filter,
            .draft = draft,
            .ai_prompt = ai_prompt,
            .ed_title = ed_title,
            .ed_desc = ed_desc,
            .ed_agent = ed_agent,
            .ed_workflow = ed_workflow,
            .ed_labels = try Editor.init(a, .{ .multiline = false }),
        };
    }

    pub fn deinit(b: *State, a: std.mem.Allocator) void {
        for (b.cards.items) |card| card.release(a);
        b.cards.deinit(a);
        for (b.string_pool.items) |s| a.free(s);
        b.string_pool.deinit(a);
        for (b.label_pool.items) |ls| a.free(ls);
        b.label_pool.deinit(a);
        b.filter.deinit();
        b.draft.deinit();
        b.ai_prompt.deinit();
        b.ed_title.deinit();
        b.ed_desc.deinit();
        b.ed_agent.deinit();
        b.ed_workflow.deinit();
        b.ed_labels.deinit();
    }

    fn intern(b: *State, a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
        const copy = try a.dupe(u8, bytes);
        errdefer a.free(copy);
        try b.string_pool.append(a, copy);
        return copy;
    }

    /// Snapshot strings and label arrays are borrowed until replaced.
    pub fn load(b: *State, a: std.mem.Allocator, snapshot: p.BoardState) !void {
        const items = snapshot.items orelse &.{};
        var next = try std.ArrayList(Card).initCapacity(a, items.len);
        for (items) |it| next.appendAssumeCapacity(.{ .item = it });
        for (b.cards.items) |card| card.release(a);
        b.cards.deinit(a);
        b.cards = next;
        b.board_issues = snapshot.issues orelse &.{};
        b.project_id = snapshot.project_id;
        b.drag = null;
        b.just_dropped = null;
        b.selected_card = null;
        b.synced_card = null;
    }

    fn find(b: *State, key: u64) ?usize {
        for (b.cards.items, 0..) |card, i| if (cardId(card.item.id) == key) return i;
        return null;
    }

    fn add(b: *State, s: *studio.StudioState) !void {
        const title = std.mem.trim(u8, b.draft.text(), " \t\r\n");
        if (title.len == 0) return;
        const a = s.allocator;
        try b.cards.ensureUnusedCapacity(a, 1);
        const id = while (true) {
            b.serial += 1;
            const id = try std.fmt.allocPrint(a, "local-{d}", .{b.serial});
            if (b.find(cardId(id)) == null) break id;
            a.free(id);
        };
        errdefer a.free(id);
        const owned = try a.dupe(u8, title);
        errdefer a.free(owned);
        try b.draft.setText("");
        const item = p.BoardItem{ .id = id, .project_id = b.project_id, .title = owned, .column = "backlog", .source = "manual" };
        b.cards.appendAssumeCapacity(.{ .item = item, .local = true });
        b.composing = false;
        s.emit(.{ .board_create_card = item });
    }

    fn move(b: *State, s: *studio.StudioState, index: usize, to: Column) void {
        const card = &b.cards.items[index];
        if (card.column() == to) return;
        card.item.column = @tagName(to);
        s.emit(.{ .board_move_card = .{ .id = card.item.id, .column = to } });
    }

    fn columnAt(b: *State, pt: g.Point) ?Column {
        for (b.bounds, columns) |r, col| if (r.contains(pt)) return col;
        return null;
    }

    fn dragInput(b: *State, c: *g.C, s: *studio.StudioState) void {
        b.just_dropped = null;
        for (c.events.items) |ev| switch (ev.input) {
            .down => |pt| if (ev.target) |id| {
                if (b.find(id) != null) b.drag = .{ .card = id, .start = pt };
            },
            .move => |pt| if (b.drag) |*drag| {
                const d = pt.sub(drag.start);
                if (d.x * d.x + d.y * d.y > 25) drag.moving = true;
            },
            .up => |pt| {
                if (b.drag) |drag| {
                    if (drag.moving or @abs(pt.x - drag.start.x) > 5) {
                        if (b.columnAt(pt)) |col| if (b.find(drag.card)) |index| {
                            if (b.cards.items[index].column() != col) {
                                b.just_dropped = drag.card;
                                b.move(s, index, col);
                            }
                        };
                    } else if (ev.clicked and b.find(drag.card) != null) {
                        b.selected_card = drag.card;
                        b.synced_card = null;
                        c.requestFrame();
                    }
                }
                b.drag = null;
            },
            .blur => b.drag = null,
            else => {},
        };
    }
};

fn matches(card: Card, search: []const u8) bool {
    if (search.len == 0) return true;
    const item = card.item;
    for ([_][]const u8{ item.title, item.description, item.assigned_agent, card.pr, item.id }) |value| if (std.ascii.findIgnoreCase(value, search) != null) return true;
    for (item.labels orelse &.{}) |tag| if (std.ascii.findIgnoreCase(tag, search) != null) return true;
    return false;
}

fn colInk(c: *g.C, col: Column) g.Color {
    return switch (col) {
        .backlog => c.palette.text_muted,
        .in_progress => c.palette.accent,
        .review => c.palette.warning,
        .done => c.palette.success,
    };
}

const Edit = union(enum) { move: Column, delete };

const FlightOffset = struct {
    dx: f32 = 0,
    dy: f32 = 0,
    cross_column: bool = false,
};

fn resolveCardFlight(
    c: *g.C,
    b: *const State,
    key: u64,
    card_id: []const u8,
    col_idx: usize,
    r: Rect,
    scroll_delta: f32,
    layout_resized: bool,
) !FlightOffset {
    const pos_key = g.itemId(g.id("board.card.pos"), card_id);
    const m = try c.memory(pos_key);
    if (m.rect_anim == null) m.rect_anim = .{};
    const a = &m.rect_anim.?;
    const dragging = if (b.drag) |d| d.moving and d.card == key else false;
    const just_dropped = b.just_dropped == key;
    const snap = !a.initialized or dragging or just_dropped or layout_resized or c.scheduler.reduce_motion or c.instant_transition;
    if (snap) {
        a.initialized = true;
        a.from = r;
        a.to = r;
        m.index = col_idx;
        m.tween = core.motion.Tween.init(1.0, 1.0, 0, .softEase);
        return .{};
    }
    if (m.index == col_idx and scroll_delta != 0) {
        a.from.y -= scroll_delta;
        a.to.y -= scroll_delta;
    }
    if (m.tween == null) m.tween = core.motion.Tween.init(1.0, 1.0, 0, .softEase);
    const tw = &m.tween.?;
    const dx = a.to.x - r.x;
    const dy = a.to.y - r.y;
    if (@abs(dx) > 2.0 or @abs(dy) > 2.0) {
        const prev_p: f32 = @floatCast(tw.value);
        const cur_x = a.to.x + (1.0 - prev_p) * (a.from.x - a.to.x);
        const cur_y = a.to.y + (1.0 - prev_p) * (a.from.y - a.to.y);
        a.from = rect(cur_x, cur_y, r.w, r.h);
        a.to = r;
        m.index = col_idx;
        tw.* = core.motion.Tween.init(0.0, 1.0, 0.24, .softEase);
    } else {
        a.to = r;
        m.index = col_idx;
        if (!c.paused()) _ = tw.step(c.dt);
    }
    if (tw.active) c.animate();
    const progress: f32 = @floatCast(tw.value);
    if (!tw.active or progress >= 0.999) {
        a.from = a.to;
        return .{};
    }
    const flight_dx = a.from.x - a.to.x;
    const flight_dy = a.from.y - a.to.y;
    return .{
        .dx = (1.0 - progress) * flight_dx,
        .dy = (1.0 - progress) * flight_dy,
        .cross_column = @abs(flight_dx) > 2.0,
    };
}

fn drawCard(c: *g.C, r: Rect, card: Card, col: Column, s: *studio.StudioState, flight: FlightOffset) !?Edit {
    const lang = s.language;
    const it = card.item;
    const key = cardId(it.id);
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    try c.region(key, r, true, .grab);
    const dragging = if (s.board.drag) |d| d.moving and d.card == key else false;
    const selected = s.board.selected_card == key;
    const hov_id = c.hovered;
    const card_hovered = !dragging and (hov_id == key or
        hov_id == g.w.childId(key, 0) or
        hov_id == g.w.childId(key, 1) or
        hov_id == g.w.childId(key, 2) or
        hov_id == g.w.childId(key, 3) or
        hov_id == g.w.childId(key, 4));
    const hover_key = g.itemId(g.id("board.card.hover"), it.id);
    const hover_t = try c.tween(hover_key, if (card_hovered) 1.0 else 0.0, 0.15, .softEase);

    if (!dragging) {
        if (selected) {
            const y_off = 4.0 + 1.0 * hover_t;
            const sigma = (6.0 + 1.5 * hover_t) * c.scale;
            var sh = c.pixels(r);
            sh[1] += y_off * c.scale;
            try c.scene.shadow(sh, 9 * c.scale, g.theme.withAlpha(c.palette.accent, 0.14 + 0.06 * hover_t), sigma, c.pixels(r), false);
        } else if (hover_t > 0.005) {
            const y_off = 4.0 * hover_t;
            const sigma = (4.0 + 3.0 * hover_t) * c.scale;
            var sh = c.pixels(r);
            sh[1] += y_off * c.scale;
            const base_a: f32 = if (c.palette.dark) 0.28 else 0.12;
            try c.scene.shadow(sh, 9 * c.scale, g.theme.withAlpha(c.palette.shadow, base_a * hover_t), sigma, c.pixels(r), false);
        }
    }

    const border_col = if (dragging or selected)
        c.palette.accent
    else if (hover_t > 0.005)
        g.theme.mix(c.palette.border, c.palette.border_strong, hover_t)
    else
        c.palette.border;
    try c.border(r, 9, c.palette.panel_opaque, border_col, if (dragging or selected) 1.5 else 1);
    const x = r.x + 9;
    const w = r.w - 18;
    const ix = @backingInt(col);
    var edit: ?Edit = null;
    try c.label(rect(x, r.y + 7, w - 24, 24), it.title, 15, c.palette.text, false);
    if (try g.iconButton(c, g.w.childId(key, 0), rect(r.right() - 27, r.y + 6, 22, 22), .trash, tr(lang, "Delete card", "删除卡片"))) edit = .delete;
    const priority = card.priorityLabel();
    const tag_w = @min(68, w * 0.43);
    try g.pill(c, rect(x, r.y + 36, tag_w, 19), priority, if (std.ascii.eqlIgnoreCase(priority, "high") or std.ascii.eqlIgnoreCase(priority, "urgent")) c.palette.warning else c.palette.text_muted, 10);
    try g.pill(c, rect(x + tag_w + 5, r.y + 36, @min(87, w - tag_w - 5), 19), colName(lang, col), colInk(c, col), 10);
    const link = if (card.pr.len != 0) card.pr else if (it.issue_number > 0) try std.fmt.allocPrint(c.temp(), "#{d}", .{it.issue_number}) else "";
    const link_w = if (link.len > 0) @min(87, w * 0.42) else 0;
    const agent_w = @min(116, w - link_w - 4);
    try c.box(rect(x, r.y + 60, agent_w, 20), 10, c.palette.surface);
    const agent_mark = rect(x + 6, r.y + 63, 14, 14);
    if (it.assigned_agent.len > 0) try c.runtimeBrand(it.assigned_agent, agent_mark, null) else try c.icon(.users, agent_mark, c.palette.icon_muted);
    try c.label(rect(x + 24, r.y + 59, agent_w - 28, 22), g.fallback(it.assigned_agent, tr(lang, "Unassigned", "未分配")), 11, c.palette.text_muted, false);
    if (link.len != 0) {
        const lx = x + agent_w + 4;
        try c.box(rect(lx, r.y + 60, link_w, 20), 10, c.palette.accent_surface);
        try c.icon(if (card.pr.len > 0 or std.mem.find(u8, it.issue_url, "/pull/") != null) .git_pr else .link, rect(lx + 5, r.y + 63, 14, 14), c.palette.accent);
        try c.label(rect(lx + 22, r.y + 59, link_w - 24, 22), link, 11, c.palette.accent, false);
    }
    try c.label(rect(x, r.y + 83, w, 21), g.firstLine(it.description), 12, c.palette.text_muted, false);
    const half = (w - 5) / 2;
    const compact = r.w < 188;
    const dag = try g.w.button(c, g.w.childId(key, 1), rect(x, r.y + 111, half, 27), .{ .label = if (compact) "DAG" else tr(lang, "Launch DAG", "启动 DAG"), .variant = .accent_pill });
    if (dag.clicked) s.emit(.{ .board_launch_dag = it.id });
    if (try g.button(c, g.w.childId(key, 2), rect(x + half + 5, r.y + 111, half, 27), if (compact) "Tern" else tr(lang, "Launch Tern", "启动 Tern"), .subtle)) s.emit(.{ .board_launch_tern = it.id });
    if (ix > 0 and try g.iconButton(c, g.w.childId(key, 3), rect(x, r.y + 144, 28, 23), .arrow_left, tr(lang, "Previous column", "上一列"))) edit = .{ .move = columns[ix - 1] };
    if (ix < 3 and try g.iconButton(c, g.w.childId(key, 4), rect(r.right() - 37, r.y + 144, 28, 23), .arrow_right, tr(lang, "Next column", "下一列"))) edit = .{ .move = columns[ix + 1] };

    const lift_y: f32 = if (c.scheduler.reduce_motion or c.instant_transition or dragging) 0 else -1.5 * hover_t;
    const tx = flight.dx * c.scale;
    const ty = (flight.dy + lift_y) * c.scale;
    const opacity: f32 = if (dragging) 0.60 else 1.0;
    if (tx != 0 or ty != 0 or opacity < 0.999) {
        c.scene.applyPoseAndOpacity(first_item, first_clip, tx, ty, 1, 1, 0, 0, opacity);
    }
    return edit;
}

fn paintCardInspector(c: *g.C, r: Rect, s: *studio.StudioState, idx: usize) !void {
    const b = &s.board;
    const lang = s.language;
    const card = &b.cards.items[idx];
    const key = cardId(card.item.id);
    if (b.synced_card != key) {
        try b.ed_title.setText(card.item.title);
        try b.ed_desc.setText(card.item.description);
        try b.ed_agent.setText(card.item.assigned_agent);
        try b.ed_workflow.setText(card.item.workflow);
        var lbuf: std.ArrayList(u8) = .empty;
        for (card.item.labels orelse &.{}, 0..) |lbl, li| {
            if (li > 0) try lbuf.appendSlice(c.temp(), ", ");
            try lbuf.appendSlice(c.temp(), lbl);
        }
        try b.ed_labels.setText(lbuf.items);
        b.synced_card = key;
    }
    try g.panel(c, r);
    const inner = r.inset(.all(12));
    try c.labelWeight(rect(inner.x, inner.y, inner.w - 28, 24), tr(lang, "Card inspector", "卡片详情"), 15, .semibold, c.palette.text, false);
    if (try g.iconButton(c, g.id("board.insp.close"), rect(inner.right() - 26, inner.y, 26, 24), .x, tr(lang, "Close", "关闭"))) {
        b.selected_card = null;
        c.requestFrame();
        return;
    }
    var y = inner.y + 32;
    try c.label(rect(inner.x, y, inner.w, 16), tr(lang, "Title", "标题"), 11, c.palette.text_muted, false);
    y += 17;
    _ = try g.w.textInput(c, g.id("board.insp.title"), rect(inner.x, y, inner.w, 28), &b.ed_title, .{ .font = .{ .px = 12.5 } });
    y += 34;

    try c.label(rect(inner.x, y, inner.w, 16), tr(lang, "Column", "所属列"), 11, c.palette.text_muted, false);
    y += 17;
    const col_sel = try g.w.segmentedControl(c, g.id("board.insp.col"), rect(inner.x, y, inner.w, 26), &.{
        tr(lang, "Backlog", "待办"),
        tr(lang, "Active", "进行"),
        tr(lang, "Review", "审查"),
        tr(lang, "Done", "完成"),
    }, @backingInt(card.column()));
    if (col_sel.changed) b.move(s, idx, @fromBackingInt(@intCast(col_sel.index)));
    y += 34;

    const half = (inner.w - 6) / 2;
    try c.label(rect(inner.x, y, half, 16), tr(lang, "Agent", "智能体"), 11, c.palette.text_muted, false);
    try c.label(rect(inner.x + half + 6, y, half, 16), tr(lang, "Workflow", "工作流"), 11, c.palette.text_muted, false);
    y += 17;
    _ = try g.w.textInput(c, g.id("board.insp.agent"), rect(inner.x, y, half, 27), &b.ed_agent, .{ .placeholder = "codex", .font = .{ .px = 12 } });
    _ = try g.w.textInput(c, g.id("board.insp.wf"), rect(inner.x + half + 6, y, half, 27), &b.ed_workflow, .{ .placeholder = "default", .font = .{ .px = 12 } });
    y += 34;

    try c.label(rect(inner.x, y, inner.w, 16), tr(lang, "Labels (comma separated)", "标签（逗号分隔）"), 11, c.palette.text_muted, false);
    y += 17;
    _ = try g.w.textInput(c, g.id("board.insp.labels"), rect(inner.x, y, inner.w, 27), &b.ed_labels, .{ .placeholder = "High, frontend", .font = .{ .px = 12 } });
    y += 34;

    try c.label(rect(inner.x, y, inner.w, 16), tr(lang, "Description", "描述"), 11, c.palette.text_muted, false);
    y += 17;
    const desc_h = @max(64, inner.bottom() - y - 42);
    _ = try g.w.textArea(c, g.id("board.insp.desc"), rect(inner.x, y, inner.w, desc_h), &b.ed_desc, .{ .placeholder = tr(lang, "Task specification…", "任务说明…"), .font = .{ .px = 12 } });

    const foot_y = inner.bottom() - 32;
    if (try g.button(c, g.id("board.insp.save"), rect(inner.x, foot_y, inner.w, 30), tr(lang, "Save card", "保存卡片"), .primary)) {
        const t_txt = std.mem.trim(u8, b.ed_title.text(), " \t\r\n");
        if (t_txt.len > 0) {
            if (card.local) {
                const fresh = try s.allocator.dupe(u8, t_txt);
                s.allocator.free(card.item.title);
                card.item.title = fresh;
            } else {
                card.item.title = try b.intern(s.allocator, t_txt);
            }
        }
        card.item.description = try b.intern(s.allocator, b.ed_desc.text());
        card.item.assigned_agent = try b.intern(s.allocator, std.mem.trim(u8, b.ed_agent.text(), " \t\r\n"));
        card.item.workflow = try b.intern(s.allocator, std.mem.trim(u8, b.ed_workflow.text(), " \t\r\n"));
        var parsed_labels: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, b.ed_labels.text(), ',');
        while (it.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t\r\n");
            if (trimmed.len > 0) try parsed_labels.append(s.allocator, try b.intern(s.allocator, trimmed));
        }
        const owned_slice = try parsed_labels.toOwnedSlice(s.allocator);
        try b.label_pool.append(s.allocator, owned_slice);
        card.item.labels = owned_slice;
        s.emit(.{ .board_update_card = card.item });
        c.requestFrame();
    }
}

fn paintIssuesTab(c: *g.C, body: Rect, s: *studio.StudioState) !void {
    const b = &s.board;
    const lang = s.language;
    const search = std.mem.trim(u8, b.filter.text(), " \t\r\n");
    if (b.board_issues.len == 0) {
        _ = try g.w.emptyState(c, body, .inbox, tr(lang, "No GitHub issues synced", "暂无同步的 GitHub 议题"), tr(lang, "Click Sync GitHub to fetch open repository issues.", "点击「同步 GitHub」拉取仓库议题。"), "");
        return;
    }
    const owner = g.id("board.issues.scroll");
    const clip = try g.Clip.begin(c, body, owner);
    defer clip.end(c);
    try c.region(owner, body, false, .default);
    const stride: f32 = 96;
    var matched: usize = 0;
    for (b.board_issues) |iss| {
        if (search.len == 0 or std.ascii.findIgnoreCase(iss.title, search) != null or std.ascii.findIgnoreCase(iss.body, search) != null) matched += 1;
    }
    g.wheelOffset(c, owner, &b.issues_scroll, g.num(matched) * stride, body.h);
    var y = body.y - b.issues_scroll;
    for (b.board_issues, 0..) |iss, i| {
        if (search.len > 0 and std.ascii.findIgnoreCase(iss.title, search) == null and std.ascii.findIgnoreCase(iss.body, search) == null) continue;
        const card = rect(body.x, y, body.w, 88);
        y += stride;
        if (card.intersect(body).isEmpty()) continue;
        try g.panel(c, card);
        const is_open = std.ascii.eqlIgnoreCase(iss.state, "OPEN");
        try g.w.badge(c, rect(card.x + 12, card.y + 12, 58, 20), if (is_open) tr(lang, "Open", "开放") else tr(lang, "Closed", "关闭"), if (is_open) .success else .danger);
        const head = try std.fmt.allocPrint(c.temp(), "#{d}  {s}", .{ iss.number, iss.title });
        try c.labelWeight(rect(card.x + 78, card.y + 10, @max(0, card.w - 246), 24), head, 14, .semibold, c.palette.text, false);
        const imp_btn = rect(card.right() - 156, card.y + 10, 144, 28);
        if ((try g.w.button(c, g.w.childId(g.id("board.issue.import"), i), imp_btn, .{ .variant = .primary, .leading = .plus, .label = tr(lang, "Import to Backlog", "导入待办") })).clicked) {
            s.emit(.{ .board_import_issue = iss });
        }
        try c.label(rect(card.x + 12, card.y + 39, card.w - 24, 20), g.firstLine(iss.body), 12, c.palette.text_muted, false);
        var lx = card.x + 12;
        for (iss.labels orelse &.{}) |lbl| {
            const lw = @min(100, g.num(lbl.len) * 6.5 + 14);
            if (lx + lw > card.right() - 12) break;
            try g.pill(c, rect(lx, card.y + 62, lw, 18), lbl, c.palette.accent, 10.5);
            lx += lw + 5;
        }
    }
}

pub fn taskPipelineStage(state_name: []const u8) i32 {
    if (std.ascii.eqlIgnoreCase(state_name, "queued")) return 0;
    if (std.ascii.eqlIgnoreCase(state_name, "implementing")) return 1;
    if (std.ascii.eqlIgnoreCase(state_name, "verifying")) return 2;
    if (std.ascii.eqlIgnoreCase(state_name, "reviewing")) return 3;
    if (std.ascii.eqlIgnoreCase(state_name, "ready")) return 4;
    if (std.ascii.eqlIgnoreCase(state_name, "accepted")) return 5;
    return -1;
}

fn paintHandoffsTab(c: *g.C, body: Rect, s: *studio.StudioState) !void {
    const b = &s.board;
    const lang = s.language;
    const p_pal = c.palette;
    if (b.tasks.len == 0) {
        _ = try g.w.emptyState(c, body, .git_fork, tr(lang, "No delegated handoffs yet", "暂无跨会话任务移交"), tr(lang, "Delegated tasks, verification checks, and Claude review verdicts appear here.", "跨会话委派的任务、校验结果与审查发现将显示在此处。"), "");
        return;
    }

    const owner = g.id("board.handoffs.scroll");
    const clip = try g.Clip.begin(c, body, owner);
    defer clip.end(c);
    try c.region(owner, body, false, .default);

    const stages_en = [_][]const u8{ "Queued", "Implementing", "Verifying", "Reviewing", "Accepted" };
    const stages_zh = [_][]const u8{ "排队中", "实现中", "校验中", "审查中", "已就绪" };

    // Calculate total content height first
    var total_h: f32 = 0;
    for (b.tasks) |task| {
        var f_cnt: usize = 0;
        for (b.reviews) |rev| {
            if ((task.ReviewID.len > 0 and std.mem.eql(u8, rev.ID, task.ReviewID)) or std.mem.eql(u8, rev.TaskID, task.ID)) {
                f_cnt = if (rev.Verdict.findings) |fl| @min(fl.len, 8) else 0;
                break;
            }
        }
        total_h += 174 + (if (f_cnt > 0) 26 + g.num(f_cnt) * 26 else 0) + 12;
    }
    g.wheelOffset(c, owner, &b.handoffs_scroll, total_h, body.h);

    var y = body.y - b.handoffs_scroll;
    for (b.tasks, 0..) |task, ti| {
        var linked_review: ?p.Review = null;
        for (b.reviews) |rev| {
            if ((task.ReviewID.len > 0 and std.mem.eql(u8, rev.ID, task.ReviewID)) or std.mem.eql(u8, rev.TaskID, task.ID)) {
                linked_review = rev;
                break;
            }
        }
        const findings: []const p.Finding = if (linked_review) |rev| (rev.Verdict.findings orelse &.{}) else &.{};
        const shown_findings = @min(findings.len, 8);
        const card_h: f32 = 174 + (if (shown_findings > 0) 26 + g.num(shown_findings) * 26 else 0);
        const card = rect(body.x, y, body.w, card_h);
        y += card_h + 12;
        if (card.intersect(body).isEmpty()) continue;

        const stage = taskPipelineStage(task.State);
        const is_blocked = std.ascii.eqlIgnoreCase(task.State, "blocked") or std.ascii.eqlIgnoreCase(task.State, "reconcile");
        const is_cancelled = std.ascii.eqlIgnoreCase(task.State, "cancelled");
        const is_done = std.ascii.eqlIgnoreCase(task.State, "accepted") or std.ascii.eqlIgnoreCase(task.State, "ready");
        const is_active = stage >= 1 and stage <= 3;

        const accent = if (is_done) p_pal.success else if (is_blocked) p_pal.warning else if (is_cancelled) p_pal.text_muted else p_pal.accent;
        try c.border(card, 12, p_pal.panel_opaque, g.theme.withAlpha(accent, if (is_active or is_done or is_blocked) 0.42 else 0.16), 1);

        // Header row: bot icon, Title, Attempt badge, State pill
        try c.box(rect(card.x + 12, card.y + 12, 26, 26), 8, g.theme.withAlpha(accent, 0.14));
        try c.icon(.bot, rect(card.x + 18, card.y + 18, 14, 14), accent);
        try c.labelWeight(rect(card.x + 46, card.y + 12, @max(0, card.w - 234), 24), g.fallback(task.Title, task.ID), 14.5, .semibold, p_pal.text, false);

        var att_buf: [32]u8 = undefined;
        const att = try std.fmt.bufPrint(&att_buf, "{s} {d}", .{ tr(lang, "Attempt", "尝试"), @max(@as(i64, 1), task.Attempt) });
        try g.pill(c, rect(card.right() - 180, card.y + 14, 78, 20), att, p_pal.text_muted, 11);
        const state_lbl = if (task.State.len > 0) task.State else "queued";
        try g.pill(c, rect(card.right() - 96, card.y + 14, 84, 20), state_lbl, accent, 11);

        // 5-stage pipeline visualization
        const seg_gap: f32 = 6;
        const seg_w = (card.w - 24 - seg_gap * 4) / 5;
        const py = card.y + 48;
        for (0..5) |si| {
            const sx = card.x + 12 + g.num(si) * (seg_w + seg_gap);
            const reached = stage >= @as(i32, @intCast(si));
            const cur = stage == @as(i32, @intCast(si));
            const bar_col = if (is_blocked and si == 2)
                p_pal.warning
            else if (stage >= 5 or (reached and !cur))
                p_pal.success
            else if (cur) blk: {
                const ph = s.pulse(c);
                break :blk g.theme.mix(p_pal.accent, p_pal.accent2, ph * 0.45);
            } else p_pal.surface_raised;
            try c.box(rect(sx, py, seg_w, 5), 2.5, bar_col);
            const lbl = if (lang == .zh_CN) stages_zh[si] else stages_en[si];
            try c.label(rect(sx, py + 7, seg_w, 16), lbl, 11, if (cur or reached) p_pal.text else p_pal.text_subtle, true);
        }

        // Contract / Check / Detail preview strip
        const preview_y = card.y + 78;
        try c.border(rect(card.x + 12, preview_y, card.w - 24, 48), 8, p_pal.surface, p_pal.border_subtle, 1);
        const contract_line = if (task.Contract.len > 0)
            try std.fmt.allocPrint(c.temp(), "{s}: {s}", .{ tr(lang, "Contract", "契约"), g.firstLine(task.Contract) })
        else if (task.ContractDigest.len > 0)
            try std.fmt.allocPrint(c.temp(), "{s}: {s}", .{ tr(lang, "Contract", "契约"), task.ContractDigest[0..@min(12, task.ContractDigest.len)] })
        else
            try std.fmt.allocPrint(c.temp(), "{s}: {s}", .{ tr(lang, "Request", "任务"), g.firstLine(task.Request) });
        try c.labelStyled(rect(card.x + 20, preview_y + 4, card.w - 40, 19), contract_line, .{ .px = 11.5, .mono = true, .color = p_pal.text });
        const check_line = if (task.Check.len > 0)
            try std.fmt.allocPrint(c.temp(), "{s}: {s}", .{ tr(lang, "Check", "校验"), g.firstLine(task.Check) })
        else
            g.firstLine(task.Detail);
        try c.labelStyled(rect(card.x + 20, preview_y + 24, card.w - 40, 19), check_line, .{ .px = 11.5, .mono = true, .color = p_pal.text_muted });

        // Claude Review Findings list with clickable file:line jump
        var fy = preview_y + 54;
        if (shown_findings > 0) {
            const rev = linked_review.?;
            const hdr = try std.fmt.allocPrint(c.temp(), "{s} · {s} ({d}){s}", .{
                tr(lang, "Claude Review Findings", "Claude 审查发现"),
                g.fallback(rev.Verdict.decision, "review"),
                findings.len,
                if (rev.Stale) tr(lang, " [Stale]", " [已过期]") else "",
            });
            try c.labelWeight(rect(card.x + 12, fy, card.w - 24, 20), hdr, 12, .semibold, p_pal.warning, false);
            fy += 24;
            for (findings[0..shown_findings], 0..) |fnd, fi| {
                const fr = rect(card.x + 12, fy, card.w - 24, 22);
                const loc = try std.fmt.allocPrint(c.temp(), "{s}:{d}", .{ fnd.file, fnd.line });
                const loc_w = @min(190, g.num(loc.len) * 6.5 + 16);
                const fid = g.w.childId(g.itemId(g.id("board.finding"), task.ID), fi);
                const fhit = try c.control(fid, rect(fr.x, fr.y, loc_w, 21), fnd.file.len > 0);
                try c.box(rect(fr.x, fr.y, loc_w, 21), 5, if (fhit.hovered) p_pal.accent_surface else p_pal.surface);
                try c.labelStyled(rect(fr.x + 6, fr.y, loc_w - 12, 21), loc, .{ .px = 11, .mono = true, .color = p_pal.accent });
                if (fhit.clicked and fnd.file.len > 0) {
                    s.emit(.{ .handoff_open_finding = .{ .file = fnd.file, .line = fnd.line } });
                }
                try c.label(rect(fr.x + loc_w + 8, fr.y, @max(0, fr.w - loc_w - 8), 21), fnd.issue, 12, p_pal.text_muted, false);
                fy += 26;
            }
        }

        // Action buttons row
        const act_y = card.bottom() - 36;
        var ax = card.x + 12;
        if (std.ascii.eqlIgnoreCase(task.State, "ready") or std.ascii.eqlIgnoreCase(task.State, "reviewing")) {
            if (try g.button(c, g.w.childId(g.id("board.ho.accept"), ti), rect(ax, act_y, 92, 27), tr(lang, "Accept", "接受移交"), .primary))
                s.emit(.{ .handoff_accept = task.ID });
            ax += 98;
            if (try g.button(c, g.w.childId(g.id("board.ho.revise"), ti), rect(ax, act_y, 122, 27), tr(lang, "Request revision", "请求修改"), .secondary))
                s.emit(.{ .handoff_request_revision = task.ID });
            ax += 128;
        }
        if (task.WorkerThreadID.len > 0) {
            if (try g.button(c, g.w.childId(g.id("board.ho.worker"), ti), rect(ax, act_y, 100, 27), tr(lang, "Open worker", "查看执行者"), .subtle))
                s.emit(.{ .handoff_open_worker = task.WorkerThreadID });
            ax += 106;
        }
        if (!is_done and !is_cancelled) {
            if (try g.button(c, g.w.childId(g.id("board.ho.cancel"), ti), rect(card.right() - 88, act_y, 76, 27), tr(lang, "Cancel", "取消"), .ghost))
                s.emit(.{ .handoff_cancel = task.ID });
        }
    }
}

pub fn paint(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const b = &s.board;
    const lang = s.language;
    const right = r.right() - 12;
    const filter_w = @min(210, @max(96, r.w * 0.17));
    const ai_w: f32 = if (r.w >= 860) (if (lang == .zh_CN) 96 else 104) else 0;
    const sync_w: f32 = if (lang == .zh_CN) 98 else 112;
    const new_w: f32 = if (lang == .zh_CN) 82 else 90;
    const tabs_w: f32 = @min(290, @max(170, r.w * 0.25));

    // Right-aligned toolbar controls
    var rx = right;
    const sync_r = rect(rx - sync_w, r.y + 8, sync_w, 34);
    if (try g.button(c, g.id("board.sync"), sync_r, tr(lang, "Sync GitHub", "同步 GitHub"), .secondary)) s.emit(.board_sync_github);
    rx = sync_r.x - 6;

    const new_r = rect(rx - new_w, r.y + 8, new_w, 34);
    if (try g.button(c, g.id("board.new"), new_r, tr(lang, "New card", "新建卡片"), .primary)) {
        b.composing = !b.composing;
        b.ai_open = false;
        b.focus_draft = b.composing;
        c.requestFrame();
    }
    rx = new_r.x - 6;

    if (ai_w > 0) {
        const ai_r = rect(rx - ai_w, r.y + 8, ai_w, 34);
        if ((try g.w.button(c, g.id("board.ai"), ai_r, .{ .variant = if (b.ai_open) .accent_pill else .subtle, .leading = .sparkles, .label = tr(lang, "AI Plan", "AI 拆解") })).clicked) {
            b.ai_open = !b.ai_open;
            b.composing = false;
            c.requestFrame();
        }
        rx = ai_r.x - 6;
    }

    const filter_r = rect(rx - filter_w, r.y + 8, filter_w, 34);
    _ = try g.w.textInput(c, g.id("board.filter"), filter_r, &b.filter, .{ .placeholder = tr(lang, "Filter cards", "筛选卡片") });
    rx = filter_r.x - 10;

    // Sub-tabs switcher: Board / GitHub Issues / Handoffs
    const tab_r = rect(rx - tabs_w, r.y + 10, tabs_w, 30);
    const tab_sel = try g.w.segmentedControl(c, g.id("board.tabs"), tab_r, &.{
        tr(lang, "Board", "看板"),
        tr(lang, "Issues", "议题"),
        tr(lang, "Handoffs", "移交"),
    }, @backingInt(b.tab));
    if (tab_sel.changed) {
        b.tab = @fromBackingInt(@intCast(tab_sel.index));
        b.selected_card = null;
        c.requestFrame();
    }

    try g.title(c, rect(r.x + 15, r.y + 8, @max(60, tab_r.x - r.x - 24), 34), .layout_kanban, tr(lang, "Task board", "任务看板"));

    var top: f32 = 54;
    if (b.composing) {
        const key = g.id("board.draft");
        if (b.focus_draft and c.layout.setFocus(key)) b.focus_draft = false;
        const input = try g.w.textInput(c, key, rect(r.x + 12, r.y + 52, r.w - 181, 32), &b.draft, .{ .placeholder = tr(lang, "Card title", "卡片标题") });
        const add = try g.button(c, g.id("board.add"), rect(right - 153, r.y + 52, 70, 32), tr(lang, "Add", "添加"), .primary);
        if (try g.button(c, g.id("board.dismiss"), rect(right - 77, r.y + 52, 77, 32), tr(lang, "Cancel", "取消"), .subtle)) b.composing = false;
        if (input.submitted or add) try b.add(s);
        if (!b.composing) c.requestFrame();
        top = 96;
    } else if (b.ai_open) {
        const ai_in = try g.w.textInput(c, g.id("board.ai.prompt"), rect(r.x + 12, r.y + 52, r.w - 230, 32), &b.ai_prompt, .{
            .placeholder = tr(lang, "Describe goal for AI task breakdown…", "描述目标，由 AI 自动拆解任务卡片…"),
        });
        const prompt_txt = std.mem.trim(u8, b.ai_prompt.text(), " \t\r\n");
        const gen = try g.w.button(c, g.id("board.ai.submit"), rect(right - 204, r.y + 52, 120, 32), .{
            .variant = .primary,
            .leading = .sparkles,
            .label = tr(lang, "Generate", "生成拆解"),
            .disabled = prompt_txt.len == 0,
        });
        if (try g.button(c, g.id("board.ai.cancel"), rect(right - 78, r.y + 52, 78, 32), tr(lang, "Cancel", "取消"), .subtle)) b.ai_open = false;
        if ((ai_in.submitted or gen.clicked) and prompt_txt.len > 0) {
            const owned_prompt = try b.intern(s.allocator, prompt_txt);
            try b.ai_prompt.setText("");
            b.ai_open = false;
            s.emit(.{ .board_generate = .{ .project_id = b.project_id, .prompt = owned_prompt } });
            c.requestFrame();
        }
        top = 96;
    }

    const full_body = rect(r.x + 12, r.y + top, r.w - 24, @max(0, r.h - top - 12));
    if (b.tab == .issues) {
        b.prev_body = .{};
        return paintIssuesTab(c, full_body, s);
    }
    if (b.tab == .handoffs) {
        b.prev_body = .{};
        return paintHandoffsTab(c, full_body, s);
    }

    // Board tab with optional editable Card Inspector drawer on the right
    const insp_idx = if (b.selected_card) |k| b.find(k) else null;
    if (insp_idx == null) b.selected_card = null;
    const insp_w: f32 = if (insp_idx != null and full_body.w >= 680) 280 else 0;
    const body = rect(full_body.x, full_body.y, full_body.w - (if (insp_w > 0) insp_w + 10 else 0), full_body.h);

    var nodes: [4]core.layout.Node = @splat(.{ .style = .{ .height = body.h } });
    var grid = core.layout.Node{ .style = .{ .layout = .{ .grid = .{ .columns = .{ .fixed = 4 }, .gap = 9 } } }, .children = &nodes };
    var layout = core.layout.Engine.init(c.temp());
    defer layout.deinit();
    try layout.layout(&grid, body);
    for (&b.bounds, nodes) |*dest, node| dest.* = node.rect;
    b.dragInput(c, s);
    const layout_resized = b.prev_body.w > 0 and (@abs(body.x - b.prev_body.x) > 1.0 or @abs(body.y - b.prev_body.y) > 1.0 or @abs(body.w - b.prev_body.w) > 1.0);
    const FlyingCard = struct { index: usize, card: Card, col: Column, r: Rect, owner: u64, flight: FlightOffset };
    var flying: std.ArrayList(FlyingCard) = .empty;
    var pending: ?struct { index: usize, edit: Edit } = null;
    const search = std.mem.trim(u8, b.filter.text(), " \t\n");
    for (columns, b.bounds, 0..) |col, q, ix| {
        const tint = colInk(c, col);
        const highlight = if (b.drag) |drag| drag.moving and q.contains(c.pointer) else false;
        try c.border(q, 12, c.palette.bg2, if (highlight) tint else c.palette.border_subtle, if (highlight) 2 else 1);
        try g.dot(c, .{ .x = q.x + 15, .y = q.y + 22 }, 3.5, tint);
        try c.label(rect(q.x + 25, q.y + 4, q.w - 67, 35), colName(lang, col), 15, c.palette.text, false);
        var count: usize = 0;
        for (b.cards.items) |card| if (card.column() == col and matches(card, search)) {
            count += 1;
        };
        try g.pill(c, rect(q.right() - 37, q.y + 11, 28, 21), try std.fmt.allocPrint(c.temp(), "{d}", .{count}), tint, 12);
        const list = rect(q.x + 2, q.y + 41, q.w - 4, @max(0, q.h - 45));
        const owner = g.w.childId(g.id("board.list"), ix);
        const clip = try g.Clip.begin(c, list, owner);
        defer clip.end(c);
        try c.region(owner, list, false, .default);
        const stride = 182;
        g.wheelOffset(c, owner, &b.scroll[ix], g.num(count) * stride, list.h);
        const scroll_delta = b.scroll[ix] - b.prev_scroll[ix];
        var y = list.y + 2 - b.scroll[ix];
        for (b.cards.items, 0..) |card, index| {
            if (card.column() != col or !matches(card, search)) continue;
            const cr = rect(list.x + 5, y, list.w - 10, 174);
            y += stride;
            if (cr.intersect(list).isEmpty()) continue;
            const flight = try resolveCardFlight(c, b, cardId(card.item.id), card.item.id, ix, cr, scroll_delta, layout_resized);
            if (flight.cross_column) {
                try flying.append(c.temp(), .{ .index = index, .card = card, .col = col, .r = cr, .owner = owner, .flight = flight });
                continue;
            }
            if (try drawCard(c, cr, card, col, s, flight)) |edit| pending = .{ .index = index, .edit = edit };
        }
        const content_h = g.num(count) * stride;
        if (content_h > list.h and list.h > 0) {
            const thumb = @min(list.h, @max(20, list.h * list.h / content_h));
            const top_offset = b.scroll[ix] / (content_h - list.h) * (list.h - thumb);
            try c.box(rect(list.right() - 2, list.y + top_offset, 2, thumb), 1, c.palette.text_subtle);
        }
        if (count == 0) try c.label(rect(list.x, list.y + 13, list.w, 24), if (search.len != 0) tr(lang, "No matches", "无匹配结果") else tr(lang, "No cards", "暂无卡片"), 12, c.palette.text_subtle, true);
    }
    if (flying.items.len > 0) {
        const fly_clip = try g.Clip.begin(c, body, null);
        defer fly_clip.end(c);
        for (flying.items) |fc| {
            const prev_wheel = c.layer.wheel;
            c.layer.wheel = fc.owner;
            defer c.layer.wheel = prev_wheel;
            if (try drawCard(c, fc.r, fc.card, fc.col, s, fc.flight)) |edit| pending = .{ .index = fc.index, .edit = edit };
        }
    }
    b.prev_body = body;
    b.prev_scroll = b.scroll;
    if (insp_w > 0) {
        if (insp_idx) |idx| {
            try paintCardInspector(c, rect(full_body.right() - insp_w, full_body.y, insp_w, full_body.h), s, idx);
        }
    }
    if (pending) |change| {
        switch (change.edit) {
            .move => |to| b.move(s, change.index, to),
            .delete => {
                const card = b.cards.orderedRemove(change.index);
                if (b.selected_card == cardId(card.item.id)) b.selected_card = null;
                s.emit(.{ .board_delete_card = card.item.id });
                card.release(s.allocator);
            },
        }
        c.requestFrame();
    }
}
