const std = @import("std");
const core = @import("core");
const p = @import("app").protocol;
const g = @import("drawing.zig");
const studio = @import("mod.zig");
const rect = g.rect;
const Rect = g.Rect;
const Editor = core.editor_core.EditorCore;
pub const Column = enum { backlog, in_progress, review, done };
const columns = [_]Column{ .backlog, .in_progress, .review, .done };
const names = [_][]const u8{ "Backlog", "In Progress", "Review", "Done" };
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
    cards: std.ArrayList(Card) = .empty,
    filter: Editor,
    draft: Editor,
    composing: bool = false,
    focus_draft: bool = false,
    serial: usize = 0,
    scroll: [4]f32 = @splat(0),
    bounds: [4]Rect = @splat(.{}),
    drag: ?struct { card: u64, start: g.Point, moving: bool = false } = null,

    pub fn init(a: std.mem.Allocator) !State {
        var filter = try Editor.init(a, .{});
        errdefer filter.deinit();
        return .{ .filter = filter, .draft = try Editor.init(a, .{}) };
    }
    pub fn deinit(b: *State, a: std.mem.Allocator) void {
        for (b.cards.items) |card| card.release(a);
        b.cards.deinit(a);
        b.filter.deinit();
        b.draft.deinit();
    }
    /// Snapshot strings and label arrays are borrowed until replaced.
    pub fn load(b: *State, a: std.mem.Allocator, snapshot: p.BoardState) !void {
        const items = snapshot.items orelse &.{};
        var next = try std.ArrayList(Card).initCapacity(a, items.len);
        for (items) |it| next.appendAssumeCapacity(.{ .item = it });
        for (b.cards.items) |card| card.release(a);
        b.cards.deinit(a);
        b.cards = next;
        b.project_id = snapshot.project_id;
        b.drag = null;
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
                    if (b.columnAt(pt)) |col| if (b.find(drag.card)) |index| {
                        if (drag.moving or @abs(pt.x - drag.start.x) > 5) b.move(s, index, col);
                    };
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
fn drawCard(c: *g.C, r: Rect, card: Card, col: Column, s: *studio.StudioState) !?Edit {
    const it = card.item;
    const key = cardId(it.id);
    try c.region(key, r, true, .grab);
    const dragging = if (s.board.drag) |d| d.moving and d.card == key else false;
    try c.border(r, 9, c.palette.panel_opaque, if (dragging) c.palette.accent else c.palette.border, 1);
    const x = r.x + 9;
    const w = r.w - 18;
    const ix = @backingInt(col);
    try c.label(rect(x, r.y + 7, w - 24, 24), it.title, 15, c.palette.text, false);
    if (try g.iconButton(c, g.w.childId(key, 0), rect(r.right() - 27, r.y + 6, 22, 22), .trash, "Delete card")) return .delete;
    const priority = card.priorityLabel();
    const tag_w = @min(68, w * 0.43);
    try g.pill(c, rect(x, r.y + 36, tag_w, 19), priority, if (std.ascii.eqlIgnoreCase(priority, "high")) c.palette.warning else c.palette.text_muted, 10);
    try g.pill(c, rect(x + tag_w + 5, r.y + 36, @min(87, w - tag_w - 5), 19), names[ix], colInk(c, col), 10);
    const link = if (card.pr.len != 0) card.pr else if (it.issue_number > 0) try std.fmt.allocPrint(c.temp(), "#{d}", .{it.issue_number}) else "";
    const link_w = if (link.len > 0) @min(87, w * 0.42) else 0;
    const agent_w = @min(116, w - link_w - 4);
    try c.box(rect(x, r.y + 60, agent_w, 20), 10, c.palette.surface);
    const agent_mark = rect(x + 6, r.y + 63, 14, 14);
    if (it.assigned_agent.len > 0) try c.runtimeBrand(it.assigned_agent, agent_mark, null) else try c.icon(.users, agent_mark, c.palette.icon_muted);
    try c.label(rect(x + 24, r.y + 59, agent_w - 28, 22), g.fallback(it.assigned_agent, "Unassigned"), 11, c.palette.text_muted, false);
    if (link.len != 0) {
        const lx = x + agent_w + 4;
        try c.box(rect(lx, r.y + 60, link_w, 20), 10, c.palette.accent_surface);
        try c.icon(if (card.pr.len > 0 or std.mem.find(u8, it.issue_url, "/pull/") != null) .git_pr else .link, rect(lx + 5, r.y + 63, 14, 14), c.palette.accent);
        try c.label(rect(lx + 22, r.y + 59, link_w - 24, 22), link, 11, c.palette.accent, false);
    }
    try c.label(rect(x, r.y + 83, w, 21), g.firstLine(it.description), 12, c.palette.text_muted, false);
    const half = (w - 5) / 2;
    const compact = r.w < 188;
    const dag = try g.w.button(c, g.w.childId(key, 1), rect(x, r.y + 111, half, 27), .{ .label = if (compact) "DAG" else "Launch DAG", .variant = .accent_pill });
    if (dag.clicked) s.emit(.{ .board_launch_dag = it.id });
    if (try g.button(c, g.w.childId(key, 2), rect(x + half + 5, r.y + 111, half, 27), if (compact) "Tern" else "Launch Tern", .subtle)) s.emit(.{ .board_launch_tern = it.id });
    if (ix > 0 and try g.iconButton(c, g.w.childId(key, 3), rect(x, r.y + 144, 28, 23), .arrow_left, "Previous column")) return .{ .move = columns[ix - 1] };
    if (ix < 3 and try g.iconButton(c, g.w.childId(key, 4), rect(r.right() - 37, r.y + 144, 28, 23), .arrow_right, "Next column")) return .{ .move = columns[ix + 1] };
    return null;
}
pub fn paint(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const b = &s.board;
    const right = r.right() - 12;
    const filter_w = @min(230, @max(100, r.w * 0.20));
    try g.title(c, rect(r.x + 15, r.y + 8, r.w - filter_w - 267, 34), .layout_kanban, "Task board");
    _ = try g.w.textInput(c, g.id("board.filter"), rect(right - 229 - filter_w, r.y + 8, filter_w, 34), &b.filter, .{ .placeholder = "Filter cards" });
    if (try g.button(c, g.id("board.new"), rect(right - 218, r.y + 8, 92, 34), "New card", .primary)) {
        b.composing = !b.composing;
        b.focus_draft = b.composing;
        c.requestFrame();
    }
    if (try g.button(c, g.id("board.sync"), rect(right - 117, r.y + 8, 117, 34), "Sync GitHub", .secondary)) s.emit(.board_sync_github);
    if (b.composing) {
        const key = g.id("board.draft");
        if (b.focus_draft and c.layout.setFocus(key)) b.focus_draft = false;
        const input = try g.w.textInput(c, key, rect(r.x + 12, r.y + 52, r.w - 181, 32), &b.draft, .{ .placeholder = "Card title" });
        const add = try g.button(c, g.id("board.add"), rect(right - 153, r.y + 52, 70, 32), "Add", .primary);
        if (try g.button(c, g.id("board.dismiss"), rect(right - 77, r.y + 52, 77, 32), "Cancel", .subtle)) b.composing = false;
        if (input.submitted or add) try b.add(s);
        if (!b.composing) c.requestFrame();
    }
    const top: f32 = if (b.composing) 98 else 56;
    const body = rect(r.x + 12, r.y + top, r.w - 24, r.h - top - 12);
    var nodes: [4]core.layout.Node = @splat(.{ .style = .{ .height = body.h } });
    var grid = core.layout.Node{ .style = .{ .layout = .{ .grid = .{ .columns = .{ .fixed = 4 }, .gap = 9 } } }, .children = &nodes };
    var layout = core.layout.Engine.init(c.temp());
    defer layout.deinit();
    try layout.layout(&grid, body);
    for (&b.bounds, nodes) |*dest, node| dest.* = node.rect;
    b.dragInput(c, s);
    var pending: ?struct { index: usize, edit: Edit } = null;
    const search = std.mem.trim(u8, b.filter.text(), " \t\n");
    for (columns, b.bounds, 0..) |col, q, ix| {
        const tint = colInk(c, col);
        const highlight = if (b.drag) |drag| drag.moving and q.contains(c.pointer) else false;
        try c.border(q, 12, c.palette.bg2, if (highlight) tint else c.palette.border_subtle, if (highlight) 2 else 1);
        try g.dot(c, .{ .x = q.x + 15, .y = q.y + 22 }, 3.5, tint);
        try c.label(rect(q.x + 25, q.y + 4, q.w - 67, 35), names[ix], 15, c.palette.text, false);
        var count: usize = 0;
        for (b.cards.items) |card| if (card.column() == col and matches(card, search)) {
            count += 1;
        };
        try g.pill(c, rect(q.right() - 37, q.y + 11, 28, 21), try std.fmt.allocPrint(c.temp(), "{d}", .{count}), tint, 12);
        const list = rect(q.x + 4, q.y + 43, q.w - 8, q.h - 48);
        const owner = g.w.childId(g.id("board.list"), ix);
        const clip = try g.Clip.begin(c, list, owner);
        defer clip.end(c);
        try c.region(owner, list, false, .default);
        const stride = 182;
        g.wheelOffset(c, owner, &b.scroll[ix], g.num(count) * stride, list.h);
        var y = list.y - b.scroll[ix];
        for (b.cards.items, 0..) |card, index| {
            if (card.column() != col or !matches(card, search)) continue;
            const cr = rect(list.x + 3, y, list.w - 6, 174);
            y += stride;
            if (cr.intersect(list).isEmpty()) continue;
            if (try drawCard(c, cr, card, col, s)) |edit| pending = .{ .index = index, .edit = edit };
        }
        const content_h = g.num(count) * stride;
        if (content_h > list.h and list.h > 0) {
            const thumb = @min(list.h, @max(20, list.h * list.h / content_h));
            const top_offset = b.scroll[ix] / (content_h - list.h) * (list.h - thumb);
            try c.box(rect(list.right() - 2, list.y + top_offset, 2, thumb), 1, c.palette.text_subtle);
        }
        if (count == 0) try c.label(rect(list.x, list.y + 11, list.w, 24), if (search.len != 0) "No matches" else "No cards", 12, c.palette.text_subtle, true);
    }
    if (pending) |change| {
        switch (change.edit) {
            .move => |to| b.move(s, change.index, to),
            .delete => {
                const card = b.cards.orderedRemove(change.index);
                s.emit(.{ .board_delete_card = card.item.id });
                card.release(s.allocator);
            },
        }
        c.requestFrame();
    }
}
