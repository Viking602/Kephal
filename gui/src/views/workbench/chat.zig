const std = @import("std");
const b = @import("mod.zig");
const md = b.rich.markdown;
const render = @import("markdown_view.zig");
const ask_card = @import("ask_card.zig");
const plans = @import("plan_card.zig");
const tools = @import("tool_classify.zig");
const diffs = @import("inline_diff.zig");
const agents = @import("subagent_card.zig");
const rect = b.rect;
const w = b.w;
const Document = struct { doc: md.Document, touched: u64 = 0, revision: ?u64 = null };
const SizeChange = struct { index: usize, height: f32 };
const ReplyMeasure = struct { revision: u64, key: u64, width: f32, font_size: f32, scale: f32 };
const Set = std.AutoHashMapUnmanaged(u64, void);
const Kind = enum { entry, reasoning, tools, plan, turn };
const Segment = struct {
    kind: Kind = .entry,
    start: usize,
    end: usize,
    key: u64,
    calls: usize = 0,
    edits: usize = 0,
    notes: usize = 0,
    duration_us: i64 = 0,
    active_tool: ?usize = null,
    live: bool = false,
    expandable: bool = false,
    omit_avatar: bool = false,
};

pub const State = struct {
    segments: std.ArrayList(Segment) = .empty,
    inspected: Set = .empty,
    reason_collapsed: Set = .empty,
    show_now: bool = false,
    latest: ?usize = null,
    run_key: ?u64 = null,
    observed_start: f64 = 0,
    displayed_seconds: i64 = 0,
    usage: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    list: b.core.virtual_list.VirtualList,
    docs: std.AutoHashMapUnmanaged(u64, Document) = .empty,
    expanded: Set = .empty,
    ask: ask_card.AskState,
    markdown: render.MarkdownState = .{},
    shapes: @import("inline_flow.zig").FrameShapes = .{},
    plan_expanded: Set = .empty,
    latest_plan: ?usize = null,
    dock_expanded: bool = false,
    dock_drag: ?plans.Drag = null,
    changes_expanded: Set = .empty,
    diff_lists: std.AutoHashMapUnmanaged(u64, b.core.virtual_list.VirtualList) = .empty,
    diff_files_expanded: Set = .empty,
    approvals: std.ArrayList(usize) = .empty,
    navigator: b.chat_navigator.NavState = .{},
    annotations: b.chat_annotations.AnnotationState = .{},
    live_collapsed: Set = .empty,
    hooks_expanded: Set = .empty,
    revision: ?u64 = null,
    thread: ?u64 = null,
    first_seq: ?i64 = null,
    history_slot: bool = false,
    rows_painted: usize = 0,
    measured_reply: ?ReplyMeasure = null,
    // Same-frame correction for rows after a newly wrapped or expanded entry.
    paint_offset: f32 = 0,
    measurements: std.ArrayList(SizeChange) = .empty,
    // Chat transition animations (thread-switch reveal, incoming arrival fade, disclosure height cache).
    reveal_start: f64 = -10,
    known_seeded: bool = false,
    known_entries: Set = .empty,
    arrival_times: std.AutoHashMapUnmanaged(u64, f64) = .empty,
    disclosure_heights: std.AutoHashMapUnmanaged(u64, f32) = .empty,
    pub fn init(a: std.mem.Allocator) State {
        var list = b.core.virtual_list.VirtualList.init(a);
        list.setEstimatedHeight(44);
        list.setStickToBottom(true);
        return .{ .list = list, .ask = .init(a) };
    }
    fn clearDiffLists(s: *State) void {
        var it = s.diff_lists.valueIterator();
        while (it.next()) |list| list.deinit();
        s.diff_lists.clearRetainingCapacity();
    }
    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        var iter = s.docs.valueIterator();
        while (iter.next()) |d| d.doc.deinit();
        s.docs.deinit(a);
        s.segments.deinit(a);
        s.inspected.deinit(a);
        s.reason_collapsed.deinit(a);
        s.usage.deinit(a);
        s.list.deinit();
        s.ask.deinit();
        s.markdown.deinit(a);
        s.shapes.deinit(a);
        s.clearDiffLists();
        s.diff_lists.deinit(a);
        s.navigator.deinit(a);
        s.annotations.deinit(a);
        inline for (.{ "plan_expanded", "changes_expanded", "diff_files_expanded", "live_collapsed", "hooks_expanded", "known_entries" }) |name| @field(s, name).deinit(a);
        s.expanded.deinit(a);
        s.approvals.deinit(a);
        s.measurements.deinit(a);
        s.arrival_times.deinit(a);
        s.disclosure_heights.deinit(a);
    }
};
pub fn entryKey(thread: []const u8, e: b.p.Entry) u64 {
    const parent = b.keyId(b.id("timeline.entry"), thread);
    return if (e.ID.len > 0) b.keyId(parent, e.ID) else b.keyId(parent, std.mem.asBytes(&e.Seq));
}
fn document(f: *b.Frame, key: u64, text: []const u8) !*md.Document {
    const slot = try f.s.timeline.docs.getOrPut(f.s.allocator, key);
    if (!slot.found_existing) slot.value_ptr.* = .{ .doc = md.Document.init(f.s.allocator) };
    const cached = slot.value_ptr;
    cached.touched = f.c.serial;
    if (cached.revision != f.store.dirty_chat) {
        if (std.mem.startsWith(u8, text, cached.doc.source)) {
            if (text.len > cached.doc.source.len) try cached.doc.feed(text[cached.doc.source.len..]);
        } else {
            const next = try md.parse(f.s.allocator, text);
            cached.doc.deinit();
            cached.doc = next;
        }
        cached.revision = f.store.dirty_chat;
    }
    return &cached.doc;
}
const BubbleText = struct {
    layout: b.ui.text.Layout,
    scale: f32,

    fn hit(ctx: ?*const anyopaque, block: *const b.ui.selection.Block, p: [2]f32) usize {
        const self: *const BubbleText = @ptrCast(@alignCast(ctx.?));
        const line_index: usize = @intFromFloat(std.math.clamp(@floor((p[1] - block.rect.y) * self.scale / self.layout.line_height), 0, b.num(self.layout.lines.items.len - 1)));
        return self.layout.caretIndexForX(line_index, (p[0] - block.rect.x) * self.scale);
    }

    fn rects(ctx: ?*const anyopaque, a: std.mem.Allocator, block: *const b.ui.selection.Block, range: [2]usize) std.mem.Allocator.Error![]const b.ui.selection.Rect {
        const self: *const BubbleText = @ptrCast(@alignCast(ctx.?));
        const areas = try self.layout.selectionRects(a, range[0], range[1]);
        defer a.free(areas);
        const result = try a.alloc(b.ui.selection.Rect, areas.len);
        for (areas, result) |q, *r| r.* = .{ .x = block.rect.x + q[0] / self.scale, .y = block.rect.y + q[1] / self.scale, .w = q[2] / self.scale, .h = q[3] / self.scale };
        return result;
    }
};

fn userBubble(f: *b.Frame, key: u64, r: b.R, bytes: []const u8) !f32 {
    const c = f.c;
    const p = c.palette;
    const max_width = @max(1, r.w * 0.78 - 28);
    const data = try c.temp().create(BubbleText);
    data.* = .{ .layout = try c.text.layoutLines(c.temp(), bytes, .{ .px = f.s.chat_font_size * c.scale }, max_width * c.scale, .word, false), .scale = c.scale };
    const met = data.layout.metrics;
    const w_bubble = @min(r.w * 0.78, met.width / c.scale + 28);
    const bubble = rect(r.right() - w_bubble, r.y, w_bubble, met.height / c.scale + 18);

    // Liquid-glass subtle gradient + soft shadow (0, 4, 14) + bevel (MyGo v0.2.0).
    const q = c.pixels(bubble);
    const rad = 16 * c.scale;
    try c.scene.shadow(
        .{ q[0], q[1] + 4 * c.scale, q[2], q[3] },
        rad,
        b.ui.theme.rgba(16, 22, 34, if (p.dark) 0.24 else 0.08),
        7 * c.scale,
        q,
        false,
    );
    const grad_a = if (p.dark) b.ui.theme.withAlpha(p.message_surface, 0.92) else b.ui.theme.rgba(255, 255, 255, 0.88);
    const grad_b = if (p.dark) b.ui.theme.withAlpha(b.ui.theme.mix(p.message_surface, p.accent_fill, 0.14), 0.86) else switch (p.preset) {
        .spring_missive => b.ui.theme.rgba(234, 246, 242, 0.78),
        .nebula => b.ui.theme.rgba(238, 234, 255, 0.78),
        .graphite => b.ui.theme.rgba(238, 243, 246, 0.78),
    };
    try c.scene.linearOklab(q, rad, .{ q[0], q[1], q[0] + q[2] * 0.72, q[1] + q[3] }, &.{
        .{ .at = 0, .color = grad_a },
        .{ .at = 1, .color = grad_b },
    });
    try b.ui.glass.paintLiquidGlassBevel(c, bubble, 16, false);
    try c.border(bubble, 16, @splat(0), b.ui.glass.liquidGlassBorder(p), 1);

    const body = bubble.inset(.symmetric(14, 9));
    const id = b.keyId(key, "bubble.text");
    try c.registerSelectable(id, body, bytes, .{ .ctx = data, .hit = BubbleText.hit, .rects = BubbleText.rects });
    try c.paintSelectionFor(id, p.highlight_bg);
    try data.layout.emitGlyphs(c.scene, body.x * c.scale, body.y * c.scale, p.text);

    // Hover-reveal 24x24 copy button floating cleanly underneath (zero layout shift).
    const copy_id = w.childId(key, b.id("user.copy"));
    const copy_r = rect(bubble.right() - 24, bubble.bottom() + 2, 24, 24);
    const hover_zone = rect(bubble.x - 4, bubble.y - 4, bubble.w + 8, bubble.h + 30);
    const copy = try c.control(copy_id, copy_r, true);
    if (copy.clicked) try f.emit(.{ .copy_text = bytes });
    const copied = try render.copyFeedback(c, &f.s.timeline.markdown, copy_id, copy.clicked);
    const show = copied or (c.layout.focus_trap == null and hover_zone.contains(c.pointer)) or (c.focus_visible and copy.focused);
    const op = try c.tweenFade(b.keyId(copy_id, "fade"), if (show) 1 else 0, 0.14, .easeOut);
    if (op > 0.01) {
        if (copy.hovered or copy.focused) {
            try c.box(copy_r, 6, b.ui.theme.withAlpha(p.surface_hover, p.surface_hover[3] * op));
        }
        const base_ink = if (copied) p.ok_text else p.icon_muted;
        try c.icon(if (copied) .check else .copy, rect(copy_r.x + 5.5, copy_r.y + 5.5, 13, 13), b.ui.theme.withAlpha(base_ink, base_ink[3] * op));
    }

    return bubble.h;
}

fn assistantName(id: []const u8) ?[]const u8 {
    inline for (.{ .{ "agy", "AGY" }, .{ "codex", "Codex" }, .{ "claude", "Claude Code" }, .{ "dim", "DimAgent" }, .{ "pi", "Pi" } }) |pair| {
        if (b.same(id, pair[0])) return pair[1];
    }
    return null;
}

fn subagent(e: b.p.Entry) bool {
    if (b.same(e.Kind, "subagent")) return true;
    if (!b.same(e.Kind, "tool")) return false;
    return b.contains(e.Title, "subagent") or b.contains(e.Title, "spawn_agent") or b.contains(e.Title, "delegate_task") or b.contains(e.Title, "collab:") or b.same(e.Title, "Agent");
}
const Status = enum {
    complete,
    running,
    failed,
    waiting,
    stopped,
    skipped,
    paused,
    unknown,

    fn from(e: b.p.Entry, live: bool) Status {
        if ((e.ExitCode orelse 0) != 0) return .failed;
        if (e.Status.len == 0) return if (live) .running else .complete;
        const names = .{
            .{ Status.complete, .{ "complete", "completed", "done", "succeeded", "success" } },
            .{ Status.running, .{ "inProgress", "in_progress", "in-progress", "running", "streaming", "active", "started" } },
            .{ Status.failed, .{ "failed", "failure", "error" } },
            .{ Status.waiting, .{ "pending", "queued", "waiting" } },
            .{ Status.stopped, .{ "cancelled", "canceled", "interrupted", "stopped", "aborted" } },
            .{ Status.skipped, .{"skipped"} },
            .{ Status.paused, .{"paused"} },
        };
        inline for (names) |group| {
            inline for (group[1]) |name| if (std.ascii.eqlIgnoreCase(name, e.Status)) return group[0];
        }
        return .unknown;
    }

    fn label(status: Status, s: *const b.WorkbenchState, raw: []const u8) []const u8 {
        return switch (status) {
            .complete => s.tr("Completed", "已完成"),
            .running => s.tr("In progress", "进行中"),
            .failed => s.tr("Failed", "失败"),
            .waiting => s.tr("Waiting", "等待中"),
            .stopped => s.tr("Stopped", "已中止"),
            .skipped => s.tr("Skipped", "已跳过"),
            .paused => s.tr("Paused", "已暂停"),
            .unknown => raw,
        };
    }
};

fn isFoldableWorkRow(e: b.p.Entry) bool {
    return b.same(e.Kind, "tool") or b.same(e.Kind, "subagent") or b.same(e.Kind, "trace");
}

pub fn isVisibleDiagnostic(e: b.p.Entry) bool {
    if (!b.same(e.Kind, "diagnostic")) return false;
    const title = std.mem.trim(u8, e.Title, " \t\r\n");
    const body = std.mem.trim(u8, e.Text, " \t\r\n");
    if (body.len == 0) return false;
    return std.ascii.eqlIgnoreCase(title, "warning") or std.ascii.eqlIgnoreCase(title, "error");
}

pub fn hiddenEntry(e: b.p.Entry) bool {
    return (b.same(e.Kind, "reasoning") and tools.trim(e.Text).len == 0) or
        b.same(e.Kind, "usage") or
        (b.same(e.Kind, "diagnostic") and !isVisibleDiagnostic(e)) or
        (b.same(e.Kind, "assistant") and (e.Attachments == null or e.Attachments.?.len == 0) and std.mem.trim(u8, e.Text, " \t\r\n").len == 0) or
        (b.same(e.Kind, "result") and b.same(e.Status, "completed") and e.Text.len == 0);
}

fn inputEntry(e: b.p.Entry) bool {
    return b.same(e.Kind, "input") or b.same(e.Kind, "user") or b.same(e.Kind, "steer");
}

fn planEntry(e: b.p.Entry) b.p.Entry {
    var entry = e;
    if (entry.Text.len == 0) if (std.mem.indexOfScalar(u8, entry.Title, '{')) |i| {
        entry.Text = entry.Title[i..];
    };
    return entry;
}

pub fn activePlan(f: *b.Frame) !?plans.PlanData {
    const index = f.s.timeline.latest_plan orelse return null;
    const plan = (try plans.parsePlan(f.c.temp(), planEntry(f.store.timeline[index]))) orelse return null;
    return if (!plan.allDone() or f.run != null or f.s.timeline.dock_expanded) plan else null;
}

fn activeEntry(f: *b.Frame, e: b.p.Entry, i: usize, turn_start: usize) bool {
    const run = f.run orelse return false;
    return if (e.RunID.len > 0) b.same(e.RunID, run.ID) else i >= turn_start;
}

// Daemon timestamps use RFC 3339, including fractional seconds and zone offsets.
fn timestamp(raw: []const u8) ?i64 {
    if (raw.len < 20 or raw[4] != '-' or raw[7] != '-' or raw[10] != 'T' or raw[13] != ':' or raw[16] != ':') return null;
    const year = std.fmt.parseUnsigned(u16, raw[0..4], 10) catch return null;
    const month = std.fmt.parseUnsigned(u8, raw[5..7], 10) catch return null;
    const day = std.fmt.parseUnsigned(u8, raw[8..10], 10) catch return null;
    if (year <= 1 or month == 0 or month > 12 or day == 0 or day > std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month)))) return null;
    const h = std.fmt.parseUnsigned(u8, raw[11..13], 10) catch return null;
    const m = std.fmt.parseUnsigned(u8, raw[14..16], 10) catch return null;
    const sec = std.fmt.parseUnsigned(u8, raw[17..19], 10) catch return null;
    if (h > 23 or m > 59 or sec > 59) return null;
    var pos: usize = 19;
    var fraction: i64 = 0;
    if (raw[pos] == '.') {
        pos += 1;
        var scale: i64 = 100000;
        while (pos < raw.len and std.ascii.isDigit(raw[pos])) : (pos += 1) {
            fraction += (raw[pos] - '0') * scale;
            scale = @divTrunc(scale, 10);
        }
    }
    const zone = raw[pos..];
    var offset: i64 = 0;
    if (!b.same(zone, "Z")) {
        if (zone.len != 6 or (zone[0] != '+' and zone[0] != '-') or zone[3] != ':') return null;
        const oh = std.fmt.parseUnsigned(u8, zone[1..3], 10) catch return null;
        const om = std.fmt.parseUnsigned(u8, zone[4..6], 10) catch return null;
        if (oh > 23 or om > 59) return null;
        offset = @as(i64, oh) * 3600 + @as(i64, om) * 60;
        if (zone[0] == '-') offset = -offset;
    }
    const y = @as(i64, year) - @intFromBool(month <= 2);
    const mo = @as(i64, month) + (if (month <= 2) @as(i64, 9) else -3);
    const days = 365 * y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) + @divFloor(153 * mo + 2, 5) + day - 719469;
    return (days * 86400 + @as(i64, h) * 3600 + @as(i64, m) * 60 + sec - offset) * 1000000 + fraction;
}

fn elapsed(start: []const u8, end: []const u8) i64 {
    return @max(0, (timestamp(end) orelse return 0) - (timestamp(start) orelse return 0));
}

fn turnKey(thread: []const u8, run: []const u8) u64 {
    return b.keyId(b.keyId(b.id("chat.turn"), thread), run);
}

fn appendTurn(f: *b.Frame, rows: []Segment, run_id: []const u8, live: bool, run_duration: i64) !void {
    const s = &f.s.timeline;
    const a = f.s.allocator;
    const entries = f.store.timeline;
    var body = rows;
    if (body.len > 0 and inputEntry(entries[body[0].start])) {
        try s.segments.append(a, body[0]);
        body = body[1..];
    }
    if (!live and body.len == 0) return;
    var header = Segment{ .kind = .turn, .key = turnKey(f.store.active_thread, run_id), .start = if (body.len > 0) body[0].start else entries.len, .end = if (body.len > 0) body[body.len - 1].end else entries.len, .live = live };
    if (live) {
        header.expandable = body.len > 0;
        for (body) |g| {
            header.calls += g.calls;
            header.edits += g.edits;
            header.notes += g.notes;
        }
        try s.segments.append(a, header);
        if (body.len > 0) {
            const tail = &body[body.len - 1];
            const last = entries[tail.end - 1];
            tail.live = tail.kind == .tools or ((tail.kind == .reasoning or b.same(last.Kind, "assistant")) and Status.from(last, true) == .running and timestamp(last.EndedAt) == null);
            if (tail.live and tail.kind != .tools) s.markdown.streaming_key = tail.key;
            s.show_now = !tail.live;
        } else s.show_now = true;
        if (!s.live_collapsed.contains(header.key)) {
            try s.segments.appendSlice(a, body);
        }
        return;
    }
    var duration = run_duration;
    var first_time: ?i64 = null;
    var last_time: ?i64 = null;
    var final: ?usize = null;
    var steered = false;
    for (body, 0..) |g, i| {
        const e = entries[g.start];
        if (inputEntry(e)) steered = true;
        if (b.same(e.Kind, "assistant")) final = i;
        header.calls += g.calls;
        header.edits += g.edits;
        header.notes += g.notes;
        for (entries[g.start..g.end]) |entry| {
            if (timestamp(entry.StartedAt)) |v| first_time = @min(first_time orelse v, v);
            if (timestamp(b.fallback(entry.EndedAt, entry.StartedAt))) |v| last_time = @max(last_time orelse v, v);
        }
    }
    if (duration == 0 and first_time != null and last_time != null) duration = @max(0, last_time.? - first_time.?);
    if (duration == 0 and final != null) if (s.usage.get(body[final.?].start)) |i| {
        const usage = try tools.payload(f.c.temp(), entries[i].Text);
        duration = @intCast(@min(tools.number(usage.args, &.{ "duration_ms", "durationMs" }), std.math.maxInt(i64) / 1000) * 1000);
    };
    header.duration_us = duration;
    // Consecutive trailing assistant messages comprise the final answer.
    var first_reply = final orelse body.len;
    while (first_reply > 0 and b.same(entries[body[first_reply - 1].start].Kind, "assistant")) first_reply -= 1;
    for (body, 0..) |g, i| {
        if (!outsideReceipt(entries[g.start], i, first_reply, steered)) header.expandable = true;
    }
    if (header.expandable or duration > 0) {
        try s.segments.append(a, header);
        if (s.expanded.contains(header.key)) for (body, 0..) |g, i| {
            if (!outsideReceipt(entries[g.start], i, first_reply, steered)) try s.segments.append(a, g);
        };
        if (first_reply < body.len) body[first_reply].omit_avatar = true;
    }
    for (body, 0..) |g, i| if (outsideReceipt(entries[g.start], i, first_reply, steered)) try s.segments.append(a, g);
}

fn outsideReceipt(e: b.p.Entry, index: usize, first_reply: usize, steered: bool) bool {
    return (b.same(e.Kind, "assistant") and (index >= first_reply or steered)) or inputEntry(e) or b.same(e.Kind, "changes") or b.same(e.Kind, "result");
}

fn segments(f: *b.Frame) !usize {
    const s = &f.s.timeline;
    const entries = f.store.timeline;
    const old_key = if (s.segments.items.len > 0) s.segments.items[0].key else null;
    s.segments.clearRetainingCapacity();
    s.show_now = false;
    s.usage.clearRetainingCapacity();
    s.latest_plan = null;
    s.latest = null;
    s.markdown.streaming_key = null;
    var turn_start: ?usize = null;
    var first_active: ?usize = null;
    var last_work: usize = entries.len;
    var reply: ?usize = null;
    var replies: std.StringHashMapUnmanaged(usize) = .empty;
    for (entries, 0..) |e, i| {
        if (!hiddenEntry(e)) last_work = i;
        if (f.run) |run| {
            if (first_active == null and (b.same(e.RunID, run.ID) or (e.RunID.len == 0 and Status.from(e, false) == .running))) first_active = i;
        }
        if (inputEntry(e)) {
            turn_start = i;
            reply = null;
        }
        if (b.same(e.Kind, "assistant") and !hiddenEntry(e)) {
            reply = i;
            try replies.put(f.c.temp(), e.RunID, i);
        }
        if (b.same(e.Kind, "usage")) if (if (e.RunID.len > 0) replies.get(e.RunID) else reply) |j| try s.usage.put(f.s.allocator, j, i);
    }
    // Older snapshots omit RunID. Limit inference to the current turn or the
    // first identifiable active item when history starts midway through a turn.
    const active_start = turn_start orelse first_active orelse last_work;
    var raw: std.ArrayList(Segment) = .empty;
    var durations: std.StringHashMapUnmanaged(i64) = .empty;
    for (f.snap.Runs orelse &.{}) |run| {
        const duration = elapsed(b.fallback(run.StartedAt, run.CreatedAt), run.FinishedAt);
        if (duration > 0) try durations.put(f.c.temp(), run.ID, duration);
    }
    var group_start: usize = 0;
    var group_run: []const u8 = "";
    var group_live = false;
    var emitted_live = false;
    var scratch = std.heap.ArenaAllocator.init(f.c.temp());
    defer scratch.deinit();
    for (entries, 0..) |e, i| {
        if (hiddenEntry(e)) continue;
        const active = activeEntry(f, e, i, active_start);
        const run_id = if (active) f.run.?.ID else e.RunID;
        if (!b.same(run_id, group_run) or active != group_live) {
            if (group_run.len > 0) {
                try appendTurn(f, raw.items[group_start..], group_run, group_live, durations.get(group_run) orelse 0);
                emitted_live = emitted_live or group_live;
            } else try s.segments.appendSlice(f.s.allocator, raw.items[group_start..]);
            group_start = raw.items.len;
            group_run = run_id;
            group_live = active;
        }
        if (active) s.latest = i;
        _ = scratch.reset(.retain_capacity);
        const info = if (isFoldableWorkRow(e)) try tools.classifyIn(scratch.allocator(), e) else null;
        const kind: Kind = if (b.same(e.Kind, "plan") or (info != null and info.?.is_plan_update)) .plan else if (info != null) .tools else if (b.same(e.Kind, "reasoning")) .reasoning else .entry;
        if (kind == .plan and try plans.parsePlan(scratch.allocator(), planEntry(e)) != null) s.latest_plan = i;
        const merge = (kind == .tools or kind == .reasoning) and raw.items.len > group_start and raw.items[raw.items.len - 1].kind == kind;
        if (!merge) try raw.append(f.c.temp(), .{ .kind = kind, .key = entryKey(f.store.active_thread, e), .start = i, .end = i + 1 });
        const g = &raw.items[raw.items.len - 1];
        g.end = i + 1;
        if (kind == .tools) {
            g.calls += 1;
            if (info.?.category == .edit) g.edits += 1;
            const status = Status.from(e, active);
            if (status == .running or status == .waiting) g.active_tool = i;
        } else if (kind == .reasoning) {
            g.notes += 1;
            g.duration_us += elapsed(e.StartedAt, e.EndedAt);
        }
    }
    if (group_run.len > 0) {
        try appendTurn(f, raw.items[group_start..], group_run, group_live, durations.get(group_run) orelse 0);
        emitted_live = emitted_live or group_live;
    } else try s.segments.appendSlice(f.s.allocator, raw.items[group_start..]);
    if (f.run != null and !emitted_live) try appendTurn(f, &.{}, f.run.?.ID, true, 0);
    if (s.latest_plan == null) {
        s.dock_expanded = false;
        s.dock_drag = null;
    }
    var prepended: usize = 0;
    if (s.first_seq) |prev| {
        if (entries.len > 0 and entries[0].Seq < prev) for (s.segments.items, 0..) |group, i| {
            if (group.start < group.end and prev >= entries[group.start].Seq and prev <= entries[group.end - 1].Seq) {
                prepended = i;
                if (old_key) |key| if (key != group.key and s.expanded.remove(key)) try s.expanded.put(f.s.allocator, group.key, {});
                break;
            }
        };
    }
    if (prepended > 0) try s.list.prependItems(prepended);
    s.first_seq = if (entries.len > 0) entries[0].Seq else null;
    // Track newly arriving rows for 180ms easeOut opacity arrival fade (skipping initial thread load & prepended history).
    if (!s.known_seeded) {
        for (s.segments.items) |seg| try s.known_entries.put(f.s.allocator, seg.key, {});
        s.known_seeded = true;
    } else {
        for (s.segments.items, 0..) |seg, idx| {
            if (!s.known_entries.contains(seg.key)) {
                try s.known_entries.put(f.s.allocator, seg.key, {});
                if (idx >= prepended and !f.c.instant_transition and !f.c.scheduler.reduce_motion) {
                    try s.arrival_times.put(f.s.allocator, seg.key, f.c.now);
                }
            }
        }
    }
    return prepended;
}

fn toggle(set: *Set, f: *b.Frame, key: u64) !void {
    if (!set.remove(key)) {
        try set.put(f.s.allocator, key, {});
        f.s.timeline.list.following_bottom = false;
    }
    f.c.requestFrame();
}

fn inspect(f: *b.Frame, key: u64, r: b.R, e: b.p.Entry, path: []const u8) !f32 {
    const c = f.c;
    const files = try diffs.stepFiles(c.temp(), e, path);
    var height: f32 = 0;
    if (files.len == 0) {
        const output = b.fallback(try tools.outputPreview(c.temp(), e), f.s.tr("No output", "无输出"));
        var layout = try c.text.layoutLines(c.temp(), output, .{ .px = 12.5 * c.scale, .mono = true }, @max(1, (r.w - 16) * c.scale), .word, false);
        defer layout.deinit();
        height = 8 + layout.metrics.height / c.scale;
        try c.box(rect(r.x, r.y, r.w, height), 6, c.palette.code_bg);
        try layout.emitGlyphs(c.scene, (r.x + 8) * c.scale, (r.y + 4) * c.scale, c.palette.text);
    } else for (files, 0..) |file, i| {
        if (files.len > 1) {
            try c.labelStyled(rect(r.x + 4, r.y + height, r.w - 8, 20), file.path, .{ .px = 11.5, .mono = true, .color = c.palette.text_muted });
            height += 20;
        }
        height += try diffs.paintInlineDiffForPath(f, w.childId(key, i), rect(r.x, r.y + height, r.w, 0), file.path, file.diff, 32);
    }
    if (e.ExitCode) |code| {
        const label = try std.fmt.allocPrint(c.temp(), "{s} {d}", .{ f.s.tr("Exit", "退出码"), code });
        try c.label(rect(r.x, r.y + height, r.w, 22), label, 12, c.palette.text_muted, false);
        height += 22;
    }
    return height;
}

fn stop(f: *b.Frame, r: b.R) !void {
    const c = f.c;
    const hit = try c.control(b.id("trace.stop"), r, true);
    if (hit.hovered or hit.focused) try c.box(r, 7, b.ui.theme.withAlpha(c.palette.fail_accent, 0.09));
    const cap = rect(r.x + 5, r.y + (r.h - 16) / 2, 26, 16);
    const ink = if (hit.hovered) c.palette.fail_accent else c.palette.text_subtle;
    try c.border(cap, 4, c.palette.surface, c.palette.border_subtle, 1);
    try c.labelStyled(cap, "Esc", .{ .px = 9.5, .mono = true, .weight = .medium, .color = ink, .align_x = .center });
    try c.labelWeight(rect(cap.right() + 4, r.y, r.right() - cap.right() - 7, r.h), f.s.tr("Interrupt", "中断"), 11.5, .medium, ink, false);
    if (hit.clicked) try f.emit(.{ .cancel_run = .{ .RunID = f.run.?.ID } });
}

const Activity = struct { phase: b.ui.kubai_motion.Phase, verb: []const u8 };

fn toolActivity(f: *b.Frame, index: usize) !Activity {
    const e = f.store.timeline[index];
    const info = try tools.classifyIn(f.c.temp(), e);
    const phase = info.livePhase(e.Title);
    const verb = switch (phase) {
        .tool_search => if (info.category == .read) f.s.tr("Reading", "正在读取") else f.s.tr("Searching", "正在搜索"),
        .tool_edit => f.s.tr("Editing", "正在编辑"),
        .tool_web => f.s.tr("Fetching", "正在检索"),
        .tool_test => f.s.tr("Testing", "正在测试"),
        .tool_wait => f.s.tr("Waiting for subagent", "等待子智能体"),
        else => f.s.tr("Running", "正在运行"),
    };
    return .{ .phase = phase, .verb = verb };
}

fn tailActivity(f: *b.Frame) Activity {
    for (f.s.timeline.approvals.items) |i| {
        const approval = f.snap.Approvals.?[i];
        if (approval.RunID.len == 0 or b.same(approval.RunID, f.run.?.ID)) return .{ .phase = .approval, .verb = f.s.tr("Waiting for your approval", "等待你批准") };
    }
    if (f.s.timeline.latest) |i| if (b.same(f.store.timeline[i].Kind, "assistant")) return .{ .phase = .streaming, .verb = f.s.tr("Replying", "正在回复") };
    return .{ .phase = .thinking, .verb = f.s.tr("Thinking", "思考中") };
}

fn stopWidth(f: *b.Frame) !f32 {
    return 39 + try b.textWidth(f.c, f.s.tr("Interrupt", "中断"), 11.5, .medium);
}

fn meta(f: *b.Frame, x: *f32, head: b.R, label: []const u8, ink: w.Color) !void {
    const room = head.right() - x.*;
    if (room < 18 or label.len == 0) return;
    const c = f.c;
    try c.label(rect(x.*, head.y, 12, head.h), "·", 11.5, c.palette.text_subtle, true);
    x.* += 12;
    const width = @min(room - 12, 2 + try b.textWidth(c, label, 11.5, .medium));
    try traceLabel(c, rect(x.*, head.y, width, head.h), label, 11.5, ink);
    x.* += width + 2;
}

fn nowLine(f: *b.Frame, r: b.R) !f32 {
    const c = f.c;
    const head = rect(r.x, r.y, r.w, 26);
    try c.region(b.keyId(b.id("trace.now"), f.run.?.ID), head, false, .default);
    const item = tailActivity(f);
    try b.live_shimmer.paintActivity(f, rect(r.x + 2, r.y + 3, 20, 20), item.phase, true);
    const sw = try stopWidth(f);
    try b.live_shimmer.paintShimmerLabel(f, rect(r.x + 28, r.y, r.w - sw - 30, 26), item.verb, 12.5, .regular, c.palette.text_muted, c.palette.run_accent, true);
    try stop(f, rect(head.right() - sw, head.y + 1, sw, 24));
    return head.h;
}

fn traceLabel(c: *b.C, r: b.R, bytes: []const u8, size: f32, ink: w.Color) !void {
    if (r.isEmpty()) return;
    var layout = try c.text.layoutLines(c.temp(), bytes, .{ .px = size * c.scale, .tnum = true, .weight = .medium }, r.w * c.scale, .none, true);
    defer layout.deinit();
    try layout.emitGlyphs(c.scene, r.x * c.scale, (r.y + r.h / 2) * c.scale - layout.line_height / 2, ink);
}

fn countLabel(f: *b.Frame, kind: enum { tools, edits, thoughts }, n: usize) ![]const u8 {
    const a = f.c.temp();
    if (f.s.language != .en) return switch (kind) {
        .tools => std.fmt.allocPrint(a, "调用了 {d} 个工具", .{n}),
        .edits => std.fmt.allocPrint(a, "编辑了 {d} 次", .{n}),
        .thoughts => std.fmt.allocPrint(a, "思考 {d} 次", .{n}),
    };
    const noun = switch (kind) {
        .tools => "tool call",
        .edits => "edit",
        .thoughts => "thought",
    };
    return std.fmt.allocPrint(a, "{d} {s}{s}", .{ n, noun, if (n == 1) "" else "s" });
}

fn timeLabel(f: *b.Frame, seconds: i64, en: []const u8, zh: []const u8) ![]const u8 {
    return if (f.s.language == .en) std.fmt.allocPrint(f.c.temp(), "{s} {d} second{s}", .{ en, seconds, if (seconds == 1) "" else "s" }) else std.fmt.allocPrint(f.c.temp(), "{s} {d} 秒", .{ zh, seconds });
}

fn turnHeader(f: *b.Frame, g: Segment, r: b.R) !f32 {
    const c = f.c;
    const p = c.palette;
    const head = rect(r.x, r.y, r.w, 32);
    if (g.expandable) {
        if ((try c.control(g.key, head, true)).clicked) {
            if (g.live) {
                try toggle(&f.s.timeline.live_collapsed, f, g.key);
            } else {
                try toggle(&f.s.timeline.expanded, f, g.key);
            }
            f.s.timeline.revision = null;
        }
    } else try c.region(g.key, head, false, .default);
    const mark = rect(r.x + 5, r.y + 6, 14, 14);
    if (f.thread_model.runtime.len == 0) try c.kephalMark(mark) else try c.runtimeBrand(f.thread_model.runtime, mark, null);
    var seconds = @divTrunc(g.duration_us, 1000000);
    if (g.live) {
        const s = &f.s.timeline;
        if (!c.scheduler.modal_occludes_workbench) s.displayed_seconds = @intFromFloat(@max(0, c.now - s.observed_start));
        seconds = s.displayed_seconds;
    }
    const timed = g.live or g.duration_us > 0;
    const label = if (timed) try timeLabel(f, seconds, if (g.live) "Working for" else "Worked for", "已工作") else if (g.calls > 0) try countLabel(f, .tools, g.calls) else if (g.notes > 0) try countLabel(f, .thoughts, g.notes) else f.s.tr("Worked", "已工作");
    var right_edge = r.right();
    if (g.live) {
        const tel = try b.computeSessionTelemetry(f);
        if (tel.tok_per_sec >= 1) {
            const tps = try std.fmt.allocPrint(c.temp(), "{d:.0} tok/s", .{tel.tok_per_sec});
            const tw = 14 + try b.textWidth(c, tps, 10.5, .medium);
            if (right_edge - tw > r.x + 160) {
                const pill = rect(right_edge - tw, r.y + 4, tw, 18);
                try c.box(pill, 9, b.ui.theme.withAlpha(p.run_accent, 0.13));
                try c.labelStyled(pill, tps, .{ .px = 10.5, .weight = .medium, .align_x = .center, .color = p.run_accent });
                right_edge = pill.x - 6;
            }
        }
    }
    const bar = rect(r.x, r.y, @max(0, right_edge - r.x - 18), 26);
    const width = @min(@max(0, bar.w - 28), 2 + try b.textWidth(c, label, 12, .medium));
    const lead = rect(r.x + 28, r.y, width, 26);
    if (g.live) try b.live_shimmer.paintShimmerLabel(f, lead, label, 12, .medium, p.text_muted, p.run_accent, true) else try traceLabel(c, lead, label, 12, p.text_muted);
    var x = lead.right();
    if (g.live) {
        if (g.expandable) {
            const open = !f.s.timeline.live_collapsed.contains(g.key);
            try b.live_shimmer.paintChevron(c, rect(x + 3, r.y + 7, 12, 12), try c.spring(b.keyId(g.key, "live.fold"), if (open) 1 else 0));
        }
    } else {
        if (timed and g.calls > 0) try meta(f, &x, bar, try countLabel(f, .tools, g.calls), p.text_muted);
        if (g.edits > 0) try meta(f, &x, bar, try countLabel(f, .edits, g.edits), p.text_muted);
        if ((timed or g.calls > 0) and g.notes > 0) try meta(f, &x, bar, try countLabel(f, .thoughts, g.notes), p.text_muted);
        if (g.expandable) try b.live_shimmer.paintChevron(c, rect(x + 3, r.y + 7, 12, 12), try c.spring(b.keyId(g.key, "fold"), if (f.s.timeline.expanded.contains(g.key)) 1 else 0));
    }
    const ink = if (!p.dark and p.preset == .spring_missive) b.ui.theme.withAlpha(b.ui.theme.hex(0xE5E0D3), 0.82) else b.ui.theme.withAlpha(p.border, 0.62);
    try c.box(rect(r.x, r.y + 31, r.w, 1), 0, ink);
    return head.h;
}

fn toolSegment(f: *b.Frame, g: Segment, r: b.R) !f32 {
    const c = f.c;
    const s = &f.s.timeline;
    const sw = if (g.live) try stopWidth(f) else 0;
    const head = rect(r.x, r.y, r.w - sw, 26);
    const hit = try c.control(g.key, head, true);
    if (hit.clicked) try toggle(&s.expanded, f, g.key);
    const open = s.expanded.contains(g.key);
    const progress = std.math.clamp(try c.tween(
        b.keyId(g.key, "fold"),
        if (open) 1 else 0,
        if (open) 0.24 else 0.19,
        if (open) .disclosureOpen else .easeInOut,
    ), 0, 1);
    const icon = rect(r.x + 2, r.y + 3, 20, 20);
    const count = try countLabel(f, .tools, g.calls);
    const item: Activity = if (!g.live) .{ .phase = .tool_shell, .verb = count } else if (g.active_tool) |i| try toolActivity(f, i) else tailActivity(f);
    const label = if (g.live) item.verb else count;
    if (g.live) try b.live_shimmer.paintActivity(f, icon, item.phase, true) else try c.icon(.wrench, icon.inset(.all(3)), c.palette.icon_muted);
    const bar = rect(head.x, head.y, head.w - 18, head.h);
    const width = @min(@max(0, bar.w - 28), 2 + try b.textWidth(c, label, 12.5, .medium));
    const lead = rect(r.x + 28, r.y, width, 26);
    if (g.live) try b.live_shimmer.paintShimmerLabel(f, lead, label, 12.5, .medium, c.palette.text_muted, c.palette.run_accent, true) else try traceLabel(c, lead, label, 12.5, c.palette.text_muted);
    var x = lead.right();
    if (g.live) {
        try meta(f, &x, bar, count, c.palette.text_muted);
        if (g.edits > 0) try meta(f, &x, bar, try countLabel(f, .edits, g.edits), c.palette.text_muted);
        try stop(f, rect(head.right(), r.y + 1, sw, 24));
    }
    try b.live_shimmer.paintChevron(c, rect(x + 2, r.y + 7, 12, 12), progress);
    if (!open and progress <= 0.001) return head.h;
    if (open and progress >= 0.999) {
        const full_h = try steps(f, g, rect(r.x, head.bottom(), r.w, 0), true);
        try s.disclosure_heights.put(f.s.allocator, g.key, full_h);
        return head.h + full_h;
    }
    // Animated disclosure: 240ms disclosureOpen expand / 190ms easeInOut collapse with clipped height + Y:-8->0 slide.
    const est_h = s.disclosure_heights.get(g.key) orelse (28 * b.num(g.calls));
    const clip_h = @max(0, est_h * progress);
    try c.scene.pushClip(c.pixels(rect(r.x, head.bottom(), r.w, clip_h)), 0);
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    const full_h = try steps(f, g, rect(r.x, head.bottom(), r.w, 0), open);
    try s.disclosure_heights.put(f.s.allocator, g.key, full_h);
    const slide_y = -(1 - progress) * 8 * c.scale;
    const op = std.math.clamp(progress * 1.15, 0, 1);
    c.scene.applyPoseAndOpacity(first_item, first_clip, 0, slide_y, 1, 1, 0, 0, op);
    try c.scene.popClip();
    return head.h + full_h * progress;
}

fn overlaps(a: b.p.Entry, other: b.p.Entry, live: bool) bool {
    const start = timestamp(a.StartedAt) orelse return false;
    const next = timestamp(other.StartedAt) orelse return false;
    const end = timestamp(a.EndedAt) orelse if (live and Status.from(a, live) == .running) std.math.maxInt(i64) else return false;
    const next_end = timestamp(other.EndedAt) orelse if (live and Status.from(other, live) == .running) std.math.maxInt(i64) else return false;
    return @max(start, next) < @min(end, next_end);
}

fn liveDelta(c: *b.C, key: u64, count: usize) !usize {
    if (c.scheduler.isPaused(.workbench) or count == 0) return count;
    const memory = try c.memory(key);
    if (memory.spring == null) memory.spring = .init(0);
    const value = try c.spring(key, @floatFromInt(count));
    // Convert only a value strictly below the limit (large counts can round up in f32).
    return if (value >= b.num(count)) count else @intFromFloat(@round(@max(0, value)));
}

fn steps(f: *b.Frame, g: Segment, r: b.R, interactive: bool) !f32 {
    const c = f.c;
    const s = &f.s.timeline;
    var y = r.y;
    var previous: ?b.p.Entry = null;
    var next = g.start;
    while (next < g.end) {
        const index = next;
        const e = f.store.timeline[index];
        next += 1;
        while (next < g.end and hiddenEntry(f.store.timeline[next])) next += 1;
        const key = w.childId(entryKey(f.store.active_thread, e), b.id("trace.step"));
        const tile = rect(r.x + 18, y, r.w - 20, 28);
        const inspected = s.inspected.contains(key);
        const visible = !tile.intersect(c.layer.clip).isEmpty();
        const prior = previous;
        previous = e;
        if (!visible and !inspected) {
            y += tile.h;
            continue;
        }
        const parallel = (prior != null and overlaps(prior.?, e, g.live)) or (next < g.end and overlaps(e, f.store.timeline[next], g.live));
        const info = try tools.classifyIn(c.temp(), e);
        const status = Status.from(e, g.live and s.latest == index);
        const running = g.live and status == .running;
        if (visible) {
            const v: w.Interaction = if (interactive) try c.control(key, tile, true) else .{};
            if (v.clicked) try toggle(&s.inspected, f, key);
            if (v.hovered or v.focused or inspected) try c.box(tile, 7, c.palette.surface_hover);
            if (running) try b.live_shimmer.paintActivity(f, rect(tile.x + 2, y + 4, 20, 20), info.livePhase(e.Title), true) else try c.icon(info.icon, rect(tile.x + 2, y + 4, 20, 20), c.palette.icon_muted);
            const state = status.label(f.s, e.Status);
            const sw = try b.textWidth(c, state, 12, .medium) + 4;
            var add = info.diff_add;
            var del = info.diff_del;
            if (info.category != .edit and add == 0 and del == 0) {
                for ([_][]const u8{ e.Text, e.OutputHead, e.OutputTail }) |part| {
                    if (!b.contains(part, "@@") and !b.contains(part, "diff --git") and !b.contains(part, "*** Begin Patch")) continue;
                    const counts = diffs.delta(try diffs.stepPatch(c.temp(), e));
                    add = counts.add;
                    del = counts.del;
                    break;
                }
            }
            if (running and info.category == .edit) {
                add = try liveDelta(c, b.keyId(key, "add"), add);
                del = try liveDelta(c, b.keyId(key, "del"), del);
            }
            const edge = if (info.category == .edit or add > 0 or del > 0) try diffs.deltas(c, tile.right() - sw - 10, y + 6, add, del) else tile.right() - sw - 5;
            const verb = try info.stepVerb(c.temp(), f.s.language, running);
            const name_w = @min(@max(0, edge - tile.x - 30), 2 + try b.textWidth(c, verb, 12.5, .regular));
            try b.live_shimmer.paintShimmerLabel(f, rect(tile.x + 26, y, name_w, tile.h), verb, 12.5, .regular, c.palette.text_muted, c.palette.run_accent, running);
            if (info.category != .search or info.listing or running or info.target.len == 0) {
                try c.label(rect(tile.x + 30 + name_w, y, @max(0, edge - tile.x - name_w - 32), tile.h), info.target, 12.5, c.palette.text_muted, false);
            }
            const badge_ink = switch (status) {
                .failed => c.palette.fail_accent,
                .running => c.palette.run_accent,
                .waiting => c.palette.wait_accent,
                else => c.palette.text_muted,
            };
            try c.labelWeight(rect(tile.right() - sw - 5, y, sw, tile.h), state, 12, .regular, badge_ink, false);
        }
        y += tile.h;
        if (s.inspected.contains(key)) {
            const detail = rect(tile.x + 26, y, tile.w - 36, 0);
            if (info.category == .subagent or subagent(e)) {
                var open = true;
                y += try agents.paintCard(f, b.keyId(key, "agent"), detail, e, g.live, &open);
                if (!open) try toggle(&s.inspected, f, key);
            } else y += try inspect(f, key, detail, e, info.target);
        }
        if (parallel) try c.box(rect(r.x + 9, tile.y, 2, y - tile.y), 0, b.ui.theme.withAlpha(c.palette.run_accent, 0.45));
    }
    return y - r.y;
}
fn cleanReasoningTitle(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var line = std.mem.trimStart(u8, tools.firstLine(text), "#>- ");
    for ([_][]const u8{ "**", "__", "`" }) |marker| if (std.mem.indexOf(u8, line, marker) != null) {
        line = try std.mem.replaceOwned(u8, a, line, marker, "");
    };
    line = std.mem.trim(u8, line, "*_ \t");
    const view = std.unicode.Utf8View.init(line) catch return "";
    var it = view.iterator();
    for (0..64) |_| _ = it.nextCodepointSlice() orelse return line;
    return if (it.i == line.len) line else try std.mem.concat(a, u8, &.{ line[0..it.i], "…" });
}

fn reasoningDocument(f: *b.Frame, g: Segment) !*md.Document {
    if (f.s.timeline.docs.getPtr(g.key)) |cached| {
        if (cached.revision == f.store.dirty_chat) {
            cached.touched = f.c.serial;
            return &cached.doc;
        }
    }
    const entries = f.store.timeline[g.start..g.end];
    if (g.notes == 1) return document(f, g.key, entries[0].Text);
    var parts: std.ArrayList([]const u8) = .empty;
    for (entries) |e| if (!hiddenEntry(e)) try parts.append(f.c.temp(), e.Text);
    return document(f, g.key, try std.mem.join(f.c.temp(), "\n\n", parts.items));
}

fn paintReasoning(f: *b.Frame, g: Segment, r: b.R) !f32 {
    const c = f.c;
    const s = &f.s.timeline;
    const sw = if (g.live) try stopWidth(f) else 0;
    const head = rect(r.x, r.y, r.w - sw, 24);
    const hit = try c.control(g.key, head, true);
    if (hit.clicked) try toggle(&s.reason_collapsed, f, g.key);
    const open = !s.reason_collapsed.contains(g.key);
    const progress = std.math.clamp(try c.tween(
        b.keyId(g.key, "reason.fold"),
        if (open) 1 else 0,
        if (open) 0.24 else 0.19,
        if (open) .disclosureOpen else .easeInOut,
    ), 0, 1);
    const label = if (g.live) f.s.tr("Thinking", "思考中") else if (g.duration_us >= 1000000) try timeLabel(f, @divTrunc(g.duration_us, 1000000), "Thought for", "思考了") else f.s.tr("Thought", "已思考");
    const caption = if (g.notes > 1) try std.fmt.allocPrint(c.temp(), "{s} · {d} {s}", .{ label, g.notes, f.s.tr("notes", "段") }) else label;
    if (hit.hovered or (c.focus_visible and hit.focused)) try c.box(head, 6, b.ui.theme.withAlpha(c.palette.text, 0.035));
    const icon = rect(r.x + 2, r.y + 2, 20, 20);
    if (g.live) {
        const accent = c.palette.run_accent;
        try b.ui.kubai_motion.paintIcon(c, .brain, icon, c.workbench_time, .{ .primary = accent, .secondary = accent, .tint = b.ui.theme.withAlpha(accent, 0.15) }, 1, !c.scheduler.isPaused(.workbench));
    } else try c.icon(.brain, icon, c.palette.icon_muted);
    const width = @min(@max(0, head.w - 44), 2 + try b.textWidth(c, caption, 12, .medium));
    try b.live_shimmer.paintShimmerLabel(f, rect(r.x + 28, r.y, width, 24), caption, 12, .medium, c.palette.text_muted, c.palette.run_accent, g.live);
    const chevron = rect(r.x + width + 31, r.y + 6.25, 11.5, 11.5);
    try b.live_shimmer.paintChevron(c, chevron, progress);
    if (!open) {
        const title = try cleanReasoningTitle(c.temp(), f.store.timeline[g.start].Text);
        try c.label(rect(chevron.right() + 6, r.y, head.right() - chevron.right() - 8, 24), title, 12, c.palette.text_subtle, false);
    }
    if (g.live) try stop(f, rect(head.right(), r.y, sw, 24));
    if (progress < 0.001) return head.h;
    const doc = try reasoningDocument(f, g);
    const body = rect(r.x + 29, head.bottom() + 2, @max(1, r.w - 33), 0);
    const font = @max(12, f.s.chat_font_size - 1.5);
    const ink = c.palette.text_muted;
    var height: f32 = 0;
    if (progress < 0.999) {
        height = progress * try render.paintProse(f, g.key, doc, body, false, &s.markdown, font, ink);
        const clip = c.layer.clip;
        c.layer.clip = clip.intersect(rect(body.x, body.y, body.w, height));
        defer c.layer.clip = clip;
        if (!c.layer.clip.isEmpty()) {
            try c.scene.pushClip(c.pixels(c.layer.clip), 0);
            const first_item = c.scene.items.items.len;
            const first_clip = c.scene.clips.items.len;
            _ = try render.paintProse(f, g.key, doc, body, true, &s.markdown, font, ink);
            c.scene.applyPoseAndOpacity(first_item, first_clip, 0, -(1 - progress) * 8 * c.scale, 1, 1, 0, 0, std.math.clamp(progress * 1.15, 0, 1));
            try c.scene.popClip();
        }
    } else height = try render.paintProse(f, g.key, doc, body, true, &s.markdown, font, ink);
    return head.h + 2 + height;
}

fn tokenCount(a: std.mem.Allocator, n: usize) ![]const u8 {
    return if (n < 1000) std.fmt.allocPrint(a, "{d}", .{n}) else std.fmt.allocPrint(a, "{d:.1}k", .{@as(f64, @floatFromInt(n)) / 1000});
}

fn usageCaption(f: *b.Frame, r: b.R, e: b.p.Entry) !f32 {
    const c = f.c;
    const a = c.temp();
    const p = c.palette;
    const doc = try tools.payload(a, e.Text);
    const nested = tools.field(doc.args, &.{"usage"});
    const usage = if (nested == .object) nested else doc.args;
    const inputs = &.{ "input_tokens", "prompt_tokens" };
    const outputs = &.{ "output_tokens", "completion_tokens" };
    if (tools.field(usage, inputs) == .null and tools.field(usage, outputs) == .null) return 0;
    const in_tok = tools.number(usage, inputs);
    const out_tok = tools.number(usage, outputs);
    const total_tok = blk: {
        const raw = tools.number(usage, &.{ "total_tokens", "totalTokens" });
        break :blk if (raw > 0) raw else in_tok + out_tok;
    };
    const cached_tok = tools.number(usage, &.{ "cached_input_tokens", "cache_read_input_tokens", "cached_tokens", "cacheReadInputTokens" });
    const dur_ms_top = tools.number(doc.args, &.{ "duration_ms", "durationMs" });
    const dur_ms = if (dur_ms_top > 0) dur_ms_top else tools.number(usage, &.{ "duration_ms", "durationMs" });
    const dur_s: f64 = @as(f64, @floatFromInt(dur_ms)) / 1000.0;
    const tok_s: f64 = if (out_tok > 0 and dur_s >= 0.05) @as(f64, @floatFromInt(out_tok)) / dur_s else 0;
    const cache_pct: f64 = if (cached_tok > 0 and in_tok > 0) @min(100.0, 100.0 * @as(f64, @floatFromInt(cached_tok)) / @as(f64, @floatFromInt(in_tok))) else 0;

    var x = r.x;
    const h: f32 = 22;
    if (tok_s >= 1.0 and r.right() - x >= 68) {
        try c.icon(.activity, rect(x, r.y + 5, 12, 12), p.accent);
        x += 16;
        const tps = try std.fmt.allocPrint(a, "{d:.1} tok/s", .{tok_s});
        const tw = @min(@max(0, r.right() - x), 2 + try b.textWidth(c, tps, 11, .medium));
        try traceLabel(c, rect(x, r.y, tw, h), tps, 11, p.text_muted);
        x += tw + 6;
        if (r.right() - x >= 12) {
            try c.label(rect(x, r.y, 8, h), "·", 11, p.text_subtle, true);
            x += 12;
        }
    }
    const summary = if (f.s.language == .en)
        try std.fmt.allocPrint(a, "{s} out · {s} total", .{ try tokenCount(a, out_tok), try tokenCount(a, total_tok) })
    else
        try std.fmt.allocPrint(a, "输出 {s} · 总计 {s}", .{ try tokenCount(a, out_tok), try tokenCount(a, total_tok) });
    const sum_met = try c.text.measure(summary, .{ .px = 11 * c.scale, .weight = .medium, .tnum = true }, @max(1, r.right() - x) * c.scale);
    const sw = @min(@max(0, r.right() - x), 2 + @ceil(sum_met.width / c.scale));
    if (sw > 4) {
        try traceLabel(c, rect(x, r.y, sw, h), summary, 11, p.text_subtle);
        x += sw + 6;
    }
    if (dur_s >= 0.1 and r.right() - x >= 38) {
        const d_lbl = try std.fmt.allocPrint(a, "· {d:.1}s", .{dur_s});
        const dw = @min(@max(0, r.right() - x), 2 + try b.textWidth(c, d_lbl, 11, .medium));
        try traceLabel(c, rect(x, r.y, dw, h), d_lbl, 11, p.text_subtle);
        x += dw + 8;
    }
    if (cache_pct >= 50.0 and r.right() - x >= 56) {
        const c_lbl = if (f.s.language == .en)
            try std.fmt.allocPrint(a, "{d:.0}% cache", .{cache_pct})
        else
            try std.fmt.allocPrint(a, "{d:.0}% 缓存", .{cache_pct});
        const cw = @min(@max(0, r.right() - x), 14 + try b.textWidth(c, c_lbl, 10.5, .medium));
        const pill = rect(x, r.y + 2.5, cw, 17);
        try c.box(pill, 8.5, b.ui.theme.withAlpha(p.ok_text, if (p.dark) 0.16 else 0.11));
        try c.labelStyled(pill, c_lbl, .{ .px = 10.5, .weight = .medium, .align_x = .center, .color = p.ok_text });
    }
    return h;
}

fn attachments(f: *b.Frame, key: u64, r: b.R, files: []const b.p.Attachment) !f32 {
    var flow = b.image_lightbox.AttachmentLayout{ .area = r };
    for (files, 0..) |file, i| {
        const image = f.s.images != null and b.image_lightbox.isImage(file);
        const tile = flow.next(image);
        if (image) {
            try b.image_lightbox.attachmentThumbnail(f, w.childId(key, i), tile, file);
        } else {
            try f.c.border(tile, 8, f.c.palette.surface, f.c.palette.border_subtle, 1);
            try f.c.fileIcon(b.fallback(file.path, file.name), rect(tile.x + 6, tile.y + 4, 16, 16));
            try f.c.label(rect(tile.x + 28, tile.y, tile.w - 34, tile.h), b.fallback(file.name, file.path), 12, f.c.palette.text, false);
        }
    }
    return flow.heightUsed();
}
pub fn queuedStackHeight(f: *const b.Frame) f32 {
    var count: usize = 0;
    for (f.snap.Runs orelse &.{}) |run| {
        if (b.same(run.ThreadID, f.store.active_thread) and b.same(run.State, "queued")) count += 1;
    }
    if (count == 0) return 0;
    return 28 + b.num(@min(count, 3)) * 34;
}

pub fn paintQueuedStack(f: *b.Frame, r: b.R) !void {
    const c = f.c;
    const p = c.palette;
    var queued: std.ArrayList(b.p.Run) = .empty;
    for (f.snap.Runs orelse &.{}) |run| {
        if (b.same(run.ThreadID, f.store.active_thread) and b.same(run.State, "queued")) {
            try queued.append(c.temp(), run);
        }
    }
    if (queued.items.len == 0 or r.isEmpty()) return;

    try b.ui.glass.paintFloatingGlass(c, r, 14, true);
    try c.icon(.clock, rect(r.x + 11, r.y + 7, 13, 13), p.accent);
    const hdr = try std.fmt.allocPrint(c.temp(), "{s} · {d}", .{ f.s.tr("Queued", "排队中"), queued.items.len });
    try c.labelWeight(rect(r.x + 28, r.y + 4, r.w - 40, 20), hdr, 11.5, .semibold, p.text_muted, false);

    var y = r.y + 26;
    const shown = @min(queued.items.len, 3);
    for (queued.items[0..shown], 0..) |run, idx| {
        const row_r = rect(r.x + 8, y, r.w - 16, 30);
        const rk = b.keyId(b.id("queued.run"), run.ID);
        try c.border(row_r, 8, p.surface, p.border_subtle, 1);

        // Trailing action buttons: Cancel, Run next (Promote), Edit
        const cancel_r = rect(row_r.right() - 28, row_r.y + 3, 24, 24);
        if ((try w.iconButton(c, b.keyId(rk, "cancel"), cancel_r, .x, .{ .tooltip = f.s.tr("Cancel", "取消") })).clicked) {
            try f.emit(.{ .cancel_run = .{ .RunID = run.ID } });
        }
        const promote_r = rect(cancel_r.x - 28, row_r.y + 3, 24, 24);
        if ((try w.iconButton(c, b.keyId(rk, "promote"), promote_r, .arrow_up, .{ .tooltip = f.s.tr("Run next", "优先执行") })).clicked) {
            try f.emit(.{ .promote_queued_run = .{ .RunID = run.ID } });
        }
        const edit_r = rect(promote_r.x - 28, row_r.y + 3, 24, 24);
        if ((try w.iconButton(c, b.keyId(rk, "edit"), edit_r, .pencil, .{ .tooltip = f.s.tr("Edit", "编辑") })).clicked) {
            const ed = &f.s.compose.draft().editor;
            try ed.setText(run.Input);
            ed.moveDocEnd(false);
            _ = c.layout.setFocus(b.id("composer.editor"));
            try f.emit(.{ .edit_queued_run = .{ .run_id = run.ID, .thread_id = run.ThreadID, .text = run.Input } });
        }

        // Index badge + text preview
        const num_r = rect(row_r.x + 6, row_r.y + 6, 18, 18);
        try c.box(num_r, 9, p.accent_surface);
        try c.labelWeight(num_r, try std.fmt.allocPrint(c.temp(), "{d}", .{idx + 1}), 10.5, .bold, p.accent, true);
        try c.label(rect(num_r.right() + 7, row_r.y, @max(0, edit_r.x - num_r.right() - 12), row_r.h), b.fallback(tools.firstLine(run.Input), f.s.tr("Queued message", "排队消息")), 12.5, p.text, false);
        y += 34;
    }
}

fn failedRunFor(f: *const b.Frame) ?b.p.Run {
    if (f.run != null or f.thread.ID.len == 0) return null;
    var latest: ?b.p.Run = null;
    for (f.snap.Runs orelse &.{}) |run| {
        if (!b.same(run.ThreadID, f.thread.ID)) continue;
        latest = run;
    }
    if (latest) |run| {
        if (b.same(run.State, "failed") or b.same(run.State, "interrupted")) return run;
    }
    return null;
}

fn paintRecoveryBar(f: *b.Frame, key: u64, r: b.R, run_id: []const u8, status: []const u8, detail: []const u8) !f32 {
    const c = f.c;
    const p = c.palette;
    const is_interrupted = b.contains(status, "interrupt") or b.contains(status, "cancel");
    const accent = if (is_interrupted) p.warning else p.danger;
    const heading = if (is_interrupted) f.s.tr("Turn interrupted", "本轮已中断") else f.s.tr("Turn failed", "本轮执行失败");
    const msg = b.fallback(tools.trim(detail), if (is_interrupted) f.s.tr("Execution was stopped before completion.", "执行在完成前已中止。") else f.s.tr("The runtime returned an error.", "运行时返回了错误。"));

    var layout = try c.text.layoutLines(c.temp(), msg, .{ .px = 12 * c.scale }, @max(1, r.w - 36) * c.scale, .word, false);
    defer layout.deinit();
    const text_h = @min(72, layout.metrics.height / c.scale);
    const h = 74 + text_h;
    const card = rect(r.x, r.y, r.w, h);
    try c.border(card, 10, b.ui.theme.withAlpha(accent, 0.08), b.ui.theme.withAlpha(accent, 0.28), 1);
    try c.box(rect(card.x, card.y + 1, 3.5, card.h - 2), 2, accent);
    try c.icon(if (is_interrupted) .circle_pause else .circle_alert, rect(card.x + 12, card.y + 10, 16, 16), accent);
    try c.labelWeight(rect(card.x + 34, card.y + 8, card.w - 46, 20), heading, 13, .semibold, accent, false);
    try layout.emitGlyphs(c.scene, (card.x + 14) * c.scale, (card.y + 32) * c.scale, p.text_muted);

    const by = card.bottom() - 36;
    var bx = card.x + 14;
    const cont_lbl = f.s.tr("Continue", "继续");
    const cont_w = 24 + try b.textWidth(c, cont_lbl, 12.5, .medium);
    if ((try w.button(c, b.keyId(key, "continue"), rect(bx, by, cont_w, 28), .{ .label = cont_lbl, .leading = .play, .variant = .primary })).clicked) {
        try f.emit(.{ .continue_turn = .{ .thread_id = f.thread.ID, .run_id = run_id } });
    }
    bx += cont_w + 6;
    const retry_lbl = f.s.tr("Retry", "重试");
    const retry_w = 24 + try b.textWidth(c, retry_lbl, 12.5, .medium);
    if ((try w.button(c, b.keyId(key, "retry"), rect(bx, by, retry_w, 28), .{ .label = retry_lbl, .leading = .refresh, .variant = .secondary })).clicked) {
        try f.emit(.{ .retry_turn = .{ .thread_id = f.thread.ID, .run_id = run_id } });
    }
    bx += retry_w + 6;
    const diag_lbl = f.s.tr("Copy diagnostics", "复制诊断信息");
    const diag_w = @min(@max(88, card.right() - bx - 12), 24 + try b.textWidth(c, diag_lbl, 12.5, .medium));
    if (bx + diag_w <= card.right() - 8) {
        if ((try w.button(c, b.keyId(key, "diag"), rect(bx, by, diag_w, 28), .{ .label = diag_lbl, .leading = .copy, .variant = .ghost })).clicked) {
            const diag = try std.fmt.allocPrint(c.temp(), "Thread: {s}\nRun: {s}\nState: {s}\nDetail: {s}", .{ f.thread.ID, run_id, status, msg });
            try f.emit(.{ .copy_text = diag });
        }
    }
    return h;
}

fn paintDiagnosticBanner(f: *b.Frame, r: b.R, e: b.p.Entry) !f32 {
    const c = f.c;
    const p = c.palette;
    const is_err = std.ascii.eqlIgnoreCase(std.mem.trim(u8, e.Title, " "), "error");
    const accent = if (is_err) p.fail_accent else p.wait_accent;
    const title = if (is_err) f.s.tr("Error", "错误") else f.s.tr("Warning", "警告");
    var layout = try c.text.layoutLines(c.temp(), e.Text, .{ .px = 12.5 * c.scale }, @max(1, r.w - 44) * c.scale, .word, false);
    defer layout.deinit();
    const h = @max(36, layout.metrics.height / c.scale + 28);
    const card = rect(r.x, r.y, r.w, h);
    try c.border(card, 9, b.ui.theme.withAlpha(accent, 0.08), b.ui.theme.withAlpha(accent, 0.24), 1);
    try c.box(rect(card.x, card.y + 1, 3, card.h - 2), 1.5, accent);
    try c.icon(if (is_err) .circle_alert else .alert_triangle, rect(card.x + 11, card.y + 8, 15, 15), accent);
    try c.labelWeight(rect(card.x + 31, card.y + 6, card.w - 42, 18), title, 12, .semibold, accent, false);
    try layout.emitGlyphs(c.scene, (card.x + 14) * c.scale, (card.y + 24) * c.scale, p.text_muted);
    return h;
}

fn paintHookRow(f: *b.Frame, key: u64, r: b.R, e: b.p.Entry) !f32 {
    const c = f.c;
    const s = &f.s.timeline;
    const p = c.palette;
    const head = rect(r.x, r.y, r.w, 30);
    const hit = try c.control(key, head, true);
    if (hit.clicked) try toggle(&s.hooks_expanded, f, key);
    const open = s.hooks_expanded.contains(key);
    const failed = b.contains(e.Status, "fail") or b.contains(e.Status, "block") or b.contains(e.Status, "err") or (e.ExitCode orelse 0) != 0;
    const tone: w.Tone = if (failed) .danger else .success;
    const badge_lbl = if (b.contains(e.Status, "block")) f.s.tr("Blocked", "已拦截") else if (failed) f.s.tr("Failed", "失败") else f.s.tr("Passed", "已通过");
    const bw = 16 + try b.textWidth(c, badge_lbl, 11, .medium);
    const detail_text = b.fallback(e.OutputTail, b.fallback(e.OutputHead, e.Text));

    var detail_h: f32 = 0;
    var layout: ?b.ui.text.Layout = null;
    defer if (layout) |*l| l.deinit();
    if (open and detail_text.len > 0) {
        layout = try c.text.layoutLines(c.temp(), detail_text, .{ .px = 11.5 * c.scale, .mono = true }, @max(1, r.w - 32) * c.scale, .word, false);
        detail_h = layout.?.metrics.height / c.scale + 16;
    }
    const h = 30 + detail_h;
    try c.border(rect(r.x, r.y, r.w, h), 8, if (hit.hovered) p.surface_hover else p.surface, if (failed) b.ui.theme.withAlpha(p.danger, 0.35) else p.border_subtle, 1);
    try c.icon(.webhook, rect(r.x + 10, r.y + 8, 14, 14), if (failed) p.fail_accent else p.icon_muted);
    try c.labelWeight(rect(r.x + 30, r.y, @max(0, r.w - 60 - bw), 30), b.fallback(e.Title, f.s.tr("Hook", "钩子执行")), 12, .medium, p.text, false);
    try w.badge(c, rect(r.right() - bw - 26, r.y + 5, bw, 20), badge_lbl, tone);
    try c.icon(if (open) .chevron_up else .chevron_down, rect(r.right() - 20, r.y + 9, 12, 12), p.icon_muted);
    if (layout) |*l| {
        const box = rect(r.x + 8, r.y + 30, r.w - 16, detail_h - 6);
        try c.box(box, 6, p.code_bg);
        try l.emitGlyphs(c.scene, (box.x + 8) * c.scale, (box.y + 5) * c.scale, p.text_muted);
    }
    return h;
}

fn checkAnnotationContextClick(f: *b.Frame, key: u64, row_rect: b.R, e: b.p.Entry) !void {
    const c = f.c;
    for (c.events.items) |ev| {
        if (ev.input != .context) continue;
        const pt = ev.input.context;
        if (!row_rect.contains(pt)) continue;
        const selected = (try c.selectedText(c.temp())) orelse "";
        const quote = b.fallback(selected, b.fallback(e.Text, e.Title));
        if (quote.len > 0) {
            try f.s.timeline.annotations.openContext(f.s.allocator, pt, row_rect, e.ID, key, quote);
            c.requestFrame();
        }
        return;
    }
}

fn semanticGap(f: *const b.Frame, s: *const State, i: usize, total: usize) f32 {
    const entries = f.store.timeline;
    if (i >= total) return 14;
    const cur = s.segments.items[i];
    if (i + 1 < total) {
        const next = s.segments.items[i + 1];
        if (next.start < entries.len and inputEntry(entries[next.start])) return 28;
        if (cur.kind == .turn) return 10;
        if (cur.kind == .tools and next.kind == .tools) return 2;
        if ((cur.kind == .reasoning and next.kind == .tools) or (cur.kind == .tools and next.kind == .reasoning)) return 6;
        if (cur.kind == .reasoning and next.kind == .entry) return 8;
        if (cur.start < entries.len and inputEntry(entries[cur.start])) return 18;
    } else if (cur.kind == .turn) {
        return 10;
    } else if (cur.start < entries.len and inputEntry(entries[cur.start])) {
        return 18;
    }
    return 14;
}

fn row(c: *b.C, index: usize, row_rect: b.R) !void {
    const f = b.Frame.get(c);
    const s = &f.s.timeline;
    const p = c.palette;
    s.rows_painted += 1;
    const width = b.columnWidth(row_rect);
    const r = rect(row_rect.x + (row_rect.w - width) / 2, row_rect.y + s.paint_offset, width, row_rect.h);
    if (s.history_slot and index == 0) {
        const text = if (f.store.loading_older) f.s.tr("Loading…", "正在加载…") else f.s.tr("Load earlier messages", "加载更早消息");
        const width_pill = @as(f32, if (f.store.loading_older) 54 else 28) + try b.textWidth(c, text, 14, .medium);
        const pill = rect(r.x + (r.w - width_pill) / 2, r.y + 4, width_pill, 30);
        if ((try w.button(c, b.id("chat.history"), pill, .{ .label = text, .variant = .secondary, .disabled = f.store.loading_older })).clicked) {
            // The desktop observes upward list input, including retries at the top.
            s.list.scrollTo(0);
            s.list.following_bottom = false;
            try c.events.append(c.input_arena.allocator(), .{ .target = b.id("chat.list"), .input = .{ .scroll = .{ .at = c.pointer, .dy = -1 } } });
        }
        if (f.store.loading_older) try b.live_shimmer.paintSpinningLoader(f, rect(pill.x + 6, pill.y + 8, 14, 14), p.accent, true);
        return;
    }
    const i = index - @intFromBool(s.history_slot);
    const entries = f.store.timeline;
    const total = s.segments.items.len;
    const failed_run = failedRunFor(f);
    const has_recovery = failed_run != null and !(total > 0 and s.segments.items[total - 1].start < entries.len and b.same(entries[s.segments.items[total - 1].start].Kind, "result"));
    const approval_end = total + s.approvals.items.len;
    const recovery_end = approval_end + @as(usize, @intFromBool(has_recovery));
    if (i == recovery_end + @as(usize, @intFromBool(s.show_now))) {
        s.rows_painted -= 1;
        return; // End padding inside the clipped timeline.
    }
    const row_first_item = c.scene.items.items.len;
    const row_first_clip = c.scene.clips.items.len;
    var arrival_key: ?u64 = null;
    var h: f32 = 0;
    if (i < total) {
        const segment = s.segments.items[i];
        const e = if (segment.start < entries.len) entries[segment.start] else b.p.Entry{};
        const key = segment.key;
        arrival_key = key;
        if (segment.kind == .turn) {
            h = try turnHeader(f, segment, r);
        } else if (inputEntry(e) and e.Text.len > 0) {
            h = try userBubble(f, key, r, e.Text);
            try checkAnnotationContextClick(f, key, rect(r.x, r.y, r.w, h), e);
            try b.chat_annotations.paintMessagePins(f, key, rect(r.x, r.y, r.w, h));
        } else if (segment.kind == .plan) {
            if (try plans.parsePlan(c.temp(), planEntry(e))) |plan| {
                var expanded = s.plan_expanded.contains(key);
                h = try plans.paintCard(f, key, r, plan, &expanded);
                if (expanded != s.plan_expanded.contains(key)) try toggle(&s.plan_expanded, f, key);
            } else {
                h = 32;
                try c.label(rect(r.x, r.y, r.w, h), f.s.tr("Plan update", "计划更新"), 13, p.text_muted, false);
            }
        } else if (b.same(e.Kind, "changes")) {
            const files = try diffs.parseTurnChangesWithHistory(c.temp(), e, entries, b.fallback(f.thread.Worktree, f.project.Path));
            var expanded = s.changes_expanded.contains(key);
            h = try diffs.paintTurnChangesCard(f, key, r, files, &expanded, &s.diff_files_expanded);
            if (expanded != s.changes_expanded.contains(key)) try toggle(&s.changes_expanded, f, key);
        } else if (b.same(e.Kind, "diagnostic")) {
            h = try paintDiagnosticBanner(f, r, e);
        } else if (b.same(e.Kind, "hook")) {
            h = try paintHookRow(f, key, r, e);
        } else if (b.same(e.Kind, "result") and (b.contains(e.Status, "fail") or b.contains(e.Status, "err") or b.contains(e.Status, "interrupt") or b.contains(e.Status, "cancel"))) {
            h = try paintRecoveryBar(f, key, r, e.RunID, e.Status, e.Text);
        } else if (segment.kind == .reasoning) {
            h = try paintReasoning(f, segment, r);
        } else if (segment.kind == .tools) {
            h = try toolSegment(f, segment, r);
        } else if (!inputEntry(e)) {
            const doc = try document(f, key, b.fallback(e.Text, e.Title));
            if (!segment.omit_avatar) {
                const avatar = rect(r.x, r.y, 22, 22);
                try c.border(avatar, 7, p.surface_raised, p.border, 1);
                const mark = rect(avatar.x + 4.25, avatar.y + 4.25, 13.5, 13.5);
                const runtime = b.fallback(b.p.canonicalRuntimeId(e.Title), f.thread_model.runtime);
                if (runtime.len == 0) try c.kephalMark(mark) else try c.runtimeBrand(runtime, mark, null);
                const title = b.fallback(e.Title, b.fallback(runtime, "Kephal"));
                try c.labelWeight(rect(r.x + 29, r.y, r.w - 36, 22), assistantName(b.p.canonicalRuntimeId(title)) orelse title, 12.5, .semibold, p.text, false);
                h = 28;
            }
            h += try render.paintWithState(f, key, doc, rect(r.x, r.y + h, r.w, 0), true, &s.markdown);
            if (segment.live) {
                const sw = try stopWidth(f);
                try stop(f, rect(r.right() - sw, r.y + h, sw, 24));
                h += 24;
            }
            const footer_y = r.y + h + 2;
            var footer_h: f32 = 0;
            if (s.markdown.streaming_key != key) if (s.usage.get(segment.start)) |i_usage| {
                footer_h = try usageCaption(f, rect(r.x, footer_y, @max(0, r.w - 30), 22), entries[i_usage]);
            };
            const copy_id = w.childId(key, b.id("message.copy"));
            const copy_rect = rect(r.right() - 24, footer_y - 1, 24, 24);
            const copy = try c.control(copy_id, copy_rect, true);
            if (copy.clicked) try f.emit(.{ .copy_text = b.fallback(e.Text, e.Title) });
            const copied = try render.copyFeedback(c, &s.markdown, copy_id, copy.clicked);
            if (footer_h > 0) h += @max(footer_h, 24) else if (!segment.live) h += 6;
            const hover_bounds = rect(r.x, r.y, r.w, h + 24);
            const show_copy = copied or (c.layout.focus_trap == null and hover_bounds.contains(c.pointer)) or (c.focus_visible and copy.focused);
            const copy_op = try c.tweenFade(b.keyId(copy_id, "fade"), if (show_copy) 1 else 0, 0.14, .easeOut);
            if (copy_op > 0.01) {
                if (copy.hovered or copy.focused) {
                    try c.box(copy_rect, 6, b.ui.theme.withAlpha(p.surface_hover, p.surface_hover[3] * copy_op));
                }
                const base_ink = if (copied) p.ok_text else p.icon_muted;
                try c.icon(if (copied) .check else .copy, rect(copy_rect.x + 5.5, copy_rect.y + 5.5, 13, 13), b.ui.theme.withAlpha(base_ink, base_ink[3] * copy_op));
            }
            try checkAnnotationContextClick(f, key, rect(r.x, r.y, r.w, h), e);
            try b.chat_annotations.paintMessagePins(f, key, rect(r.x, r.y, r.w, h));
        }
        if (segment.kind != .turn) if (e.Attachments) |files| {
            h += try attachments(f, b.keyId(key, "attachments"), rect(r.x, r.y + h, r.w, 0), files);
        };
        try b.chat_navigator.paintArrivalHighlight(f, key, rect(r.x, r.y, r.w, h));
    } else if (i < approval_end) {
        h = try ask_card.paintApproval(f, &s.ask, r, f.snap.Approvals.?[s.approvals.items[i - total]]);
    } else if (has_recovery and i < recovery_end) {
        const fr = failed_run.?;
        h = try paintRecoveryBar(f, b.keyId(b.id("chat.recovery"), fr.ID), r, fr.ID, fr.State, fr.Detail);
    } else {
        h = try nowLine(f, r);
    }

    // Incoming message arrival 180ms easeOut opacity fade.
    if (arrival_key) |ak| {
        if (s.arrival_times.get(ak)) |started| {
            const dt_arr = c.now - started;
            if (dt_arr < 0.18 and !c.instant_transition and !c.scheduler.reduce_motion) {
                const op: f32 = @floatCast(b.core.motion.Easing.sample(.easeOut, std.math.clamp(dt_arr / 0.18, 0, 1)));
                c.scene.applyPoseAndOpacity(row_first_item, row_first_clip, 0, 0, 1, 1, 0, 0, op);
                if (!c.paused()) c.animate();
            } else {
                _ = s.arrival_times.remove(ak);
            }
        }
    }

    h += semanticGap(f, s, i, total);
    if (@abs(row_rect.h - h) > 0.1) {
        s.paint_offset += h - row_rect.h;
        try s.measurements.append(f.s.allocator, .{ .index = index, .height = h });
    }
}

fn findSelectedRuntimeInfo(f: *const b.Frame) ?b.p.RuntimeInfo {
    if (f.s.runtimes.len == 0) return null;
    const rt_id = b.composer.selection(@constCast(f)).runtime;
    for (f.s.runtimes) |rt| {
        if (b.same(@import("model_catalog.zig").runtimeID(rt), rt_id)) return rt;
    }
    return null;
}

fn paintHeroHeader(f: *b.Frame, pane: b.R, cx: f32, col_w: f32, start_y: f32) !f32 {
    const c = f.c;
    const p = c.palette;
    var y = start_y;
    try c.kephalMark(rect(cx - 44, y, 88, 44));
    y += 56;

    const proj_name = b.fallback(f.project.Name, f.s.tr("this project", "当前项目"));
    const headline = if (f.s.language == .en)
        try std.fmt.allocPrint(c.temp(), "What shall we build in {s}?", .{proj_name})
    else
        try std.fmt.allocPrint(c.temp(), "要在 {s} 中构建什么?", .{proj_name});
    try c.labelWeight(rect(pane.x + 16, y, @max(1, pane.w - 32), 36), headline, 26, .bold, p.text, true);
    y += 46;

    // "Switch project ⌄" pill
    const sw_lbl = f.s.tr("Switch project", "切换项目");
    const sw_w = @min(col_w * 0.65, 50 + try b.textWidth(c, sw_lbl, 12.5, .medium));
    const proj_r = rect(cx - sw_w / 2, y, sw_w, 28);
    const p_hit = try c.control(b.id("welcome.project"), proj_r, true);
    const pill_bg = if (p_hit.hovered) p.surface_hover else b.ui.theme.withAlpha(p.surface_raised, if (p.dark) 0.72 else 0.84);
    try c.border(proj_r, 14, pill_bg, if (p_hit.focused and c.focus_visible) p.focus else p.border_subtle, 1);
    try c.icon(.folder_git, rect(proj_r.x + 9, proj_r.y + 7.25, 13.5, 13.5), p.accent);
    try c.labelWeight(rect(proj_r.x + 27, proj_r.y, @max(0, proj_r.w - 45), proj_r.h), sw_lbl, 12.5, .medium, p.text, false);
    try c.icon(.chevron_down, rect(proj_r.right() - 17, proj_r.y + 8.25, 11.5, 11.5), p.icon_muted);
    if (p_hit.clicked) try f.emit(.open_project_picker);
    y += 38;

    // Install Agent guidance card when selected runtime is unavailable
    if (findSelectedRuntimeInfo(f)) |rt| {
        if (!rt.Available and rt.ID.len > 0) {
            const card_w = @min(col_w, 480);
            const card = rect(cx - card_w / 2, y, card_w, 56);
            try c.border(card, 12, b.ui.theme.withAlpha(p.warning, 0.08), b.ui.theme.withAlpha(p.warning, 0.30), 1);
            const rt_id = @import("model_catalog.zig").runtimeID(rt);
            try c.agentTile(rt_id, rect(card.x + 12, card.y + 14, 28, 28), false);
            const install_lbl = f.s.tr("Install now", "立即安装");
            const btn_w = 24 + try b.textWidth(c, install_lbl, 12, .semibold);
            const btn_r = rect(card.right() - btn_w - 12, card.y + 13, btn_w, 30);
            if ((try w.button(c, b.id("welcome.install"), btn_r, .{ .label = install_lbl, .variant = .primary })).clicked) {
                try f.emit(.{ .install_runtime = rt_id });
            }
            const title = try std.fmt.allocPrint(c.temp(), "{s} {s}", .{ f.s.tr("Install", "安装"), b.fallback(rt.Name, rt_id) });
            try c.labelWeight(rect(card.x + 48, card.y + 9, @max(0, btn_r.x - card.x - 56), 20), title, 13, .semibold, p.text, false);
            try c.label(rect(card.x + 48, card.y + 29, @max(0, btn_r.x - card.x - 56), 18), b.fallback(rt.Diagnostic, f.s.tr("CLI not detected on PATH", "未检测到该 CLI，可一键安装")), 11.5, p.text_muted, false);
            y += 68;
        }
    }
    return y;
}

fn paintStarterCards(f: *b.Frame, cx: f32, col_w: f32, y: f32, card_h: f32) !void {
    const c = f.c;
    const p = c.palette;
    const starters = [_]struct {
        title_en: []const u8,
        title_zh: []const u8,
        sub_en: []const u8,
        sub_zh: []const u8,
        prompt_en: []const u8,
        prompt_zh: []const u8,
        icon: w.IconId,
    }{
        .{
            .title_en = "Explore project structure",
            .title_zh = "梳理项目结构",
            .sub_en = "Map modules & entry points",
            .sub_zh = "梳理目录架构与核心入口",
            .prompt_en = "Explore this project's directory structure, key modules, and entry points.",
            .prompt_zh = "帮我梳理一下这个项目的目录结构、核心模块和入口点。",
            .icon = .folder_tree,
        },
        .{
            .title_en = "Inspect code changes",
            .title_zh = "检查代码变更",
            .sub_en = "Review diff & spot risks",
            .sub_zh = "审查近期改动与潜在风险",
            .prompt_en = "Inspect the current code changes and git diff, and highlight any risks.",
            .prompt_zh = "检查当前的代码变更与 git diff，帮我排查潜在问题。",
            .icon = .git_compare,
        },
        .{
            .title_en = "Run tests & troubleshoot",
            .title_zh = "运行测试并排查",
            .sub_en = "Verify suite & fix failures",
            .sub_zh = "执行测试套件并定位异常",
            .prompt_en = "Run the project test suite and troubleshoot any failing cases.",
            .prompt_zh = "运行项目的测试套件，并排查修复失败的用例。",
            .icon = .flask_conical,
        },
    };
    const gap: f32 = 8;
    const card_w = @max(80, (col_w - gap * 2) / 3);
    const total_w = 3 * card_w + gap * 2;
    const start_x = cx - total_w / 2;
    for (starters, 0..) |st, i| {
        const label = f.s.tr(st.title_en, st.title_zh);
        const sub = f.s.tr(st.sub_en, st.sub_zh);
        const prompt = f.s.tr(st.prompt_en, st.prompt_zh);
        const card = rect(start_x + b.num(i) * (card_w + gap), y, card_w, card_h);
        const hit = try c.control(w.childId(b.id("starter"), i), card, true);
        if (hit.hovered) {
            const q = c.pixels(card);
            try c.scene.shadow(.{ q[0], q[1] + 4 * c.scale, q[2], q[3] }, 12 * c.scale, b.ui.theme.rgba(16, 22, 34, if (p.dark) 0.22 else 0.07), 6 * c.scale, q, false);
        }
        const bg = if (hit.hovered) p.surface_hover else b.ui.theme.withAlpha(p.surface_raised, if (p.dark) 0.72 else 0.84);
        const rim = if (hit.focused and c.focus_visible) p.focus else if (hit.hovered) b.ui.theme.withAlpha(p.accent, 0.45) else p.border_subtle;
        try c.border(card, 12, bg, rim, 1);

        // 23x23 r=6 AccentSurface icon badge (MyGo v0.2.0)
        const badge = rect(card.x + 12, card.y + 11, 23, 23);
        try c.box(badge, 6, p.accent_surface);
        try c.icon(st.icon, rect(badge.x + 4.75, badge.y + 4.75, 13.5, 13.5), p.accent);
        try c.labelWeight(rect(badge.right() + 8, card.y + 11, @max(0, card.right() - badge.right() - 18), 23), label, 12.5, .semibold, p.text, false);
        if (card.h >= 58) {
            try c.label(rect(card.x + 12, card.y + 42, @max(0, card.w - 24), 22), sub, 11.5, p.text_muted, false);
        }
        if (hit.clicked) {
            const e = &f.s.compose.draft().editor;
            try e.setText(prompt);
            e.moveDocEnd(false);
            _ = c.layout.setFocus(b.id("composer.editor"));
            c.requestFrame();
        }
    }
}

fn welcomeNewSession(f: *b.Frame, pane: b.R) !void {
    const dock = b.composer.bounds(f, pane);
    const cx = dock.x + dock.w / 2;
    const col_w = dock.w;
    const hero_top = b.composer.newSessionHeroTopHeight(f);
    const start_y = @max(pane.y + 8, dock.y - hero_top);
    _ = try paintHeroHeader(f, pane, cx, col_w, start_y);

    // 3 starter cards directly below the composer card + below-card workspace/branch strip.
    const starter_y = dock.bottom() + 8 + 24 + 18;
    const avail_h = pane.bottom() - 8 - starter_y;
    if (avail_h >= 54) {
        try paintStarterCards(f, cx, col_w, starter_y, @min(78, avail_h));
    }
}

fn welcome(f: *b.Frame, r: b.R) !void {
    const cx = r.x + r.w / 2;
    const col_w = @min(660, @max(220, r.w - 32));
    const start_y = r.y + @max(12, r.h * 0.22 - 24);
    const y = try paintHeroHeader(f, r, cx, col_w, start_y);
    if (y + 54 <= r.bottom() - 4) {
        try paintStarterCards(f, cx, col_w, y + 8, @min(78, r.bottom() - 8 - (y + 8)));
    }
}

const Anchor = struct { index: usize, offset: f64 };
pub fn prepare(f: *b.Frame) !?Anchor {
    const s = &f.s.timeline;
    const compose = &f.s.compose;
    const composer_has_escape = compose.picker_open or compose.effort_open or compose.perm_open or compose.tier_open or compose.orch_open or compose.worktree_open or (f.c.layout.focused == b.id("composer.editor") and (compose.draft().editor.composition() != null or (compose.trigger_key != null and compose.hidden_trigger != compose.trigger_key)));
    if (f.run != null and !s.dock_expanded and f.c.layout.focus_trap == null and !composer_has_escape and !f.s.lightbox.open and !f.s.quota_open and !f.s.side.menu and !f.s.chrome.branch_open and f.c.layout.focused != b.id("side.search")) {
        for (f.c.events.items) |event| {
            if (event.input == .key and event.input.key.code == .escape) {
                try f.emit(.{ .cancel_run = .{ .RunID = f.run.?.ID } });
                break;
            }
        }
    }
    const key = b.keyId(b.id("chat.thread"), f.store.active_thread);
    if (s.thread != key) {
        const switching = s.thread != null;
        try s.list.setItemCount(0);
        s.list.setStickToBottom(true);
        s.thread = key;
        s.reveal_start = if (switching and !f.c.instant_transition and !f.c.scheduler.reduce_motion) f.c.now else -10;
        s.known_seeded = false;
        s.known_entries.clearRetainingCapacity();
        s.arrival_times.clearRetainingCapacity();
        s.disclosure_heights.clearRetainingCapacity();
        s.revision = null;
        s.first_seq = null;
        s.measured_reply = null;
        s.history_slot = false;
        s.ask.deinit();
        s.ask = .init(f.s.allocator);
        var doc_it = s.docs.valueIterator();
        while (doc_it.next()) |d| d.doc.deinit();
        s.docs.clearRetainingCapacity();
        s.markdown.source_blocks.clearRetainingCapacity();
        s.annotations.clear(f.s.allocator);
        s.navigator.markers.clearRetainingCapacity();
        inline for (.{ "changes_expanded", "diff_files_expanded", "plan_expanded", "live_collapsed", "hooks_expanded" }) |name| @field(s, name).clearRetainingCapacity();
        s.dock_expanded = false;
        s.expanded.clearRetainingCapacity();
        s.inspected.clearRetainingCapacity();
        s.clearDiffLists();
        s.reason_collapsed.clearRetainingCapacity();
        s.dock_drag = null;
        s.segments.clearRetainingCapacity();
    }
    if (!s.history_slot and f.store.has_older) {
        try s.list.prependItems(1);
        s.history_slot = true;
    }
    var history_anchor: ?Anchor = null;
    const active_key = if (f.run) |run| turnKey(f.store.active_thread, run.ID) else null;
    if (s.run_key != active_key) {
        s.observed_start = f.c.now;
        s.displayed_seconds = 0;
        if (f.run) |run| if (timestamp(b.fallback(run.StartedAt, run.CreatedAt))) |us| {
            if (f.s.now_unix > 0) s.observed_start -= @floatFromInt(@max(0, f.s.now_unix - @divTrunc(us, 1000000)));
        };
        s.run_key = active_key;
        s.revision = null;
    }
    if (s.revision != f.store.dirty_chat) {
        s.approvals.clearRetainingCapacity();
        for (f.snap.Approvals orelse &.{}, 0..) |a, i| {
            if (!b.same(a.ThreadID, f.store.active_thread) or !(a.State.len == 0 or b.same(a.State, "pending"))) continue;
            try s.approvals.append(f.s.allocator, i);
        }
        s.ask.retainPending(f.snap.Approvals orelse &.{}, s.approvals.items);
        const anchor = @max(@as(usize, @intFromBool(s.history_slot)), s.list.visibleRange(s.list.viewport_h, 0).first);
        const offset = s.list.rowOffset(anchor) - s.list.scroll_y;
        const prepended = try segments(f);
        try b.chat_navigator.extractMarkers(f);
        if (prepended != 0 and !s.list.following_bottom) history_anchor = .{ .index = anchor + prepended, .offset = offset };
        s.revision = f.store.dirty_chat;
    }
    return history_anchor;
}

// Measure a changed reply before choosing the visible rows. A single network
// update can add more than a screen of Markdown while following the tail.
fn measureStreamingReply(f: *b.Frame, width: f32) !void {
    const s = &f.s.timeline;
    if (!s.list.following_bottom) return;
    const g = s.segments.last() orelse return;
    if (g.key != s.markdown.streaming_key) return;
    const entry = f.store.timeline[g.start];
    if (!b.same(entry.Kind, "assistant")) return;
    const stamp = ReplyMeasure{ .revision = f.store.dirty_chat, .key = g.key, .width = width, .font_size = f.s.chat_font_size, .scale = f.c.scale };
    if (s.measured_reply) |old| if (std.meta.eql(old, stamp)) return;
    const doc = try document(f, g.key, b.fallback(entry.Text, entry.Title));
    const area = rect(0, 0, width, 0);
    var h = 56 + try render.paintWithState(f, g.key, doc, area, false, &s.markdown);
    if (entry.Attachments) |files| {
        var flow = b.image_lightbox.AttachmentLayout{ .area = area };
        for (files) |file| _ = flow.next(f.s.images != null and b.image_lightbox.isImage(file));
        h += flow.heightUsed();
    }
    s.list.updateItemHeight(s.segments.items.len - 1 + @as(usize, @intFromBool(s.history_slot)), h);
    s.measured_reply = stamp;
}

fn paintArchivedBanner(f: *b.Frame, r: b.R) !void {
    const c = f.c;
    const p = c.palette;
    const bar = rect(r.x + 12, r.y + 6, @max(0, r.w - 24), 34);
    try c.border(bar, 10, b.ui.theme.withAlpha(p.warning, 0.10), b.ui.theme.withAlpha(p.warning, 0.28), 1);
    try c.icon(.archive, rect(bar.x + 11, bar.y + 10, 14, 14), p.warning);
    const btn_lbl = f.s.tr("Unarchive", "取消归档");
    const btn_w = 24 + try b.textWidth(c, btn_lbl, 12, .medium);
    const btn_r = rect(bar.right() - btn_w - 6, bar.y + 4, btn_w, 26);
    if ((try w.button(c, b.id("chat.unarchive"), btn_r, .{ .label = btn_lbl, .leading = .rotate_ccw, .variant = .secondary })).clicked) {
        try f.emit(.{ .unarchive_thread = .{ .ThreadID = f.thread.ID } });
    }
    try c.labelWeight(rect(bar.x + 31, bar.y, @max(0, btn_r.x - bar.x - 38), bar.h), f.s.tr("This session is archived.", "此会话已归档，可随时恢复。"), 12.5, .medium, p.text, false);
}

pub fn paint(f: *b.Frame, pane: b.R, bottom_inset: f32, plan_visible: bool, history_anchor: ?Anchor) !void {
    const c = f.c;
    const s = &f.s.timeline;
    const p = c.palette;
    const failed_run = failedRunFor(f);
    const has_recovery = failed_run != null and !(s.segments.items.len > 0 and s.segments.items[s.segments.items.len - 1].start < f.store.timeline.len and b.same(f.store.timeline[s.segments.items[s.segments.items.len - 1].start].Kind, "result"));
    const count = s.segments.items.len + s.approvals.items.len + @as(usize, @intFromBool(has_recovery)) + @as(usize, @intFromBool(s.show_now));

    // Centered New Session Canvas uses the full pane around the centered composer dock.
    if (count == 0 and !f.store.has_older and b.composer.isNewSessionCanvas(f)) {
        s.shapes.begin(c.serial);
        s.rows_painted = 0;
        s.paint_offset = 0;
        s.measurements.clearRetainingCapacity();
        try s.list.setItemCount(0);
        try welcomeNewSession(f, pane);
        return;
    }

    const archived_h: f32 = if (f.thread.Archived) 42 else 0;
    if (archived_h > 0) try paintArchivedBanner(f, rect(pane.x, pane.y, pane.w, archived_h));
    const padding: f32 = (if (plan_visible) @as(f32, 30) else 16) + archived_h;
    const r = rect(pane.x, pane.y + padding, pane.w, @max(0, pane.h - bottom_inset - padding));
    if (r.isEmpty()) return;
    s.shapes.begin(c.serial);
    s.rows_painted = 0;
    s.paint_offset = 0;
    s.measurements.clearRetainingCapacity();
    if (count == 0 and !f.store.has_older) {
        try s.list.setItemCount(0);
        try welcome(f, r);
    } else {
        const tail = count + @as(usize, @intFromBool(s.history_slot));
        const previous = s.list.itemCount();
        try s.list.setItemCount(tail + 1);
        if (previous > 0 and tail >= previous) s.list.updateItemHeight(previous - 1, 44);
        if (s.history_slot) s.list.updateItemHeight(0, if (f.store.has_older) 44 else 0);
        s.list.updateItemHeight(tail, 8);
        if (f.run != null) {
            if (s.show_now) s.list.updateItemHeight(tail - 1, 32);
            try measureStreamingReply(f, b.columnWidth(r));
        }
        const list_first_item = c.scene.items.items.len;
        const list_first_clip = c.scene.clips.items.len;
        try w.virtualListView(c, b.id("chat.list"), r, &s.list, tail + 1, row);
        // Thread switch reveal: 260ms easeOutCubic, opacity 0->1 + Y:+14->0.
        if (s.reveal_start >= 0) {
            const dt_rev = c.now - s.reveal_start;
            if (dt_rev < 0.26 and !c.instant_transition and !c.scheduler.reduce_motion) {
                const u: f32 = @floatCast(b.core.motion.Easing.sample(.easeOutCubic, std.math.clamp(dt_rev / 0.26, 0, 1)));
                c.scene.applyPoseAndOpacity(list_first_item, list_first_clip, 0, (1 - u) * 14 * c.scale, 1, 1, 0, 0, u);
                if (!c.paused()) c.animate();
            } else {
                s.reveal_start = -10;
            }
        }
        try b.chat_navigator.paint(f, r);
    }
    for (s.measurements.items) |m| s.list.updateItemHeight(m.index, m.height);
    if (history_anchor) |anchor| s.list.scrollTo(s.list.rowOffset(anchor.index) - anchor.offset);
    if (s.measurements.items.len > 0 and !c.scheduler.isPaused(.workbench)) c.requestFrame();
    const remaining = s.list.maxScroll() - s.list.scroll_y;
    if (!s.list.following_bottom and remaining > 40 and r.h >= 38) {
        // Centered "Scroll to bottom" / "回到底部" frosted glass pill (h=30, r=15).
        const lbl = f.s.tr("Scroll to bottom", "回到底部");
        const pill_w = @min(@max(80, r.w - 32), 36 + try b.textWidth(c, lbl, 12, .medium));
        const pill = rect(r.x + (r.w - pill_w) / 2, r.bottom() - 38, pill_w, 30);
        const hit = try c.control(b.id("chat.bottom"), pill, true);
        const q = c.pixels(pill);
        try c.scene.shadow(.{ q[0], q[1] + 5 * c.scale, q[2], q[3] }, 15 * c.scale, b.ui.theme.rgba(16, 22, 34, if (p.dark) 0.28 else 0.14), 8 * c.scale, q, false);
        try b.ui.glass.paintFloatingGlass(c, pill, 15, true);
        if (hit.hovered) try c.box(pill, 15, p.surface_hover);
        try c.border(pill, 15, @splat(0), if (hit.focused and c.focus_visible) p.focus else b.ui.glass.liquidGlassBorder(p), 1);
        try c.icon(.chevron_down, rect(pill.x + 11, pill.y + 8.5, 13, 13), p.accent);
        try c.labelWeight(rect(pill.x + 28, pill.y, @max(0, pill.w - 38), pill.h), lbl, 12, .medium, p.text, false);
        if (hit.clicked) {
            if (c.scheduler.reduce_motion) s.list.setStickToBottom(true) else s.list.onScroll(.wheel, s.list.maxScroll(), c.dt);
            c.requestFrame();
        }
    }
    // Retain parsed Markdown ASTs in a bounded LRU cache so scrolling through
    // long conversations does not re-parse off-screen turns every frame.
    const max_cached_docs: usize = 256;
    while (s.docs.count() > max_cached_docs) {
        var oldest_key: ?u64 = null;
        var oldest_serial: u64 = std.math.maxInt(u64);
        var it = s.docs.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.touched != c.serial and kv.value_ptr.touched < oldest_serial) {
                oldest_serial = kv.value_ptr.touched;
                oldest_key = kv.key_ptr.*;
            }
        }
        const victim = oldest_key orelse break;
        var gone = s.docs.fetchRemove(victim).?;
        gone.value.doc.deinit();
    }
}
