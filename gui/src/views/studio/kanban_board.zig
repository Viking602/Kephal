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
const agents = [_][]const u8{ "claude", "codex", "agy", "pi", "dim", "opencode" };
const agent_names = [_][]const u8{ "Claude", "Codex", "AGY", "Pi", "Dim", "OpenCode" };
const sources = [_][]const u8{ "", "github", "agent", "dag", "manual" };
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
    last_draw: ?Rect = null,
    entered_at: ?f64 = null,

    fn cloneItem(a: std.mem.Allocator, item: p.BoardItem) !p.BoardItem {
        var copy = item;
        inline for (.{ "id", "project_id", "title", "description", "source", "issue_url", "column", "assigned_agent", "workflow", "terminal_block_id", "created_at", "updated_at" }) |name| {
            @field(copy, name) = try a.dupe(u8, @field(item, name));
        }
        if (item.labels) |labels| {
            const owned = try a.alloc([]const u8, labels.len);
            for (owned, labels) |*dst, label| dst.* = try a.dupe(u8, label);
            copy.labels = owned;
        }
        return copy;
    }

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

const Departing = struct {
    arena: std.heap.ArenaAllocator,
    card: Card,
    rect: Rect,
    start: ?f64 = null,
};

pub const State = struct {
    snapshot_arena: ?std.heap.ArenaAllocator = null,
    departing: std.ArrayList(Departing) = .empty,
    project_id: []const u8 = "",
    tab: BoardTab = .board,
    page_reveal: g.PageReveal = .{},
    cards: std.ArrayList(Card) = .empty,
    /// null until the project has synced with GitHub; empty after a sync that found no open issue.
    board_issues: ?[]const p.GitHubIssue = null,
    repo_slug: []const u8 = "",
    tasks: []const p.Task = &.{},
    reviews: []const p.Review = &.{},
    string_pool: std.ArrayList([]u8) = .empty,
    label_pool: std.ArrayList([][]const u8) = .empty,
    filter: Editor,
    draft: Editor,
    draft_desc: Editor,
    draft_agent: usize = 0,
    draft_agent_menu: bool = false,
    draft_workflow: Editor,
    draft_column: Column = .backlog,
    agent_filter: usize = 0,
    source_filter: usize = 0,
    source_menu: bool = false,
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
    inspector_scroll: f32 = 0,
    bounds: [4]Rect = @splat(.{}),
    prev_body: Rect = .{},
    drag: ?struct { card: u64, start: g.Point, moving: bool = false } = null,
    just_dropped: ?u64 = null,

    pub fn init(a: std.mem.Allocator) !State {
        var filter = try Editor.init(a, .{ .multiline = false });
        errdefer filter.deinit();
        var draft = try Editor.init(a, .{ .multiline = false });
        errdefer draft.deinit();
        var draft_desc = try Editor.init(a, .{});
        errdefer draft_desc.deinit();
        var draft_workflow = try Editor.init(a, .{ .multiline = false });
        errdefer draft_workflow.deinit();
        try draft_workflow.setText("direct_cli");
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
            .draft_desc = draft_desc,
            .draft_workflow = draft_workflow,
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
        if (b.snapshot_arena) |*arena| arena.deinit();
        for (b.departing.items) |*exit| exit.arena.deinit();
        b.departing.deinit(a);
        for (b.string_pool.items) |s| a.free(s);
        b.string_pool.deinit(a);
        for (b.label_pool.items) |ls| a.free(ls);
        b.label_pool.deinit(a);
        b.filter.deinit();
        b.draft.deinit();
        b.draft_desc.deinit();
        b.draft_workflow.deinit();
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

    /// Retain card data across asynchronous snapshot replacement and bounded exit animations.
    pub fn load(b: *State, a: std.mem.Allocator, snapshot: p.BoardState) !void {
        const items = snapshot.items orelse &.{};
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        var next = try std.ArrayList(Card).initCapacity(a, items.len);
        errdefer next.deinit(a);
        var present: std.AutoHashMapUnmanaged(u64, usize) = .empty;
        defer present.deinit(a);
        for (items, 0..) |item, i| {
            try present.put(a, cardId(item.id), i);
            next.appendAssumeCapacity(.{ .item = try Card.cloneItem(arena.allocator(), item) });
        }
        const initial = b.departing.items.len;
        errdefer {
            for (b.departing.items[initial..]) |*exit| exit.arena.deinit();
            b.departing.shrinkRetainingCapacity(initial);
        }
        for (b.cards.items) |card| {
            if (present.get(cardId(card.item.id))) |i| {
                next.items[i].entered_at = card.entered_at;
                next.items[i].last_draw = card.last_draw;
            } else try b.retainExit(a, card, null);
        }
        for (b.cards.items) |card| card.release(a);
        b.cards.deinit(a);
        if (b.snapshot_arena) |*old| old.deinit();
        b.snapshot_arena = arena;
        b.cards = next;
        b.board_issues = snapshot.issues;
        b.repo_slug = snapshot.repo_slug;
        b.project_id = snapshot.project_id;
        b.drag = null;
        b.just_dropped = null;
        if (b.selected_card) |key| if (!present.contains(key)) {
            b.selected_card = null;
        };
        b.synced_card = null;
    }

    fn retainExit(b: *State, a: std.mem.Allocator, card: Card, start: ?f64) !void {
        const r = card.last_draw orelse return;
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const copy = try Card.cloneItem(arena.allocator(), card.item);
        try b.departing.append(a, .{ .arena = arena, .rect = r, .card = .{ .item = copy }, .start = start });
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
        const item = p.BoardItem{
            .id = id,
            .project_id = b.project_id,
            .title = owned,
            .description = try b.intern(a, std.mem.trim(u8, b.draft_desc.text(), " \t\r\n")),
            .assigned_agent = agents[b.draft_agent],
            .workflow = try b.intern(a, g.fallback(std.mem.trim(u8, b.draft_workflow.text(), " \t\r\n"), "direct_cli")),
            .column = @tagName(b.draft_column),
            .source = "manual",
        };
        try b.draft.setText("");
        try b.draft_desc.setText("");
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

fn matches(card: Card, search: *const core.search.Query, b: *const State) bool {
    const item = card.item;
    if (b.agent_filter != 0 and !std.ascii.eqlIgnoreCase(g.fallback(std.mem.trim(u8, item.assigned_agent, " \t"), "claude"), agents[b.agent_filter - 1])) return false;
    if (b.source_filter != 0 and !std.ascii.eqlIgnoreCase(g.fallback(std.mem.trim(u8, item.source, " \t"), "manual"), sources[b.source_filter])) return false;
    if (search.literal.len == 0) return true;
    if (item.issue_number > 0) {
        var buf: [24]u8 = undefined;
        const issue = std.fmt.bufPrint(&buf, "#{d}", .{item.issue_number}) catch unreachable;
        if (search.matchesLiteral(issue)) return true;
    }
    if (search.matches(item.title) or search.matches(item.description)) return true;
    for ([_][]const u8{ item.workflow, item.assigned_agent, card.pr, item.id }) |value| if (search.matchesLiteral(value)) return true;
    for (item.labels orelse &.{}) |tag| if (search.matches(tag)) return true;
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
    if (tw.active and !c.paused()) c.animate();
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

fn cardText(c: *g.C, r: Rect, bytes: []const u8, title: bool, draw: bool) !f32 {
    const px: f32 = if (title) 12.5 else 11.5;
    var layout = try c.text.layoutLines(c.temp(), bytes, .{ .px = px * c.scale, .weight = if (title) g.w.numericWeight(620) else .regular }, @max(1, r.w * c.scale), .word, false);
    defer layout.deinit();
    layout.line_height = px * c.scale * @as(f32, if (title) 1.38 else 1.42);
    if (draw) try layout.emitGlyphs(c.scene, r.x * c.scale, r.y * c.scale, if (title) c.palette.text else c.palette.text_muted);
    return g.num(layout.lines.items.len) * layout.line_height / c.scale;
}
fn truncateDesc(text: []const u8) []const u8 {
    if (text.len <= 96) return text;
    var cut: usize = 96;
    while (cut > 0 and (text[cut] & 0xC0) == 0x80) cut -= 1;
    return text[0..cut];
}
fn cardHeight(c: *g.C, card: Card, width: f32) !f32 {
    const compact = width + 14 < 236;
    const r = rect(0, 0, width - if (compact) @as(f32, 20) else 24, 0);
    var height: f32 = if (compact) 19 else 22;
    height += 27 + try cardText(c, r, card.item.title, true, false);
    if (card.item.description.len > 0) height += 4 + try cardText(c, r, truncateDesc(card.item.description), false, false);
    if (card.item.labels) |labels| if (labels.len > 0) {
        height += 24;
    };
    if (card.column() != .done or card.item.terminal_block_id.len > 0) height += 34;
    return height;
}
fn cardAction(c: *g.C, key: u64, r: Rect, label: []const u8, enabled: bool) !bool {
    const glass = @import("ui").glass;
    const hit = if (enabled) try c.control(key, r, true) else g.w.Interaction{};
    const press = try g.w.ButtonPress.begin(c, key, hit);
    defer press.apply(c, r);
    if (enabled) press.trackPointer(c, r);
    try glass.paintLiquidButtonEx(c, r, r.h / 2, .glass, hit.hovered, hit.pressed, hit.focused, !enabled, press.hover, press.lean(c, r), press.amount, press.light);
    try c.labelWeight(r, label, 10.5, .medium, glass.buttonInk(c.palette, .glass, !enabled), true);
    return hit.clicked;
}
fn drawCard(c: *g.C, r: Rect, card: Card, col: Column, s: *studio.StudioState, flight: FlightOffset, exit_start: ?f64) !?Edit {
    const lang = s.language;
    const it = card.item;
    const key = cardId(it.id);
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    if (exit_start == null) try c.region(key, r, true, .grab);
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
    const hover_t = if (exit_start != null) 0 else try c.tween(hover_key, if (card_hovered) 1.0 else 0.0, 0.15, .softEase);

    if (hover_t > 0.01 and !dragging and c.palette.glass_level > 0.005) {
        var q = c.pixels(r);
        q[1] += (3.0 + 2.0 * hover_t) * c.scale;
        const sh_col = if (selected) g.theme.withAlpha(c.palette.accent, 0.14 + 0.04 * hover_t) else g.theme.withAlpha(c.palette.shadow, 0.12 * hover_t);
        try c.scene.shadow(q, 12 * c.scale, sh_col, (6.0 + 3.0 * hover_t) * c.scale, c.pixels(r), false);
    }
    const card_bd = if (dragging)
        c.palette.accent
    else if (selected)
        g.theme.withAlpha(c.palette.accent, 0.75)
    else
        g.theme.mix(c.palette.border_subtle, c.palette.border_strong, hover_t);
    try c.border(r, 12, c.palette.surface_raised, card_bd, if (selected or dragging) 1.5 else 1 / c.scale);
    const pad: f32 = if (r.w + 14 < 236) 10 else 12;
    const x = r.x + pad;
    const inner = r.w - pad * 2;
    var y = r.y + if (r.w + 14 < 236) @as(f32, 9.5) else 11;
    const compact = r.w + 14 < 236;
    const github = std.mem.eql(u8, it.source, "github");
    const is_ai = std.mem.eql(u8, it.source, "agent");
    const is_dag = std.mem.eql(u8, it.source, "dag");
    const source = if (github) try std.fmt.allocPrint(c.temp(), "GH #{d}", .{it.issue_number}) else if (is_ai) "AI" else if (is_dag) "DAG" else tr(lang, "Manual", "人工");
    const source_w = @min(inner * 0.52, 12 + (try c.text.measure(source, .{ .px = 10 * c.scale }, 0)).width / c.scale);
    const badge = rect(x, y + 1, source_w, 18);
    const src_tint = if (github) c.palette.info else if (is_ai) c.palette.accent else if (is_dag) c.palette.accent2 else c.palette.text_subtle;
    try c.border(badge, 9, if (github or is_ai or is_dag) g.theme.withAlpha(src_tint, 0.12) else c.palette.surface, if (github or is_ai or is_dag) g.theme.withAlpha(src_tint, 0.30) else c.palette.border_subtle, 1);
    try c.labelWeight(badge, source, 10, .medium, src_tint, true);
    const agent = g.fallback(it.assigned_agent, "claude");
    const agent_w = if (compact) @as(f32, 22) else @min(inner * 0.46, 26 + (try c.text.measure(agent, .{ .px = 10.5 * c.scale, .weight = .medium }, 0)).width / c.scale);
    const pill = rect(x + inner - agent_w, y, agent_w, 20);
    try c.border(pill, 6, c.palette.surface, c.palette.border_subtle, 1);
    try c.runtimeBrand(agent, rect(pill.x + 5.5, y + 4.5, 11, 11), null);
    if (!compact) try c.labelWeight(pill.inset(.{ .left = 20.5, .right = 4 }), agent, 10.5, .medium, c.palette.text_muted, false);
    if (!compact and it.workflow.len > 0 and !std.mem.eql(u8, it.workflow, "direct_cli")) {
        const chip = rect(badge.right() + 5, y + 1, @min(@max(0, pill.x - badge.right() - 10), 11 + (try c.text.measure(it.workflow, .{ .px = 9.5 * c.scale, .mono = true }, 0)).width / c.scale), 18);
        try c.box(chip, 6, c.palette.surface);
        try c.labelStyled(chip.inset(.symmetric(5.5, 0)), it.workflow, .{ .px = 9.5, .mono = true, .color = c.palette.text_subtle, .ellipsis = true });
    }
    y += 27;
    y += try cardText(c, rect(x, y, inner, 0), it.title, true, true);
    if (it.description.len > 0) {
        y += 4;
        y += try cardText(c, rect(x, y, inner, 0), truncateDesc(it.description), false, true);
    }
    if (it.labels) |labels| if (labels.len > 0) {
        y += 7;
        var lx = x;
        for (labels[0..@min(3, labels.len)]) |label| {
            const lw = @min(inner, 10 + (try c.text.measure(label, .{ .px = 9.5 * c.scale }, 0)).width / c.scale);
            if (lx + lw > x + inner) break;
            const tr_r = rect(lx, y, lw, 17);
            try c.border(tr_r, 6, g.theme.surfaceFor(c.palette, .keycap), c.palette.border_subtle, 1);
            try c.label(tr_r.inset(.symmetric(4, 0)), label, 9.5, c.palette.text_muted, true);
            lx += lw + 4;
        }
        y += 17;
    };
    y += 7;
    var edit: ?Edit = null;
    const ix = @backingInt(col);
    const has_terminal = it.terminal_block_id.len != 0;
    var ax = x;
    if (has_terminal or col != .done) {
        try c.divider(rect(x, y, inner, 1));
        y += 4;
    }
    if (has_terminal or col != .done) {
        const bw = @min(inner * 0.5, if (has_terminal) @as(f32, 64) else 42);
        if (try cardAction(c, g.w.childId(key, 2), rect(ax, y, bw, 22), if (has_terminal) tr(lang, "Terminal", "终端") else tr(lang, "Run", "运行"), exit_start == null)) {
            if (has_terminal) s.emit(.{ .cli_attach = it.terminal_block_id }) else s.emit(.{ .board_launch_terminal = it.id });
        }
        ax += bw + 4;
    }
    if (ix < 3 and try cardAction(c, g.w.childId(key, 4), rect(@max(ax, x + inner - 62), y, @min(62, @max(0, x + inner - ax)), 22), tr(lang, "Advance", "推进"), exit_start == null)) edit = .{ .move = columns[ix + 1] };
    const leaving = exit_start != null;
    const start = exit_start orelse card.entered_at orelse c.now;
    const duration: f64 = if (leaving) 0.110 else 0.240;
    const t = if (c.paused() or c.instant_transition) 1 else std.math.clamp((c.now - start) / duration, 0, 1);
    const k: f32 = @floatCast(core.motion.Easing.sample(if (leaving) .easeOut else .softEase, t));
    const alpha = if (leaving) 1 - k else k;
    const scale: f32 = if (leaving) 1 - 0.04 * k else 0.98 + 0.02 * k;
    const dy = (if (leaving) @as(f32, 0) else -6 * (1 - k)) - (if (dragging or leaving) @as(f32, 0) else 2.0 * hover_t);
    c.scene.applyPoseAndOpacity(first_item, first_clip, flight.dx * c.scale, (flight.dy + dy) * c.scale, scale, scale, (r.x + r.w / 2) * c.scale, (r.y + r.h / 2) * c.scale, alpha * @as(f32, if (dragging) 0.55 else 1));
    if (t < 1 and !r.intersect(c.layer.clip).isEmpty()) {
        c.animate();
    }
    return edit;
}

fn paintCardInspector(c: *g.C, r: Rect, s: *studio.StudioState, idx: usize) !bool {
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
    const close_r = rect(inner.right() - 28, inner.y, 28, 28);
    const del_r = rect(close_r.x - 8 - 28, inner.y, 28, 28);
    try c.labelWeight(rect(inner.x, inner.y, @max(0, del_r.x - inner.x - 8), 28), tr(lang, "Card inspector", "卡片详情"), 13.5, .semibold, c.palette.text, false);
    if (try g.iconButton(c, g.id("board.insp.close"), close_r, .x, tr(lang, "Close", "关闭"))) {
        b.selected_card = null;
        c.requestFrame();
        return false;
    }
    try c.divider(rect(r.x, r.y + 45, r.w, 1));
    if (try g.iconButton(c, g.w.childId(key, 0), del_r, .trash, tr(lang, "Delete card", "删除卡片"))) {
        return true;
    }
    const foot_h: f32 = 42;
    const body_r = rect(inner.x, r.y + 50, inner.w, @max(0, inner.bottom() - foot_h - (r.y + 50)));
    const insp_owner = g.id("board.insp.scroll");
    {
        const iclip = try g.Clip.begin(c, body_r, insp_owner);
        defer iclip.end(c);
        try c.region(insp_owner, body_r, false, .default);
        const total_form_h: f32 = 340 + (if (card.item.workflow.len > 0) @as(f32, 36) else 0);
        g.wheelOffset(c, insp_owner, &b.inspector_scroll, total_form_h, body_r.h);
        var y = body_r.y + 3 - b.inspector_scroll;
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
        const desc_h = @max(72, body_r.h - 245);
        _ = try g.w.textArea(c, g.id("board.insp.desc"), rect(inner.x, y, inner.w, desc_h), &b.ed_desc, .{ .placeholder = tr(lang, "Task specification…", "任务说明…"), .font = .{ .px = 12 } });
        y += desc_h + 10;
        if (card.item.workflow.len > 0) {
            if ((try g.w.button(c, g.id("board.insp.dag"), rect(inner.x, y, inner.w, 28), .{ .variant = .secondary, .leading = .workflow_dag, .label = tr(lang, "Open in DAG →", "在 DAG 中运行 →") })).clicked) {
                s.emit(.{ .board_launch_dag = card.item.id });
            }
        }
    }

    const foot_y = inner.bottom() - 32;
    const t_trim = std.mem.trim(u8, b.ed_title.text(), " \t\r\n");
    if ((try g.w.button(c, g.id("board.insp.save"), rect(inner.x, foot_y, inner.w, 30), .{ .label = tr(lang, "Save card", "保存卡片"), .variant = .primary, .disabled = t_trim.len == 0 })).clicked and t_trim.len > 0) {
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
    return false;
}

fn issueMatches(iss: p.GitHubIssue, query: *const core.search.Query) bool {
    if (query.matches(iss.title) or query.matchesLiteral(iss.body)) return true;
    for (iss.labels orelse &.{}) |label| if (query.matches(label)) return true;
    if (query.literal.len == 0 or (query.literal[0] != '#' and !std.ascii.isDigit(query.literal[0]))) return false;
    var buf: [24]u8 = undefined;
    const number = std.fmt.bufPrint(&buf, "#{d}", .{iss.number}) catch unreachable;
    return query.matchesLiteral(number);
}

test "the issue list counts label and number hits even when the text does not match" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const issue: p.GitHubIssue = .{ .number = 42, .title = "Zig 编辑器", .labels = &.{"École"} };
    for ([_][]const u8{ "#42", "42", "école", "编辑 Zig" }) |q| {
        const query = try core.search.Query.init(arena.allocator(), q);
        try t.expect(issueMatches(issue, &query));
    }
    const miss = try core.search.Query.init(arena.allocator(), "#24");
    try t.expect(!issueMatches(issue, &miss));
}

fn paintIssuesTab(c: *g.C, body: Rect, s: *studio.StudioState) !void {
    const b = &s.board;
    const lang = s.language;
    const search = try core.search.Query.init(c.temp(), b.filter.text());
    const issues = b.board_issues orelse {
        _ = try g.w.emptyState(c, body, .inbox, tr(lang, "No GitHub issues synced", "暂无同步的 GitHub 议题"), tr(lang, "Click Sync GitHub to fetch open repository issues.", "点击「同步 GitHub」拉取仓库议题。"), "");
        return;
    };
    if (issues.len == 0) {
        const repo = if (b.repo_slug.len > 0) b.repo_slug else tr(lang, "The repository", "该仓库");
        const detail = try std.mem.concat(c.temp(), u8, &.{ repo, tr(lang, " has no open issues on GitHub.", " 在 GitHub 上没有开放的议题。") });
        _ = try g.w.emptyState(c, body, .inbox, tr(lang, "No open GitHub issues", "没有开放的 GitHub 议题"), detail, "");
        return;
    }
    const owner = g.id("board.issues.scroll");
    const clip = try g.Clip.begin(c, body, owner);
    defer clip.end(c);
    try c.region(owner, body, false, .default);
    const stride: f32 = 96;
    // Count and paint the same matches, including labels and issue numbers.
    // Keep source indices for stable controls and skip off-screen cards.
    var indices: std.ArrayList(usize) = .empty;
    const filtering = search.literal.len > 0;
    if (filtering) for (issues, 0..) |iss, i| {
        if (issueMatches(iss, &search)) try indices.append(c.temp(), i);
    };
    const matched = if (filtering) indices.items.len else issues.len;
    g.wheelOffset(c, owner, &b.issues_scroll, g.num(matched) * stride, body.h);
    const rows = core.virtual_list.fixedRange(matched, stride, b.issues_scroll, b.issues_scroll + body.h, 0, 0);
    for (rows.first..rows.last) |row| {
        const i = if (filtering) indices.items[row] else row;
        const iss = issues[i];
        const card = rect(body.x, body.y + g.num(row) * stride - b.issues_scroll, body.w, 88);
        if (!card.intersects(body)) continue;
        try g.panel(c, card);
        const is_open = std.ascii.eqlIgnoreCase(iss.state, "OPEN");
        try g.w.badge(c, rect(card.x + 12, card.y + 12, 58, 20), if (is_open) tr(lang, "Open", "开放") else tr(lang, "Closed", "关闭"), if (is_open) .success else .danger);
        const head = try std.fmt.allocPrint(c.temp(), "#{d}  {s}", .{ iss.number, iss.title });
        const has_url = iss.url.len > 0;
        const imp_btn = rect(card.right() - 156, card.y + 10, 144, 28);
        const ext_r = rect(imp_btn.x - 8 - 28, card.y + 10, 28, 28);
        const head_right = if (has_url) ext_r.x - 8 else imp_btn.x - 8;
        try c.labelWeight(rect(card.x + 78, card.y + 10, @max(0, head_right - (card.x + 78)), 28), head, 12.5, .semibold, c.palette.text, false);
        const existing_card: ?u64 = for (b.cards.items) |existing| {
            if (existing.item.issue_number == iss.number and iss.number > 0) break cardId(existing.item.id);
        } else null;
        if (has_url) {
            if (try g.iconButton(c, g.w.childId(g.id("board.issue.ext"), i), ext_r, .external_link, tr(lang, "Open on GitHub", "在 GitHub 打开"))) {
                @import("ui").platform.openUrl(s.allocator, iss.url) catch {};
            }
        }
        if (existing_card) |ec_id| {
            if ((try g.w.button(c, g.w.childId(g.id("board.issue.import"), i), imp_btn, .{ .variant = .secondary, .leading = .arrow_right, .label = tr(lang, "View on Board", "查看看板卡片") })).clicked) {
                b.tab = .board;
                b.selected_card = ec_id;
                b.synced_card = null;
                c.requestFrame();
            }
        } else if ((try g.w.button(c, g.w.childId(g.id("board.issue.import"), i), imp_btn, .{ .variant = .primary, .leading = .plus, .label = tr(lang, "Import to Backlog", "导入待办") })).clicked) {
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

pub const taskPipelineStage = p.taskPipelineStage;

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

    const stages_en = [_][]const u8{ "Queued", "Implementing", "Verifying", "Reviewing", "Ready" };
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
        if (!card.intersects(body)) continue;

        const stage = taskPipelineStage(task.State);
        const is_blocked = std.ascii.eqlIgnoreCase(task.State, "blocked") or std.ascii.eqlIgnoreCase(task.State, "reconcile");
        const is_cancelled = std.ascii.eqlIgnoreCase(task.State, "cancelled");
        const is_done = std.ascii.eqlIgnoreCase(task.State, "accepted") or std.ascii.eqlIgnoreCase(task.State, "ready");
        const is_active = stage >= 1 and stage <= 3;

        const accent = if (is_done) p_pal.success else if (is_blocked) p_pal.warning else if (is_cancelled) p_pal.text_muted else p_pal.accent;
        try c.border(card, 12, g.w.glassCardFill(p_pal), g.theme.withAlpha(accent, if (is_active or is_done or is_blocked) 0.42 else 0.16), 1);

        // Header row: bot icon, Title, Attempt badge, State pill
        try c.box(rect(card.x + 12, card.y + 12, 26, 26), 8, g.theme.withAlpha(accent, 0.14));
        try c.icon(.bot, rect(card.x + 18, card.y + 18, 14, 14), accent);
        try c.labelWeight(rect(card.x + 46, card.y + 12, @max(0, card.w - 234), 24), g.fallback(task.Title, task.ID), 12.5, .semibold, p_pal.text, false);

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
                const ph: f32 = if (stage >= 1 and stage <= 3) s.pulse(c) else 0;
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
            try c.labelStyled(rect(card.x + 12, fy, card.w - 24, 20), hdr, .{ .px = 12, .weight = .medium, .color = p_pal.warning, .tnum = true, .ellipsis = true });
            fy += 24;
            for (findings[0..shown_findings], 0..) |fnd, fi| {
                const fr = rect(card.x + 12, fy, card.w - 24, 22);
                const loc = try std.fmt.allocPrint(c.temp(), "{s}:{d}", .{ fnd.file, fnd.line });
                const loc_w = @min(190, g.num(loc.len) * 6.5 + 16);
                const fid = g.w.childId(g.itemId(g.id("board.finding"), task.ID), fi);
                const fhit = try c.control(fid, rect(fr.x, fr.y, loc_w, 21), fnd.file.len > 0);
                try c.box(rect(fr.x, fr.y, loc_w, 21), 6, if (fhit.hovered) p_pal.accent_surface else p_pal.surface);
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
        const can_cancel = !is_done and !is_cancelled;
        const cancel_r = rect(card.right() - 88, act_y, 76, 28);
        const strip_max = if (can_cancel) cancel_r.x - 8 else card.right() - 12;
        var ax = card.x + 12;
        if (std.ascii.eqlIgnoreCase(task.State, "ready") or std.ascii.eqlIgnoreCase(task.State, "reviewing")) {
            if (ax + 92 <= strip_max) {
                if (try g.button(c, g.w.childId(g.id("board.ho.accept"), ti), rect(ax, act_y, 92, 28), tr(lang, "Accept", "接受移交"), .primary))
                    s.emit(.{ .handoff_accept = task.ID });
                ax += 100;
            }
            if (ax + 122 <= strip_max) {
                if (try g.button(c, g.w.childId(g.id("board.ho.revise"), ti), rect(ax, act_y, 122, 28), tr(lang, "Request revision", "请求修改"), .secondary))
                    s.emit(.{ .handoff_request_revision = task.ID });
                ax += 130;
            }
        }
        if (task.WorkerThreadID.len > 0 and ax + 100 <= strip_max) {
            if (try g.button(c, g.w.childId(g.id("board.ho.worker"), ti), rect(ax, act_y, 100, 28), tr(lang, "Open worker", "查看执行者"), .subtle))
                s.emit(.{ .handoff_open_worker = task.WorkerThreadID });
            ax += 108;
        }
        if (can_cancel) {
            if (try g.button(c, g.w.childId(g.id("board.ho.cancel"), ti), cancel_r, tr(lang, "Cancel", "取消"), .ghost))
                s.emit(.{ .handoff_cancel = task.ID });
        }
    }
}

pub fn paint(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const b = &s.board;
    const lang = s.language;
    const right = r.right() - 12;
    const filter_w = @min(210, @max(96, r.w * 0.17));
    const ai_w: f32 = if (r.w >= 620) (if (lang == .zh_CN) 96 else 104) else 0;
    const sync_w: f32 = if (lang == .zh_CN) 98 else 112;
    const new_w: f32 = if (lang == .zh_CN) 96 else 104;
    const tabs_w: f32 = @min(290, @max(170, r.w * 0.25));

    // Right-aligned toolbar controls
    var rx = right;
    const sync_r = rect(rx - sync_w, r.y + 10, sync_w, 30);
    if (try g.button(c, g.id("board.sync"), sync_r, tr(lang, "Sync GitHub", "同步 GitHub"), .secondary)) s.emit(.board_sync_github);
    rx = sync_r.x - 6;

    const new_r = rect(rx - new_w, r.y + 10, new_w, 30);
    if ((try g.w.button(c, g.id("board.new"), new_r, .{ .leading = .plus, .label = tr(lang, "New card", "新建卡片"), .variant = .primary })).clicked) {
        b.composing = !b.composing;
        b.ai_open = false;
        b.focus_draft = b.composing;
        c.requestFrame();
    }
    rx = new_r.x - 6;

    if (ai_w > 0) {
        const ai_r = rect(rx - ai_w, r.y + 10, ai_w, 30);
        if ((try g.w.button(c, g.id("board.ai"), ai_r, .{ .variant = if (b.ai_open) .accent_pill else .subtle, .leading = .sparkles, .label = tr(lang, "AI Plan", "AI 拆解") })).clicked) {
            b.ai_open = !b.ai_open;
            b.composing = false;
            c.requestFrame();
        }
        rx = ai_r.x - 6;
    }

    const filter_r = rect(rx - filter_w, r.y + 10, filter_w, 30);
    const has_bq = b.filter.text().len > 0;
    _ = try g.w.textInput(c, g.id("board.filter"), filter_r, &b.filter, .{
        .placeholder = tr(lang, "Filter cards…", "筛选卡片…"),
        .font = .{ .px = 12.5 },
        .leading_inset = 20,
        .trailing_inset = if (has_bq) 22 else 0,
    });
    try c.icon(.search, rect(filter_r.x + 9, filter_r.y + 8.5, 13, 13), c.palette.icon_muted);
    if (has_bq) {
        const clr = rect(filter_r.right() - 23, filter_r.y + 6, 18, 18);
        const ch = try c.control(g.id("board.filter.clear"), clr, true);
        if (ch.hovered) try c.box(clr, 9, g.w.glassHoverBg(c.palette));
        try c.icon(.x, clr.inset(.all(4)), if (ch.hovered) c.palette.text else c.palette.text_muted);
        if (ch.clicked) {
            try b.filter.setText("");
            c.requestFrame();
        }
    }
    rx = filter_r.x - 10;

    const tab_r = rect(rx - tabs_w, r.y + 10.5, tabs_w, 29);
    const next = try g.pageSegments(c, g.id("board.tabs"), tab_r, .{ tr(lang, "Kanban", "看板任务"), tr(lang, "GitHub Issues", "GitHub Issues") }, .{ .layout_kanban, .git_pr }, @backingInt(b.tab));
    if (next != @backingInt(b.tab)) {
        b.tab = @fromBackingInt(@intCast(next));
        b.selected_card = null;
    }
    const heading = rect(r.x + 15, r.y + 8, @max(60, tab_r.x - r.x - 24), 34);
    try c.icon(.layout_kanban, rect(heading.x, heading.y + (heading.h - 18) / 2, 18, 18), c.palette.accent);
    try c.labelWeight(heading.inset(.{ .left = 25 }), tr(lang, "Task board", "任务看板"), 13.5, .semibold, c.palette.text, false);

    var top: f32 = 54;
    if (b.composing) {
        const key = g.id("board.draft");
        if (b.focus_draft and c.layout.setFocus(key)) b.focus_draft = false;
        const input = try g.w.textInput(c, key, rect(r.x + 12, r.y + 52, @max(60, right - 153 - 6 - (r.x + 12)), 32), &b.draft, .{ .placeholder = tr(lang, "Card title", "卡片标题") });
        const draft_trim = std.mem.trim(u8, b.draft.text(), " \t\r\n");
        const add = (try g.w.button(c, g.id("board.add"), rect(right - 153, r.y + 52, 70, 32), .{ .label = tr(lang, "Add", "添加"), .variant = .primary, .disabled = draft_trim.len == 0 })).clicked;
        if (try g.button(c, g.id("board.dismiss"), rect(right - 77, r.y + 52, 77, 32), tr(lang, "Cancel", "取消"), .subtle)) b.composing = false;
        const form_x = r.x + 12;
        const form_w = r.w - 24;
        _ = try g.w.textArea(c, g.id("board.draft.desc"), rect(form_x, r.y + 90, form_w, 44), &b.draft_desc, .{ .placeholder = tr(lang, "Description", "任务描述"), .font = .{ .px = 12.5 } });
        const agent_w = @min(130, form_w * 0.2);
        const workflow_w = @min(220, form_w * 0.32);
        const opt_y = r.y + 139;
        const agent = try g.w.dropdown(c, g.id("board.draft.agent"), rect(form_x, opt_y, agent_w, 28), &agent_names, b.draft_agent, &b.draft_agent_menu);
        if (agent.changed) b.draft_agent = agent.index;
        _ = try g.w.textInput(c, g.id("board.draft.workflow"), rect(form_x + agent_w + 6, opt_y, workflow_w, 28), &b.draft_workflow, .{ .placeholder = tr(lang, "Workflow", "工作流"), .font = .{ .px = 12 } });
        const col_x = form_x + agent_w + workflow_w + 12;
        const column_pick = try g.w.segmentedControl(c, g.id("board.draft.column"), rect(col_x, opt_y, @min(360, right - col_x), 28), &.{ colName(lang, .backlog), colName(lang, .in_progress), colName(lang, .review), colName(lang, .done) }, @backingInt(b.draft_column));
        if (column_pick.changed) b.draft_column = @fromBackingInt(@intCast(column_pick.index));
        if (input.submitted or add) try b.add(s);
        if (!b.composing) c.requestFrame();
        top = 175;
    } else if (b.ai_open) {
        const ai_in = try g.w.textInput(c, g.id("board.ai.prompt"), rect(r.x + 12, r.y + 52, @max(60, right - 204 - 6 - (r.x + 12)), 32), &b.ai_prompt, .{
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

    if (b.tab == .board) {
        const filter_y = r.y + top;
        const agent_w = @min(390, (r.w - 30) * 0.70);
        const labels = [_][]const u8{tr(lang, "All agents", "全部智能体")} ++ agent_names;
        const agent = try g.w.segmentedControl(c, g.id("board.agent.filter"), rect(r.x + 12, filter_y, agent_w, 26), &labels, b.agent_filter);
        if (agent.changed) b.agent_filter = agent.index;
        const src = try g.w.dropdown(c, g.id("board.source.filter"), rect(r.x + agent_w + 18, filter_y, @min(132, r.w - agent_w - 30), 26), &.{
            tr(lang, "All sources", "全部来源"),
            "GitHub",
            tr(lang, "Agent", "智能体"),
            "DAG",
            tr(lang, "Manual", "手动"),
        }, b.source_filter, &b.source_menu);
        if (src.changed) b.source_filter = src.index;
        if (agent.changed or src.changed) c.requestFrame();
        top += 32;
    }
    const full_body = rect(r.x + 14, r.y + top + 12, r.w - 28, @max(0, r.h - top - 24));
    const page_first = c.scene.items.items.len;
    const page_clips = c.scene.clips.items.len;
    defer b.page_reveal.apply(c, @backingInt(b.tab), page_first, page_clips, 14);
    for (b.cards.items) |*card| card.last_draw = null;
    if (b.tab == .issues) {
        b.prev_body = .{};
        return paintIssuesTab(c, full_body, s);
    }
    if (b.tab == .handoffs) {
        b.prev_body = .{};
        return paintHandoffsTab(c, full_body, s);
    }

    // Apply pointer selection before computing the inspector and column widths.
    b.dragInput(c, s);
    // Board tab with optional editable Card Inspector drawer on the right
    const insp_idx = if (b.selected_card) |k| b.find(k) else null;
    if (insp_idx == null) b.selected_card = null;
    const insp_w: f32 = if (insp_idx != null) @min(304, @max(220, full_body.w * 0.42)) else 0;
    const body = rect(full_body.x, full_body.y, full_body.w - (if (insp_w > 0) insp_w + 10 else 0), full_body.h);

    var nodes: [4]core.layout.Node = @splat(.{ .style = .{ .height = body.h } });
    var grid = core.layout.Node{ .style = .{ .layout = .{ .grid = .{ .columns = .{ .fixed = 4 }, .gap = 10 } } }, .children = &nodes };
    var layout = core.layout.Engine.init(c.temp());
    defer layout.deinit();
    try layout.layout(&grid, body);
    for (&b.bounds, nodes) |*dest, node| dest.* = node.rect;
    const layout_resized = b.prev_body.w > 0 and (@abs(body.x - b.prev_body.x) > 1.0 or @abs(body.y - b.prev_body.y) > 1.0 or @abs(body.w - b.prev_body.w) > 1.0);
    const FlyingCard = struct { index: usize, card: Card, col: Column, r: Rect, owner: u64, flight: FlightOffset };
    var flying: std.ArrayList(FlyingCard) = .empty;
    var pending: ?struct { index: usize, edit: Edit } = null;
    const search = try core.search.Query.init(c.temp(), b.filter.text());
    const Match = struct { index: usize, height: f32 };
    var matched_cards: std.ArrayList(Match) = .empty;
    for (columns, b.bounds, 0..) |col, q, ix| {
        const tint = colInk(c, col);
        const highlight = if (b.drag) |drag| drag.moving and q.contains(c.pointer) else false;
        const col_bg = if (highlight) g.theme.withAlpha(c.palette.accent_surface, 0.55) else g.theme.surfaceFor(c.palette, .column);
        try c.border(q, 12, col_bg, if (highlight) tint else c.palette.border_subtle, if (highlight) 2 else 1);
        try c.box(rect(q.x + 12, q.y + 1, @max(0, q.w - 24), 2), 1, g.theme.withAlpha(tint, 0.65));
        try g.dot(c, .{ .x = q.x + 15, .y = q.y + 19 }, 4, tint);
        try c.labelWeight(rect(q.x + 26, q.y, q.w - 94, 38), colName(lang, col), 12.5, g.w.numericWeight(630), c.palette.text, false);
        const list = rect(q.x + 2, q.y + 38, q.w - 4, @max(0, q.h - 42));
        matched_cards.clearRetainingCapacity();
        var content_h: f32 = 0;
        for (b.cards.items, 0..) |card, index| {
            if (card.column() != col or !matches(card, &search, b)) continue;
            const height = try cardHeight(c, card, list.w - 10);
            try matched_cards.append(c.temp(), .{ .index = index, .height = height });
            content_h += height + 7;
        }
        const count = matched_cards.items.len;
        const caption = try std.fmt.allocPrint(c.temp(), "{d}", .{count});
        const cw = @max(20, 10 + (try c.text.measure(caption, .{ .px = 10.5 * c.scale, .weight = .medium }, 0)).width / c.scale);
        const add_col_r = rect(q.right() - 29, q.y + 8, 22, 22);
        if (try g.iconButton(c, g.w.childId(g.id("board.col.add"), ix), add_col_r, .plus, tr(lang, "Add card to column", "在此列新建卡片"))) {
            b.draft_column = col;
            b.composing = true;
            b.ai_open = false;
            b.focus_draft = true;
            c.requestFrame();
        }
        const counter = rect(add_col_r.x - 6 - cw, q.y + 10, cw, 18);
        try c.border(counter, 9, g.theme.withAlpha(tint, 0.13), g.theme.withAlpha(tint, 0.28), 1);
        try c.labelStyled(counter, caption, .{ .px = 10.5, .weight = .medium, .align_x = .center, .color = tint, .tnum = true });
        const owner = g.w.childId(g.id("board.list"), ix);
        const clip = try g.Clip.begin(c, list, owner);
        defer clip.end(c);
        try c.region(owner, list, false, .default);
        g.wheelOffset(c, owner, &b.scroll[ix], content_h, list.h);
        const scroll_delta = b.scroll[ix] - b.prev_scroll[ix];
        var y = list.y + 2 - b.scroll[ix];
        for (matched_cards.items) |match| {
            const index = match.index;
            const card = b.cards.items[index];
            const cr = rect(list.x + 5, y, list.w - 10, match.height);
            y += cr.h + 7;
            if (cr.intersect(list).isEmpty()) continue;
            b.cards.items[index].last_draw = cr;
            if (b.cards.items[index].entered_at == null) b.cards.items[index].entered_at = c.now;
            const visible = b.cards.items[index];
            const flight = try resolveCardFlight(c, b, cardId(card.item.id), card.item.id, ix, cr, scroll_delta, layout_resized);
            if (flight.cross_column) {
                try flying.append(c.temp(), .{ .index = index, .card = visible, .col = col, .r = cr, .owner = owner, .flight = flight });
                continue;
            }
            if (try drawCard(c, cr, visible, col, s, flight, null)) |edit| pending = .{ .index = index, .edit = edit };
        }

        if (content_h > list.h and list.h > 0) {
            const thumb = @min(list.h, @max(20, list.h * list.h / content_h));
            const top_offset = b.scroll[ix] / (content_h - list.h) * (list.h - thumb);
            try c.box(rect(list.right() - 2, list.y + top_offset, 2, thumb), 1, c.palette.text_subtle);
        }
        if (count == 0) try c.label(rect(list.x, list.y + 13, list.w, 24), if (search.literal.len != 0 or b.agent_filter != 0 or b.source_filter != 0) tr(lang, "No matches", "无匹配结果") else tr(lang, "No cards", "暂无卡片"), 12, c.palette.text_subtle, true);
    }
    if (flying.items.len > 0) {
        const fly_clip = try g.Clip.begin(c, body, null);
        defer fly_clip.end(c);
        for (flying.items) |fc| {
            const prev_wheel = c.layer.wheel;
            c.layer.wheel = fc.owner;
            defer c.layer.wheel = prev_wheel;
            if (try drawCard(c, fc.r, fc.card, fc.col, s, fc.flight, null)) |edit| pending = .{ .index = fc.index, .edit = edit };
        }
    }
    if (b.departing.items.len > 0) {
        const clip = try g.Clip.begin(c, body, null);
        defer clip.end(c);
        var i: usize = 0;
        while (i < b.departing.items.len) {
            const ghost = &b.departing.items[i];
            if (ghost.start == null) ghost.start = c.now;
            const elapsed = c.now - ghost.start.?;
            if (elapsed >= 0.110 or c.paused() or c.instant_transition or ghost.rect.intersect(body).isEmpty() or b.find(cardId(ghost.card.item.id)) != null) {
                var finished = b.departing.swapRemove(i);
                finished.arena.deinit();
                continue;
            }
            _ = try drawCard(c, ghost.rect, ghost.card, ghost.card.column(), s, .{}, ghost.start);
            i += 1;
        }
    }
    b.prev_body = body;
    b.prev_scroll = b.scroll;
    if (insp_w > 0) {
        if (insp_idx) |idx| {
            if (try paintCardInspector(c, rect(full_body.right() - insp_w, full_body.y, insp_w, full_body.h), s, idx)) pending = .{ .index = idx, .edit = .delete };
        }
    }
    if (pending) |change| {
        switch (change.edit) {
            .move => |to| b.move(s, change.index, to),
            .delete => {
                try b.retainExit(s.allocator, b.cards.items[change.index], c.now);
                const card = b.cards.orderedRemove(change.index);
                if (b.selected_card == cardId(card.item.id)) b.selected_card = null;
                s.emit(.{ .board_delete_card = card.item.id });
                card.release(s.allocator);
            },
        }
        c.requestFrame();
    }
}
