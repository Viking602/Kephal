const std = @import("std");
const b = @import("mod.zig");
const stream = @import("stream_pacer.zig");
const md = b.rich.markdown;
const render = @import("markdown_view.zig");
const ask_card = @import("ask_card.zig");
const plans = @import("plan_card.zig");
const tools = @import("tool_classify.zig");
const diffs = @import("inline_diff.zig");
const read_card = @import("read_card.zig");
const cua_card = @import("cua_card.zig");
const agents = @import("subagent_card.zig");
const rect = b.rect;
const w = b.w;
const Document = struct {
    content: union(enum) { owned: md.Document, index: md.StaticIndex },
    touched: u64 = 0,
    revision: ?u64 = null,

    fn retainedBytes(self: *const Document) usize {
        return switch (self.content) {
            .owned => |*doc| doc.retainedBytes(),
            .index => |*index| index.data.retainedBytes(),
        };
    }

    fn deinit(self: *Document) void {
        switch (self.content) {
            inline else => |*item| item.deinit(),
        }
    }

    fn extendOwned(self: *Document, text: []const u8) !void {
        const doc = &self.content.owned;
        if (text.len == doc.source.len) return;
        // feed can accept the bytes before an allocation for a block fails.
        // Never let a length match publish that partial parse on the retry.
        errdefer {
            const a = doc.allocator;
            doc.deinit();
            doc.* = .init(a);
            self.revision = null;
        }
        try doc.feed(text[doc.source.len..]);
    }
};
const SizeChange = struct { index: usize, height: f32, anchor: f32 = 0 };
// Grow only the live prose, leaving the status and any queued rows at their
// measured positions. Retargeting the same spring keeps consecutive wraps smooth.
const ReplyWrap = struct {
    key: u64,
    shown: usize,
    height: b.core.motion.Spring,
    extra: f32,
    footer: f32 = 0,

    fn measure(s: *State, stamp: ReplyMeasure, prose: f32, extra: f32) void {
        if (s.reply_wrap) |*wrap| {
            const delta = prose - wrap.height.target;
            if (wrap.key == stamp.key and stamp.shown >= wrap.shown and delta >= 0 and
                (delta == 0 or (stamp.shown > wrap.shown and delta <= stamp.font_size * 4)))
            {
                wrap.shown = stamp.shown;
                wrap.extra = extra;
                wrap.height.setTarget(prose);
                return;
            }
        }
        // Initial layout, replacement text, and large block insertions are immediate.
        s.reply_wrap = .{ .key = stamp.key, .shown = stamp.shown, .height = .fromDurationBounce(prose, 0.17, 0, 0.01), .extra = extra };
    }

    fn clipHeight(s: *const State, key: u64, scale: f32) ?f32 {
        const wrap = s.reply_wrap orelse return null;
        if (wrap.key != key or !wrap.height.active) return null;
        return wrap.visible(scale);
    }

    fn visible(wrap: *const ReplyWrap, scale: f32) f32 {
        // Match snapHeight at both endpoints. Rounding only their difference
        // can make a growing paragraph shrink by a pixel on its first frame.
        const hidden = (@ceil(wrap.height.target * scale) - @ceil(wrap.height.value * scale)) / scale;
        return @floatCast(wrap.height.target - hidden);
    }

    fn advance(wrap: *ReplyWrap, f: *b.Frame) f32 {
        const c = f.c;
        if (!canAnimate(f, .stream)) wrap.height.snap();
        // The last delta can introduce a new line. The previous frame interval
        // elapsed before it arrived, often at the slower streaming cadence.
        if (f.s.timeline.reply_finish) |finish| {
            if (finish.key == wrap.key and finish.stopped == c.now and wrap.height.active) {
                c.animate();
                return wrap.extra + wrap.visible(c.scale);
            }
        }
        // While the sidebar moves, let auto-follow advance with the text fade.
        const tick = b.live_shimmer.indicatorTime;
        const dt = if (f.s.side.list.isActivelyScrolling()) tick(f, c.workbench_time) - tick(f, c.workbench_time - c.dt) else c.dt;
        if (wrap.height.step(dt)) {
            if ((wrap.height.target - wrap.height.value) * c.scale < 0.5) {
                wrap.height.snap();
            } else c.animateAmbient();
        }
        return wrap.extra + wrap.visible(c.scale);
    }
};

/// Softly fade newly-wrapped streaming prose lines that extend past `limit_px`
/// instead of hard-slicing glyphs, bullet dots, and inline-code pills with a
/// rectangular scissor. Sibling items on the crossing visual line share the same
/// fade so pills and text never tear or split mid-character.
fn fadeStreamingTail(scene: *b.ui.scene.Scene, first: usize, limit_px: f32, scale: f32, clip_tall: bool) !void {
    const items = scene.items.items[first..];
    if (items.len == 0) return;
    const band = @max(@as(f32, 1), 14.0 * scale);
    const max_line_item_h = 38.0 * scale;

    var cross_top: f32 = std.math.inf(f32);
    var cross_bot: f32 = -std.math.inf(f32);
    var has_cross = false;
    var has_overflow = false;
    for (items) |it| {
        const top: f32 = @floatFromInt(it.area.top);
        const bot: f32 = @floatFromInt(it.area.bottom);
        if (bot <= limit_px) continue;
        has_overflow = true;
        if (bot - top <= max_line_item_h and top < limit_px) {
            has_cross = true;
            cross_top = @min(cross_top, top);
            cross_bot = @max(cross_bot, bot);
        }
    }
    if (!has_overflow) return;

    const saved_clip = scene.active_clip;
    defer scene.active_clip = saved_clip;
    for (items) |*it| {
        const top: f32 = @floatFromInt(it.area.top);
        const bot: f32 = @floatFromInt(it.area.bottom);
        if (bot - top > max_line_item_h) {
            if (clip_tall and bot > limit_px and top < limit_px) {
                scene.active_clip = it.clip;
                try scene.pushClip(.{ 0, 0, b.ui.scene.number(scene.width), limit_px }, 0);
                it.clip = scene.active_clip;
            }
            continue;
        }
        const on_cross_line = has_cross and top >= cross_top - 2.0 * scale and top < cross_bot - 1.0 * scale;
        const effective_bot = if (on_cross_line) @max(bot, cross_bot) else bot;
        const overflow = effective_bot - limit_px;
        if (overflow <= 0) continue;
        const u = std.math.clamp(1.0 - overflow / band, 0.0, 1.0);
        const alpha = u * u * (3.0 - 2.0 * u);
        it.i.params[3] *= alpha;
    }
}

// One reveal edge for the live tail. A second event can arrive before the
// first line is visible, so carry the unopened portion across row boundaries.
// Full row heights stay cached. Only the list and the paint clip see the edge.
const ReplyIntro = struct {
    edge: usize,
    end: usize,
    source: ?u64,
    visible_prose: f32,
    opacity: f32,

    // The incoming group owns the running indicator and its click target,
    // even while the only fully visible header belongs to the previous step.
    fn incomingTool(s: *const State, key: u64) ?Segment {
        const intro = s.reply_intro orelse return null;
        if (intro.source != key) return null;
        const tail = s.segments.getLast();
        return if (tail.live and tail.kind == .tools) tail else null;
    }

    fn layout(f: *b.Frame, tail_start: usize, total: usize, hist_off: usize) ?ReplyIntro {
        const s = &f.s.timeline;
        const c = f.c;
        if (total < 2 or (s.arrival_times.count() == 0 and s.turn_folds.count() == 0) or !canAnimate(f, .stream)) return null;
        // More than one handoff can be in flight. Include adjacent moving
        // steps even after they leave the small Markdown measurement cache.
        var start = @max(tail_start, 1);
        while (start > 1) {
            const prev = s.segments.items[start - 1];
            if (prev.parent_turn != s.live_turn_key or
                (!s.turn_folds.contains(prev.key) and !s.arrival_times.contains(prev.key))) break;
            start -= 1;
        }
        var hidden: f32 = 0;
        var source: ?u64 = null;
        var opacity: f32 = 1;
        for (start..total) |i| {
            const g = s.segments.items[i];
            const prev = s.segments.items[i - 1];
            // A fast follow-up can supersede a reasoning row before its first
            // line is visible. Keep the reveal edge until the entrance finishes.
            const thinking = g.kind == .reasoning and (g.live or (g.superseded and g.parent_turn == s.live_turn_key));
            const footer = s.showingReplyFooter(g);
            if (!thinking and !footer and !betweenSteps(s, g)) continue;
            // Reasoning has no separate status footer to give to a new tool.
            // A visible step opens that slot while closing its body. A step
            // delivered together with the tool shares its entrance instead.
            const to_tools = thinking and i + 1 < total and s.segments.items[i + 1].kind == .tools;
            const closing = if (to_tools) s.turn_folds.get(g.key) else null;
            if (closing) |tf| {
                if (tf.keepTail()) {
                    hidden += @round(activity_slot * tf.progress() * c.scale) / c.scale;
                    if (source == null) source = g.key;
                }
            }
            const at = s.arrival_times.get(g.key) orelse continue;
            const e = f.store.timeline[g.start];
            if (!thinking and (!g.omit_avatar or !b.same(e.Kind, "assistant"))) continue;
            if (e.Attachments) |files| if (files.len != 0) continue;
            const step = prev.kind == .tools or prev.kind == .reasoning;
            const fold = if (step) s.turn_folds.get(prev.key) else null;
            const duration: f64 = if (thinking) 0.24 else 0.18;
            const u: f32 = if (fold != null and !fold.?.open)
                1 - s.turnFoldProgress(prev.key, false)
            else
                @floatCast(b.core.motion.Easing.sample(.easeInOut, std.math.clamp((c.now - at) / duration, 0, 1)));
            if (u >= 1) {
                _ = s.arrival_times.remove(g.key);
                continue;
            }
            const full = s.row_heights.get(g.key) orelse continue;
            const prose = full - semanticGap(f, s, i, total) - @as(f32, if (footer) activity_height else 0);
            // A standalone status already owns its slot. A step heading stays behind.
            const extent = if (thinking)
                full + @as(f32, if (to_tools and closing == null) activity_slot else 0)
            else
                prose + activity_slot;
            const growth = if (step) extent else @max(0, extent - activity_slot);
            hidden += @round(growth * (1 - u) * c.scale) / c.scale;
            if (step and (source == null or source == g.key)) source = prev.key;
            if (footer) opacity = u;
        }
        if (hidden <= 0) return null;
        c.animateAmbient();
        var edge = total;
        while (edge > start) {
            edge -= 1;
            const g = s.segments.items[edge];
            const height = s.row_heights.get(g.key) orelse return null;
            if (hidden <= height) {
                // Commit only after finding the boundary. A missing measurement
                // must never leave zero-height rows behind for the next frame.
                const visible = height - hidden;
                s.list.updateItemHeight(edge + hist_off, visible);
                for (edge + 1..total) |i| s.list.updateItemHeight(i + hist_off, 0);
                const fits = edge + 1 == total and visible >= activity_slot;
                const prose = if (s.reply_wrap) |wrap| wrap.visible(c.scale) else height - activity_slot;
                return .{
                    .edge = edge,
                    .end = total,
                    .source = if (fits) null else source,
                    .visible_prose = @max(0, prose - hidden),
                    .opacity = opacity,
                };
            }
            hidden -= height;
        }
        return null;
    }
};

const ReplyMeasure = struct {
    shown: usize,
    revision: u64,
    key: u64,
    width: f32,
    font_size: f32,
    scale: f32,
    live: bool,
    revealing: bool,
    omit_avatar: bool,
    open: bool,
    top_pad: f32,
    gap: f32,
    has_usage: bool,
    finishing: bool = false,
    kind: Kind,
};
const Set = std.AutoHashMapUnmanaged(u64, void);
const Kind = enum { entry, reasoning, tools, plan, turn };
const AgentSummary = struct {
    total: u32 = 0,
    running: u32 = 0,
    failed: u32 = 0,
    brands: agents.BrandList = .{},
    avatars: agents.BrandList = .{},

    fn add(summary: *AgentSummary, runtime: []const u8, status: agents.Status) void {
        const brand = b.p.RuntimeBrand.parse(runtime);
        summary.total += 1;
        summary.brands.add(brand, true);
        if (status == .running) {
            summary.running += 1;
            summary.avatars.add(brand, false);
        }
        if (status == .failed) summary.failed += 1;
    }
};
const TurnFold = struct {
    tween: b.core.motion.Tween,
    open: bool,
    interactive: bool = false,
    reasoning_limit: ?f32 = null,

    fn progress(self: *const TurnFold) f32 {
        return std.math.clamp(@as(f32, @floatCast(self.tween.value)), 0, 1);
    }

    fn keepTail(self: *const TurnFold) bool {
        return !self.open and !self.interactive;
    }
};
const Segment = struct {
    kind: Kind = .entry,
    start: usize,
    end: usize,
    key: u64,
    parent_turn: u64 = 0,
    runtime: b.p.RuntimeBrand = .unknown,
    calls: u32 = 0,
    /// Number of merged visual rows inside a `.tools` segment (consecutive same-kind tools collapse to 1 row).
    rows: u32 = 0,
    edits: u32 = 0,
    subagents: AgentSummary = .{},
    notes: u32 = 0,
    duration_us: i64 = 0,
    started_at_us: ?i64 = null,
    live: bool = false,
    // The run can still be active between the last token and the next step.
    // Keep its status in the reply without treating settled Markdown as live.
    activity_footer: bool = false,
    expandable: bool = false,
    omit_avatar: bool = false,
    /// A later item of the same live turn exists, so the auto rule folds this step.
    superseded: bool = false,
};

pub const QueueEdit = struct {
    run_id: []u8 = &.{},
    thread_id: []u8 = &.{},
    editor: b.core.editor_core.EditorCore,
    files: std.ArrayList(b.p.Attachment) = .empty,
    storage: std.heap.ArenaAllocator,
    focus_pending: bool = false,
    /// The card edits a sent user message: saving sends the edit on a new branch.
    history: bool = false,
    enter_tween: b.core.motion.Tween = .init(1, 1, 0, .disclosureOpen),
    enter_started: bool = false,
    origin_h: f32 = 0,
    last_card_h: f32 = 0,
    exit_tween: b.core.motion.Tween = .init(0, 0, 0, .easeInOutCubic),
    exit_started: bool = false,
    exit_id_buf: [128]u8 = undefined,
    exit_id_len: usize = 0,
    exit_from_h: f32 = 0,

    pub fn init(a: std.mem.Allocator) !QueueEdit {
        return .{
            .editor = try b.core.editor_core.EditorCore.init(a, .{}),
            .storage = std.heap.ArenaAllocator.init(a),
        };
    }

    pub fn deinit(q: *QueueEdit, a: std.mem.Allocator) void {
        if (q.run_id.len > 0) a.free(q.run_id);
        if (q.thread_id.len > 0) a.free(q.thread_id);
        q.files.deinit(a);
        q.storage.deinit();
        q.editor.deinit();
    }

    pub fn isActive(q: *const QueueEdit) bool {
        return q.run_id.len > 0;
    }

    pub fn isEditing(q: *const QueueEdit, id: []const u8) bool {
        return q.run_id.len > 0 and b.same(q.run_id, id);
    }

    pub fn isExiting(q: *const QueueEdit, id: []const u8) bool {
        return q.exit_id_len > 0 and b.same(q.exit_id_buf[0..q.exit_id_len], id);
    }

    pub fn start(q: *QueueEdit, a: std.mem.Allocator, run: b.p.Run) !void {
        try q.startWithOrigin(a, run, 0);
    }

    pub fn startWithOrigin(q: *QueueEdit, a: std.mem.Allocator, run: b.p.Run, origin_h: f32) !void {
        q.cancel(a);
        q.run_id = try a.dupe(u8, run.ID);
        errdefer {
            a.free(q.run_id);
            q.run_id = &.{};
        }
        q.thread_id = if (run.ThreadID.len > 0) try a.dupe(u8, run.ThreadID) else &.{};
        try q.editor.setText(run.Input);
        q.editor.moveDocEnd(false);
        if (run.Attachments) |atts| {
            for (atts) |att| try q.addAttachment(att);
        }
        q.focus_pending = true;
        q.origin_h = origin_h;
        q.last_card_h = origin_h;
        q.enter_started = false;
        q.enter_tween = .init(0, 1, 0.24, .disclosureOpen);
        q.exit_id_len = 0;
    }

    /// Edit a sent user message in the same card. The parent thread does not change.
    pub fn startHistory(q: *QueueEdit, a: std.mem.Allocator, entry: b.p.Entry, thread_id: []const u8) !void {
        try q.start(a, .{ .ID = entry.ID, .ThreadID = thread_id, .Input = entry.Text, .Attachments = entry.Attachments });
        q.history = true;
    }

    pub fn cancelAnimated(q: *QueueEdit, a: std.mem.Allocator) void {
        if (q.run_id.len > 0 and q.run_id.len <= q.exit_id_buf.len and q.last_card_h > 0) {
            @memcpy(q.exit_id_buf[0..q.run_id.len], q.run_id);
            const saved_len = q.run_id.len;
            const saved_h = q.last_card_h;
            q.cancel(a);
            q.exit_id_len = saved_len;
            q.exit_from_h = saved_h;
            q.exit_started = false;
            q.exit_tween = .init(1, 0, 0.19, .easeInOutCubic);
            return;
        }
        q.cancel(a);
    }

    pub fn cancel(q: *QueueEdit, a: std.mem.Allocator) void {
        q.history = false;
        if (q.run_id.len > 0) {
            a.free(q.run_id);
            q.run_id = &.{};
        }
        if (q.thread_id.len > 0) {
            a.free(q.thread_id);
            q.thread_id = &.{};
        }
        q.files.clearRetainingCapacity();
        _ = q.storage.reset(.free_all);
        q.editor.setText("") catch {};
        q.focus_pending = false;
        q.origin_h = 0;
        q.last_card_h = 0;
        q.enter_started = false;
        q.enter_tween = .init(1, 1, 0, .disclosureOpen);
        q.exit_id_len = 0;
        q.exit_started = false;
        q.exit_tween = .init(0, 0, 0, .easeInOutCubic);
    }

    pub fn addAttachment(q: *QueueEdit, att: b.p.Attachment) !void {
        const a = q.editor.allocator;
        if (q.files.items.len >= 10) return;
        for (q.files.items) |existing| {
            if (att.path.len > 0 and b.same(existing.path, att.path)) return;
        }
        const sa = q.storage.allocator();
        try q.files.append(a, .{
            .id = if (att.id.len > 0) try sa.dupe(u8, att.id) else "",
            .name = if (att.name.len > 0) try sa.dupe(u8, att.name) else "",
            .path = if (att.path.len > 0) try sa.dupe(u8, att.path) else "",
            .mimeType = if (att.mimeType.len > 0) try sa.dupe(u8, att.mimeType) else "",
            .sizeBytes = att.sizeBytes,
        });
    }

    pub fn removeAttachment(q: *QueueEdit, idx: usize) void {
        if (idx >= q.files.items.len) return;
        _ = q.files.orderedRemove(idx);
        if (q.files.items.len == 0) _ = q.storage.reset(.free_all);
    }
};

const QueueDrag = struct {
    const max_slots = 32;
    pressed: bool = false,
    active: bool = false,
    run_id_buf: [128]u8 = undefined,
    run_id_len: usize = 0,
    source_idx: usize = 0,
    target_idx: usize = 0,
    start_pos: b.Point = .{},
    pointer: b.Point = .{},
    grab_offset_y: f32 = 0,
    dragged_rect: b.R = .{},
    slot_rects: [max_slots]b.R = @splat(.{}),
    slot_count: usize = 0,
    pending_dirty: ?u64 = null,

    fn reset(self: *QueueDrag) void {
        self.pressed = false;
        self.active = false;
        self.run_id_len = 0;
        self.source_idx = 0;
        self.target_idx = 0;
    }

    fn isDraggingId(self: *const QueueDrag, id: []const u8) bool {
        return self.active and self.run_id_len > 0 and b.same(self.run_id_buf[0..self.run_id_len], id);
    }
};

const CachedToolMeta = struct {
    sig: u64,
    storage: []const u8 = "",
    motion: ToolMotion = .{},
    category: tools.ToolCategory,
    icon: b.rich.icons.IconId,
    verb_en: []const u8,
    verb_zh: []const u8,
    target: []const u8,
    site_host: []const u8 = "",
    read_path: []const u8 = "",
    read_start_line: usize = 0,
    read_end_line: usize = 0,
    diff_add: usize,
    diff_del: usize,
    is_plan_update: bool,
    listing: bool,
    is_subagent: bool,
    agent_closed: bool = false,
    agent_runtime: []const u8,
    agent_model: []const u8,
    agent_status: agents.Status,

    fn ownText(self: *CachedToolMeta, a: std.mem.Allocator) !void {
        const fields = .{ "verb_en", "verb_zh", "target", "site_host", "read_path", "agent_runtime", "agent_model" };
        var len: usize = 0;
        inline for (fields) |field| len += @field(self, field).len;
        const bytes = try a.alloc(u8, len);
        self.storage = bytes;
        var pos: usize = 0;
        inline for (fields) |field| {
            const text = &@field(self, field);
            const dst = bytes[pos..][0..text.len];
            @memcpy(dst, text.*);
            text.* = dst;
            pos += dst.len;
        }
    }

    fn asToolInfo(self: CachedToolMeta) tools.ToolInfo {
        return .{
            .category = self.category,
            .icon = self.icon,
            .verb_en = self.verb_en,
            .verb_zh = self.verb_zh,
            .target = self.target,
            .site_host = self.site_host,
            .read_start_line = self.read_start_line,
            .read_end_line = self.read_end_line,
            .diff_add = self.diff_add,
            .diff_del = self.diff_del,
            .is_plan_update = self.is_plan_update,
            .listing = self.listing,
        };
    }
};

fn toolEntrySig(e: b.p.Entry, live: bool, delegation: bool) u64 {
    var h = std.hash.Wyhash.init(0x7001cafe);
    h.update(&.{@intFromBool(live)});
    h.update(e.Kind);
    h.update(&.{0});
    h.update(e.Title);
    h.update(&.{0});
    h.update(e.Status);
    h.update(&.{0});
    h.update(e.EndedAt);
    h.update(std.mem.asBytes(&e.Text.len));
    h.update(std.mem.asBytes(&e.OutputHead.len));
    h.update(std.mem.asBytes(&e.OutputTail.len));
    if (delegation) {
        h.update(e.OutputHead);
        h.update(e.OutputTail);
    }
    const exit_v: i64 = e.ExitCode orelse std.math.minInt(i64);
    h.update(std.mem.asBytes(&exit_v));
    if (delegation or e.Text.len <= 512 or live or e.EndedAt.len == 0) {
        h.update(e.Text);
    } else {
        h.update(e.Text[0..256]);
        h.update(e.Text[e.Text.len - 256 ..]);
    }
    return h.final();
}

fn cachedToolMeta(f: *b.Frame, scratch: std.mem.Allocator, e: b.p.Entry, live: bool) !*CachedToolMeta {
    const s = &f.s.timeline;
    const key = entryKey(f.store.active_thread, e);
    const is_sub = e.isSubagentEntry();
    // A persisted child can finish without another tool result in the parent timeline.
    const sig = toolEntrySig(e, live, is_sub) ^ (if (is_sub) s.agent_reports.signature ^ f.store.dirty_sidebar else 0);
    if (s.tool_cache.getPtr(key)) |cached| {
        if (cached.sig == sig) return cached;
    }
    const info = try tools.classifyIn(scratch, e);
    const agent = if (is_sub) try agents.identity(scratch, try agents.conversation(f, scratch, e, live, false), f.s) else null;
    const target = if (agent) |ag| ag.title else info.target;
    const raw_read_path = if (info.category == .read)
        (if (info.read_paths.len > 0) info.read_paths[0] else read_card.stripRangeSuffix(target))
    else
        "";
    var tm = CachedToolMeta{
        .sig = sig,
        .category = info.category,
        .icon = info.icon,
        .verb_en = info.verb_en,
        .verb_zh = info.verb_zh,
        .target = target,
        .site_host = info.site_host,
        .read_path = raw_read_path,
        .read_start_line = info.read_start_line,
        .read_end_line = info.read_end_line,
        .diff_add = info.diff_add,
        .diff_del = info.diff_del,
        .is_plan_update = info.is_plan_update,
        .listing = info.listing,
        .is_subagent = is_sub,
        .agent_closed = if (agent) |ag| ag.closed else false,
        .agent_runtime = if (agent) |ag| ag.runtime else "",
        .agent_model = if (agent) |ag| ag.model else "",
        .agent_status = if (agent) |ag| ag.status else .completed,
    };
    // Repeated changes to the output length invalidate this entry. Keep just
    // the latest strings instead of one allocation per delta until switch.
    try tm.ownText(f.s.allocator);
    errdefer f.s.allocator.free(tm.storage);
    const slot = try s.tool_cache.getOrPut(f.s.allocator, key);
    // A new payload or a completed run refreshes the metadata, not the identity
    // of the visible step. Keep its transition independent of output chunks.
    if (slot.found_existing) {
        tm.motion = slot.value_ptr.motion;
        f.s.allocator.free(slot.value_ptr.storage);
    }
    slot.value_ptr.* = tm;
    return slot.value_ptr;
}

// A closed turn only displays counts. Keep the edit classification across
// switches, without retaining command text, history arenas or UI state.
// Plans and subagents still need the full path even when folded.
fn foldedToolEdit(f: *b.Frame, scratch: std.mem.Allocator, e: b.p.Entry) !?bool {
    // An explicit Shell title owns the invocation. Its output cannot turn
    // it into another operation and need not be hashed or tokenized here.
    const shell = b.app.shell_preview.title_prefix;
    const command = b.same(e.Kind, "tool") and std.mem.startsWith(u8, e.Title, shell);
    if (!command and (e.Text.len > 8192 or e.OutputHead.len + e.OutputTail.len > 8192)) return null;
    var key = b.id("chat.folded.tool");
    key = b.keyId(b.keyId(key, e.Kind), e.Title);
    if (!command) {
        for ([_][]const u8{ e.Text, e.OutputHead, e.OutputTail }) |field| key = b.keyId(key, field);
    }
    const edits = &f.s.timeline.folded_edits;
    if (edits.get(key)) |edit| return edit;
    const edit = if (command) try tools.foldedShellEdit(scratch, e.Title[shell.len..]) else blk: {
        if (e.isSubagentEntry()) return null;
        const info = try tools.classifyIn(scratch, e);
        if (info.is_plan_update) return null;
        break :blk info.category == .edit;
    };
    if (edits.count() >= 4096) edits.clearRetainingCapacity();
    try edits.put(f.s.allocator, key, edit);
    return edit;
}

// A short tail can belong to either a short conversation or a long one.
// Remember only the resting extent, never message data or a previous scroll
// position. A new tail, changed thread or reflow requires a fresh measurement.
const SessionHeights = struct {
    const Saved = struct { key: u64, height: f64 };
    slots: [b.Store.preview_capacity]?Saved = @splat(null),
    next: usize = 0,

    fn keyFor(f: *const b.Frame) ?u64 {
        const s = &f.s.timeline;
        if (f.store.timeline.len == 0 or f.thread.LastActiveAt.len == 0 or !b.same(f.thread.ID, f.store.active_thread)) return null;
        // Thread switches discard these choices. Only the default layout
        // describes the same rows when a partial tail is shown again.
        if (s.expanded.count() != 0 or s.step_choice.count() != 0 or s.turn_folds.count() != 0 or
            s.inspected.count() != 0 or s.plan_expanded.count() != 0 or s.changes_expanded.count() != 0 or
            s.diff_files_expanded.count() != 0 or s.live_collapsed.count() != 0 or s.hooks_expanded.count() != 0)
            return null;
        const last = f.store.timeline[f.store.timeline.len - 1];
        var h = std.hash.Wyhash.init(s.layout_sig);
        h.update(f.thread.ID);
        h.update(std.mem.asBytes(&f.thread.Epoch));
        h.update(std.mem.asBytes(&f.s.auto_fold));
        h.update(std.mem.asBytes(&last.Seq));
        h.update(std.mem.asBytes(&s.top_pad));
        h.update(f.thread.LastActiveAt);
        h.update(last.ID);
        return h.final();
    }

    fn get(self: *const SessionHeights, key: u64) ?f64 {
        for (self.slots) |slot| {
            if (slot != null and slot.?.key == key) return slot.?.height;
        }
        return null;
    }

    fn remember(self: *SessionHeights, key: u64, height: f64) void {
        for (&self.slots) |*slot| {
            if (slot.* != null and slot.*.?.key == key) {
                slot.*.?.height = height;
                return;
            }
        }
        self.slots[self.next] = .{ .key = key, .height = height };
        self.next = (self.next + 1) % self.slots.len;
    }
};

pub const State = struct {
    segments: std.ArrayList(Segment) = .empty,
    // Keep a closing detail mounted until its last visible frame.
    inspected: std.AutoHashMapUnmanaged(u64, b.core.motion.Tween) = .empty,
    // Frame-arena data, consumed by Desktop before dispatching user actions.
    wanted_details: std.ArrayList(b.Store.DetailKey) = .empty,
    /// The person's fold choice per reasoning or tool step: true is open, false is folded.
    /// A step without a choice follows the default in stepOpen.
    step_choice: std.AutoHashMapUnmanaged(u64, bool) = .empty,
    /// Steps that a later item of their live turn followed. They stay superseded after
    /// the turn completes, so a reopened turn shows the same fold state as the run.
    superseded_steps: Set = .empty,
    /// Superseded live steps kept open while the reader is scrolled up, so folding
    /// never shrinks maxScroll() into the viewport or collapses what is in view.
    deferred_folds: Set = .empty,
    show_now: bool = false,
    compacting: bool = false,
    queued_runs: std.ArrayList(usize) = .empty,
    queued_revision: ?u64 = null,
    queue_collapsed: bool = false,
    queue_edit: QueueEdit,
    queue_drag: QueueDrag = .{},
    tail_at: f64 = -10,
    morphs: std.AutoHashMapUnmanaged(u64, TextMorph) = .empty,
    latest: ?usize = null,
    live_agents: AgentSummary = .{},
    latest_subagent: ?usize = null,
    active_turn_start: usize = 0,
    running_task: ?usize = null,
    latest_tool: ?usize = null,
    run_key: ?u64 = null,
    live_turn_key: ?u64 = null,
    layout_sig: u64 = 0,
    observed_start: f64 = 0,
    usage: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    list: b.core.virtual_list.VirtualList,
    streams: std.AutoHashMapUnmanaged(u64, stream.StreamPacer) = .empty,
    reasoning_sources: std.AutoHashMapUnmanaged(u64, struct { sig: u64, bytes: []u8 }) = .empty,
    docs: std.AutoHashMapUnmanaged(u64, Document) = .empty,
    doc_bytes: usize = 0,
    tool_cache: std.AutoHashMapUnmanaged(u64, CachedToolMeta) = .empty,
    folded_edits: std.AutoHashMapUnmanaged(u64, bool) = .empty,
    history_version: u64 = 0,
    live_floor: i64 = 0,
    agent_reports: agents.Reports = .{},
    child_tools: std.AutoHashMapUnmanaged(u64, ToolMotion) = .empty,
    expanded: Set = .empty,
    ask: ask_card.AskState,
    markdown: render.MarkdownState = .{},
    shapes: @import("inline_flow.zig").FrameShapes = .{},
    // Selection hit tests run until input routing for the next frame.
    bubble_layouts: std.ArrayList(b.ui.text.Layout) = .empty,
    plan_expanded: Set = .empty,
    latest_plan: ?usize = null,
    dock_expanded: bool = false,
    dock_drag: ?plans.Drag = null,
    changes_expanded: Set = .empty,
    diff_lists: std.AutoHashMapUnmanaged(u64, b.core.virtual_list.VirtualList) = .empty,
    diff_files_expanded: Set = .empty,
    approvals: std.ArrayList(usize) = .empty,
    async_asks: std.ArrayList(usize) = .empty,
    ask_replies: ask_card.ReplyLinks = .empty,
    dismissed_async_asks: Set = .empty,
    ask_dock_scroll: f32 = 0,
    ask_dock_rect: b.R = .{},
    ask_dock_max_h: f32 = 0,
    navigator: b.chat_navigator.NavState = .{},
    annotations: b.chat_annotations.AnnotationState = .{},
    live_collapsed: Set = .empty,
    hooks_expanded: Set = .empty,
    revision: ?u64 = null,
    thread: ?u64 = null,
    loading_since: ?f64 = null,
    session_heights: SessionHeights = .{},
    first_seq: ?i64 = null,
    history_slot: bool = false,
    top_pad: f32 = 0,
    rows_painted: usize = 0,
    measured_tail: [3]?ReplyMeasure = @splat(null),
    reply_wrap: ?ReplyWrap = null,
    reply_intro: ?ReplyIntro = null,
    reply_finish: ?ReplyFinish = null,
    row_keys: std.ArrayList(u64) = .empty,
    segment_keys_dirty: bool = true,
    row_heights: std.AutoHashMapUnmanaged(u64, f32) = .empty,
    // Same-frame correction for rows after a newly wrapped or expanded entry.
    paint_offset: f32 = 0,
    painted_scroll_y: ?f64 = null,
    scroll_cache_origin: f64 = 0,
    paint_window_ctx: struct {
        top_pad: f32 = 0,
        paint_above: f32 = 0,
        paint_below: f32 = 0,
        full_height: ?f64 = null,
        total: usize = 0,
    } = .{},
    live_row_painted: bool = false,
    suppress_row_hover: bool = false,
    measurements: std.ArrayList(SizeChange) = .empty,
    // Only the latest older page is eligible. An offscreen row has no clock
    // until its first paint, and never keeps the renderer awake on its own.
    history_arrivals: std.AutoHashMapUnmanaged(u64, ?f64) = .empty,
    history_moving: bool = false,
    launch: ?struct {
        origin: b.R,
        fingerprint: u64,
        project: u64,
        thread: ?u64,
        last_seq: ?i64,
        submitted: f64,
        started: ?f64 = null,
        entry: ?u64 = null,
    } = null,
    header_start: f64 = -10,
    known_seeded: bool = false,
    bootstrap_seen: bool = false,
    known_entries: Set = .empty,
    arrival_times: std.AutoHashMapUnmanaged(u64, f64) = .empty,
    tool_arrivals: std.array_hash_map.Auto(u64, ToolArrival) = .empty,
    tool_flips: std.array_hash_map.Auto(u64, ToolFlip) = .empty,
    disclosure_heights: std.AutoHashMapUnmanaged(u64, f32) = .empty,
    reasoning_heights: std.AutoHashMapUnmanaged(u64, struct { height: f32, layout_sig: u64, src_len: usize, width_q: i32 }) = .empty,
    read_cards: read_card.Cache = .{},
    content_version: u64 = 0,
    turn_folds: std.AutoHashMapUnmanaged(u64, TurnFold) = .empty,
    fn showingReplyFooter(s: *const State, g: Segment) bool {
        if (g.activity_footer) return true;
        const finish = s.reply_finish orelse return false;
        return finish.key == g.key and finish.settled == null;
    }

    pub fn isCompletionAnimating(s: *const State, now: f64) bool {
        if (s.reply_finish != null or s.reply_wrap != null or s.reply_intro != null or
            s.turn_folds.count() > 0 or s.tool_arrivals.count() > 0 or s.tool_flips.count() > 0 or s.live_row_painted) return true;
        var it = s.streams.valueIterator();
        while (it.next()) |p| {
            if (p.active(now)) return true;
        }
        return false;
    }

    fn turnFoldProgress(s: *const State, key: u64, want_open: bool) f32 {
        if (s.turn_folds.getPtr(key)) |tf| return tf.progress();
        return if (want_open) 1 else 0;
    }

    fn reasoningHeight(s: *const State, key: u64, full: f32, progress: f32) f32 {
        const fold = s.turn_folds.get(key) orelse return full * progress;
        return @min(full, fold.reasoning_limit orelse full) * progress;
    }
    pub fn init(a: std.mem.Allocator) !State {
        var list = b.core.virtual_list.VirtualList.init(a);
        list.setEstimatedHeight(44);
        list.setStickToBottom(true);
        return .{ .list = list, .ask = .init(a), .queue_edit = try QueueEdit.init(a) };
    }
    // Empty and underfilled pages share one deadline from selection. An
    // arriving page redraws immediately, with a single wake for a slow read.
    fn waitingForHistory(s: *State, c: *b.C) bool {
        const start = s.loading_since orelse c.now;
        s.loading_since = start;
        const delay = start + 0.12 - c.now;
        if (delay <= 0) return false;
        c.scheduleRefresh(delay);
        return true;
    }

    fn prependRows(s: *State, count: usize) !void {
        s.segment_keys_dirty = true;
        // Top padding and the paging control belong to slot zero, even as
        // measured message rows move down to make room for an older page.
        const old_first = if (s.list.itemCount() > 0) @max(0, s.list.rowHeight(0) - s.top_pad) else 0;
        try s.list.prependItems(count);
        if (s.row_keys.items.len > 0) {
            const old_len = s.row_keys.items.len;
            try s.row_keys.resize(s.list.allocator, old_len + count);
            @memmove(s.row_keys.items[count..], s.row_keys.items[0..old_len]);
            @memset(s.row_keys.items[0..count], 0);
        }
        if (s.list.itemCount() > count) {
            s.list.updateItemHeight(count, if (s.history_slot) s.list.estimated_height else old_first);
            if (s.history_slot) s.list.updateItemHeight(0, old_first);
        }
        s.top_pad = 0;
    }
    fn resetHistoryRows(s: *State, a: std.mem.Allocator) void {
        // A long thread can leave several MiB in these parallel tables. Keep
        // the common short-thread path allocation-free across switches.
        const retain_rows = 2048;
        const large = s.segments.capacity > retain_rows or s.row_keys.capacity > retain_rows or
            s.navigator.markers.capacity > retain_rows or s.known_entries.capacity() > 4 * retain_rows;
        s.list.clear(retain_rows);
        inline for (.{
            &s.segments,          &s.row_keys,         &s.row_heights,
            &s.navigator.markers, &s.navigator.loaded, &s.known_entries,
            &s.history_arrivals,  &s.arrival_times,    &s.disclosure_heights,
            &s.reasoning_heights, &s.step_choice,      &s.superseded_steps,
            &s.deferred_folds,    &s.usage,            &s.turn_folds,
            &s.tool_arrivals,     &s.tool_flips,       &s.agent_reports.sources,
            &s.expanded,          &s.inspected,        &s.ask_replies,
            &s.changes_expanded,  &s.plan_expanded,    &s.diff_files_expanded,
            &s.live_collapsed,    &s.hooks_expanded,
        }) |table| {
            if (large) table.clearAndFree(a) else table.clearRetainingCapacity();
        }
    }
    fn clearDiffLists(s: *State) void {
        var it = s.diff_lists.valueIterator();
        while (it.next()) |list| list.deinit();
        s.diff_lists.clearRetainingCapacity();
    }
    fn releaseBubbleLayouts(s: *State) void {
        for (s.bubble_layouts.items) |*layout| layout.deinit();
        s.bubble_layouts.clearRetainingCapacity();
    }
    fn clearStreams(s: *State, a: std.mem.Allocator) void {
        var morphs = s.morphs.valueIterator();
        while (morphs.next()) |m| {
            a.free(m.current);
            if (m.previous) |prev| a.free(prev);
        }
        s.morphs.clearRetainingCapacity();
        s.streams.clearRetainingCapacity();
        var it = s.reasoning_sources.valueIterator();
        while (it.next()) |source| a.free(source.bytes);
        s.reasoning_sources.clearRetainingCapacity();
    }
    pub fn finishAsyncAnswer(s: *State, thread_id: []const u8, reply: b.p.QuestionReply, ok: bool) void {
        const event = b.p.Entry{ .ID = reply.QuestionID, .Seq = reply.QuestionSeq };
        s.ask.finishAnswer(thread_id, ask_card.asyncDraftId(event), ok);
        if (!ok) {
            _ = s.dismissed_async_asks.remove(asyncDismissKey(thread_id, event));
            s.revision = null;
        }
    }

    pub fn trimDocuments(s: *State, a: std.mem.Allocator, serial: u64, budget: usize) void {
        // A count alone lets hundreds of multi-megabyte responses survive a
        // scroll. Current-frame documents may still be used by selection.
        while (s.docs.count() > 256 or s.doc_bytes > budget) {
            var oldest_key: ?u64 = null;
            var oldest_serial: u64 = std.math.maxInt(u64);
            var it = s.docs.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.touched != serial and kv.value_ptr.touched < oldest_serial) {
                    oldest_serial = kv.value_ptr.touched;
                    oldest_key = kv.key_ptr.*;
                }
            }
            const victim = oldest_key orelse break;
            var gone = s.docs.fetchRemove(victim).?;
            s.doc_bytes -= gone.value.retainedBytes();
            gone.value.deinit();
            if (s.reasoning_sources.fetchRemove(victim)) |source| a.free(source.value.bytes);
        }
    }
    // Invalidation or replacement of the selected prefix must also prune
    // cached controls and heights belonging to the previous history.
    fn pruneHistoryCaches(s: *State, f: *b.Frame, raw_keys: []const u64) !void {
        const version = if (f.store.history_cache != null) f.store.history_version +| 1 else 0;
        const advanced = s.live_floor > 0 and f.store.oldest_seq > s.live_floor;
        s.live_floor = f.store.oldest_seq;
        if (s.history_version == version and !advanced) return;
        if (s.history_version != 0 or advanced) {
            const tmp = f.c.temp();
            var keep: Set = .empty;
            for (f.store.timeline) |e| {
                const key = entryKey(f.store.active_thread, e);
                try keep.put(tmp, key, {});
                if (isFoldableWorkRow(e)) try keep.put(tmp, toolStepKey(f, e), {});
            }
            for (s.segments.items) |seg| try keep.put(tmp, seg.key, {});
            for (raw_keys) |key| try keep.put(tmp, key, {});
            var stale: std.ArrayList(u64) = .empty;
            inline for (.{ &s.known_entries, &s.row_heights, &s.disclosure_heights, &s.superseded_steps, &s.deferred_folds, &s.tool_cache }) |cache| {
                stale.clearRetainingCapacity();
                var keys = cache.keyIterator();
                while (keys.next()) |key| {
                    if (!keep.contains(key.*)) try stale.append(tmp, key.*);
                }
                for (stale.items) |key| {
                    if (comptime @TypeOf(cache) == @TypeOf(&s.tool_cache)) {
                        // Only remove primary timeline steps. Drawer
                        // inspections use a separate key space.
                        const step = w.childId(key, b.id("trace.step"));
                        _ = s.inspected.remove(step);
                        _ = s.inspected.remove(b.keyId(step, "tool.calls"));
                        var tm = cache.fetchRemove(key).?.value;
                        f.s.allocator.free(tm.storage);
                        tm.motion.deinit(f.s.allocator);
                    } else _ = cache.remove(key);
                }
            }
        }
        s.history_version = version;
    }
    fn clearToolCache(s: *State, a: std.mem.Allocator) void {
        s.history_version = 0;
        s.live_floor = 0;
        var tools_it = s.tool_cache.valueIterator();
        while (tools_it.next()) |tm| {
            a.free(tm.storage);
            tm.motion.deinit(a);
        }
        var child_it = s.child_tools.valueIterator();
        while (child_it.next()) |motion| motion.deinit(a);
        s.tool_cache.clearAndFree(a);
        s.child_tools.clearAndFree(a);
    }
    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        s.clearStreams(a);
        s.morphs.deinit(a);
        s.streams.deinit(a);
        s.reasoning_sources.deinit(a);
        var iter = s.docs.valueIterator();
        while (iter.next()) |d| d.deinit();
        s.docs.deinit(a);
        s.clearToolCache(a);
        s.folded_edits.deinit(a);
        s.agent_reports.sources.deinit(a);
        s.segments.deinit(a);
        s.inspected.deinit(a);
        s.step_choice.deinit(a);
        s.superseded_steps.deinit(a);
        s.deferred_folds.deinit(a);
        s.usage.deinit(a);
        s.list.deinit();
        s.ask.deinit();
        s.markdown.deinit(a);
        s.shapes.deinit(a);
        s.releaseBubbleLayouts();
        s.bubble_layouts.deinit(a);
        s.clearDiffLists();
        s.diff_lists.deinit(a);
        s.navigator.deinit(a);
        s.annotations.deinit(a);
        inline for (.{ "plan_expanded", "changes_expanded", "diff_files_expanded", "live_collapsed", "hooks_expanded", "known_entries" }) |name| @field(s, name).deinit(a);
        s.expanded.deinit(a);
        s.approvals.deinit(a);
        s.async_asks.deinit(a);
        s.ask_replies.deinit(a);
        s.dismissed_async_asks.deinit(a);
        s.queued_runs.deinit(a);
        s.queue_edit.deinit(a);
        s.measurements.deinit(a);
        s.row_keys.deinit(a);
        s.row_heights.deinit(a);
        s.history_arrivals.deinit(a);
        s.arrival_times.deinit(a);
        s.tool_arrivals.deinit(a);
        s.tool_flips.deinit(a);
        s.disclosure_heights.deinit(a);
        s.reasoning_heights.deinit(a);
        s.read_cards.deinit(a);
        s.turn_folds.deinit(a);
    }
};
pub fn entryKey(thread: []const u8, e: b.p.Entry) u64 {
    const parent = b.keyId(b.id("timeline.entry"), thread);
    return if (e.ID.len > 0) b.keyId(parent, e.ID) else b.keyId(parent, std.mem.asBytes(&e.Seq));
}
fn document(f: *b.Frame, key: u64, text: []const u8) !*const md.Document {
    return cachedDocument(f, key, text, false);
}

// Only complete, large messages warrant a frame-local view. Keep incremental
// parsing and the exact previous prefix available during a streamed edit.
fn cachedDocument(f: *b.Frame, key: u64, text: []const u8, settled: bool) !*const md.Document {
    const a = f.s.allocator;
    const s = &f.s.timeline;
    const slot = try s.docs.getOrPut(a, key);
    if (!slot.found_existing) slot.value_ptr.* = .{ .content = .{ .owned = .init(a) } };
    const cached = slot.value_ptr;
    cached.touched = f.c.serial;
    const revision = f.store.dirty_chat;
    const indexed = settled and text.len >= 64 << 10 and key != s.markdown.streaming_key;
    if (cached.revision == revision) switch (cached.content) {
        .index => |*index| if (indexed and index.len == text.len) return index.view(f.c.temp(), text),
        .owned => |*doc| if (!indexed and doc.source.len == text.len) return doc,
    };

    s.doc_bytes -= cached.retainedBytes();
    defer s.doc_bytes += cached.retainedBytes();
    if (indexed) {
        switch (cached.content) {
            .index => |*index| if (!index.matches(text)) {
                const next = try md.StaticIndex.init(a, text);
                index.deinit();
                index.* = next;
            },
            .owned => |*doc| {
                if (doc.source.len != 0 and std.mem.startsWith(u8, text, doc.source)) {
                    try cached.extendOwned(text);
                    const next = md.StaticIndex.take(doc);
                    cached.content = .{ .index = next };
                } else {
                    const next = try md.StaticIndex.init(a, text);
                    doc.deinit();
                    cached.content = .{ .index = next };
                }
            },
        }
        cached.revision = revision;
        return cached.content.index.view(f.c.temp(), text);
    }
    if (cached.content == .owned and std.mem.startsWith(u8, text, cached.content.owned.source)) {
        try cached.extendOwned(text);
    } else {
        const next = try md.parse(a, text);
        cached.deinit();
        cached.content = .{ .owned = next };
    }
    if (key != s.markdown.streaming_key) cached.content.owned.releaseScratch();
    cached.revision = revision;
    return &cached.content.owned;
}
const BubbleText = struct {
    layout: b.ui.text.Layout,
    scale: f32,
    proj: w.TokenProjection = .{},

    fn hit(ctx: ?*const anyopaque, block: *const b.ui.selection.Block, p: [2]f32) usize {
        const self: *const BubbleText = @ptrCast(@alignCast(ctx.?));
        const line_index: usize = @intFromFloat(std.math.clamp(@floor((p[1] - block.rect.y) * self.scale / self.layout.line_height), 0, b.num(self.layout.lines.items.len - 1)));
        const px_x = (p[0] - block.rect.x) * self.scale;
        const disp = self.layout.caretIndexForX(line_index, px_x);
        return if (!self.proj.isEmpty()) self.proj.dispToRawAt(self.layout, line_index, px_x, disp) else disp;
    }

    fn rects(ctx: ?*const anyopaque, a: std.mem.Allocator, block: *const b.ui.selection.Block, range: [2]usize) std.mem.Allocator.Error![]const b.ui.selection.Rect {
        const self: *const BubbleText = @ptrCast(@alignCast(ctx.?));
        const r0 = if (!self.proj.isEmpty()) self.proj.rawToDisp(range[0]) else range[0];
        const r1 = if (!self.proj.isEmpty()) self.proj.rawToDisp(range[1]) else range[1];
        const areas = try self.layout.selectionRects(a, r0, r1);
        defer a.free(areas);
        const result = try a.alloc(b.ui.selection.Rect, areas.len);
        for (areas, result) |q, *r| r.* = .{ .x = block.rect.x + q[0] / self.scale, .y = block.rect.y + q[1] / self.scale, .w = q[2] / self.scale, .h = q[3] / self.scale };
        return result;
    }
};

pub fn recordLaunch(f: *b.Frame, input: b.R, text: []const u8) void {
    const rows = f.store.timeline;
    f.s.timeline.launch = .{ .origin = input, .fingerprint = b.keyId(0, tools.trim(text)), .project = b.keyId(0, f.project.ID), .thread = if (f.thread.ID.len > 0) b.keyId(0, f.thread.ID) else null, .last_seq = if (rows.len > 0) rows[rows.len - 1].Seq else null, .submitted = f.c.now };
}

fn paintLaunch(f: *b.Frame, key: u64, e: b.p.Entry, bubble: b.R, first: usize, clip: usize) bool {
    const c = f.c;
    const launch = if (f.s.timeline.launch) |*l| l else return false;
    if (c.paused() or c.instant_transition or c.scheduler.reduce_motion or (launch.started == null and c.now - launch.submitted > 1.5)) {
        f.s.timeline.launch = null;
        return false;
    }
    if (launch.entry) |id| {
        if (key != id) return false;
    } else {
        const is_new = launch.last_seq == null or e.Seq > launch.last_seq.? or f.s.timeline.arrival_times.contains(key);
        if (launch.project != b.keyId(0, f.project.ID) or (launch.thread != null and launch.thread.? != b.keyId(0, f.thread.ID)) or
            !is_new or launch.fingerprint != b.keyId(0, tools.trim(e.Text))) return false;
        launch.entry = key;
        launch.started = c.now;
    }
    _ = f.s.timeline.arrival_times.remove(key);
    const age = c.now - launch.started.?;
    const media = if (e.Attachments) |files| files.len != 0 else false;
    const pose = bubbleLaunchPose(age, media, launch.origin, bubble.bottom()) orelse {
        f.s.timeline.launch = null;
        return false;
    };
    c.scene.applyPoseAndOpacity(first, clip, 0, pose.offset * c.scale, pose.scale, pose.scale, (bubble.x + bubble.w * 0.92) * c.scale, bubble.bottom() * c.scale, pose.opacity);
    f.s.timeline.live_row_painted = true;
    if (!c.paused()) c.animate();
    return true;
}

const BotPopPose = struct {
    dy: f32,
    scale: f32,
    opacity: f32,
};

fn botIncomingPose(age: f64, bubble_h: f32) ?BotPopPose {
    const duration: f64 = 0.32;
    if (age >= duration) return null;
    const u = std.math.clamp(age / duration, 0, 1);
    const fade: f32 = @floatCast(b.core.motion.Easing.sample(.easeOut, @min(1, age / 0.14)));
    const glide: f32 = @floatCast(b.core.motion.cubicBezier(0.22, 1.0, 0.36, 1.0).sample(u));
    const min_scale: f32 = if (bubble_h <= 64) 0.76 else if (bubble_h <= 160) 0.84 else 0.89;
    const spring_y1: f64 = if (bubble_h <= 64) 1.16 else if (bubble_h <= 160) 1.08 else 1.03;
    const spring: f32 = @floatCast(b.core.motion.cubicBezier(0.20, spring_y1, 0.34, 1.0).sample(u));
    return .{
        .dy = 18.0 * (1.0 - glide),
        .scale = min_scale + (1.0 - min_scale) * spring,
        .opacity = 0.08 + 0.92 * fade,
    };
}

fn botTypingPopPose(raw: f64) BotPopPose {
    const u = std.math.clamp(raw, 0, 1);
    const fade: f32 = @floatCast(b.core.motion.Easing.sample(.easeOut, @min(1, u / 0.45)));
    const glide: f32 = @floatCast(b.core.motion.Easing.sample(.easeOutCubic, u));
    const spring: f32 = @floatCast(b.core.motion.cubicBezier(0.22, 1.18, 0.36, 1.0).sample(u));
    return .{
        .dy = 10.0 * (1.0 - glide),
        .scale = 0.62 + 0.38 * spring,
        .opacity = fade,
    };
}

fn paintBotBubbleArrival(f: *b.Frame, key: u64, bubble: b.R, outgoing: bool, first: usize, clip: usize) void {
    const c = f.c;
    const s = &f.s.timeline;
    const started = s.arrival_times.get(key) orelse return;
    if (c.paused() or c.instant_transition or c.scheduler.reduce_motion or !motionAllowed(f)) {
        _ = s.arrival_times.remove(key);
        return;
    }
    const pose = botIncomingPose(@max(0, c.now - started), bubble.h) orelse {
        _ = s.arrival_times.remove(key);
        return;
    };
    const pivot_x = if (outgoing) bubble.right() else bubble.x;
    c.scene.applyPoseAndOpacity(first, clip, 0, pose.dy * c.scale, pose.scale, pose.scale, pivot_x * c.scale, bubble.bottom() * c.scale, pose.opacity);
    s.live_row_painted = true;
    c.animate();
}

fn paintQueuedLaunch(f: *b.Frame, key: u64, run: b.p.Run, bubble: b.R, first: usize, clip: usize) void {
    const c = f.c;
    const launch = if (f.s.timeline.launch) |*l| l else return;
    if (c.paused() or c.instant_transition or c.scheduler.reduce_motion or (launch.started == null and c.now - launch.submitted > 1.5)) {
        f.s.timeline.launch = null;
        return;
    }
    if (launch.entry) |id| {
        if (key != id) return;
    } else {
        if (launch.project != b.keyId(0, f.project.ID) or (launch.thread != null and launch.thread.? != b.keyId(0, f.thread.ID)) or
            launch.fingerprint != b.keyId(0, tools.trim(run.Input))) return;
        launch.entry = key;
        launch.started = c.now;
    }
    const age = c.now - launch.started.?;
    const media = if (run.Attachments) |files| files.len != 0 else false;
    const pose = bubbleLaunchPose(age, media, launch.origin, bubble.bottom()) orelse {
        f.s.timeline.launch = null;
        return;
    };
    c.scene.applyPoseAndOpacity(first, clip, 0, pose.offset * c.scale, pose.scale, pose.scale, (bubble.x + bubble.w * 0.92) * c.scale, bubble.bottom() * c.scale, pose.opacity);
    if (!c.paused()) c.animate();
}

fn bubbleLaunchPose(age: f64, media: bool, origin: b.R, target_bottom: f32) ?struct { offset: f32, scale: f32, opacity: f32 } {
    const duration: f64 = 0.36;
    if (age >= duration) {
        return null;
    }
    const u = std.math.clamp(age / duration, 0, 1);
    const fade: f32 = @floatCast(b.core.motion.Easing.sample(.easeOut, @min(1, age / @as(f64, if (media) 0.14 else 0.11))));
    const travel: f32 = @floatCast((if (media) b.core.motion.cubicBezier(0.20, 0.96, 0.28, 1) else b.core.motion.cubicBezier(0.22, 1, 0.36, 1)).sample(u));
    const scale: f32 = @floatCast(0.94 + 0.06 * b.core.motion.cubicBezier(0.16, 1, 0.30, 1).sample(u));
    const dy = if (origin.w > 4 and origin.h > 4) @max(54, origin.y + @min(16, origin.h * 0.28) - target_bottom) else @as(f32, if (media) 48 else 56);
    return .{ .offset = dy * (1 - travel), .scale = scale, .opacity = 0.18 + 0.82 * fade };
}

test "send launch starts at measured composer, fades by media type and settles at 360ms" {
    const input = rect(200, 500, 290, 32);
    const start = bubbleLaunchPose(0, false, input, 437).?;
    try std.testing.expectApproxEqAbs(@as(f32, 71.96), start.offset, 0.01);
    try std.testing.expectEqual(@as(f32, 0.94), start.scale);
    try std.testing.expectEqual(@as(f32, 1), bubbleLaunchPose(0.11, false, input, 437).?.opacity);
    try std.testing.expect(bubbleLaunchPose(0.11, true, input, 437).?.opacity < 1);
    try std.testing.expect(bubbleLaunchPose(0.36, false, input, 437) == null);
}

fn sentBubbleShadow(c: *b.C, bubble: b.R, radii: [4]f32) !void {
    if (b.ui.theme.system_high_contrast or bubble.isEmpty()) return;
    const q = c.pixels(bubble);
    const ink = if (c.palette.dark) b.ui.theme.rgba(0, 0, 0, 0.32) else b.ui.theme.rgba(15, 23, 42, 0.10);
    var shadow = q;
    shadow[1] += 3 * c.scale;
    try c.scene.shadow(shadow, radii[0] * c.scale, ink, 4 * c.scale, q, false);
    // Cut out the unshifted silhouette, including the tighter corner on the sending side.
    const item = &c.scene.items.items[c.scene.items.items.len - 1].i;
    for (radii, 0..) |radius, i| item.radii[i] = @min(radius, bubble.w / 2, bubble.h / 2) * c.scale;
    item.inner = item.radii;
}

test "sent shadows follow the bubble outline without tinting the glass or incoming messages" {
    const t = std.testing;
    const theme = b.ui.theme;
    const prior = theme.system_high_contrast;
    defer theme.system_high_contrast = prior;
    theme.system_high_contrast = false;
    const c = try b.C.init(t.allocator, null);
    defer c.deinit();
    try c.beginFrame(640, 320, 2, 1);
    const bubble = rect(32, 24, 210, 48);
    for ([_]bool{ false, true }) |dark| {
        c.palette = theme.palette(.spring_missive, dark);
        const start = c.scene.items.items.len;
        try bubbleMaterial(c, bubble, 14, 6);
        const items = c.scene.items.items[start..];
        try t.expectEqual(8, items[0].classes);
        const shadow = items[0].i;
        try t.expect(shadow.rect[1] > shadow.uv[1] and shadow.color[3] > 0);
        try t.expectEqual(c.pixels(bubble), shadow.uv);
        try t.expectEqual(items[1].i.radii, shadow.radii);
        try t.expectEqual([4]f32{ 28, 28, 12, 28 }, shadow.inner);
    }
    const start = c.scene.items.items.len;
    try paintImessageBubble(c, bubble, .{}, false, c.palette.surface, false);
    theme.system_high_contrast = true;
    try bubbleMaterial(c, bubble, 14, 6);
    for (c.scene.items.items[start..]) |item| try t.expect(item.classes != 8);
}

fn bubbleMaterial(c: *b.C, bubble: b.R, radius: f32, tail: f32) !void {
    const p = c.palette;
    const q = c.pixels(bubble);
    const rad = radius * c.scale;
    try sentBubbleShadow(c, bubble, .{ radius, radius, tail, radius });
    const first = c.scene.items.items.len;
    if (p.glass_level <= 0.005 or !nebulaPalette(p)) {
        try c.border(bubble, radius, p.message_surface, p.message_border, 1);
    } else {
        const t = b.ui.theme;
        const mono = p.preset == .graphite;
        const spring = p.preset == .spring_missive;
        const colors: [3]w.Color = switch (p.preset) {
            .graphite => if (p.dark)
                .{ t.rgba(255, 255, 255, 0.095), @splat(0), t.rgba(255, 255, 255, 0.055) }
            else
                .{ t.rgba(255, 255, 255, 0.72), @splat(0), t.rgba(236, 241, 244, 0.56) },
            .spring_missive => if (p.dark)
                .{ t.rgba(46, 152, 140, 0.20), @splat(0), t.rgba(203, 178, 125, 0.12) }
            else
                .{ t.rgba(244, 254, 250, 0.82), t.rgba(228, 247, 241, 0.68), t.rgba(252, 246, 234, 0.64) },
            .nebula => if (p.dark)
                .{ t.rgba(139, 92, 246, 0.22), @splat(0), t.rgba(56, 189, 248, 0.13) }
            else
                .{ t.rgba(248, 246, 255, 0.84), t.rgba(234, 230, 254, 0.68), t.rgba(228, 244, 254, 0.62) },
            .velvet_eclipse => if (p.dark)
                .{ t.rgba(154, 46, 75, 0.24), @splat(0), t.rgba(207, 160, 106, 0.15) }
            else
                .{ t.rgba(253, 246, 244, 0.84), t.rgba(246, 230, 235, 0.70), t.rgba(250, 238, 224, 0.66) },
            .glacier_violet => if (p.dark)
                .{ t.rgba(124, 110, 184, 0.24), @splat(0), t.rgba(59, 93, 150, 0.16) }
            else
                .{ t.rgba(246, 248, 255, 0.86), t.rgba(233, 232, 251, 0.70), t.rgba(226, 236, 250, 0.66) },
            .wonder_horizon => if (p.dark)
                .{ t.rgba(198, 74, 158, 0.24), @splat(0), t.rgba(215, 183, 166, 0.14) }
            else
                .{ t.rgba(253, 246, 250, 0.84), t.rgba(246, 229, 241, 0.70), t.rgba(248, 236, 230, 0.66) },
            .aurora_slate => if (p.dark)
                .{ t.rgba(43, 139, 132, 0.24), @splat(0), t.rgba(59, 122, 168, 0.16) }
            else
                .{ t.rgba(244, 252, 253, 0.86), t.rgba(225, 244, 244, 0.70), t.rgba(226, 238, 250, 0.66) },
        };
        const angle = @as(f32, if (mono) 138 else 136) * std.math.pi / 180;
        const ux = @sin(angle);
        const uy = -@cos(angle);
        const half = (@abs(ux) * q[2] + @abs(uy) * q[3]) / 2;
        const cx = q[0] + q[2] / 2;
        const cy = q[1] + q[3] / 2;
        var stops = [_]b.ui.scene.Stop{ .{ .at = 0, .color = colors[0] }, .{ .at = 0.56, .color = colors[1] }, .{ .at = 1, .color = colors[2] } };
        const n: usize = if (colors[1][3] == 0) 2 else 3;
        if (n == 2) stops[1] = stops[2];
        try c.scene.linearOklab(q, rad, .{ cx - ux * half, cy - uy * half, cx + ux * half, cy + uy * half }, stops[0..n]);
        const rim = if (p.dark) (if (mono) t.rgba(255, 255, 255, 0.15) else if (spring) t.rgba(218, 248, 242, 0.19) else t.rgba(232, 226, 255, 0.19)) else t.rgba(255, 255, 255, if (mono) 0.86 else 0.88);
        try c.border(bubble, radius, @splat(0), t.fade(rim, 0.68), 1 / c.scale);
    }
    const tail_px = @min(tail, bubble.h / 2, bubble.w / 2) * c.scale;
    for (c.scene.items.items[first..]) |*item| item.i.radii[2] = tail_px;
    if (c.scene.items.items.len > first) c.scene.items.items[c.scene.items.items.len - 1].i.inner[2] = @max(0, tail_px - c.scale);
}

pub fn botError(f: *b.Frame, code: []const u8) []const u8 {
    const s = f.s;
    if (b.same(code, "Declined")) return s.tr("Change declined. The file was left untouched.", "已拒绝这次修改，文件保持原样。");
    if (b.same(code, "Canceled")) return s.tr("Stopped.", "已停止。");
    if (b.same(code, "Forbidden")) return s.tr("That request is outside my project scope.", "这项操作超出了我能访问的项目范围。");
    if (b.same(code, "BotInterrupted")) return s.tr("Work was interrupted. Check activity before retrying.", "任务已中断，重试前请先查看动态。");
    if (b.same(code, "BotModelChanged") or b.same(code, "BotUnauthorized") or b.same(code, "ModelUnavailable") or
        b.same(code, "BotModelRequired") or b.same(code, "OAuthNotSignedIn") or b.same(code, "CodexOAuthNotSignedIn") or b.same(code, "MissingProviderKey"))
        return s.tr("Check the model and authorization in Bot settings.", "请检查 Bot 设置中的模型和授权。");
    if (b.same(code, "BotProjectRemoved")) return s.tr("Select an available project in Bot settings.", "请在 Bot 设置里重新选择项目。");
    return std.fmt.allocPrint(f.c.temp(), "{s} · {s}", .{ s.tr("Could not finish the request", "请求未完成"), code }) catch code;
}

const imessage_padx: f32 = 13;
const imessage_pady: f32 = 6.5;
const imessage_radius: f32 = 16;
const imessage_stack_radius: f32 = 5.5;
const imessage_tail_inset: f32 = 6;
const imessage_tail_size: f32 = 17;
const imessage_line_ratio: f32 = 1.38;
const bot_typing_height: f32 = 38;

fn imessageMinBubbleWidth(font: f32) f32 {
    // Keep even 1-2 character messages (e.g. "hi", "嗯") clearly oblong like iMessage, never circular.
    const single_line_h = font * imessage_line_ratio + 2 * imessage_pady;
    return @max(52, single_line_h * 1.56);
}

const BotSpeaker = enum { none, user, bot };

fn botSpeaker(e: b.p.Entry) BotSpeaker {
    if (inputEntry(e)) {
        if (b.same(e.Status, "scheduled") or b.same(e.Status, "triggered")) return .none;
        return .user;
    }
    return .bot;
}

fn botHasTimestampBreak(timeline: []const b.p.Entry, seg_start: usize) bool {
    if (seg_start >= timeline.len) return false;
    const e = timeline[seg_start];
    if (botSpeaker(e) != .user) return false;
    const now = timestamp(e.StartedAt);
    const previous = if (seg_start == 0) null else timestamp(timeline[seg_start - 1].StartedAt);
    return now != null and (previous == null or now.? - previous.? >= 15 * 60 * 1_000_000);
}

const BotCluster = struct {
    prev_same: bool = false,
    next_same: bool = false,

    fn hasTail(self: BotCluster) bool {
        return !self.next_same;
    }

    fn radii(self: BotCluster, outgoing: bool, w_dip: f32, h_dip: f32) [4]f32 {
        // Cap outer radius below 0.48 * height so compact bubbles stay sleek capsules and never collapse into circles.
        const max_r = @min(imessage_radius, h_dip * 0.47, w_dip * 0.36);
        const stack_r = @min(imessage_stack_radius, max_r);
        return if (outgoing)
            .{ max_r, if (self.prev_same) stack_r else max_r, if (self.next_same) stack_r else max_r, max_r }
        else
            .{ if (self.prev_same) stack_r else max_r, max_r, max_r, if (self.next_same) stack_r else max_r };
    }
};

fn botClusterFor(f: *const b.Frame, seg_idx: usize) BotCluster {
    const segs = f.s.timeline.segments.items;
    const timeline = f.store.timeline;
    if (seg_idx >= segs.len or segs[seg_idx].start >= timeline.len) return .{};
    const cur_start = segs[seg_idx].start;
    const cur_kind = botSpeaker(timeline[cur_start]);
    if (cur_kind == .none) return .{};
    const prev_same = seg_idx > 0 and
        segs[seg_idx - 1].start < timeline.len and
        botSpeaker(timeline[segs[seg_idx - 1].start]) == cur_kind and
        !botHasTimestampBreak(timeline, cur_start);
    const next_same = seg_idx + 1 < segs.len and
        segs[seg_idx + 1].start < timeline.len and
        botSpeaker(timeline[segs[seg_idx + 1].start]) == cur_kind and
        !botHasTimestampBreak(timeline, segs[seg_idx + 1].start);
    return .{ .prev_same = prev_same, .next_same = next_same };
}

fn botIncomingFill(p: b.ui.theme.Palette, failed: bool) w.Color {
    var fill = b.ui.theme.mix(p.panel_opaque, p.text, if (p.dark) 0.135 else 0.082);
    if (failed) fill = b.ui.theme.mix(fill, p.danger, if (p.dark) 0.18 else 0.10);
    fill[3] = 1;
    return fill;
}

fn paintImessageBubble(c: *b.C, bubble: b.R, cluster: BotCluster, outgoing: bool, fill: w.Color, high_contrast: bool) !void {
    const sc = c.scale;
    const r = cluster.radii(outgoing, bubble.w, bubble.h);
    const max_r = @max(@max(r[0], r[1]), @max(r[2], r[3]));
    if (outgoing) try sentBubbleShadow(c, bubble, r);
    const first = c.scene.items.items.len;
    if (high_contrast) {
        try c.border(bubble, max_r, fill, c.palette.border, 1);
    } else {
        try c.box(bubble, max_r, fill);
    }
    if (c.scene.items.items.len > first) {
        const it = &c.scene.items.items[c.scene.items.items.len - 1];
        for (0..4) |j| {
            const px = r[j] * sc;
            it.i.radii[j] = px;
            if (high_contrast) it.i.inner[j] = @max(0, px - sc);
        }
    }
    if (cluster.hasTail()) {
        const ts = @min(imessage_tail_size, bubble.h * 0.54);
        const out_ext = ts * (6.0 / 18.0);
        const tail_r = if (outgoing)
            rect(bubble.right() - (ts - out_ext), bubble.bottom() - ts, ts, ts)
        else
            rect(bubble.x - out_ext, bubble.bottom() - ts, ts, ts);
        try c.bubbleTail(tail_r, outgoing, fill);
    }
}

fn botUserBubble(f: *b.Frame, key: u64, area: b.R, cap: f32, entry: b.p.Entry, cluster: BotCluster, draw: bool) !f32 {
    const c = f.c;
    const p = c.palette;
    const bytes = tools.trim(entry.Text);
    const font = f.s.chat_font_size;
    const max_w = @max(imessageMinBubbleWidth(font), @min(cap, area.w - 2 * imessage_tail_inset));
    const available = @max(1, max_w - 2 * imessage_padx);
    if (!draw) {
        var text_h: f32 = font * imessage_line_ratio;
        if (bytes.len > 0) {
            var lay_ref = try c.text.layoutLinesReadOnly(c.temp(), bytes, .{ .px = font * c.scale }, available * c.scale, .word, false);
            defer lay_ref.deinit();
            const lay = lay_ref.get();
            text_h = @max(1, b.num(lay.lines.items.len)) * (font * imessage_line_ratio);
        }
        return text_h + 2 * imessage_pady;
    }

    const data = try c.temp().create(BubbleText);
    try f.s.timeline.bubble_layouts.ensureUnusedCapacity(f.s.allocator, 1);
    var pl = try w.layoutProjectedTokens(c, f.s.allocator, bytes, &.{}, .{ .px = font }, available * c.scale, .word);
    pl.layout.line_height = font * imessage_line_ratio * c.scale;
    data.* = .{ .layout = pl.layout, .scale = c.scale, .proj = pl.proj };
    f.s.timeline.bubble_layouts.appendAssumeCapacity(data.layout);

    const line_count = @max(@as(usize, 1), data.layout.lines.items.len);
    const text_h = b.num(line_count) * data.layout.line_height / c.scale;
    const natural_w = if (bytes.len > 0) data.layout.metrics.width / c.scale else 0;
    const min_w = imessageMinBubbleWidth(font);
    const width = @min(max_w, @max(min_w, natural_w + 2 * imessage_padx));
    const bubble_h = text_h + 2 * imessage_pady;
    const bubble = rect(area.right() - imessage_tail_inset - width, area.y, width, bubble_h);

    const first = c.scene.items.items.len;
    const clip = c.scene.clips.items.len;
    const fill = b.bot.color(c, f.s.bots, f.s.bots.state.bot_id);
    try paintImessageBubble(c, bubble, cluster, true, fill, b.ui.theme.system_high_contrast);

    if (bytes.len > 0) {
        // Center very short single-line text ("hi", "嗯") horizontally and balance line leading vertically like iMessage.
        const inner_w = @max(1, width - 2 * imessage_padx);
        const center_pad: f32 = if (line_count == 1 and natural_w < inner_w) (inner_w - natural_w) * 0.5 else 0;
        const glyph_h = (data.layout.metrics.ascent + data.layout.metrics.descent) / c.scale;
        const lead_offset = @max(0, (data.layout.line_height / c.scale - glyph_h) * 0.5);
        const body = rect(bubble.x + imessage_padx + center_pad, bubble.y + imessage_pady + lead_offset, @max(1, inner_w - center_pad), text_h);
        const id = b.keyId(key, "bubble.text");
        try c.registerSelectable(id, body, bytes, .{ .ctx = data, .hit = BubbleText.hit, .rects = BubbleText.rects });
        try c.paintSelectionFor(id, b.ui.theme.withAlpha(b.ui.theme.hex(0xffffff), 0.28));
        try data.layout.emitGlyphs(c.scene, body.x * c.scale, body.y * c.scale, b.ui.theme.hex(0xffffff));
    }
    if (!paintLaunch(f, key, entry, bubble, first, clip)) {
        paintBotBubbleArrival(f, key, bubble, true, first, clip);
    }
    if (bytes.len == 0) return bubble.h;

    const copy_id = w.childId(key, b.id("user.copy"));
    const copy_y = bubble.y + @max((bubble.h - 26) * 0.5, bubble.h - 28);
    const copy_r = rect(bubble.x - 30, copy_y, 26, 26);
    const hover_zone = rect(copy_r.x - 4, bubble.y - 2, (bubble.right() + imessage_tail_inset) - copy_r.x + 8, bubble.h + 4);
    const copy = try c.control(copy_id, copy_r, true);
    if (copy.clicked) try f.emit(.{ .copy_text = bytes });
    const copied = try render.copyFeedback(c, &f.s.timeline.markdown, copy_id, copy.clicked);
    const show = copied or (!f.s.timeline.suppress_row_hover and c.layout.focus_trap == null and hover_zone.contains(c.pointer)) or (c.focus_visible and copy.focused);
    const op = try c.tween(b.keyId(copy_id, "fade"), if (show) 1 else 0, 0.14, .easeOut);
    if ((show and op < 0.999) or (!show and op > 0.001)) f.s.timeline.live_row_painted = true;
    if (op > 0.01) {
        const press = try w.ButtonPress.begin(c, copy_id, copy);
        defer press.apply(c, copy_r);
        try paintHoverActionGlass(c, copy_r, copy, press, op);
        try w.liquid.iconMorph(c, copy_id, copy_r.inset(.all(6)), .copy, .check, copied, p.icon_muted, p.ok_text, op);
    }
    return bubble.h;
}

fn botTypingBubble(f: *b.Frame, r: b.R) !f32 {
    const c = f.c;
    const p = c.palette;
    const fill = botIncomingFill(p, false);
    const pill = rect(r.x + imessage_tail_inset, r.y + 1, 54, 32);
    // Signature iMessage typing indicator: rounded incoming pill + two descending thought dots.
    const dot_large = rect(pill.x - 2, pill.bottom() - 8.5, 9.5, 9.5);
    const dot_small = rect(pill.x - 5.5, pill.bottom() - 1, 4.5, 4.5);
    try c.box(dot_small, 2.25, fill);
    try c.box(dot_large, 4.75, fill);
    if (b.ui.theme.system_high_contrast) {
        try c.border(pill, 16, fill, p.border, 1);
    } else {
        try c.box(pill, 16, fill);
    }

    const animate = !c.paused() and !c.scheduler.reduce_motion and motionAllowed(f);
    if (animate) c.animateAmbient();
    const t = b.live_shimmer.indicatorTime(f, c.workbench_time);
    const base_dot = b.ui.theme.mix(p.text_muted, p.text, if (p.dark) 0.20 else 0.10);
    const cx = pill.x + pill.w * 0.5;
    const cy = pill.y + pill.h * 0.5;
    const spacing: f32 = 10.5;
    const static_alphas = [3]f32{ 0.40, 0.62, 0.84 };
    for (0..3) |di| {
        const offset_x = (@as(f32, @floatFromInt(di)) - 1.0) * spacing;
        var alpha: f32 = static_alphas[di];
        var dy: f32 = 0;
        var diam: f32 = 6.2;
        if (animate) {
            const phase = @mod(t - @as(f64, @floatFromInt(di)) * 0.18, 1.25) / 1.25;
            const pulse: f32 = if (phase < 0.58)
                @floatCast(0.5 - 0.5 * @cos((phase / 0.58) * std.math.tau))
            else
                0;
            alpha = 0.30 + 0.62 * pulse;
            dy = -1.8 * pulse;
            diam = 6.0 + 0.9 * pulse;
        }
        try c.box(
            rect(cx + offset_x - diam * 0.5, cy + dy - diam * 0.5, diam, diam),
            diam * 0.5,
            b.ui.theme.withAlpha(base_dot, alpha),
        );
    }
    if (!f.s.timeline.suppress_row_hover and c.layout.focus_trap == null and pill.contains(c.pointer)) {
        const hover_age = c.now - c.hover_since;
        if (hover_age >= 0.45) {
            try w.tooltip(c, pill, f.s.tr("Typing…", "正在输入…"));
        } else {
            c.scheduleWake(0.45 - hover_age);
        }
    }
    return bot_typing_height;
}

fn botBubble(f: *b.Frame, g: Segment, seg_idx: usize, area: b.R, draw: bool) !f32 {
    const c = f.c;
    const p = c.palette;
    const timeline = f.store.timeline;
    const e = timeline[g.start];
    const cap = @min(area.w * 0.74, 620);
    const cluster = botClusterFor(f, seg_idx);
    if (inputEntry(e)) {
        if (b.same(e.Status, "scheduled") or b.same(e.Status, "triggered")) {
            if (!draw) return 36;
            const kind = if (b.same(e.Status, "scheduled")) f.s.tr("Routine", "例行任务") else f.s.tr("Run now", "手动运行");
            const label = try std.fmt.allocPrint(c.temp(), "{s} · {s} · {s}", .{ try botTime(f, e.StartedAt), kind, e.Title });
            const width = @min(area.w, 44 + try b.textWidth(c, label, 12, .medium));
            const pill = rect(area.x + (area.w - width) / 2, area.y + 4, width, 28);
            try c.border(pill, 14, p.surface_raised, p.border_subtle, 1);
            try c.icon(.clock, rect(pill.x + 11, pill.y + 7, 14, 14), p.text_muted);
            try c.labelWeight(rect(pill.x + 31, pill.y, width - 40, pill.h), label, 12, .medium, p.text_muted, false);
            if (c.layout.focus_trap == null and pill.contains(c.pointer)) try w.tooltip(c, pill, e.Text);
            return 36;
        }
        const separate = botHasTimestampBreak(timeline, g.start);
        const spacer: f32 = if (separate) 32 else 0;
        if (draw and separate) {
            const now = timestamp(e.StartedAt).?;
            const clock = try formatLocalHHMM(c.temp(), e.StartedAt);
            const day = try botDate(f, @divFloor(now, 1_000_000));
            const label = try std.fmt.allocPrint(c.temp(), "{s} {s}", .{ day, clock });
            const w_label = 6 + try b.tnumWidth(c, label, 11.5, .medium);
            try b.composer.drawTnumLabel(c, rect(area.x + (area.w - w_label) / 2, area.y + 2, w_label, 22), label, 11.5, .medium, false, p.text_muted);
        }
        return spacer + try botUserBubble(f, g.key, rect(area.x, area.y + spacer, area.w, 0), cap, e, cluster, draw);
    }

    const failed = b.same(e.Kind, "error");
    const text = if (failed) botError(f, e.Text) else if (e.Title.len != 0) try b.bot.taskText(f, e) else e.Text;
    const font = f.s.chat_font_size;
    const min_w = imessageMinBubbleWidth(font);
    const max_w = @max(min_w, @min(cap, area.w - 2 * imessage_tail_inset));
    var width = max_w;
    var single_line_natural: ?f32 = null;
    if (text.len < 512 and std.mem.indexOf(u8, text, "\x60\x60\x60") == null and std.mem.indexOf(u8, text, "|") == null) {
        var natural: f32 = 0;
        var line_n: usize = 0;
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| {
            natural = @max(natural, try b.textWidth(c, line, font, .regular));
            line_n += 1;
        }
        const has_md = std.mem.indexOfAny(u8, text, "*_`#[>-") != null;
        const slack: f32 = if (std.mem.indexOfScalar(u8, text, '`') != null) 48 else if (has_md) 2 * imessage_padx + 8 else 2 * imessage_padx + 2;
        width = @min(max_w, @max(min_w, slack + natural));
        if (line_n == 1 and !has_md and natural + 2 * imessage_padx < width) {
            single_line_natural = natural;
        }
    }
    const inner_w = @max(1, width - 2 * imessage_padx);
    const center_pad: f32 = if (single_line_natural) |nw| @max(0, (inner_w - nw - 1) * 0.5) else 0;
    const bubble_x = area.x + imessage_tail_inset;
    const body = rect(bubble_x + imessage_padx + center_pad, area.y + imessage_pady, @max(1, inner_w - center_pad), 0);
    const doc = try document(f, g.key, text);
    const md_state = &f.s.timeline.markdown;
    const ink = if (failed) p.danger else p.text;
    const prose_opts = render.ProseOptions{ .line_height = imessage_line_ratio, .trim_trailing_gap = true };
    const h = 2 * imessage_pady + try render.paintProse(f, g.key, doc, body, false, md_state, font, ink, prose_opts);
    if (!draw) return h;
    const bubble = rect(bubble_x, area.y, width, h);
    const fill = botIncomingFill(p, failed);
    const first = c.scene.items.items.len;
    const clip = c.scene.clips.items.len;
    try paintImessageBubble(c, bubble, cluster, false, fill, b.ui.theme.system_high_contrast);
    _ = try render.paintProse(f, g.key, doc, body, true, md_state, font, ink, prose_opts);
    paintBotBubbleArrival(f, g.key, bubble, false, first, clip);

    const ctrl_x = bubble.right() + 6;
    const ctrl_y = bubble.y + @max((bubble.h - 26) * 0.5, bubble.h - 28);
    if (failed) {
        try c.icon(.circle_alert, rect(ctrl_x + 4, ctrl_y + 5, 16, 16), p.danger);
    }
    const ctrl = rect(if (failed) ctrl_x + 24 else ctrl_x, ctrl_y, 26, 26);
    const key = b.keyId(g.key, "bot.copy");
    const hit = try c.control(key, ctrl, true);
    if (hit.clicked) try f.emit(.{ .copy_text = text });
    const copied = try render.copyFeedback(c, md_state, key, hit.clicked);
    const show = copied or (hit.focused and c.focus_visible) or (!f.s.timeline.suppress_row_hover and c.layout.focus_trap == null and rect(area.x, area.y, (ctrl.right() - area.x) + 6, h).contains(c.pointer));
    const op = try c.tween(b.keyId(key, "fade"), if (show) 1 else 0, 0.14, .easeOut);
    if ((show and op < 0.999) or (!show and op > 0.001)) f.s.timeline.live_row_painted = true;
    if (op > 0.01) {
        const press = try w.ButtonPress.begin(c, key, hit);
        defer press.apply(c, ctrl);
        try paintHoverActionGlass(c, ctrl, hit, press, op);
        try w.liquid.iconMorph(c, key, ctrl.inset(.all(6)), .copy, .check, copied, p.icon_muted, p.ok_text, op);
    }
    return h;
}

fn userBubble(f: *b.Frame, key: u64, r: b.R, entry: b.p.Entry, delegated: bool) !f32 {
    const c = f.c;
    const p = c.palette;
    const q = &f.s.timeline.queue_edit;
    if (!delegated and q.history and q.isEditing(entry.ID)) {
        return paintQueuedEditCard(f, .{ .ID = entry.ID, .ThreadID = q.thread_id, .Input = entry.Text, .Attachments = entry.Attachments }, r);
    }
    const bytes = tools.trim(entry.Text);
    const files: []const b.p.Attachment = entry.Attachments orelse &.{};
    const media = files.len > 0;
    const only = media and bytes.len == 0;
    const padx: f32 = if (only) 6 else if (media) 7 else 15;
    const top: f32 = if (only) 6 else if (media) 7 else 10;
    const bottom: f32 = if (only) 6 else 10;
    const inner: f32 = if (media and !only) 6 else 0;
    const available = @max(1, @min(580, r.w) - 2 * padx);
    const data = try c.temp().create(BubbleText);
    try f.s.timeline.bubble_layouts.ensureUnusedCapacity(f.s.allocator, 1);
    const ref_tokens = if (f.s.bot_active or f.s.machines.host != null) &.{} else try b.composer.sessionRefTokens(c, bytes);
    var pl = try w.layoutProjectedTokens(c, f.s.allocator, bytes, ref_tokens, .{ .px = f.s.chat_font_size }, @max(1, available - 2 * inner) * c.scale, .word);
    pl.layout.line_height = f.s.chat_font_size * 1.56 * c.scale;
    data.* = .{ .layout = pl.layout, .scale = c.scale, .proj = pl.proj };
    f.s.timeline.bubble_layouts.appendAssumeCapacity(data.layout);
    const text_h = if (bytes.len == 0) 0 else b.num(data.layout.lines.items.len) * data.layout.line_height / c.scale;
    var media_w: f32 = 0;
    const att_key = b.keyId(key, "attachments");
    const media_h = if (media) try attachmentGrid(f, att_key, rect(0, 0, available, 0), files, false, false, &media_w) else 0;
    const width = @min(580, r.w, @max(media_w, if (bytes.len > 0) data.layout.metrics.width / c.scale + 2 * inner else 0) + 2 * padx);
    const gap: f32 = if (media and !only) 8 else 0;
    const bubble = rect(r.right() - width, r.y, width, top + media_h + gap + text_h + bottom);
    const branchable = f.s.machines.host == null and !f.s.bot_active and !delegated and entry.ID.len > 0 and f.thread.ID.len > 0;
    const copy_r = rect(bubble.right() - 24, bubble.bottom() + 2, 24, 24);
    const branch_r = rect(copy_r.x - 26, copy_r.y, 24, 24);
    const edit_r = rect(branch_r.x - 26, copy_r.y, 24, 24);
    const hover_left = if (bytes.len == 0)
        bubble.x - 4
    else
        @min(bubble.x - 4, if (branchable) edit_r.x - 4 else copy_r.x - 4);
    const hover_zone = rect(hover_left, bubble.y - 4, bubble.right() + 4 - hover_left, bubble.h + 30);
    // Register a non-focusable default-cursor hover region underneath text/buttons so
    // entering the bubble padding or image-only bubble wakes hover-reveal without
    // interfering with text selection or action clicks.
    try c.region(b.keyId(key, "bubble.hover"), hover_zone, false, .default);
    const first = c.scene.items.items.len;
    const clip = c.scene.clips.items.len;
    if (f.s.bot_active) {
        const radius = @min(20, bubble.h / 2);
        try sentBubbleShadow(c, bubble, @splat(radius));
        try c.box(bubble, radius, b.bot.color(c, f.s.bots, f.s.bots.state.bot_id));
    } else try bubbleMaterial(c, bubble, if (only) 14 else if (media) 16 else if (nebulaPalette(p)) 14 else 18, if (only) 14 else 6);
    try b.chat_navigator.paintBubbleHighlight(f, key, bubble, if (only) 14 else if (media) 16 else if (nebulaPalette(p)) 14 else 18, if (only) 14 else 6);
    if (media) _ = try attachmentGrid(f, att_key, rect(bubble.x + padx, bubble.y + top, width - 2 * padx, 0), files, false, true, null);
    if (bytes.len > 0) {
        const body = rect(bubble.x + padx + inner, bubble.y + top + media_h + gap, @max(1, width - 2 * (padx + inner)), text_h);
        const id = b.keyId(key, "bubble.text");
        try c.registerSelectable(id, body, bytes, .{ .ctx = data, .hit = BubbleText.hit, .rects = BubbleText.rects });
        if (!data.proj.isEmpty()) {
            for (data.proj.mapped, 0..) |m, mi| {
                const target_thread: ?b.p.Thread = for (f.snap.Threads orelse &.{}) |th| {
                    if (b.same(th.ID, m.token.payload)) break th;
                } else null;
                const rects = try w.projectedTokenRects(c, data.layout, m, body.x * c.scale, body.y * c.scale);
                var hovered_ref = false;
                var clicked_ref = false;
                var anchor_r: b.R = .{};
                for (rects, 0..) |tr, ri| {
                    if (ri == 0) anchor_r = tr;
                    if (target_thread != null) {
                        const hit_id = w.childId(b.keyId(w.childId(key, mi), "session.ref"), ri);
                        const h = try c.control(hit_id, tr, true);
                        if (h.hovered or (c.focus_visible and h.focused)) hovered_ref = true;
                        if (h.clicked) clicked_ref = true;
                    }
                }
                if (hovered_ref and !c.isSelecting()) {
                    const tint = b.ui.theme.withAlpha(m.token.color, if (p.dark) 0.16 else 0.10);
                    for (rects) |tr| try c.box(tr.inset(.{ .left = -3, .right = -3, .top = 0, .bottom = 0 }), 5, tint);
                    const hover_age = c.now - c.hover_since;
                    if (hover_age >= 0.4) {
                        const tip = try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ f.s.tr("Open session", "打开会话"), m.token.label });
                        try w.tooltip(c, anchor_r, tip);
                    } else {
                        c.scheduleWake(0.4 - hover_age);
                    }
                }
                if (clicked_ref) {
                    if (target_thread) |th| try f.emit(.{ .select_thread = .{ .project = th.ProjectID, .thread = th.ID } });
                }
            }
        }
        try c.paintSelectionFor(id, p.selection_bg);
        try data.layout.emitGlyphs(c.scene, body.x * c.scale, body.y * c.scale, if (f.s.bot_active) b.ui.theme.hex(0xffffff) else p.text);
        try w.paintProjectedTokenIcons(c, data.layout, data.proj, body.x * c.scale, body.y * c.scale, 1);
    }
    if (!delegated) _ = paintLaunch(f, key, entry, bubble, first, clip);
    const pointer_in_hover = c.layout.focus_trap == null and hover_zone.contains(c.pointer) and c.layer.hitClip().contains(c.pointer);
    const sent_us = if (!f.s.bot_active) entrySentTimeUs(f, entry) else null;
    if (bytes.len == 0) {
        if (sent_us) |us| {
            const show_time = !f.s.timeline.suppress_row_hover and c.layout.focus_trap == null and pointer_in_hover;
            const time_op = try c.tween(b.keyId(key, "user.time.fade"), if (show_time) 1 else 0, 0.14, .easeOut);
            if ((show_time and time_op < 0.999) or (!show_time and time_op > 0.001)) f.s.timeline.live_row_painted = true;
            if (time_op > 0.01) {
                const sent_label = try formatLocalTimestamp(c.temp(), us);
                if (sent_label.len > 0) {
                    const tw = 2 + try b.tnumWidth(c, sent_label, 11.5, .regular);
                    const time_right = bubble.right() - 2;
                    if (r.x + tw <= time_right) {
                        const ink = b.ui.theme.withAlpha(p.text_subtle, p.text_subtle[3] * time_op);
                        try b.composer.drawTnumLabel(c, rect(time_right - tw, copy_r.y, tw, copy_r.h), sent_label, 11.5, .regular, false, ink);
                    }
                }
            }
        }
        return bubble.h;
    }

    // Hover-reveal 24x24 buttons + ChatGPT-style sent timestamp floating cleanly underneath (zero layout shift):
    // [sent time]  [edit] [branch] [copy]
    const copy_id = w.childId(key, b.id("user.copy"));
    const copy = try c.control(copy_id, copy_r, true);
    if (copy.clicked) try f.emit(.{ .copy_text = bytes });
    const branch: ?@TypeOf(copy) = if (branchable) try c.control(w.childId(key, b.id("user.branch")), branch_r, true) else null;
    const edit: ?@TypeOf(copy) = if (branchable) try c.control(w.childId(key, b.id("user.edit")), edit_r, true) else null;
    if (branch) |h| if (h.clicked) try emitBranch(f, entry.ID, null, null);
    if (edit) |h| if (h.clicked) {
        try q.startHistory(f.s.allocator, entry, f.thread.ID);
        c.requestFrame();
    };
    const copied = try render.copyFeedback(c, &f.s.timeline.markdown, copy_id, copy.clicked);
    const action_focused = (if (branch) |h| h.focused else false) or (if (edit) |h| h.focused else false);
    const show = copied or (!f.s.timeline.suppress_row_hover and c.layout.focus_trap == null and pointer_in_hover) or (c.focus_visible and (copy.focused or action_focused));
    const op = try c.tween(b.keyId(copy_id, "fade"), if (show) 1 else 0, 0.14, .easeOut);
    if ((show and op < 0.999) or (!show and op > 0.001)) f.s.timeline.live_row_painted = true;
    if (op > 0.01) {
        {
            const press = try w.ButtonPress.begin(c, copy_id, copy);
            defer press.apply(c, copy_r);
            try paintHoverActionGlass(c, copy_r, copy, press, op);
            try w.liquid.iconMorph(c, copy_id, rect(copy_r.x + (copy_r.w - 13) / 2, copy_r.y + (copy_r.h - 13) / 2, 13, 13), .copy, .check, copied, p.icon_muted, p.ok_text, op);
        }
        if (branch) |h| try paintMessageAction(f, w.childId(key, b.id("user.branch")), h, branch_r, .git_fork, f.s.tr("Branch from here", "从此处创建分支"), op);
        if (edit) |h| try paintMessageAction(f, w.childId(key, b.id("user.edit")), h, edit_r, .pencil, f.s.tr("Edit and resend in a new branch", "编辑并在新分支中重新发送"), op);
        if (sent_us) |us| {
            const sent_label = try formatLocalTimestamp(c.temp(), us);
            if (sent_label.len > 0) {
                const action_left = if (branchable) edit_r.x else copy_r.x;
                const time_right = action_left - 8;
                const tw = 2 + try b.tnumWidth(c, sent_label, 11.5, .regular);
                if (r.x + tw <= time_right) {
                    const ink = b.ui.theme.withAlpha(p.text_subtle, p.text_subtle[3] * op);
                    try b.composer.drawTnumLabel(c, rect(time_right - tw, copy_r.y, tw, copy_r.h), sent_label, 11.5, .regular, false, ink);
                }
            }
        }
    }

    return bubble.h;
}

fn paintHoverActionGlass(c: *b.C, r: b.R, hit: w.Interaction, press: w.ButtonPress, op: f32) !void {
    press.trackPointer(c, r);
    const first = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    try b.ui.glass.paintHoverLiquidButton(
        c,
        r,
        w.ControlMetrics.radius(r.h),
        .subtle,
        hit.hovered,
        hit.pressed,
        hit.focused,
        false,
        false,
        press.hover,
        press.lean(c, r),
        std.math.clamp(press.amount, 0, 1),
        press.light,
    );
    if (op < 0.999 and first < c.scene.items.items.len) c.scene.applyPoseAndOpacity(first, first_clip, 0, 0, 1, 1, 0, 0, op);
}

/// One hover-revealed 24x24 frosted liquid glass icon button under a message.
fn paintMessageAction(f: *b.Frame, key: u64, hit: w.Interaction, r: b.R, icon: anytype, tip: []const u8, op: f32) !void {
    const c = f.c;
    const p = c.palette;
    {
        const press = try w.ButtonPress.begin(c, key, hit);
        defer press.apply(c, r);
        try paintHoverActionGlass(c, r, hit, press, op);
        const fg = if (hit.hovered or hit.pressed) p.text else p.icon_muted;
        try c.icon(icon, rect(r.x + (r.w - 13) / 2, r.y + (r.h - 13) / 2, 13, 13), b.ui.theme.withAlpha(fg, fg[3] * op));
    }
    if (hit.hovered) {
        const hover_age = c.now - c.hover_since;
        if (hover_age >= 0.4) try w.tooltip(c, r, tip) else c.scheduleWake(0.4 - hover_age);
    }
}

/// Ask for a branch of the open thread at a history entry (thread.fork). With text, the
/// edited user message is sent on the branch; the open thread does not change.
fn emitBranch(f: *b.Frame, entry_id: []const u8, text: ?[]const u8, files: ?[]const b.p.Attachment) !void {
    const title = try f.branchTitle(f.thread);
    try f.emit(.{ .branch_thread = .{ .thread_id = f.thread.ID, .entry_id = entry_id, .title = title, .text = text, .attachments = files } });
}

pub fn assistantName(id: []const u8) ?[]const u8 {
    inline for (.{ .{ "agy", "AGY" }, .{ "codex", "Codex" }, .{ "claude", "Claude Code" }, .{ "dim", "DimAgent" }, .{ "pi", "Pi" }, .{ "opencode", "OpenCode" } }) |pair| {
        if (b.same(id, pair[0])) return pair[1];
    }
    return null;
}

fn assistantRuntime(f: *const b.Frame, title: []const u8) []const u8 {
    for ([_][]const u8{ title, f.thread_model.runtime, f.thread.Runtime }) |name| {
        const rt = b.p.canonicalRuntimeId(name);
        if (rt.len > 0) return rt;
    }
    return "";
}

fn runRuntime(f: *const b.Frame, run_id: []const u8) []const u8 {
    if (run_id.len == 0) return "";
    if (f.run) |active| if (b.same(active.ID, run_id)) {
        const rt = b.p.canonicalRuntimeId(active.Runtime);
        if (rt.len > 0) return rt;
    };
    for (f.snap.Runs orelse &.{}) |run| {
        if (!b.same(run.ID, run_id)) continue;
        const rt = b.p.canonicalRuntimeId(run.Runtime);
        if (rt.len > 0) return rt;
        break;
    }
    return "";
}

fn entryRuntime(f: *const b.Frame, e: b.p.Entry) []const u8 {
    const from_entry = b.p.canonicalRuntimeId(e.Runtime);
    if (from_entry.len > 0) return from_entry;
    const from_title = b.p.canonicalRuntimeId(e.Title);
    if (from_title.len > 0) return from_title;
    const from_run = runRuntime(f, e.RunID);
    if (from_run.len > 0) return from_run;
    return assistantRuntime(f, "");
}

fn turnRuntimeFor(f: *const b.Frame, rows: []const Segment, run_id: []const u8) b.p.RuntimeBrand {
    const entries = f.store.timeline;
    for (rows) |seg| {
        const end = @min(seg.end, entries.len);
        if (seg.start >= end) continue;
        for (entries[seg.start..end]) |entry| {
            const rt = b.p.RuntimeBrand.parse(entry.Runtime);
            if (rt != .unknown) return rt;
        }
    }
    const from_run = runRuntime(f, run_id);
    if (from_run.len > 0) return b.p.RuntimeBrand.parse(from_run);
    for (rows) |seg| {
        const end = @min(seg.end, entries.len);
        if (seg.start >= end) continue;
        for (entries[seg.start..end]) |entry| {
            if (!b.same(entry.Kind, "assistant")) continue;
            const rt = b.p.RuntimeBrand.parse(entry.Title);
            if (rt != .unknown) return rt;
        }
    }
    return b.p.RuntimeBrand.parse(assistantRuntime(f, ""));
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
    // The live divider owns this status. Keep provider summaries and errors
    // with actual content, but never render an empty event as a chat message.
    if (b.telemetry.isCompactionEvent(e)) return b.same(e.Status, "inProgress") or e.Text.len == 0;
    // Native activity reports update the original child row.
    if (tools.nameIs(e.Title, "subAgentActivity")) switch (e.agentEvent()) {
        .control, .status => return true,
        else => {},
    };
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

fn isCancelledState(state: []const u8) bool {
    return b.same(state, "cancelled") or b.same(state, "canceled") or b.same(state, "interrupted") or b.same(state, "aborted") or b.same(state, "stopped");
}

fn planRunCancelled(f: *const b.Frame, plan_index: usize) bool {
    if (plan_index >= f.store.timeline.len) return false;
    const e = f.store.timeline[plan_index];
    if (isCancelledState(e.Status)) return true;
    if (f.run) |run| {
        if (e.RunID.len == 0 or b.same(e.RunID, run.ID)) {
            return isCancelledState(run.State);
        }
    }
    if (e.RunID.len > 0) {
        for (f.snap.Runs orelse &.{}) |run| {
            if (b.same(run.ID, e.RunID)) return isCancelledState(run.State);
        }
    }
    for (f.store.timeline[plan_index + 1 ..]) |later| {
        if (e.RunID.len > 0) {
            if (later.RunID.len > 0 and !b.same(later.RunID, e.RunID)) continue;
        } else if (inputEntry(later)) {
            break;
        }
        if (b.same(later.Kind, "result") and isCancelledState(later.Status)) return true;
    }
    if (e.RunID.len == 0 and f.run == null and f.thread.ID.len > 0 and f.s.timeline.latest_plan == plan_index) {
        if (b.latestThreadRun(f.snap.Runs orelse &.{}, f.thread.ID)) |run| return isCancelledState(run.State);
    }
    return false;
}

pub fn activePlan(f: *b.Frame) !?plans.PlanData {
    const index = f.s.timeline.latest_plan orelse return null;
    var plan = (try plans.parsePlan(f.c.temp(), planEntry(f.store.timeline[index]))) orelse return null;
    plan.run_cancelled = planRunCancelled(f, index);
    return if (!plan.allDone() or f.run != null or f.s.timeline.dock_expanded) plan else null;
}

pub fn activeEntry(f: *b.Frame, e: b.p.Entry, i: usize) bool {
    const run = f.run orelse return false;
    return if (e.RunID.len > 0) b.same(e.RunID, run.ID) else i >= f.s.timeline.active_turn_start;
}

// Daemon timestamps use RFC 3339, including fractional seconds and zone offsets.
pub fn timestamp(raw: []const u8) ?i64 {
    return (b.app.time.parse(raw, .{}) orelse return null).microseconds();
}

fn elapsed(start: []const u8, end: []const u8) i64 {
    return @max(0, (timestamp(end) orelse return 0) - (timestamp(start) orelse return 0));
}

fn turnKey(thread: []const u8, run: []const u8) u64 {
    return b.keyId(b.keyId(b.id("chat.turn"), thread), run);
}

fn hasBlockingApproval(f: *const b.Frame) bool {
    const approvals = f.snap.Approvals orelse return false;
    for (f.s.timeline.approvals.items) |i| {
        if (i >= approvals.len) continue;
        const approval = approvals[i];
        if (approval.Decision.len != 0 or ask_card.isNonblockingApproval(approval)) continue;
        if (f.run != null and approval.RunID.len != 0 and !b.same(approval.RunID, f.run.?.ID)) continue;
        return true;
    }
    return false;
}

fn asyncDismissKey(thread_id: []const u8, e: b.p.Entry) u64 {
    const parent = b.keyId(b.id("chat.async_ask.dismiss"), thread_id);
    return if (e.ID.len > 0) b.keyId(parent, e.ID) else b.keyId(parent, std.mem.asBytes(&e.Seq));
}

const RunTiming = struct {
    duration_us: i64 = 0,
    started_at_us: ?i64 = null,
};

fn appendTurn(f: *b.Frame, rows: []Segment, run_id: []const u8, live: bool, run_timing: RunTiming) !void {
    const s = &f.s.timeline;
    const a = f.s.allocator;
    const entries = f.store.timeline;
    if (f.s.bot_active) {
        if (live) s.show_now = !hasBlockingApproval(f);
        return s.segments.appendSlice(a, rows);
    }
    const turn_runtime = turnRuntimeFor(f, rows, run_id);
    var body = rows;
    var input_started_us: ?i64 = null;
    if (body.len > 0 and inputEntry(entries[body[0].start])) {
        input_started_us = timestamp(entries[body[0].start].StartedAt);
        try s.segments.append(a, body[0]);
        body = body[1..];
    }
    if (!live and body.len == 0) return;
    var header = Segment{ .kind = .turn, .key = turnKey(f.store.active_thread, run_id), .start = if (body.len > 0) body[0].start else entries.len, .end = if (body.len > 0) body[body.len - 1].end else entries.len, .runtime = turn_runtime, .live = live };
    if (live) {
        header.expandable = body.len > 0;
        var first_body_time: ?i64 = null;
        for (body) |g| {
            // A finished assistant step can still be followed by tools. Keep
            // the receipt out of both measurement and paint until the run ends.
            _ = s.usage.remove(g.start);
            header.calls += g.calls;
            header.edits += g.edits;
            header.notes += g.notes;
            for (entries[g.start..g.end]) |entry| {
                if (timestamp(entry.StartedAt)) |v| first_body_time = @min(first_body_time orelse v, v);
            }
        }
        header.started_at_us = run_timing.started_at_us orelse
            (if (f.run) |ar| timestamp(b.fallback(ar.StartedAt, ar.CreatedAt)) else null) orelse
            first_body_time orelse
            input_started_us;
        try s.segments.append(a, header);
        // During compaction the last step no longer owns the activity strip.
        // Give the divider its own row even after tools or reasoning.
        if (body.len > 0 and !s.compacting) {
            const tail = &body[body.len - 1];
            const last = entries[tail.end - 1];
            const blocking_approval = hasBlockingApproval(f);
            const waiting_elsewhere = f.s.needs_reconcile or
                (f.run != null and b.same(f.run.?.State, "needs_reconcile")) or
                blocking_approval or
                s.live_agents.running > 0 or
                s.latest_tool != null;
            // Codex can complete a reasoning summary while still thinking.
            // Keep its header live to avoid a duplicate status row below it.
            tail.live = tail.kind == .tools or
                (tail.kind == .reasoning and (!waiting_elsewhere or (Status.from(last, true) == .running and timestamp(last.EndedAt) == null))) or
                (b.same(last.Kind, "assistant") and Status.from(last, true) == .running and timestamp(last.EndedAt) == null);
            if (tail.live and tail.kind != .tools) s.markdown.streaming_key = tail.key;
            const collapsed = s.live_collapsed.contains(header.key);
            tail.activity_footer = !collapsed and tail.kind == .entry and b.same(last.Kind, "assistant") and
                (tail.live or !blocking_approval);
            s.show_now = collapsed or (!tail.live and !tail.activity_footer);
        } else s.show_now = true;
        var fold_budget: f64 = 0;
        for (body[0..body.len -| 1]) |g| {
            const first = entries[g.start];
            const is_streaming_reply = g.kind == .entry and b.same(first.Kind, "assistant") and Status.from(first, true) == .running and timestamp(first.EndedAt) == null;
            if (is_streaming_reply) continue;
            const old = try s.superseded_steps.getOrPut(a, g.key);
            // A step that the person saw open folds with the turn fold animation.
            const was_reply = g.kind == .entry and b.same(first.Kind, "assistant");
            if (!old.found_existing and (f.s.auto_fold or was_reply) and s.known_entries.contains(g.key) and !s.step_choice.contains(g.key)) {
                if (s.list.following_bottom) {
                    try startTurnFold(f, g.key, false);
                } else if (was_reply) {
                    _ = s.row_heights.remove(g.key);
                    _ = s.streams.remove(g.key);
                } else if (canFoldStepSilently(s, g.key, &fold_budget)) {
                    _ = s.row_heights.remove(g.key);
                } else {
                    try s.deferred_folds.put(a, g.key, {});
                }
            }
        }
        const want_open = !s.live_collapsed.contains(header.key);
        if (header.expandable and want_open) {
            s.live_turn_key = header.key;
        } else if (s.live_turn_key == header.key) {
            s.live_turn_key = null;
        }
        const fold_p = s.turnFoldProgress(header.key, want_open);
        if (want_open or fold_p > 0.001) {
            for (body) |g| {
                var child = g;
                child.parent_turn = header.key;
                child.superseded = s.superseded_steps.contains(g.key);
                try s.segments.append(a, child);
            }
        }
        return;
    }
    var duration = run_timing.duration_us;
    var first_time: ?i64 = null;
    var last_time: ?i64 = null;
    var answer: b.p.TurnReply = .{};
    var receipt: ?usize = null;
    for (body, 0..) |g, i| {
        const e = entries[g.start];
        if (b.same(e.Kind, "assistant")) {
            answer.observe(i, e.Phase);
            if (s.usage.fetchRemove(g.start)) |usage| receipt = usage.value;
        }
        header.calls += g.calls;
        header.edits += g.edits;
        header.notes += g.notes;
        header.subagents.total += g.subagents.total;
        header.subagents.failed += g.subagents.failed;
        for (g.subagents.brands.ids[0..g.subagents.brands.len]) |runtime| header.subagents.brands.add(runtime, true);
        for (entries[g.start..g.end]) |entry| {
            if (timestamp(entry.StartedAt)) |v| first_time = @min(first_time orelse v, v);
            if (timestamp(b.fallback(entry.EndedAt, entry.StartedAt))) |v| last_time = @max(last_time orelse v, v);
        }
    }
    if (duration == 0 and first_time != null and last_time != null) duration = @max(0, last_time.? - first_time.?);
    // Some providers send cumulative usage before the last assistant
    // message. Publish only the latest report below the final reply.
    if (answer.last) |final| {
        // Codex streams all deltas for an agentMessage into one entry. In
        // pre-phase history a separate item just before it may be progress,
        // even with no tool in between. Keep all explicitly tagged parts.
        if (!answer.explicit and answer.first_legacy < final) {
            // The current picker can default to Codex after a switch. Only
            // use the runtime recorded on this message or its own run.
            const recorded = b.p.canonicalRuntimeId(entries[body[final].start].Runtime);
            const runtime = if (recorded.len != 0) recorded else runRuntime(f, run_id);
            if (b.same(runtime, "codex")) answer.first_legacy = final;
        }
        if (receipt) |i| try s.usage.put(a, body[final].start, i);
    }
    if (duration == 0) if (receipt) |i| {
        const usage = try tools.payload(f.c.temp(), entries[i].Text);
        duration = @intCast(@min(tools.number(usage.args, &.{ "duration_ms", "durationMs" }), std.math.maxInt(i64) / 1000) * 1000);
    };
    header.duration_us = duration;
    header.started_at_us = run_timing.started_at_us orelse first_time orelse input_started_us;
    // Neither a steer nor an answered question turns earlier work into a reply.
    for (body, 0..) |*g, i| {
        if (outsideReceipt(entries[g.start], i, answer)) continue;
        header.expandable = true;
        g.parent_turn = header.key;
        g.superseded = s.superseded_steps.contains(g.key);
    }
    const has_receipt = header.expandable or duration > 0;
    var has_avatar = has_receipt;
    for (body) |*g| {
        if (!b.same(entries[g.start].Kind, "assistant")) continue;
        g.omit_avatar = has_avatar;
        has_avatar = true;
    }
    var show_work = false;
    if (has_receipt) {
        try s.segments.append(a, header);
        var want_open = s.expanded.contains(header.key);
        if (s.live_turn_key == header.key) {
            s.live_turn_key = null;
            if (!want_open and header.expandable) {
                if (s.list.following_bottom) {
                    if (!s.turn_folds.contains(header.key) and motionAllowed(f)) {
                        try startTurnFold(f, header.key, false);
                    }
                } else if (!canCollapseCompletedTurnSilently(s, body, header.key)) {
                    // Keep the turn expanded when the reader is viewing its steps or
                    // collapsing it would shrink maxScroll() into the current viewport.
                    try s.expanded.put(a, header.key, {});
                    want_open = true;
                    var fold_budget: f64 = 0;
                    for (body) |*g| {
                        if (g.parent_turn != header.key or (g.kind != .tools and g.kind != .reasoning)) continue;
                        if (g.superseded or s.step_choice.contains(g.key) or !s.known_entries.contains(g.key)) continue;
                        if (f.s.auto_fold) {
                            try s.superseded_steps.put(a, g.key, {});
                            g.superseded = true;
                            if (canFoldStepSilently(s, g.key, &fold_budget)) {
                                _ = s.row_heights.remove(g.key);
                            } else {
                                try s.deferred_folds.put(a, g.key, {});
                            }
                        }
                    }
                }
            }
        }
        show_work = want_open or s.turnFoldProgress(header.key, want_open) > 0.001;
    }
    // Keep steers and question cards in their original position when expanded.
    for (body) |g| if (show_work or g.parent_turn == 0) try s.segments.append(a, g);
}

fn outsideReceipt(e: b.p.Entry, index: usize, answer: b.p.TurnReply) bool {
    if (b.same(e.Kind, "assistant")) return answer.includes(index, e.Phase);
    return inputEntry(e) or b.same(e.Kind, "changes") or b.same(e.Kind, "result") or ask_card.isAsyncUserInputEvent(e);
}

const TurnStart = struct { entry: usize = 0, segment: usize = 0 };

// Only reuse completed turns when the store proves a single edit at the
// tail since our last layout. Untagged runs need the full inference pass.
fn liveTurnStart(f: *b.Frame) TurnStart {
    const s = &f.s.timeline;
    const run = f.run orelse return .{};
    if (s.revision == null or s.revision != f.store.tail_delta_from or run.ID.len == 0 or s.turn_folds.count() != 0) return .{};
    const entries = f.store.timeline;
    if (entries.len == 0) return .{};
    const last = entries[entries.len - 1];
    if (!b.same(last.Kind, "tool") and !b.same(last.Kind, "reasoning") and !b.same(last.Kind, "assistant")) return .{};
    // A late close or follow-up changes the badge on the original turn.
    switch (last.agentEvent()) {
        .control, .wait, .status => return .{},
        else => {},
    }
    var start = entries.len;
    while (start > 0 and b.same(entries[start - 1].RunID, run.ID)) start -= 1;
    if (start == 0 or start == entries.len or !inputEntry(entries[start])) return .{};
    if (s.latest_plan) |i| if (i >= start) return .{};
    const rows = s.segments.items;
    var cut = rows.len;
    while (cut > 0 and rows[cut - 1].start >= start) cut -= 1;
    if (cut + 1 >= rows.len or rows[cut].start != start or rows[cut + 1].kind != .turn or !rows[cut + 1].live) return .{};
    return .{ .entry = start, .segment = cut };
}

fn segments(f: *b.Frame) !usize {
    const s = &f.s.timeline;
    s.segment_keys_dirty = true;
    const entries = f.store.timeline;
    const old_key = if (s.segments.items.len > 0) s.segments.items[0].key else null;
    const start = liveTurnStart(f);
    try s.agent_reports.update(f.s.allocator, f.c.temp(), entries, start.entry);
    s.segments.shrinkRetainingCapacity(start.segment);
    s.show_now = false;
    // appendTurn removes provisional receipts from live turns. The remaining
    // usage indices and the latest completed plan belong to the stable prefix.
    if (start.entry == 0) {
        s.usage.clearRetainingCapacity();
        s.latest_plan = null;
    }
    s.latest = null;
    s.live_agents = .{};
    s.latest_subagent = null;
    s.running_task = null;
    if (f.run != null) for (f.snap.Tasks orelse &.{}, 0..) |task, i| {
        const tid = f.store.active_thread;
        if (!agents.taskInThread(task, tid)) continue;
        if (agents.isClosed(f.snap.Threads orelse &.{}, task.WorkerThreadID, false)) continue;
        if (agents.listedByDelegation(f.c.temp(), entries, task.WorkerThreadID)) continue;
        if (!agents.activeTask(task) and !b.same(task.WorkerRunID, f.run.?.ID)) {
            const run_start = timestamp(b.fallback(f.run.?.StartedAt, f.run.?.CreatedAt)) orelse continue;
            if ((timestamp(task.CreatedAt) orelse continue) < run_start) continue;
        }
        var runtime: []const u8 = "";
        for (f.snap.Threads orelse &.{}) |th| {
            if (th.ID.len > 0 and b.same(th.ID, task.WorkerThreadID)) {
                runtime = th.Runtime;
                break;
            }
        }
        if (agents.activeTask(task)) {
            s.live_agents.add(runtime, .running);
            s.running_task = i;
        } else s.live_agents.add(runtime, if (b.contains(task.State, "fail")) .failed else .completed);
    };
    s.latest_tool = null;
    s.markdown.streaming_key = null;
    var turn_start: ?usize = null;
    var first_active: ?usize = null;
    var last_work: usize = entries.len;
    var reply: ?usize = null;
    var replies: std.StringHashMapUnmanaged(usize) = .empty;
    var indexed_replies = false;
    for (entries[start.entry..], start.entry..) |e, i| {
        if (!hiddenEntry(e)) last_work = i;
        if (f.run) |run| {
            if (first_active == null and (b.same(e.RunID, run.ID) or (e.RunID.len == 0 and Status.from(e, false) == .running))) first_active = i;
        }
        if (inputEntry(e)) {
            turn_start = i;
            reply = null;
        }
        if (b.same(e.Kind, "assistant") and !hiddenEntry(e)) reply = i;
        if (b.same(e.Kind, "usage")) {
            // A partial page can start mid-turn. The daemon puts missing
            // usage at the head of that page, before the matching reply.
            // Keep the usual adjacent case cheap, but resolve out-of-order
            // receipts against the whole rebuilt range once, by run ID.
            var owner = reply;
            if (e.RunID.len != 0 and (indexed_replies or reply == null or !b.same(entries[reply.?].RunID, e.RunID))) {
                if (!indexed_replies) {
                    for (entries[start.entry..], start.entry..) |item, j| {
                        if (item.RunID.len != 0 and b.same(item.Kind, "assistant") and !hiddenEntry(item)) try replies.put(f.c.temp(), item.RunID, j);
                    }
                    indexed_replies = true;
                }
                owner = replies.get(e.RunID);
            }
            if (owner) |j| try s.usage.put(f.s.allocator, j, i);
        }
    }
    // Older snapshots omit RunID. Limit inference to the current turn or the
    // first identifiable active item when history starts midway through a turn.
    s.active_turn_start = turn_start orelse first_active orelse last_work;
    const oldest = s.first_seq;
    const animate_tools = s.known_seeded and f.run != null and s.list.following_bottom and !f.c.scheduler.reduce_motion and motionAllowed(f) and
        !s.live_collapsed.contains(turnKey(f.store.active_thread, f.run.?.ID));
    var new_calls: usize = 0;
    var raw: std.ArrayList(Segment) = .empty;
    var run_timings: std.StringHashMapUnmanaged(RunTiming) = .empty;
    for (f.snap.Runs orelse &.{}) |run| {
        const started_raw = b.fallback(run.StartedAt, run.CreatedAt);
        const duration = elapsed(started_raw, run.FinishedAt);
        const started_at_us = timestamp(started_raw);
        if (duration > 0 or started_at_us != null) {
            try run_timings.put(f.c.temp(), run.ID, .{ .duration_us = duration, .started_at_us = started_at_us });
        }
    }
    // appendTurn copies the displayed rows. Only the keys (including hidden
    // steps) survive a group for arrival detection and history pruning.
    var raw_keys: std.ArrayList(u64) = .empty;
    var group_run: []const u8 = "";
    var group_live = false;
    var group_folded = false;
    var emitted_live = false;
    var run_meta_key: ?u64 = null;
    var run_slot_key: u64 = 0;
    var run_slot_was_known = false;
    var run_last_key: u64 = 0;
    var scratch = std.heap.ArenaAllocator.init(f.c.temp());
    defer scratch.deinit();
    for (entries[start.entry..], start.entry..) |e, i| {
        if (hiddenEntry(e)) continue;
        // The original question owns the result row. Keep the real input in
        // history for the runtime, without emitting another chat bubble.
        if (inputEntry(e) and s.ask_replies.contains(i)) continue;
        const active = activeEntry(f, e, i);
        const run_id = if (active) f.run.?.ID else e.RunID;
        if (!b.same(run_id, group_run) or active != group_live) {
            if (group_run.len > 0) {
                try appendTurn(f, raw.items, group_run, group_live, run_timings.get(group_run) orelse .{});
                emitted_live = emitted_live or group_live;
            } else try s.segments.appendSlice(f.s.allocator, raw.items);
            raw.clearRetainingCapacity();
            group_run = run_id;
            group_live = active;
            const turn = turnKey(f.store.active_thread, run_id);
            group_folded = !active and run_id.len > 0 and !f.s.bot_active and
                s.live_turn_key != turn and !s.expanded.contains(turn) and !s.turn_folds.contains(turn);
            run_meta_key = null;
            run_slot_key = 0;
            run_slot_was_known = false;
            run_last_key = 0;
        }
        if (active) s.latest = i;
        _ = scratch.reset(.retain_capacity);
        const tool = isFoldableWorkRow(e);
        const folded_edit = if (tool and group_folded) try foldedToolEdit(f, scratch.allocator(), e) else null;
        const tool_meta = if (tool and folded_edit == null) try cachedToolMeta(f, scratch.allocator(), e, active) else null;
        const parsed_plan = if (b.same(e.Kind, "plan") or (tool_meta != null and tool_meta.?.is_plan_update))
            try plans.parsePlan(scratch.allocator(), planEntry(e))
        else
            null;
        const kind: Kind = if (b.same(e.Kind, "plan") or parsed_plan != null) .plan else if (tool) .tools else if (b.same(e.Kind, "reasoning")) .reasoning else .entry;
        if (kind == .plan and parsed_plan != null) s.latest_plan = i;
        const merge = (kind == .tools or kind == .reasoning) and raw.items.len != 0 and raw.items[raw.items.len - 1].kind == kind;
        if (!merge) {
            const continued = run_id.len == 0 and raw.items.len != 0 and b.same(entries[raw.items[raw.items.len - 1].start].Kind, "assistant");
            // Legacy history without run IDs has no turn header. Only the
            // trailing segment can still absorb another tool or thought.
            if (run_id.len == 0 and raw.items.len != 0) {
                try s.segments.appendSlice(f.s.allocator, raw.items);
                raw.clearRetainingCapacity();
            }
            const key = entryKey(f.store.active_thread, e);
            try raw_keys.append(f.c.temp(), key);
            try raw.append(f.c.temp(), .{ .kind = kind, .key = key, .start = i, .end = i + 1, .omit_avatar = b.same(e.Kind, "assistant") and (active or continued) });
            run_meta_key = null;
            run_slot_key = 0;
            run_slot_was_known = false;
            run_last_key = 0;
        }
        const g = &raw.items[raw.items.len - 1];
        g.end = i + 1;
        if (kind == .tools) {
            // The group keeps its first entry's key as more calls stream in.
            // Consecutive same-kind tool calls merge onto one stable visual row
            // (`run_slot_key`) and trigger an in-place flip transition showing only
            // the latest invocation, while `g.calls` still reports total invocations.
            const step = toolStepKey(f, e);
            const known = try s.known_entries.getOrPut(f.s.allocator, step);
            g.calls += 1;
            if (folded_edit) |edit| {
                g.edits += @intFromBool(edit);
                run_meta_key = null;
                continue;
            }
            const tm = tool_meta.?;
            const prev_meta = if (run_meta_key) |rk| s.tool_cache.getPtr(rk) else null;
            const merged_into_run = prev_meta != null and sameToolRun(prev_meta.?, tm);
            const allow_anim = animate_tools and active and (oldest == null or e.Seq >= oldest.?) and
                (s.step_choice.get(g.key) orelse f.s.auto_fold);
            const can_animate = !known.found_existing and allow_anim;
            if (merged_into_run) {
                const had_arrival = s.tool_arrivals.swapRemove(step);
                if ((can_animate or (had_arrival and allow_anim)) and run_slot_was_known) {
                    const prev_flip = s.tool_flips.get(run_slot_key);
                    const from_key = if (prev_flip) |pf| blk: {
                        const elapsed_s = f.c.now - pf.at;
                        break :blk if (elapsed_s < ToolFlip.duration * 0.35 and pf.from_key != step) pf.from_key else run_last_key;
                    } else run_last_key;
                    if (from_key != step) {
                        try s.tool_flips.put(f.s.allocator, run_slot_key, .{
                            .group = g.key,
                            .from_key = from_key,
                            .to_key = step,
                            .at = f.c.now,
                        });
                    }
                }
                run_meta_key = entryKey(f.store.active_thread, e);
                run_last_key = step;
            } else {
                g.rows += 1;
                run_meta_key = entryKey(f.store.active_thread, e);
                run_slot_key = step;
                run_slot_was_known = known.found_existing;
                run_last_key = step;
                if (can_animate) {
                    const stagger = @as(f64, @floatFromInt(@min(new_calls, 4))) * 0.040;
                    try s.tool_arrivals.put(f.s.allocator, step, .{ .group = g.key, .at = f.c.now + stagger });
                    new_calls += 1;
                }
            }
            if (tm.category == .edit) g.edits += 1;
            if (tm.is_subagent and !tm.agent_closed) {
                g.subagents.add(tm.agent_runtime, tm.agent_status);
                if (active) {
                    s.live_agents.add(tm.agent_runtime, tm.agent_status);
                    if (tm.agent_status == .running) s.latest_subagent = i;
                }
            }
            // Keep the execution label between calls until the model starts a new step.
            if (active) s.latest_tool = i;
        } else if (kind == .reasoning) {
            run_meta_key = null;
            g.notes += 1;
            g.duration_us += elapsed(e.StartedAt, e.EndedAt);
        } else {
            run_meta_key = null;
        }
        if (active and (kind == .reasoning or b.same(e.Kind, "assistant"))) s.latest_tool = null;
    }
    if (group_run.len > 0) {
        try appendTurn(f, raw.items, group_run, group_live, run_timings.get(group_run) orelse .{});
        emitted_live = emitted_live or group_live;
    } else try s.segments.appendSlice(f.s.allocator, raw.items);
    // Runs are global. A new selection can already have a live run and
    // queued messages even though its conversation has not arrived yet.
    if (f.run != null and !emitted_live and !f.store.timeline_pending) try appendTurn(f, &.{}, f.run.?.ID, true, run_timings.get(f.run.?.ID) orelse .{});
    if (s.latest_plan == null) {
        s.dock_expanded = false;
        s.dock_drag = null;
    }
    var prepended: usize = 0;
    if (s.first_seq) |prev| {
        if (entries.len > 0 and entries[0].Seq < prev) for (s.segments.items, 0..) |group, i| {
            if (group.start < group.end and prev >= entries[group.start].Seq and prev <= entries[group.end - 1].Seq) {
                prepended = i;
                if (old_key) |key| if (key != group.key) {
                    if (s.expanded.remove(key)) try s.expanded.put(f.s.allocator, group.key, {});
                    if (s.step_choice.fetchRemove(key)) |kv| try s.step_choice.put(f.s.allocator, group.key, kv.value);
                    if (s.superseded_steps.remove(key)) try s.superseded_steps.put(f.s.allocator, group.key, {});
                    if (s.deferred_folds.remove(key)) try s.deferred_folds.put(f.s.allocator, group.key, {});
                };
                break;
            }
        };
    }
    if (prepended > 0) try s.prependRows(prepended);
    s.first_seq = if (entries.len > 0) entries[0].Seq else null;
    // Selection clears the timeline before the asynchronous snapshot arrives.
    // Seed existing rows at full opacity. Only later deltas can be arrivals.
    // The first live snapshot may contain more history than the bootstrap cache.
    if (!s.known_seeded) {
        // Reserve the initial set once. Repeated rehashing otherwise adds a
        // second peak just after publishing a large, mostly textual history.
        try s.known_entries.ensureTotalCapacity(f.s.allocator, @intCast(raw_keys.items.len));
        for (s.segments.items) |seg| try s.known_entries.put(f.s.allocator, seg.key, {});
        if (f.store.bootstrap_hydrated) {
            s.bootstrap_seen = true;
        } else if (!f.store.timeline_pending and (entries.len != 0 or f.snap.Timeline != null or f.store.timeline_cutoff != 0)) {
            s.known_seeded = true;
            if (s.bootstrap_seen) {
                s.bootstrap_seen = false;
                s.clearStreams(f.s.allocator);
                s.arrival_times.clearRetainingCapacity();
                s.reply_intro = null;
                s.reply_wrap = null;
                s.reply_finish = null;
            }
        }
    } else {
        const older = if (oldest) |prev| entries.len != 0 and entries[0].Seq < prev else false;
        if (older) s.history_arrivals.clearRetainingCapacity();
        const animate = motionAllowed(f);
        const animate_text = !animate and canAnimate(f, .stream);
        for (s.segments.items) |seg| {
            if (f.store.history_cache != null and seg.start < entries.len and entries[seg.start].Seq < f.store.oldest_seq) continue;
            if (!s.known_entries.contains(seg.key)) {
                try s.known_entries.put(f.s.allocator, seg.key, {});
                if (seg.parent_turn != 0 and s.turn_folds.contains(seg.parent_turn)) continue;
                if (!animate and !(animate_text and (seg.kind == .reasoning or
                    (seg.kind == .entry and seg.start < entries.len and b.same(entries[seg.start].Kind, "assistant"))))) continue;
                if (older and seg.start < seg.end and entries[seg.end - 1].Seq < oldest.?) {
                    if (!f.s.bot_active) try s.history_arrivals.put(f.s.allocator, seg.key, null);
                } else if (oldest == null or seg.start >= entries.len or entries[seg.start].Seq >= oldest.?) {
                    if (s.list.following_bottom and !(seg.kind == .tools and seg.live)) try s.arrival_times.put(f.s.allocator, seg.key, f.c.now);
                }
            }
        }
    }
    for (raw_keys.items) |key| try s.known_entries.put(f.s.allocator, key, {});
    try s.pruneHistoryCaches(f, raw_keys.items);
    return prepended;
}

fn toggle(set: *Set, f: *b.Frame, key: u64) !void {
    if (!set.remove(key)) {
        try set.put(f.s.allocator, key, {});
        f.s.timeline.list.following_bottom = false;
    }
    f.s.timeline.content_version +%= 1;
    f.c.requestFrame();
}

fn findRowIndex(s: *const State, key: u64) ?usize {
    if (s.row_keys.items.len != s.list.itemCount()) return null;
    var idx = s.row_keys.items.len;
    while (idx > 0) {
        idx -= 1;
        if (s.row_keys.items[idx] == key) return idx;
    }
    return null;
}

fn canFoldStepSilently(s: *const State, key: u64, budget_used: *f64) bool {
    if (s.list.following_bottom) return false;
    if (s.row_keys.items.len != s.list.itemCount()) return false;
    const idx = findRowIndex(s, key) orelse return true;
    const old_h = s.list.rowHeight(idx);
    if (old_h <= 48) return true;
    const row_top = s.list.rowOffset(idx);
    const paint_below = @max(s.paint_window_ctx.paint_below, 220);
    const far_edge = @max(s.list.scroll_y, s.list.target_y) + s.list.viewport_h + paint_below + chat_overscan;
    if (row_top <= far_edge) return false;
    const slack = s.list.maxScroll() - @max(s.list.scroll_y, s.list.target_y) - budget_used.*;
    if (slack <= old_h + 64) return false;
    budget_used.* += old_h;
    return true;
}

fn canCollapseCompletedTurnSilently(s: *const State, body: []const Segment, header_key: u64) bool {
    if (s.list.following_bottom) return false;
    if (s.row_keys.items.len != s.list.itemCount()) return false;
    var first_child_idx: ?usize = null;
    var collapse_h: f64 = 0;
    for (body) |g| {
        if (g.parent_turn != header_key) continue;
        if (findRowIndex(s, g.key)) |idx| {
            first_child_idx = if (first_child_idx) |prev| @min(prev, idx) else idx;
            collapse_h += s.list.rowHeight(idx);
        }
    }
    const first_idx = first_child_idx orelse return true;
    const paint_below = @max(s.paint_window_ctx.paint_below, 220);
    const far_edge = @max(s.list.scroll_y, s.list.target_y) + s.list.viewport_h + paint_below + chat_overscan;
    if (s.list.rowOffset(first_idx) <= far_edge) return false;
    const slack = s.list.maxScroll() - @max(s.list.scroll_y, s.list.target_y);
    return slack > collapse_h + 64;
}

fn drainDeferredFolds(f: *b.Frame) !void {
    const s = &f.s.timeline;
    if (!s.list.following_bottom or s.deferred_folds.count() == 0) return;
    const vis = s.list.visibleRange(s.list.viewport_h, 0);
    var it = s.deferred_folds.keyIterator();
    while (it.next()) |key_ptr| {
        const key = key_ptr.*;
        if (s.step_choice.contains(key)) continue;
        _ = s.row_heights.remove(key);
        const visible = if (findRowIndex(s, key)) |idx| idx >= vis.first and idx < vis.last else false;
        if (visible and f.s.auto_fold and motionAllowed(f) and !f.c.scheduler.reduce_motion) {
            try startTurnFold(f, key, false);
        }
    }
    s.deferred_folds.clearRetainingCapacity();
    s.segment_keys_dirty = true;
}

/// Open state of a reasoning or tool step. A click of the person always wins.
/// Without a click and with auto fold on, a step of a live turn folds when a later
/// item of that turn exists, and the step that runs now stays open.
/// Without auto fold, reasoning is open and tools are folded.
/// The rule changes only the display. It never changes the timeline entries.
pub fn stepOpen(f: *b.Frame, g: Segment) bool {
    if (f.s.timeline.step_choice.get(g.key)) |open| return open;
    if (f.s.auto_fold) {
        if (g.superseded) return f.s.timeline.deferred_folds.contains(g.key);
        if (g.live) return true;
    }
    return g.kind == .reasoning;
}

fn chooseStep(f: *b.Frame, g: Segment) !void {
    const open = !stepOpen(f, g);
    _ = f.s.timeline.deferred_folds.remove(g.key);
    try f.s.timeline.step_choice.put(f.s.allocator, g.key, open);
    f.s.timeline.content_version +%= 1;
    try beginFold(f, g.key, open, .header);
    if (open) f.s.timeline.list.following_bottom = false;
    f.c.requestFrame();
}

fn toolOutputBg(p: b.ui.theme.Palette) w.Color {
    if (!p.dark and p.preset == .spring_missive) {
        return b.ui.theme.withAlpha(b.ui.theme.mix(p.surface, p.bg2, 0.35), 0.80);
    }
    return p.code_bg;
}

fn inspect(f: *b.Frame, key: u64, r: b.R, e: b.p.Entry, info: tools.ToolInfo, read_path: []const u8) !f32 {
    const c = f.c;
    const files = try diffs.stepFiles(c.temp(), e, info.target);
    const top_pad: f32 = 5;
    const bottom_pad: f32 = 6;
    var height: f32 = top_pad;
    if (files.len == 0 and info.category == .read) {
        const read_res = try tools.readOutput(c.temp(), e);
        const raw_output = read_res.text;
        const tool_live = f.run != null and e.EndedAt.len == 0 and Status.from(e, true) == .running;
        const display_path = b.fallback(read_card.stripRangeSuffix(info.target), read_path);
        const failed_read = e.ExitCode != null and e.ExitCode.? != 0;
        if (!failed_read and read_card.isImageRead(b.fallback(read_path, display_path), raw_output)) {
            const raw_file = b.fallback(read_path, display_path);
            const stripped = if (std.mem.startsWith(u8, raw_file, "file://")) blk: {
                const rest = raw_file["file://".len..];
                break :blk if (rest.len >= 3 and rest[0] == '/' and std.ascii.isAlphabetic(rest[1]) and rest[2] == ':') rest[1..] else rest;
            } else raw_file;
            const root = b.fallback(f.thread.Worktree, f.project.Path);
            const resolved = if (stripped.len > 0 and !std.fs.path.isAbsolute(stripped) and root.len > 0)
                try std.fs.path.join(c.temp(), &.{ root, stripped })
            else
                stripped;
            const img_h = try read_card.paintReadImage(f, key, rect(r.x, r.y + height, r.w, 0), resolved, display_path, tool_live);
            return height + img_h + bottom_pad;
        }
        const out_key = b.keyId(key, "tool.out");
        var display = raw_output;
        var reveal: ?*const stream.StreamReveal = null;
        if (raw_output.len > 0 and (tool_live or f.s.timeline.streams.contains(out_key))) {
            const slot = try f.s.timeline.streams.getOrPut(f.s.allocator, out_key);
            const p = slot.value_ptr;
            if (!slot.found_existing) p.* = .{};
            if (!(slot.found_existing and c.serial != 0 and p.stepped_serial == c.serial)) {
                const step_key = toolStepKey(f, e);
                const tool_arrived = if (f.s.timeline.tool_arrivals.get(step_key)) |ta| c.now - ta.at < 1.5 else false;
                const seed_existing = !slot.found_existing and f.s.timeline.known_entries.contains(step_key) and !tool_arrived and raw_output.len > 0;
                p.stepWithConfig(c.now, raw_output, f.store.dirty_chat, tool_live, tool_live, !canAnimate(f, .stream) or seed_existing, f.s.stream_config, .code, false);
                p.stepped_serial = c.serial;
            }
            display = raw_output[0..p.shown];
            reveal = revealFor(f, p, !rect(r.x, r.y + height, r.w, @max(r.h, 24)).intersect(c.layer.clip).isEmpty());
        }
        const card_h = try read_card.paintReadCode(f, key, rect(r.x, r.y + height, r.w, 0), .{
            .path = display_path,
            .start_line = info.read_start_line,
            .end_line = info.read_end_line,
            .exit_code = e.ExitCode,
            .live = tool_live,
        }, display, read_res.truncated, reveal);
        return height + card_h + bottom_pad;
    }
    if (files.len == 0 and info.category == .computer) {
        const tool_live = f.run != null and e.EndedAt.len == 0 and Status.from(e, true) == .running;
        const card_h = try cua_card.paint(f, key, rect(r.x, r.y + height, r.w, 0), e, tool_live);
        return height + card_h + bottom_pad;
    }
    if (files.len == 0) {
        const raw_output = try tools.outputPreview(c.temp(), e);
        const tool_live = f.run != null and e.EndedAt.len == 0 and Status.from(e, true) == .running;
        const out_key = b.keyId(key, "tool.out");
        var display = b.fallback(raw_output, f.s.tr("No output", "无输出"));
        var reveal: ?*const stream.StreamReveal = null;
        if (raw_output.len > 0 and (tool_live or f.s.timeline.streams.contains(out_key))) {
            const slot = try f.s.timeline.streams.getOrPut(f.s.allocator, out_key);
            const p = slot.value_ptr;
            if (!slot.found_existing) p.* = .{};
            if (!(slot.found_existing and c.serial != 0 and p.stepped_serial == c.serial)) {
                const step_key = toolStepKey(f, e);
                const tool_arrived = if (f.s.timeline.tool_arrivals.get(step_key)) |ta| c.now - ta.at < 1.5 else false;
                const seed_existing = !slot.found_existing and f.s.timeline.known_entries.contains(step_key) and !tool_arrived and raw_output.len > 0;
                p.stepWithConfig(c.now, raw_output, f.store.dirty_chat, tool_live, tool_live, !canAnimate(f, .stream) or seed_existing, f.s.stream_config, .code, false);
                p.stepped_serial = c.serial;
            }
            display = raw_output[0..p.shown];
            reveal = revealFor(f, p, !rect(r.x, r.y + height, r.w, @max(r.h, 24)).intersect(c.layer.clip).isEmpty());
        }
        const spec = b.ui.text.FontSpec{ .px = 12.5 * c.scale, .mono = true };
        const box_y = r.y + height;
        const out_bg = toolOutputBg(c.palette);
        const out_border = b.ui.theme.withAlpha(c.palette.code_border, c.palette.code_border[3] * 0.85);
        if (display.len == 0 and tool_live and f.s.stream_config.wait_figure) {
            const box_h: f32 = 30;
            try c.border(rect(r.x, box_y, r.w, box_h), 10, out_bg, out_border, 1);
            try stream.paintWaitFigure(c, rect(r.x + 10, box_y + 6, 18, 18), motionAllowed(f));
            height += box_h;
        } else {
            const field_id = if (tool_live) out_key else null;
            var layout_ref = try c.text.layoutField(c.temp(), field_id, display, spec, @max(1, (r.w - 22) * c.scale), .word, false);
            defer layout_ref.deinit();
            const layout = layout_ref.get();
            const box_h = 16 + layout.metrics.height / c.scale;
            try c.border(rect(r.x, box_y, r.w, box_h), 10, out_bg, out_border, 1);
            const first_glyph = c.scene.items.items.len;
            try layout.emitGlyphs(c.scene, (r.x + 11) * c.scale, (box_y + 8) * c.scale, c.palette.text);
            if (reveal) |track| {
                try stream.applyLayoutReveal(c, layout, first_glyph, track, f.s.stream_config.resolveEffect(.code), spec, 12.5);
            }
            height += box_h;
        }
    } else for (files, 0..) |file, i| {
        if (i > 0) height += 8;
        height += try diffs.paintFile(f, w.childId(key, i), rect(r.x, r.y + height, r.w, 0), file, 32);
    }
    if (e.ExitCode) |code| if (code != 0 or info.category == .shell) {
        const label = try std.fmt.allocPrint(c.temp(), "{s} {d}", .{ f.s.tr("Exit", "退出码"), code });
        const ink = if (code != 0) c.palette.fail_accent else c.palette.text_subtle;
        try c.labelStyled(rect(r.x + 2, r.y + height + 3, r.w - 4, 20), label, .{ .px = 11.5, .mono = true, .color = ink });
        height += 23;
    };
    return height + bottom_pad;
}

const Activity = struct {
    phase: b.ui.kubai_motion.Phase,
    verb: []const u8,
    detail: []const u8 = "",
};

fn runTransition(f: *b.Frame) !?Activity {
    const run = f.run orelse return null;
    if (b.same(run.State, "cancelling")) return .{ .phase = .interrupted, .verb = f.s.tr("Stopping", "正在中断") };
    if (!b.same(run.State, "running")) return null;
    const retry = run.Retry orelse return null;
    const label = if (retry.Attempt > 0 and retry.Attempt <= retry.Limit)
        try std.fmt.allocPrint(f.c.temp(), "{s} ({d}/{d})", .{ f.s.tr("Reconnecting", "正在重连"), retry.Attempt, retry.Limit })
    else
        f.s.tr("Retrying", "正在重试");
    return .{ .phase = .confirm, .verb = label };
}

fn executing(f: *b.Frame) Activity {
    return .{ .phase = .tool_shell, .verb = f.s.tr("Executing", "执行中") };
}

fn replying(f: *b.Frame) Activity {
    return .{ .phase = .streaming, .verb = f.s.tr("Replying", "正在回复") };
}

fn tailActivity(f: *b.Frame) !Activity {
    if (f.s.needs_reconcile or (f.run != null and b.same(f.run.?.State, "needs_reconcile"))) return .{ .phase = .confirm, .verb = f.s.tr("Needs confirmation", "需要确认") };
    const s = &f.s.timeline;
    for (s.approvals.items) |i| {
        const approval = f.snap.Approvals.?[i];
        if (approval.Decision.len == 0 and !ask_card.isNonblockingApproval(approval) and (approval.RunID.len == 0 or b.same(approval.RunID, f.run.?.ID))) {
            const is_ask = ask_card.isQuestion(approval.Method);
            const verb = if (is_ask) f.s.tr("Waiting for your answer", "等待你回答") else f.s.tr("Waiting for your approval", "等待你批准");
            const detail = if (is_ask) b.fallback(try ask_card.firstQuestionPreview(f.c.temp(), approval.Summary), tools.firstLine(approval.Summary)) else tools.firstLine(approval.Summary);
            return .{ .phase = .approval, .verb = verb, .detail = detail };
        }
    }
    if (s.live_agents.running > 0) {
        var detail: []const u8 = "";
        if (s.latest_subagent) |i| {
            const agent = try agents.conversation(f, f.c.temp(), f.store.timeline[i], true, false);
            detail = b.fallback(agent.name, b.fallback(agent.role, assistantName(b.p.canonicalRuntimeId(agent.runtime)) orelse f.s.tr("Subagent", "子智能体")));
            if (agent.step_count > 0) detail = if (f.s.language == .en)
                try std.fmt.allocPrint(f.c.temp(), "{s} · Step {d}", .{ detail, agent.step_count })
            else
                try std.fmt.allocPrint(f.c.temp(), "{s} 第 {d} 步", .{ detail, agent.step_count });
        } else if (s.running_task) |i| detail = f.snap.Tasks.?[i].Title;
        const verb = if (s.live_agents.running == 1) f.s.tr("Waiting for subagent", "等待子智能体") else if (f.s.language == .en)
            try std.fmt.allocPrint(f.c.temp(), "Waiting for {d} subagents", .{s.live_agents.running})
        else
            try std.fmt.allocPrint(f.c.temp(), "等待 {d} 个子智能体", .{s.live_agents.running});
        return .{ .phase = .tool_wait, .verb = verb, .detail = detail };
    }
    if (try runTransition(f)) |activity| return activity;
    if (s.latest_tool != null) return executing(f);
    if (s.latest) |i| {
        const e = f.store.timeline[i];
        if (b.same(e.Kind, "assistant") and e.Phase == .commentary) return .{ .phase = .thinking, .verb = f.s.tr("Working", "处理中") };
        if (b.same(e.Kind, "assistant")) return replying(f);
        if (b.same(e.Kind, "reasoning")) return .{ .phase = .thinking, .verb = f.s.tr("Thinking", "思考中"), .detail = try reasoningPreview(f, e) };
    }
    return .{ .phase = .thinking, .verb = f.s.tr("Thinking", "思考中") };
}

fn meta(f: *b.Frame, x: *f32, head: b.R, label: []const u8, ink: w.Color) !void {
    const room = head.right() - x.*;
    if (room < 18 or label.len == 0) return;
    const c = f.c;
    try c.label(rect(x.*, head.y, 12, head.h), "·", 11.5, c.palette.text_subtle, true);
    x.* += 12;
    const width = @min(room - 12, 2 + try b.tnumWidth(c, label, 11.5, .medium));
    try traceLabel(c, rect(x.*, head.y, width, head.h), label, 11.5, ink);
    x.* += width + 2;
}

// Return the space left for the disclosure or activity beside this chip.
fn subagentChip(f: *b.Frame, key: u64, area: b.R, summary: AgentSummary, run_id: []const u8) !b.R {
    const total = summary.total;
    if (total == 0 or area.w < 25) return area;
    const c = f.c;
    const count = if (f.s.language == .en)
        try std.fmt.allocPrint(c.temp(), "{d} subagent{s}", .{ total, if (total == 1) "" else "s" })
    else
        try std.fmt.allocPrint(c.temp(), "{d} 个子智能体", .{total});
    const failure = if (summary.failed == 0) "" else try std.fmt.allocPrint(c.temp(), " · {d}", .{summary.failed});
    const fw = if (failure.len > 0) try b.tnumWidth(c, failure, 11, b.weight(570)) else 0;
    const logos = 15 + 11 * b.num(summary.brands.len -| 1);
    const cw = try b.tnumWidth(c, count, 11, b.weight(570));
    const full_w = 5 + logos + 5 + cw + fw + 7;
    const width: f32 = if (area.w >= full_w + 44) full_w else 25;
    const pill = rect(area.right() - width, area.y + (area.h - 22) / 2, width, 22);
    const hit = try c.control(key, pill, true);
    if (hit.clicked) {
        agents.toggleForRun(f, run_id);
        try f.emit(.{ .set_subagents_pane = f.s.subagent_drawer.open });
        c.requestFrame();
    }
    const active = f.s.subagent_drawer.open;
    const p = c.palette;
    const ink = if (active) p.accent else if (summary.failed > 0) p.fail_accent else if (summary.running > 0) p.run_accent else p.text_muted;
    const opacity: f32 = if (active) 0.13 else if (summary.failed > 0) 0.10 else if (summary.running > 0) 0.09 else 0;
    const fill = if (!active and hit.hovered) p.surface_hover else b.ui.theme.withAlpha(ink, opacity);
    try c.border(pill, 7, fill, if (hit.focused and c.focus_visible) p.focus else b.ui.theme.withAlpha(ink, if (active) 0.32 else 0), 1);
    const n = if (width == full_w) summary.brands.len else @min(1, summary.brands.len);
    for (summary.brands.ids[0..n], 0..) |runtime, i| {
        const tile = rect(pill.x + 5 + 11 * b.num(i), pill.y + 3.5, 15, 15);
        try c.border(tile, 7.5, p.panel_opaque, p.border_subtle, 1);
        try agents.paintBrand(c, runtime.id(), b.live_shimmer.centered(tile, 10));
    }
    if (width == full_w) {
        const x = pill.x + 5 + logos + 5;
        try b.composer.drawTnumLabel(c, rect(x, pill.y, cw, pill.h), count, 11, b.weight(570), false, ink);
        if (fw > 0) try b.composer.drawTnumLabel(c, rect(x + cw, pill.y, fw, pill.h), failure, 11, b.weight(570), false, p.fail_accent);
    }
    return rect(area.x, area.y, @max(0, pill.x - 6 - area.x), area.h);
}

fn liveSubagentChip(f: *b.Frame, area: b.R) !b.R {
    const run_id = f.run.?.ID;
    return subagentChip(f, b.keyId(b.id("trace.subagents"), run_id), area, f.s.timeline.live_agents, run_id);
}

const TextMorph = struct { current: []u8, previous: ?[]u8 = null, changed: f64 = 0 };

fn traceText(f: *b.Frame, key: u64, r: b.R, text: []const u8, size: f32, weight: w.FontWeight, ink: w.Color, moving: bool, shimmer: bool) !void {
    const c = f.c;
    if (r.intersect(c.layer.clip).isEmpty()) return;
    const a = f.s.allocator;
    const slot = try f.s.timeline.morphs.getOrPut(a, key);
    if (!slot.found_existing) {
        errdefer _ = f.s.timeline.morphs.remove(key);
        slot.value_ptr.* = .{ .current = try a.dupe(u8, text) };
    }
    const m = slot.value_ptr;
    if (!b.same(m.current, text)) {
        const next = try a.dupe(u8, text);
        if (m.previous) |old| a.free(old);
        m.previous = m.current;
        m.current = next;
        m.changed = c.now;
    }
    var progress: f32 = 1;
    if (m.previous) |old| {
        if (moving and motionAllowed(f) and c.now - m.changed < 0.18) {
            progress = @floatCast(b.core.motion.Easing.sample(.easeOut, std.math.clamp((c.now - m.changed) / 0.18, 0, 1)));
            const out_r = rect(r.x, r.y - 3.0 * progress, r.w, r.h);
            try c.labelWeight(out_r, old, size, weight, b.ui.theme.withAlpha(ink, ink[3] * (1 - progress)), false);
            if (!c.paused()) c.animateAmbient();
        } else {
            a.free(old);
            m.previous = null;
        }
    }
    const color = b.ui.theme.withAlpha(ink, ink[3] * progress);
    const in_r = if (progress < 1) rect(r.x, r.y + 4.0 * (1 - progress), r.w, r.h) else r;
    if (shimmer and moving) {
        try b.live_shimmer.paintShimmerLabel(f, b.keyId(key, "shine"), in_r, text, size, weight, color, true);
    } else if (shimmer) {
        try b.composer.drawTnumLabel(c, in_r, text, size, weight, false, color);
    } else try c.labelWeight(in_r, text, size, weight, color, false);
}

fn avatarStrip(f: *b.Frame, x: *f32, area: b.R, item: Activity, moving: bool) !void {
    if (item.phase != .tool_wait) return;
    const avatars = f.s.timeline.live_agents.avatars;
    x.* += 3;
    for (avatars.ids[0..avatars.len]) |runtime| {
        if (x.* + 21 > area.right()) break;
        x.* += 3;
        try agents.paintSubagentAvatar(f, rect(x.*, area.y + (area.h - 18) / 2, 18, 18), runtime.id(), moving);
        x.* += 18;
    }
}

fn traceDetail(f: *b.Frame, key: u64, x: f32, head: b.R, item: Activity, size: f32, moving: bool) !void {
    if (head.right() - x <= 24) return;
    if (item.detail.len != 0) try f.c.label(rect(x + 3, head.y, 8, head.h), "·", 11.5, b.ui.theme.withAlpha(f.c.palette.text_subtle, 0.65), true);
    try traceText(f, b.keyId(key, "detail"), rect(x + 15, head.y, head.right() - x - 15, head.h), item.detail, size, .regular, f.c.palette.text_subtle, moving, false);
}

const activity_height = 26;
const activity_slot = activity_height + 14;

// Only a reply that was actually painted live can hand off to a receipt.
// Keep identities and clocks, never pointers into the previous snapshot.
const ReplyFinish = struct {
    key: u64,
    label: u64,
    stopped: ?f64 = null,
    settled: ?f64 = null,
    receipt: ?f64 = null,

    const duration = 0.22;
    const travel = 17;
    const Pose = struct {
        outgoing: f32 = 0,
        incoming: f32 = 1,
        receipt_from: f32 = 6,

        fn height(p: Pose, target: f32) f32 {
            return p.receipt_from + (target - p.receipt_from) * p.incoming;
        }
    };

    fn progress(now: f64, start: f64, seconds: f64) f32 {
        return @floatCast(b.core.motion.Easing.sample(.easeInOut, std.math.clamp((now - start) / seconds, 0, 1)));
    }

    fn sample(f: *b.Frame, g: Segment, revealing: bool, has_usage: bool) Pose {
        const s = &f.s.timeline;
        if (g.live or g.activity_footer or s.reply_finish == null or s.reply_finish.?.key != g.key) return .{};
        const m = &s.reply_finish.?;
        const c = f.c;
        if (m.stopped == null) m.stopped = c.now;
        // A short answer can complete while its first line is still unfolding.
        const entering = if (s.arrival_times.get(g.key)) |at| c.now - at < 0.18 else false;
        if (!revealing and !entering and m.settled == null) m.settled = c.now;
        if (m.settled == null) {
            if (entering) c.animate();
            return .{ .outgoing = 1, .incoming = 0, .receipt_from = activity_height };
        }
        const start = m.settled.?;
        const u = progress(c.now, start, duration);
        // Usage can arrive in a later snapshot. Grow from the current height
        // without replaying the spinner.
        if (has_usage and m.receipt == null) m.receipt = c.now;
        const receipt_at = m.receipt orelse start;
        const incoming = progress(c.now, receipt_at, duration);
        if (incoming < 1) c.animate();
        if (incoming >= 1 and has_usage) s.reply_finish = null;
        return .{
            .outgoing = 1 - u,
            .incoming = incoming,
            .receipt_from = activity_height - (activity_height - 6) * progress(receipt_at, start, duration),
        };
    }
};

fn compactionDivider(f: *b.Frame, area: b.R) !void {
    const c = f.c;
    const text = b.telemetry.compactionLabel(f);
    const width = @min(area.w, 2 + try b.tnumWidth(c, text, 12.5, .medium));
    const label = rect(area.x + (area.w - width) / 2, area.y, width, area.h);
    const line = (area.w - width) / 2 - 12;
    if (line > 0) {
        const y = area.y + area.h / 2;
        try c.divider(rect(area.x, y, line, 1));
        try c.divider(rect(label.right() + 12, y, line, 1));
    }
    const moving = !c.scheduler.reduce_motion and !b.ui.theme.system_high_contrast and b.isAnimatingRun(f, f.run);
    if (!moving) return c.labelWeight(area, text, 12.5, .medium, c.palette.text, true);
    try b.live_shimmer.paintShimmerLabel(f, b.keyId(b.id("compaction.shimmer"), f.thread.ID), label, text, 12.5, .medium, c.palette.text, true);
}

fn liveStatus(f: *b.Frame, head: b.R, standalone: bool, reply_key: ?u64) !void {
    const c = f.c;
    const key = b.keyId(b.id("trace.now.label"), f.run.?.ID);
    if (standalone) try c.region(b.keyId(b.id("trace.now"), f.run.?.ID), head, false, .default);
    if (f.s.timeline.compacting) return compactionDivider(f, try liveSubagentChip(f, head));
    const item = try tailActivity(f);
    const waiting = item.phase == .approval or item.phase == .confirm or !b.isAnimatingRun(f, f.run);
    if (reply_key) |id| {
        f.s.timeline.reply_finish = if (!waiting and item.phase == .streaming and !c.paused() and !c.instant_transition and !head.intersect(c.layer.clip).isEmpty())
            .{ .key = id, .label = key }
        else
            null;
    }
    const area = try liveSubagentChip(f, head.inset(.{ .left = if (waiting) 10 else 0 }));
    if (waiting) try c.box(rect(head.x, head.y, 2, head.h), 0, c.palette.wait_accent);
    try paintStatusLabel(f, key, area, item, waiting);
}

fn paintStatusLabel(f: *b.Frame, key: u64, area: b.R, item: Activity, waiting: bool) !void {
    const c = f.c;
    // Keep the emblem, baseline and action strip aligned with a live tool header.
    const glyph: w.IconId = if (waiting) .clock else if (item.phase == .thinking) .brain else .loader;
    try b.live_shimmer.paintActivity(f, rect(area.x, area.y + (area.h - 20) / 2, 20, 20), 13.5, glyph, !waiting);
    const label_offset = 28;
    const weight: w.FontWeight = .medium;
    const width = @min(@max(0, area.w - label_offset), 2 + try b.tnumWidth(c, item.verb, 12.5, weight));
    const lead = rect(area.x + label_offset, area.y, width, area.h);
    try traceText(f, key, lead, item.verb, 12.5, weight, if (waiting) c.palette.wait_accent else c.palette.text_muted, !waiting, true);
    var x = lead.right();
    try avatarStrip(f, &x, area, item, !waiting);
    try traceDetail(f, key, x, area, item, 12, !waiting);
}

fn paintOutgoingReply(f: *b.Frame, head: b.R, pose: ReplyFinish.Pose, has_usage: bool) !void {
    const c = f.c;
    const m = f.s.timeline.reply_finish orelse return;
    const first = c.scene.items.items.len;
    const clip = c.scene.clips.items.len;
    try paintStatusLabel(f, m.label, head, replying(f), false);
    // Keep the two baselines a line apart. Without usage, the shrinking
    // row already moves the text, so fade in place.
    const rise = if (has_usage) ReplyFinish.travel * pose.incoming else 0;
    c.scene.applyPoseAndOpacity(first, clip, 0, -rise * c.scale, 1, 1, 0, 0, pose.outgoing);
}

const ToolArrival = struct {
    group: u64,
    at: f64,
    const duration = 0.24;

    fn finished(self: ToolArrival, now: f64) bool {
        return now - self.at >= duration;
    }

    fn progress(self: ToolArrival, now: f64) f32 {
        return @floatCast(b.core.motion.Easing.sample(.disclosureOpen, std.math.clamp((now - self.at) / duration, 0, 1)));
    }
};

const ToolFlip = struct {
    group: u64,
    from_key: u64,
    to_key: u64,
    at: f64,
    const duration = 0.28;

    fn finished(self: ToolFlip, now: f64) bool {
        return now - self.at >= duration;
    }

    fn progress(self: ToolFlip, now: f64) f32 {
        return @floatCast(b.core.motion.Easing.sample(.disclosureOpen, std.math.clamp((now - self.at) / duration, 0, 1)));
    }
};

fn sameToolRunInfo(a: tools.ToolInfo, a_sub: bool, b_info: tools.ToolInfo, b_sub: bool) bool {
    if (a_sub or b_sub) return false;
    if (a.category != b_info.category) return false;
    return switch (a.category) {
        .search => a.listing == b_info.listing,
        .web, .mcp, .other => b.same(a.verb_en, b_info.verb_en),
        else => true,
    };
}

fn sameToolRun(a: *const CachedToolMeta, b_tm: *const CachedToolMeta) bool {
    return sameToolRunInfo(a.asToolInfo(), a.is_subagent, b_tm.asToolInfo(), b_tm.is_subagent);
}

fn toolStepKey(f: *b.Frame, e: b.p.Entry) u64 {
    return w.childId(entryKey(f.store.active_thread, e), b.id("trace.step"));
}

fn toolRowsHeight(f: *b.Frame, g: Segment) f32 {
    const rows = if (g.rows > 0) g.rows else g.calls;
    var h = 28 * b.num(rows);
    for (f.s.timeline.tool_arrivals.values()) |arrival| {
        if (arrival.group == g.key) h -= 28 * (1 - arrival.progress(f.c.now));
    }
    return @max(0, h);
}

fn toolHeight(f: *b.Frame, g: Segment) f32 {
    const s = &f.s.timeline;
    const header = if (g.live) activity_height * statusProgress(f, g) else activity_height;
    const fold = s.turnFoldProgress(g.key, stepOpen(f, g));
    if (fold <= 0.001) return header;
    return header + (toolRowsHeight(f, g) + (s.disclosure_heights.get(g.key) orelse 0)) * fold;
}

fn statusProgress(f: *b.Frame, group: ?Segment) f32 {
    const c = f.c;
    const s = &f.s.timeline;
    const bot_typing = f.s.bot_active and group == null;
    // The active run owns the status strip entrance (`s.tail_at`), so handing off from
    // `show_now`, an assistant `activity_footer`, or a reasoning block into a new tool
    // group keeps the 26 DIP header solid without a 1-frame collapse/blink.
    const raw = std.math.clamp((c.now - s.tail_at) / @as(f64, 0.26), 0, 1);
    if (raw >= 1 or c.scheduler.reduce_motion or !motionAllowed(f) or !s.list.following_bottom or (group != null and (s.step_choice.get(group.?.key) orelse false))) return 1;
    return @floatCast(b.core.motion.Easing.sample(if (bot_typing) .easeOutCubic else .disclosureOpen, raw));
}

fn nowRowHeight(f: *const b.Frame) f32 {
    return if (f.s.bot_active) bot_typing_height else activity_height;
}

fn unfoldStatus(f: *b.Frame, r: b.R, group: ?Segment) !f32 {
    const c = f.c;
    const s = &f.s.timeline;
    if (f.s.bot_active and group == null) {
        const raw = std.math.clamp((c.now - s.tail_at) / 0.26, 0, 1);
        if (raw >= 1 or c.paused() or c.instant_transition or c.scheduler.reduce_motion or !motionAllowed(f) or !s.list.following_bottom) {
            return botTypingBubble(f, r);
        }
        const height = bot_typing_height * @as(f32, @floatCast(b.core.motion.Easing.sample(.easeOutCubic, raw)));
        const first = c.scene.items.items.len;
        const first_clip = c.scene.clips.items.len;
        _ = try botTypingBubble(f, r);
        const pose = botTypingPopPose(raw);
        c.scene.applyPoseAndOpacity(first, first_clip, 0, pose.dy * c.scale, pose.scale, pose.scale, (r.x + imessage_tail_inset - 4) * c.scale, (r.y + 33) * c.scale, pose.opacity);
        c.animate();
        return height;
    }
    const u = statusProgress(f, group);
    if (u >= 1) {
        if (group) |g| _ = s.arrival_times.remove(g.key);
        return if (group) |g| toolSegment(f, g, r) else nowLine(f, r);
    }
    const height = if (group) |g| toolHeight(f, g) else nowRowHeight(f) * u;
    const clip = c.layer.clip;
    c.layer.clip = clip.intersect(rect(r.x, r.y, r.w, height));
    defer c.layer.clip = clip;
    if (!c.paused()) c.animate();
    if (c.layer.clip.isEmpty()) return height;
    try c.scene.pushClip(c.pixels(c.layer.clip), 0);
    defer c.scene.popClip() catch unreachable;
    const first = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    _ = if (group) |g| try toolSegment(f, g, r) else try nowLine(f, r);
    const opacity = @min(1, u * 1.25);
    c.scene.applyPoseAndOpacity(first, first_clip, 0, (1 - u) * 10 * c.scale, 1, 1, 0, 0, opacity);
    return height;
}

fn nowLine(f: *b.Frame, r: b.R) !f32 {
    if (f.s.bot_active) return botTypingBubble(f, r);
    const head = rect(r.x, r.y, r.w, activity_height);
    try liveStatus(f, head, true, null);
    return head.h;
}

fn traceLabel(c: *b.C, r: b.R, bytes: []const u8, size: f32, ink: w.Color) !void {
    if (r.isEmpty()) return;
    var layout_ref = try c.text.layoutLinesReadOnly(c.temp(), bytes, .{ .px = size * c.scale, .tnum = true, .weight = .medium }, r.w * c.scale, .none, true);
    defer layout_ref.deinit();
    const layout = layout_ref.get();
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

fn workTimeLabel(f: *b.Frame, seconds: i64, live: bool) ![]const u8 {
    const total: u64 = @intCast(@max(0, seconds));
    const prefix = f.s.tr(if (live) "Working for" else "Worked for", "已工作");
    const h = total / 3600;
    const m = (total / 60) % 60;
    const s = total % 60;
    if (h > 0) return std.fmt.allocPrint(f.c.temp(), "{s} {d}:{d:0>2}:{d:0>2}", .{ prefix, h, m, s });
    if (m > 0) return std.fmt.allocPrint(f.c.temp(), "{s} {d}:{d:0>2}", .{ prefix, m, s });
    return if (f.s.language == .en)
        std.fmt.allocPrint(f.c.temp(), "{s} {d}s", .{ prefix, s })
    else
        std.fmt.allocPrint(f.c.temp(), "{s} {d} 秒", .{ prefix, s });
}

fn timeLabel(f: *b.Frame, seconds: i64, en: []const u8, zh: []const u8) ![]const u8 {
    const total: u64 = @intCast(@max(0, seconds));
    if (total < 60) {
        return if (f.s.language == .en)
            std.fmt.allocPrint(f.c.temp(), "{s} {d} second{s}", .{ en, total, if (total == 1) "" else "s" })
        else
            std.fmt.allocPrint(f.c.temp(), "{s} {d} 秒", .{ zh, total });
    }
    const h = total / 3600;
    const m = (total / 60) % 60;
    const s = total % 60;
    if (h > 0) {
        return if (f.s.language == .en)
            std.fmt.allocPrint(f.c.temp(), "{s} {d}h {d:0>2}m {d:0>2}s", .{ en, h, m, s })
        else
            std.fmt.allocPrint(f.c.temp(), "{s} {d} 小时 {d:0>2} 分 {d:0>2} 秒", .{ zh, h, m, s });
    }
    return if (f.s.language == .en)
        std.fmt.allocPrint(f.c.temp(), "{s} {d}m {d:0>2}s", .{ en, m, s })
    else
        std.fmt.allocPrint(f.c.temp(), "{s} {d} 分 {d:0>2} 秒", .{ zh, m, s });
}

fn startTurnFold(f: *b.Frame, key: u64, open: bool) !void {
    try beginFold(f, key, open, .automatic);
}

fn beginFold(f: *b.Frame, key: u64, open: bool, source: enum { automatic, header }) !void {
    const c = f.c;
    const s = &f.s.timeline;
    const target: f64 = if (open) 1 else 0;
    const cur: f64 = s.turnFoldProgress(key, !open);
    const snap = c.paused() or c.instant_transition or c.scheduler.reduce_motion;
    const dur: f64 = if (snap) 0 else if (open) 0.26 else 0.28;
    const ease: b.core.motion.Easing = if (open) .disclosureOpen else .easeInOutCubic;
    var tw = b.core.motion.Tween.init(if (snap) target else cur, target, dur, ease);
    // A clicked turn can span many screens. Ease in from rest and shorten
    // partial reversals without changing automatic folds or tool animations.
    if (source == .header and tw.active) {
        tw.retargetProportional(target, dur, 0.08, .{ .cubicBezier = .{ .x1 = 0.32, .y1 = 0, .x2 = 0.28, .y2 = 1 } });
    }
    // A tool may arrive while the reasoning pacer is still revealing the
    // next paragraph. Collapse from the visible height, never the unseen text.
    var limit: ?f32 = null;
    if (!open and source == .automatic) {
        if (s.reply_wrap) |wrap| {
            if (wrap.key == key) limit = wrap.visible(c.scale);
        }
    }
    const interactive = source == .header;
    try s.turn_folds.put(f.s.allocator, key, .{ .tween = tw, .open = open, .interactive = interactive, .reasoning_limit = limit });
    if (tw.active and !c.paused()) {
        if (interactive) c.animate() else c.animateAmbient();
    }
}

fn stepTurnFolds(f: *b.Frame) void {
    const c = f.c;
    const s = &f.s.timeline;
    if (s.turn_folds.count() == 0) return;
    var done_closed: [16]u64 = undefined;
    var done_count: usize = 0;
    var done_open: [16]u64 = undefined;
    var done_open_count: usize = 0;
    var it = s.turn_folds.iterator();
    while (it.next()) |entry| {
        const tf = entry.value_ptr;
        const was_active = tf.tween.active;
        if (c.paused() or c.instant_transition or c.scheduler.reduce_motion) {
            tf.tween.snap();
        } else {
            _ = tf.tween.step(c.dt);
        }
        if (tf.tween.active) {
            if (!c.paused()) {
                if (tf.interactive) c.animate() else c.animateAmbient();
            }
        } else if (!tf.open and done_count < done_closed.len) {
            done_closed[done_count] = entry.key_ptr.*;
            done_count += 1;
        } else if (tf.open and !was_active and done_open_count < done_open.len) {
            done_open[done_open_count] = entry.key_ptr.*;
            done_open_count += 1;
        }
    }
    for (done_open[0..done_open_count]) |k| _ = s.turn_folds.remove(k);
    if (done_count > 0) {
        for (done_closed[0..done_count]) |k| _ = s.turn_folds.remove(k);
        s.revision = null;
    }
}

fn turnHeader(f: *b.Frame, g: Segment, r: b.R) !f32 {
    const c = f.c;
    const head = rect(r.x, r.y, r.w, 32);
    if (g.expandable) {
        if ((try c.control(g.key, head, true)).clicked) {
            const s = &f.s.timeline;
            const choices = if (g.live) &s.live_collapsed else &s.expanded;
            try toggle(choices, f, g.key);
            const open = if (g.live) !choices.contains(g.key) else choices.contains(g.key);
            try beginFold(f, g.key, open, .header);
            s.list.following_bottom = false;
            s.revision = null;
        }
    } else try c.region(g.key, head, false, .default);
    const first = c.scene.items.items.len;
    const clip = c.scene.clips.items.len;
    const seconds: i64 = if (g.live)
        @intFromFloat(@max(0, c.now - f.s.timeline.observed_start))
    else
        @divTrunc(g.duration_us, 1000000);
    const open = if (g.live) !f.s.timeline.live_collapsed.contains(g.key) else f.s.timeline.expanded.contains(g.key);
    try turnLine(f, g, head, if (g.runtime != .unknown) g.runtime.id() else assistantRuntime(f, ""), if (g.live or g.duration_us > 0) seconds else null, f.s.timeline.turnFoldProgress(g.key, open));
    const age = c.now - f.s.timeline.header_start;
    if (g.live and age >= 0 and age < 0.22 and !c.instant_transition and !c.paused() and b.isAnimatingRun(f, f.run)) {
        const u: f32 = @floatCast(b.core.motion.Easing.sample(.softEase, age / 0.22));
        c.scene.applyPoseAndOpacity(first, clip, 0, 6 * (1 - u) * c.scale, 1, 1, 0, 0, u);
        if (!c.paused()) c.animateAmbient();
    }
    return head.h;
}

fn turnLine(f: *b.Frame, g: Segment, r: b.R, rt: []const u8, seconds: ?i64, progress: f32) !void {
    const c = f.c;
    const p = c.palette;
    const mark = rect(r.x + 5.25, r.y + 6.25, 13.5, 13.5);
    if (rt.len == 0) try c.kephalMark(mark) else try agents.paintBrand(c, rt, mark);
    const timed = seconds != null;
    const label = if (timed)
        try workTimeLabel(f, seconds.?, g.live)
    else if (g.calls > 0)
        try countLabel(f, .tools, g.calls)
    else if (g.notes > 0)
        try countLabel(f, .thoughts, g.notes)
    else
        f.s.tr("Worked", "已工作");
    var right_edge = r.right();
    if (!g.live and g.subagents.total > 0) {
        const seg_run = if (g.start < f.store.timeline.len) f.store.timeline[g.start].RunID else "";
        const available = try subagentChip(f, b.keyId(g.key, "subagents"), rect(r.x, r.y, right_edge - r.x, 26), g.subagents, seg_run);
        right_edge = available.right();
    }
    const bar = rect(r.x, r.y, @max(0, right_edge - r.x - 18), 26);
    const width = @min(@max(0, bar.w - 28), 2 + try b.tnumWidth(c, label, 12, b.weight(540)));
    const lead = rect(r.x + 28, r.y, width, 26);
    if (g.live) {
        // Keep the animation and any truncated label attached to the turn across ticks.
        try b.live_shimmer.paintShimmerLabel(f, b.keyId(g.key, "turn.shimmer"), lead, label, 12, b.weight(540), p.text_muted, b.isAnimatingRun(f, f.run));
    } else {
        try b.composer.drawTnumLabel(c, lead, label, 12, b.weight(540), false, p.text_muted);
    }
    var x = lead.right();
    if (!g.live or !timed) {
        if (timed and g.calls > 0) try meta(f, &x, bar, try countLabel(f, .tools, g.calls), p.text_muted);
        if (g.edits > 0) try meta(f, &x, bar, try countLabel(f, .edits, g.edits), p.text_muted);
        if ((timed or g.calls > 0) and g.notes > 0) try meta(f, &x, bar, try countLabel(f, .thoughts, g.notes), p.text_muted);
    }
    if (g.expandable) try b.live_shimmer.paintChevron(c, rect(x + 3, r.y + 7, 12, 12), progress);
    if (g.started_at_us) |us| {
        const head_hovered = c.hovered == g.key or (!g.live and g.subagents.total > 0 and c.hovered == b.keyId(g.key, "subagents"));
        const show_start = !f.s.timeline.suppress_row_hover and c.layout.focus_trap == null and head_hovered;
        const time_op = try c.tween(b.keyId(g.key, "turn.time.fade"), if (show_start) 1 else 0, 0.14, .easeOut);
        if ((show_start and time_op < 0.999) or (!show_start and time_op > 0.001)) f.s.timeline.live_row_painted = true;
        if (time_op > 0.01) {
            const left_end = x + (if (g.expandable) @as(f32, 20) else @as(f32, 8));
            const right_pad: f32 = if (!g.live and g.subagents.total > 0) 8 else 2;
            const avail_w = right_edge - right_pad - left_end;
            const time_label = try formatLocalTimestamp(c.temp(), us);
            if (time_label.len > 0 and avail_w > 0) {
                const tw = 2 + try b.tnumWidth(c, time_label, 11.5, .regular);
                if (tw <= avail_w) {
                    const ink = b.ui.theme.withAlpha(p.text_subtle, p.text_subtle[3] * time_op);
                    try b.composer.drawTnumLabel(c, rect(right_edge - right_pad - tw, r.y, tw, 26), time_label, 11.5, .regular, false, ink);
                }
            }
        }
    }
    // Avoid two consecutive rules when the compaction strip follows the timer.
    if (!g.live or !f.s.timeline.compacting or (g.expandable and !f.s.timeline.live_collapsed.contains(g.key)))
        try c.divider(rect(r.x, r.y + 31, r.w, 1));
}

fn toolHeader(f: *b.Frame, g: Segment, r: b.R) !void {
    const c = f.c;
    const s = &f.s.timeline;
    const strip = rect(r.x, r.y, r.w, activity_height);
    const active = g.live or (s.reply_intro != null and s.reply_intro.?.source == g.key);
    var head = if (active) try liveSubagentChip(f, strip.inset(.{ .left = 4 })) else strip;
    if (g.subagents.total > 0 and (!active or g.subagents.total != s.live_agents.total)) {
        const seg_run = if (g.start < f.store.timeline.len) f.store.timeline[g.start].RunID else "";
        head = try subagentChip(f, b.keyId(g.key, "subagents"), head, g.subagents, seg_run);
    }
    const hit = try c.control(g.key, head, true);
    if (hit.clicked) try chooseStep(f, g);
    const open = stepOpen(f, g);
    // prepare() steps the fold tween, so the paint and the tail measure read the same value.
    const progress = s.turnFoldProgress(g.key, open);
    const icon = rect(if (active) head.x else head.x + 2, head.y + 3, 20, 20);
    const count = try countLabel(f, .tools, g.calls);
    const item: Activity = if (active) try tailActivity(f) else .{ .phase = .tool_shell, .verb = count };
    const label = item.verb;
    const moving = b.isAnimatingRun(f, f.run) and item.phase != .approval and item.phase != .confirm;
    if (active) {
        try b.live_shimmer.paintActivity(f, icon, 13.5, if (moving) .loader else .clock, moving);
    } else try b.live_shimmer.paintGlyph(c, .wrench, icon.inset(.all(3.25)), c.palette.icon_muted);
    const bar = rect(head.x, head.y, head.w - 18, head.h);
    const weight: w.FontWeight = if (active) .medium else b.weight(450);
    const width = @min(@max(0, bar.w - 28), 2 + try b.tnumWidth(c, label, 12.5, weight));
    const lead = rect(head.x + 28, head.y, width, head.h);
    if (active) try traceText(f, b.keyId(b.id("trace.now.label"), f.run.?.ID), lead, label, 12.5, weight, if (moving) c.palette.text_muted else c.palette.wait_accent, moving, true) else try b.composer.drawTnumLabel(c, lead, label, 12.5, weight, false, c.palette.text_muted);
    var x = lead.right();
    if (active) {
        try avatarStrip(f, &x, bar, item, moving);
        try meta(f, &x, bar, count, c.palette.text_muted);
        if (g.edits > 0) try meta(f, &x, bar, try countLabel(f, .edits, g.edits), c.palette.text_muted);
    }
    if (active and !open and item.detail.len != 0 and bar.right() - x > 40) {
        try traceDetail(f, g.key, x, bar, item, 11.5, moving);
        x += @min(bar.right() - x, 15 + try b.textWidth(c, item.detail, 11.5, .regular));
    }
    try b.live_shimmer.paintChevron(c, rect(x + 2, r.y + 7, 12, 12), progress);
}

fn toolSegment(f: *b.Frame, g: Segment, r: b.R) !f32 {
    const c = f.c;
    const s = &f.s.timeline;
    try toolHeader(f, ReplyIntro.incomingTool(s, g.key) orelse g, r);
    const open = stepOpen(f, g);
    const progress = s.turnFoldProgress(g.key, open);
    if (!open and progress <= 0.001) return activity_height;
    const body = rect(r.x, r.y + activity_height, r.w, 0);
    const reveal = try ToolReveal.begin(c, body, progress);
    defer reveal.end(c);
    const extra = try steps(f, g, body, open);
    // Cache only the extra space taken by call lists and output. Live row heights
    // change every frame, including before the bottom anchor is measured.
    try s.disclosure_heights.put(f.s.allocator, g.key, extra);
    return activity_height + reveal.height(c, toolRowsHeight(f, g) + extra);
}

// Measure the real output once, then clip the recorded draw commands to the
// same animated height that moves the following rows. Output can grow mid-fold.
const ToolReveal = struct {
    body: b.R,
    progress: f32,
    first_item: usize,
    clip: usize,
    hit_clip: ?b.R,

    fn begin(c: *b.C, body: b.R, progress: f32) !ToolReveal {
        const reveal = ToolReveal{
            .body = body,
            .progress = progress,
            .first_item = c.scene.items.items.len,
            .clip = c.scene.clips.items.len,
            .hit_clip = c.layer.hit_clip,
        };
        if (progress < 1) {
            try c.scene.pushClip(c.pixels(c.layer.clip), 0);
            // Keep the header clickable for reversals, but not hidden child controls.
            c.layer.hit_clip = rect(0, 0, 0, 0);
        }
        return reveal;
    }

    fn height(self: ToolReveal, c: *b.C, full_h: f32) f32 {
        return self.heightWithSlide(c, full_h, -8);
    }

    fn heightWithSlide(self: ToolReveal, c: *b.C, full_h: f32, offset: f32) f32 {
        if (self.progress >= 1) return full_h;
        const h = full_h * self.progress;
        const r = self.body;
        c.scene.updateClipRect(self.clip, c.pixels(rect(r.x, r.y, r.w, h)));
        const slide = offset * (1 - self.progress) * c.scale;
        c.scene.applyPoseAndOpacity(self.first_item, self.clip + 1, 0, slide, 1, 1, 0, 0, std.math.clamp(self.progress * 1.25, 0, 1));
        return h;
    }

    fn end(self: ToolReveal, c: *b.C) void {
        if (self.progress >= 1) return;
        c.layer.hit_clip = self.hit_clip;
        c.scene.popClip() catch unreachable;
    }
};

fn toggleInspection(f: *b.Frame, key: u64) !void {
    const s = &f.s.timeline;
    const slot = try s.inspected.getOrPutValue(f.s.allocator, key, b.core.motion.Tween.init(0, 0, 0, .disclosureOpen));
    const tw = slot.value_ptr;
    const open = tw.to == 0;
    tw.retargetProportional(if (open) 1 else 0, if (open) 0.24 else 0.19, 0.05, if (open) .disclosureOpen else .easeInOutCubic);
    s.content_version +%= 1;
    if (open and f.c.layer.wheel != b.id("subagent.drawer.scroll")) s.list.following_bottom = false;
    f.c.requestFrame();
}

fn inspectDeferred(f: *b.Frame, key: u64, area: b.R, cache: anytype, read_path: []const u8) !f32 {
    const c = f.c;
    const pal = c.palette;
    const row_data = cache.rows.items[0];
    const view_label = if (cache.original_open) f.s.tr("Preview", "预览") else f.s.tr("View original", "查看原文");
    const tw = @min(area.w, 26 + try b.textWidth(c, view_label, 12.5, .medium));
    if ((try w.button(c, b.keyId(key, "original"), rect(area.x, area.y + 2, tw, 24), .{ .label = view_label, .variant = .ghost })).clicked) {
        cache.original_open = !cache.original_open;
        f.s.timeline.content_version +%= 1;
        c.requestFrame();
    }
    const body = rect(area.x, area.y + 28, area.w, 0);
    if (!cache.original_open) {
        const original = try tools.classifyIn(c.temp(), row_data);
        const h = try inspect(f, key, body, row_data, original, read_path);
        if (f.s.timeline.read_cards.entries.getPtr(key)) |card| card.deferred = true;
        return 28 + h;
    }
    const current = cache.outputPage() orelse return 28;
    const left = rect(area.right() - 54, area.y + 2, 24, 24);
    const right = rect(area.right() - 26, area.y + 2, 24, 24);
    const prev = try w.iconButton(c, b.keyId(key, "original.prev"), left, .chevron_left, .{ .disabled = cache.output_index == 0 });
    const next = try w.iconButton(c, b.keyId(key, "original.next"), right, .chevron_right, .{ .disabled = cache.output_index + 1 >= current.count });
    if (prev.clicked or next.clicked) {
        cache.output_index = if (prev.clicked) cache.output_index -| 1 else @min(cache.output_index + 1, current.count - 1);
        f.s.timeline.content_version +%= 1;
        c.requestFrame();
    }
    const page = cache.outputPage() orelse return 28;
    const field = switch (page.field) {
        .command => f.s.tr("Command", "命令"),
        .text => f.s.tr("Text", "正文"),
        .head => f.s.tr("Output start", "输出开头"),
        .tail => f.s.tr("Output end", "输出结尾"),
    };
    const count = try std.fmt.allocPrint(c.temp(), "{s}   {d} / {d}", .{ field, cache.output_index + 1, page.count });
    const avail = left.x - area.x - tw - 8;
    if (avail > 12) try c.labelStyled(rect(area.x + tw + 4, area.y + 2, avail, 24), count, .{ .px = 11.5, .tnum = true, .color = pal.text_muted, .align_x = .right });
    const safe_original = try tools.redactBase64Images(c.temp(), page.bytes);
    var layout = try c.text.wrapLines(c.temp(), safe_original, .{ .px = 12.5 * c.scale, .mono = true }, @max(1, (body.w - 22) * c.scale), .word, false);
    defer layout.deinit();
    const height = 16 + layout.metrics.height / c.scale;
    try c.border(rect(body.x, body.y + 4, body.w, height), 10, toolOutputBg(pal), b.ui.theme.withAlpha(pal.code_border, 0.85), 1);
    try layout.emitGlyphs(c.scene, (body.x + 11) * c.scale, (body.y + 12) * c.scale, pal.text);
    return 28 + 4 + height + 6;
}

fn inspectionProgress(f: *b.Frame, key: u64, clicked: bool) !f32 {
    const c = f.c;
    const inspected = &f.s.timeline.inspected;
    if (clicked) try toggleInspection(f, key);
    const tw = inspected.getPtr(key) orelse return 0;
    // The time before the click may include several seconds at idle.
    if (c.paused() or c.instant_transition or c.scheduler.reduce_motion) {
        tw.snap();
    } else if (tw.step(if (clicked) 0 else c.dt)) c.animate();
    if (!tw.active and tw.to == 0) {
        _ = inspected.remove(key);
        return 0;
    }
    return @floatCast(tw.value);
}

fn inspectionHeight(f: *b.Frame, key: u64, detail: b.R, e: b.p.Entry, info: tools.ToolInfo, read_path: []const u8, clicked: bool) !f32 {
    const c = f.c;
    const progress = try inspectionProgress(f, key, clicked);
    const tw = f.s.timeline.inspected.get(key) orelse return 0;
    if (e.DetailDeferred == true and (tw.to > 0 or f.store.details.get(e) == .ready)) {
        try f.s.timeline.wanted_details.append(c.temp(), .{ .seq = e.Seq, .id = e.ID });
    }
    if (progress <= 0) return 0;
    const reveal = try ToolReveal.begin(c, detail, progress);
    defer reveal.end(c);
    if (e.DetailDeferred == true) {
        const result = f.store.details.get(e);
        switch (result) {
            .ready => |page| return reveal.height(c, try inspectDeferred(f, key, detail, page, read_path)),
            .loading, .failed => {
                const failed = result == .failed;
                const label = if (failed)
                    f.s.tr("Couldn’t load output. Close and reopen to retry.", "输出加载失败，请折叠后重新展开重试。")
                else
                    f.s.tr("Loading output…", "正在加载输出…");
                try c.labelWeight(rect(detail.x + 8, detail.y, detail.w - 8, 28), label, 12.5, .regular, c.palette.text_muted, false);
                return reveal.height(c, 32);
            },
        }
    }
    return reveal.height(c, try inspect(f, key, detail, e, info, read_path));
}

fn overlaps(a: b.p.Entry, other: b.p.Entry, live: bool) bool {
    const start = timestamp(a.StartedAt) orelse return false;
    const next = timestamp(other.StartedAt) orelse return false;
    const end = timestamp(a.EndedAt) orelse if (live and Status.from(a, live) == .running) std.math.maxInt(i64) else return false;
    const next_end = timestamp(other.EndedAt) orelse if (live and Status.from(other, live) == .running) std.math.maxInt(i64) else return false;
    return @max(start, next) < @min(end, next_end);
}

// Only consecutive paints of the same tool may transition. Historical rows,
// folded groups and off-screen tools start directly at their current state.
const ToolMotion = struct {
    seen: u64 = 0,
    arrival: ?ToolArrival = null,
    from: Phase = .{},
    to: Phase = .{},
    start: f64 = 0,
    reversed: bool = false,

    const duration = 0.22;

    const Phase = struct {
        status: Status = .unknown,
        custom: []const u8 = "",

        fn matches(self: Phase, other: Phase) bool {
            return self.status == other.status and b.same(self.custom, other.custom);
        }
    };

    // A completed transition can share one string between both endpoints.
    fn releaseUnused(self: *const ToolMotion, a: std.mem.Allocator, from: []const u8, to: []const u8) void {
        if (from.ptr != self.from.custom.ptr and from.ptr != self.to.custom.ptr) a.free(from);
        if (to.ptr != from.ptr and to.ptr != self.from.custom.ptr and to.ptr != self.to.custom.ptr) a.free(to);
    }
    fn deinit(self: *ToolMotion, a: std.mem.Allocator) void {
        const empty = ToolMotion{};
        empty.releaseUnused(a, self.from.custom, self.to.custom);
    }

    fn update(self: *ToolMotion, f: *b.Frame, status: Status, raw: []const u8) !f32 {
        const c = f.c;
        const old_from = self.from.custom;
        const old_to = self.to.custom;
        defer self.releaseUnused(f.s.allocator, old_from, old_to);
        // Keep only nonstandard provider labels across snapshot replacement.
        // Known aliases all share the same localized phase.
        var next = Phase{ .status = status, .custom = if (status == .unknown) raw else "" };
        const changed = !self.to.matches(next);
        if (!changed) {
            next = self.to;
        } else if (next.custom.len > 0) {
            next.custom = try f.s.allocator.dupe(u8, next.custom);
        }
        const continuous = self.seen != 0 and c.serial -% self.seen <= 1;
        self.seen = c.serial;
        if (!continuous or c.scheduler.reduce_motion or c.instant_transition or c.paused()) {
            self.from = next;
            self.to = next;
            return 1;
        }
        if (changed) {
            const since_start = std.math.clamp(c.now - self.start, 0, duration);
            if (self.from.matches(next)) {
                // Reverse a pause/resume in place, with no flash at the endpoint.
                self.reversed = !self.reversed;
                self.from = self.to;
                self.start = c.now - (duration - since_start);
            } else {
                // If another update beats the midpoint, fade from the more
                // visible label, not an intermediate state that barely appeared.
                if (since_start >= duration * 0.5) self.from = self.to;
                self.reversed = false;
                self.start = c.now;
            }
            self.to = next;
        }
        const t = std.math.clamp((c.now - self.start) / duration, 0, 1);
        if (self.from.matches(self.to) or t >= 1) {
            self.from = self.to;
            return 1;
        }
        c.animate();
        return @floatCast(b.core.motion.Easing.sample(.disclosureOpen, t));
    }
};

const ToolLabel = struct {
    const Slots = struct { edge: f32, badge_x: f32, target_x: ?f32 };

    // Give longer labels room early on entry and relinquish it late on
    // exit. This is symmetric when a transition changes direction.
    fn slotWidth(from: f32, to: f32, p: f32) f32 {
        const t = if (to > from) 1 - p else p;
        return @max(from, to) - @abs(to - from) * t * t;
    }

    verb: []const u8,
    target: []const u8,
    state: []const u8,
    ink: w.Color,
    weight: w.FontWeight,
    verb_w: f32,
    state_w: f32,
    running: bool,
    failed: bool,

    fn init(f: *b.Frame, info: tools.ToolInfo, status: Status, raw: []const u8, live: bool) !ToolLabel {
        const c = f.c;
        const running = live and status == .running;
        const failed = status == .failed;
        const verb = if (running or status == .complete)
            try info.stepVerb(c.temp(), f.s.language, running)
        else
            f.s.tr(info.verb_en, info.verb_zh);
        const weight = if (running) b.weight(450) else b.weight(420);
        // Primary lifecycle states (completed / running / failed) are expressed
        // directly on the row itself (verb, icon, color) to keep the trailing
        // edge clean for edit diff deltas and auxiliary metadata.
        const state = switch (status) {
            .complete, .running, .failed => "",
            else => status.label(f.s, raw),
        };
        return .{
            .verb = verb,
            .target = if (info.category == .search and !info.listing and status == .complete) "" else info.target,
            .state = state,
            .ink = switch (status) {
                .failed => c.palette.fail_accent,
                .running => c.palette.run_accent,
                .waiting, .paused => c.palette.wait_accent,
                else => c.palette.text_muted,
            },
            .weight = weight,
            .verb_w = 2 + try b.textWidth(c, verb, 12.5, weight),
            .state_w = if (state.len == 0) 0 else 4 + try b.textWidth(c, state, 12, .medium),
            .running = running,
            .failed = failed,
        };
    }

    fn paint(self: ToolLabel, f: *b.Frame, key: u64, tile: b.R, slots: Slots, alpha: f32, dy: f32) !void {
        if (alpha <= 0) return;
        const c = f.c;
        const y = tile.y + dy;
        const width = @min(@max(0, slots.edge - tile.x - 30), self.verb_w);
        const area = rect(tile.x + 26, y, width, tile.h);
        const verb_base = if (self.failed) c.palette.fail_accent else if (self.running) c.palette.run_accent else c.palette.text_muted;
        const target_base = if (self.failed) c.palette.fail_accent else c.palette.text_muted;
        const ink = b.ui.theme.withAlpha(verb_base, alpha * verb_base[3]);
        const target_ink = b.ui.theme.withAlpha(target_base, alpha * target_base[3]);
        {
            // Clip only the fading overhang, without re-shaping the verb
            // with an ellipsis as the file name moves into its final slot.
            const right = slots.target_x orelse slots.edge;
            const clip = area.right() > right;
            if (clip) try c.scene.pushClip(c.pixels(rect(area.x, y, @max(0, right - area.x), tile.h)), 0);
            defer if (clip) c.scene.popClip() catch unreachable;
            if (self.running and !c.scheduler.reduce_motion and b.isAnimatingRun(f, f.run)) {
                try b.live_shimmer.paintShimmerLabel(f, b.keyId(key, "tool.shimmer"), area, self.verb, 12.5, self.weight, ink, true);
            } else {
                try b.composer.drawTnumLabel(c, area, self.verb, 12.5, self.weight, false, ink);
            }
        }
        if (slots.target_x == null) try self.paintTarget(c, tile, slots.edge, tile.x + 30 + width, y, target_ink);
        if (self.state.len > 0) {
            const badge = rect(tile.right() - self.state_w - 5, y, self.state_w, tile.h);
            const clip_badge = badge.x < slots.badge_x;
            if (clip_badge) try c.scene.pushClip(c.pixels(rect(slots.badge_x, y, tile.right() - slots.badge_x, tile.h)), 0);
            defer if (clip_badge) c.scene.popClip() catch unreachable;
            try c.labelWeight(badge, self.state, 12, .regular, b.ui.theme.withAlpha(self.ink, self.ink[3] * alpha), false);
        }
    }

    fn paintTarget(self: ToolLabel, c: *b.C, tile: b.R, edge: f32, x: f32, y: f32, ink: w.Color) !void {
        if (self.target.len == 0) return;
        try c.label(rect(x, y, @max(0, edge - x - 2), tile.h), self.target, 12.5, ink, false);
    }
};

fn paintToolStatus(f: *b.Frame, key: u64, tile: b.R, motion: *ToolMotion, info: tools.ToolInfo, status: Status, e: b.p.Entry, live: bool) !void {
    const c = f.c;
    const p = try motion.update(f, status, e.Status);
    const current = try ToolLabel.init(f, info, status, e.Status, live);
    const old = if (p < 1) try ToolLabel.init(f, info, motion.from.status, motion.from.custom, true) else current;
    const strength = if (current.running) p else if (old.running) 1 - p else 0;
    const failed_strength = if (current.failed) p else if (old.failed) 1 - p else 0;
    const accent = if (strength > 0) b.live_shimmer.breathInk(f, !c.scheduler.reduce_motion and b.isAnimatingRun(f, f.run)) else c.palette.run_accent;
    const base_ink = b.ui.theme.mix(c.palette.icon_muted, accent, strength);
    const ink = b.ui.theme.mix(base_ink, c.palette.fail_accent, failed_strength);
    const size = 13.5 - 4 * p * (1 - p);
    const icon_slot = rect(tile.x + 2, tile.y + 4, 20, 20);
    if (current.running and !c.scheduler.reduce_motion and motionAllowed(f)) {
        const phase = info.livePhase(e.Title);
        const kind = switch (info.category) {
            .mcp, .computer, .other, .plan => .loader,
            else => b.ui.kubai_motion.kindForPhase(phase),
        };
        const time = b.live_shimmer.indicatorTime(f, c.workbench_time);
        try b.live_shimmer.paintTimedIcon(c, kind, b.live_shimmer.centered(icon_slot, 17), time, b.ui.kubai_motion.resolveThemeColors(c.palette, phase), 1, true);
    } else if (current.failed) {
        try b.live_shimmer.paintGlyph(c, .x, b.live_shimmer.centered(icon_slot, size), ink);
    } else {
        var painted_favicon = false;
        if ((info.category == .web or info.category == .browser) and info.site_host.len > 0) {
            if (f.s.images) |*cache| {
                if (try cache.getFavicon(c, info.site_host)) |tex| {
                    const fav_sz: f32 = 14.0 - 3.0 * p * (1.0 - p);
                    const fav_r = b.live_shimmer.centered(icon_slot, fav_sz);
                    if (c.palette.dark) {
                        const bg_r = b.live_shimmer.centered(icon_slot, fav_sz + 2.0);
                        try c.border(bg_r, 4.0, b.ui.theme.rgba(255, 255, 255, 0.10), b.ui.theme.rgba(255, 255, 255, 0.14), 0.75);
                    }
                    try c.scene.image(c.pixels(fav_r), 3.5 * c.scale, tex.handle, .{ 0, 0, 1, 1 }, tex.handle);
                    painted_favicon = true;
                }
            }
        }
        if (!painted_favicon) {
            const read_file = if (info.category == .read and !current.running and !old.running) read_card.stripRangeSuffix(info.target) else "";
            if (read_file.len > 0 and b.rich.file_icons.iconForPath(read_file) != .file_generic) {
                try c.fileIcon(read_file, b.live_shimmer.centered(icon_slot, size));
            } else {
                try b.live_shimmer.paintGlyph(c, info.icon, b.live_shimmer.centered(icon_slot, size), ink);
            }
        }
    }

    const badge_w = ToolLabel.slotWidth(old.state_w, current.state_w, p);
    const badge_x = tile.right() - badge_w - 5;
    var edge = badge_x;
    if (info.category == .edit and !current.failed) {
        const moving = (current.running or old.running) and !c.scheduler.reduce_motion and motionAllowed(f);
        const add = if (moving) try liveDelta(c, b.keyId(key, "add"), info.diff_add) else info.diff_add;
        const del = if (moving) try liveDelta(c, b.keyId(key, "del"), info.diff_del) else info.diff_del;
        const delta_right = if (badge_w > 0) edge - 5 else tile.right() - 8;
        edge = try diffs.deltas(c, delta_right, tile.y + 6, add, del);
    }

    // Keep the command/file on one baseline. Only completed searches fold
    // the operand into their localized sentence and crossfade as a unit.
    const slots = ToolLabel.Slots{
        .edge = edge,
        .badge_x = badge_x,
        .target_x = if (b.same(old.target, current.target)) tile.x + 30 + ToolLabel.slotWidth(old.verb_w, current.verb_w, p) else null,
    };
    const slide: f32 = if (motion.reversed) -4 else 4;
    if (p < 1 and !motion.reversed) try old.paint(f, key, tile, slots, 1 - p, -slide * p);
    try current.paint(f, key, tile, slots, p, slide * (1 - p));
    if (p < 1 and motion.reversed) try old.paint(f, key, tile, slots, 1 - p, -slide * p);
    if (slots.target_x) |x| {
        const shared_target_ink = b.ui.theme.mix(c.palette.text_muted, c.palette.fail_accent, failed_strength);
        try current.paintTarget(c, tile, edge, x, tile.y, shared_target_ink);
    }
}

fn liveDelta(c: *b.C, key: u64, count: usize) !usize {
    if (c.paused() or count == 0) return count;
    const memory = try c.memory(key);
    if (memory.spring == null) memory.spring = .init(0);
    const value = try c.spring(key, @floatFromInt(count));
    // Convert only a value strictly below the limit (large counts can round up in f32).
    return if (value >= b.num(count)) count else @intFromFloat(@round(@max(0, value)));
}

// A merged row keeps the first call's control and flip identity. Its list
// has a separate fold, so each output stays attached to its own entry even
// when a newer call arrives or the list is closed and reopened.
const ToolRun = struct {
    entries: []const b.p.Entry,
    start: usize,
    last: usize,
    live: bool,
    side: ?struct {
        work_key: u64,
        offset: usize,
        infos: []const tools.ToolInfo,
        running: bool,
    } = null,
    count: usize = 1,
    failures: usize = 0,

    fn append(self: *ToolRun, idx: usize) void {
        if (self.count == 1) self.failures = @intFromBool(Status.from(self.entries[self.start], false) == .failed);
        self.failures += @intFromBool(Status.from(self.entries[idx], false) == .failed);
        self.last = idx;
        self.count += 1;
    }

    fn stepKey(self: ToolRun, f: *b.Frame, idx: usize) u64 {
        const e = self.entries[idx];
        if (self.side) |side| return sideEntryKey(side.work_key, e, side.offset + idx);
        return toolStepKey(f, e);
    }

    const Call = struct {
        entry: *const b.p.Entry,
        info: tools.ToolInfo,
        read_path: []const u8,
        status: Status,
        live: bool,
        motion: *ToolMotion,

        fn paint(self: Call, f: *b.Frame, key: u64, tile: b.R) !void {
            try paintToolStatus(f, key, tile, self.motion, self.info, self.status, self.entry.*, self.live);
        }
    };

    fn call(self: ToolRun, f: *b.Frame, idx: usize) !Call {
        const e = &self.entries[idx];
        const s = &f.s.timeline;
        if (self.side) |side| {
            const last_step = idx + 1 == self.entries.len;
            const live = self.live and e.EndedAt.len == 0 and (Status.from(e.*, last_step) == .running or last_step);
            var status = Status.from(e.*, live);
            if (status == .running and !live) status = if (!side.running or e.EndedAt.len > 0) .complete else .stopped;
            const info = side.infos[idx];
            return .{
                .entry = e,
                .info = info,
                .read_path = if (info.read_paths.len > 0) info.read_paths[0] else read_card.stripRangeSuffix(info.target),
                .status = status,
                .live = live,
                .motion = (try s.child_tools.getOrPutValue(f.s.allocator, self.stepKey(f, idx), .{})).value_ptr,
            };
        }
        // The grouping pass already classified every visible call in this run.
        const tm = s.tool_cache.getPtr(entryKey(f.store.active_thread, e.*)).?;
        var status = Status.from(e.*, self.live and s.latest == idx);
        if (status == .running and e.EndedAt.len > 0) status = .complete;
        return .{ .entry = e, .info = tm.asToolInfo(), .read_path = tm.read_path, .status = status, .live = self.live, .motion = &tm.motion };
    }

    fn paintLatest(self: ToolRun, f: *b.Frame, key: u64, tile: b.R) !void {
        const flip = f.s.timeline.tool_flips.get(key);
        var outgoing: ?Call = null;
        if (flip) |fl| {
            // Both calls may have been offscreen. Keep their motion pointers
            // valid even if inserting either one would otherwise grow the map.
            if (self.side != null) try f.s.timeline.child_tools.ensureUnusedCapacity(f.s.allocator, 2);
            for (self.start..self.last) |i| {
                if (hiddenEntry(self.entries[i]) or self.stepKey(f, i) != fl.from_key) continue;
                outgoing = try self.call(f, i);
                break;
            }
        }
        try paintFlippedToolRow(f, key, tile, flip, outgoing, try self.call(f, self.last));
    }

    fn paintCount(self: ToolRun, f: *b.Frame, tile: b.R, fold: f32) !b.R {
        const c = f.c;
        const count = try std.fmt.allocPrint(c.temp(), "{d}{s}", .{ self.count, f.s.tr(" calls", " 次调用") });
        const label = if (self.failures == 0) count else try std.fmt.allocPrint(c.temp(), "{s} · {d}{s}", .{ count, self.failures, f.s.tr(" failed", " 次失败") });
        const width = 2 + try b.tnumWidth(c, label, 11.5, .medium);
        const x = tile.right() - 22 - width;
        try b.composer.drawTnumLabel(c, rect(x, tile.y, width, tile.h), label, 11.5, .medium, false, if (self.failures > 0) c.palette.fail_accent else c.palette.text_muted);
        try b.live_shimmer.paintChevron(c, rect(tile.right() - 17, tile.y + 8, 12, 12), fold);
        return rect(tile.x, tile.y, @max(1, x - tile.x - 4), tile.h);
    }

    fn paintCalls(self: ToolRun, f: *b.Frame, body: b.R, fold: f32, interactive: bool) !f32 {
        const c = f.c;
        const reveal = try ToolReveal.begin(c, body, fold);
        defer reveal.end(c);
        var height: f32 = 0;
        var ordinal: usize = 0;
        const gutter: f32 = if (self.count < 100) 26 else 38;
        for (self.start..self.last + 1) |i| {
            if (hiddenEntry(self.entries[i])) continue;
            ordinal += 1;
            const key = self.stepKey(f, i);
            const area = rect(body.x, body.y + height, body.w, 28);
            height += area.h;
            const visible = !area.intersect(c.layer.clip).isEmpty();
            const inspected = f.s.timeline.inspected.contains(key);
            if (!visible and !inspected) continue;
            const item = try self.call(f, i);
            const tile = area.inset(.{ .left = gutter });
            const id = b.keyId(key, "call.row");
            const hit = visible and try toolRowControl(f, id, area, interactive and fold >= 1, inspected, false);
            if (visible) {
                const number = try std.fmt.allocPrint(c.temp(), "{d}", .{ordinal});
                const width = 1 + try b.tnumWidth(c, number, 11, .regular);
                try b.composer.drawTnumLabel(c, rect(tile.x - width - 5, area.y, width, area.h), number, 11, .regular, false, c.palette.text_subtle);
                try item.paint(f, id, tile);
            }
            if (inspected or hit) height += try inspectionHeight(f, key, rect(tile.x + 26, body.y + height, @max(1, tile.w - 31), 0), item.entry.*, item.info, item.read_path, hit);
        }
        return reveal.height(c, height);
    }

    // The caller already accounts for the single summary row's arrival.
    fn paint(self: ToolRun, f: *b.Frame, slot: u64, tile: b.R, arrival: f32, interactive: bool) !f32 {
        const c = f.c;
        const s = &f.s.timeline;
        const merged = self.count > 1;
        const fold_key = if (merged) b.keyId(slot, "tool.calls") else slot;
        const inspected = s.inspected.contains(fold_key);
        const visible = !tile.intersect(c.layer.clip).isEmpty();
        if (arrival <= 0 or (!visible and !inspected)) return 0;
        const e = self.entries[self.last];
        const delegation = self.side == null and e.isSubagentEntry();
        const drawer = &f.s.subagent_drawer;
        const side_key = if (delegation) w.childId(b.id("subagent.drawer.item"), entryKey(f.store.active_thread, e)) else 0;
        const side_active = delegation and ((drawer.open and drawer.selected_key == side_key) or (drawer.modal_open and drawer.modal_key == side_key));
        const clicked = visible and try toolRowControl(f, slot, tile, interactive and arrival >= 1, inspected, side_active);
        const fold = if (merged and (clicked or inspected)) try inspectionProgress(f, fold_key, clicked) else 0;
        const y = tile.y + tile.h * arrival;
        if (visible) {
            const reveal = try ToolReveal.begin(c, tile, arrival);
            defer reveal.end(c);
            if (delegation) {
                const tm = s.tool_cache.getPtr(entryKey(f.store.active_thread, e)).?;
                try agentHeading(f, slot, tile, agentIdentity(tm), side_active);
            } else {
                const content = if (merged) try self.paintCount(f, tile, fold) else tile;
                if (fold > 0) {
                    // The full list includes the newest call. Use a group label in
                    // the open header instead of showing that invocation twice.
                    const info = (try self.call(f, self.last)).info;
                    const title = switch (info.category) {
                        .computer => f.s.tr("Computer", "电脑操作"),
                        .browser => f.s.tr("Browser", "浏览器操作"),
                        else => f.s.tr(info.verb_en, info.verb_zh),
                    };
                    try b.live_shimmer.paintGlyph(c, info.icon, rect(content.x + 5, tile.y + 7, 14, 14), c.palette.icon_muted);
                    try c.labelWeight(content.inset(.{ .left = 26 }), title, 12.5, .medium, c.palette.text, false);
                } else try self.paintLatest(f, slot, content);
            }
            _ = reveal.heightWithSlide(c, tile.h, -10);
        }
        if (delegation) {
            if (clicked) {
                agents.openModalForKey(f, side_key);
                c.requestFrame();
            }
            return 0;
        }
        if (merged) {
            if (fold <= 0) return 0;
            return self.paintCalls(f, rect(tile.x, y, tile.w, 0), fold, interactive and arrival >= 1);
        }
        if (!inspected and !clicked) return 0;
        const item = try self.call(f, self.last);
        const indent: f32 = if (self.side == null) 26 else 22;
        return inspectionHeight(f, slot, rect(tile.x + indent, y, @max(1, tile.w - indent - 5), 0), e, item.info, item.read_path, clicked);
    }
};

fn toolRowControl(f: *b.Frame, id: u64, tile: b.R, interactive: bool, inspected: bool, side_active: bool) !bool {
    const c = f.c;
    const hit: w.Interaction = if (interactive) try c.control(id, tile, true) else .{};
    const hov_t = try c.tweenInteractive(w.childId(id, 777), if (!side_active and !inspected and (hit.hovered or hit.focused) and c.pressed == null) 1.0 else 0.0, 0.12, .disclosureOpen);
    if (side_active) {
        try c.border(tile, 8, b.ui.theme.withAlpha(c.palette.accent, if (c.palette.dark) 0.14 else 0.10), b.ui.theme.withAlpha(c.palette.accent, 0.38), 1);
    } else if (inspected) {
        try c.border(tile, 8, b.ui.theme.withAlpha(c.palette.surface_hover, c.palette.surface_hover[3] * 0.72), b.ui.theme.withAlpha(c.palette.border, c.palette.border[3] * 0.55), 1);
    } else if (hov_t > 0.005) {
        try c.box(tile, 8, b.ui.theme.fade(c.palette.surface_hover, hov_t));
    }
    return hit.clicked;
}

/// Paint a single merged tool row with an in-place vertical split-flap / flip-roll
/// transition when a newer consecutive invocation of the same tool replaces the previous one.
fn paintFlippedToolRow(
    f: *b.Frame,
    slot_key: u64,
    tile: b.R,
    flip_opt: ?ToolFlip,
    outgoing: ?ToolRun.Call,
    incoming: ToolRun.Call,
) !void {
    const c = f.c;
    const flip = flip_opt orelse {
        return incoming.paint(f, slot_key, tile);
    };
    const p = flip.progress(c.now);
    if (p >= 1.0 or outgoing == null or c.scheduler.reduce_motion or !motionAllowed(f)) {
        return incoming.paint(f, slot_key, tile);
    }

    c.animate();
    f.s.timeline.live_row_painted = true;
    const cx = (tile.x + tile.w * 0.5) * c.scale;
    const cy = (tile.y + tile.h * 0.5) * c.scale;
    try c.scene.pushClip(c.pixels(tile), 8 * c.scale);
    defer c.scene.popClip() catch unreachable;

    // Outgoing previous call flips upward and foreshortens cleanly before midpoint.
    if (p < 0.72) {
        const out_t = std.math.clamp(p / 0.68, 0, 1);
        const dy_out = -13.0 * out_t * c.scale;
        const sy_out = 1.0 - 0.52 * out_t * out_t;
        const alpha_out = (1.0 - out_t) * (1.0 - out_t);
        const first = c.scene.items.items.len;
        const clip = c.scene.clips.items.len;
        try outgoing.?.paint(f, b.keyId(slot_key, "flip.out"), tile);
        c.scene.applyPoseAndOpacity(first, clip, 0, dy_out, 1, sy_out, cx, cy, alpha_out);
    }

    // Incoming latest call unfolds upward from the lower edge into crisp 1:1 rest.
    if (p > 0.14) {
        const in_raw = std.math.clamp((p - 0.14) / 0.86, 0, 1);
        const in_e: f32 = @floatCast(b.core.motion.Easing.sample(.disclosureOpen, in_raw));
        const dy_in = 13.0 * (1.0 - in_e) * c.scale;
        const sy_in = 0.48 + 0.52 * in_e;
        const alpha_in = std.math.clamp(in_e * 1.25, 0, 1);
        const first = c.scene.items.items.len;
        const clip = c.scene.clips.items.len;
        try incoming.paint(f, slot_key, tile);
        c.scene.applyPoseAndOpacity(first, clip, 0, dy_in, 1, sy_in, cx, cy, alpha_in);
    }
}

// Return only the additional height of opened details. Subtracting two screen
// positions can leave a subpixel residue that rounds up to an extra pixel.
fn steps(f: *b.Frame, g: Segment, r: b.R, interactive: bool) !f32 {
    const c = f.c;
    const s = &f.s.timeline;
    var y = r.y;
    var extra: f32 = 0;
    var previous: ?b.p.Entry = null;
    var next = g.start;
    while (next < g.end) {
        if (hiddenEntry(f.store.timeline[next])) {
            next += 1;
            continue;
        }
        const run_start = next;
        const first_e = f.store.timeline[run_start];
        _ = try cachedToolMeta(f, c.temp(), first_e, activeEntry(f, first_e, run_start));
        var run = ToolRun{ .entries = f.store.timeline, .start = run_start, .last = run_start, .live = g.live };
        var display_key = entryKey(f.store.active_thread, first_e);
        var internal_parallel = false;
        var prev_in_run = first_e;
        next += 1;
        while (next < g.end) {
            if (hiddenEntry(f.store.timeline[next])) {
                next += 1;
                continue;
            }
            const cand = f.store.timeline[next];
            const cand_tm = try cachedToolMeta(f, c.temp(), cand, activeEntry(f, cand, next));
            const cur_tm = s.tool_cache.getPtr(display_key).?;
            if (!sameToolRun(cur_tm, cand_tm)) break;
            if (overlaps(prev_in_run, cand, g.live)) internal_parallel = true;
            prev_in_run = cand;
            run.append(next);
            display_key = entryKey(f.store.active_thread, cand);
            next += 1;
        }
        const e = f.store.timeline[run.last];
        const slot_key = toolStepKey(f, first_e);
        const arrival = s.tool_arrivals.get(slot_key);
        const progress = if (arrival) |a| a.progress(c.now) else 1;
        const tile = rect(r.x + 18, y, r.w - 20, 28);
        const visible = !tile.intersect(c.layer.clip).isEmpty();
        const prior = previous;
        previous = e;
        if (progress < 1 and (visible or (tile.y >= c.layer.clip.y - 48 and tile.y <= c.layer.clip.bottom() + 48))) {
            c.animate();
            s.live_row_painted = true;
        }
        const details = try run.paint(f, slot_key, tile, progress, interactive);
        y += tile.h * progress + details;
        extra += details;
        const parallel = internal_parallel or (prior != null and overlaps(prior.?, e, g.live)) or (next < g.end and overlaps(e, f.store.timeline[next], g.live));
        if (parallel and (visible or details > 0)) try c.box(rect(r.x + 9, tile.y, 2, y - tile.y), 0, b.ui.theme.withAlpha(c.palette.run_accent, 0.45));
    }
    return extra;
}
// A delegation row in the main chat acts as a lightweight jump pill into the
// right-hand Subagent Side Chat panel.
fn agentHeading(f: *b.Frame, key: u64, r: b.R, identity: agents.Identity, active_in_side: bool) !void {
    const c = f.c;
    if (r.intersect(c.layer.clip).isEmpty()) return;
    const runtime = b.fallback(identity.runtime, f.thread.Runtime);
    const name = b.fallback(identity.title, assistantName(b.p.canonicalRuntimeId(runtime)) orelse f.s.tr("Subagent", "子智能体"));
    const status = if (identity.closed) f.s.tr("Closed", "已关闭") else switch (identity.status) {
        .running => f.s.tr("Running", "运行中"),
        .waiting => f.s.tr("Waiting", "等待中"),
        .completed => f.s.tr("Completed", "已完成"),
        .failed => f.s.tr("Failed", "失败"),
        .interrupted => f.s.tr("Interrupted", "已中断"),
    };
    const ink = if (identity.closed) c.palette.text_muted else switch (identity.status) {
        .running => c.palette.run_accent,
        .waiting => c.palette.wait_accent,
        .failed => c.palette.fail_accent,
        else => if (active_in_side) c.palette.accent else c.palette.text_muted,
    };
    const cy = r.y + r.h / 2;
    const slot = rect(r.x + 2, cy - 10, 20, 20);
    const live = !identity.closed and identity.status == .running;
    const moving = live and b.isAnimatingRun(f, f.run) and !c.scheduler.reduce_motion;
    if (live) try agents.paintSubagentAvatar(f, slot, runtime, moving) else try agents.paintBrand(c, runtime, b.live_shimmer.centered(slot, 13.5));
    const state_w = @min(@max(0, r.w * 0.38), 3 + try b.textWidth(c, status, 12, .regular));
    const state_x = r.right() - 22 - state_w;
    const name_w = @min(@max(0, state_x - r.x - 34), 2 + try b.textWidth(c, name, 12.5, .semibold));
    try c.labelWeight(rect(r.x + 27, r.y, name_w, r.h), name, 12.5, .semibold, if (active_in_side) c.palette.accent else c.palette.text, false);
    var x = r.x + 27 + name_w;
    if (identity.model.len > 0 and state_x - x > 60)
        try meta(f, &x, rect(r.x, r.y, state_x - r.x - 8, r.h), identity.model, c.palette.text_subtle);
    try traceText(f, b.keyId(key, "state"), rect(state_x, r.y, state_w, r.h), status, 12, .regular, ink, moving or (!live and !c.scheduler.reduce_motion and identity.status != .waiting), moving);
    try c.icon(.chevron_right, rect(r.right() - 16, cy - 6, 12, 12), if (active_in_side) c.palette.accent else c.palette.icon_muted);
}

fn childDisclosure(f: *b.Frame, key: u64, initial: bool, clicked: bool) !struct { open: bool, progress: f32 } {
    const choices = &f.s.timeline.step_choice;
    var open = choices.get(key) orelse initial;
    if (clicked) {
        open = !open;
        try choices.put(f.s.allocator, key, open);
        f.s.timeline.content_version +%= 1;
        f.c.requestFrame();
    }
    const progress = try f.c.tweenInteractive(b.keyId(key, "child.fold"), if (open) 1 else 0, if (open) 0.24 else 0.19, if (open) .disclosureOpen else .easeInOutCubic);
    return .{ .open = open, .progress = progress };
}

fn agentIdentity(tm: *const CachedToolMeta) agents.Identity {
    return .{ .runtime = tm.agent_runtime, .title = tm.target, .model = tm.agent_model, .status = tm.agent_status, .closed = tm.agent_closed };
}

pub const SideConversation = struct {
    entries: []const b.p.Entry,
    empty_hint: []const u8 = "",
    runtime: []const u8,
    running: bool,
    started_at: []const u8 = "",
    ended_at: []const u8 = "",
    step_count_hint: usize = 0,
    child_run: ?b.p.Run = null,
};

fn isSideWorkKind(kind: []const u8) bool {
    return b.same(kind, "reasoning") or b.same(kind, "tool") or b.same(kind, "subagent") or b.same(kind, "trace");
}

fn sideActivity(f: *b.Frame, conv: SideConversation) !?Activity {
    if (try runTransition(f)) |status| return status;
    // Native child steps may omit run IDs. The last prompt starts their turn.
    var start = conv.entries.len;
    while (start > 0) {
        start -= 1;
        const e = conv.entries[start];
        if (inputEntry(e) and !b.same(e.Kind, "steer")) break;
    }
    var after_tool = false;
    for (conv.entries[start..]) |e| {
        if (conv.child_run) |run| {
            if (e.RunID.len > 0 and !b.same(e.RunID, run.ID)) continue;
        }
        if (hiddenEntry(e)) continue;
        const tool = isFoldableWorkRow(e);
        if (!tool and !b.same(e.Kind, "assistant") and !b.same(e.Kind, "reasoning")) continue;
        // An open row already shows its own activity, including parallel calls.
        if (e.EndedAt.len == 0) switch (Status.from(e, true)) {
            .running, .waiting, .paused => return null,
            else => {},
        };
        after_tool = tool;
    }
    if (after_tool) return executing(f);
    return .{ .phase = .thinking, .verb = f.s.tr("Thinking", "思考中") };
}

fn sideEntryKey(base: u64, e: b.p.Entry, idx: usize) u64 {
    if (e.ID.len > 0) return b.keyId(base, e.ID);
    if (e.Seq > 0) return w.childId(base, @intCast(e.Seq));
    return w.childId(base, idx + 1);
}

fn paintSideCallout(f: *b.Frame, r: b.R, text: []const u8, is_error: bool) !f32 {
    const c = f.c;
    const p = c.palette;
    const bg = if (is_error) p.danger_surface else p.surface;
    const bd = if (is_error) b.ui.theme.withAlpha(p.danger, 0.35) else p.border_subtle;
    const ink = if (is_error) p.danger else p.text_muted;
    var lay_ref = try c.text.layoutLinesReadOnly(c.temp(), text, .{ .px = 12.5 * c.scale }, @max(40, r.w - 42) * c.scale, .word, false);
    defer lay_ref.deinit();
    const lay = lay_ref.get();
    const h = @max(@as(f32, 34), 16 + b.num(lay.lines.items.len) * lay.line_height / c.scale);
    const box_r = rect(r.x, r.y, r.w, h);
    if (!box_r.intersect(c.layer.clip).isEmpty()) {
        try c.border(box_r, 10, bg, bd, 1);
        try c.icon(if (is_error) .alert_triangle else .info, rect(box_r.x + 11, box_r.y + 10, 14, 14), ink);
        try lay.emitGlyphs(c.scene, (box_r.x + 32) * c.scale, (box_r.y + 8) * c.scale, ink);
    }
    return h;
}

/// Renders a subagent's full conversation stream inside the right-hand Side Chat
/// panel using the exact same visual primitives as the main chat timeline:
/// user bubbles, turn work headers, collapsible thinking/reasoning blocks,
/// live tool rows with inline read/diff/shell inspection, and full Markdown prose.
pub fn paintSideConversation(f: *b.Frame, key: u64, r: b.R, conv: SideConversation) !f32 {
    const c = f.c;
    const s = &f.s.timeline;
    const saved_run = f.run;
    f.run = conv.child_run orelse if (conv.running) .{ .ID = "side-live", .State = "running", .StartedAt = conv.started_at } else null;
    defer f.run = saved_run;

    const rt = b.fallback(conv.runtime, f.thread.Runtime);
    const entries = conv.entries;
    var ask_replies: ask_card.ReplyLinks = .empty;
    try ask_card.indexReplies(&ask_replies, c.temp(), c.temp(), entries, null);
    var height: f32 = 4;

    if (entries.len == 0 and (f.run == null or f.run.?.Retry == null)) {
        const hint = if (conv.empty_hint.len > 0) conv.empty_hint else if (conv.running) f.s.tr("Waiting for subagent output…", "等待子智能体输出…") else f.s.tr("No messages yet", "暂无对话内容");
        if (conv.running and f.s.stream_config.wait_figure) {
            try stream.paintWaitFigure(c, rect(r.x + 2, r.y + height + 3, 18, 18), motionAllowed(f));
            try c.label(rect(r.x + 26, r.y + height, @max(0, r.w - 26), 24), hint, 12.5, c.palette.text_subtle, false);
        } else {
            try c.label(rect(r.x + 2, r.y + height, r.w, 24), hint, 12.5, c.palette.text_subtle, false);
        }
        return height + 28;
    }

    // Track newly appended steps for smooth arrival animation without replaying history.
    const seen = try c.memory(b.keyId(key, "side.seen"));
    const continuing = seen.index != 0 and c.serial -% seen.index <= 1;
    const previous_len = seen.first;
    seen.index = @intCast(c.serial);
    seen.first = entries.len;

    var idx: usize = 0;
    var work_group_ord: usize = 0;
    while (idx < entries.len) {
        const e = entries[idx];
        if (hiddenEntry(e)) {
            idx += 1;
            continue;
        }
        const e_key = sideEntryKey(key, e, idx);

        if (inputEntry(e) and ask_replies.contains(idx)) {
            idx += 1;
            continue;
        }
        if (try selectedChoices(c, entries, &ask_replies, idx)) |choices| {
            height += try choiceRow(f, rect(r.x, r.y + height, r.w, 0), choices, true);
            height += 8;
            idx += 1;
            continue;
        }
        if (inputEntry(e)) {
            if (tools.trim(e.Text).len > 0 or (if (e.Attachments) |att| att.len > 0 else false)) {
                height += try userBubble(f, b.keyId(e_key, "u"), rect(r.x, r.y + height, r.w, 0), e, true);
                height += 18;
            }
            idx += 1;
            continue;
        }

        if (b.same(e.Kind, "assistant")) {
            if (e.Text.len > 0) {
                const is_tail = blk: {
                    var k = idx + 1;
                    while (k < entries.len) : (k += 1) {
                        if (hiddenEntry(entries[k])) continue;
                        if (inputEntry(entries[k]) or b.same(entries[k].Kind, "assistant")) break :blk false;
                    }
                    break :blk true;
                };
                height += try agentProse(f, b.keyId(e_key, "a"), rect(r.x, r.y + height, r.w, 0), e.Text, conv.running and is_tail, is_tail and e.Phase != .commentary);
                height += if (is_tail) @as(f32, 8) else 14;
            }
            idx += 1;
            continue;
        }

        if (b.same(e.Kind, "error") or b.same(e.Kind, "status") or b.same(e.Kind, "result") or isVisibleDiagnostic(e)) {
            const msg = b.fallback(e.Text, b.fallback(e.OutputTail, e.OutputHead));
            if (msg.len > 0) {
                const is_err = b.same(e.Kind, "error") or b.same(e.Status, "failed") or (b.same(e.Kind, "diagnostic") and std.ascii.eqlIgnoreCase(std.mem.trim(u8, e.Title, " \t\r\n"), "error"));
                height += try paintSideCallout(f, rect(r.x, r.y + height, r.w, 0), msg, is_err);
                height += 12;
            }
            idx += 1;
            continue;
        }

        if (isSideWorkKind(e.Kind)) {
            const run_start = idx;
            while (idx < entries.len and (isSideWorkKind(entries[idx].Kind) or hiddenEntry(entries[idx]))) : (idx += 1) {}
            const run_end = idx;
            const raw_slice = entries[run_start..run_end];
            var filtered: std.ArrayList(b.p.Entry) = .empty;
            for (raw_slice) |se| {
                if (!hiddenEntry(se) and isSideWorkKind(se.Kind)) try filtered.append(c.temp(), se);
            }
            const slice = filtered.items;
            if (slice.len == 0) continue;
            const work_key = w.childId(b.keyId(key, "side.work"), work_group_ord);
            work_group_ord += 1;

            // Pre-classify tool steps and summarize counts + elapsed duration for the turn header.
            const infos = try c.temp().alloc(tools.ToolInfo, slice.len);
            var g = Segment{
                .key = work_key,
                .start = 0,
                .end = slice.len,
                .live = conv.running and run_end == entries.len,
                .expandable = slice.len > 0,
                .runtime = .parse(rt),
            };
            var first_ts: ?i64 = null;
            var last_ts: ?i64 = null;
            for (slice, 0..) |se, si| {
                if (b.same(se.Kind, "reasoning")) {
                    infos[si] = .{ .category = .reasoning, .icon = .brain, .verb_en = "Thought", .verb_zh = "思考" };
                    g.notes += 1;
                } else {
                    infos[si] = try tools.classifyIn(c.temp(), se);
                    g.calls += 1;
                    g.edits += @intFromBool(infos[si].category == .edit);
                }
                if (timestamp(se.StartedAt)) |ts| {
                    if (first_ts == null or ts < first_ts.?) first_ts = ts;
                }
                if (timestamp(se.EndedAt)) |te| {
                    if (last_ts == null or te > last_ts.?) last_ts = te;
                }
            }
            g.started_at_us = first_ts orelse timestamp(conv.started_at);
            const block_dur: i64 = blk: {
                if (first_ts != null and last_ts != null and last_ts.? >= first_ts.?) break :blk last_ts.? - first_ts.?;
                if (work_group_ord == 1) {
                    const fallback_dur = elapsed(conv.started_at, conv.ended_at);
                    if (fallback_dur > 0) break :blk fallback_dur;
                }
                break :blk 0;
            };
            const live_sec: ?i64 = if (g.live) blk: {
                const ref_start = first_ts orelse timestamp(conv.started_at);
                if (ref_start) |ts| {
                    const now_us: i64 = if (f.s.now_unix > 0) f.s.now_unix * 1_000_000 else 0;
                    if (now_us > ts) break :blk @divTrunc(now_us - ts, 1_000_000);
                }
                break :blk if (block_dur > 0) @divTrunc(block_dur, 1_000_000) else null;
            } else if (block_dur > 0) @divTrunc(block_dur, 1_000_000) else null;

            const has_reply_after = run_end < entries.len and b.same(entries[run_end].Kind, "assistant") and entries[run_end].Text.len > 0;
            if (work_group_ord == 1 and conv.step_count_hint > slice.len and run_end == entries.len) {
                const hint = try std.fmt.allocPrint(c.temp(), "{s}{d}{s}{d}{s}", .{ f.s.tr("", "共 "), conv.step_count_hint, f.s.tr(" steps · ", " 步 · 可查看 "), slice.len, f.s.tr(" available", " 步") });
                try c.label(rect(r.x, r.y + height, r.w, 20), hint, 11.5, c.palette.text_subtle, false);
                height += 22;
            }

            const head = rect(r.x, r.y + height, r.w, 32);
            const head_clicked = if (g.expandable) (try c.control(work_key, head, true)).clicked else blk: {
                try c.region(work_key, head, false, .default);
                break :blk false;
            };
            const fold = try childDisclosure(f, work_key, g.live or !f.s.auto_fold or !has_reply_after, head_clicked);
            try turnLine(f, g, head, rt, live_sec, fold.progress);
            height += head.h;

            if (g.expandable and fold.progress > 0) {
                const body = rect(r.x, r.y + height, r.w, 0);
                const reveal = try ToolReveal.begin(c, body, fold.progress);
                defer reveal.end(c);
                var inner_h: f32 = 4;
                var prev_tool: ?b.p.Entry = null;

                var si: usize = 0;
                while (si < slice.len) {
                    const se_first = slice[si];
                    const first_abs_idx = run_start + si;
                    const first_step_id = sideEntryKey(work_key, se_first, first_abs_idx);

                    if (b.same(se_first.Kind, "reasoning")) {
                        const is_last_step = si + 1 == slice.len;
                        const step_live = g.live and se_first.EndedAt.len == 0 and (Status.from(se_first, is_last_step) == .running or is_last_step);
                        prev_tool = null;
                        const rh = rect(body.x, body.y + inner_h, body.w, 24);
                        const rhit = try c.control(first_step_id, rh, true);
                        const rfold = try childDisclosure(f, first_step_id, step_live or !f.s.auto_fold, rhit.clicked);
                        const rg = Segment{
                            .key = first_step_id,
                            .start = 0,
                            .end = 1,
                            .kind = .reasoning,
                            .notes = 1,
                            .live = step_live,
                            .duration_us = elapsed(se_first.StartedAt, se_first.EndedAt),
                        };
                        inner_h += try reasoningBody(f, rg, rh, rh, rhit, rfold.open, rfold.progress, se_first);
                        inner_h += 6;
                        si += 1;
                        continue;
                    }

                    // Merge consecutive same-kind tool rows into one slot and flip in place to the latest call.
                    var run = ToolRun{
                        .entries = slice,
                        .start = si,
                        .last = si,
                        .live = g.live,
                        .side = .{ .work_key = work_key, .offset = run_start, .infos = infos, .running = conv.running },
                    };
                    var side_internal_parallel = false;
                    var side_prev = se_first;
                    si += 1;
                    while (si < slice.len and !b.same(slice[si].Kind, "reasoning")) {
                        if (!sameToolRunInfo(infos[run.last], slice[run.last].isSubagentEntry(), infos[si], slice[si].isSubagentEntry())) break;
                        if (overlaps(side_prev, slice[si], g.live)) side_internal_parallel = true;
                        side_prev = slice[si];
                        run.append(si);
                        si += 1;
                    }
                    const se = slice[run.last];
                    const disp_step_id = run.stepKey(f, run.last);
                    const row_r = rect(body.x + 14, body.y + inner_h, @max(1, body.w - 16), 28);
                    const visible = !row_r.intersect(c.layer.clip).isEmpty();
                    const next_tool: ?b.p.Entry = if (si < slice.len and !b.same(slice[si].Kind, "reasoning")) slice[si] else null;
                    const parallel = side_internal_parallel or (prev_tool != null and overlaps(prev_tool.?, se, g.live)) or (next_tool != null and overlaps(se, next_tool.?, g.live));
                    prev_tool = se;
                    const slot_motion = (try s.child_tools.getOrPutValue(f.s.allocator, first_step_id, .{})).value_ptr;
                    if (continuing and conv.running and first_abs_idx >= previous_len and slot_motion.seen == 0 and motionAllowed(f) and !c.scheduler.reduce_motion)
                        slot_motion.arrival = .{ .group = work_key, .at = c.now };
                    if (slot_motion.arrival) |a| {
                        if (a.finished(c.now) or c.scheduler.reduce_motion or !motionAllowed(f)) slot_motion.arrival = null;
                    }
                    // Detect in-place flip when a newer consecutive same-kind entry arrives on an existing slot.
                    const flip_mem = try c.memory(b.keyId(first_step_id, "side.flip.last"));
                    const prev_disp_id: u64 = flip_mem.index;
                    const prev_disp_seen: u64 = flip_mem.first;
                    if (prev_disp_id != 0 and prev_disp_id != disp_step_id and continuing and conv.running and prev_disp_seen != 0 and c.serial -% prev_disp_seen <= 1 and motionAllowed(f) and !c.scheduler.reduce_motion) {
                        const prev_flip = s.tool_flips.get(first_step_id);
                        const from_key = if (prev_flip) |pf| blk: {
                            const elapsed_s = c.now - pf.at;
                            break :blk if (elapsed_s < ToolFlip.duration * 0.35 and pf.from_key != disp_step_id) pf.from_key else prev_disp_id;
                        } else prev_disp_id;
                        if (from_key != disp_step_id) {
                            try s.tool_flips.put(f.s.allocator, first_step_id, .{
                                .group = work_key,
                                .from_key = from_key,
                                .to_key = disp_step_id,
                                .at = c.now,
                            });
                        }
                    }
                    flip_mem.index = disp_step_id;
                    flip_mem.first = c.serial;

                    const progress = if (slot_motion.arrival) |a| a.progress(c.now) else 1;
                    if (progress < 1 and (visible or (row_r.y >= c.layer.clip.y - 48 and row_r.y <= c.layer.clip.bottom() + 48))) c.animate();
                    const details = try run.paint(f, first_step_id, row_r, progress, fold.open);
                    const row_height = row_r.h * progress + details;
                    inner_h += row_height;
                    if (parallel and (visible or details > 0)) {
                        try c.box(rect(body.x + 6, row_r.y, 2, row_height), 0, b.ui.theme.withAlpha(c.palette.run_accent, 0.45));
                    }
                }
                height += reveal.height(c, inner_h);
            }
            height += 10;
            continue;
        }

        idx += 1;
    }

    // Live activity strip while running (matches main chat's active pulse strip).
    if (conv.running) {
        if (try sideActivity(f, conv)) |item| {
            const act_r = rect(r.x, r.y + height, r.w, 26);
            if (!act_r.intersect(c.layer.clip).isEmpty()) {
                try paintStatusLabel(f, b.keyId(key, "side.live"), act_r, item, item.phase == .confirm);
            }
            height += 28;
        }
    }

    return height + 8;
}

fn agentProse(f: *b.Frame, key: u64, r: b.R, text: []const u8, live: bool, final: bool) !f32 {
    const c = f.c;
    const s = &f.s.timeline;
    const pacer = try paced(f, .{ .key = key, .start = 0, .end = 0, .live = live }, text);
    const doc = try document(f, key, text[0..pacer.shown]);
    const reveal = revealFor(f, pacer.pacer, r.y < c.layer.clip.bottom());
    const height = try render.paintProse(f, key, doc, r, true, &s.markdown, f.s.chat_font_size, c.palette.text, .{ .reveal = reveal });
    if (!final or live) return height;
    const id = w.childId(key, b.id("message.copy"));
    const area = rect(r.right() - 24, r.y + height + 2, 24, 24);
    const copy = try c.control(id, area, true);
    if (copy.clicked) try f.emit(.{ .copy_text = text });
    const copied = try render.copyFeedback(c, &s.markdown, id, copy.clicked);
    const show = copied or (!s.suppress_row_hover and c.layout.focus_trap == null and rect(r.x, r.y, r.w, height + 26).contains(c.pointer)) or (c.focus_visible and copy.focused);
    const opacity = try c.tween(b.keyId(id, "fade"), if (show) 1 else 0, 0.14, .easeOut);
    if ((show and opacity < 0.999) or (!show and opacity > 0.001)) s.live_row_painted = true;
    if (opacity > 0.01) {
        const press = try w.ButtonPress.begin(c, id, copy);
        defer press.apply(c, area);
        try paintHoverActionGlass(c, area, copy, press, opacity);
        try w.liquid.iconMorph(c, id, rect(area.x + (area.w - 13) / 2, area.y + (area.h - 13) / 2, 13, 13), .copy, .check, copied, c.palette.icon_muted, c.palette.ok_text, opacity);
    }
    return height + 26;
}

fn startsReasoningBody(text: []const u8) bool {
    const cp = @import("unicode").nextScalar(text).cp;
    return switch (cp) {
        0x3041...0x3096, 0x30a1...0x30fa, 0x3400...0x4dbf, 0x4e00...0x9fff, 0xac00...0xd7a3, 0xf900...0xfaff, 0x20000...0x323af => true,
        else => @import("unicode").lowercase(cp).buffer[0] != cp,
    };
}

// Runtimes may stream several Markdown summaries into one entry. Only split a
// delimiter inside an open strong span. Leave code and literal asterisks alone.
fn normalizeReasoningMarkdown(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, raw, "**") == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var copied: usize = 0;
    var fence: []const u8 = "";
    var ticks: usize = 0;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const content = std.mem.trimStart(u8, line, " ");
        if (content.len == 0) {
            ticks = 0; // An inline code span cannot cross a paragraph boundary.
            continue;
        }
        if (line.len - content.len >= 4 or content[0] == '\t') continue;
        if (content[0] == '`' or content[0] == '~') {
            const count = std.mem.findNone(u8, content, &.{content[0]}) orelse content.len;
            if (count >= 3) {
                if (fence.len == 0) {
                    fence = content[0..count];
                    ticks = 0;
                    continue;
                }
                if (fence[0] == content[0] and count >= fence.len and tools.trim(content[count..]).len == 0) fence = "";
                continue;
            }
        }
        if (fence.len > 0) continue;
        var open = false;
        var heading = false;
        var i: usize = 0;
        while (i < content.len) {
            const ch = content[i];
            if (ch == '\\' and ticks == 0) {
                i += @min(2, content.len - i);
                continue;
            }
            if (ch != '*' and ch != '`') {
                i += 1;
                continue;
            }
            const start = i;
            while (i < content.len and content[i] == ch) i += 1;
            const count = i - start;
            if (ch == '`') {
                if (ticks == 0) ticks = count else if (ticks == count) ticks = 0;
                continue;
            }
            if (ticks != 0) continue;
            const can_open = i < content.len and !std.ascii.isWhitespace(content[i]);
            const can_close = start > 0 and !std.ascii.isWhitespace(content[start - 1]);
            const join = open and count == 4 and can_close and can_open;
            const body = open and heading and count == 2 and can_close and startsReasoningBody(content[i..]);
            if (join or body) {
                const split = @intFromPtr(content.ptr) - @intFromPtr(raw.ptr) + start + 2;
                try out.appendSlice(a, raw[copied..split]);
                try out.appendSlice(a, if (join) "\n\n" else "  \n"); // Markdown paragraph or hard break.
                copied = split;
                open = join;
                heading = join;
            } else if (count == 2) {
                if (open and can_close) {
                    open = false;
                } else if (!open and can_open) {
                    open = true;
                    heading = start == 0;
                }
            }
        }
    }
    if (copied == 0) return raw;
    try out.appendSlice(a, raw[copied..]);
    return try out.toOwnedSlice(a);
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

fn reasoningPreview(f: *b.Frame, entry: b.p.Entry) ![]const u8 {
    const a = f.c.temp();
    return cleanReasoningTitle(a, try normalizeReasoningMarkdown(a, tools.firstLine(entry.Text)));
}

test "joined reasoning summaries emit two strong paragraphs without literal delimiters" {
    const a = std.testing.allocator;
    const text = try normalizeReasoningMarkdown(a, "**Preparing Discover pprof baseline****Checking native GPU tests**");
    defer a.free(text);
    var doc = try md.parse(a, text);
    defer doc.deinit();
    try std.testing.expectEqual(2, doc.blocks.len);
    for (doc.blocks, [_][]const u8{ "Preparing Discover pprof baseline", "Checking native GPU tests" }) |block, expected| {
        try std.testing.expectEqual(.paragraph, block.kind);
        const emitted = block.spans.slice(doc.spans);
        try std.testing.expectEqual(1, emitted.len);
        try std.testing.expect(emitted[0].style.strong);
        try std.testing.expectEqualStrings(expected, doc.text(emitted[0].text));
    }
}

test "reasoning separates heading bodies while preserving inline prose, punctuation and code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "**Heading**Body\n**检查**继续\nUse **this**Inline\n**foo**，bar\n**foo** bar\n" ++
        "`**A****B**`\n~~~md\n**A****B**\n~~~\n****\n    **A****B**";
    try std.testing.expectEqualStrings("**Heading**  \nBody\n**检查**  \n继续" ++ raw["**Heading**Body\n**检查**继续".len..], try normalizeReasoningMarkdown(a, raw));
}

const ChatTestView = struct {
    fn draw(c: *b.C, area: b.R) !void {
        const f = b.Frame.get(c);
        f.snap = f.store.snapshot.?.value;
        f.measured_telemetry = null;
        f.run = null;
        try b.sidebar.prepare(f);
        try f.s.compose.bind(f);
        const anchor = try prepare(f);
        try paint(f, area, 8, false, anchor);
    }
    fn visible(t: *b.ui.tester.Tester, key: u64) bool {
        for (t.ctx.layout.hitRegions()) |hit| {
            if (hit.id == key and !hit.rect.intersect(hit.clip).isEmpty()) return true;
        }
        return false;
    }

    fn activityEmblems(t: *b.ui.tester.Tester) !usize {
        const ring = try t.ctx.icons.motionMask(.kephal_loop_left, 17 * t.scale);
        var count: usize = 0;
        for (t.ctx.scene.items.items) |item| {
            if (std.meta.eql(item.i.uv, ring)) count += 1;
        }
        return count;
    }

    fn click(t: *b.ui.tester.Tester, key: u64) !void {
        for (t.ctx.layout.hitRegions()) |hit| {
            if (hit.id != key) continue;
            const area = hit.rect.intersect(hit.clip);
            const x = area.x + area.w / 2;
            const y = area.y + area.h / 2;
            try std.testing.expectEqual(key, t.hitIdAt(x, y).?);
            try t.click(x, y);
            try t.frame();
            return;
        }
        return error.MissingRegion;
    }
};

test "thread switch frees large parallel row caches and reuses short ones" {
    const a = std.testing.allocator;
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const s = &work.timeline;
    try s.segments.ensureTotalCapacity(a, 4096);
    try s.known_entries.put(a, 42, {});
    try s.row_heights.put(a, 42, 100);
    try s.navigator.markers.ensureTotalCapacity(a, 4000);
    try s.list.setItemCount(4096);
    s.resetHistoryRows(a);
    try std.testing.expectEqual(0, s.segments.capacity);
    try std.testing.expectEqual(0, s.known_entries.capacity());
    try std.testing.expectEqual(0, s.row_heights.capacity());
    try std.testing.expectEqual(0, s.navigator.markers.capacity);
    try std.testing.expectEqual(0, s.list.itemCount());
    try s.segments.ensureTotalCapacity(a, 16);
    try s.row_heights.put(a, 77, 50);
    const capacity = s.segments.capacity;
    s.resetHistoryRows(a);
    try std.testing.expectEqual(capacity, s.segments.capacity);
    try std.testing.expect(s.row_heights.capacity() > 0 and s.row_heights.count() == 0);
}

test "a slow partial history appears at the top once without waiting again" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "cold");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "a");
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a,
        \\{"Threads":[{"ID":"a","ProjectID":"p"}],"HasOlder":true,"Timeline":[
        \\{"Seq":50,"ID":"msg","Kind":"assistant","Text":"Done"}]}
    ), "a");
    store.loading_older = true;
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const t = try b.ui.tester.Tester.init(a, 740, 560, false);
    defer t.deinit();
    t.ctx.scheduler.reduce_motion = true;
    var f = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
    t.setView(ChatTestView.draw, &f);
    try t.frame();
    const s = &work.timeline;
    try std.testing.expectEqual(0, s.rows_painted);
    try std.testing.expectApproxEqAbs(t.ctx.now + 0.12, t.ctx.next_wake_at, 0.001);
    try t.advance(130);
    try std.testing.expect(s.rows_painted > 0);
    try std.testing.expectEqual(0, s.paint_offset);
    try std.testing.expect(s.loading_since == null);
    try std.testing.expectEqual(0, t.ctx.next_wake_at);
    try t.advance(16);
    try std.testing.expect(s.rows_painted > 0);
    try std.testing.expectEqual(0, s.paint_offset);
    try std.testing.expect(s.loading_since == null);
}

// Visit a different thread between the full history and its cached tail.
// The selected store owns the same entries throughout the simulated refresh.
fn revisitTail(tester: *b.ui.tester.Tester, f: *b.Frame, tail: *b.Store) !void {
    const a = std.testing.allocator;
    var other = try b.Store.init(a, "other");
    defer other.deinit();
    try other.select("p", "b");
    try other.applySnapshot(try b.p.parse(b.p.Snapshot, a,
        \\{"Threads":[{"ID":"b","ProjectID":"p"}],"Timeline":[{"Seq":1,"ID":"b","Kind":"input","Text":"Other"}]}
    ), "b");
    f.store = &other;
    defer f.store = tail;
    try tester.advance(16);
    try std.testing.expectEqual(@as(f32, 0), f.s.timeline.paint_offset);
    f.store = tail;
    tail.loading_older = true;
    try tester.advance(16);
    try std.testing.expect(f.s.timeline.rows_painted != 0);
}

test "a complete prefix merges a tool-heavy turn without a pager before or after publication" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "a");
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a,
        \\{"Threads":[{"ID":"a","ProjectID":"p","LastActiveAt":"unchanged"}],"HasOlder":true,"Timeline":[
        \\{"Seq":5000,"ID":"live","Kind":"tool","RunID":"run","Title":"shell","Text":"pwd","Status":"completed"},
        \\{"Seq":5001,"ID":"msg","Kind":"assistant","RunID":"run","Text":"Done"}]}
    ), "a");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const t = try b.ui.tester.Tester.init(a, 740, 560, false);
    defer t.deinit();
    t.ctx.scheduler.reduce_motion = true;
    var f = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
    t.setView(ChatTestView.draw, &f);
    try t.frame();
    const s = &work.timeline;
    try std.testing.expect(!s.history_slot and !showHistoryRetry(&f));
    // A cold tail with no known origin must not flash at the composer.
    const turn = turnKey("a", "run");
    try std.testing.expectEqual(0, s.paint_offset);
    try std.testing.expectEqual(0, s.rows_painted);
    try std.testing.expect(!ChatTestView.visible(t, turn));
    try t.advance(16);
    try std.testing.expectEqual(0, s.rows_painted);

    const Source = struct {
        pub fn read(_: @This(), before: i64) !std.json.Parsed(b.p.History) {
            try std.testing.expectEqual(5000, before);
            return b.p.parse(b.p.History, std.testing.allocator,
                \\{"Entries":[{"Seq":1,"ID":"question","RunID":"run","Kind":"input","Text":"one prompt"},
                \\{"Seq":2,"ID":"old","Kind":"tool","RunID":"run","Title":"File change","Text":"file.txt","Status":"completed"}]}
            );
        }
    };
    const Cache = @typeInfo(@TypeOf(store.history_cache.?)).pointer.child;
    store.history_cache = try Cache.collect(a, 5000, Source{}, .{});
    store.dirty_chat += 1;
    var view: b.Store = undefined;
    f.store = try store.historyView(&view);
    try t.advance(33);
    try std.testing.expect(!s.history_slot and !showHistoryRetry(&f));
    try std.testing.expectEqual(4, f.store.timeline.len);
    // The complete turn fits in the viewport once its tools are folded.
    // Scrolling either way must leave it at the same top inset.
    try std.testing.expectEqual(0, s.list.maxScroll());
    try std.testing.expectEqual(0, s.paint_offset);
    const header_y: f32 = @floatCast(s.list.rowOffset(1) + 12);
    try std.testing.expectEqual(turn, t.hitIdAt(300, header_y));
    try revisitTail(t, &f, &store);
    try std.testing.expectApproxEqAbs(header_y, s.paint_offset + s.top_pad + 12, 0.5);
    try std.testing.expectEqual(turn, t.hitIdAt(300, header_y));
    const saved = SessionHeights.keyFor(&f).?;
    try std.testing.expect(s.session_heights.get(saved) != null);
    for ([_]*Set{ &s.expanded, &s.plan_expanded, &s.changes_expanded, &s.diff_files_expanded, &s.hooks_expanded, &s.live_collapsed }) |choices| {
        try choices.put(a, turn, {});
        try std.testing.expect(SessionHeights.keyFor(&f) == null);
        try std.testing.expect(choices.remove(turn));
        try std.testing.expectEqual(saved, SessionHeights.keyFor(&f).?);
    }
    f.thread.Epoch += 1;
    try std.testing.expect(s.session_heights.get(SessionHeights.keyFor(&f).?) == null);
    f.thread.Epoch -= 1;
    s.layout_sig ^= 1;
    try std.testing.expect(s.session_heights.get(SessionHeights.keyFor(&f).?) == null);
    s.layout_sig ^= 1;
    f.store = &view;
    view.dirty_chat += 1;
    try t.advance(16);
    try std.testing.expectEqual(turn, t.hitIdAt(300, header_y));
    for ([_]f32{ -60, 60 }) |dy| {
        try t.trackpad(300, header_y, dy);
        try t.advance(16);
        try std.testing.expect(s.list.following_bottom);
        try std.testing.expectEqual(turn, t.hitIdAt(300, header_y));
    }

    var turns: usize = 0;
    for (s.segments.items) |g| if (g.kind == .turn) {
        turns += 1;
        try std.testing.expectEqual(2, g.calls);
        try std.testing.expectEqual(1, g.edits);
    };
    try std.testing.expectEqual(1, turns);
    try std.testing.expectEqual(0, s.tool_cache.count());
    try std.testing.expectEqual(2, s.folded_edits.count());
    // Opening the turn must build the real labels for both pages.
    try s.expanded.put(a, turn, {});
    s.revision = null;
    s.list.setStickToBottom(true);
    try t.advance(33);
    try std.testing.expectEqual(2, s.tool_cache.count());
    try std.testing.expectEqual(tools.ToolCategory.edit, s.tool_cache.get(entryKey("a", f.store.timeline[1])).?.category);
    try std.testing.expectEqual(4, (try store.historyView(&view)).timeline.len);
    try std.testing.expectEqual(2, store.timeline.len);
}

test "navigation rail forwards scroll and scrubs the painted list in the same frame" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "rail");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "a");
    var rows: [24]struct { ID: []const u8, Seq: usize, Kind: []const u8 = "input", Text: []const u8 = "prompt" } = undefined;
    var ids: [rows.len][8]u8 = undefined;
    for (&rows, &ids, 0..) |*entry, *id, i| {
        entry.* = .{ .ID = try std.fmt.bufPrint(id, "q{d}", .{i}), .Seq = i + 1 };
    }
    rows[1].Text = "A long prompt\nwith\nseveral\nlines\nof\ntext\nabove\nthe\ndrag\ntarget";
    const json = try std.json.Stringify.valueAlloc(a, .{ .Timeline = &rows }, .{});
    defer a.free(json);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, json), "a");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const t = try b.ui.tester.Tester.init(a, 960, 560, false);
    defer t.deinit();
    t.ctx.scheduler.reduce_motion = true;
    var f = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
    t.setView(ChatTestView.draw, &f);
    try t.frame();
    const s = &work.timeline;
    s.list.scrollTo(0);
    try t.advance(16);
    const rail = for (t.ctx.layout.hitRegions()) |hit| {
        if (hit.id == b.id("chat.nav.rail")) break hit.rect;
    } else return error.MissingRegion;
    const x = rail.x + 3;
    const first = b.chat_navigator.tickY(rail, 0, rows.len);
    try t.wheel(x, first, 110);
    try t.advance(16);
    try std.testing.expectEqual(110, s.list.scroll_y);
    try std.testing.expect(s.navigator.hovered == null);
    try t.trackpad(x, first, -110);
    try t.advance(8);
    try std.testing.expectEqual(0, s.list.scroll_y);
    try t.endTrackpad(false);

    try t.mouseDown(x, first);
    for ([_]usize{ 7, 10, 3 }) |i| {
        try t.moveMouse(x, b.chat_navigator.tickY(rail, i, rows.len));
        try t.advance(8);
        try std.testing.expectEqual(i, s.navigator.hovered.?);
        const target = s.list.rowOffset(s.navigator.markers.items[i].list_index);
        try std.testing.expectApproxEqAbs(target, s.painted_scroll_y.?, 0.01);
        try std.testing.expectApproxEqAbs(target, s.list.scroll_y, 0.01);
    }
    // Release can have a newer pointer location than the final move.
    try t.mouseUp(x, b.chat_navigator.tickY(rail, 6, rows.len));
    try t.advance(8);
    try std.testing.expect(!s.navigator.dragging and s.navigator.scroll == null);
    try std.testing.expectEqual(s.list.rowOffset(s.navigator.markers.items[6].list_index), s.painted_scroll_y.?);
}

test "a large scroll can cross the complete history in both directions without another request" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "a");
    var rows: [40]struct { ID: []const u8, Seq: usize, Kind: []const u8 = "input", Text: []const u8 = "prompt" } = undefined;
    var ids: [40][9]u8 = undefined;
    for (&rows, &ids, 0..) |*row_data, *id, i| {
        row_data.* = .{ .ID = try std.fmt.bufPrint(id, "q{d}", .{i}), .Seq = if (i < 20) i + 1 else i + 80 };
    }
    const tail = try std.json.Stringify.valueAlloc(a, .{ .HasOlder = true, .Timeline = rows[20..] }, .{});
    defer a.free(tail);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, tail), "a");
    const earlier = try std.json.Stringify.valueAlloc(a, .{ .Before = 100, .Entries = rows[0..20] }, .{});
    defer a.free(earlier);
    const Cache = @typeInfo(@TypeOf(store.history_cache.?)).pointer.child;
    const Source = struct {
        data: []const u8,
        pub fn read(self: @This(), before: i64) !std.json.Parsed(b.p.History) {
            try std.testing.expectEqual(100, before);
            return b.p.parse(b.p.History, std.testing.allocator, self.data);
        }
    };
    store.history_cache = try Cache.collect(a, 100, Source{ .data = earlier }, .{});
    const prefix = store.history_cache;
    var view: b.Store = undefined;
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const t = try b.ui.tester.Tester.init(a, 740, 560, false);
    defer t.deinit();
    t.ctx.scheduler.reduce_motion = true;
    var f = b.Frame{ .c = t.ctx, .s = &work, .store = try store.historyView(&view), .snap = .{} };
    t.setView(ChatTestView.draw, &f);
    try t.frame();
    const s = &work.timeline;
    for ([_]bool{ false, true }) |touch| {
        s.list.scrollTo(0);
        try t.advance(16);
        if (touch) try t.trackpad(300, 200, 1e6) else try t.wheel(300, 200, 1e6);
        try t.advance(16);
        try std.testing.expect(!s.history_slot and !f.store.has_older);
        try std.testing.expect(s.list.maxScroll() > 0);
        try std.testing.expectEqual(s.list.maxScroll(), s.list.scroll_y);
        if (touch) try t.trackpad(300, 200, -1e6) else try t.wheel(300, 200, -1e6);
        try t.advance(16);
        try std.testing.expectEqual(0, s.list.scroll_y);
        try std.testing.expectEqual(40, s.segments.items.len);
        try std.testing.expectEqual(1, f.store.timeline[0].Seq);
        try std.testing.expectEqual(119, f.store.timeline[39].Seq);
        try std.testing.expect(store.history_cache == prefix and store.pending_history == null);
    }
}

test "a submitted choice replaces just its question and never adds a user bubble" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "a");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const t = try b.ui.tester.Tester.init(a, 740, 560, false);
    defer t.deinit();
    t.ctx.scheduler.reduce_motion = true;
    var f = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
    t.setView(ChatTestView.draw, &f);
    const header =
        \\{"Threads":[{"ID":"a","ProjectID":"p"}],"Timeline":[
    ;
    const questions =
        \\{"Seq":1,"ID":"a1","Kind":"event","Title":"async_user_input","Text":"{\"questions\":[{\"question\":\"Target?\",\"options\":[\"Mac\",\"Linux\"]}]}"},
        \\{"Seq":2,"ID":"a2","Kind":"event","Title":"async_user_input","Text":"{\"questions\":[{\"question\":\"Version?\"}]}"}
    ;
    const answer =
        \\{"Seq":3,"ID":"reply","Kind":"steer","Text":"Target?: Mac","AskReply":{"QuestionID":"a1","QuestionSeq":1,"Choices":["Mac"]}}
    ;
    const s = &work.timeline;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, header ++ questions ++ "]}"), "a");
    try t.frame();
    try std.testing.expectEqual(2, s.async_asks.items.len);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, header ++ questions ++ "," ++ answer ++ "]}"), "a");
    try t.advance(33);
    try std.testing.expectEqualSlices(usize, &.{1}, s.async_asks.items);
    try std.testing.expectEqual(2, s.segments.items.len);
    try std.testing.expectEqual(0, s.segments.items[0].start);
    try std.testing.expectEqualStrings("Mac", (try selectedChoices(f.c, store.timeline, &s.ask_replies, 0)).?[0]);
    try std.testing.expectEqual(0, s.navigator.markers.items.len);

    // A cold history page may initially contain only the answer. Prepending
    // the question moves the same single result back to its original position.
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, header ++ answer ++ "]}"), "a");
    try t.advance(33);
    try std.testing.expectEqual(1, s.segments.items.len);
    try std.testing.expectEqualStrings("Mac", (try selectedChoices(f.c, store.timeline, &s.ask_replies, 0)).?[0]);
    const rest =
        \\,{"Seq":4,"ID":"reply2","Kind":"input","Text":"Version?: beta","AskReply":{"QuestionID":"a2","Choices":["beta"]}},
        \\{"Seq":5,"ID":"user","Kind":"steer","Text":"One more thing"}
        \\]}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, header ++ questions ++ "," ++ answer ++ rest), "a");
    try t.advance(33);
    try std.testing.expectEqual(0, s.async_asks.items.len);
    try std.testing.expectEqual(3, s.segments.items.len);
    try std.testing.expectEqual(4, s.segments.items[2].start);
    try std.testing.expectEqualStrings("beta", (try selectedChoices(f.c, store.timeline, &s.ask_replies, 1)).?[0]);
    try std.testing.expect(try selectedChoices(f.c, store.timeline, &s.ask_replies, 4) == null);

    try store.select("p", "b");
    const older =
        \\{"Threads":[{"ID":"b","ProjectID":"p"}],"Timeline":[
        \\{"Seq":1,"ID":"a1","Kind":"event","Title":"async_user_input","Text":"{\"questions\":[{\"question\":\"Target?\",\"options\":[\"Linux\"]}]}"},
        \\{"Seq":2,"ID":"reply","Kind":"steer","Text":"Target?: Linux"}]}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, older), "b");
    try t.advance(33);
    try std.testing.expectEqual(1, s.segments.items.len);
    try std.testing.expectEqualStrings("Linux", (try selectedChoices(f.c, store.timeline, &s.ask_replies, 0)).?[0]);
}

test "a steer in legacy history keeps the trailing reply together and earlier work in the turn" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    try store.select("p", "a");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const t = try b.ui.tester.Tester.init(a, 860, 720, false);
    defer t.deinit();
    t.ctx.scheduler.reduce_motion = true;
    var f = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
    t.setView(ChatTestView.draw, &f);
    const history =
        \\{"Threads":[{"ID":"a","ProjectID":"p"}],"Timeline":[
        \\{"Seq":1,"ID":"q","RunID":"r","Kind":"input","Text":"Check memory."},
        \\{"Seq":2,"ID":"p1","RunID":"r","Kind":"assistant","Text":"I will inspect the graphs."},
        \\{"Seq":3,"ID":"u","RunID":"r","Kind":"steer","Text":"Include Linux."},
        \\{"Seq":4,"ID":"p2","RunID":"r","Kind":"assistant","Text":"Measuring both builds."},
        \\{"Seq":5,"ID":"t","RunID":"r","Kind":"tool","Title":"Shell","Text":"test"},
        \\{"Seq":6,"ID":"a1","RunID":"r","Kind":"assistant","Text":"Results:"},
        \\{"Seq":7,"ID":"a2","RunID":"r","Kind":"assistant","Text":"Both passed."}]}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, history), "a");
    try t.frame();
    const s = &work.timeline;
    try std.testing.expectEqual(5, s.segments.items.len);
    try std.testing.expect(s.segments.items[1].kind == .turn and s.segments.items[1].expandable);
    for (s.segments.items[2..], [_]usize{ 2, 5, 6 }) |g, expected| try std.testing.expectEqual(expected, g.start);

    // Opening the receipt restores the original order on both sides of the steer.
    try s.expanded.put(a, turnKey("a", "r"), {});
    s.revision = null;
    try t.advance(16);
    try std.testing.expectEqual(8, s.segments.items.len);
    for (s.segments.items[2..], 1..) |g, index| {
        try std.testing.expectEqual(index, g.start);
        try std.testing.expectEqual(index == 1 or index == 3 or index == 4, g.parent_turn != 0);
    }

    // Old Codex stores each complete agentMessage separately, even when no
    // tools arrived between the last commentary and the final answer.
    const codex_history =
        \\{"Threads":[{"ID":"a","ProjectID":"p","Runtime":"claude"}],"Timeline":[
        \\{"Seq":1,"ID":"q","RunID":"old","Kind":"input","Text":"Check memory."},
        \\{"Seq":2,"ID":"p","Runtime":"codex","RunID":"old","Kind":"assistant","Text":"Checking."},
        \\{"Seq":3,"ID":"a","Runtime":"codex","RunID":"old","Kind":"assistant","Text":"Passed."}]}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, codex_history), "a");
    try t.advance(16);
    try std.testing.expectEqual(3, s.segments.items.len);
    try std.testing.expect(s.segments.items[1].kind == .turn and s.segments.items[1].expandable);
    try std.testing.expectEqual(2, s.segments.items[2].start);
}

test "legacy rows without run IDs retain reply continuation and merged tools" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    try store.select("p", "a");
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a,
        \\{"Threads":[{"ID":"a","ProjectID":"p"}],"Timeline":[
        \\{"Seq":1,"ID":"a","Kind":"input","Text":"Check"},
        \\{"Seq":2,"ID":"b","Kind":"assistant","Text":"First"},
        \\{"Seq":3,"ID":"c","Kind":"assistant","Text":"Second"},
        \\{"Seq":4,"ID":"d","Kind":"tool","Title":"Shell","Text":"pwd","Status":"completed"},
        \\{"Seq":5,"ID":"e","Kind":"tool","Title":"Shell","Text":"ls","Status":"completed"},
        \\{"Seq":6,"ID":"f","Kind":"assistant","Text":"Done."}]}
    ), "a");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const t = try b.ui.tester.Tester.init(a, 740, 560, false);
    defer t.deinit();
    var f = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
    t.setView(ChatTestView.draw, &f);
    try t.frame();
    const rows = work.timeline.segments.items;
    try std.testing.expectEqual(5, rows.len);
    try std.testing.expect(!rows[1].omit_avatar and rows[2].omit_avatar);
    try std.testing.expectEqual(Kind.tools, rows[3].kind);
    try std.testing.expectEqual(2, rows[3].calls);
    try std.testing.expect(!rows[4].omit_avatar);
}

test "delayed usage is attached to the latest reply in the matching run" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    try store.select("p", "a");
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a,
        \\{"Threads":[{"ID":"a","ProjectID":"p"}],"Timeline":[
        \\{"Seq":1,"ID":"a","Kind":"assistant","RunID":"one","Text":"first"},
        \\{"Seq":2,"ID":"b","Kind":"assistant","RunID":"two","Text":"second"},
        \\{"Seq":3,"ID":"a-tokens","Kind":"usage","RunID":"one"},
        \\{"Seq":4,"ID":"c","Kind":"assistant","RunID":"three","Text":"third"},
        \\{"Seq":5,"ID":"b-tokens","Kind":"usage","RunID":"two"},
        \\{"Seq":6,"ID":"c-tokens","Kind":"usage","RunID":"three"}]}
    ), "a");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const t = try b.ui.tester.Tester.init(a, 740, 560, false);
    defer t.deinit();
    var f = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
    t.setView(ChatTestView.draw, &f);
    try t.frame();
    const usage = &work.timeline.usage;
    try std.testing.expectEqual(3, usage.count());
    try std.testing.expectEqual(2, usage.get(0).?);
    try std.testing.expectEqual(4, usage.get(1).?);
    try std.testing.expectEqual(5, usage.get(3).?);
}

test "a partial turn keeps its receipt and bottom position when older history arrives" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "partial-turn");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "a");
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a,
        \\{"Threads":[{"ID":"a","ProjectID":"p","LastActiveAt":"unchanged"}],"HasOlder":true,"Timeline":[
        \\{"Seq":50,"ID":"call","RunID":"r","Kind":"tool","Title":"shell","Status":"completed","Text":"pwd"},
        \\{"Seq":50,"ID":"other-usage-ctx","RunID":"other","Kind":"usage"},
        \\{"Seq":50,"ID":"r-usage-ctx","RunID":"r","Kind":"usage","Text":"{\"output_tokens\":72}"},
        \\{"Seq":51,"ID":"note","RunID":"r","Kind":"assistant","Phase":"commentary","Text":"Checking"},
        \\{"Seq":52,"ID":"answer","RunID":"r","Kind":"assistant","Phase":"final_answer","Text":"Done"}]}
    ), "a");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(a, 820, 560, false);
    defer tester.deinit();
    var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    tester.setView(ChatTestView.draw, &f);
    try tester.frame();
    const s = &work.timeline;
    try t.expectEqual(1, s.usage.count());
    try t.expectEqual(2, s.usage.get(4).?);
    try t.expectEqual(0, s.rows_painted);
    const height = s.list.rowHeight(s.list.itemCount() - 2);
    const y = s.list.rowOffset(s.list.itemCount() - 2) + s.list.viewport_h - s.list.totalHeight();
    const Source = struct {
        pub fn read(_: @This(), _: i64) !std.json.Parsed(b.p.History) {
            return b.p.parse(b.p.History, t.allocator,
                \\{"Entries":[
                \\{"Seq":1,"ID":"older","Kind":"assistant","Text":"1\n\n2\n\n3\n\n4\n\n5\n\n6\n\n7\n\n8\n\n9\n\n10\n\n11\n\n12\n\n13\n\n14\n\n15\n\n16\n\n17\n\n18\n\n19\n\n20"},
                \\{"Seq":2,"ID":"question","RunID":"r","Kind":"input","Text":"Check"},
                \\{"Seq":3,"ID":"usage","RunID":"r","Kind":"usage","Text":"{\"output_tokens\":72}"}]}
            );
        }
    };
    const Cache = @typeInfo(@TypeOf(store.history_cache.?)).pointer.child;
    store.history_cache = try Cache.collect(a, 50, Source{}, .{});
    store.dirty_chat += 1;
    var view: b.Store = undefined;
    f.store = try store.historyView(&view);
    try tester.advance(80);
    try t.expectEqual(1, s.usage.count());
    try t.expectEqual(0, s.arrival_times.count());
    try t.expect(s.list.scroll_y > 0 and s.paint_offset == 0);
    try t.expectEqual(height, s.list.rowHeight(s.list.itemCount() - 2));
    try t.expectApproxEqAbs(y, s.list.rowOffset(s.list.itemCount() - 2) - s.list.scroll_y, 0.5);
    try revisitTail(tester, &f, &store);
    try t.expect(s.paint_offset > 0);
    try t.expectApproxEqAbs(y, s.list.rowOffset(s.list.itemCount() - 2) + s.paint_offset, 0.5);
    f.store = &view;
    view.dirty_chat += 1;
    try tester.advance(16);
    try t.expectApproxEqAbs(y, s.list.rowOffset(s.list.itemCount() - 2) - s.list.scroll_y, 0.5);
}

test "an interrupted Markdown cache fill can retry the same bytes" {
    const t = std.testing;
    var limited = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 1 });
    var cached = Document{ .content = .{ .owned = .init(limited.allocator()) }, .revision = 1 };
    defer cached.deinit();
    const src = "## Header\n\n**body**";
    try t.expectError(error.OutOfMemory, cached.extendOwned(src));
    try t.expect(cached.revision == null and cached.content.owned.source.len == 0);
    limited.fail_index = std.math.maxInt(usize);
    try cached.extendOwned(src);
    try t.expectEqual(2, cached.content.owned.blocks.len);
}

test "settled Markdown binds current bytes, handles same-size replacement and resumes owned streaming" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(a, 740, 560, false);
    defer tester.deinit();
    var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    const s = &work.timeline;
    const text = try a.alloc(u8, 70 << 10);
    defer a.free(text);
    @memset(text, 'a');
    const replacement = try a.dupe(u8, text);
    defer a.free(replacement);
    const doc = try cachedDocument(&f, 7, text, true);
    try t.expect(doc.source.ptr == text.ptr);
    try t.expect(s.docs.getPtr(7).?.content.index.data.source.len == 0);
    try t.expect(s.doc_bytes < text.len);
    const moved = try cachedDocument(&f, 7, replacement, true);
    try t.expect(moved.source.ptr == replacement.ptr);
    try t.expect(moved.blocks.ptr == doc.blocks.ptr);
    store.dirty_chat += 1;
    @memcpy(replacement[0..2], "# ");
    const changed = try cachedDocument(&f, 7, replacement, true);
    try t.expectEqual(md.BlockKind.heading, changed.blocks[0].kind);
    const owned = try document(&f, 7, replacement[0 .. replacement.len - 1]);
    try t.expect(owned.source.ptr != replacement.ptr);
    try t.expect(s.doc_bytes >= replacement.len - 1);
    const done = try cachedDocument(&f, 7, replacement, true);
    try t.expectEqualStrings(replacement, done.source);
    try t.expectEqual(md.BlockKind.heading, done.blocks[0].kind);
    try t.expectEqual(done.retainedBytes(), s.doc_bytes);
    try t.expect(s.doc_bytes < text.len);
}

test "context compaction owns one live divider and gauge until completion or interruption" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "compaction");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "a");
    const tester = try b.ui.tester.Tester.init(a, 900, 600, true);
    defer tester.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    work.language = .zh_CN;
    const Host = struct {
        state: *b.WorkbenchState,
        store: *b.Store,
        fn paint(c: *b.C, r: b.R) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            _ = try b.paintChecked(c, h.state, h.store, r);
        }
    };
    var host = Host{ .state = &work, .store = &store };
    tester.setView(Host.paint, &host);
    const start =
        \\{"Projects":[{"ID":"p","Name":"Project"}],"Threads":[{"ID":"a","ProjectID":"p","Runtime":"codex"},{"ID":"b","ProjectID":"p"}],
        \\"Runs":[{"ThreadID":"a","Runtime":"codex","ID":"r","State":
    ;
    const input =
        \\}],"Timeline":[{"Seq":1,"ID":"q","Kind":"input","RunID":"r","Text":"Review"},
    ;
    const event =
        \\{"Seq":3,"ID":"ctx","Kind":"event","RunID":"r","Title":"compaction","Status":
    ;
    const active = start ++ "\"running\"" ++ input;
    const live = event ++ "\"inProgress\"}]}";
    const stale =
        \\{"Seq":3,"ID":"old","Kind":"event","RunID":"old","Title":"compaction","Status":"inProgress"}]}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, active ++ stale), "a");
    try tester.frame();
    try t.expect(!work.timeline.compacting);
    try t.expectEqual(.idle, work.context_fx.kind);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, active ++ live), "a");
    try tester.advance(50);
    try tester.advance(50);
    const s = &work.timeline;
    try t.expect(s.compacting and s.show_now);
    try t.expectEqual(2, s.segments.items.len); // Input and timer, no empty event bubble.
    try t.expectEqual(.compacting_live, work.context_fx.kind);
    try t.expect(work.context_fx.elapsed > 0);
    try t.expect(!ChatTestView.visible(tester, b.id("trace.stop")));
    try t.expect(ChatTestView.visible(tester, b.keyId(b.id("trace.now"), "r")));

    const tool =
        \\{"Seq":2,"ID":"cmd","Kind":"tool","RunID":"r","Title":"Shell","Status":"completed"},
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, active ++ tool ++ live), "a");
    try tester.advance(50);
    try t.expect(s.compacting and s.show_now and !s.segments.items[2].live);
    try t.expectEqual(1, work.telemetry_cache.stats.tool_calls);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, active ++ tool ++ event ++ "\"completed\"}]}"), "a");
    try tester.advance(50);
    try t.expect(!s.compacting and !s.show_now and s.segments.items[2].live);
    try t.expectEqual(1, work.telemetry_cache.stats.compact_count);
    try t.expectEqual(.compacted, work.context_fx.kind);

    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, active ++ live), "a");
    try tester.advance(50);
    try t.expect(s.compacting);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, start ++ "\"cancelling\"" ++ input ++ live), "a");
    try tester.advance(50);
    try t.expect(!s.compacting);
    try t.expectEqual(.idle, work.context_fx.kind);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, active ++ live), "a");
    try tester.advance(50);
    try store.select("p", "b");
    try tester.advance(50);
    try t.expect(!s.compacting and !s.show_now);
    try t.expectEqual(.idle, work.context_fx.kind);
}

test "progress stays live until the turn ends and never claims a reply receipt" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "a");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const t = try b.ui.tester.Tester.init(a, 860, 720, true);
    defer t.deinit();
    t.ctx.scheduler.reduce_motion = true;
    var f = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
    t.setView(ChatTestView.draw, &f);
    const head =
        \\{"Threads":[{"ID":"a","ProjectID":"p"}],"Runs":[{"ThreadID":"a","ID":"r","State":
    ;
    const progress =
        \\}],"Timeline":[{"Seq":1,"ID":"q","RunID":"r","Kind":"input","Text":"Check both."},
        \\{"Seq":2,"ID":"p","RunID":"r","Kind":"assistant","Phase":"commentary","Text":"Checking.","Status":"completed"},
        \\{"Seq":3,"ID":"usage","RunID":"r","Kind":"usage","Text":"{\"output_tokens\":12}"}
    ;
    const live = head ++ "\"running\"" ++ progress;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, live ++ "]}"), "a");
    try t.frame();
    const s = &work.timeline;
    try std.testing.expectEqual(3, s.segments.items.len);
    try std.testing.expect(s.segments.items[2].activity_footer and !s.segments.items[2].live);
    try std.testing.expect((try tailActivity(&f)).phase == .thinking);
    try std.testing.expect(s.reply_finish == null and s.usage.count() == 0);
    try std.testing.expect(ChatTestView.visible(t, b.keyId(b.id("trace.now"), "r")));

    const answer =
        \\,{"Seq":4,"ID":"answer","RunID":"r","Kind":"assistant","Phase":"final_answer","Text":"Both passed.","Status":
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, live ++ answer ++ "\"inProgress\"}]}"), "a");
    try t.advance(32);
    try std.testing.expect((try tailActivity(&f)).phase == .streaming);
    try std.testing.expect(s.usage.count() == 0);
    try std.testing.expect(s.segments.items[3].live);

    const done = head ++ "\"completed\"" ++ progress ++ answer ++ "\"completed\"}]}";
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, done), "a");
    try t.advance(32);
    try std.testing.expectEqual(3, s.segments.items.len);
    try std.testing.expectEqual(3, s.segments.items[2].start);
    try std.testing.expectEqual(2, s.usage.get(3).?);
    try std.testing.expect(!s.usage.contains(1));

    // A late correction can change only the phase. The sender need not
    // change the sequence, status or text for the workbench to reclassify it.
    const revision = store.dirty_chat;
    try store.applySnapshotV2(.{ .timeline_delta = true, .timeline = try b.p.parse(?[]const b.p.Entry, a,
        \\[{"Seq":4,"ID":"answer","RunID":"r","Kind":"assistant","Phase":"commentary","Text":"Both passed.","Status":"completed"}]
    ) }, "a");
    try t.advance(32);
    try std.testing.expect(store.dirty_chat != revision);
    try std.testing.expectEqual(2, s.segments.items.len);
    try std.testing.expectEqual(0, s.usage.count());
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a,
        \\{"Threads":[{"ID":"a","ProjectID":"p"}],"TimelineDelta":true,"Timeline":[
        \\{"Seq":4,"ID":"answer","RunID":"r","Kind":"assistant","Phase":"final_answer","Text":"Both passed.","Status":"completed"}]}
    ), "a");
    try t.advance(32);
    try std.testing.expectEqual(3, s.segments.items.len);
    try std.testing.expectEqual(2, s.usage.get(3).?);

    // A stopped turn can have a completed message and a token report, but no answer.
    const stopped = head ++ "\"interrupted\"" ++ progress ++ "]}";
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, stopped), "a");
    try t.advance(32);
    try std.testing.expectEqual(2, s.segments.items.len);
    try std.testing.expect(s.segments.items[1].expandable);
    try std.testing.expectEqual(0, s.usage.count());
}

test "an inline choice keeps only explicit answer parts outside the completed turn" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    try store.select("p", "a");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const t = try b.ui.tester.Tester.init(a, 860, 720, false);
    defer t.deinit();
    t.ctx.scheduler.reduce_motion = true;
    var f = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
    t.setView(ChatTestView.draw, &f);
    const history =
        \\{"Threads":[{"ID":"a","ProjectID":"p"}],"Timeline":[
        \\{"Seq":1,"ID":"q","RunID":"r","Kind":"input","Text":"Check."},
        \\{"Seq":2,"ID":"p1","RunID":"r","Kind":"assistant","Text":"Before the question."},
        \\{"Seq":3,"ID":"ask","RunID":"r","Kind":"event","Title":"async_user_input","Text":"{\"questions\":[{\"question\":\"Target?\",\"options\":[\"Mac\",\"Linux\"]}]}"},
        \\{"Seq":4,"ID":"u","RunID":"r","Kind":"steer","Text":"Target?: Mac","AskReply":{"QuestionID":"ask","Choices":["Mac"]}},
        \\{"Seq":5,"ID":"p2","RunID":"r","Kind":"assistant","Phase":"commentary","Text":"Checking."},
        \\{"Seq":6,"ID":"a1","RunID":"r","Kind":"assistant","Phase":"final_answer","Text":"Results:"},
        \\{"Seq":7,"ID":"t","RunID":"r","Kind":"tool","Title":"Shell","Text":"background"},
        \\{"Seq":8,"ID":"a2","RunID":"r","Kind":"assistant","Phase":"final_answer","Text":"Passed."},
        \\{"Seq":9,"ID":"p3","RunID":"r","Kind":"assistant","Phase":"commentary","Text":"Late progress."},
        \\{"Seq":10,"ID":"usage","RunID":"r","Kind":"usage","Text":"{\"output_tokens\":42}"}]}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, history), "a");
    try t.frame();
    const s = &work.timeline;
    try std.testing.expectEqual(5, s.segments.items.len);
    for (s.segments.items[2..], [_]usize{ 2, 5, 7 }) |g, index| try std.testing.expectEqual(index, g.start);
    try std.testing.expectEqualStrings("Mac", (try selectedChoices(f.c, store.timeline, &s.ask_replies, 2)).?[0]);
    try std.testing.expectEqual(1, s.usage.count());
    try std.testing.expectEqual(9, s.usage.get(7).?);
}

test "scrolling across settled history does not retain per-message reveal tracks" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    const tester = try b.ui.tester.Tester.init(a, 860, 480, false);
    defer tester.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    var frame = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    try tester.ctx.beginFrame(860, 480, 1, 1.0);
    const s = &work.timeline;
    try s.segments.append(a, .{ .key = 999, .start = 9, .end = 10 });
    const src = "原始消息 **done**";
    for (1..401) |key| {
        const p = try paced(&frame, .{ .key = key, .start = 0, .end = 1 }, src);
        try t.expectEqual(src.len, p.shown);
        try t.expect(!p.active(0));
        try t.expect(revealFor(&frame, p.pacer, true) == null);
    }
    try t.expectEqual(0, s.streams.count());
    var g = Segment{ .key = 3, .start = 0, .end = 1, .live = true };
    const live = try paced(&frame, g, src);
    try t.expect(live.pacer != null and s.streams.count() == 1);
    _ = try tester.ctx.finishFrame(false);
    try tester.ctx.beginFrame(860, 480, 1, 1.02);
    g.live = false;
    const finished = try paced(&frame, g, src ++ "!");
    try t.expectEqual(src.len + 1, finished.shown);
    try t.expect(!finished.active(0));
    try t.expect((try paced(&frame, s.segments.getLast(), src)).pacer != null);
    try t.expectEqual(2, s.streams.count());
    _ = try tester.ctx.finishFrame(false);
}

test "tool refresh owns provider labels and document eviction keeps the current frame" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    const tester = try b.ui.tester.Tester.init(a, 860, 480, false);
    defer tester.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    var frame = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    var buffer: [64]u8 = undefined;
    for (1..129) |i| {
        try tester.ctx.beginFrame(860, 480, 1, @as(f64, @floatFromInt(i)) / 60);
        const custom = try std.fmt.bufPrint(&buffer, "provider-{d}", .{i % 3});
        const cached_meta = try cachedToolMeta(&frame, tester.ctx.temp(), .{
            .ID = "build",
            .Kind = "tool",
            .Title = "Shell",
            .Text = "zig build test",
            .Status = custom,
        }, true);
        _ = try cached_meta.motion.update(&frame, .unknown, custom);
        @memset(&buffer, '?');
        try t.expect(std.mem.startsWith(u8, cached_meta.motion.to.custom, "provider-"));
        try t.expectEqual(1, work.timeline.tool_cache.count());
        _ = try tester.ctx.finishFrame(false);
    }
    const old = try document(&frame, 10, "first **report**");
    try t.expectEqual(old.retainedBytes(), work.timeline.doc_bytes);
    tester.ctx.serial += 1;
    _ = try document(&frame, 11, "current");
    const current = try document(&frame, 11, "current reply");
    const bytes = current.retainedBytes();
    work.timeline.trimDocuments(a, tester.ctx.serial, 0);
    try t.expect(!work.timeline.docs.contains(10));
    try t.expectEqualStrings("current reply", work.timeline.docs.get(11).?.content.owned.source);
    try t.expectEqual(bytes, work.timeline.doc_bytes);
    work.timeline.trimDocuments(a, tester.ctx.serial + 1, 0);
    try t.expectEqual(0, work.timeline.doc_bytes);
    try t.expectEqual(0, work.timeline.docs.count());
}

test "execution stays visible after tools and a steer while retry follows the selected run" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "a");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    work.language = .zh_CN;
    work.now_unix = @divFloor(timestamp("2026-12-22T10:26:02Z").?, 1_000_000);
    const tester = try b.ui.tester.Tester.init(a, 652, 560, true);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    tester.setView(ChatTestView.draw, &f);
    const start =
        \\{"Threads":[{"ID":"a","ProjectID":"p"},{"ID":"b","ProjectID":"p"}],
        \\"Runs":[{"ThreadID":"a","ID":"r","State":"running","StartedAt":"2026-12-22T10:17:41Z"}],
        \\"Timeline":[{"Seq":1,"ID":"q","Kind":"input","RunID":"r","Text":"Start"},
        \\{"Seq":2,"ID":"a1","Kind":"tool","RunID":"r","Title":"Shell","Status":"completed","EndedAt":"2026-12-22T10:24:02Z"},
        \\{"Seq":3,"ID":"a2","Kind":"tool","RunID":"r","Title":"Read","Status":"completed","EndedAt":"2026-12-22T10:23:59Z"},
        \\{"Seq":4,"ID":"u","Kind":"steer","RunID":"r","Status":"acknowledged","Text":"Keep going","StartedAt":"2026-12-22T10:25:48Z"}]}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, start), "a");
    try tester.frame();
    const activity = try tailActivity(&f);
    try t.expectEqualStrings("执行中", activity.verb);
    try t.expectEqual(.tool_shell, activity.phase);
    try t.expect(ChatTestView.visible(tester, b.keyId(b.id("trace.now"), "r")));
    work.now_unix += 120;
    try tester.advance(120_000);
    try t.expectEqualStrings("执行中", (try tailActivity(&f)).verb);

    var child_rows = [_]b.p.Entry{
        .{ .RunID = "old", .Kind = "tool", .Status = "running" },
        .{ .RunID = "r", .Kind = "tool", .Status = "inProgress" },
        .{ .RunID = "r", .Kind = "tool", .Status = "completed", .EndedAt = "2026-12-22T10:25:54Z" },
        .{ .RunID = "r", .Kind = "usage", .EndedAt = "2026-12-22T10:26:01Z" },
    };
    const side = SideConversation{ .entries = &child_rows, .child_run = f.run, .runtime = "codex", .running = true };
    try t.expect(try sideActivity(&f, side) == null);
    child_rows[1].Status = "completed";
    child_rows[1].EndedAt = "2026-12-22T10:25:51Z";
    try t.expectEqualStrings("执行中", (try sideActivity(&f, side)).?.verb);
    work.language = .en;
    try t.expectEqualStrings("Executing", (try sideActivity(&f, side)).?.verb);
    try t.expectEqualStrings("Executing", (try tailActivity(&f)).verb);
    work.language = .zh_CN;

    try store.applySnapshotV2(.{ .runs = try b.p.parse(?[]const b.p.Run, a,
        \\[{"ThreadID":"a","ID":"r","State":"running","Retry":{"Attempt":1,"Limit":5}}]
    ) }, "a");
    try tester.advance(16);
    try t.expectEqualStrings("正在重连 (1/5)", (try tailActivity(&f)).verb);
    try t.expect(ChatTestView.visible(tester, b.keyId(b.id("trace.now"), "r")));
    try store.applySnapshotV2(.{ .runs = try b.p.parse(?[]const b.p.Run, a,
        \\[{"ThreadID":"a","ID":"r","State":"running","Retry":{}}]
    ) }, "a");
    try tester.advance(16);
    try t.expectEqualStrings("正在重试", (try tailActivity(&f)).verb);
    work.language = .en;
    try store.applySnapshotV2(.{
        .runs = try b.p.parse(?[]const b.p.Run, a,
            \\[{"ThreadID":"a","ID":"r","State":"running"},{"ThreadID":"b","ID":"other","State":"running","Retry":{"Attempt":2,"Limit":3}}]
        ),
        .timeline_delta = true,
        .timeline = try b.p.parse(?[]const b.p.Entry, a,
            \\[{"Seq":5,"ID":"reply","Kind":"assistant","RunID":"r","Status":"inProgress","Text":"Resumed."}]
        ),
    }, "a");
    try tester.advance(16);
    try t.expectEqualStrings("Replying", (try tailActivity(&f)).verb);
    try store.select("p", "b");
    try tester.advance(16);
    try t.expect(!work.timeline.show_now);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a,
        \\{"Threads":[{"ID":"b","ProjectID":"p"}],"Runs":[{"ThreadID":"b","ID":"other","State":"cancelling","Retry":{"Attempt":2,"Limit":3}}]}
    ), "b");
    try tester.advance(16);
    try t.expectEqualStrings("Stopping", (try tailActivity(&f)).verb);
    try store.applySnapshotV2(.{ .runs = try b.p.parse(?[]const b.p.Run, a, "[]") }, "b");
    try tester.advance(16);
    try t.expect(f.run == null and !work.timeline.show_now);
    try t.expect(!ChatTestView.visible(tester, b.keyId(b.id("trace.now"), "other")));
}

test "tool bursts keep the execution label and animate each new call once" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "a");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    work.language = .zh_CN;
    const t = try b.ui.tester.Tester.init(a, 860, 480, true);
    defer t.deinit();
    var f = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
    t.setView(ChatTestView.draw, &f);
    const start =
        \\{"Threads":[{"ID":"a","ProjectID":"p"}],"Runs":[{"ThreadID":"a","ID":"r","State":"running"}],
        \\"Timeline":[{"Seq":1,"ID":"input","Kind":"input","RunID":"r","Text":"Question"}
    ;
    const first = start ++
        \\,{"Seq":2,"ID":"cmd","Kind":"tool","RunID":"r","Title":"shell","Text":"pwd","Status":"completed"}
    ;
    const batch = first ++
        \\,{"Seq":3,"ID":"read","Kind":"tool","RunID":"r","Title":"read","Text":"{}","Status":"completed"}
        \\,{"Seq":4,"ID":"mcp","Kind":"tool","RunID":"r","Title":"MCP","Text":"{}","Status":"running"}
    ;
    const arrivals = &work.timeline.tool_arrivals;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, first ++ "]}"), "a");
    try t.frame();
    try std.testing.expectEqual(0, arrivals.count());
    try std.testing.expectEqualStrings("执行中", (try tailActivity(&f)).verb);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, batch ++ "]}"), "a");
    try t.advance(16);
    const activity = try tailActivity(&f);
    try std.testing.expectEqualStrings("执行中", activity.verb);
    try std.testing.expectEqualStrings("", activity.detail);
    try std.testing.expectEqual(2, arrivals.count());
    try std.testing.expect(t.ctx.animationRate() >= 60);
    const quick = arrivals.get(toolStepKey(&f, store.timeline[2])).?;
    const live = arrivals.get(toolStepKey(&f, store.timeline[3])).?;
    try std.testing.expect(quick.at < live.at);
    try t.advance(32);
    try std.testing.expect(quick.progress(t.ctx.now) > 0.0 and quick.progress(t.ctx.now) < 1.0);
    try t.advance(270);
    try std.testing.expectEqual(0, arrivals.count());
    try std.testing.expect(ChatTestView.visible(t, toolStepKey(&f, store.timeline[3])));
    const thinking = first ++
        \\,{"Seq":3,"ID":"read","Kind":"tool","RunID":"r","Title":"read","Status":"completed"}
        \\,{"Seq":4,"ID":"mcp","Kind":"tool","RunID":"r","Title":"MCP","Status":"completed"}
        \\,{"Seq":5,"ID":"note","Kind":"reasoning","RunID":"r","Text":"Checking."}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, thinking ++ "]}"), "a");
    try t.advance(16);
    try std.testing.expectEqualStrings("思考中", (try tailActivity(&f)).verb);
    try std.testing.expectEqual(0, arrivals.count());
    t.ctx.scheduler.reduce_motion = true;
    const next = thinking ++
        \\,{"Seq":6,"ID":"search","Kind":"tool","RunID":"r","Title":"search","Status":"running"}]}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, next), "a");
    try t.advance(16);
    try std.testing.expectEqualStrings("执行中", (try tailActivity(&f)).verb);
    try std.testing.expectEqual(0, arrivals.count());
}

test "consecutive identical tool calls merge onto one row with in-place flip transition and settle to 0 FPS" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "a");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    work.language = .zh_CN;
    const t = try b.ui.tester.Tester.init(a, 860, 480, true);
    defer t.deinit();
    var f = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
    t.setView(ChatTestView.draw, &f);

    const head =
        \\{"Threads":[{"ID":"a","ProjectID":"p"}],"Runs":[{"ThreadID":"a","ID":"r","State":"running"}],
        \\"Timeline":[{"Seq":1,"ID":"input","Kind":"input","RunID":"r","Text":"Check repo"}
        \\,{"Seq":2,"ID":"w1","Kind":"tool","RunID":"r","Title":"web_search","Text":"{\"query\":\"site:github.com/vercel-labs/agent-browser\"}","Status":"completed"}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, head ++ "]}"), "a");
    try t.frame();

    const slot0 = toolStepKey(&f, store.timeline[1]);
    try std.testing.expect(ChatTestView.visible(t, slot0));
    try std.testing.expectEqual(@as(usize, 0), work.timeline.tool_flips.count());

    // Stream a second consecutive web_search -> merges into slot0 with an in-place flip, NOT a new row.
    const merged = head ++
        \\,{"Seq":3,"ID":"w2","Kind":"tool","RunID":"r","Title":"web_search","Text":"{\"url\":\"https://raw.githubusercontent.com/vercel-labs/agent-browser/main/README.md\"}","Status":"running"}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, merged ++ "]}"), "a");
    try t.advance(16);

    const tool_seg = for (work.timeline.segments.items) |seg| {
        if (seg.kind == .tools) break seg;
    } else return error.MissingToolSegment;
    try std.testing.expectEqual(@as(usize, 2), tool_seg.calls);
    try std.testing.expectEqual(@as(usize, 1), tool_seg.rows);
    try std.testing.expectApproxEqAbs(@as(f32, 28), toolRowsHeight(&f, tool_seg), 0.01);
    try std.testing.expectEqual(@as(usize, 0), work.timeline.tool_arrivals.count());
    try std.testing.expectEqual(@as(usize, 1), work.timeline.tool_flips.count());
    const flip = work.timeline.tool_flips.get(slot0).?;
    try std.testing.expectEqual(slot0, flip.from_key);
    try std.testing.expectEqual(toolStepKey(&f, store.timeline[2]), flip.to_key);
    try std.testing.expect(t.ctx.animationRate() >= 60);

    // Mid-flip: flip progress is between 0 and 1, row remains single 28px slot.
    try t.advance(96);
    try std.testing.expect(flip.progress(t.ctx.now) > 0.1 and flip.progress(t.ctx.now) < 1.0);
    try std.testing.expect(ChatTestView.visible(t, slot0));
    try std.testing.expect(!ChatTestView.visible(t, toolStepKey(&f, store.timeline[2])));

    // After flip + pulse settle (> 440ms), flip entry retires cleanly.
    try t.advance(420);
    try std.testing.expectEqual(@as(usize, 0), work.timeline.tool_flips.count());

    // A different tool (shell) + another web_search start distinct rows (rows = 3, calls = 4).
    const mixed = merged ++
        \\,{"Seq":4,"ID":"sh1","Kind":"tool","RunID":"r","Title":"shell","Text":"gh api repos/x","Status":"failed"}
        \\,{"Seq":5,"ID":"w3","Kind":"tool","RunID":"r","Title":"web_search","Text":"{\"url\":\"https://github.com/vercel-labs/agent-browser/releases/tag/v0.45.1\"}","Status":"completed"}]}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, mixed), "a");
    try t.advance(16);
    const tool_seg2 = for (work.timeline.segments.items) |seg| {
        if (seg.kind == .tools) break seg;
    } else return error.MissingToolSegment;
    try std.testing.expectEqual(@as(usize, 4), tool_seg2.calls);
    try std.testing.expectEqual(@as(usize, 3), tool_seg2.rows);
    try std.testing.expectEqual(@as(usize, 2), work.timeline.tool_arrivals.count());
    try std.testing.expectEqual(@as(usize, 0), work.timeline.tool_flips.count());
}

test "merged tools reveal calls in order and fetch only the selected output as the run grows" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "a");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const t = try b.ui.tester.Tester.init(a, 860, 640, true);
    defer t.deinit();
    t.ctx.scheduler.reduce_motion = true;
    var f = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
    t.setView(ChatTestView.draw, &f);
    const head =
        \\{"Threads":[{"ID":"a","ProjectID":"p"}],"Runs":[{"ThreadID":"a","ID":"r","State":"running"}],
        \\"Timeline":[{"Seq":1,"ID":"input","Kind":"input","RunID":"r","Text":"Check repo"},
        \\{"Seq":2,"ID":"one","Kind":"tool","RunID":"r","Title":"shell","Text":"zig build","ExitCode":1,"DetailDeferred":true},
        \\{"Seq":3,"ID":"usage","Kind":"usage","RunID":"r","Text":"{}"},
        \\{"Seq":4,"ID":"two","Kind":"tool","RunID":"r","Title":"shell","Text":"zig version","Status":"completed","DetailDeferred":true}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, head ++ "]}"), "a");
    try t.frame();
    const s = &work.timeline;
    const group = entryKey("a", store.timeline[1]);
    const one = toolStepKey(&f, store.timeline[1]);
    const two = toolStepKey(&f, store.timeline[3]);
    const first = b.keyId(one, "call.row");
    const second = b.keyId(two, "call.row");
    try std.testing.expect(ChatTestView.visible(t, one) and !ChatTestView.visible(t, first));
    try ChatTestView.click(t, one);
    try t.frame();
    try std.testing.expectEqual(@as(f32, 56), s.disclosure_heights.get(group).?);
    try std.testing.expect(ChatTestView.visible(t, first) and ChatTestView.visible(t, second));
    try std.testing.expectEqual(0, s.wanted_details.items.len);
    try ChatTestView.click(t, first);
    try std.testing.expectEqual(1, s.wanted_details.items.len);
    try std.testing.expectEqualStrings("one", s.wanted_details.items[0].id);

    const more = head ++
        \\,{"Seq":5,"ID":"three","Kind":"tool","RunID":"r","Title":"shell","Text":"zig env","Status":"completed"},
        \\{"Seq":6,"ID":"four","Kind":"tool","RunID":"r","Title":"web_search","Text":"zig","Status":"completed"}]}
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, more), "a");
    try t.advance(16);
    try t.frame();
    const three = toolStepKey(&f, store.timeline[4]);
    const four = toolStepKey(&f, store.timeline[5]);
    try std.testing.expect(ChatTestView.visible(t, b.keyId(three, "call.row")));
    try std.testing.expectEqual(1, s.wanted_details.items.len);
    try std.testing.expectEqualStrings("one", s.wanted_details.items[0].id);
    try ChatTestView.click(t, second);
    try std.testing.expectEqual(2, s.wanted_details.items.len);
    try std.testing.expectEqualStrings("one", s.wanted_details.items[0].id);
    try std.testing.expectEqualStrings("two", s.wanted_details.items[1].id);
    try ChatTestView.click(t, one);
    try std.testing.expectEqual(0, s.wanted_details.items.len);
    try std.testing.expectEqual(@as(f32, 0), s.disclosure_heights.get(group).?);
    try std.testing.expect(!ChatTestView.visible(t, first) and !ChatTestView.visible(t, second));
    try t.frame();
    try ChatTestView.click(t, four);
    try std.testing.expect(s.inspected.contains(four));
    try std.testing.expect(!ChatTestView.visible(t, b.keyId(four, "call.row")));
}

test "subagent tool runs fold independently and keep per-call controls inside the reveal" {
    const View = struct {
        const entries = [_]b.p.Entry{
            .{ .Seq = 1, .ID = "one", .Kind = "tool", .Title = "shell", .Text = "zig version", .Status = "completed" },
            .{ .Seq = 2, .Kind = "usage" },
            .{ .Seq = 3, .ID = "two", .Kind = "tool", .Title = "shell", .Text = "zig build", .Status = "failed", .OutputTail = "build failed" },
            .{ .Seq = 4, .ID = "three", .Kind = "tool", .Title = "shell", .Text = "zig env", .Status = "running" },
        };
        fn draw(c: *b.C, area: b.R) !void {
            const f = b.Frame.get(c);
            _ = try paintSideConversation(f, b.id("child"), area, .{ .entries = f.store.timeline, .runtime = "codex", .running = true });
        }
    };
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    work.language = .en;
    const t = try b.ui.tester.Tester.init(a, 360, 460, true);
    defer t.deinit();
    store.connected = true;
    store.timeline = View.entries[0..3];
    var f = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
    t.setView(View.draw, &f);
    const group = w.childId(b.keyId(b.id("child"), "side.work"), 0);
    const slot = sideEntryKey(group, View.entries[0], 0);
    const last = sideEntryKey(group, View.entries[2], 1);
    const child = b.keyId(last, "call.row");
    try t.frame();
    try std.testing.expect(ChatTestView.visible(t, slot) and !ChatTestView.visible(t, child));
    try ChatTestView.click(t, slot);
    try t.advance(60);
    try std.testing.expect(!ChatTestView.visible(t, child));
    for (0..6) |_| try t.advance(60);
    try ChatTestView.click(t, child);
    for (0..6) |_| try t.advance(60);
    try std.testing.expect(work.timeline.inspected.contains(last) and !work.timeline.inspected.contains(slot));
    try ChatTestView.click(t, slot);
    for (0..6) |_| try t.advance(60);
    try std.testing.expect(!ChatTestView.visible(t, child));
    try std.testing.expect(!work.timeline.inspected.contains(b.keyId(slot, "tool.calls")));

    // A new call still flips in place and leaves the list folded.
    store.timeline = &View.entries;
    try t.advance(16);
    const flip = work.timeline.tool_flips.get(slot) orelse return error.MissingToolFlip;
    try std.testing.expectEqual(last, flip.from_key);
    try std.testing.expectEqual(sideEntryKey(group, View.entries[3], 2), flip.to_key);
    try t.advance(90);
    try std.testing.expect(ChatTestView.visible(t, slot) and !ChatTestView.visible(t, child));
}

test "opening a blocking question drains the visible reply and paces later deltas, then rests" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "waiting-answer");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "a");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(a, 900, 620, true);
    defer tester.deinit();
    var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    tester.setView(ChatTestView.draw, &f);
    const head =
        \\{"CutoffSeq":1,"Threads":[{"ID":"a","ProjectID":"p"}],"Runs":[{"ThreadID":"a","ID":"r","State":"running"}],
    ;
    const pending =
        \\"Approvals":[{"ID":"q","ThreadID":"a","RunID":"r","State":"pending","Method":"item/tool/requestUserInput","Summary":"{\"questions\":[{\"question\":\"Proceed?\"}]}"}],
    ;
    const body =
        \\"Timeline":[{"Seq":1,"ID":"input","Kind":"input","RunID":"r","Text":"Question"},{"Seq":2,"ID":"answer","Kind":"assistant","RunID":"r","Text":"Checking
    ;
    const first = " the separate directories for every agent. This text is still being displayed when the question opens.";
    const final = first ++ " 这是卡片弹出后到达的最后一段文字，应该逐字显示。";
    const live = "\",\"Status\":\"running\"}]}";
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, head ++ body ++ live), "a");
    try tester.frame();
    try tester.advance(300);
    const key = entryKey("a", store.timeline[1]);
    const streams = &work.timeline.streams;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, head ++ body ++ first ++ live), "a");
    try tester.advance(17);
    const before = streams.get(key).?.shown;
    try t.expect(before < store.timeline[1].Text.len);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, head ++ pending ++ body ++ first ++ live), "a");
    try tester.advance(17);
    const opening = streams.get(key).?.shown;
    try t.expect(opening >= before and opening < store.timeline[1].Text.len);
    try t.expect(!b.isAnimatingRun(&f, f.run));
    for (0..4) |_| try tester.advance(32);
    try t.expect(streams.get(key).?.shown > opening);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, head ++ pending ++ body ++ final ++ "\",\"Status\":\"completed\"}]}"), "a");
    try tester.advance(18);
    try t.expect(streams.get(key).?.shown < store.timeline[1].Text.len);
    try t.expect(tester.frameRequested());
    for (0..100) |_| try tester.advance(32);
    try t.expectEqual(store.timeline[1].Text.len, streams.get(key).?.shown);
    try t.expect(!streams.get(key).?.active(tester.ctx.now));
    try t.expectEqual(0, tester.ctx.animationRate());
}

test "a tool handing off to incomplete Markdown shows one normal reply emblem and no placeholder row" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "reply-wait");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "a");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    work.stream_config.wait_figure = true;
    const host = try b.ui.tester.Tester.init(a, 1720, 960, false);
    defer host.deinit();
    host.scale = 2;
    var frame = b.Frame{ .c = host.ctx, .s = &work, .store = &store, .snap = .{} };
    host.setView(ChatTestView.draw, &frame);
    const start =
        \\{"Threads":[{"ID":"a","ProjectID":"p"}],"Runs":[{"ID":"r","ThreadID":"a","State":"running"}],"Timeline":[
        \\{"Seq":1,"ID":"q","Kind":"input","RunID":"r","Text":"检查"},
        \\{"Seq":2,"ID":"t","Kind":"tool","RunID":"r","Title":"shell","Text":"test","Status":"completed"}
    ;
    const reply = start ++
        \\,{"Seq":3,"ID":"answer","Kind":"assistant","RunID":"r","Phase":"final_answer","Status":"running","Text":"**能
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, start ++ "]}"), "a");
    try host.frame();
    try host.advance(400);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, reply ++ "\"}]}"), "a");
    const s = &work.timeline;
    for (0..24) |_| {
        try host.advance(16);
        try t.expectEqual(1, try ChatTestView.activityEmblems(host));
    }
    const g = s.segments.items[s.segments.items.len - 1];
    try t.expect(g.live and g.activity_footer and g.omit_avatar);
    try t.expectEqual(0, s.streams.get(g.key).?.shown);
    try t.expectEqual(@as(f32, activity_slot), s.row_heights.get(g.key).?);

    // Completing the bold span grows the body from the status line.
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, reply ++ "**\"}]}"), "a");
    var previous: f32 = activity_slot;
    for (0..24) |_| {
        try host.advance(16);
        const height = s.row_heights.get(g.key).?;
        try t.expect(height >= previous);
        try t.expectEqual(1, try ChatTestView.activityEmblems(host));
        previous = height;
    }
    try t.expect(previous > activity_slot);
}

test "reply completion keeps the footer until the last glyph and eases the list to its final height" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "a");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const t = try b.ui.tester.Tester.init(a, 860, 200, true);
    defer t.deinit();
    var frame = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
    t.setView(ChatTestView.draw, &frame);
    const start =
        \\{"CutoffSeq":1,"Threads":[{"ID":"a","ProjectID":"p"}],"Runs":[{"ThreadID":"a","ID":"r","StartedAt":"2026-01-01T00:00:00Z",
    ;
    const text =
        \\"Timeline":[{"Seq":1,"ID":"input","Kind":"input","RunID":"r","Text":"Question"},
        \\{"Seq":2,"ID":"answer","Kind":"assistant","RunID":"r","Text":"One\n\nTwo\n\nThree\n\nFour\n\nFive\n\nSix
    ;
    const live = start ++ "\"State\":\"running\"}]," ++ text ++ "\",\"Status\":\"running\"}]}";
    const done = start ++ "\"State\":\"completed\",\"FinishedAt\":\"2026-01-01T00:00:05Z\"}]," ++ text;
    const end = "\",\"Status\":\"completed\"}";
    const usage =
        \\,{"Seq":3,"ID":"usage","Kind":"usage","RunID":"r","Text":"{\"output_tokens\":42}"}]}
    ;
    const s = &work.timeline;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, live), "a");
    try t.frame();
    try t.advance(500);
    const key = entryKey("a", store.timeline[1]);
    const copy_id = w.childId(key, b.id("message.copy"));
    const before = s.row_heights.get(key).?;
    try std.testing.expect(s.list.scroll_y > 0);
    try std.testing.expectEqual(1, try ChatTestView.activityEmblems(t));
    // Only the run ending should begin the transition to the receipt.
    const status_id = b.keyId(b.id("trace.now"), "r");
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, start ++ "\"State\":\"running\"}]," ++ text ++ end ++ usage), "a");
    try t.advance(17);
    try std.testing.expect(ChatTestView.visible(t, status_id) and !ChatTestView.visible(t, copy_id));
    try std.testing.expectEqual(before, s.row_heights.get(key).?);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, done ++ end ++ "]}"), "a");
    try t.advance(8);
    try std.testing.expect(t.frameRequested() and !ChatTestView.visible(t, status_id) and !ChatTestView.visible(t, copy_id));
    try std.testing.expectEqual(before, s.row_heights.get(key).?);
    var previous = before;
    var height_steps: usize = 0;
    for (0..35) |_| {
        try t.advance(1000.0 / 120.0);
        const current = s.row_heights.get(key).?;
        try std.testing.expect(current <= previous and previous - current <= 2);
        try std.testing.expectEqual(s.list.maxScroll(), s.list.scroll_y);
        if (current != previous) height_steps += 1;
        previous = current;
    }
    try std.testing.expect(height_steps > 8);
    try std.testing.expectEqual(before - 20, previous);
    try std.testing.expect(ChatTestView.visible(t, copy_id) and !t.frameRequested());
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, done ++ end ++ usage), "a");
    try t.advance(8);
    try std.testing.expectEqual(previous, s.row_heights.get(key).?);
    try t.advance(100);
    try std.testing.expect(s.row_heights.get(key).? > previous and s.row_heights.get(key).? < before - 2);
    try t.advance(300);
    try std.testing.expectEqual(before - 2, s.row_heights.get(key).?);
    // A last line appended by the completion snapshot must not advance by
    // the whole interval since the previous streaming frame.
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, live), "a");
    try t.advance(16);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, done ++ "\\n\\nOne last line" ++ end ++ usage), "a");
    try t.advance(42);
    try std.testing.expect(s.streams.get(key).?.active(t.ctx.now));
    try std.testing.expectEqual(before, s.row_heights.get(key).?);
    previous = before;
    for (0..160) |_| {
        try t.advance(1000.0 / 120.0);
        const current = s.row_heights.get(key).?;
        try std.testing.expect(@abs(current - previous) <= 5 and s.measurements.items.len == 0);
        try std.testing.expectEqual(s.list.maxScroll(), s.list.scroll_y);
        previous = current;
        if (!t.frameRequested()) break;
    }
    try std.testing.expect(previous > before and s.reply_finish == null);
    try std.testing.expect(!t.frameRequested());
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, live), "a");
    try t.advance(16);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, done ++ end ++ usage), "a");
    try t.advance(16);
    try std.testing.expect(s.reply_finish != null);
    try store.select("p", "b");
    try t.advance(16);
    try std.testing.expect(s.reply_finish == null and !ChatTestView.visible(t, status_id));
    try store.select("p", "a");
    t.ctx.scheduler.reduce_motion = true;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, live), "a");
    try t.advance(8);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, done ++ end ++ "]}"), "a");
    try t.advance(8);
    try std.testing.expectEqual(before - 20, s.row_heights.get(key).?);
}

test "trackpad scrolling keeps a live reply cached across a growing tail" {
    if (!b.ui.gpu.tracks_drawables) return;
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    store.connected = true;
    try store.select("p", "a");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const t = try b.ui.tester.Tester.init(a, 860, 200, true);
    defer t.deinit();
    work.compose.dock_rect = rect(40, 192, 780, 4); // Leave a gap below the dock in the 8 DIP inset.
    var frame = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
    t.setView(ChatTestView.draw, &frame);
    const start =
        \\{"Threads":[{"ID":"a","ProjectID":"p"}],"Runs":[{"ThreadID":"a","ID":"r","State":"running"}],
        \\"Timeline":[{"Seq":1,"ID":"input","Kind":"input","RunID":"r","Text":"Question"},
        \\{"Seq":2,"ID":"answer","Kind":"assistant","RunID":"r","Status":"running","Text":"One\n\nTwo\n\nThree\n\nFour\n\nFive\n\nSix
    ;
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, start ++ "\"}],\"CutoffSeq\":1}"), "a");
    try t.frame();
    try t.advance(500);
    try t.trackpad(420, 110, -36);
    try t.advance(8);
    const s = &work.timeline;
    try std.testing.expect(!s.list.following_bottom and s.live_row_painted);
    const first = t.ctx.scene.scroll_blit.?;
    try std.testing.expect(first.live);
    try std.testing.expectEqual(192, s.list.viewport_h);
    try std.testing.expectEqual(200, first.rect.bottom);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, start ++ "\\n\\nSeven\"}],\"CutoffSeq\":2}"), "a");
    try t.trackpad(420, 110, -10);
    try t.advance(8);
    const next = t.ctx.scene.scroll_blit.?;
    try std.testing.expect(next.live and next.scroll_y_px < first.scroll_y_px);
    try std.testing.expectEqual(first.content_key, next.content_key);
}

test "a session switch shows the live turn and its queued attachment together" {
    const View = ChatTestView;
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    store.connected = true;
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const t = try b.ui.tester.Tester.init(a, 900, 650, true);
    defer t.deinit();
    t.ctx.scheduler.reduce_motion = true;
    const common =
        \\{"CutoffSeq":17,"Threads":[{"ID":"a","ProjectID":"p"},{"ID":"b","ProjectID":"p"}],
        \\"Runs":[{"ThreadID":"b","ID":"q","State":"queued","Input":"Next","Attachments":[{"id":"pic","name":"shot.png","mimeType":"image/png"}]},
        \\{"ThreadID":"b","ID":"live","State":"running","Runtime":"codex"}],
    ;
    const other = common ++
        \\"Timeline":[{"ID":"unrelated","Seq":1,"Kind":"input","Text":"Other"}]}
    ;
    const live = common ++
        \\"Timeline":[{"ID":"input","Seq":1,"Kind":"input","RunID":"live","Text":"Start"},
        \\{"ID":"answer","Seq":2,"Kind":"assistant","RunID":"live","Text":"Checking.","Status":"completed"},
        \\{"ID":"call","Seq":3,"Kind":"tool","Title":"read","RunID":"live","Text":"{}","Status":"running"}]}
    ;
    try store.select("p", "a");
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, other), "a");
    var frame = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{} };
    t.setView(View.draw, &frame);
    try t.frame();
    const s = &work.timeline;
    const queue = b.keyId(b.id("queued.run"), "q");
    try store.select("p", "b");
    try t.advance(16);
    try std.testing.expect(store.timeline_pending and !s.show_now);
    try std.testing.expectEqual(0, s.segments.items.len);
    try std.testing.expectEqual(0, s.queued_runs.items.len);
    try std.testing.expect(!View.visible(t, b.keyId(queue, "promote")));
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, live), "b");
    for (0..2) |visit| {
        if (visit == 1) {
            try store.select("p", "a");
            try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, other), "a");
            try t.advance(16);
            try std.testing.expectEqual(0, s.queued_runs.items.len);
            try store.select("p", "b");
        }
        try t.advance(16);
        try std.testing.expect(s.list.following_bottom and !s.show_now);
        try std.testing.expectEqual(@as(?usize, 2), s.latest_tool);
        try std.testing.expectEqualStrings("Checking.", store.timeline[1].Text);
        try std.testing.expectEqual(1, s.queued_runs.items.len);
        inline for (.{ "promote", "edit", "cancel" }) |action| try std.testing.expect(View.visible(t, b.keyId(queue, action)));
    }
}

test "live and settled replies share turn branding and both subagent chips open the drawer" {
    const View = struct {
        fn draw(c: *b.C, area: b.R) !void {
            const f = b.Frame.get(c);
            try f.s.compose.bind(f);
            const anchor = try prepare(f);
            try paint(f, area, 8, false, anchor);
        }
        fn region(t: *b.ui.tester.Tester, key: u64) !b.R {
            for (t.ctx.layout.hitRegions()) |hit| {
                if (hit.id == key) return hit.rect.intersect(hit.clip);
            }
            return error.MissingRegion;
        }
        fn click(t: *b.ui.tester.Tester, key: u64) !void {
            const area = try region(t, key);
            const x = area.x + area.w / 2;
            const y = area.y + area.h / 2;
            try std.testing.expectEqual(key, t.hitIdAt(x, y).?);
            try t.click(x, y);
            try t.frame();
        }
    };
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    work.language = .en;
    const t = try b.ui.tester.Tester.init(a, 800, 500, true);
    defer t.deinit();
    t.ctx.scheduler.reduce_motion = true;
    try store.select("project", "thread");
    const entries = [_]b.p.Entry{
        .{ .Seq = 1, .RunID = "run", .Kind = "assistant", .Title = "Assistant", .Text = "Checking." },
        .{ .Seq = 2, .RunID = "run", .Kind = "tool", .Title = "delegate_task", .Text = "{\"role\":\"Verifier\",\"step_count\":3}", .Status = "running" },
        .{ .Seq = 3, .RunID = "run", .Kind = "assistant", .Title = "Assistant", .Text = "First reply", .Status = "completed" },
        .{ .Seq = 4, .RunID = "run", .Kind = "assistant", .Title = "Assistant", .Text = "Second reply", .Status = "completed" },
    };
    store.timeline = &entries;
    var frame = b.Frame{ .c = t.ctx, .s = &work, .store = &store, .snap = .{}, .thread = .{ .Runtime = "Claude Code" }, .run = .{ .ID = "run", .State = "running" } };
    t.setView(View.draw, &frame);
    try t.frame();
    try t.frame();
    const s = &work.timeline;
    try std.testing.expectEqual(0, (try View.region(t, b.id("chat.list"))).y);
    try std.testing.expectEqual(16, (try View.region(t, turnKey("thread", "run"))).y);
    try std.testing.expectEqualStrings("claude", assistantRuntime(&frame, "Assistant"));
    try std.testing.expectEqualStrings("codex", assistantRuntime(&frame, "OpenAI"));
    const status = try View.region(t, b.keyId(b.id("trace.now"), "run"));
    const chip = try View.region(t, b.keyId(b.id("trace.subagents"), "run"));
    try std.testing.expectApproxEqAbs(status.right(), chip.right(), 0.01);
    try std.testing.expect(s.live_agents.total == 1 and s.live_agents.running == 1);
    try std.testing.expectEqualStrings("Verifier · Step 3", (try tailActivity(&frame)).detail);
    for (s.segments.items) |g| if (g.kind == .entry) try std.testing.expect(g.omit_avatar);
    try View.click(t, b.keyId(b.id("trace.subagents"), "run"));
    try std.testing.expect(work.subagent_drawer.open);
    try View.click(t, b.keyId(b.id("trace.subagents"), "run"));
    try std.testing.expect(!work.subagent_drawer.open);
    try View.click(t, b.keyId(entryKey("thread", entries[1]), "subagents"));
    try std.testing.expect(work.subagent_drawer.open);

    frame.run = null;
    try s.expanded.put(a, turnKey("thread", "run"), {});
    t.ctx.requestFrame();
    try t.frame();
    try std.testing.expectEqual(5, s.segments.items.len);
    for (s.segments.items) |g| if (g.kind == .entry) try std.testing.expect(g.omit_avatar);
    store.timeline = entries[2..];
    store.dirty_chat += 1;
    t.ctx.requestFrame();
    try t.frame();
    try std.testing.expectEqual(2, s.segments.items.len);
    try std.testing.expect(!s.segments.items[0].omit_avatar and s.segments.items[1].omit_avatar);
}

test "switching current session agent does not change historically executed turn or entry agents" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "agent-history-test");
    defer store.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    work.language = .zh_CN;
    const t = try b.ui.tester.Tester.init(a, 800, 500, true);
    defer t.deinit();
    t.ctx.scheduler.reduce_motion = true;
    try store.select("project", "thread");

    const runs = [_]b.p.Run{
        .{ .ID = "r1", .ThreadID = "thread", .State = "completed", .Runtime = "codex", .StartedAt = "2026-12-16T00:00:00Z", .FinishedAt = "2026-12-16T00:00:05Z" },
        .{ .ID = "r2", .ThreadID = "thread", .State = "completed", .Runtime = "claude", .StartedAt = "2026-12-16T00:01:00Z", .FinishedAt = "2026-12-16T00:01:08Z" },
        .{ .ID = "r3", .ThreadID = "thread", .State = "running", .Runtime = "agy", .StartedAt = "2026-12-16T00:02:00Z" },
    };
    const entries = [_]b.p.Entry{
        // Turn 1: explicit Entry.Runtime = "codex"
        .{ .Seq = 1, .ID = "e1", .RunID = "r1", .Runtime = "codex", .Kind = "input", .Text = "First question" },
        .{ .Seq = 2, .ID = "e2", .RunID = "r1", .Runtime = "codex", .Kind = "tool", .Title = "read", .Text = "{}", .Status = "completed" },
        .{ .Seq = 3, .ID = "e3", .RunID = "r1", .Runtime = "codex", .Kind = "assistant", .Text = "Codex answer", .Status = "completed" },
        // Turn 2: legacy Entry with empty Runtime, resolved via Run.Runtime = "claude"
        .{ .Seq = 4, .ID = "e4", .RunID = "r2", .Kind = "input", .Text = "Second question" },
        .{ .Seq = 5, .ID = "e5", .RunID = "r2", .Kind = "assistant", .Text = "Claude answer", .Status = "completed" },
        // Turn 3: active live run executing on AGY
        .{ .Seq = 6, .ID = "e6", .RunID = "r3", .Runtime = "agy", .Kind = "input", .Text = "Third question" },
        .{ .Seq = 7, .ID = "e7", .RunID = "r3", .Runtime = "agy", .Kind = "assistant", .Text = "AGY streaming", .Status = "inProgress" },
    };
    store.timeline = &entries;

    // User switches the current session composer to OpenCode while history contains Codex/Claude and AGY is running.
    var frame = b.Frame{
        .c = t.ctx,
        .s = &work,
        .store = &store,
        .snap = .{ .Runs = &runs },
        .thread = .{ .ID = "thread", .Runtime = "opencode", .Model = "opencode/big-pickle" },
        .run = runs[2],
    };
    try work.compose.bind(&frame);
    try std.testing.expectEqualStrings("opencode", frame.thread_model.runtime);
    try std.testing.expectEqualStrings("agy", b.composer.activeRunRuntime(&frame));

    _ = try segments(&frame);
    var turn_runtimes: [3][]const u8 = @splat("");
    var turn_n: usize = 0;
    for (work.timeline.segments.items) |seg| {
        if (seg.kind == .turn and turn_n < turn_runtimes.len) {
            turn_runtimes[turn_n] = seg.runtime.id();
            turn_n += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), turn_n);
    try std.testing.expectEqualStrings("codex", turn_runtimes[0]);
    try std.testing.expectEqualStrings("claude", turn_runtimes[1]);
    try std.testing.expectEqualStrings("agy", turn_runtimes[2]);

    // Entry-level assistant avatar & usage resolvers also retain each turn's original runtime.
    try std.testing.expectEqualStrings("codex", entryRuntime(&frame, entries[2]));
    try std.testing.expectEqualStrings("claude", entryRuntime(&frame, entries[4]));
    try std.testing.expectEqualStrings("agy", entryRuntime(&frame, entries[6]));
}

fn motionAllowed(f: *b.Frame) bool {
    return canAnimate(f, .activity);
}

fn canAnimate(f: *b.Frame, kind: b.RunMotion) bool {
    if (f.c.paused() or f.c.instant_transition or !f.store.connected or f.s.needs_reconcile) return false;
    if (kind == .stream and f.c.scheduler.reduce_motion) return false;
    if (f.run != null) return b.runAllowsMotion(f, f.run, kind);
    for (f.snap.Approvals orelse &.{}) |approval| {
        if (!b.same(approval.ThreadID, f.store.active_thread) or (approval.State.len != 0 and !b.same(approval.State, "pending")) or
            approval.Decision.len != 0 or ask_card.isNonblockingApproval(approval)) continue;
        if (kind != .stream or !ask_card.isQuestion(approval.Method)) return false;
    }
    return true;
}

const PacedText = struct {
    shown: usize,
    pacer: ?*stream.StreamPacer = null,

    fn active(text: PacedText, now: f64) bool {
        return if (text.pacer) |p| p.active(now) else false;
    }
};

fn paced(f: *b.Frame, g: Segment, src: []const u8) !PacedText {
    const s = &f.s.timeline;
    const is_superseded = !g.live and s.segments.items.len > 0 and g.key != s.segments.items[s.segments.items.len - 1].key;
    // Historical messages always snap to their full length. Scrolling past
    // one must not allocate a reveal track or exclude it from layout caching.
    // A previously live track still needs the normal final step.
    if (is_superseded and !s.streams.contains(g.key)) return .{ .shown = src.len };
    const slot = try s.streams.getOrPut(f.s.allocator, g.key);
    const p = slot.value_ptr;
    if (!slot.found_existing) p.* = .{};
    // Guard against double-stepping within the same frame (pre-measurement + row paint),
    // which would otherwise advance p.shown a second time when p.carry >= 1.
    if (slot.found_existing and f.c.serial != 0 and p.stepped_serial == f.c.serial) return .{ .shown = p.shown, .pacer = p };
    if (s.docs.getPtr(g.key)) |cached| {
        if (cached.revision != f.store.dirty_chat and p.shown > 0 and cached.content == .owned and
            !std.mem.startsWith(u8, src, cached.content.owned.source))
        {
            const common = @min(src.len, cached.content.owned.source.len, p.shown);
            var cut: usize = 0;
            while (cut < common and src[cut] == cached.content.owned.source[cut]) cut += 1;
            while (cut > 0 and cut < src.len and src[cut] & 0xc0 == 0x80) cut -= 1;
            p.shown = cut;
            p.reveal.len = 0;
            p.rate = 0;
            p.carry = 0;
        }
    }
    const arrived = if (s.arrival_times.get(g.key)) |at| f.c.now - at < 1.5 else false;
    // An entry already present when a thread first mounts (or hydrated from the cold-start
    // bootstrap cache before live reconciliation) must show its received text immediately
    // instead of replaying from character 0, while keeping `live_seen = g.live` so
    // subsequent streaming deltas still pace smoothly.
    const seed_existing = f.store.bootstrap_hydrated or (!slot.found_existing and s.known_entries.contains(g.key) and !arrived and src.len > 0);
    const ctx: stream.Context = if (g.kind == .reasoning) .reasoning else .prose;
    // Keep glyph births and fade samples on the same clock during a scroll.
    const now = @max(p.last_at orelse 0, b.live_shimmer.indicatorTime(f, f.c.now));
    p.stepWithConfig(now, src, f.store.dirty_chat, g.live, arrived, !canAnimate(f, .stream) or is_superseded or seed_existing, f.s.stream_config, ctx, true);
    p.stepped_serial = f.c.serial;
    return .{ .shown = p.shown, .pacer = p };
}

fn revealFor(f: *b.Frame, tracker: ?*stream.StreamPacer, visible: bool) ?*const stream.StreamReveal {
    const p = tracker orelse return null;
    const c = f.c;
    if (p.active(c.now) and visible) {
        if (!c.paused()) c.animateAmbient();
    }
    return if (p.reveal.len == 0) null else &p.reveal;
}

fn reasoningSegmentSig(entries: []const b.p.Entry) u64 {
    var h = std.hash.Wyhash.init(0x7e50a11);
    h.update(std.mem.asBytes(&entries.len));
    for (entries) |entry| {
        if (hiddenEntry(entry)) continue;
        h.update(std.mem.asBytes(&entry.Seq));
        h.update(std.mem.asBytes(&entry.Text.len));
        if (entry.Text.len <= 256) {
            h.update(entry.Text);
        } else {
            h.update(entry.Text[0..128]);
            h.update(entry.Text[entry.Text.len - 128 ..]);
        }
    }
    return h.final();
}

fn reasoningSource(f: *b.Frame, g: Segment) ![]const u8 {
    const sources = &f.s.timeline.reasoning_sources;
    const slice = f.store.timeline[g.start..g.end];
    const sig = reasoningSegmentSig(slice);
    if (sources.get(g.key)) |old| if (old.sig == sig) return old.bytes;
    const a = f.c.temp();
    var parts: std.ArrayList([]const u8) = .empty;
    for (slice) |entry| {
        if (!hiddenEntry(entry)) try parts.append(a, try normalizeReasoningMarkdown(a, entry.Text));
    }
    const bytes = try std.mem.join(f.s.allocator, "\n\n", parts.items);
    errdefer f.s.allocator.free(bytes);
    const slot = try sources.getOrPut(f.s.allocator, g.key);
    if (slot.found_existing) f.s.allocator.free(slot.value_ptr.bytes);
    slot.value_ptr.* = .{ .bytes = bytes, .sig = sig };
    return bytes;
}

fn paintReasoning(f: *b.Frame, g: Segment, r: b.R) !f32 {
    const c = f.c;
    const s = &f.s.timeline;
    const strip = rect(r.x, r.y, r.w, 24);
    const incoming = ReplyIntro.incomingTool(s, g.key);
    const handoff = s.reply_intro != null and s.reply_intro.?.source == g.key;
    const head = if (incoming == null and (g.live or handoff)) try liveSubagentChip(f, strip) else strip;
    const hit = if (incoming == null) try c.control(g.key, head, true) else w.Interaction{};
    if (hit.clicked) try chooseStep(f, g);
    const open = stepOpen(f, g);
    // prepare() steps the fold tween, so the paint and the tail measure read the same value.
    const progress = s.turnFoldProgress(g.key, open);
    return reasoningBody(f, g, r, head, hit, open, progress, null);
}

/// Measurement and painting use the same typography, insets and cache key.
/// Paced or still-streaming text can change without changing its byte length.
const ReasoningProse = struct {
    f: *b.Frame,
    key: u64,
    doc: *const md.Document,
    body: b.R,
    cacheable: bool,
    opts: render.ProseOptions = .{ .context = .reasoning, .line_height = 1.58 },

    fn init(f: *b.Frame, g: Segment, doc: *const md.Document, width: f32) ReasoningProse {
        return .{
            .f = f,
            .key = g.key,
            .doc = doc,
            .body = rect(0, 0, @max(1, width - 32.75), 0),
            .cacheable = !g.live and !f.s.timeline.streams.contains(g.key),
        };
    }

    fn widthKey(self: ReasoningProse) i32 {
        return @intFromFloat(@round(self.body.w * 4));
    }

    fn remember(self: ReasoningProse, height: f32) !void {
        if (!self.cacheable) return;
        const s = &self.f.s.timeline;
        try s.reasoning_heights.put(self.f.s.allocator, self.key, .{
            .height = height,
            .layout_sig = s.layout_sig,
            .src_len = self.doc.source.len,
            .width_q = self.widthKey(),
        });
    }

    fn measure(self: ReasoningProse) !f32 {
        const s = &self.f.s.timeline;
        if (self.cacheable) {
            if (s.reasoning_heights.get(self.key)) |rh| {
                if (rh.layout_sig == s.layout_sig and rh.src_len == self.doc.source.len and rh.width_q == self.widthKey()) return rh.height;
            }
        }
        const height = try self.paint(false);
        try self.remember(height);
        return height;
    }

    fn paint(self: ReasoningProse, draw: bool) !f32 {
        const f = self.f;
        const font = @max(12, f.s.chat_font_size - 1.5);
        return render.paintProse(f, self.key, self.doc, self.body, draw, &f.s.timeline.markdown, font, f.c.palette.text_muted, self.opts);
    }
};

fn reasoningHeader(f: *b.Frame, g: Segment, r: b.R, head: b.R, hit: w.Interaction, open: bool, progress: f32, child: ?b.p.Entry) !void {
    const c = f.c;
    const status = if (g.live and child == null) try runTransition(f) else null;
    const label = if (status) |item| item.verb else if (g.live) f.s.tr("Thinking…", "思考中") else if (g.duration_us >= 1000000) try timeLabel(f, @divTrunc(g.duration_us, 1000000), "Thought for", "思考了") else f.s.tr("Thought", "已思考");
    const caption = if (g.notes > 1 and status == null) try std.fmt.allocPrint(c.temp(), "{s} · {d} {s}", .{ label, g.notes, f.s.tr("notes", "段") }) else label;
    if (hit.hovered or (c.focus_visible and hit.focused)) try c.box(head, 6, b.ui.theme.withAlpha(c.palette.text, 0.035));
    const settle_key = b.keyId(g.key, "reason.settle");
    const target: f32 = if (g.live) 0 else 1;
    const k = if (motionAllowed(f)) try c.tween(settle_key, target, 0.28, .disclosureOpen) else blk: {
        (try c.memory(settle_key)).tween = .init(target, target, 0, .linear);
        break :blk target;
    };
    const icon_slot = rect(r.x + 2, r.y + 2, 20, 20);
    const emblem_size = @min(@min(icon_slot.w, icon_slot.h), 17.0 - 0.8 * k);
    const emblem_r = b.live_shimmer.centered(icon_slot, emblem_size);
    const live_cols = b.ui.kubai_motion.resolveKephalSpinColors(c.palette);
    const muted = c.palette.icon_muted;
    const cols: b.ui.kubai_motion.Colors = .{
        .primary = b.ui.theme.mix(live_cols.primary, muted, k),
        .secondary = b.ui.theme.mix(live_cols.secondary, muted, k),
        .tint = b.ui.theme.mix(live_cols.tint, b.ui.theme.withAlpha(muted, muted[3] * 0.35), k),
    };
    const thinking_moving = g.live and motionAllowed(f) and !head.intersect(c.layer.clip).isEmpty();
    try b.ui.kubai_motion.paintIcon(c, .kephal_spin, emblem_r, b.live_shimmer.indicatorTime(f, c.workbench_time), cols, 1.0, thinking_moving);
    const width = @min(@max(0, head.w - 46), try b.tnumWidth(c, caption, 12, b.weight(540)));
    try b.live_shimmer.paintShimmerLabel(f, b.keyId(g.key, "reason.label"), rect(r.x + 28, r.y, width, 24), caption, 12, b.weight(540), if (g.live) c.palette.text_muted else c.palette.text_subtle, g.live and motionAllowed(f));
    const end = r.x + width + 28;
    const chevron = rect(end + 6, r.y + 6.25, 11.5, 11.5);
    try b.live_shimmer.paintChevron(c, chevron, progress);
    if (status == null and (!open or progress < 0.85)) {
        const title = try reasoningPreview(f, child orelse f.store.timeline[if (g.live) g.end - 1 else g.start]);
        const opacity = std.math.clamp((1 - progress) * 1.45, 0, 1);
        const preview_shift = progress * 4;
        try c.label(rect(chevron.right() + 6 + preview_shift, r.y, @max(0, head.right() - chevron.right() - 8 - preview_shift), 24), title, 12, b.ui.theme.withAlpha(c.palette.text_subtle, c.palette.text_subtle[3] * opacity), false);
    }
}

fn reasoningBody(f: *b.Frame, g: Segment, r: b.R, head: b.R, hit: w.Interaction, open: bool, progress: f32, child: ?b.p.Entry) !f32 {
    const c = f.c;
    const s = &f.s.timeline;
    if (ReplyIntro.incomingTool(s, g.key)) |incoming| {
        try toolHeader(f, incoming, r);
    } else {
        try reasoningHeader(f, g, r, head, hit, open, progress, child);
    }
    if (progress <= 0.001) return head.h;
    const src = if (child) |entry| try normalizeReasoningMarkdown(c.temp(), entry.Text) else try reasoningSource(f, g);
    const p = try paced(f, g, src);
    const doc = try document(f, g.key, src[0..p.shown]);
    const body_gap = 2 * progress;
    var prose = ReasoningProse.init(f, g, doc, r.w);
    prose.opts.reveal = revealFor(f, p.pacer, !rect(r.x, r.y, r.w, @max(r.h, 24)).intersect(c.layer.clip).isEmpty());
    prose.body.x = r.x + 28.75;
    prose.body.y = head.bottom() + body_gap;
    const body = prose.body;
    const first_body_item = c.scene.items.items.len;
    const first_body_clip = c.scene.clips.items.len;
    var height: f32 = 0;
    const wrap_height = ReplyWrap.clipHeight(s, g.key, c.scale);
    if (!open or progress < 1) {
        height = wrap_height orelse blk: {
            const full_h = try prose.measure();
            try s.disclosure_heights.put(f.s.allocator, g.key, full_h);
            break :blk s.reasoningHeight(g.key, full_h, progress);
        };
        const clip = c.layer.clip;
        c.layer.clip = clip.intersect(rect(body.x, body.y, body.w, height));
        defer c.layer.clip = clip;
        if (!c.layer.clip.isEmpty()) {
            try c.scene.pushClip(c.pixels(c.layer.clip), 0);
            const first_item = c.scene.items.items.len;
            const first_clip = c.scene.clips.items.len;
            _ = try prose.paint(true);
            const slide_y = -(1 - progress) * 10 * c.scale;
            const body_op = std.math.clamp(progress * 1.25, 0, 1);
            c.scene.applyPoseAndOpacity(first_item, first_clip, 0, slide_y, 1, 1, 0, 0, body_op);
            try c.scene.popClip();
        }
    } else if (wrap_height) |visible| {
        const first_item = c.scene.items.items.len;
        _ = try prose.paint(true);
        try fadeStreamingTail(c.scene, first_item, (body.y + visible + 6.0) * c.scale, c.scale, true);
        height = visible;
    } else {
        height = try prose.paint(true);
        try s.disclosure_heights.put(f.s.allocator, g.key, height);
        try prose.remember(height);
    }
    if (s.arrival_times.get(g.key)) |at| {
        const age = c.now - at;
        if (motionAllowed(f) and age < 0.26) {
            const u: f32 = @floatCast(b.core.motion.Easing.sample(.disclosureOpen, std.math.clamp(age / 0.26, 0, 1)));
            c.scene.applyPoseAndOpacity(first_body_item, first_body_clip, 0, 10 * (1 - u) * c.scale, 1, 1, 0, 0, std.math.clamp(u * 1.25, 0, 1));
            if (!c.paused()) c.animate();
        }
    }
    return head.h + body_gap + height;
}

const UsageLine = struct {
    area: b.R,
    x: f32,
    y: f32,
    draw: bool,

    fn part(line: *UsageLine, c: *b.C, label: []const u8, kind: enum { speed, metric, badge }) !void {
        const p = c.palette;
        const px: f32 = if (kind == .badge) 11.5 else 12;
        var shaped = try c.text.shapeSingleLine(label, .{ .px = px * c.scale, .weight = .medium, .tnum = true });
        defer shaped.deinit();
        const padding: f32 = if (kind == .badge) 8 else 0;
        const icon_space: f32 = if (kind == .speed) 19 else 0;
        const width = shaped.width / c.scale + padding * 2 + icon_space;
        if (line.x > line.area.x) {
            const gap: f32 = if (kind == .badge) 16 else 22;
            if (line.x + gap + width > line.area.right()) {
                line.x = line.area.x;
                line.y += line.area.h + 6;
            } else {
                if (line.draw and kind != .badge)
                    try c.box(rect(line.x + gap / 2 - 1.5, line.y + 9.5, 3, 3), 1.5, p.icon_muted);
                line.x += gap;
            }
        }
        const x = line.x;
        line.x += width;
        if (!line.draw) return;
        const ink = switch (kind) {
            .speed => p.text_muted,
            .metric => p.text_subtle,
            .badge => if (p.dark) b.ui.theme.withAlpha(p.success, 0.86) else p.success,
        };
        if (kind == .badge) {
            const bg = if (p.dark) b.ui.theme.withAlpha(p.success, 0.10) else b.ui.theme.withAlpha(p.success_surface, 0.78);
            try c.box(rect(x, line.y + 1, width, 20), 6, bg);
        }
        if (kind == .speed) try b.live_shimmer.paintGlyph(c, .activity, rect(x, line.y + 4.5, 13, 13), p.icon_muted);
        try shaped.emit(c.scene, (x + padding + icon_space) * c.scale, (line.y + 11) * c.scale + (shaped.ascent - shaped.descent) / 2, ink);
    }
};

fn usageCaption(f: *b.Frame, r: b.R, e: b.p.Entry, draw: bool) !f32 {
    const c = f.c;
    const a = c.temp();
    const doc = try tools.payload(a, e.Text);
    const nested = tools.field(doc.args, &.{"usage"});
    const usage = if (nested == .object) nested else doc.args;
    const in_tok = tools.number(usage, &.{ "input_tokens", "prompt_tokens" });
    const out_tok = tools.number(usage, &.{ "output_tokens", "completion_tokens" });
    const details = tools.field(usage, &.{ "prompt_tokens_details", "input_tokens_details" });
    const reads = &.{ "cache_read_tokens", "cache_read_input_tokens" };
    const inclusive_cache = tools.field(usage, &.{ "cached_input_tokens", "cached_tokens" }) != .null or tools.field(details, &.{"cached_tokens"}) != .null;
    const inclusive = inclusive_cache and tools.field(usage, reads) == .null;
    const cached_tok = if (inclusive) @max(tools.number(usage, &.{ "cached_input_tokens", "cached_tokens" }), tools.number(details, &.{"cached_tokens"})) else tools.number(usage, reads);
    const write_tok = tools.number(usage, &.{ "cache_write_tokens", "cache_creation_input_tokens", "cache_write_input_tokens" });
    const reported_total = tools.number(usage, &.{"total_tokens"});
    // Codex includes cache reads in input, and can report writes either inside input or separately.
    const additive_write = reported_total > 0 and in_tok +| write_tok +| out_tok == reported_total;
    const fresh_tok = if (inclusive) in_tok -| cached_tok -| (if (additive_write) @as(usize, 0) else write_tok) else in_tok;
    const prompt = fresh_tok +| cached_tok +| write_tok;
    const total = if (reported_total > 0) reported_total else if (usage == .null) std.fmt.parseInt(usize, tools.trim(e.Text), 10) catch 0 else prompt +| out_tok;
    const known = tools.field(usage, &.{"cache_known"});
    const cache_known = (known == .bool and known.bool) or inclusive_cache or cached_tok > 0 or write_tok > 0;
    const duration_keys = &.{ "duration_ms", "durationMs" };
    const dur_ms = @max(tools.number(doc.args, duration_keys), tools.number(usage, duration_keys));
    const rate = b.telemetry.captionRate(doc.args, entryRuntime(f, e));
    var line = UsageLine{ .area = r, .x = r.x, .y = r.y, .draw = draw };
    if (rate > 0) {
        const tps = if (rate >= 100) try std.fmt.allocPrint(a, "{d:.0} tok/s", .{rate}) else try std.fmt.allocPrint(a, "{d:.1} tok/s", .{rate});
        try line.part(c, tps, .speed);
    }
    if (out_tok > 0) try line.part(c, try std.fmt.allocPrint(a, "{s} {s}", .{ f.s.tr("Output", "输出"), try b.app.i18n.compactTokens(a, out_tok, f.s.language, "k") }), .metric);
    if (total > 0) try line.part(c, try std.fmt.allocPrint(a, "{s} {s} tok", .{ f.s.tr("Total", "总计"), try b.app.i18n.compactTokens(a, total, f.s.language, "k") }), .metric);
    if (dur_ms > 0) try line.part(c, try b.telemetry.captionDuration(f, dur_ms), .metric);
    if (prompt > 0 and cache_known) {
        const pct = 100 * @as(f64, @floatFromInt(cached_tok)) / @as(f64, @floatFromInt(prompt));
        const lbl = if (f.s.language == .en) try std.fmt.allocPrint(a, "{d:.1}% cache", .{pct}) else try std.fmt.allocPrint(a, "命中 {d:.1}%", .{pct});
        try line.part(c, lbl, if (pct >= 50) .badge else .metric);
    }
    return if (line.x == r.x) 0 else line.y - r.y + r.h;
}

test "usage caption fits the minimum conversation column and wraps whole metrics consistently" {
    const t = std.testing;
    const c = try b.C.init(t.allocator, null);
    defer c.deinit();
    var store = try b.Store.init(t.allocator, "usage-caption");
    defer store.deinit();
    var state = try b.WorkbenchState.init(t.allocator);
    defer state.deinit();
    var f = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{} };
    const entry = b.p.Entry{ .Runtime = "codex", .Text =
        \\{"duration_ms":552600,"usage":{"input_tokens":3488400,"output_tokens":10700,"total_tokens":3499100,"cached_input_tokens":3394200}}
    };
    try c.beginFrame(800, 600, 1, 1);
    const width = b.columnWidth(rect(0, 0, b.min_conversation_width, 0)) - 56;
    for ([_]b.app.i18n.Language{ .zh_CN, .en }, 0..) |lang, i| {
        state.language = lang;
        const wide = rect(20, 10 + 150 * b.num(i), width, 22);
        const narrow = rect(wide.x, wide.y + 30, 280, 22);
        try t.expectEqual(wide.h, try usageCaption(&f, wide, entry, true));
        const measured = try usageCaption(&f, narrow, entry, false);
        try t.expect(measured > narrow.h);
        try t.expectEqual(measured, try usageCaption(&f, narrow, entry, true));
    }
    _ = try c.finishFrame(false);
}

fn receiptHeight(f: *b.Frame, g: Segment, area: b.R, draw: bool) !f32 {
    const s = &f.s.timeline;
    if (s.markdown.streaming_key != g.key) if (s.usage.get(g.start)) |i| {
        const caption = try usageCaption(f, rect(area.x, area.y + 2, @max(0, area.w - 56), 22), f.store.timeline[i], draw);
        if (caption > 0) return 2 + caption;
    };
    return if (betweenSteps(s, g) and b.same(f.store.timeline[g.start].Kind, "assistant")) 0 else 6;
}

fn attachments(f: *b.Frame, key: u64, r: b.R, files: []const b.p.Attachment, right_align: bool, paint_tiles: bool) !f32 {
    return attachmentGrid(f, key, r, files, right_align, paint_tiles, null);
}
fn attachmentGrid(f: *b.Frame, key: u64, r: b.R, files: []const b.p.Attachment, right_align: bool, paint_tiles: bool, used_width: ?*f32) !f32 {
    const media = b.image_lightbox;
    const c = f.c;
    var flow = media.AttachmentLayout{ .area = r };
    var count: usize = 0;
    for (files) |file| {
        if (media.isImage(file)) count += 1;
    }
    const tiles = try c.temp().alloc(b.R, files.len);
    const paths = try c.temp().alloc([]const u8, files.len);
    var row_start: usize = 0;
    for (files, tiles, paths, 0..) |file, *tile, *path, i| {
        path.* = try media.attachmentPath(f, file);
        var width: f32 = 200;
        var height: f32 = 52;
        if (media.isImage(file)) {
            if (count == 1) {
                var aspect: f32 = 4.0 / 3.0;
                if (f.s.images) |*cache| {
                    // Preserve the measured bubble when switching back after
                    // the thumbnail pixels have been evicted.
                    if (cache.originalSize(path.*)) |size| {
                        aspect = b.num(size[0]) / @max(1, b.num(size[1]));
                    } else if (try cache.get(c, path.*, .thumbnail)) |img| {
                        aspect = b.num(img.original_width) / @max(1, b.num(img.original_height));
                    }
                }
                const max_w: f32 = 312;
                const max_h: f32 = 212;
                if (aspect >= max_w / max_h) {
                    width = max_w;
                    height = @max(64, max_w / aspect);
                } else {
                    height = max_h;
                    width = @max(80, max_h * aspect);
                }
            } else {
                width = if (count >= 4) 104 else 120;
                height = width;
            }
        }
        tile.* = if (media.isVideo(file)) flow.video(files.len == 1) else flow.place(width, height);
        if (used_width) |used| used.* = @max(used.*, tile.right() - r.x);
        if (right_align and i > 0 and tile.y != tiles[i - 1].y) {
            const offset = r.right() - tiles[i - 1].right();
            for (tiles[row_start..i]) |*prev| prev.x += offset;
            row_start = i;
        }
    }
    if (!paint_tiles or files.len == 0) return flow.heightUsed();
    if (right_align) {
        const offset = r.right() - tiles[tiles.len - 1].right();
        for (tiles[row_start..]) |*tile| tile.x += offset;
    }
    var images: std.ArrayList(media.GalleryItem) = .empty;
    var clicked: ?usize = null;
    for (files, paths, tiles, 0..) |file, path, tile, i| {
        const id = w.childId(key, i);
        if (media.isVideo(file)) {
            try media.videoThumbnail(f, id, tile, path, file, true);
        } else if (f.s.images != null and media.isImage(file)) {
            if (try media.sourceThumbnail(f, id, tile, path, file.name, true)) clicked = images.items.len;
            try images.append(c.temp(), .{ .path = path, .title = file.name, .tile = tile, .key = id, .size = file.sizeBytes, .contain_extreme = true });
        } else {
            try c.border(tile, 10, c.palette.surface, c.palette.border_subtle, 1);
            try c.fileIcon(b.fallback(path, file.name), rect(tile.x + 8, tile.y + (tile.h - 16) / 2, 16, 16));
            try c.label(rect(tile.x + 32, tile.y, tile.w - 40, tile.h), b.fallback(file.name, path), 12, c.palette.text, false);
        }
    }
    if (clicked) |index| try media.openAttachmentGallery(f, images.items, index);
    return flow.heightUsed();
}
const LocalClock = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
    extern "c" fn _localtime64_s(out: *LocalClock, stamp: *const i64) c_int;
    extern "c" fn localtime_r(stamp: *const std.c.time_t, out: *LocalClock) ?*LocalClock;
};

fn clockAt(secs: i64) ?LocalClock {
    var t: LocalClock = undefined;
    if (@import("builtin").os.tag == .windows) {
        if (LocalClock._localtime64_s(&t, &secs) != 0) return null;
    } else {
        const raw_t = std.math.cast(std.c.time_t, secs) orelse return null;
        _ = LocalClock.localtime_r(&raw_t, &t) orelse return null;
    }
    return t;
}

fn botDate(f: *b.Frame, seconds: i64) ![]const u8 {
    const t = clockAt(seconds) orelse return "";
    if (clockAt(f.s.now_unix)) |today| {
        if (today.year == t.year and today.yday == t.yday) return f.s.tr("Today", "今天");
    }
    return std.fmt.allocPrint(f.c.temp(), "{d}-{d:0>2}-{d:0>2}", .{ t.year + 1900, @as(u8, @intCast(t.mon + 1)), @as(u8, @intCast(t.mday)) });
}

pub fn botTime(f: *b.Frame, raw: []const u8) ![]const u8 {
    const us = timestamp(raw) orelse return "";
    const day = try botDate(f, @divFloor(us, 1_000_000));
    const clock = try formatLocalHHMM(f.c.temp(), raw);
    if (day.len != 10) return clock;
    return std.fmt.allocPrint(f.c.temp(), "{s} {s}", .{ day[5..], clock });
}

fn formatLocalHHMM(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const fallback = if (raw.len >= 16 and raw[10] == 'T' and raw[13] == ':') raw[11..16] else "";
    const us = timestamp(raw) orelse return fallback;
    const t = clockAt(@divTrunc(us, 1_000_000)) orelse return fallback;
    return std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}", .{ @as(u8, @intCast(t.hour)), @as(u8, @intCast(t.min)) });
}

/// Format a microsecond UTC timestamp in local time (`MM-DD HH:MM:SS`)
/// for hover-revealed turn/message and navigator timestamps.
pub fn formatLocalTimestamp(a: std.mem.Allocator, us: i64) ![]const u8 {
    const secs = @divFloor(us, 1_000_000);
    const t = clockAt(secs) orelse return "";
    return std.fmt.allocPrint(a, "{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        @as(u8, @intCast(t.mon + 1)),
        @as(u8, @intCast(t.mday)),
        @as(u8, @intCast(t.hour)),
        @as(u8, @intCast(t.min)),
        @as(u8, @intCast(t.sec)),
    });
}

pub fn entrySentTimeUs(f: *const b.Frame, entry: b.p.Entry) ?i64 {
    if (timestamp(entry.StartedAt)) |us| return us;
    if (entry.RunID.len > 0) {
        for (f.snap.Runs orelse &.{}) |run| {
            if (b.same(run.ID, entry.RunID)) {
                if (timestamp(b.fallback(run.CreatedAt, run.StartedAt))) |us| return us;
                break;
            }
        }
    }
    return null;
}

fn queuedText(c: *b.C, run: b.p.Run) ![]const u8 {
    if (run.AskReply) |reply| {
        if (reply.Choices.len > 0) return std.mem.join(c.temp(), " · ", reply.Choices);
    }
    return tools.trim(run.Input);
}

fn queuedBubbleColors(p: b.ui.theme.Palette) struct { fill: w.Color, border: w.Color } {
    if (!p.dark) {
        return .{ .fill = p.canvas, .border = b.ui.theme.hex(0xC6CAD2) };
    }
    return .{ .fill = b.ui.theme.surfaceFor(p, .inset), .border = p.border };
}

fn queuedSteerBlock(rt: []const u8, run: b.p.Run) ?b.composer.SteerBlock {
    const has_del = if (run.Delegations) |dl| dl.len > 0 else false;
    const has_sk = if (run.Skills) |sk| sk.len > 0 else false;
    const has_att = if (run.Attachments) |at| at.len > 0 else false;
    if (!has_del and !has_sk and !has_att and std.mem.trim(u8, run.Input, " \t\r\n").len == 0) return .empty;
    return b.composer.steerBlock(rt, has_att, has_del or has_sk);
}

fn queuePromotionFor(f: *const b.Frame, run: b.p.Run) b.p.PromoteRunParams {
    var out: b.p.PromoteRunParams = .{ .RunID = run.ID, .Mode = "front" };
    const active = f.run orelse return out;
    const rt = b.composer.activeRunRuntime(f);
    if (f.thread.TaskID.len > 0 or !b.composer.canSteer(active, rt) or queuedSteerBlock(rt, run) != null) return out;
    out.Mode = "steer";
    out.ActiveRunID = active.ID;
    return out;
}

test "queue promotion targets the active agent and preserves Claude image steering" {
    var f = b.Frame{ .c = undefined, .s = undefined, .store = undefined, .snap = undefined, .thread = .{ .Runtime = "codex" } };
    f.run = .{ .ID = "active", .Kind = "agent", .State = "running", .Runtime = "Claude Code" };
    var queued = b.p.Run{ .ID = "queued", .Input = "see screenshot", .Attachments = &.{.{ .name = "a.png", .mimeType = "image/png" }} };
    const promotion = queuePromotionFor(&f, queued);
    try std.testing.expectEqualStrings("steer", promotion.Mode);
    try std.testing.expectEqualStrings("active", promotion.ActiveRunID);
    try std.testing.expectEqualStrings("queued", promotion.RunID);
    queued.Input = "";
    try std.testing.expectEqualStrings("steer", queuePromotionFor(&f, queued).Mode);
    f.run.?.Runtime = "opencode";
    try std.testing.expectEqualStrings("front", queuePromotionFor(&f, queued).Mode);
    queued.Attachments = null;
    queued.Input = "change direction";
    try std.testing.expectEqualStrings("steer", queuePromotionFor(&f, queued).Mode);
    queued.Skills = &.{.{ .name = "review" }};
    try std.testing.expectEqualStrings("front", queuePromotionFor(&f, queued).Mode);
    f.run.?.Runtime = "codex";
    try std.testing.expectEqualStrings("steer", queuePromotionFor(&f, queued).Mode);
    f.run.?.State = "cancelling";
    try std.testing.expectEqualStrings("front", queuePromotionFor(&f, queued).Mode);
}

fn queueRowCount(s: *const State) usize {
    const n = s.queued_runs.items.len;
    if (n == 0) return 0;
    if (s.queue_collapsed and n > 1) return 2;
    return n + @as(usize, @intFromBool(n > 1));
}

fn paintQueuedSummary(f: *b.Frame, r: b.R) !f32 {
    const c = f.c;
    const p = c.palette;
    const s = &f.s.timeline;
    const runs = f.snap.Runs orelse return 0;
    if (s.queued_runs.items.len == 0) return 0;
    const first_run = runs[s.queued_runs.items[0]];
    const colors = queuedBubbleColors(p);
    const max_w = @min(580, r.w);
    const count_lbl = if (f.s.language == .en)
        try std.fmt.allocPrint(c.temp(), "{d} queued messages", .{s.queued_runs.items.len})
    else
        try std.fmt.allocPrint(c.temp(), "{d} 条排队消息", .{s.queued_runs.items.len});
    const preview = tools.firstLine(try queuedText(c, first_run));
    const count_w = try b.textWidth(c, count_lbl, 12.5, b.weight(560));
    const prev_w = if (preview.len > 0) @min(300, try b.textWidth(c, preview, 12.5, .regular)) + 18 else 0;
    const pill_w = @min(max_w, 14 + 13 + 8 + count_w + prev_w + 14);
    const pill = rect(r.right() - pill_w, r.y, pill_w, 36);
    const hit = try c.control(b.id("queue.collapsed.summary"), pill, true);
    const fill = if (hit.hovered) p.surface_hover else colors.fill;
    try c.scene.border(c.pixels(pill), 16 * c.scale, fill, colors.border, @splat(1 * c.scale), true);
    try c.icon(.clock, rect(pill.x + 14, pill.y + 11.5, 13, 13), p.text_muted);
    try c.labelWeight(rect(pill.x + 35, pill.y, count_w + 2, pill.h), count_lbl, 12.5, b.weight(560), p.text_muted, false);
    if (preview.len > 0) {
        const dot_x = pill.x + 35 + count_w + 6;
        try c.label(rect(dot_x, pill.y, 10, pill.h), "·", 12, p.text_subtle, true);
        try c.label(rect(dot_x + 12, pill.y, @max(0, pill.right() - dot_x - 24), pill.h), preview, 12.5, p.text_subtle, false);
    }
    if (hit.clicked) {
        s.queue_collapsed = false;
        c.requestFrame();
    }
    return pill.h;
}

fn paintQueueCollapseToggle(f: *b.Frame, r: b.R, expanded: bool) !f32 {
    const c = f.c;
    const p = c.palette;
    const s = &f.s.timeline;
    const lbl = if (expanded) f.s.tr("Collapse", "收起") else f.s.tr("Expand", "展开");
    const tw = try b.textWidth(c, lbl, 12, .medium);
    const btn_w = 12 + tw + 4 + 13;
    const btn = rect(r.right() - btn_w - 4, r.y, btn_w, 22);
    const hit = try c.control(if (expanded) b.id("queue.collapse") else b.id("queue.expand"), btn, true);
    if (hit.hovered or (c.focus_visible and hit.focused)) try c.box(btn, 6, p.surface_hover);
    try c.labelWeight(rect(btn.x + 6, btn.y, tw + 2, btn.h), lbl, 12, .medium, p.text_muted, false);
    try c.icon(if (expanded) .chevron_up else .chevron_down, rect(btn.right() - 18, btn.y + 4.5, 13, 13), p.text_muted);
    if (hit.clicked) {
        s.queue_collapsed = expanded;
        c.requestFrame();
    }
    return btn.h;
}

fn paintQueuedBadges(f: *b.Frame, r: b.R, delegations: []const b.p.AgentMention, skills: []const b.p.SkillInvocation, paint_items: bool) !f32 {
    if (delegations.len == 0 and skills.len == 0) return 0;
    const c = f.c;
    const p = c.palette;
    var x = r.x;
    var y = r.y;
    const row_h: f32 = 20;
    const gap: f32 = 5;
    for (delegations) |del| {
        const lbl = try std.fmt.allocPrint(c.temp(), "@{s}", .{b.fallback(del.agent, "agent")});
        const tw = try b.textWidth(c, lbl, 11, .medium);
        const bw = @min(r.w, tw + 14);
        if (x > r.x and x + bw > r.right()) {
            x = r.x;
            y += row_h + 4;
        }
        if (paint_items) {
            try c.border(rect(x, y, bw, row_h), 10, p.accent_surface, b.ui.theme.withAlpha(p.accent, 0.28), 1);
            try c.labelWeight(rect(x + 7, y, bw - 14, row_h), lbl, 11, .medium, p.accent, false);
        }
        x += bw + gap;
    }
    for (skills) |sk| {
        const lbl = try std.fmt.allocPrint(c.temp(), "/{s}", .{b.fallback(sk.name, "skill")});
        const tw = try b.textWidth(c, lbl, 11, .medium);
        const bw = @min(r.w, tw + 14);
        if (x > r.x and x + bw > r.right()) {
            x = r.x;
            y += row_h + 4;
        }
        if (paint_items) {
            try c.border(rect(x, y, bw, row_h), 10, p.surface_hover, p.border_subtle, 1);
            try c.labelWeight(rect(x + 7, y, bw - 14, row_h), lbl, 11, .medium, p.text_muted, false);
        }
        x += bw + gap;
    }
    return (y - r.y) + row_h;
}

fn paintQueuedEditCard(f: *b.Frame, run: b.p.Run, r: b.R) !f32 {
    const c = f.c;
    const p = c.palette;
    const s = &f.s.timeline;
    const q = &s.queue_edit;
    const rk = b.keyId(b.id("queued.run"), run.ID);
    const editor_id = b.id("queued.edit.editor");

    const card_w = @min(580, r.w);
    const inner_w = @max(1, card_w - 24);
    const dels: []const b.p.AgentMention = run.Delegations orelse &.{};
    const sks: []const b.p.SkillInvocation = run.Skills orelse &.{};
    const badge_h = try paintQueuedBadges(f, rect(0, 0, inner_w, 0), dels, sks, false);

    // Compute attachment strip height inside edit card.
    var att_h: f32 = 0;
    if (q.files.items.len > 0) {
        var flow = b.image_lightbox.AttachmentLayout{ .area = rect(0, 0, inner_w, 0) };
        for (q.files.items) |file| {
            _ = flow.next(f, file);
        }
        att_h = flow.heightUsed();
    }

    // Measure multi-line text area height (2..6 lines) using exact shaped line wrapping.
    const options = w.EditorOptions{
        .placeholder = f.s.tr("Edit queued message…", "编辑排队消息…"),
        .before_paste = b.composer.pasteQueueEditAttachment,
        .paste_text = b.composer.pasteMessage,
        .inline_tokens = b.composer.sessionRefTokens,
        .borderless = true,
        .font = .{ .px = f.s.chat_font_size },
        .auto_grow_lines = 6,
    };
    const ed_content_h = w.measureEditorHeight(c, &q.editor, options, @max(1, inner_w - 16), 2, options.auto_grow_lines);
    const ed_h = @max(@as(f32, 44), @ceil(ed_content_h) + 18);
    const toolbar_h: f32 = 26;

    var total_h: f32 = 10; // top pad
    if (badge_h > 0) total_h += badge_h + 6;
    if (att_h > 0) total_h += att_h + 8;
    total_h += ed_h + 8 + toolbar_h + 8; // editor + gap + toolbar + bottom pad

    q.last_card_h = total_h;
    if (!motionAllowed(f) or c.paused() or c.instant_transition) {
        q.enter_tween.snap();
    } else if (q.enter_started) {
        if (q.enter_tween.step(c.dt)) c.animate();
    }
    q.enter_started = true;
    if (q.enter_tween.active) c.animate();
    const enter_t: f32 = @floatCast(q.enter_tween.value);
    const vis_h: f32 = if (enter_t >= 0.999)
        total_h
    else if (q.origin_h > 0)
        q.origin_h + (total_h - q.origin_h) * enter_t
    else
        total_h * (0.68 + 0.32 * enter_t);

    const card = rect(r.right() - card_w, r.y, card_w, total_h);
    const anim_clip = enter_t < 0.999;
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    if (anim_clip) {
        try c.scene.pushClip(c.pixels(rect(card.x - 18, card.y - 14, card.w + 36, vis_h + 30)), 0);
    }
    defer if (anim_clip) c.scene.popClip() catch unreachable;

    const cq = c.pixels(card);
    try c.scene.shadow(
        .{ cq[0], cq[1] + 4 * c.scale, cq[2], cq[3] },
        16 * c.scale,
        b.ui.theme.withAlpha(p.shadow, (if (p.dark) @as(f32, 0.45) else 0.16) * enter_t),
        14 * c.scale,
        cq,
        false,
    );
    try c.border(card, 16, p.surface_raised, b.ui.theme.withAlpha(p.accent, 0.75), 1);

    var y = card.y + 10;
    const x = card.x + 12;

    if (badge_h > 0) {
        _ = try paintQueuedBadges(f, rect(x, y, inner_w, badge_h), dels, sks, true);
        y += badge_h + 6;
    }

    // Attachment chips with thumbnails & remove buttons.
    if (q.files.items.len > 0) {
        var removal: ?usize = null;
        var flow = b.image_lightbox.AttachmentLayout{ .area = rect(x, y, inner_w, 0) };
        for (q.files.items, 0..) |file, idx| {
            const chip = flow.next(f, file);
            const akey = w.childId(b.keyId(rk, "edit.att"), idx);
            if (b.image_lightbox.hasPreview(f, file)) {
                try b.image_lightbox.attachmentThumbnail(f, akey, chip, file);
                const close = rect(chip.right() - 15, chip.y - 2, 17, 17);
                const hit = try c.control(b.keyId(akey, "remove"), close, true);
                try c.border(close, 8.5, p.panel_opaque, p.border_subtle, 1);
                try c.icon(.x, close.inset(.all(3)), if (hit.hovered) p.danger else p.text);
                if (hit.clicked) removal = idx;
            } else if ((try w.button(c, akey, chip, .{
                .label = b.fallback(file.name, file.path),
                .mark = .{ .file = b.fallback(file.path, file.name) },
                .trailing = .x,
                .variant = .accent_pill,
            })).clicked) {
                removal = idx;
            }
        }
        if (removal) |idx| {
            q.removeAttachment(idx);
            c.requestFrame();
        }
        y += att_h + 8;
    }

    // Keyboard shortcuts on inline queue editor: Esc cancels, Cmd/Ctrl+Enter saves (Cmd/Ctrl+V handled by editor before_paste).
    var trigger_save = false;
    var trigger_cancel = false;
    var ev_i: usize = 0;
    while (ev_i < c.events.items.len) {
        const ev = c.events.items[ev_i];
        if (ev.input == .key and q.editor.composition() == null) {
            const k = ev.input.key;
            if (k.code == .escape) {
                trigger_cancel = true;
                _ = c.events.orderedRemove(ev_i);
                continue;
            }
            const on_editor = ev.target == editor_id or c.layout.focused == editor_id;
            if (on_editor and k.code == .enter and k.mods.primary() and !k.mods.alt and !k.mods.shift) {
                trigger_save = true;
                _ = c.events.orderedRemove(ev_i);
                continue;
            }
        }
        ev_i += 1;
    }

    const ed_rect = rect(x, y, inner_w, ed_h);
    _ = try w.textArea(c, editor_id, ed_rect, &q.editor, options);
    if (q.focus_pending) {
        q.focus_pending = false;
        c.layout.focused = editor_id;
        c.requestFrame();
    }
    y += ed_h + 8;

    // Bottom action toolbar: Right [Cancel] [Save] (images remain supported via paste & drag-drop).
    const has_payload = dels.len > 0 or sks.len > 0 or q.files.items.len > 0;
    const raw_txt = q.editor.text();
    const can_save = (has_payload or std.mem.trim(u8, raw_txt, " \t\r\n").len > 0) and raw_txt.len <= 256 * 1024;

    const save_lbl = if (q.history) f.s.tr("Send in new branch", "在新分支中发送") else f.s.tr("Save", "保存");
    const cancel_lbl = f.s.tr("Cancel", "取消");
    const save_w = @max(@as(f32, 56), 24 + try b.textWidth(c, save_lbl, 12, .medium));
    const cancel_w = @max(@as(f32, 56), 24 + try b.textWidth(c, cancel_lbl, 12, .medium));
    const save_r = rect(card.right() - 12 - save_w, y, save_w, toolbar_h);
    const cancel_r = rect(save_r.x - 6 - cancel_w, y, cancel_w, toolbar_h);

    if ((try w.button(c, b.keyId(rk, "edit.cancel"), cancel_r, .{
        .label = cancel_lbl,
        .variant = .secondary,
    })).clicked) {
        trigger_cancel = true;
    }
    if ((try w.button(c, b.keyId(rk, "edit.save"), save_r, .{
        .label = save_lbl,
        .variant = .primary,
        .disabled = !can_save,
    })).clicked) {
        trigger_save = true;
    }

    if (anim_clip) {
        const sc: f32 = 0.975 + 0.025 * enter_t;
        const dy: f32 = (1 - enter_t) * 5 * c.scale;
        const op: f32 = 0.55 + 0.45 * enter_t;
        c.scene.applyPoseAndOpacity(first_item, first_clip + 1, 0, dy, sc, sc, card.right() * c.scale, card.y * c.scale, op);
    }

    if (trigger_cancel) {
        q.cancelAnimated(f.s.allocator);
        c.requestFrame();
    } else if (trigger_save and can_save) {
        const tmp_a = c.temp();
        const text_copy = try tmp_a.dupe(u8, raw_txt);
        const atts_copy = try tmp_a.alloc(b.p.Attachment, q.files.items.len);
        for (atts_copy, q.files.items) |*dst, src| {
            dst.* = .{
                .id = try tmp_a.dupe(u8, src.id),
                .name = try tmp_a.dupe(u8, src.name),
                .path = try tmp_a.dupe(u8, src.path),
                .mimeType = try tmp_a.dupe(u8, src.mimeType),
                .sizeBytes = src.sizeBytes,
            };
        }
        if (q.history) {
            try emitBranch(f, run.ID, text_copy, atts_copy);
        } else {
            try f.emit(.{ .edit_queued_run = .{
                .run_id = run.ID,
                .thread_id = run.ThreadID,
                .text = text_copy,
                .attachments = atts_copy,
            } });
        }
        q.cancelAnimated(f.s.allocator);
        c.requestFrame();
    }

    return vis_h;
}

fn paintGripDots(c: *b.C, cx: f32, cy: f32, ink: w.Color) !void {
    const d: f32 = 2.0;
    for ([_]f32{ -2.2, 2.2 }) |dx| {
        for ([_]f32{ -4.2, 0, 4.2 }) |dy| {
            try c.box(rect(cx + dx - d / 2, cy + dy - d / 2, d, d), d / 2, ink);
        }
    }
}

fn handleQueueDrag(f: *b.Frame) !void {
    const c = f.c;
    const s = &f.s.timeline;
    const drag = &s.queue_drag;
    if (!drag.pressed and !drag.active) return;
    if (s.queued_runs.items.len < 2 or s.queue_collapsed or s.queue_edit.isActive()) {
        drag.reset();
        return;
    }
    const runs = f.snap.Runs orelse &.{};
    // Verify dragged run is still queued and keep `source_idx` synced.
    const cur_src: ?usize = for (s.queued_runs.items, 0..) |ri, qi| {
        if (ri < runs.len and drag.run_id_len > 0 and b.same(runs[ri].ID, drag.run_id_buf[0..drag.run_id_len])) break qi;
    } else null;
    if (cur_src) |idx| {
        drag.source_idx = idx;
    } else {
        drag.reset();
        return;
    }

    var ev_i: usize = 0;
    while (ev_i < c.events.items.len) {
        const ev = c.events.items[ev_i];
        switch (ev.input) {
            .key => |k| if (drag.active and k.code == .escape) {
                drag.reset();
                _ = c.events.orderedRemove(ev_i);
                c.requestFrame();
                return;
            },
            .move => |pt| {
                drag.pointer = pt;
                if (!drag.active) {
                    const dx = pt.x - drag.start_pos.x;
                    const dy = pt.y - drag.start_pos.y;
                    if (dx * dx + dy * dy >= 25.0) {
                        drag.active = true;
                        c.requestFrame();
                    }
                }
                if (drag.active) {
                    const count = @min(drag.slot_count, s.queued_runs.items.len);
                    if (count > 0) {
                        const drag_cy = pt.y - drag.grab_offset_y + drag.dragged_rect.h / 2;
                        var next_target: usize = 0;
                        for (0..count) |i| {
                            if (i == drag.source_idx) continue;
                            const sr = drag.slot_rects[i];
                            if (sr.h <= 0) continue;
                            if (drag_cy > sr.y + sr.h / 2) next_target += 1;
                        }
                        if (next_target != drag.target_idx) {
                            drag.target_idx = next_target;
                            c.requestFrame();
                        }
                    }
                    c.requestFrame();
                }
            },
            .up => {
                if (drag.active and drag.target_idx != drag.source_idx and drag.source_idx < s.queued_runs.items.len and drag.target_idx < s.queued_runs.items.len) {
                    const moved = s.queued_runs.orderedRemove(drag.source_idx);
                    try s.queued_runs.insert(f.s.allocator, drag.target_idx, moved);
                    drag.pending_dirty = f.store.dirty_any;
                    const tmp = c.temp();
                    const ids = try tmp.alloc([]const u8, s.queued_runs.items.len);
                    for (s.queued_runs.items, ids) |ri, *dst| {
                        dst.* = if (ri < runs.len) runs[ri].ID else "";
                    }
                    try f.emit(.{ .reorder_queued_runs = .{
                        .ThreadID = f.thread.ID,
                        .RunIDs = ids,
                    } });
                }
                drag.reset();
                c.requestFrame();
                return;
            },
            .blur => {
                drag.reset();
                c.requestFrame();
                return;
            },
            else => {},
        }
        ev_i += 1;
    }
}

fn paintQueueDragOverlay(f: *b.Frame, viewport: b.R) !void {
    const c = f.c;
    const p = c.palette;
    const s = &f.s.timeline;
    const drag = &s.queue_drag;
    if (!drag.active) return;
    const runs = f.snap.Runs orelse &.{};
    if (drag.source_idx >= s.queued_runs.items.len) return;
    const ri = s.queued_runs.items[drag.source_idx];
    if (ri >= runs.len) return;
    const run = runs[ri];

    try c.scene.pushClip(c.pixels(viewport), 0);
    defer c.scene.popClip() catch unreachable;

    // 1. Crisp insertion line showing the exact landing priority boundary.
    if (drag.target_idx != drag.source_idx and drag.target_idx < drag.slot_count) {
        const sr = drag.slot_rects[drag.target_idx];
        if (sr.w > 0 and sr.h > 0) {
            const line_y = if (drag.target_idx < drag.source_idx) sr.y - 5 else sr.bottom() + 4;
            const line_w = @max(@as(f32, 120), @min(drag.dragged_rect.w, viewport.w - 32));
            const line_x = sr.right() - line_w;
            const accent = b.ui.theme.withAlpha(p.accent, 0.85);
            try c.box(rect(line_x, line_y, line_w - 4, 2), 1, accent);
            try c.box(rect(line_x + line_w - 6, line_y - 2, 6, 6), 3, p.accent);
        }
    }

    // 2. Lifted floating preview card following the pointer with live priority badge `#N`.
    const base_r = drag.dragged_rect;
    if (base_r.w <= 0 or base_r.h <= 0) return;
    const float_h = @min(base_r.h, 112);
    const raw_y = drag.pointer.y - drag.grab_offset_y;
    const float_y = std.math.clamp(raw_y, viewport.y + 4, @max(viewport.y + 4, viewport.bottom() - float_h - 4));
    const float_w = @max(@as(f32, 120), base_r.w);
    const card = rect(base_r.right() - float_w, float_y, float_w, float_h);
    const cq = c.pixels(card);
    try c.scene.shadow(
        .{ cq[0], cq[1] + 10 * c.scale, cq[2], cq[3] },
        16 * c.scale,
        b.ui.theme.rgba(0, 0, 0, if (p.dark) 0.44 else 0.16),
        20 * c.scale,
        cq,
        false,
    );
    const bg = if (p.dark) b.ui.theme.withAlpha(p.panel_opaque, 0.94) else b.ui.theme.withAlpha(p.surface_raised, 0.96);
    try c.border(card, 16, bg, b.ui.theme.withAlpha(p.accent, 0.82), 1.5);

    const badge_lbl = try std.fmt.allocPrint(c.temp(), "#{d}", .{drag.target_idx + 1});
    const badge_w = @max(@as(f32, 26), 12 + try b.tnumWidth(c, badge_lbl, 11, .semibold));
    const badge_r = rect(card.x + 10, card.y + (card.h - 20) / 2, badge_w, 20);
    try c.border(badge_r, 6, p.accent_surface, b.ui.theme.withAlpha(p.accent, 0.35), 1);
    try b.composer.drawTnumLabel(c, rect(badge_r.x + 6, badge_r.y, badge_r.w - 12, badge_r.h), badge_lbl, 11, .semibold, true, p.accent);

    const preview = blk: {
        const trimmed = try queuedText(c, run);
        if (trimmed.len > 0) break :blk tools.firstLine(trimmed);
        const atts = run.Attachments orelse &.{};
        if (atts.len > 0) break :blk if (f.s.language == .en)
            try std.fmt.allocPrint(c.temp(), "{d} attachment(s)", .{atts.len})
        else
            try std.fmt.allocPrint(c.temp(), "{d} 个附件", .{atts.len});
        break :blk f.s.tr("Queued message", "排队消息");
    };
    const tx = badge_r.right() + 8;
    try c.labelStyled(rect(tx, card.y + 8, @max(0, card.right() - tx - 14), card.h - 16), preview, .{
        .px = @min(14, f.s.chat_font_size),
        .weight = .medium,
        .color = p.text,
    });
}

fn paintQueuedItem(f: *b.Frame, run: b.p.Run, clock_label: []const u8, r: b.R, q_idx: usize) !f32 {
    const c = f.c;
    const p = c.palette;
    const s = &f.s.timeline;
    if (s.queue_edit.isEditing(run.ID)) {
        return paintQueuedEditCard(f, run, r);
    }

    const rk = b.keyId(b.id("queued.run"), run.ID);
    const bytes = try queuedText(c, run);
    const files: []const b.p.Attachment = run.Attachments orelse &.{};
    const dels: []const b.p.AgentMention = run.Delegations orelse &.{};
    const sks: []const b.p.SkillInvocation = run.Skills orelse &.{};
    const media = files.len > 0;
    const has_badges = dels.len > 0 or sks.len > 0;
    const only_media = media and bytes.len == 0 and !has_badges;
    const padx: f32 = if (only_media) 6 else if (media) 7 else 16;
    const top_pad: f32 = if (only_media) 6 else if (media) 7 else 10;
    const bot_pad: f32 = if (only_media) 6 else 10;
    const inner_pad: f32 = if (media and !only_media) 6 else 0;
    const max_w = @min(580, r.w);
    const available = @max(1, max_w - 2 * padx);

    const font_px = f.s.chat_font_size;
    const line_h_dip: f32 = font_px * 1.5;
    var text_layout: ?b.ui.text.Layout = null;
    var text_proj: w.TokenProjection = .{};
    defer if (text_layout) |*l| l.deinit();
    var text_w: f32 = 0;
    var text_h: f32 = 0;
    var line_count: usize = 0;
    if (bytes.len > 0) {
        const ref_tokens = if (f.s.machines.host != null) &.{} else try b.composer.sessionRefTokens(c, bytes);
        var pl = try w.layoutProjectedTokens(c, c.temp(), bytes, ref_tokens, .{ .px = font_px }, @max(1, available - 2 * inner_pad) * c.scale, .word);
        pl.layout.line_height = line_h_dip * c.scale;
        line_count = pl.layout.lines.items.len;
        text_w = pl.layout.metrics.width / c.scale + 2 * inner_pad;
        text_h = b.num(line_count) * line_h_dip;
        text_layout = pl.layout;
        text_proj = pl.proj;
    }

    var media_w: f32 = 0;
    const att_key = b.keyId(rk, "attachments");
    const media_h = if (media) try attachmentGrid(f, att_key, rect(0, 0, available, 0), files, false, false, &media_w) else 0;
    const badge_h = if (has_badges) try paintQueuedBadges(f, rect(0, 0, available, 0), dels, sks, false) else 0;
    const content_w = @max(@max(media_w, text_w), if (has_badges) @min(available, 220) else @as(f32, 0));
    const width = @min(max_w, @max(@as(f32, 64), content_w + 2 * padx));

    var body_h: f32 = 0;
    if (badge_h > 0) body_h += badge_h;
    if (media_h > 0) {
        if (body_h > 0) body_h += 6;
        body_h += media_h;
    }
    if (text_h > 0) {
        if (body_h > 0) body_h += 8;
        body_h += text_h;
    }
    if (body_h == 0) body_h = line_h_dip;

    const bubble_h = top_pad + body_h + bot_pad;
    const bar_h: f32 = 22;
    const full_item_h = bubble_h + 4 + bar_h;
    const bubble = rect(r.right() - width, r.y, width, bubble_h);
    const colors = queuedBubbleColors(p);
    const radius: f32 = if (only_media)
        14
    else if (media or has_badges)
        16
    else if (line_count <= 1)
        @min(21, bubble_h / 2)
    else
        18;

    const can_drag = f.s.machines.host == null and s.queued_runs.items.len >= 2 and !s.queue_edit.isActive() and !s.queue_collapsed;
    if (q_idx < QueueDrag.max_slots) {
        s.queue_drag.slot_rects[q_idx] = rect(bubble.x, bubble.y, bubble.w, full_item_h);
        s.queue_drag.slot_count = @max(s.queue_drag.slot_count, q_idx + 1);
    }

    const drag_id = b.keyId(rk, "drag");
    const is_dragged = s.queue_drag.isDraggingId(run.ID);
    const drag_zone = rect(@max(r.x, bubble.x - 18), bubble.y, bubble.w + @min(@as(f32, 18), bubble.x - r.x), bubble.h);
    var drag_hovered = false;
    if (can_drag) {
        try c.region(drag_id, drag_zone, false, if (is_dragged) .grabbing else .grab);
        drag_hovered = c.hovered == drag_id;
        if (!s.queue_drag.pressed) {
            for (c.events.items) |ev| {
                if (ev.target == drag_id and ev.input == .down) {
                    const pt = ev.input.down;
                    s.queue_drag.pressed = true;
                    s.queue_drag.active = false;
                    s.queue_drag.source_idx = q_idx;
                    s.queue_drag.target_idx = q_idx;
                    s.queue_drag.start_pos = pt;
                    s.queue_drag.pointer = pt;
                    s.queue_drag.grab_offset_y = pt.y - bubble.y;
                    s.queue_drag.dragged_rect = bubble;
                    const n = @min(run.ID.len, s.queue_drag.run_id_buf.len);
                    @memcpy(s.queue_drag.run_id_buf[0..n], run.ID[0..n]);
                    s.queue_drag.run_id_len = n;
                    break;
                }
            }
        }
    }

    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;

    // Subtle 6-dot grip indicator on the left edge of draggable queued bubbles.
    if (can_drag and bubble.x - r.x >= 16) {
        const grip_alpha: f32 = if (is_dragged or drag_hovered) 0.78 else 0.28;
        try paintGripDots(c, bubble.x - 10, bubble.y + bubble.h / 2, b.ui.theme.withAlpha(p.text_subtle, p.text_subtle[3] * grip_alpha));
    }

    const border_col = if (drag_hovered and !s.queue_drag.active) b.ui.theme.withAlpha(p.accent, 0.55) else colors.border;
    try c.scene.border(c.pixels(bubble), radius * c.scale, colors.fill, border_col, @splat(1.15 * c.scale), true);

    var cy = bubble.y + top_pad;
    if (badge_h > 0) {
        _ = try paintQueuedBadges(f, rect(bubble.x + padx + inner_pad, cy, @max(1, width - 2 * (padx + inner_pad)), badge_h), dels, sks, true);
        cy += badge_h + (if (media_h > 0) @as(f32, 6) else @as(f32, 8));
    }
    if (media) {
        _ = try attachmentGrid(f, att_key, rect(bubble.x + padx, cy, @max(1, width - 2 * padx), 0), files, false, true, null);
        cy += media_h + (if (text_h > 0) @as(f32, 8) else @as(f32, 0));
    }
    if (text_layout) |*lay| {
        const ink = b.ui.theme.withAlpha(p.text, 0.88);
        try lay.emitGlyphs(c.scene, (bubble.x + padx + inner_pad) * c.scale, cy * c.scale, ink);
        try w.paintProjectedTokenIcons(c, lay.*, text_proj, (bubble.x + padx + inner_pad) * c.scale, cy * c.scale, 0.92);
    }

    // Subtle right-aligned inline action row right underneath the dashed bubble:
    //   [HH:MM]   [↑ 立即发送]   [✎]   [×]
    const bar_y = bubble.bottom() + 4;
    var rx = r.right() - 4;

    if (f.s.machines.host == null or (f.s.machines.host.?.control and f.s.machines.ready)) {
        // × Remove from queue
        const cancel_r = rect(rx - 22, bar_y, 22, bar_h);
        const cancel_hit = try c.control(b.keyId(rk, "cancel"), cancel_r, true);
        if (cancel_hit.hovered or (c.focus_visible and cancel_hit.focused)) {
            try c.box(cancel_r, 6, p.danger_surface);
        }
        try c.icon(.x, rect(cancel_r.x + 4.5, cancel_r.y + 4.5, 13, 13), if (cancel_hit.hovered) p.danger else p.text_muted);
        if (cancel_hit.hovered) {
            const hover_age = c.now - c.hover_since;
            if (hover_age >= 0.4) try w.tooltip(c, cancel_r, f.s.tr("Remove from queue", "从队列中移除")) else c.scheduleWake(0.4 - hover_age);
        }
        if (cancel_hit.clicked) try f.emit(.{ .cancel_run = .{ .RunID = run.ID } });
        rx = cancel_r.x - 6;
    }

    if (f.s.machines.host == null) {
        // ✎ Inline edit
        const edit_r = rect(rx - 22, bar_y, 22, bar_h);
        const edit_hit = try c.control(b.keyId(rk, "edit"), edit_r, true);
        if (edit_hit.hovered or (c.focus_visible and edit_hit.focused)) {
            try c.box(edit_r, 6, p.surface_hover);
        }
        try c.icon(.pencil, rect(edit_r.x + 4.75, edit_r.y + 4.75, 12.5, 12.5), if (edit_hit.hovered) p.text else p.text_muted);
        if (edit_hit.hovered) {
            const hover_age = c.now - c.hover_since;
            if (hover_age >= 0.4) try w.tooltip(c, edit_r, f.s.tr("Edit", "编辑")) else c.scheduleWake(0.4 - hover_age);
        }
        if (edit_hit.clicked) {
            s.queue_drag.reset();
            try s.queue_edit.startWithOrigin(f.s.allocator, run, full_item_h);
            c.requestFrame();
        }
        rx = edit_r.x - 6;

        // ↑ 立即发送 / Send now (promotes to real-time steer when active turn supports steering)
        const promotion = queuePromotionFor(f, run);
        const steering = b.same(promotion.Mode, "steer");
        const send_lbl = if (steering) f.s.tr("Send now", "立即发送") else f.s.tr("Move to front", "移入队首");
        const send_tw = try b.textWidth(c, send_lbl, 12, .medium);
        const send_w = 6 + 12 + 4 + send_tw + 6;
        const send_r = rect(rx - send_w, bar_y, send_w, bar_h);
        const send_hit = try c.control(b.keyId(rk, "promote"), send_r, true);
        if (send_hit.hovered or (c.focus_visible and send_hit.focused)) {
            try c.box(send_r, 6, p.surface_hover);
        }
        const send_ink = if (send_hit.hovered) p.text else p.text_muted;
        try c.icon(.arrow_up, rect(send_r.x + 6, send_r.y + 5, 12, 12), send_ink);
        try c.labelWeight(rect(send_r.x + 22, send_r.y, send_tw + 2, bar_h), send_lbl, 12, .medium, send_ink, false);
        if (send_hit.hovered) {
            const hover_age = c.now - c.hover_since;
            const tip = if (steering)
                b.composer.steerHint(f, false)
            else if (queuedSteerBlock(b.composer.activeRunRuntime(f), run)) |reason|
                reason.hint(f.s)
            else
                f.s.tr("Steering is unavailable for this turn. Move to front of queue", "当前回合无法插话，可移至队列最前");
            if (hover_age >= 0.4) try w.tooltip(c, send_r, tip) else c.scheduleWake(0.4 - hover_age);
        }
        if (send_hit.clicked) {
            if (steering) recordLaunch(f, bubble, run.Input);
            try f.emit(.{ .promote_queued_run = promotion });
        }
        rx = send_r.x - 10;
    }

    // Timestamp (HH:MM)
    if (clock_label.len > 0) {
        const ts_w = try b.textWidth(c, clock_label, 11.5, .regular);
        try c.labelStyled(rect(rx - ts_w, bar_y, ts_w + 2, bar_h), clock_label, .{
            .px = 11.5,
            .color = p.text_subtle,
            .ellipsis = false,
        });
    }

    // Active drag visual displacement: dim source ghost, smoothly part neighbors.
    if (s.queue_drag.active) {
        if (is_dragged) {
            c.scene.applyPoseAndOpacity(first_item, first_clip, 0, 0, 1, 1, 0, 0, 0.22);
        } else {
            const src_i = s.queue_drag.source_idx;
            const tgt_i = s.queue_drag.target_idx;
            const target_shift: f32 = if (src_i < tgt_i and q_idx > src_i and q_idx <= tgt_i)
                -10.0
            else if (src_i > tgt_i and q_idx >= tgt_i and q_idx < src_i)
                10.0
            else
                0.0;
            const dy = if (motionAllowed(f)) try c.spring(b.keyId(rk, "qdrag.y"), target_shift) else target_shift;
            if (@abs(dy) > 0.05) {
                c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy * c.scale, 1, 1, 0, 0, 1);
            }
        }
    } else if (motionAllowed(f)) {
        // Spring neighbors cleanly back to 0 when drag ends.
        const dy = try c.spring(b.keyId(rk, "qdrag.y"), 0);
        if (@abs(dy) > 0.05) {
            c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy * c.scale, 1, 1, 0, 0, 1);
        }
    }

    paintQueuedLaunch(f, rk, run, bubble, first_item, first_clip);

    // Smooth height/opacity settle when exiting inline edit.
    if (s.queue_edit.isExiting(run.ID)) {
        const qe = &s.queue_edit;
        if (!motionAllowed(f) or c.paused() or c.instant_transition) {
            qe.exit_tween.snap();
        } else if (qe.exit_started) {
            if (qe.exit_tween.step(c.dt)) c.animate();
        }
        qe.exit_started = true;
        if (qe.exit_tween.active) {
            c.animate();
            const et: f32 = @floatCast(qe.exit_tween.value);
            c.scene.applyPoseAndOpacity(first_item, first_clip, 0, -et * 4 * c.scale, 1, 1, 0, 0, 0.72 + 0.28 * (1 - et));
            return full_item_h + (qe.exit_from_h - full_item_h) * et;
        }
        qe.exit_id_len = 0;
    }

    return full_item_h;
}

fn failedRunFor(f: *const b.Frame) ?b.p.Run {
    if (f.store.timeline_pending or f.run != null or f.thread.ID.len == 0) return null;
    if (b.latestThreadRun(f.snap.Runs orelse &.{}, f.thread.ID)) |run| {
        if (b.same(run.State, "failed") or b.same(run.State, "interrupted") or b.contains(run.State, "cancel")) return run;
    }
    return null;
}

fn paintRecoveryBar(f: *b.Frame, key: u64, r: b.R, run_id: []const u8, runtime_hint: []const u8, status: []const u8, detail: []const u8) !f32 {
    const c = f.c;
    const p = c.palette;
    const interrupted = b.contains(status, "interrupt") or b.contains(status, "cancel");
    const agent = b.fallback(b.p.canonicalRuntimeId(runtime_hint), b.fallback(runRuntime(f, run_id), b.fallback(f.thread.Runtime, f.thread_model.runtime)));
    const heading = if (interrupted)
        try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ assistantName(b.p.canonicalRuntimeId(agent)) orelse b.fallback(agent, "Kephal"), f.s.tr("Interrupted", "已中断") })
    else
        f.s.tr("Turn failed", "本轮执行失败");
    const left = r.x + (if (interrupted) @as(f32, 4) else 16);
    const right = r.right() - 4;
    const ink = if (interrupted) p.text_muted else p.danger;
    const labels = [_][]const u8{ f.s.tr("Continue", "继续"), f.s.tr("Retry", "重试"), f.s.tr("Copy diagnostics", "复制诊断") };
    const count: usize = if (interrupted) 2 else 3;
    const first_action: usize = if (f.s.machines.host != null) 2 else 0;
    var widths: [3]f32 = undefined;
    var actions_w: f32 = 0;
    for (labels[first_action..count], widths[first_action..count], first_action..) |label, *width, i| {
        const weight = if (i == 0) b.weight(600) else b.weight(560);
        width.* = @ceil(12 + 5.5 + try b.textWidth(c, label, 11.5, weight) + 18);
        actions_w += width.* + 4;
    }
    actions_w -= 4;
    const title_w = try b.textWidth(c, heading, 12.5, .medium);
    const wrapped = left + 22 + title_w + 8 + actions_w > right;
    const label_edge = if (wrapped) right else right - actions_w - 8;
    try c.icon(if (interrupted) .circle_pause else .circle_alert, rect(left, r.y + 8, 14, 14), ink);
    try c.labelWeight(rect(left + 22, r.y, @min(title_w, label_edge - left - 22), 30), heading, 12.5, .medium, ink, false);
    const msg = tools.trim(detail);
    const detail_x = left + 28 + title_w;
    if (interrupted and msg.len != 0 and detail_x < label_edge) {
        try c.label(rect(detail_x, r.y, label_edge - detail_x, 30), try std.mem.concat(c.temp(), u8, &.{ "· ", msg }), 11.5, p.text_subtle, false);
    }
    var x = if (wrapped) left else right - actions_w;
    var y = r.y + @as(f32, if (wrapped) 30 else 4);
    const ids = [_][]const u8{ "continue", "retry", "diag" };
    const icons = [_]w.IconId{ .corner_down_right, .rotate_cw, .copy };
    for (first_action..count) |i| {
        if (x > left + 0.1 and x + widths[i] > right + 0.1) {
            x = left;
            y += 26;
        }
        const action = try w.button(c, b.keyId(key, ids[i]), rect(x, y, widths[i], 22), .{
            .variant = if (i == 0) .primary else .ghost,
            .leading = icons[i],
            .label = labels[i],
        });
        if (action.clicked) {
            switch (i) {
                0 => try f.emit(.{ .continue_turn = .{ .thread_id = f.thread.ID, .run_id = run_id } }),
                1 => try f.emit(.{ .retry_turn = .{ .thread_id = f.thread.ID, .run_id = run_id } }),
                else => try f.emit(.{ .copy_text = try std.fmt.allocPrint(c.temp(), "Thread: {s}\nRun: {s}\nState: {s}\nDetail: {s}", .{ f.thread.ID, run_id, status, msg }) }),
            }
        }
        x += widths[i] + 4;
    }
    var bottom = y + 26;
    if (!interrupted) {
        if (msg.len != 0) {
            var layout_ref = try c.text.layoutLinesReadOnly(c.temp(), msg, .{ .px = 12.0 * c.scale, .mono = true }, @max(1, right - left) * c.scale, .word, false);
            defer layout_ref.deinit();
            const layout = layout_ref.get();
            try layout.emitGlyphs(c.scene, left * c.scale, bottom * c.scale, p.fail_accent);
            bottom += layout.metrics.height / c.scale + 4;
        }
        try c.box(rect(r.x + 2, r.y + 2, 2, bottom - r.y - 4), 0, p.fail_accent);
    }
    return bottom - r.y;
}

fn selectedChoices(c: *b.C, entries: []const b.p.Entry, links: *const ask_card.ReplyLinks, index: usize) !?[]const []const u8 {
    if (index >= entries.len) return null;
    const e = entries[index];
    if (ask_card.isAsyncUserInputEvent(e)) {
        const reply = links.get(index) orelse return null;
        return ask_card.choicesFor(c.temp(), e, entries[reply]);
    }
    // The question can be on an older history page. Show its selections here
    // until paging makes it possible to place them at the original question.
    if (inputEntry(e)) if (e.AskReply) |info| {
        if (info.Choices.len > 0) return info.Choices;
    };
    return null;
}

fn choiceRow(f: *b.Frame, r: b.R, choices: []const []const u8, draw: bool) !f32 {
    const c = f.c;
    const p = c.palette;
    const caption = f.s.tr("Selected", "已选");
    const label_w = @ceil(try b.textWidth(c, caption, 12, .medium)) + 2;
    const offset = 22 + label_w + 8;
    const px = @max(12.5, f.s.chat_font_size - 1);
    var y = r.y + 4;
    for (choices, 0..) |choice, i| {
        const content = if (choices.len == 1) choice else try std.fmt.allocPrint(c.temp(), "{d}. {s}", .{ i + 1, choice });
        var layout_ref = try c.text.layoutLinesReadOnly(c.temp(), content, .{ .px = px * c.scale, .weight = .medium, .tnum = true }, @max(1, r.w - offset) * c.scale, .word, false);
        defer layout_ref.deinit();
        const layout = layout_ref.get();
        const line_h = @max(19, layout.line_height / c.scale);
        if (draw) {
            if (i == 0) {
                try c.icon(.check_circle, rect(r.x, y + (line_h - 15) / 2, 15, 15), p.success);
                try c.labelWeight(rect(r.x + 22, y, label_w, line_h), caption, 12, .medium, p.text_muted, false);
            }
            try layout.emitGlyphs(c.scene, (r.x + offset) * c.scale, (y + (line_h - layout.line_height / c.scale) / 2) * c.scale, p.text);
        }
        y += @max(line_h, layout.metrics.height / c.scale) + 4;
    }
    return y - r.y;
}

fn paintAsyncAskDivider(f: *b.Frame, r: b.R, e: b.p.Entry) !f32 {
    const c = f.c;
    const p = c.palette;
    const qs = try ask_card.parseAsyncQuestions(c.temp(), e);
    const preview_q = if (qs.len > 0) tools.trim(b.fallback(qs[0].question, qs[0].header)) else "";
    const base = if (qs.len > 1)
        (if (f.s.language == .en)
            try std.fmt.allocPrint(c.temp(), "Async questions ({d})", .{qs.len})
        else
            try std.fmt.allocPrint(c.temp(), "异步提问 · {d} 题", .{qs.len}))
    else
        f.s.tr("Async question", "异步提问");
    const label = if (preview_q.len > 0)
        try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ base, preview_q })
    else
        base;
    const max_pill_w = @max(80, r.w - 32);
    const tw = @min(max_pill_w - 34, try b.textWidth(c, label, 11.5, .medium));
    const pill_w = @min(max_pill_w, 22 + 12 + 6 + tw);
    const pill = rect(r.x + (r.w - pill_w) / 2, r.y + 2, pill_w, 24);
    const line_y = pill.y + pill.h / 2;
    if (pill.x > r.x + 12) try c.divider(rect(r.x, line_y, pill.x - r.x - 12, 1));
    if (r.right() > pill.right() + 12) try c.divider(rect(pill.right() + 12, line_y, r.right() - pill.right() - 12, 1));
    try c.border(pill, 12, p.surface, p.border_subtle, 1);
    try c.icon(.circle_help, rect(pill.x + 10, pill.y + 6, 12, 12), p.accent);
    try c.labelWeight(rect(pill.x + 26, pill.y, @max(0, pill.w - 34), pill.h), label, 11.5, .medium, p.text_muted, false);
    return 28;
}

fn paintDiagnosticBanner(f: *b.Frame, r: b.R, e: b.p.Entry) !f32 {
    const c = f.c;
    const p = c.palette;
    const is_err = std.ascii.eqlIgnoreCase(std.mem.trim(u8, e.Title, " "), "error");
    const accent = if (is_err) p.fail_accent else p.wait_accent;
    const title = if (is_err) f.s.tr("Error", "错误") else f.s.tr("Warning", "警告");
    var layout_ref = try c.text.layoutLinesReadOnly(c.temp(), e.Text, .{ .px = 12.5 * c.scale }, @max(1, r.w - 44) * c.scale, .word, false);
    defer layout_ref.deinit();
    const layout = layout_ref.get();
    const h = @max(36, layout.metrics.height / c.scale + 28);
    const card = rect(r.x, r.y, r.w, h);
    try c.border(card, 9, b.ui.theme.withAlpha(accent, 0.08), b.ui.theme.withAlpha(accent, 0.24), 1);
    try c.box(rect(card.x, card.y + 1, 3, card.h - 2), 1.5, accent);
    try c.icon(if (is_err) .circle_alert else .alert_triangle, rect(card.x + 11, card.y + 8, 15, 15), accent);
    try c.labelWeight(rect(card.x + 31, card.y + 6, card.w - 42, 18), title, 12, .medium, accent, false);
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

fn blockRangeMeta(c: *const b.C, before: usize) struct { first: u64 = 0, last: u64 = 0, has_sel: bool = false } {
    const blocks = c.selection.state.blocks.items;
    if (before >= blocks.len) return .{};
    var first: u64 = 0;
    var last: u64 = 0;
    var has_sel = false;
    for (blocks[before..]) |blk| {
        if (blk.id.len != @sizeOf(u64)) continue;
        const bid = std.mem.bytesToValue(u64, blk.id[0..@sizeOf(u64)]);
        if (first == 0) first = bid;
        last = bid;
        if (c.hasBlockInSelection(bid)) has_sel = true;
    }
    return .{ .first = first, .last = last, .has_sel = has_sel };
}

fn isChatRowTarget(c: *const b.C, tid: u64, regions_before: usize) bool {
    if (tid == b.id("chat.list")) return true;
    const regs = c.layer.regions.items;
    if (regions_before < regs.len) {
        for (regs[regions_before..]) |reg| {
            if (reg.hit.id == tid) return true;
        }
    }
    return false;
}

fn checkAnnotationContextClick(f: *b.Frame, key: u64, row_rect: b.R, e: b.p.Entry, full_text: []const u8, blocks_before: usize, regions_before: usize) !void {
    const c = f.c;
    const range_meta = blockRangeMeta(c, blocks_before);
    if (range_meta.has_sel) {
        try f.s.timeline.annotations.recordSelectionOwner(f.s.allocator, c.serial, e.ID, key, row_rect);
    }
    if (c.hasModal()) return;
    const visible_row = row_rect.intersect(c.layer.hitClip());
    if (visible_row.isEmpty()) return;
    const dock_r = f.s.compose.dock_rect;
    for (c.events.items) |ev| {
        if (ev.input != .context) continue;
        // Strictly require the hit-tested target to belong to the chat list or this row's
        // regions so right-clicks on modals (e.g. Settings), popovers, context menus, drawers,
        // or the composer/header can never penetrate to messages underneath.
        const tid = ev.target orelse continue;
        if (!isChatRowTarget(c, tid, regions_before)) continue;
        const pt = ev.input.context;
        if (!visible_row.contains(pt)) continue;
        if (!dock_r.isEmpty() and dock_r.contains(pt)) continue;
        const selected = (try c.selectedText(c.temp())) orelse "";
        const full = b.fallback(full_text, b.fallback(e.Text, e.Title));
        if (selected.len > 0 or full.len > 0) {
            try f.s.timeline.annotations.openContext(
                f.s.allocator,
                c.serial,
                pt,
                row_rect,
                e.ID,
                key,
                selected,
                full,
                f.context_link,
                range_meta.first,
                range_meta.last,
            );
            c.requestFrame();
        }
        return;
    }
}

fn betweenSteps(s: *const State, g: Segment) bool {
    return g.kind == .entry and g.superseded and g.parent_turn == s.live_turn_key;
}

fn semanticGap(f: *const b.Frame, s: *const State, i: usize, total: usize) f32 {
    const entries = f.store.timeline;
    if (i >= total) return 14;
    const cur = s.segments.items[i];
    if (f.s.bot_active) {
        const cur_speaker = botSpeaker(entries[cur.start]);
        if (i + 1 < total) {
            const next_start = s.segments.items[i + 1].start;
            if (cur_speaker != .none and next_start < entries.len and botSpeaker(entries[next_start]) == cur_speaker and !botHasTimestampBreak(entries, next_start)) {
                return 4;
            }
        } else if (s.show_now and cur_speaker == .bot) {
            return 6;
        }
        return 14;
    }
    if (i + 1 < total) {
        const next = s.segments.items[i + 1];
        if (cur.kind == .entry and s.ask_replies.contains(cur.start)) return 8;
        if (next.kind == .entry and s.ask_replies.contains(next.start)) return 8;
        if (next.start < entries.len and inputEntry(entries[next.start])) return 28;
        // A new tool takes over the reply's status line. Open the normal
        // 6 + 14 DIP after the text gradually, including during a token fade.
        if (betweenSteps(s, cur) and b.same(entries[cur.start].Kind, "assistant"))
            return 20 * (1 - s.turnFoldProgress(cur.key, false));
        if (cur.kind == .turn) return 10;
        if (cur.kind == .tools and next.kind == .tools) return 2;
        const cross_step = (cur.kind == .reasoning and next.kind == .tools) or (cur.kind == .tools and next.kind == .reasoning);
        if (cross_step or (cur.kind == .reasoning and next.kind == .entry)) {
            const gap: f32 = if (cross_step) 6 else 8;
            // The old tail had a 14 DIP margin. Fold it with the body instead
            // of moving everything above it as soon as the next event arrives.
            if (cur.superseded and cur.parent_turn == s.live_turn_key) {
                const open = s.step_choice.get(cur.key) orelse (s.deferred_folds.contains(cur.key) or (!f.s.auto_fold and cur.kind == .reasoning));
                const progress = s.turnFoldProgress(cur.key, open);
                return if (progress <= 0.001) gap else gap + (14 - gap) * progress;
            }
            return gap;
        }
        if (cur.start < entries.len and inputEntry(entries[cur.start])) return 18;
    } else if (cur.kind == .turn) {
        return 10;
    } else if (cur.start < entries.len and inputEntry(entries[cur.start])) {
        return 18;
    }
    return 14;
}

fn rowFocalPivotRatio(s: *const State, entries: []const b.p.Entry, i: usize, total: usize) f32 {
    if (i < total) {
        const seg = s.segments.items[i];
        if (seg.kind == .entry and seg.start < entries.len and inputEntry(entries[seg.start])) return 0.86;
        return 0.16;
    }
    return 0.50;
}

fn showHistoryRetry(f: *b.Frame) bool {
    return !f.s.bot_active and f.store.has_older and f.store.history_failed;
}

fn row(c: *b.C, index: usize, row_rect: b.R) !void {
    const f = b.Frame.get(c);
    const was_instant = c.instant_transition;
    if (!motionAllowed(f) and !canAnimate(f, .stream)) c.instant_transition = true;
    defer c.instant_transition = was_instant;
    const s = &f.s.timeline;
    const p = c.palette;
    s.rows_painted += 1;
    const width = b.columnWidth(row_rect);
    const top_pad = if (index == 0) s.top_pad else 0;
    var anchor: f32 = 0;
    var r = rect(row_rect.x + (row_rect.w - width) / 2, row_rect.y + s.paint_offset + top_pad, width, row_rect.h - top_pad);
    if (s.history_slot and index == 0) {
        if (!showHistoryRetry(f)) return;
        const label = f.s.tr("History unavailable. Retry", "历史消息读取失败，点击重试");
        const label_width = try b.textWidth(c, label, 12.5, .medium);
        const retry = rect(r.x + (r.w - label_width) / 2, r.y + 5, label_width, 28);
        const hit = try c.control(b.id("chat.history.retry"), retry, f.store.connected);
        try c.labelWeight(retry, label, 12.5, .medium, if (hit.hovered) p.accent else p.text_muted, false);
        if (hit.clicked) return f.emit(.{ .load_history_to_seq = 0 });
        return;
    }
    const i = index - @intFromBool(s.history_slot);
    const entries = f.store.timeline;
    const total = s.segments.items.len;
    // When scrolling up through unmeasured history, skip trailing segment rows
    // that earlier rows already pushed completely below the viewport in this frame.
    if (i < total and !s.list.following_bottom and s.paint_offset > 0.5 and r.y > c.layer.clip.bottom() + 96 and !c.selection.needsOffscreenBlocks()) {
        s.rows_painted -= 1;
        return;
    }
    const failed_run = failedRunFor(f);
    const has_recovery = failed_run != null and !(total > 0 and s.segments.items[total - 1].start < entries.len and b.same(entries[s.segments.items[total - 1].start].Kind, "result"));
    const approval_end = total;
    const async_end = total;
    const recovery_end = async_end + @as(usize, @intFromBool(has_recovery));
    const now_end = recovery_end + @as(usize, @intFromBool(s.show_now));
    const q_rows = queueRowCount(s);
    const queue_end = now_end + q_rows;
    if (i == queue_end) {
        s.rows_painted -= 1;
        return; // End padding inside the clipped timeline.
    }
    const intro = if (i < total and s.reply_intro != null and i >= s.reply_intro.?.edge) s.reply_intro else null;
    if (intro) |opening| {
        if (i > opening.edge or r.h <= 0) return;
        if (opening.source != null and (s.showingReplyFooter(s.segments.items[i]) or s.segments.items[i].live)) return;
    }
    const partial = intro != null and !s.showingReplyFooter(s.segments.items[i]);
    const turn_fold = if (i < total and s.segments.items[i].parent_turn != 0)
        s.turn_folds.getPtr(s.segments.items[i].parent_turn)
    else
        null;
    const turn_fold_p: f32 = if (turn_fold) |fold| fold.progress() else 1;
    const keep_tail = if (turn_fold) |fold| fold.keepTail() else false;
    const folding_turn = turn_fold_p < 1 or keep_tail;
    const old_hit_clip = c.layer.hit_clip;
    if (folding_turn or partial) {
        const visible = rect(row_rect.x, r.y, row_rect.w, r.h);
        try c.scene.pushClip(c.pixels(visible), 0);
        c.layer.hit_clip = c.layer.hitClip().intersect(visible);
        if (keep_tail) {
            // The leading edge cuts through the first surviving row. Keep
            // its last line aligned with the rows below it, including hits.
            const natural = s.row_heights.get(s.segments.items[i].key) orelse r.h;
            r.y -= @max(0, natural - r.h);
            r.h = @max(natural, r.h);
        }
    }
    defer if (folding_turn or partial) {
        c.layer.hit_clip = old_hit_clip;
        c.scene.popClip() catch unreachable;
    };
    const row_first_item = c.scene.items.items.len;
    const row_first_clip = c.scene.clips.items.len;
    var arrival_key: ?u64 = null;
    var h: f32 = 0;
    if (i < total) {
        const segment = s.segments.items[i];
        if (segment.live or segment.activity_footer or s.markdown.streaming_key == segment.key) {
            s.live_row_painted = true;
        }
        const e = if (segment.start < entries.len) entries[segment.start] else b.p.Entry{};
        const key = segment.key;
        arrival_key = key;
        if (f.s.bot_active) {
            // Bot user & incoming bubbles own their iMessage launch/spring arrival poses inside botBubble.
            if (!b.same(e.Status, "scheduled") and !b.same(e.Status, "triggered")) arrival_key = null;
            h = try botBubble(f, segment, i, r, true);
        } else if (segment.kind == .turn) {
            if (segment.live) {
                arrival_key = null;
                _ = s.arrival_times.remove(key);
            }
            h = try turnHeader(f, segment, r);
        } else if (try selectedChoices(c, entries, &s.ask_replies, segment.start)) |choices| {
            h = try choiceRow(f, r, choices, true);
        } else if (inputEntry(e)) {
            arrival_key = null;
            _ = s.arrival_times.remove(key);
            const blocks_before = c.selection.state.blocks.items.len;
            const regions_before = c.layer.regions.items.len;
            h = try userBubble(f, key, r, e, false);
            try checkAnnotationContextClick(f, key, rect(r.x, r.y, r.w, h), e, e.Text, blocks_before, regions_before);
            try b.chat_annotations.paintMessagePins(f, key, rect(r.x, r.y, r.w, h));
        } else if (segment.kind == .plan) {
            if (try plans.parsePlan(c.temp(), planEntry(e))) |parsed_plan| {
                var plan = parsed_plan;
                plan.run_cancelled = planRunCancelled(f, segment.start);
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
            h = try diffs.paintTurnSummary(f, key, r, files, try diffs.Summary.parse(c.temp(), e), &expanded, &s.diff_files_expanded);
            if (expanded != s.changes_expanded.contains(key)) try toggle(&s.changes_expanded, f, key);
        } else if (b.same(e.Kind, "diagnostic")) {
            h = try paintDiagnosticBanner(f, r, e);
        } else if (ask_card.isAsyncUserInputEvent(e)) {
            h = try paintAsyncAskDivider(f, r, e);
        } else if (b.same(e.Kind, "hook")) {
            h = try paintHookRow(f, key, r, e);
        } else if (b.same(e.Kind, "result") and (b.contains(e.Status, "fail") or b.contains(e.Status, "err") or b.contains(e.Status, "interrupt") or b.contains(e.Status, "cancel"))) {
            h = try paintRecoveryBar(f, key, r, e.RunID, e.Runtime, e.Status, e.Text);
        } else if (segment.kind == .reasoning) {
            // paintReasoning animates the body separately from its action strip.
            if (intro != null) arrival_key = null;
            const blocks_before = c.selection.state.blocks.items.len;
            const regions_before = c.layer.regions.items.len;
            h = try paintReasoning(f, segment, r);
            const src = try reasoningSource(f, segment);
            try checkAnnotationContextClick(f, key, rect(r.x, r.y, r.w, h), e, src, blocks_before, regions_before);
            try b.chat_annotations.paintMessagePins(f, key, rect(r.x, r.y, r.w, h));
        } else if (segment.kind == .tools) {
            if (segment.live) arrival_key = null;
            h = if (segment.live) try unfoldStatus(f, r, segment) else try toolSegment(f, segment, r);
        } else if (!inputEntry(e)) {
            const blocks_before = c.selection.state.blocks.items.len;
            const regions_before = c.layer.regions.items.len;
            const assistant = b.same(e.Kind, "assistant");
            const pstream = if (assistant) try paced(f, segment, e.Text) else null;
            const revealing = if (pstream) |pacer| pacer.active(c.now) else false;
            const text = if (pstream) |pacer| e.Text[0..pacer.shown] else b.fallback(e.Text, e.Title);
            const doc = try cachedDocument(f, key, text, !segment.live and !revealing and text.len >= e.Text.len);
            if (!segment.omit_avatar) {
                const avatar = rect(r.x, r.y, 22, 22);
                try c.border(avatar, 7, p.surface_raised, p.border, 1);
                const mark = rect(avatar.x + 4.25, avatar.y + 4.25, 13.5, 13.5);
                const runtime = entryRuntime(f, e);
                if (runtime.len == 0) try c.kephalMark(mark) else try agents.paintBrand(c, runtime, mark);
                try c.labelWeight(rect(r.x + 29, r.y, r.w - 36, 22), assistantName(runtime) orelse "Kephal", 12.5, .semibold, p.text, false);
                h = 28;
            }
            const body = rect(r.x, r.y + h, r.w, 0);
            const reveal = if (pstream) |pacer| revealFor(f, pacer.pacer, !rect(r.x, r.y, r.w, @max(r.h, 24)).intersect(c.layer.clip).isEmpty()) else null;
            const has_usage = !revealing and s.markdown.streaming_key != key and s.usage.contains(segment.start);
            const finish = ReplyFinish.sample(f, segment, revealing, has_usage);
            const has_live_footer = segment.activity_footer or finish.outgoing > 0;
            const intro_clip: ?f32 = if (intro != null and s.showingReplyFooter(segment)) intro.?.visible_prose else null;
            const wrap_clip: ?f32 = if (intro_clip == null) ReplyWrap.clipHeight(s, key, c.scale) else null;
            // The footer (or the standalone status for a collapsed turn)
            // already shows the waiting emblem. Empty Markdown takes no room.
            if (intro_clip) |visible| {
                const clip = c.layer.clip;
                c.layer.clip = clip.intersect(rect(clip.x, clip.y, clip.w, @max(0, body.y + visible - clip.y)));
                defer c.layer.clip = clip;
                try c.scene.pushClip(c.pixels(c.layer.clip), 0);
                defer c.scene.popClip() catch unreachable;
                _ = try render.paintProse(f, key, doc, body, true, &s.markdown, f.s.chat_font_size, p.text, .{ .reveal = reveal, .windowed = true });
                h += visible;
            } else if (wrap_clip) |visible| {
                // Keep newly-wrapped streaming lines whole instead of hard-slicing glyphs and inline-code pills.
                // When no live status sits immediately below, allow the 26 DIP breathing margin above the composer;
                // when a live status is present, softly fade overflowing lines cleanly above its text baseline.
                const prose_first = c.scene.items.items.len;
                _ = try render.paintProse(f, key, doc, body, true, &s.markdown, f.s.chat_font_size, p.text, .{ .reveal = reveal, .windowed = true });
                const pad: f32 = if (has_live_footer) 5.0 else 26.0;
                try fadeStreamingTail(c.scene, prose_first, (body.y + visible + pad) * c.scale, c.scale, has_live_footer);
                h += visible;
            } else {
                // Resolving paragraph wraps or an image above the viewport
                // must not shift the text under the pointer.
                const preserve = !folding_turn and
                    s.list.preserve_anchor and !s.list.following_bottom and s.list.grab_fraction == null and
                    body.y < c.layer.clip.y - 48 and r.bottom() > c.layer.clip.y + 48;
                h += try render.paintProse(f, key, doc, body, true, &s.markdown, f.s.chat_font_size, p.text, .{ .reveal = reveal, .windowed = true, .anchor = if (preserve) &anchor else null });
                r.y -= anchor;
            }
            if (has_live_footer) {
                // Animate the prose while keeping the live status anchored.
                arrival_key = null;
                if (intro) |opening| {
                    c.scene.applyPoseAndOpacity(row_first_item, row_first_clip, 0, 0, 1, 1, 0, 0, opening.opacity);
                } else _ = s.arrival_times.remove(key);
                const head = rect(r.x, r.y + h, r.w, activity_height);
                if (segment.activity_footer) {
                    try liveStatus(f, head, !segment.live, key);
                } else {
                    try paintOutgoingReply(f, head, finish, has_usage);
                }
                if (segment.activity_footer or revealing) h += activity_height;
            }
            if (finish.incoming < 1) s.live_row_painted = true;
            if (!segment.live and !segment.activity_footer and !revealing) {
                const footer_y = r.y + h + 2;
                const first = c.scene.items.items.len;
                const clip = c.scene.clips.items.len;
                const footer_h = try receiptHeight(f, segment, rect(r.x, r.y + h, r.w, 0), true);
                if (finish.incoming < 1)
                    c.scene.applyPoseAndOpacity(first, clip, 0, ReplyFinish.travel * (1 - finish.incoming) * c.scale, 1, 1, 0, 0, finish.incoming);
                h += finish.height(footer_h);
                const copy_id = w.childId(key, b.id("message.copy"));
                const copy_rect = rect(r.right() - 24, footer_y - 1, 24, 24);
                // Keep the receipt actions inactive while the status is fading.
                const interactive = finish.outgoing == 0;
                const copy: w.Interaction = if (interactive) try c.control(copy_id, copy_rect, true) else .{};
                if (copy.clicked) try f.emit(.{ .copy_text = b.fallback(e.Text, e.Title) });
                const branch_rect = rect(copy_rect.x - 26, copy_rect.y, 24, 24);
                const branch: ?w.Interaction = if (e.ID.len == 0 or f.thread.ID.len == 0)
                    null
                else if (interactive)
                    try c.control(w.childId(key, b.id("message.branch")), branch_rect, true)
                else
                    .{};
                if (branch) |bh| if (bh.clicked) try emitBranch(f, e.ID, null, null);
                const copied = try render.copyFeedback(c, &s.markdown, copy_id, copy.clicked);
                const hover_bounds = rect(r.x, r.y, r.w, h + 24);
                const branch_focused = if (branch) |bh| bh.focused else false;
                const show_copy = copied or (!s.suppress_row_hover and c.layout.focus_trap == null and hover_bounds.contains(c.pointer)) or (c.focus_visible and (copy.focused or branch_focused));
                const copy_op = (1 - finish.outgoing) * try c.tween(b.keyId(copy_id, "fade"), if (show_copy) 1 else 0, 0.14, .easeOut);
                if ((show_copy and copy_op < 0.999) or (!show_copy and copy_op > 0.001)) s.live_row_painted = true;
                if (copy_op > 0.01) {
                    {
                        const press = try w.ButtonPress.begin(c, copy_id, copy);
                        defer press.apply(c, copy_rect);
                        try paintHoverActionGlass(c, copy_rect, copy, press, copy_op);
                        try w.liquid.iconMorph(c, copy_id, rect(copy_rect.x + (copy_rect.w - 13) / 2, copy_rect.y + (copy_rect.h - 13) / 2, 13, 13), .copy, .check, copied, p.icon_muted, p.ok_text, copy_op);
                    }
                    if (branch) |bh| try paintMessageAction(f, w.childId(key, b.id("message.branch")), bh, branch_rect, .git_fork, f.s.tr("Branch from here", "从此处创建分支"), copy_op);
                }
            }
            try checkAnnotationContextClick(f, key, rect(r.x, r.y, r.w, h), e, b.fallback(e.Text, e.Title), blocks_before, regions_before);
            try b.chat_annotations.paintMessagePins(f, key, rect(r.x, r.y, r.w, h));
        }
        if (segment.kind != .turn and !inputEntry(e)) if (e.Attachments) |files| {
            h += try attachments(f, b.keyId(key, "attachments"), rect(r.x, r.y + h, r.w, 0), files, false, true);
        };
        if (!b.chat_navigator.isSelfHighlightedRow(segment.kind, e)) try b.chat_navigator.paintArrivalHighlight(f, key, rect(r.x, r.y, r.w, h));
    } else if (has_recovery and i < recovery_end) {
        const fr = failed_run.?;
        h = try paintRecoveryBar(f, b.keyId(b.id("chat.recovery"), fr.ID), r, fr.ID, fr.Runtime, fr.State, fr.Detail);
    } else if (s.show_now and i < now_end) {
        s.live_row_painted = true;
        h = try unfoldStatus(f, r, null);
    } else if (i < queue_end) {
        const q_idx = i - now_end;
        const runs = f.snap.Runs orelse &.{};
        if (s.queue_collapsed and s.queued_runs.items.len > 1) {
            h = if (q_idx == 0) try paintQueuedSummary(f, r) else try paintQueueCollapseToggle(f, r, false);
        } else if (q_idx < s.queued_runs.items.len) {
            const run = runs[s.queued_runs.items[q_idx]];
            const cur_min = try formatLocalHHMM(c.temp(), run.CreatedAt);
            var show_clock = cur_min;
            if (q_idx > 0 and cur_min.len > 0) {
                const prev_min = try formatLocalHHMM(c.temp(), runs[s.queued_runs.items[q_idx - 1]].CreatedAt);
                if (b.same(prev_min, cur_min)) show_clock = "";
            }
            h = try paintQueuedItem(f, run, show_clock, r, q_idx);
        } else {
            h = try paintQueueCollapseToggle(f, r, true);
        }
    }

    // Older messages enter from the top with subtle optical depth settle.
    // Transform only their drawing, never measured heights or scroll offsets.
    if (i < total and s.history_arrivals.count() != 0) {
        const key = s.segments.items[i].key;
        if (s.history_arrivals.getPtr(key)) |clock| {
            if (folding_turn or c.instant_transition or c.paused()) {
                _ = s.history_arrivals.remove(key);
            } else if (r.y < c.layer.clip.bottom() and r.y + h > c.layer.clip.y and row_first_item < c.scene.items.items.len) {
                if (clock.* == null) clock.* = c.now;
                const age = c.now - clock.*.?;
                if (age < 0.22) {
                    const u: f32 = @floatCast(b.core.motion.Easing.sample(.disclosureOpen, std.math.clamp(age / 0.22, 0, 1)));
                    const op = std.math.clamp(0.28 + 0.72 * (u / 0.65), 0, 1);
                    if (c.scheduler.reduce_motion) {
                        c.scene.applyPoseAndOpacity(row_first_item, row_first_clip, 0, 0, 1, 1, 0, 0, op);
                    } else {
                        const sc: f32 = 0.980 + 0.020 * u;
                        const px = (r.x + r.w * rowFocalPivotRatio(s, entries, i, total)) * c.scale;
                        const py = (r.y + @min(@max(h, 24), 220) * 0.45) * c.scale;
                        c.scene.applyPoseAndOpacity(row_first_item, row_first_clip, 0, (u - 1) * 4.5 * c.scale, sc, sc, px, py, op);
                    }
                    s.history_moving = true;
                    c.animate();
                } else _ = s.history_arrivals.remove(key);
            }
        }
    }

    // Incoming live rows bloom into spatial focus around their natural focal side.
    if (!folding_turn) if (arrival_key) |ak| {
        if (s.arrival_times.get(ak)) |started| {
            const dt_arr = c.now - started;
            if (dt_arr < 0.24 and motionAllowed(f)) {
                const u: f32 = @floatCast(b.core.motion.Easing.sample(.disclosureOpen, std.math.clamp(dt_arr / 0.24, 0, 1)));
                const op = std.math.clamp(u / 0.58, 0, 1);
                if (c.scheduler.reduce_motion) {
                    c.scene.applyPoseAndOpacity(row_first_item, row_first_clip, 0, 0, 1, 1, 0, 0, op);
                } else {
                    const sc: f32 = 0.972 + 0.028 * u;
                    const px = (r.x + r.w * rowFocalPivotRatio(s, entries, i, total)) * c.scale;
                    const py = (r.y + @min(@max(h, 24), 220) * 0.54) * c.scale;
                    c.scene.applyPoseAndOpacity(row_first_item, row_first_clip, 0, (1 - u) * 6.0 * c.scale, sc, sc, px, py, op);
                }
                s.live_row_painted = true;
                if (!c.paused()) c.animate();
            } else if (!(s.reply_intro != null and i < total and betweenSteps(s, s.segments.items[i])) and
                (i >= total or s.segments.items[i].kind != .reasoning or dt_arr >= 0.24 or !motionAllowed(f)))
            {
                _ = s.arrival_times.remove(ak);
            }
        }
    };

    if (intro != null) return;
    const row_gap: f32 = if (i >= now_end and i < queue_end)
        (if (i + 1 < queue_end) @as(f32, 10) else @as(f32, 6))
    else
        semanticGap(f, s, i, total);
    const content_h = snapHeight(c.scale, h + row_gap);
    const rk = rowKeyFor(f, s, failed_run, has_recovery, index, total, approval_end, async_end, recovery_end, now_end, queue_end);
    try s.row_heights.put(f.s.allocator, rk, content_h);
    if (folding_turn) {
        // The virtual list already owns the reveal edge. Keep glyphs at
        // their final baselines and fade once for the entire group.
        const op = @min(1, turn_fold_p * 2);
        if (op < 1) c.scene.applyPoseAndOpacity(row_first_item, row_first_clip, 0, 0, 1, 1, 0, 0, op);
        h = row_rect.h;
    } else {
        h = content_h + top_pad;
    }
    if (@abs(row_rect.h - h) > 0.1 or anchor != 0) {
        s.paint_offset += h - row_rect.h - anchor;
        try s.measurements.append(f.s.allocator, .{ .index = index, .height = h, .anchor = anchor });
    }
}

pub fn installerHeight(f: *const b.Frame) f32 {
    if (f.s.machines.host != null) return 0;
    for (f.s.runtimes) |rt| if (rt.Available) return 0;
    return 144;
}

fn nebulaPalette(p: b.ui.theme.Palette) bool {
    return switch (p.preset) {
        .spring_missive, .nebula, .graphite, .velvet_eclipse, .glacier_violet, .wonder_horizon, .aurora_slate => true,
    };
}

fn installAgents(f: *b.Frame, card: b.R) !void {
    const c = f.c;
    const p = c.palette;
    try c.border(card, 12, p.surface_raised, p.border, 1);
    const inner = card.inset(.symmetric(16, 14));
    try c.icon(.download, rect(inner.x, inner.y + 4.5, 15, 15), p.accent);
    const settings = f.s.tr("Settings", "设置");
    const sw = 39 + try b.textWidth(c, settings, 12.5, .medium);
    if ((try w.button(c, b.id("welcome.settings"), rect(inner.right() - sw, inner.y, sw, 24), .{ .label = settings, .variant = .ghost, .leading = .settings })).clicked) try f.emit(.open_settings);
    try c.labelWeight(rect(inner.x + 23, inner.y, @max(0, inner.w - 31 - sw), 24), f.s.tr("Install an Agent CLI directly inside Kephal", "无需手动下载，可直接在应用内一键安装 Agent CLI"), 13, .medium, p.text, false);
    const registered = [_][]const u8{ "codex", "claude", "agy", "pi", "dim" };
    const tile_w = @max(1, (inner.w - 8 * b.num(registered.len - 1)) / b.num(registered.len));
    for (registered, 0..) |id, i| {
        const tile = rect(inner.x + b.num(i) * (tile_w + 8), inner.y + 34, tile_w, inner.h - 34);
        const hit = try c.control(b.keyId(b.id("welcome.install"), id), tile, f.store.connected);
        try c.border(tile, 10, if (hit.hovered) p.surface_hover else p.surface, if (hit.hovered) p.accent else p.border_subtle, 1);
        try c.agentTile(id, rect(tile.x + (tile.w - 26) / 2, tile.y + 10, 26, 26), false);
        try c.labelWeight(rect(tile.x + 3, tile.y + 42, tile.w - 6, 15), @import("model_catalog.zig").runtimeName(id), 12.5, .semibold, p.text, true);
        const action = f.s.tr("Install now", "立即安装");
        const aw = @min(@max(0, tile.w - 6), 15 + try b.textWidth(c, action, 11, b.weight(580)));
        const ax = tile.x + (tile.w - aw) / 2;
        try c.icon(.download, rect(ax, tile.y + 61.5, 11, 11), p.accent);
        try c.labelWeight(rect(ax + 15, tile.y + 60, @max(0, aw - 15), 14), action, 11, b.weight(580), p.accent, false);
        if (hit.clicked) try f.emit(.{ .install_runtime = id });
    }
}

pub fn paintOpenProject(f: *b.Frame, pane: b.R) !void {
    const c = f.c;
    const p = c.palette;
    const cx = pane.x + pane.w / 2;
    const width = @min(440, @max(1, pane.w - 56));
    const body = f.s.tr("Choose a local folder or Git repository to start working.", "选择本地文件夹或 Git 仓库即可开始工作。");
    var lines = try c.text.layoutLines(c.temp(), body, .{ .px = 13.5 * c.scale }, width * c.scale, .word, false);
    defer lines.deinit();
    const line_h: f32 = 13.5 * 1.55;
    const body_h = b.num(lines.lines.items.len) * line_h;
    const label = f.s.tr("Open project", "打开项目");
    const button_w = @min(width, 48.5 + try b.textWidth(c, label, 13, .medium));
    const term_label = f.s.tr("Open terminal", "打开终端");
    const term_w = @min(width, 48.5 + try b.textWidth(c, term_label, 13, .medium));
    const gap: f32 = w.ControlMetrics.glass_gap;
    const side_by_side = button_w + gap + term_w <= width;
    const btn_block_h: f32 = if (side_by_side) 36 else 36 + gap + 36;
    var y = pane.y + (pane.h - (44 + 14 + 28 + 14 + body_h + 22 + btn_block_h)) / 2;
    try c.kephalMark(rect(cx - 44, y, 88, 44));
    y += 58;
    try c.labelWeight(rect(cx - width / 2, y, width, 28), f.s.tr("Open a local project", "打开本地项目"), 22, b.weight(650), p.text, true);
    y += 42;
    for (lines.lines.items) |ln| {
        try c.label(rect(cx - width / 2, y, width, line_h), body[ln.from..ln.to], 13.5, p.text_muted, true);
        y += line_h;
    }
    const total_w = button_w + gap + term_w;
    const button = if (side_by_side)
        rect(cx - total_w / 2, y + 22, button_w, 36)
    else
        rect(cx - button_w / 2, y + 22, button_w, 36);
    const term_btn = if (side_by_side)
        rect(button.right() + gap, y + 22, term_w, 36)
    else
        rect(cx - term_w / 2, button.bottom() + gap, term_w, 36);

    const hit = try c.control(b.id("empty.primary"), button, f.store.connected);
    {
        const press = try w.ButtonPress.begin(c, b.id("empty.primary"), hit);
        defer press.apply(c, button);
        if (f.store.connected) press.trackPointer(c, button);
        try b.ui.glass.paintLiquidButtonEx(
            c,
            button,
            w.ControlMetrics.radius(button.h),
            .accent,
            hit.hovered,
            hit.pressed,
            hit.focused,
            !f.store.connected,
            press.hover,
            press.lean(c, button),
            std.math.clamp(press.amount, 0, 1),
            press.light,
        );
        const ink = b.ui.glass.buttonInk(p, .accent, !f.store.connected);
        try c.icon(.plus, rect(button.x + 14, button.y + (button.h - 14.5) * 0.5, 14.5, 14.5), ink);
        try c.labelWeight(rect(button.x + 34.5, button.y, @max(0, button.w - 48.5), button.h), label, 13, .medium, ink, false);
    }
    if (hit.clicked) try f.emit(.open_project_picker);

    const thit = try c.control(b.id("empty.terminal"), term_btn, true);
    {
        const press = try w.ButtonPress.begin(c, b.id("empty.terminal"), thit);
        defer press.apply(c, term_btn);
        press.trackPointer(c, term_btn);
        try b.ui.glass.paintLiquidButtonEx(
            c,
            term_btn,
            w.ControlMetrics.radius(term_btn.h),
            .glass,
            thit.hovered,
            thit.pressed,
            thit.focused,
            false,
            press.hover,
            press.lean(c, term_btn),
            std.math.clamp(press.amount, 0, 1),
            press.light,
        );
        try c.icon(.terminal, rect(term_btn.x + 14, term_btn.y + (term_btn.h - 14.5) * 0.5, 14.5, 14.5), if (thit.hovered) p.text else p.icon_muted);
        try c.labelWeight(rect(term_btn.x + 34.5, term_btn.y, @max(0, term_btn.w - 48.5), term_btn.h), term_label, 13, .medium, p.text, false);
    }
    if (thit.clicked) try f.emit(.{ .set_surface = .cli });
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

    // "Switch project ⌄" sculpted Liquid Glass pill
    const sw_lbl = f.s.tr("Switch project", "切换项目");
    const sw_tw = try b.textWidth(c, sw_lbl, 12.5, .medium);
    const sw_pad: f32 = 11;
    const sw_icon: f32 = 13.5;
    const sw_gap_l: f32 = 5.5;
    const sw_gap_r: f32 = 4.5;
    const sw_chev: f32 = 11.5;
    const sw_w = @min(col_w * 0.65, sw_pad * 2 + sw_icon + sw_gap_l + sw_tw + sw_gap_r + sw_chev);
    const proj_r = rect(cx - sw_w / 2, y, sw_w, 30);
    const p_hit = try c.control(b.id("welcome.project"), proj_r, true);
    {
        const press = try w.ButtonPress.begin(c, b.id("welcome.project"), p_hit);
        defer press.apply(c, proj_r);
        press.trackPointer(c, proj_r);
        try b.ui.glass.paintSelectPill(c, proj_r, p_hit.hovered, false, p_hit.focused, false, press.lean(c, proj_r), std.math.clamp(press.amount, 0, 1), press.light);
        const avail_tw = @max(0, proj_r.w - (sw_pad * 2 + sw_icon + sw_gap_l + sw_gap_r + sw_chev));
        const shown_tw = @min(avail_tw, sw_tw);
        const content_w = sw_icon + sw_gap_l + shown_tw + sw_gap_r + sw_chev;
        const start_x = proj_r.x + (proj_r.w - content_w) * 0.5;
        try c.icon(.folder_git, rect(start_x, proj_r.y + (proj_r.h - sw_icon) * 0.5, sw_icon, sw_icon), b.ui.glass.buttonInk(p, .subtle, false));
        try c.labelWeight(rect(start_x + sw_icon + sw_gap_l, proj_r.y, @min(avail_tw + 1, shown_tw + 1), proj_r.h), sw_lbl, 12.5, .medium, p.text, false);
        try c.icon(.chevron_down, rect(start_x + sw_icon + sw_gap_l + shown_tw + sw_gap_r, proj_r.y + (proj_r.h - sw_chev) * 0.5, sw_chev, sw_chev), b.ui.theme.withAlpha(p.text, 0.56));
    }
    if (f.s.machines.host != null) {
        try b.remote.projectMenu(f, proj_r, p_hit.clicked);
    } else if (p_hit.clicked) try f.emit(.open_project_picker);
    y += 38;

    if (installerHeight(f) > 0) {
        try installAgents(f, rect(cx - col_w / 2, y, col_w, 144));
        y += 144;
    }
    return y;
}

const Starter = struct { title: []const u8, description: []const u8, prompt: []const u8, icon: w.IconId };

fn starters(f: *const b.Frame, existing: bool) [3]Starter {
    const tr = f.s;
    if (existing) {
        const prompts = [_][]const u8{
            tr.tr("Inspect this repository structure, build setup, and key entry points, then summarize how it works.", "梳理当前仓库的目录结构、构建方式和核心入口，并总结整体架构。"),
            tr.tr("Inspect the current git status and recent commits, and highlight anything that needs attention.", "检查当前 Git 状态与近期提交，指出值得关注的改动或潜在问题。"),
            tr.tr("Run the test suite, report any failures with root causes, and propose minimal fixes.", "运行项目测试套件，定位失败原因并给出最小化修复方案。"),
        };
        return .{
            .{ .title = tr.tr("Map the repository", "梳理项目结构"), .description = prompts[0], .prompt = prompts[0], .icon = .layers },
            .{ .title = tr.tr("Review local changes", "检查代码变更"), .description = prompts[1], .prompt = prompts[1], .icon = .file_diff },
            .{ .title = tr.tr("Run tests & fix issues", "运行测试并排查"), .description = prompts[2], .prompt = prompts[2], .icon = .terminal },
        };
    }
    return .{
        .{ .title = tr.tr("Map the repository", "梳理项目结构"), .description = tr.tr("Explore key packages, build setup, and main entry points.", "快速了解核心模块、构建配置与主入口文件。"), .prompt = tr.tr("Explore this repository and summarize its structure, build steps, and entry points.", "梳理当前仓库的目录结构、构建方式和核心入口，并总结整体架构。"), .icon = .folder_tree },
        .{ .title = tr.tr("Inspect recent changes", "检查代码变更"), .description = tr.tr("Check git status and recent commits for risks or follow-ups.", "查看 Git 状态与近期提交，排查潜在风险或遗留问题。"), .prompt = tr.tr("Check git status and recent commits, and highlight anything that needs attention.", "检查当前 Git 状态与近期提交，指出值得关注的改动或潜在问题。"), .icon = .git_compare },
        .{ .title = tr.tr("Run tests and diagnose", "运行测试并排查"), .description = tr.tr("Run the test suite, locate failures, and propose minimal fixes.", "执行测试套件、定位失败根因并提出最小修复方案。"), .prompt = tr.tr("Run the project test suite, explain any failures, and suggest minimal fixes.", "运行项目测试套件，定位失败原因并给出最小化修复方案。"), .icon = .flask_conical },
    };
}

fn starterCards(f: *b.Frame, area: b.R, existing: bool, draw: bool, stagger_age: ?f64) !f32 {
    const c = f.c;
    const p = c.palette;
    const items = starters(f, existing);
    const cols: usize = if (existing) @min(3, @max(1, @as(usize, @intFromFloat(@max(@as(f32, 1), @floor((area.w + 10) / 198)))))) else 3;
    const width = if (existing) @min(area.w, 188) else @max(1, (area.w - 20) / 3);
    var height: f32 = 0;
    var i: usize = 0;
    while (i < items.len) {
        const row_len = @min(cols, items.len - i);
        var layouts: [3]b.ui.text.Layout = undefined;
        var ready: usize = 0;
        defer for (layouts[0..ready]) |*line| line.deinit();
        var row_h: f32 = 0;
        for (items[i..][0..row_len], 0..) |item, j| {
            var line = try c.text.layoutLines(c.temp(), item.description, .{ .px = 11.5 * c.scale }, @max(1, width - 26) * c.scale, .word, false);
            line.line_height = 11.5 * 1.45 * c.scale;
            line.lines.items.len = @min(3, line.lines.items.len);
            row_h = @max(row_h, 24 + 23 + 7 + b.num(line.lines.items.len) * 11.5 * 1.45);
            layouts[j] = line;
            ready += 1;
        }
        if (draw) for (items[i..][0..row_len], 0..) |item, j| {
            const left = area.x + (area.w - (width + 10) * b.num(row_len) + 10) / 2;
            const card = rect(left + b.num(j) * (width + 10), area.y + height, width, row_h);
            const card_first = c.scene.items.items.len;
            const card_clips = c.scene.clips.items.len;
            const hit = try c.control(w.childId(b.id("starter"), i + j), card, true);
            try b.ui.glass.paintLiquidButton(c, card, 12, .glass, hit.hovered, hit.pressed, hit.focused, false, 0, 0, .{});
            const badge = rect(card.x + 13, card.y + 12, 23, 23);
            try c.box(badge, 6, p.accent_surface);
            try c.icon(item.icon, badge.inset(.all(5)), p.accent);
            try c.labelWeight(rect(badge.right() + 8, badge.y, @max(0, width - 57), 23), item.title, 12.5, .medium, p.text, false);
            try layouts[j].emitGlyphs(c.scene, (card.x + 13) * c.scale, (badge.bottom() + 7) * c.scale, p.text_muted);
            if (stagger_age) |age| {
                const delay = 0.036 + @as(f64, @floatFromInt(i + j)) * 0.036;
                const cu: f32 = @floatCast(b.core.motion.Easing.sample(.disclosureOpen, std.math.clamp((age - delay) / 0.23, 0.0, 1.0)));
                if (cu < 0.999) {
                    const op = std.math.clamp(cu / 0.58, 0.0, 1.0);
                    const sc: f32 = 0.935 + 0.065 * cu;
                    c.scene.applyPoseAndOpacity(
                        card_first,
                        card_clips,
                        0,
                        (1 - cu) * 8.0 * c.scale,
                        sc,
                        sc,
                        (card.x + card.w * 0.5) * c.scale,
                        (card.y + card.h * 0.55) * c.scale,
                        op,
                    );
                }
            }
            if (hit.clicked) {
                const e = &f.s.compose.draft().editor;
                try e.setText(item.prompt);
                e.moveDocEnd(false);
                _ = c.layout.setFocus(b.id("composer.editor"));
                c.requestFrame();
            }
        };
        height += row_h;
        i += row_len;
        if (i < items.len) height += 10;
    }
    return height;
}

fn welcomeNewSession(f: *b.Frame, pane: b.R) !void {
    const c = f.c;
    const dock = b.composer.restBounds(f, pane);
    const cx = dock.x + dock.w / 2;
    const col_w = dock.w;
    const hero_top = b.composer.newSessionHeroTopHeight(f);
    const start_y = @max(pane.y + 8, dock.y - hero_top);

    const hero_first_item = c.scene.items.items.len;
    const hero_first_clip = c.scene.clips.items.len;
    _ = try paintHeroHeader(f, pane, cx, col_w, start_y);
    if (f.s.compose.dock_transition) |tr| if (tr.to_new_session) {
        const age = c.now - tr.start;
        if (tr.project_only) {
            const u: f32 = @floatCast(b.core.motion.Easing.sample(.disclosureOpen, std.math.clamp(age / 0.22, 0.0, 1.0)));
            const sc: f32 = 0.972 + 0.028 * u;
            const op = std.math.clamp(0.16 + (u / 0.60) * 0.84, 0.0, 1.0);
            c.scene.applyPoseAndOpacity(
                hero_first_item,
                hero_first_clip,
                0,
                (1 - u) * 5.0 * c.scale,
                sc,
                sc,
                cx * c.scale,
                (start_y + hero_top * 0.45) * c.scale,
                op,
            );
        } else {
            const hu: f32 = @floatCast(b.core.motion.Easing.sample(.disclosureOpen, std.math.clamp(age / 0.26, 0.0, 1.0)));
            const sc: f32 = 0.945 + 0.055 * hu;
            const op = std.math.clamp(hu / 0.58, 0.0, 1.0);
            c.scene.applyPoseAndOpacity(
                hero_first_item,
                hero_first_clip,
                0,
                (1 - hu) * 8.0 * c.scale,
                sc,
                sc,
                cx * c.scale,
                (start_y + hero_top * 0.45) * c.scale,
                op,
            );
        }
    };

    // The workspace row is inside the dock.
    const starter_y = dock.bottom() + 18;
    if (installerHeight(f) == 0 and nebulaPalette(f.c.palette)) {
        const stagger_age: ?f64 = if (f.s.compose.dock_transition) |tr|
            (if (tr.to_new_session and !tr.project_only) c.now - tr.start else null)
        else
            null;
        _ = try starterCards(f, rect(cx - col_w / 2, starter_y, col_w, 0), false, true, stagger_age);
    }
}

const WelcomeTag = struct {
    label: []const u8,
    icon: ?w.IconId = null,
    kind: enum { branch, model, effort, permission, worktree },
    ink: w.Color,
    border: w.Color,
    fill: w.Color,
    px: f32 = 11.5,
    weight: w.FontWeight,
    height: f32 = 24,
    radius: f32 = 12,
    padding: f32 = 9,
    gap: f32 = 5,
    glyph: f32 = 12.5,
};
fn welcomeTags(f: *b.Frame, area: b.R, draw: bool) !f32 {
    const c = f.c;
    const p = c.palette;
    const t = f.thread;
    const model = b.composer.selection(f);
    var tags: std.ArrayList(WelcomeTag) = .empty;
    const branch = f.branchHead().name;
    try tags.append(c.temp(), .{ .label = b.fallback(branch, f.s.tr("Local folder", "本地文件夹")), .icon = if (branch.len > 0) .git_branch else .folder, .kind = .branch, .ink = p.text_muted, .fill = p.surface, .border = p.border_subtle, .weight = .regular, .px = 11.5, .glyph = 12 });
    const catalog = try @import("model_catalog.zig").Catalog.init(f, model, false);
    const catalog_row = catalog.find(model);
    const model_label = if (catalog_row) |m| b.fallback(m.label, m.choice.model) else model.model;
    try tags.append(c.temp(), .{ .label = b.fallback(model_label, @import("model_catalog.zig").runtimeName(model.runtime)), .kind = .model, .ink = p.text, .border = p.border_subtle, .fill = p.surface, .weight = b.weight(520) });
    if (!b.same(t.Role, "reviewer")) {
        const effort = if (catalog_row) |m| try b.composer.rowEffort(f, m) else b.fallback(t.Effort, f.project.DefaultEffort);
        if (!@import("model_catalog.zig").isDefault(effort)) {
            const persistent = b.same(effort, "persistent");
            const highlighted = persistent or b.same(effort, "ultra");
            const accent = if (persistent) b.ui.effort_slider.persistentInk(p) else b.ui.theme.hex(if (p.dark) 0xF472B6 else 0xBE185D);
            try tags.append(c.temp(), .{ .kind = .effort, .label = @import("model_catalog.zig").effortLabel(f.s, effort), .icon = if (persistent) .infinity else .brain, .ink = if (highlighted) accent else p.text, .border = if (highlighted) b.ui.theme.withAlpha(accent, 0.4) else p.border, .fill = if (highlighted) b.ui.theme.withAlpha(accent, 0.14) else p.surface, .px = 11, .weight = b.weight(580), .glyph = 12.5 });
        }
        const perm = b.composer.findPermissionMode(b.composer.activePermissionMode(f));
        const auto = b.same(perm.id, "auto") or b.same(perm.id, "auto-accept-edits");
        try tags.append(c.temp(), .{ .kind = .permission, .label = f.s.tr(perm.en, perm.zh), .icon = if (b.same(perm.id, "full-access")) .shield_off else perm.icon, .ink = if (auto) p.accent else p.text_muted, .border = if (auto) b.ui.theme.withAlpha(p.accent, 0.32) else p.border_subtle, .fill = if (auto) p.accent_surface else p.surface, .px = 11, .weight = b.weight(550), .glyph = 12 });
    }
    if (t.Worktree.len > 0) try tags.append(c.temp(), .{ .label = t.Worktree, .kind = .worktree, .ink = p.text_subtle, .border = p.border_subtle, .fill = p.surface, .weight = .regular, .px = 11, .gap = 4, .glyph = 22 });
    var widths: [5]f32 = undefined;
    for (tags.items, 0..) |tag, j| {
        var text = try c.text.shapeSingleLine(tag.label, .{ .px = tag.px * c.scale, .weight = tag.weight, .mono = tag.kind == .worktree });
        defer text.deinit();
        const right_pad = if (tag.kind == .worktree) @as(f32, 5) else tag.padding;
        widths[j] = @min(area.w, tag.padding + right_pad + tag.gap + tag.glyph + @min(if (tag.kind == .worktree) @as(f32, 210) else area.w, @ceil(text.width / c.scale)));
    }
    var i: usize = 0;
    var y = area.y;
    while (i < tags.items.len) {
        var end = i + 1;
        var total = widths[i];
        while (end < tags.items.len and total + 7 + widths[end] <= area.w) : (end += 1) total += 7 + widths[end];
        var x = area.x + (area.w - total) / 2;
        if (draw) for (tags.items[i..end], i..) |tag, j| {
            const box = rect(x, y + (24 - tag.height) / 2, widths[j], tag.height);
            try c.border(box, tag.radius, tag.fill, tag.border, 1);
            if (tag.kind == .worktree) {
                const button = rect(box.right() - 5 - tag.glyph, y + 1, tag.glyph, tag.glyph);
                try c.labelStyled(rect(x + tag.padding, box.y, @max(0, button.x - tag.gap - x - tag.padding), box.h), tag.label, .{ .mono = true, .px = tag.px, .color = tag.ink });
                if ((try w.iconButton(c, b.id("welcome-copy-wt"), button, .copy, .{})).clicked) try f.emit(.{ .copy_text = t.Worktree });
            } else {
                const glyph = rect(x + tag.padding, box.y + (box.h - tag.glyph) / 2, tag.glyph, tag.glyph);
                if (tag.kind == .model) try c.modelBrand(model.runtime, model.model, glyph, null) else try c.icon(tag.icon.?, glyph, tag.ink);
                const tx = glyph.right() + tag.gap;
                try c.labelWeight(rect(tx, box.y, @max(0, box.right() - tx - tag.padding), box.h), tag.label, tag.px, tag.weight, tag.ink, false);
            }
            x += widths[j] + 7;
        };
        i = end;
        y += 24;
        if (i < tags.items.len) y += 7;
    }
    return y - area.y;
}
fn welcome(f: *b.Frame, r: b.R) !void {
    const c = f.c;
    const p = c.palette;
    const width = @min(600, @max(1, r.w - 44));
    const cx = r.x + r.w / 2;
    var area = rect(cx - width / 2, 0, width, 0);
    const tags_h = try welcomeTags(f, area, false);
    const has_cards = f.thread.TaskID.len == 0;
    const height = 56 + 16 + 30 + 6 + 18 + 16 + tags_h + (if (has_cards) 22 + try starterCards(f, area, true, false, null) else 0);
    const y = r.y + 24 + @max(0, r.h - 44 - height) / 2;
    const badge = rect(cx - 61, y + 9, 38, 38);
    try b.cli_stage.projectBadge(c, badge, f.project);
    try c.box(rect(badge.right() + 12, y + 26, 4, 4), 2, p.border_strong);
    const orb = rect(badge.right() + 28, y, 56, 56);
    const colors = b.ui.kubai_motion.resolveThemeColors(p, .idle);
    const hover = orb.contains(c.pointer) and c.layout.focus_trap == null;
    const q = c.pixels(orb);
    const radius = orb.w * 0.27;
    try c.scene.shadow(.{ q[0], q[1] + @as(f32, if (hover) 8 else 4) * c.scale, q[2], q[3] }, radius * c.scale, b.ui.theme.withAlpha(if (hover) colors.primary else p.shadow, if (hover) 0.16 else 0.55), @as(f32, if (hover) 11 else 7) * c.scale, q, false);
    try c.border(orb, radius, if (p.dark) p.panel_opaque else p.surface_raised, if (hover) b.ui.theme.withAlpha(colors.primary, 0.55) else if (p.dark) b.ui.theme.withAlpha(p.border_strong, 0.70) else p.border, 1);
    try c.scene.gradient(q, radius * c.scale, false, .{ q[0], q[1], q[0] + q[2], q[1] + q[3] }, &.{ .{ .at = 0, .color = b.ui.theme.withAlpha(colors.primary, 0.10) }, .{ .at = 1, .color = b.ui.theme.withAlpha(colors.secondary, 0.06) } });
    const model = b.composer.selection(f);
    const scale = 1 + 0.06 * try c.tween(b.id("welcome.hero.scale"), if (hover and !c.scheduler.reduce_motion) 1 else 0, 0.14, .easeOut);
    try c.modelBrand(model.runtime, model.model, orb.inset(.all((56 - 28 * scale) / 2)), colors.primary);
    try c.labelWeight(rect(area.x, y + 72, width, 30), f.s.tr("What are we working on?", "开始处理这个项目"), 24, b.weight(650), p.text, true);
    try c.label(rect(area.x, y + 108, width, 18), f.s.tr("Describe the change and how to verify it.", "描述要做的修改，以及如何验证。"), 13.5, p.text_muted, true);
    area.y = y + 142;
    _ = try welcomeTags(f, area, true);
    if (has_cards) {
        area.y += tags_h + 22;
        _ = try starterCards(f, area, true, true, null);
    }
}

const Anchor = struct {
    index: usize,
    offset: f64,
    pending_scroll: f64,

    // The list clamps on each height mutation. While a long reply moves to
    // a new slot its old slot may briefly contain a zero-height child.
    // Restore the viewport against the finished layout, before input and paint.
    fn restore(anchor: Anchor, list: *b.core.virtual_list.VirtualList) void {
        const limit = list.maxScroll();
        const desired = list.rowOffset(anchor.index) - anchor.offset;
        list.scroll_y = std.math.clamp(desired, 0, limit);
        list.target_y = std.math.clamp(desired + anchor.pending_scroll, 0, limit);
    }
};

fn threadKey(f: *const b.Frame) u64 {
    return b.keyId(b.id("chat.thread"), f.store.active_thread);
}

/// Snap both the selection frame and the first frame after a cache miss.
/// Creating a thread by sending its first message keeps the bubble launch.
pub fn snapSession(f: *const b.Frame) bool {
    if (f.s.mode != .chat or f.s.surface.usesSessions() or
        (f.project.ID.len == 0 and b.composer.isNewSessionCanvas(f))) return false;
    const s = &f.s.timeline;
    const previous = s.thread orelse return false;
    const changed = previous != threadKey(f);
    if (!changed and (s.loading_since == null or f.store.timeline_pending)) return false;
    if (s.launch) |launch| {
        if (launch.thread == null and launch.project == b.keyId(0, f.project.ID) and f.c.now - launch.submitted <= 1.5 and
            (!changed or previous == b.keyId(b.id("chat.thread"), ""))) return false;
    }
    return true;
}

pub fn prepare(f: *b.Frame) !?Anchor {
    const s = &f.s.timeline;
    const compose = &f.s.compose;
    const composer_has_escape = compose.picker_open or compose.effort_open or compose.perm_open or compose.tier_open or compose.orch_open or compose.worktree_open or (f.c.layout.focused == b.id("composer.editor") and (compose.draft().editor.composition() != null or (compose.trigger_key != null and compose.hidden_trigger != compose.trigger_key)));
    if (f.run != null and !s.dock_expanded and !s.queue_edit.isActive() and !s.queue_drag.active and f.c.layout.focus_trap == null and !composer_has_escape and !f.s.lightbox.open and !f.s.quota_open and !f.s.side.menu and !f.s.chrome.branch_open and f.c.layout.focused != b.id("side.search") and f.c.layout.focused != b.id("subagent.side.input")) {
        for (f.c.events.items) |event| {
            if (event.input == .key and event.input.key.code == .escape) {
                try f.emit(.{ .cancel_run = .{ .RunID = f.run.?.ID } });
                break;
            }
        }
    }
    const key = threadKey(f);
    if (!f.store.timeline_pending and !f.store.has_older) s.loading_since = null;
    if (s.thread != key) {
        // Discard a previous send even if this page has no bubbles to paint.
        if (s.launch != null and snapSession(f)) s.launch = null;
        s.loading_since = null;
        s.resetHistoryRows(f.s.allocator);
        s.painted_scroll_y = null;
        s.scroll_cache_origin = 0;
        s.list.setStickToBottom(true);
        s.thread = key;
        s.tail_at = -10;
        s.reply_intro = null;
        s.reply_wrap = null;
        s.reply_finish = null;
        s.clearStreams(f.s.allocator);
        s.known_seeded = false;
        s.bootstrap_seen = false;
        s.read_cards.clear();
        s.content_version +%= 1;
        s.live_turn_key = null;
        s.layout_sig = 0;
        s.revision = null;
        s.first_seq = null;
        s.measured_tail = @splat(null);
        s.history_slot = false;
        s.top_pad = 0;
        s.ask.deinit();
        s.ask = .init(f.s.allocator);
        var doc_it = s.docs.valueIterator();
        while (doc_it.next()) |d| d.deinit();
        s.docs.clearAndFree(f.s.allocator);
        s.doc_bytes = 0;
        s.clearToolCache(f.s.allocator);
        s.markdown.clearFragments(f.s.allocator);
        s.markdown.source_blocks.clearRetainingCapacity();
        s.annotations.clear(f.s.allocator);
        s.navigator.scroll = null;
        s.navigator.pending_jump_seq = 0;
        s.navigator.resetPointer();
        s.dock_expanded = false;
        s.clearDiffLists();
        s.dock_drag = null;
        s.async_asks.clearRetainingCapacity();
        s.ask.clearTransient();
        s.ask_dock_scroll = 0;
        s.ask_dock_rect = .{};
        s.ask_dock_max_h = 0;
        s.queued_runs.clearRetainingCapacity();
        s.queued_revision = null;
        s.queue_collapsed = false;
        s.queue_edit.cancel(f.s.allocator);
        s.queue_drag.reset();
        s.queue_drag.pending_dirty = null;
    }
    if (!s.history_slot and showHistoryRetry(f)) {
        try s.prependRows(1);
        s.history_slot = true;
    }
    var history_anchor: ?Anchor = null;
    const active_key = if (f.run) |run| turnKey(f.store.active_thread, run.ID) else null;
    const compacting = active_key != null and !f.s.bot_active and (try b.computeSessionTelemetry(f)).compacting;
    // Re-arm only from a visible reply in this frame. Loading a conversation,
    // background runs and a later tool step must not replay an old footer.
    if (s.reply_finish != null and (active_key != null or !motionAllowed(f))) s.reply_finish = null;
    if (s.run_key != active_key) {
        // The run owns the status animation. Replacing its standalone line
        // with a tool header or reply footer must not replay the entrance.
        s.tail_at = if (s.known_seeded and s.list.following_bottom and motionAllowed(f) and !f.c.scheduler.reduce_motion) f.c.now else -10;
        s.header_start = f.c.now;
        s.observed_start = f.c.now;
        if (f.run) |run| if (timestamp(b.fallback(run.StartedAt, run.CreatedAt))) |us| {
            if (f.s.now_unix > 0) s.observed_start -= @floatFromInt(@max(0, f.s.now_unix - @divTrunc(us, 1000000)));
        };
        s.run_key = active_key;
        s.revision = null;
    }
    try drainDeferredFolds(f);
    stepTurnFolds(f);
    if (s.tool_arrivals.count() != 0) {
        const snap = f.c.scheduler.reduce_motion or !motionAllowed(f);
        var i = s.tool_arrivals.count();
        while (i > 0) {
            i -= 1;
            if (snap or s.tool_arrivals.values()[i].finished(f.c.now)) s.tool_arrivals.swapRemoveAt(i);
        }
    }
    if (s.tool_flips.count() != 0) {
        const snap = f.c.scheduler.reduce_motion or !motionAllowed(f);
        var i = s.tool_flips.count();
        while (i > 0) {
            i -= 1;
            if (snap or s.tool_flips.values()[i].finished(f.c.now)) s.tool_flips.swapRemoveAt(i);
        }
    }
    if (s.arrival_times.count() != 0) {
        if (!canAnimate(f, .stream)) {
            s.arrival_times.clearRetainingCapacity();
        } else {
            // Prune offscreen entries whose arrival animation & stream-pace window expired,
            // so unvisited offscreen messages never permanently disable GPU scroll_blit.
            var it = s.arrival_times.iterator();
            while (it.next()) |kv| {
                if (f.c.now - kv.value_ptr.* >= 1.5) s.arrival_times.removeByPtr(kv.key_ptr);
            }
        }
    }
    if (s.revision != f.store.dirty_chat or s.compacting != compacting) {
        s.compacting = compacting;
        s.approvals.clearRetainingCapacity();
        const all_approvals = f.snap.Approvals orelse &.{};
        for (all_approvals, 0..) |a, i| {
            if (!b.same(a.ThreadID, f.store.active_thread) or !(a.State.len == 0 or b.same(a.State, "pending"))) continue;
            try s.approvals.append(f.s.allocator, i);
        }
        s.async_asks.clearRetainingCapacity();
        const entries = f.store.timeline;
        const streaming_tail = s.revision != null and s.revision == f.store.tail_delta_from and entries.len > 0 and
            tools.oneOf(entries[entries.len - 1].Kind, &.{ "assistant", "reasoning", "tool" });
        if (!streaming_tail) try ask_card.indexReplies(&s.ask_replies, f.s.allocator, f.c.temp(), entries, null);
        var ei = if (f.s.machines.host == null) f.store.timeline.len else 0;
        while (ei > 0) {
            ei -= 1;
            const e = f.store.timeline[ei];
            if (s.ask_replies.contains(ei) or e.AskReply != null) continue;
            if (inputEntry(e)) break;
            if (!ask_card.isAsyncUserInputEvent(e)) continue;
            if (s.dismissed_async_asks.contains(asyncDismissKey(f.store.active_thread, e))) continue;
            if ((try ask_card.parseAsyncQuestions(f.c.temp(), e)).len == 0) continue;
            const ev_item_id = try ask_card.asyncItemId(f.c.temp(), e.Text);
            var dup_approval = false;
            if (ev_item_id.len > 0) {
                for (s.approvals.items) |ai| {
                    const ap = all_approvals[ai];
                    if (b.same(ap.Method, "item/tool/requestUserInput") and b.same(try ask_card.asyncItemId(f.c.temp(), ap.Summary), ev_item_id)) {
                        dup_approval = true;
                        break;
                    }
                }
            }
            if (dup_approval) continue;
            try s.async_asks.append(f.s.allocator, ei);
        }
        std.mem.reverse(usize, s.async_asks.items);
        s.ask.retainPendingAll(all_approvals, s.approvals.items, f.store.timeline, s.async_asks.items);
        const anchor = @max(@as(usize, @intFromBool(s.history_slot)), s.list.visibleRange(s.list.viewport_h, 0).first);
        const offset = s.list.rowOffset(anchor) - s.list.scroll_y;
        const old_len = s.segments.items.len;
        const slot: usize = @intFromBool(s.history_slot);
        const anchor_key: ?u64 = if (anchor - slot < old_len) s.segments.items[anchor - slot].key else null;
        const prepended = try segments(f);
        if (s.reply_finish) |finish| {
            const tail = s.segments.getLastOrNull();
            if (tail == null or tail.?.key != finish.key or tail.?.kind != .entry or
                failedRunFor(f) != null or isCancelledState(f.store.timeline[tail.?.start].Status))
                s.reply_finish = null;
        }
        try b.chat_navigator.extractMarkers(f);
        if (!s.list.following_bottom) {
            const next = if (prepended != 0) anchor + prepended else movedAnchor(s, anchor, anchor_key, old_len);
            if (next) |index| history_anchor = .{ .index = index, .offset = offset, .pending_scroll = s.list.target_y - s.list.scroll_y };
        }
        s.revision = f.store.dirty_chat;
    }
    // If the first live daemon snapshot matched the cold-start bootstrap cache byte-for-byte,
    // `dirty_chat` did not change; still finalize `known_seeded` so future live turns animate.
    if (!s.known_seeded and !f.store.bootstrap_hydrated and !f.store.timeline_pending and
        (f.store.timeline.len != 0 or (f.store.snapshot != null and f.store.snapshot.?.value.Timeline != null) or f.store.timeline_cutoff != 0))
    {
        s.known_seeded = true;
        if (s.bootstrap_seen) {
            s.bootstrap_seen = false;
            s.clearStreams(f.s.allocator);
            s.arrival_times.clearRetainingCapacity();
            s.reply_intro = null;
            s.reply_wrap = null;
            s.reply_finish = null;
        }
    }
    if (s.queued_revision != f.store.dirty_any) {
        if (s.queue_drag.pending_dirty) |pd| {
            if (pd != f.store.dirty_any) s.queue_drag.pending_dirty = null;
        }
        if (s.queue_drag.pending_dirty == null) {
            s.queued_runs.clearRetainingCapacity();
            var edit_still_queued = false;
            // Daemon snapshots return Runs in `ORDER BY ordinal DESC` (newest first for
            // history). Iterate in reverse so the inline chat queue displays in FIFO
            // execution order (`ordinal ASC`, oldest / promoted-to-front at top).
            const runs = f.snap.Runs orelse &.{};
            var idx = if (f.store.timeline_pending) 0 else runs.len;
            while (idx > 0) {
                idx -= 1;
                const run = runs[idx];
                if (!b.same(run.ThreadID, f.store.active_thread)) continue;
                if (!b.same(run.State, "queued")) continue;
                if (run.Kind.len > 0 and !b.same(run.Kind, "agent")) continue;
                try s.queued_runs.append(f.s.allocator, idx);
                if (s.queue_edit.isEditing(run.ID)) edit_still_queued = true;
            }
            if (s.queued_runs.items.len <= 1) s.queue_collapsed = false;
            if (s.queue_edit.isActive() and !s.queue_edit.history and !edit_still_queued) s.queue_edit.cancel(f.s.allocator);
            s.queued_revision = f.store.dirty_any;
        }
    }
    return history_anchor;
}

/// New list index of the row at the top of the viewport after a rebuild of the segments.
/// A segment row keeps its key. A row after the segments keeps its distance from their end.
/// A change in count can transiently shrink the scroll range even when
/// the top row itself stays at the same index.
fn movedAnchor(s: *const State, old: usize, key: ?u64, old_len: usize) ?usize {
    const slot: usize = @intFromBool(s.history_slot);
    const new = if (key) |k| for (s.segments.items, 0..) |g, i| {
        if (g.key == k) break i + slot;
    } else return null else old - old_len + s.segments.items.len;
    return if (new == old and old_len == s.segments.items.len) null else new;
}

fn rowKeyFor(f: *const b.Frame, s: *const State, failed_run: ?b.p.Run, has_recovery: bool, index: usize, total: usize, approval_end: usize, async_end: usize, recovery_end: usize, now_end: usize, queue_end: usize) u64 {
    if (s.history_slot and index == 0) return b.id("chat.row.history");
    const i = index - @intFromBool(s.history_slot);
    if (i < total) return s.segments.items[i].key;
    if (i < approval_end) return b.keyId(b.id("chat.row.approval"), f.snap.Approvals.?[s.approvals.items[i - total]].ID);
    if (i < async_end) return b.keyId(b.id("chat.row.async_ask"), std.mem.asBytes(&entryKey(f.store.active_thread, f.store.timeline[s.async_asks.items[i - approval_end]])));
    if (has_recovery and i < recovery_end) return b.keyId(b.id("chat.row.recovery"), failed_run.?.ID);
    if (s.show_now and i < now_end) return b.keyId(b.id("chat.row.now"), if (f.run) |run| run.ID else "");
    if (i < queue_end) {
        const q_idx = i - now_end;
        const runs = f.snap.Runs orelse &.{};
        if (s.queue_collapsed and s.queued_runs.items.len > 1) {
            return if (q_idx == 0) b.id("chat.row.queue.summary") else b.id("chat.row.queue.toggle");
        } else if (q_idx < s.queued_runs.items.len) {
            return b.keyId(b.id("chat.row.queue"), runs[s.queued_runs.items[q_idx]].ID);
        } else {
            return b.id("chat.row.queue.toggle");
        }
    }
    return b.id("chat.row.sentinel");
}

fn measureQueuedItemHeight(f: *b.Frame, run: b.p.Run, width: f32) !f32 {
    const c = f.c;
    const rk = b.keyId(b.id("queued.run"), run.ID);
    const bytes = try queuedText(c, run);
    const files: []const b.p.Attachment = run.Attachments orelse &.{};
    const dels: []const b.p.AgentMention = run.Delegations orelse &.{};
    const sks: []const b.p.SkillInvocation = run.Skills orelse &.{};
    const media = files.len > 0;
    const has_badges = dels.len > 0 or sks.len > 0;
    const only_media = media and bytes.len == 0 and !has_badges;
    const padx: f32 = if (only_media) 6 else if (media) 7 else 16;
    const top_pad: f32 = if (only_media) 6 else if (media) 7 else 10;
    const bot_pad: f32 = if (only_media) 6 else 10;
    const inner_pad: f32 = if (media and !only_media) 6 else 0;
    const max_w = @min(580, width);
    const available = @max(1, max_w - 2 * padx);
    const font_px = f.s.chat_font_size;
    const line_h_dip: f32 = font_px * 1.5;
    var text_h: f32 = 0;
    if (bytes.len > 0) {
        const ref_tokens = if (f.s.machines.host != null) &.{} else try b.composer.sessionRefTokens(c, bytes);
        var pl = try w.layoutProjectedTokens(c, c.temp(), bytes, ref_tokens, .{ .px = font_px }, @max(1, available - 2 * inner_pad) * c.scale, .word);
        defer pl.layout.deinit();
        text_h = b.num(pl.layout.lines.items.len) * line_h_dip;
    }
    const att_key = b.keyId(rk, "attachments");
    const media_h = if (media) try attachmentGrid(f, att_key, rect(0, 0, available, 0), files, false, false, null) else 0;
    const badge_h = if (has_badges) try paintQueuedBadges(f, rect(0, 0, available, 0), dels, sks, false) else 0;
    var body_h: f32 = 0;
    if (badge_h > 0) body_h += badge_h;
    if (media_h > 0) {
        if (body_h > 0) body_h += 6;
        body_h += media_h;
    }
    if (text_h > 0) {
        if (body_h > 0) body_h += 8;
        body_h += text_h;
    }
    if (body_h == 0) body_h = line_h_dip;
    return top_pad + body_h + bot_pad + 4 + 22;
}

fn snapHeight(scale: f32, h: f32) f32 {
    if (h <= 0) return 0;
    const sc = @max(@as(f32, 1.0), scale);
    return @ceil(h * sc) / sc;
}

fn layoutSig(width: f32, font_size: f32, scale: f32) u64 {
    var sig_h = std.hash.Wyhash.init(0x701e5a1e);
    const wq: i32 = @intFromFloat(@round(width * 4));
    const fq: i32 = @intFromFloat(@round(font_size * 4));
    const sq: i32 = @intFromFloat(@round(scale * 16));
    sig_h.update(std.mem.asBytes(&[3]i32{ wq, fq, sq }));
    return sig_h.final();
}

const InlineWidthEst = struct {
    width: f32 = 0,
    has_spaces: bool = false,
    images: usize = 0,
};

fn charWidthFactor(ch: u8) f32 {
    return switch (ch) {
        ' ', '\t' => 0.28,
        'i', 'l', 'I', 'j', 't', 'f', 'r', '1', '.', ',', ':', ';', '!', '|', '\'', '"', '(', ')', '[', ']' => 0.33,
        'W', 'M', 'm', 'w', '@', '%', '#', 'G', 'O', 'Q', 'D', 'H', 'N', 'U' => 0.72,
        'A', 'B', 'C', 'E', 'F', 'J', 'K', 'L', 'P', 'R', 'S', 'T', 'V', 'X', 'Y', 'Z' => 0.64,
        else => 0.52,
    };
}

fn estimatePlainAdvance(text: []const u8, font_px: f32, mono: bool) InlineWidthEst {
    var out: InlineWidthEst = .{};
    var i: usize = 0;
    while (i < text.len) {
        const b0 = text[i];
        if (b0 < 0x80) {
            if (b0 == ' ' or b0 == '\t') out.has_spaces = true;
            if (mono) {
                out.width += font_px * (if (b0 == '\t') @as(f32, 2.40) else 0.60);
            } else {
                out.width += font_px * charWidthFactor(b0);
            }
            i += 1;
        } else if (b0 < 0xE0) {
            out.width += font_px * (if (mono) @as(f32, 0.60) else 0.56);
            i += if (i + 2 <= text.len) 2 else 1;
        } else if (b0 < 0xF0) {
            out.width += font_px * 1.00;
            i += if (i + 3 <= text.len) 3 else 1;
        } else {
            out.width += font_px * 1.05;
            i += if (i + 4 <= text.len) 4 else 1;
        }
    }
    return out;
}

fn findMarkdownLinkEnd(text: []const u8, open_bracket: usize) ?struct { label_end: usize, close_paren: usize } {
    var i = open_bracket + 1;
    var depth: usize = 1;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) {
            i += 1;
            continue;
        }
        if (text[i] == '[') {
            depth += 1;
        } else if (text[i] == ']') {
            depth -= 1;
            if (depth == 0) break;
        }
    }
    if (depth != 0 or i + 1 >= text.len or text[i + 1] != '(') return null;
    const label_end = i;
    var p = i + 2;
    var pdepth: usize = 1;
    while (p < text.len) : (p += 1) {
        if (text[p] == '\\' and p + 1 < text.len) {
            p += 1;
            continue;
        }
        if (text[p] == '(') {
            pdepth += 1;
        } else if (text[p] == ')') {
            pdepth -= 1;
            if (pdepth == 0) return .{ .label_end = label_end, .close_paren = p };
        }
    }
    return null;
}

/// Zero-allocation Markdown inline advance estimator. Strips link URLs, emphasis
/// markers and counts inline code pills and inline images so link-heavy replies
/// (e.g. file:// links) do not overestimate width by 5-10x.
fn estimateMarkdownInlineAdvance(text: []const u8, font_px: f32) InlineWidthEst {
    var out: InlineWidthEst = .{};
    var i: usize = 0;
    while (i < text.len) {
        const b0 = text[i];
        if (b0 == '\\' and i + 1 < text.len and text[i + 1] < 0x80) {
            out.width += font_px * charWidthFactor(text[i + 1]);
            i += 2;
            continue;
        }
        if (b0 == '`') {
            var ticks: usize = 1;
            while (i + ticks < text.len and text[i + ticks] == '`' and ticks < 4) ticks += 1;
            const content_start = i + ticks;
            if (std.mem.indexOf(u8, text[content_start..], text[i .. i + ticks])) |rel| {
                const code = estimatePlainAdvance(text[content_start .. content_start + rel], @min(font_px, 12.5), true);
                out.width += code.width + 10.0;
                if (code.has_spaces) out.has_spaces = true;
                i = content_start + rel + ticks;
                continue;
            }
        }
        if (b0 == '!' and i + 1 < text.len and text[i + 1] == '[') {
            if (findMarkdownLinkEnd(text, i + 1)) |link| {
                out.images += 1;
                i = link.close_paren + 1;
                continue;
            }
        }
        if (b0 == '[') {
            if (findMarkdownLinkEnd(text, i)) |link| {
                const label = estimatePlainAdvance(text[i + 1 .. link.label_end], font_px, false);
                out.width += label.width;
                if (label.has_spaces) out.has_spaces = true;
                i = link.close_paren + 1;
                continue;
            }
        }
        if ((b0 == '*' or b0 == '_' or b0 == '~') and i + 1 < text.len and text[i + 1] == b0) {
            i += 2;
            continue;
        }
        if (b0 == '*' and ((i == 0 or text[i - 1] == ' ') != (i + 1 >= text.len or text[i + 1] == ' '))) {
            i += 1;
            continue;
        }
        if (b0 < 0x80) {
            if (b0 == ' ' or b0 == '\t') out.has_spaces = true;
            out.width += font_px * charWidthFactor(b0);
            i += 1;
        } else if (b0 < 0xE0) {
            out.width += font_px * 0.56;
            i += if (i + 2 <= text.len) 2 else 1;
        } else if (b0 < 0xF0) {
            out.width += font_px * 1.00;
            i += if (i + 3 <= text.len) 3 else 1;
        } else {
            out.width += font_px * 1.05;
            i += if (i + 4 <= text.len) 4 else 1;
        }
    }
    return out;
}

fn wrappedLineCount(advance: f32, max_w: f32, has_spaces: bool, mono: bool) f32 {
    if (advance <= 0) return 0;
    const avail = @max(1, max_w);
    if (advance <= avail) return 1;
    const slack: f32 = if (mono) 0.96 else if (has_spaces) 0.91 else 0.96;
    return @ceil(advance / @max(1, avail * slack));
}

fn estimateWrappedLines(text: []const u8, max_w: f32, font_px: f32, mono: bool) f32 {
    if (text.len == 0) return 0;
    const sample_cap: usize = 32 * 1024;
    if (text.len > sample_cap * 2) {
        const head_end = std.mem.lastIndexOfScalar(u8, text[0..sample_cap], '\n') orelse sample_cap;
        const tail_base = text.len - sample_cap / 2;
        const tail_start = if (std.mem.indexOfScalarPos(u8, text, tail_base, '\n')) |nl| nl + 1 else tail_base;
        const head_l = estimateWrappedLines(text[0..head_end], max_w, font_px, mono);
        const tail_l = estimateWrappedLines(text[tail_start..], max_w, font_px, mono);
        const sampled = @max(@as(usize, 1), head_end + (text.len - tail_start));
        return (head_l + tail_l) * (@as(f32, @floatFromInt(text.len)) / @as(f32, @floatFromInt(sampled)));
    }
    var total_lines: f32 = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) {
            total_lines += 1;
        } else {
            const m = estimatePlainAdvance(line, font_px, mono);
            total_lines += @max(1, wrappedLineCount(m.width, max_w, m.has_spaces, mono));
        }
    }
    return total_lines;
}

fn isThematicBreakLine(trimmed: []const u8) bool {
    if (trimmed.len < 3) return false;
    const marker = trimmed[0];
    if (marker != '-' and marker != '*' and marker != '_') return false;
    var count: usize = 0;
    for (trimmed) |ch| {
        if (ch == marker) {
            count += 1;
        } else if (ch != ' ' and ch != '\t') {
            return false;
        }
    }
    return count >= 3;
}

fn isTableSeparatorLine(trimmed: []const u8) bool {
    var dashes: usize = 0;
    var pipes: usize = 0;
    for (trimmed) |ch| {
        switch (ch) {
            '-' => dashes += 1,
            '|' => pipes += 1,
            ':', ' ', '\t' => {},
            else => return false,
        }
    }
    return dashes >= 2 and pipes >= 1;
}

fn countTableColumns(trimmed: []const u8) usize {
    var s = trimmed;
    if (s.len > 0 and s[0] == '|') s = s[1..];
    if (s.len > 0 and s[s.len - 1] == '|') s = s[0 .. s.len - 1];
    if (s.len == 0) return 0;
    return std.mem.countScalar(u8, s, '|') + 1;
}

fn parseListPrefix(line: []const u8) ?struct { indent_depth: usize, ordered: bool, rest: []const u8 } {
    var spaces: usize = 0;
    while (spaces < line.len and (line[spaces] == ' ' or line[spaces] == '\t')) : (spaces += 1) {}
    const rem = line[spaces..];
    if (rem.len >= 2 and (rem[0] == '-' or rem[0] == '*' or rem[0] == '+') and (rem[1] == ' ' or rem[1] == '\t')) {
        var rest = std.mem.trimStart(u8, rem[2..], " \t");
        if (rest.len >= 4 and rest[0] == '[' and rest[2] == ']' and rest[3] == ' ') rest = rest[4..];
        return .{ .indent_depth = spaces / 2, .ordered = false, .rest = rest };
    }
    var digits: usize = 0;
    while (digits < rem.len and digits < 6 and std.ascii.isDigit(rem[digits])) : (digits += 1) {}
    if (digits > 0 and digits + 1 < rem.len and (rem[digits] == '.' or rem[digits] == ')') and (rem[digits + 1] == ' ' or rem[digits + 1] == '\t')) {
        return .{ .indent_depth = spaces / 2, .ordered = true, .rest = std.mem.trimStart(u8, rem[digits + 2 ..], " \t") };
    }
    return null;
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn estimateMarkdownHeightScan(src: []const u8, width: f32, base: f32, line_height_ratio: f32, trim_trailing_gap: bool, light_spring: bool) f32 {
    if (src.len == 0 or width <= 0) return 0;
    const gap = base * 0.55;
    const code_header_h: f32 = if (light_spring) 30 else 33;
    const code_body_w = @max(1, width - 24);
    const code_line_h: f32 = 19;
    const table_line_h: f32 = 13 * 1.64;
    const heading_scales = [_]f32{ 1.35, 1.22, 1.11, 1.05, 1.0, 1.0 };
    const heading_tops = [_]f32{ 0.95, 0.85, 0.72, 0.62, 0.55, 0.55 };
    const heading_trails = [_]f32{ 0.45, 0.40, 0.34, 0.30, 0.28, 0.28 };
    const img_est_h = @min(@as(f32, 220), @max(@as(f32, 120), width * 0.36));

    var y: f32 = 0;
    var last_trail: f32 = 0;
    var blocks: usize = 0;

    var in_fence = false;
    var fence_char: u8 = 0;
    var fence_len: usize = 0;
    var fence_mermaid = false;
    var fence_lines: f32 = 0;

    var in_details_hidden = false;

    var in_para = false;
    var para_advance: f32 = 0;
    var para_lines: f32 = 0;
    var para_spaces = false;
    var para_images: usize = 0;

    var in_table = false;
    var table_cols: usize = 0;

    var in_quote = false;
    var quote_is_alert = false;
    var quote_advance: f32 = 0;
    var quote_lines: f32 = 0;
    var quote_spaces = false;

    const flushPara = struct {
        fn run(y_p: *f32, trail_p: *f32, blocks_p: *usize, active: *bool, adv: *f32, lines: *f32, spaces: *bool, imgs: *usize, col_w: f32, b_px: f32, lh: f32, g: f32, img_h: f32) void {
            if (!active.*) return;
            if (adv.* > 0) lines.* += @max(1, wrappedLineCount(adv.*, col_w, spaces.*, false));
            if (lines.* > 0) y_p.* += lines.* * (b_px * lh);
            if (imgs.* > 0) y_p.* += b.num(imgs.*) * img_h;
            y_p.* += g;
            trail_p.* = g;
            blocks_p.* += 1;
            active.* = false;
            adv.* = 0;
            lines.* = 0;
            spaces.* = false;
            imgs.* = 0;
        }
    }.run;

    const flushQuote = struct {
        fn run(y_p: *f32, trail_p: *f32, blocks_p: *usize, active: *bool, is_alert: *bool, adv: *f32, lines: *f32, spaces: *bool, col_w: f32, b_px: f32, lh: f32, g: f32) void {
            if (!active.*) return;
            const indent: f32 = if (is_alert.*) 31 else 15;
            const avail = @max(b_px, col_w - indent);
            if (adv.* > 0) lines.* += @max(1, wrappedLineCount(adv.*, avail, spaces.*, false));
            const body_h = lines.* * (b_px * lh);
            if (is_alert.*) {
                y_p.* += (if (body_h <= 0) @as(f32, 37) else 35 + body_h + 10) + g;
            } else {
                y_p.* += @max(b_px * lh, body_h) + g;
            }
            trail_p.* = g;
            blocks_p.* += 1;
            active.* = false;
            is_alert.* = false;
            adv.* = 0;
            lines.* = 0;
            spaces.* = false;
        }
    }.run;

    const flushTable = struct {
        fn run(y_p: *f32, trail_p: *f32, blocks_p: *usize, active: *bool, cols: *usize, g: f32) void {
            if (!active.*) return;
            y_p.* += g;
            trail_p.* = g;
            blocks_p.* += 1;
            active.* = false;
            cols.* = 0;
        }
    }.run;

    var lines_it = std.mem.splitScalar(u8, src, '\n');
    while (lines_it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const trimmed = std.mem.trim(u8, line, " \t");

        if (in_details_hidden) {
            if (containsAsciiIgnoreCase(line, "</details>")) in_details_hidden = false;
            continue;
        }

        if (in_fence) {
            var lead: usize = 0;
            while (lead < line.len and lead < 4 and line[lead] == ' ') : (lead += 1) {}
            var count: usize = 0;
            while (lead + count < line.len and line[lead + count] == fence_char) : (count += 1) {}
            const after = std.mem.trim(u8, line[lead + count ..], " \t");
            if (count >= fence_len and after.len == 0) {
                const body_h: f32 = if (fence_mermaid)
                    std.math.clamp(code_body_w * 0.52, 180, 380)
                else
                    @max(1, fence_lines) * code_line_h;
                y += code_header_h + 15 + body_h + gap;
                last_trail = gap;
                blocks += 1;
                in_fence = false;
                fence_lines = 0;
                fence_mermaid = false;
            } else if (!fence_mermaid) {
                if (line.len == 0) {
                    fence_lines += 1;
                } else {
                    const m = estimatePlainAdvance(line, 12.5, true);
                    fence_lines += @max(1, wrappedLineCount(m.width, code_body_w, false, true));
                }
            }
            continue;
        }

        // Collapsible <details> block (default closed unless `open` attribute is present).
        if (trimmed.len >= 8 and std.ascii.startsWithIgnoreCase(trimmed, "<details")) {
            flushPara(&y, &last_trail, &blocks, &in_para, &para_advance, &para_lines, &para_spaces, &para_images, width, base, line_height_ratio, gap, img_est_h);
            flushQuote(&y, &last_trail, &blocks, &in_quote, &quote_is_alert, &quote_advance, &quote_lines, &quote_spaces, width, base, line_height_ratio, gap);
            flushTable(&y, &last_trail, &blocks, &in_table, &table_cols, gap);
            const tag_end = std.mem.indexOfScalar(u8, trimmed, '>') orelse trimmed.len;
            const is_open = containsAsciiIgnoreCase(trimmed[0..tag_end], "open");
            y += 30 + gap;
            last_trail = gap;
            blocks += 1;
            if (!is_open and !containsAsciiIgnoreCase(trimmed, "</details>")) {
                in_details_hidden = true;
            }
            continue;
        }
        if (trimmed.len >= 9 and (std.ascii.startsWithIgnoreCase(trimmed, "<summary") or std.ascii.startsWithIgnoreCase(trimmed, "</summary") or std.ascii.startsWithIgnoreCase(trimmed, "</details"))) {
            continue;
        }

        // Opening code fence (0..3 leading spaces + >=3 backticks or tildes).
        {
            var lead: usize = 0;
            while (lead < line.len and lead < 4 and line[lead] == ' ') : (lead += 1) {}
            if (lead < 4 and lead + 3 <= line.len and (line[lead] == '`' or line[lead] == '~')) {
                const fc = line[lead];
                var fl: usize = 0;
                while (lead + fl < line.len and line[lead + fl] == fc) : (fl += 1) {}
                const info = std.mem.trim(u8, line[lead + fl ..], " \t");
                if (fl >= 3 and (fc == '~' or std.mem.indexOfScalar(u8, info, '`') == null)) {
                    flushPara(&y, &last_trail, &blocks, &in_para, &para_advance, &para_lines, &para_spaces, &para_images, width, base, line_height_ratio, gap, img_est_h);
                    flushQuote(&y, &last_trail, &blocks, &in_quote, &quote_is_alert, &quote_advance, &quote_lines, &quote_spaces, width, base, line_height_ratio, gap);
                    flushTable(&y, &last_trail, &blocks, &in_table, &table_cols, gap);
                    in_fence = true;
                    fence_char = fc;
                    fence_len = fl;
                    fence_mermaid = std.ascii.startsWithIgnoreCase(info, "mermaid");
                    fence_lines = 0;
                    continue;
                }
            }
        }

        if (trimmed.len == 0) {
            flushPara(&y, &last_trail, &blocks, &in_para, &para_advance, &para_lines, &para_spaces, &para_images, width, base, line_height_ratio, gap, img_est_h);
            flushQuote(&y, &last_trail, &blocks, &in_quote, &quote_is_alert, &quote_advance, &quote_lines, &quote_spaces, width, base, line_height_ratio, gap);
            flushTable(&y, &last_trail, &blocks, &in_table, &table_cols, gap);
            continue;
        }

        if (!in_para and isThematicBreakLine(trimmed)) {
            flushQuote(&y, &last_trail, &blocks, &in_quote, &quote_is_alert, &quote_advance, &quote_lines, &quote_spaces, width, base, line_height_ratio, gap);
            flushTable(&y, &last_trail, &blocks, &in_table, &table_cols, gap);
            y += 16;
            last_trail = 0;
            blocks += 1;
            continue;
        }

        // ATX Heading: 1..6 '#' followed by space or EOL.
        if (trimmed[0] == '#') {
            var hashes: usize = 0;
            while (hashes < trimmed.len and hashes < 7 and trimmed[hashes] == '#') : (hashes += 1) {}
            if (hashes >= 1 and hashes <= 6 and (hashes == trimmed.len or trimmed[hashes] == ' ' or trimmed[hashes] == '\t')) {
                flushPara(&y, &last_trail, &blocks, &in_para, &para_advance, &para_lines, &para_spaces, &para_images, width, base, line_height_ratio, gap, img_est_h);
                flushQuote(&y, &last_trail, &blocks, &in_quote, &quote_is_alert, &quote_advance, &quote_lines, &quote_spaces, width, base, line_height_ratio, gap);
                flushTable(&y, &last_trail, &blocks, &in_table, &table_cols, gap);
                const level = hashes - 1;
                const size = base * heading_scales[level];
                if (blocks > 0) y += base * heading_tops[level];
                const body = std.mem.trim(u8, trimmed[hashes..], " \t#");
                const m = estimateMarkdownInlineAdvance(body, size);
                const h_lines = @max(1, wrappedLineCount(m.width, width, m.has_spaces, false));
                const trail = base * heading_trails[level];
                y += h_lines * (size * line_height_ratio) + trail;
                last_trail = trail;
                blocks += 1;
                continue;
            }
        }

        // Blockquote or GitHub alert callout.
        if (trimmed[0] == '>') {
            flushPara(&y, &last_trail, &blocks, &in_para, &para_advance, &para_lines, &para_spaces, &para_images, width, base, line_height_ratio, gap, img_est_h);
            flushTable(&y, &last_trail, &blocks, &in_table, &table_cols, gap);
            const qbody = std.mem.trimStart(u8, trimmed[1..], " \t");
            if (!in_quote) {
                in_quote = true;
                if (std.ascii.startsWithIgnoreCase(qbody, "[!NOTE]") or
                    std.ascii.startsWithIgnoreCase(qbody, "[!TIP]") or
                    std.ascii.startsWithIgnoreCase(qbody, "[!IMPORTANT]") or
                    std.ascii.startsWithIgnoreCase(qbody, "[!WARNING]") or
                    std.ascii.startsWithIgnoreCase(qbody, "[!CAUTION]"))
                {
                    quote_is_alert = true;
                    continue;
                }
            }
            if (qbody.len == 0) {
                const indent: f32 = if (quote_is_alert) 31 else 15;
                if (quote_advance > 0) {
                    quote_lines += @max(1, wrappedLineCount(quote_advance, @max(base, width - indent), quote_spaces, false));
                    quote_advance = 0;
                    quote_spaces = false;
                }
            } else {
                const m = estimateMarkdownInlineAdvance(qbody, base);
                if (quote_advance > 0) quote_advance += base * 0.3;
                quote_advance += m.width;
                if (m.has_spaces) quote_spaces = true;
            }
            continue;
        }
        flushQuote(&y, &last_trail, &blocks, &in_quote, &quote_is_alert, &quote_advance, &quote_lines, &quote_spaces, width, base, line_height_ratio, gap);

        // Pipe table row.
        const looks_like_table = (in_table and std.mem.indexOfScalar(u8, trimmed, '|') != null) or
            (trimmed[0] == '|' and std.mem.countScalar(u8, trimmed, '|') >= 2) or
            isTableSeparatorLine(trimmed);
        if (looks_like_table) {
            if (isTableSeparatorLine(trimmed)) {
                if (!in_table) {
                    // Separator after a header line that was buffered in `para` without leading '|'.
                    in_table = true;
                    table_cols = @max(1, countTableColumns(trimmed));
                }
                continue;
            }
            if (!in_table) {
                flushPara(&y, &last_trail, &blocks, &in_para, &para_advance, &para_lines, &para_spaces, &para_images, width, base, line_height_ratio, gap, img_est_h);
                in_table = true;
                table_cols = @max(1, countTableColumns(trimmed));
            }
            const cols = @max(@as(usize, 1), table_cols);
            const cell_w = @max(16, width / b.num(cols) - 16);
            var slice = trimmed;
            if (slice.len > 0 and slice[0] == '|') slice = slice[1..];
            if (slice.len > 0 and slice[slice.len - 1] == '|') slice = slice[0 .. slice.len - 1];
            var max_cell_lines: f32 = 1;
            var cells = std.mem.splitScalar(u8, slice, '|');
            while (cells.next()) |cell_raw| {
                const cell = std.mem.trim(u8, cell_raw, " \t");
                if (cell.len == 0) continue;
                const m = estimateMarkdownInlineAdvance(cell, 13);
                max_cell_lines = @max(max_cell_lines, wrappedLineCount(m.width, cell_w, m.has_spaces, false));
            }
            y += @max(32, max_cell_lines * table_line_h + 10);
            continue;
        }
        flushTable(&y, &last_trail, &blocks, &in_table, &table_cols, gap);

        // List item (- / * / + / 1.).
        if (parseListPrefix(line)) |li| {
            flushPara(&y, &last_trail, &blocks, &in_para, &para_advance, &para_lines, &para_spaces, &para_images, width, base, line_height_ratio, gap, img_est_h);
            const depth = @min(b.num(li.indent_depth) * 18, width * 0.4);
            const gutter: f32 = if (li.ordered) 22 else 16;
            const avail = @max(base, width - depth - gutter);
            const m = estimateMarkdownInlineAdvance(li.rest, base);
            const item_lines = if (m.width > 0 or m.images == 0) @max(1, wrappedLineCount(m.width, avail, m.has_spaces, false)) else 0;
            const trail = base * 0.35;
            y += item_lines * (base * line_height_ratio) + b.num(m.images) * img_est_h + trail;
            last_trail = trail;
            blocks += 1;
            continue;
        }

        // Paragraph line (joins consecutive soft-wrapped lines).
        const hard_break = std.mem.endsWith(u8, line, "  ") or std.mem.endsWith(u8, line, "\\");
        const m = estimateMarkdownInlineAdvance(trimmed, base);
        in_para = true;
        if (para_advance > 0) para_advance += base * 0.3;
        para_advance += m.width;
        if (m.has_spaces) para_spaces = true;
        para_images += m.images;
        if (hard_break) {
            para_lines += @max(1, wrappedLineCount(para_advance, width, para_spaces, false));
            para_advance = 0;
            para_spaces = false;
        }
    }

    if (in_fence) {
        const body_h: f32 = if (fence_mermaid)
            std.math.clamp(code_body_w * 0.52, 180, 380)
        else
            @max(1, fence_lines) * code_line_h;
        y += code_header_h + 15 + body_h + gap;
        last_trail = gap;
    }
    flushPara(&y, &last_trail, &blocks, &in_para, &para_advance, &para_lines, &para_spaces, &para_images, width, base, line_height_ratio, gap, img_est_h);
    flushQuote(&y, &last_trail, &blocks, &in_quote, &quote_is_alert, &quote_advance, &quote_lines, &quote_spaces, width, base, line_height_ratio, gap);
    flushTable(&y, &last_trail, &blocks, &in_table, &table_cols, gap);

    if (trim_trailing_gap and last_trail > 0) y = @max(0, y - last_trail);
    return y;
}

fn estimateMarkdownHeight(src: []const u8, width: f32, base: f32, line_height_ratio: f32, trim_trailing_gap: bool, light_spring: bool) f32 {
    if (src.len == 0 or width <= 0) return 0;
    const cap: usize = 64 * 1024;
    if (src.len > cap) {
        const head_end = std.mem.lastIndexOfScalar(u8, src[0 .. 32 * 1024], '\n') orelse (32 * 1024);
        const tail_base = src.len - 16 * 1024;
        const tail_start = if (std.mem.indexOfScalarPos(u8, src, tail_base, '\n')) |nl| nl + 1 else tail_base;
        const head_h = estimateMarkdownHeightScan(src[0..head_end], width, base, line_height_ratio, false, light_spring);
        const tail_h = estimateMarkdownHeightScan(src[tail_start..], width, base, line_height_ratio, trim_trailing_gap, light_spring);
        const sampled = @max(@as(usize, 1), head_end + (src.len - tail_start));
        return (head_h + tail_h) * (@as(f32, @floatFromInt(src.len)) / @as(f32, @floatFromInt(sampled)));
    }
    return estimateMarkdownHeightScan(src, width, base, line_height_ratio, trim_trailing_gap, light_spring);
}

fn estimateAttachmentGridHeight(files: []const b.p.Attachment, max_w: f32) f32 {
    if (files.len == 0) return 0;
    const media = b.image_lightbox;
    var count: usize = 0;
    for (files) |file| {
        if (media.isImage(file)) count += 1;
    }
    var flow = media.AttachmentLayout{ .area = rect(0, 0, max_w, 0) };
    for (files) |file| {
        var tw: f32 = 200;
        var th: f32 = 52;
        if (media.isImage(file)) {
            if (count == 1) {
                tw = 312;
                th = 212;
            } else {
                tw = if (count >= 4) 104 else 120;
                th = tw;
            }
        }
        _ = if (media.isVideo(file)) flow.video(files.len == 1) else flow.place(tw, th);
    }
    return flow.heightUsed();
}

fn countSubstrCapped(haystack: []const u8, needle: []const u8, cap: usize) usize {
    if (needle.len == 0 or haystack.len < needle.len) return 0;
    var count: usize = 0;
    var pos: usize = 0;
    while (count < cap) {
        const hit = std.mem.indexOfPos(u8, haystack, pos, needle) orelse break;
        count += 1;
        pos = hit + needle.len;
    }
    return count;
}

/// Fast zero-allocation content-aware height estimate for any unmeasured chat
/// segment. Keeps VirtualList total height and scrollbar geometry accurate from
/// Frame 1 (and immediately after resize or history arrival) without shaping or
/// allocating ASTs for offscreen rows.
fn estimateSegmentContentHeight(f: *b.Frame, width: f32, seg_idx: usize, total: usize) f32 {
    const s = &f.s.timeline;
    const g = s.segments.items[seg_idx];
    const gap = semanticGap(f, s, seg_idx, total);
    if (g.kind == .turn) return 32 + gap;
    if (g.start >= f.store.timeline.len) return 44;
    const entry = f.store.timeline[g.start];
    const font = f.s.chat_font_size;
    const light_spring = !f.c.palette.dark and f.c.palette.preset == .spring_missive;

    if (f.s.bot_active) {
        const cap = @min(width * 0.74, 620);
        const max_w = @max(imessageMinBubbleWidth(font), @min(cap, width - 2 * imessage_tail_inset));
        if (inputEntry(entry)) {
            if (b.same(entry.Status, "scheduled") or b.same(entry.Status, "triggered")) return 36 + gap;
            const spacer: f32 = if (botHasTimestampBreak(f.store.timeline, g.start)) 32 else 0;
            const bytes = tools.trim(entry.Text);
            const lines = @max(@as(f32, 1), estimateWrappedLines(bytes, @max(1, max_w - 2 * imessage_padx), font, false));
            return spacer + lines * (font * imessage_line_ratio) + 2 * imessage_pady + gap;
        }
        const failed = b.same(entry.Kind, "error");
        const text = if (failed) botError(f, entry.Text) else b.fallback(entry.Text, entry.Title);
        const body_w = @max(1, max_w - 2 * imessage_padx);
        const md_h = estimateMarkdownHeight(text, body_w, font, imessage_line_ratio, true, light_spring);
        return 2 * imessage_pady + @max(font * imessage_line_ratio, md_h) + gap;
    }

    if (inputEntry(entry)) {
        if (entry.AskReply) |info| {
            if (info.Choices.len > 0) {
                const px = @max(12.5, font - 1);
                const line_h = @max(19, px * 1.45);
                return 4 + b.num(info.Choices.len) * (line_h + 4) + gap;
            }
        }
        const bytes = tools.trim(entry.Text);
        const files: []const b.p.Attachment = entry.Attachments orelse &.{};
        const media = files.len > 0;
        const only = media and bytes.len == 0;
        const padx: f32 = if (only) 6 else if (media) 7 else 15;
        const top: f32 = if (only) 6 else if (media) 7 else 10;
        const bottom: f32 = if (only) 6 else 10;
        const inner: f32 = if (media and !only) 6 else 0;
        const available = @max(1, @min(580, width) - 2 * padx);
        const text_h: f32 = if (bytes.len > 0)
            @max(@as(f32, 1), estimateWrappedLines(bytes, @max(1, available - 2 * inner), font, false)) * (font * 1.56)
        else
            0;
        const media_h: f32 = if (media) estimateAttachmentGridHeight(files, available) else 0;
        const inner_gap: f32 = if (media and !only) 8 else 0;
        return top + media_h + inner_gap + text_h + bottom + gap;
    }

    var h: f32 = 0;
    if (g.kind == .tools) {
        h = toolHeight(f, g);
    } else if (g.kind == .reasoning) {
        const open = stepOpen(f, g);
        const progress = s.turnFoldProgress(g.key, open);
        h = 24;
        if (progress > 0.001) {
            var prose_h: f32 = 0;
            for (f.store.timeline[g.start..g.end]) |re| {
                prose_h += estimateMarkdownHeight(re.Text, @max(1, width - 16), 12.5, 1.56, true, light_spring);
            }
            h = 24 + 2 * progress + s.reasoningHeight(g.key, prose_h, progress);
        }
    } else if (g.kind == .plan) {
        if (s.plan_expanded.contains(g.key)) {
            const step_n = @max(@as(usize, 1), countSubstrCapped(entry.Text, "\"status\"", 32));
            h = 38 + 18 + b.num(step_n) * 36;
        } else {
            h = 38;
        }
    } else if (b.same(entry.Kind, "changes")) {
        const files_n = @max(@as(usize, 1), countSubstrCapped(b.fallback(entry.Text, entry.OutputTail), "\"path\"", 24));
        h = 37 + b.num(files_n) * 29 + 6;
    } else if (b.same(entry.Kind, "diagnostic")) {
        const lines = @max(@as(f32, 1), estimateWrappedLines(entry.Text, @max(1, width - 44), 12.5, false));
        h = @max(36, lines * (12.5 * 1.45) + 28);
    } else if (ask_card.isAsyncUserInputEvent(entry)) {
        if (s.ask_replies.contains(g.start)) {
            const px = @max(12.5, font - 1);
            const line_h = @max(19, px * 1.45);
            h = 4 + line_h + 4;
        } else {
            h = 28;
        }
    } else if (b.same(entry.Kind, "hook")) {
        var detail_h: f32 = 0;
        const detail = b.fallback(entry.OutputTail, b.fallback(entry.OutputHead, entry.Text));
        if (s.hooks_expanded.contains(g.key) and detail.len > 0) {
            detail_h = @max(@as(f32, 1), estimateWrappedLines(detail, @max(1, width - 32), 11.5, true)) * (11.5 * 1.45) + 16;
        }
        h = 30 + detail_h;
    } else if (b.same(entry.Kind, "result") and (b.contains(entry.Status, "fail") or b.contains(entry.Status, "err") or b.contains(entry.Status, "interrupt") or b.contains(entry.Status, "cancel"))) {
        const interrupted = b.contains(entry.Status, "interrupt") or b.contains(entry.Status, "cancel");
        const detail = tools.trim(entry.Text);
        h = 30;
        if (!interrupted and detail.len > 0) {
            h += @max(@as(f32, 1), estimateWrappedLines(detail, @max(1, width - 20), 12.0, true)) * (12.0 * 1.45) + 4;
        }
    } else {
        const text = b.fallback(entry.Text, entry.Title);
        h = if (!g.omit_avatar) @as(f32, 28) else 0;
        h += estimateMarkdownHeight(text, width, font, 1.64, false, light_spring);
        if (g.activity_footer) {
            h += activity_height;
        } else if (s.usage.contains(g.start)) {
            h += 24;
        } else if (!betweenSteps(s, g)) {
            h += 6;
        }
    }

    if (entry.Attachments) |files| {
        h += estimateAttachmentGridHeight(files, width);
    }
    return h + gap;
}

/// Keep VirtualList heights aligned with each row's semantic key when segments
/// or status rows are inserted/removed above queued messages, preventing
/// 1-frame height-slot mismatches and vertical flicker.
const RowEstimates = struct {
    f: *b.Frame,
    width: f32,
    total: usize,
    recovery_end: usize,
    now_end: usize,
    tail: usize,

    pub fn heightAt(rows: RowEstimates, idx: usize) f32 {
        const f = rows.f;
        const s = &f.s.timeline;
        // Breathing room above the floating composer, inside the scroll range.
        if (idx == rows.tail) return 20;
        const row_top: f32 = if (idx == 0) s.top_pad else 0;
        if (idx == 0 and s.history_slot) return row_top + @as(f32, if (showHistoryRetry(f)) 44 else 0);
        if (s.row_heights.get(s.row_keys.items[idx])) |known| return known + row_top;
        const i = idx - @intFromBool(s.history_slot);
        const est: f32 = if (i < rows.total)
            estimateSegmentContentHeight(f, rows.width, i, rows.total)
        else if (s.show_now and i >= rows.recovery_end and i < rows.now_end)
            nowRowHeight(f) + 14
        else
            44;
        return snapHeight(f.c.scale, est) + row_top;
    }
};

fn syncRowHeights(f: *b.Frame, width: f32, force_estimate: bool, failed_run: ?b.p.Run, has_recovery: bool, top_pad: f32, total: usize, approval_end: usize, async_end: usize, recovery_end: usize, now_end: usize, queue_end: usize, tail: usize) !void {
    const s = &f.s.timeline;
    const sc = f.c.scale;
    const old_top_pad = s.top_pad;
    s.top_pad = top_pad;
    const hist_off: usize = @intFromBool(s.history_slot);
    const status_start = hist_off + total;
    const old_len = s.row_keys.items.len;
    // Only a segment rebuild can reorder the message prefix. On animation and
    // scroll frames still check row zero (padding/pager) and all status/queue
    // rows, which can change independently of the timeline revision.
    const stable_end = if (!force_estimate and !s.segment_keys_dirty and @min(old_len, s.list.itemCount()) >= status_start) status_start else 0;
    const estimates = RowEstimates{ .f = f, .width = width, .total = total, .recovery_end = recovery_end, .now_end = now_end, .tail = tail };
    // A new timeline has no anchor to preserve between estimates. Fill its
    // keys first and build the height index once, including the status rows.
    const initial = old_len == 0 and s.list.itemCount() == 0;
    try s.row_keys.ensureTotalCapacity(f.s.allocator, tail + 1);
    if (!initial) try s.list.setItemCount(tail + 1);
    var idx: usize = 0;
    while (idx <= tail) : (idx = @max(idx + 1, stable_end)) {
        const k = rowKeyFor(f, s, failed_run, has_recovery, idx, total, approval_end, async_end, recovery_end, now_end, queue_end);
        const row_top: f32 = if (idx == 0) top_pad else 0;
        const slot_changed = idx >= old_len or s.row_keys.items[idx] != k;
        if (idx < old_len) s.row_keys.items[idx] = k else s.row_keys.appendAssumeCapacity(k);
        if (initial) continue;
        const i = idx -| hist_off;
        if (idx == tail or (s.history_slot and idx == 0) or slot_changed or force_estimate) {
            s.list.updateItemHeight(idx, estimates.heightAt(idx));
        } else if (idx == 0 and old_top_pad != top_pad) {
            if (s.row_heights.get(k)) |known| {
                s.list.updateItemHeight(0, known + top_pad);
            } else {
                s.list.updateItemHeight(0, @max(0, s.list.rowHeight(0) - old_top_pad) + top_pad);
            }
        } else if (s.segment_keys_dirty and i < total) {
            const g = s.segments.items[i];
            if (!s.row_heights.contains(k)) {
                if (s.list.following_bottom or
                    s.list.rowOffset(idx) > @max(s.list.scroll_y, s.list.target_y) + s.list.viewport_h + chat_overscan)
                {
                    const est = snapHeight(sc, estimateSegmentContentHeight(f, width, i, total)) + row_top;
                    s.list.updateItemHeight(idx, est);
                }
            } else if (!s.list.following_bottom and g.live) {
                const est = snapHeight(sc, estimateSegmentContentHeight(f, width, i, total)) + row_top;
                if (g.kind == .tools) {
                    if (est > s.list.rowHeight(idx) + 0.1) {
                        _ = s.row_heights.remove(k);
                        s.list.updateItemHeight(idx, est);
                    }
                } else if (s.list.rowOffset(idx) > @max(s.list.scroll_y, s.list.target_y) + s.list.viewport_h + chat_overscan) {
                    if (est > s.list.rowHeight(idx) + 0.1) s.list.updateItemHeight(idx, est);
                }
            }
        }
    }
    if (initial) {
        errdefer s.row_keys.clearRetainingCapacity();
        try s.list.populate(tail + 1, estimates);
    }
    s.row_keys.shrinkRetainingCapacity(tail + 1);
    s.segment_keys_dirty = false;
}

// Give each contiguous group of turn children one moving bottom edge.
// A steer or question can separate two groups controlled by the same header.
// Show complete rows above it, one clipped row at the edge, and zero height below.
// Measurements stay at natural height, including those outside the viewport.
fn layoutTurnFolds(f: *b.Frame, width: f32, scale: f32, viewport: f32) void {
    const s = &f.s.timeline;
    if (s.turn_folds.count() == 0) return;
    const slot: usize = @intFromBool(s.history_slot);
    const segments_list = s.segments.items;
    const total = segments_list.len;
    var i: usize = 0;
    while (i < total) {
        const parent = segments_list[i].parent_turn;
        const fold = (if (parent == 0) null else s.turn_folds.getPtr(parent)) orelse {
            i += 1;
            continue;
        };
        const first = i;
        var full: f32 = 0;
        while (i < total and segments_list[i].parent_turn == parent) : (i += 1) {
            full += s.row_heights.get(segments_list[i].key) orelse snapHeight(scale, estimateSegmentContentHeight(f, width, i, total));
        }
        const p = fold.progress();
        // At completion the reader is following the answer at the bottom.
        // Discard the offscreen head before easing the visible tail away.
        // Walking back through every row here can move several screens in a frame.
        const keep_tail = fold.keepTail();
        const screens = @max(1, full / @max(1, viewport));
        const extent = if (keep_tail) @min(full, viewport + s.paint_window_ctx.paint_above + chat_overscan) else full / (1 + (screens - 1) * (1 - p));
        var remaining = snapHeight(scale, extent * p);
        for (0..i - first) |offset| {
            const seg_idx = if (keep_tail) i - 1 - offset else first + offset;
            const child = segments_list[seg_idx];
            const natural = s.row_heights.get(child.key) orelse snapHeight(scale, estimateSegmentContentHeight(f, width, seg_idx, total));
            const shown = if (!keep_tail and p >= 1) natural else @min(natural, remaining);
            s.list.updateItemHeight(seg_idx + slot, shown);
            remaining = @max(0, remaining - shown);
        }
    }
}

fn measureUserBubbleHeight(f: *b.Frame, width: f32, key: u64, entry: b.p.Entry) !?f32 {
    const c = f.c;
    const q = &f.s.timeline.queue_edit;
    if (q.history and q.isEditing(entry.ID)) return null;
    const bytes = tools.trim(entry.Text);
    const files: []const b.p.Attachment = entry.Attachments orelse &.{};
    const media = files.len > 0;
    const only = media and bytes.len == 0;
    const padx: f32 = if (only) 6 else if (media) 7 else 15;
    const top: f32 = if (only) 6 else if (media) 7 else 10;
    const bottom: f32 = if (only) 6 else 10;
    const inner: f32 = if (media and !only) 6 else 0;
    const available = @max(1, @min(580, width) - 2 * padx);
    var text_h: f32 = 0;
    if (bytes.len > 0) {
        const ref_tokens = if (f.s.bot_active or f.s.machines.host != null) &.{} else try b.composer.sessionRefTokens(c, bytes);
        if (ref_tokens.len > 0) {
            var pl = try w.layoutProjectedTokens(c, c.temp(), bytes, ref_tokens, .{ .px = f.s.chat_font_size }, @max(1, available - 2 * inner) * c.scale, .word);
            defer pl.layout.deinit();
            text_h = b.num(pl.layout.lines.items.len) * (f.s.chat_font_size * 1.56);
        } else {
            var lay_ref = try c.text.layoutLinesReadOnly(c.temp(), bytes, .{ .px = f.s.chat_font_size * c.scale }, @max(1, available - 2 * inner) * c.scale, .word, false);
            defer lay_ref.deinit();
            text_h = b.num(lay_ref.get().lines.items.len) * (f.s.chat_font_size * 1.56);
        }
    }
    const att_key = b.keyId(key, "attachments");
    const media_h = if (media) try attachmentGrid(f, att_key, rect(0, 0, available, 0), files, false, false, null) else 0;
    const gap: f32 = if (media and !only) 8 else 0;
    return top + media_h + gap + text_h + bottom;
}

fn measureRecoveryBarHeight(f: *b.Frame, width: f32, run_id: []const u8, runtime_hint: []const u8, status: []const u8, detail: []const u8) !f32 {
    const c = f.c;
    const interrupted = b.contains(status, "interrupt") or b.contains(status, "cancel");
    const agent = b.fallback(b.p.canonicalRuntimeId(runtime_hint), b.fallback(runRuntime(f, run_id), b.fallback(f.thread.Runtime, f.thread_model.runtime)));
    const heading = if (interrupted)
        try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ assistantName(b.p.canonicalRuntimeId(agent)) orelse b.fallback(agent, "Kephal"), f.s.tr("Interrupted", "已中断") })
    else
        f.s.tr("Turn failed", "本轮执行失败");
    const left: f32 = if (interrupted) 4 else 16;
    const right = width - 4;
    const labels = [_][]const u8{ f.s.tr("Continue", "继续"), f.s.tr("Retry", "重试"), f.s.tr("Copy diagnostics", "复制诊断") };
    const count: usize = if (interrupted) 2 else 3;
    var widths: [3]f32 = undefined;
    var actions_w: f32 = 0;
    for (labels[0..count], widths[0..count]) |label, *w_out| {
        w_out.* = 12 + 5 + try b.textWidth(c, label, 11.5, .medium) + 18;
        actions_w += w_out.* + 4;
    }
    actions_w -= 4;
    const title_w = try b.textWidth(c, heading, 12.5, .medium);
    const wrapped = left + 22 + title_w + 8 + actions_w > right;
    var x = if (wrapped) left else right - actions_w;
    var y: f32 = if (wrapped) 30 else 4;
    for (0..count) |i| {
        if (x > left + 0.1 and x + widths[i] > right + 0.1) {
            x = left;
            y += 26;
        }
        x += widths[i] + 4;
    }
    var bottom = y + 26;
    if (!interrupted) {
        const msg = tools.trim(detail);
        if (msg.len != 0) {
            var layout_ref = try c.text.layoutLinesReadOnly(c.temp(), msg, .{ .px = 12.0 * c.scale, .mono = true }, @max(1, right - left) * c.scale, .word, false);
            defer layout_ref.deinit();
            bottom += layout_ref.get().metrics.height / c.scale + 4;
        }
    }
    return bottom;
}

fn measureReply(f: *b.Frame, key: u64, doc: *const md.Document, area: b.R) !f32 {
    return render.paintProse(f, key, doc, area, false, &f.s.timeline.markdown, f.s.chat_font_size, f.c.palette.text, .{ .windowed = true });
}

fn measureSegmentContentHeight(f: *b.Frame, width: f32, seg_idx: usize, total: usize) !?f32 {
    const s = &f.s.timeline;
    const c = f.c;
    const g = s.segments.items[seg_idx];
    const gap = semanticGap(f, s, seg_idx, total);
    if (g.kind == .turn) return snapHeight(c.scale, 32 + gap);
    if (g.start >= f.store.timeline.len) return null;
    const entry = f.store.timeline[g.start];
    const area = rect(0, 0, width, 0);
    if (f.s.bot_active) return snapHeight(c.scale, try botBubble(f, g, seg_idx, area, false) + gap);
    if (try selectedChoices(c, f.store.timeline, &s.ask_replies, g.start)) |choices| return snapHeight(c.scale, try choiceRow(f, area, choices, false) + gap);
    if (inputEntry(entry)) {
        const bh = (try measureUserBubbleHeight(f, width, g.key, entry)) orelse return null;
        return snapHeight(c.scale, bh + gap);
    }
    if (g.kind == .tools) {
        var h = toolHeight(f, g);
        if (entry.Attachments) |files| h += try attachments(f, b.keyId(g.key, "attachments"), area, files, false, false);
        return snapHeight(c.scale, h + gap);
    }
    if (g.kind == .plan) {
        var h: f32 = 32;
        if (try plans.parsePlan(c.temp(), planEntry(entry))) |parsed_plan| {
            var plan = parsed_plan;
            plan.run_cancelled = planRunCancelled(f, g.start);
            h = try plans.measureCard(f, g.key, area, plan, s.plan_expanded.contains(g.key));
        }
        if (entry.Attachments) |files| h += try attachments(f, b.keyId(g.key, "attachments"), area, files, false, false);
        return snapHeight(c.scale, h + gap);
    }
    if (g.kind == .reasoning) {
        const open = stepOpen(f, g);
        const progress = s.turnFoldProgress(g.key, open);
        var h: f32 = 24;
        if (progress > 0.001) {
            const src = try reasoningSource(f, g);
            const pacer_shown: usize = if (g.live or s.streams.contains(g.key)) (try paced(f, g, src)).shown else src.len;
            const doc = try document(f, g.key, src[0..pacer_shown]);
            const prose_h = try ReasoningProse.init(f, g, doc, width).measure();
            try s.disclosure_heights.put(f.s.allocator, g.key, prose_h);
            h = 24 + 2 * progress + s.reasoningHeight(g.key, prose_h, progress);
        }
        if (entry.Attachments) |files| {
            h += try attachments(f, b.keyId(g.key, "attachments"), area, files, false, false);
        }
        return snapHeight(c.scale, h + gap);
    }
    if (g.kind == .entry) {
        var h: f32 = 0;
        if (b.same(entry.Kind, "changes")) {
            const files = try diffs.parseTurnChangesWithHistory(c.temp(), entry, f.store.timeline, b.fallback(f.thread.Worktree, f.project.Path));
            h = try diffs.measureTurnSummary(f, g.key, area, files, try diffs.Summary.parse(c.temp(), entry), &s.diff_files_expanded);
        } else if (b.same(entry.Kind, "diagnostic")) {
            var layout_ref = try c.text.layoutLinesReadOnly(c.temp(), entry.Text, .{ .px = 12.5 * c.scale }, @max(1, width - 44) * c.scale, .word, false);
            defer layout_ref.deinit();
            h = @max(36, layout_ref.get().metrics.height / c.scale + 28);
        } else if (ask_card.isAsyncUserInputEvent(entry)) {
            h = 28;
        } else if (b.same(entry.Kind, "hook")) {
            var detail_h: f32 = 0;
            const detail_text = b.fallback(entry.OutputTail, b.fallback(entry.OutputHead, entry.Text));
            if (s.hooks_expanded.contains(g.key) and detail_text.len > 0) {
                var layout_ref = try c.text.layoutLinesReadOnly(c.temp(), detail_text, .{ .px = 11.5 * c.scale, .mono = true }, @max(1, width - 32) * c.scale, .word, false);
                defer layout_ref.deinit();
                detail_h = layout_ref.get().metrics.height / c.scale + 16;
            }
            h = 30 + detail_h;
        } else if (b.same(entry.Kind, "result") and (b.contains(entry.Status, "fail") or b.contains(entry.Status, "err") or b.contains(entry.Status, "interrupt") or b.contains(entry.Status, "cancel"))) {
            h = try measureRecoveryBarHeight(f, width, entry.RunID, entry.Runtime, entry.Status, entry.Text);
        } else {
            if (!g.superseded and (g.live or g.activity_footer or s.streams.contains(g.key))) return null;
            const doc = try cachedDocument(f, g.key, b.fallback(entry.Text, entry.Title), !g.live);
            h = if (!g.omit_avatar) 28 else 0;
            h += try measureReply(f, g.key, doc, area);
            h += try receiptHeight(f, g, area, false);
        }
        if (entry.Attachments) |files| {
            h += try attachments(f, b.keyId(g.key, "attachments"), area, files, false, false);
        }
        return snapHeight(c.scale, h + gap);
    }
    return null;
}

// A visible stream advances on every paint. If it scrolls out of view for
// 1.5 s, the pacer would otherwise jump straight to the received length and
// force the returning frame to lay out the entire backlog. Use existing
// frames to extend only an already mounted reply. Leave the row height and
// the reader's scroll anchor alone until the normal visible pass.
fn advanceHiddenReply(f: *b.Frame, width: f32, tail: Segment) !void {
    const s = &f.s.timeline;
    if (tail.kind != .entry or !tail.live or tail.key != s.markdown.streaming_key or
        tail.start >= f.store.timeline.len or !s.streams.contains(tail.key)) return;
    const entry = f.store.timeline[tail.start];
    if (!b.same(entry.Kind, "assistant")) return;
    const cached = s.docs.getPtr(tail.key) orelse return;
    if (cached.content != .owned) return;
    const prev = cached.content.owned.source.len;
    const shown = (try paced(f, tail, entry.Text)).shown;
    // A replacement, a cold document or a large discontinuity belongs to
    // the visible pass. Avoid speculative reflow of an entire document.
    if (prev == 0 or shown <= prev or shown - prev > 4096 or
        !std.mem.startsWith(u8, entry.Text, cached.content.owned.source)) return;
    const doc = try document(f, tail.key, entry.Text[0..shown]);
    _ = try measureReply(f, tail.key, doc, rect(0, 0, width, 0));
}

test "a hidden growing reply extends layout once per frame without painting or changing the scroll anchor" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const c = try b.C.init(a, null);
    defer c.deinit();
    const group = "First.\n\nSecond.\n\nThird.\n\nFourth.\n\n";
    const prefix = group ++ group ++ group;
    const text = prefix ++ "追加一段。\n\nMore text.";
    const entries = [_]b.p.Entry{.{ .Kind = "assistant", .Text = text }};
    store.timeline = &entries;
    var f = b.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
    const s = &work.timeline;
    const g = Segment{ .key = 982, .start = 0, .end = 1, .live = true };
    s.markdown.streaming_key = g.key;
    try c.beginFrame(800, 600, 1, 1);
    try advanceHiddenReply(&f, 480, g);
    try t.expectEqual(0, s.docs.count());
    const doc = try document(&f, g.key, prefix);
    _ = try measureReply(&f, g.key, doc, rect(0, 0, 480, 0));
    const settled = s.markdown.doc_layouts.get(g.key).?.settled_blocks;
    try s.streams.put(a, g.key, .{ .shown = prefix.len, .last_at = 0 });
    store.dirty_chat += 1;
    const before = c.needsFrame();
    try advanceHiddenReply(&f, 480, g);
    try t.expect(s.markdown.doc_layouts.get(g.key).?.settled_blocks > settled);
    try t.expectEqual(c.serial, s.streams.get(g.key).?.stepped_serial);
    const shown = s.streams.get(g.key).?.shown;
    try t.expectEqual(shown, (try paced(&f, g, text)).shown);
    try t.expectEqual(before, c.needsFrame());
    try t.expectEqual(0, c.scene.items.items.len);
    try t.expectEqual(0, s.row_heights.count());
    try t.expect(s.reply_wrap == null and s.reply_intro == null);
    _ = try c.finishFrame(false);
}

fn measureListRow(fr: *b.Frame, w_dip: f32, tp: f32, tot: usize, ho: usize, list_idx: usize, rem: *usize, skip_folding_child: bool, anchor_bottom_if_clipped: bool) !void {
    if (rem.* == 0 or list_idx < ho) return;
    const seg_idx = list_idx - ho;
    if (seg_idx >= tot) return;
    const st = &fr.s.timeline;
    const g = st.segments.items[seg_idx];
    if (st.row_heights.contains(g.key)) return;
    if (skip_folding_child and g.parent_turn != 0 and st.turn_folds.contains(g.parent_turn)) return;
    if (try measureSegmentContentHeight(fr, w_dip, seg_idx, tot)) |content_h| {
        const row_top: f32 = if (list_idx == 0) tp else 0;
        const height: f64 = content_h + row_top;
        try st.row_heights.put(fr.s.allocator, g.key, content_h);
        if (anchor_bottom_if_clipped and !st.list.following_bottom and st.list.grab_fraction == null and
            st.list.rowOffset(list_idx) < st.list.scroll_y and st.list.rowOffset(list_idx + 1) > st.list.scroll_y)
        {
            const diff = height - st.list.rowHeight(list_idx);
            st.list.applyRowMeasurement(list_idx, height, diff);
        } else {
            measureHistoryRow(st, list_idx, height, fr.c.scale);
        }
        rem.* -= 1;
    }
}

/// Pre-measure actively folding steps and unmeasured history rows around the viewport
/// (especially strictly above scroll_y) so scrolling up and step folding stay anchor-locked
/// with zero 1-frame jump or paint_offset shift.
fn premeasureAroundViewport(f: *b.Frame, width: f32, viewport_h: f32, top_pad: f32, total: usize) !void {
    const s = &f.s.timeline;
    const c = f.c;
    const hist_off: usize = @intFromBool(s.history_slot);
    if (total == 0) return;

    // 1. Always pre-update any segment actively animating its fold (e.g. auto-folded reasoning/tools)
    //    regardless of following_bottom or position in the timeline.
    if (s.turn_folds.count() > 0) {
        for (0..total) |seg_idx| {
            const g = s.segments.items[seg_idx];
            if (!s.turn_folds.contains(g.key)) continue;
            if (try measureSegmentContentHeight(f, width, seg_idx, total)) |content_h| {
                const list_idx = seg_idx + hist_off;
                const row_top: f32 = if (list_idx == 0) top_pad else 0;
                try s.row_heights.put(f.s.allocator, g.key, content_h);
                s.list.updateItemHeight(list_idx, content_h + row_top);
            }
        }
    }

    // 2. Pre-measure unmeasured rows inside the viewport and in an overscan buffer above/below
    //    so upward scrolling hits exact cached heights before rows enter the screen.
    s.list.setViewportHeight(viewport_h);
    const vis = s.list.visibleRange(viewport_h, 0);
    if (!f.s.bot_active and !s.list.following_bottom and vis.last <= total - 1 + hist_off) {
        try advanceHiddenReply(f, width, s.segments.items[total - 1]);
    }
    var budget: usize = 24;

    // Walk from the anchored edge using the heights we just measured. For a
    // page of long Markdown replies the estimate can fit dozens of rows even
    // when the actual viewport contains just one or two.
    var first = vis.first;
    var last = vis.last;
    if (s.list.following_bottom and s.list.scroll_y == s.list.maxScroll()) {
        first = last;
        var covered: f64 = 0;
        while (first > 0 and budget > 0 and covered < viewport_h) {
            first -= 1;
            try measureListRow(f, width, top_pad, total, hist_off, first, &budget, false, false);
            covered += s.list.rowHeight(first);
        }
    } else {
        last = first;
        var y = vis.first_y - s.list.scroll_y;
        while (last < s.list.itemCount() and budget > 0 and y < viewport_h) : (last += 1) {
            try measureListRow(f, width, top_pad, total, hist_off, last, &budget, false, false);
            y += s.list.rowHeight(last);
        }
    }
    // Skip speculative offscreen measurement while stationary (idle hold,
    // scrollbar fade, hover, or 1 Hz timer ticks) so a stationary or fading
    // scrollbar never visibly twitches after scrolling stops.
    const idle_stationary = !s.list.isActivelyScrolling() and (s.list.holdRemaining() > 0 or s.list.isFadingScrollbar() or s.painted_scroll_y == s.list.scroll_y);
    if (idle_stationary) return;
    // Spread speculative work across refreshes. Never spend a whole frame
    // measuring an offscreen page or scanning to a distant wheel target.
    budget = @min(budget, @max(2, 480 / c.refreshRate()));
    const over = s.list.visibleRange(viewport_h, @max(960, viewport_h));
    // Rows strictly above the viewport next (nearest to top edge first) so anchor_shift keeps screen locked.
    var above_idx = first;
    while (above_idx > over.first and budget > 0) {
        above_idx -= 1;
        try measureListRow(f, width, top_pad, total, hist_off, above_idx, &budget, false, false);
    }
    // Rows just below the viewport last.
    while (last < over.last and budget > 0) : (last += 1) {
        try measureListRow(f, width, top_pad, total, hist_off, last, &budget, false, false);
    }
}

/// Runs inside `virtualListViewWithOptions` right after this frame's wheel,
/// trackpad, keyboard, thumb-drag and momentum updates, BEFORE computing the
/// final painted window, painting rows, or painting the scrollbar.
fn beforePaintList(c: *b.C, r: b.R, list: *b.core.virtual_list.VirtualList, padding: f32) !void {
    const f = b.Frame.get(c);
    const s = &f.s.timeline;
    const ctx = s.paint_window_ctx;
    if (ctx.total == 0) return;
    const hist_off: usize = @intFromBool(s.history_slot);
    const width = b.columnWidth(r);
    const scrolling_up = s.painted_scroll_y != null and list.scroll_y < s.painted_scroll_y.?;
    const above_pad = (if (list.scroll_y > 0) ctx.paint_above else 0) + chat_overscan + padding;
    const below_pad = (if (list.scroll_y < list.maxScroll()) ctx.paint_below else 0) + chat_overscan + padding;
    var budget: usize = 24;
    const start_win = list.visibleRange(r.h, above_pad);
    const vis = list.visibleRange(r.h, 0);
    // Measure newly exposed rows strictly above scroll_y nearest-first so
    // anchor preservation keeps the viewport steady before painting.
    var up = vis.first;
    while (up > start_win.first and budget > 0) {
        up -= 1;
        try measureListRow(f, width, ctx.top_pad, ctx.total, hist_off, up, &budget, true, false);
    }
    const vis_after = list.visibleRange(r.h, 0);
    const end_win = list.visibleRange(r.h, below_pad);
    const limit = @min(list.itemCount(), end_win.last);
    var down = vis_after.first;
    var covered: f64 = vis_after.first_y - list.scroll_y;
    while (down < limit and budget > 0 and covered < r.h + below_pad) : (down += 1) {
        try measureListRow(f, width, ctx.top_pad, ctx.total, hist_off, down, &budget, true, scrolling_up and down == vis_after.first);
        covered += list.rowHeight(down);
    }
    // HasOlder says nothing about the height of the missing rows once tools
    // fold. Only align a partial page to a *known* end of the conversation.
    if (ctx.full_height) |height| {
        if (list.following_bottom) s.paint_offset = @floatCast(@max(0, @min(height, r.h) - list.totalHeight()));
    }
}

// Pre-measure active streaming tail rows (reasoning + assistant), live unfold
// status, and queued bubbles before virtualListView computes scroll_y so rows
// below streaming output never jump down 1 frame and snap back up the next.
fn measureLiveTail(f: *b.Frame, width: f32, failed_run: ?b.p.Run, has_recovery: bool, top_pad: f32, total: usize, approval_end: usize, async_end: usize, recovery_end: usize, now_end: usize, queue_end: usize) !void {
    const s = &f.s.timeline;
    const c = f.c;
    const hist_off: usize = @intFromBool(s.history_slot);

    if (s.reply_intro) |intro| {
        // Restore the measured heights before applying a new moving edge.
        var i = intro.edge;
        while (i < @min(intro.end, total)) : (i += 1) {
            if (s.row_heights.get(s.segments.items[i].key)) |height| s.list.updateItemHeight(i + hist_off, height);
        }
        s.reply_intro = null;
    }
    if (s.reply_wrap) |wrap| {
        if (!s.list.following_bottom or total == 0 or s.segments.items[total - 1].key != wrap.key) s.reply_wrap = null;
    }
    if (f.s.bot_active and total > 0) {
        const start_i = total -| 2;
        const last_live = s.segments.items[total - 1].live or s.arrival_times.contains(s.segments.items[total - 1].key);
        if (last_live or s.show_now) {
            for (start_i..total) |i| {
                const h = (try measureSegmentContentHeight(f, width, i, total)) orelse continue;
                try s.row_heights.put(f.s.allocator, s.segments.items[i].key, h);
                s.list.updateItemHeight(i + hist_off, h + (if (i == 0) top_pad else 0));
            }
        }
    }
    if (!f.s.bot_active and s.list.following_bottom and total > 0) {
        const start_seg = total -| s.measured_tail.len;
        for (start_seg..total) |seg_idx| {
            const slot_i = seg_idx - start_seg;
            const g = s.segments.items[seg_idx];
            if (g.start >= f.store.timeline.len) continue;
            const entry = f.store.timeline[g.start];
            const is_reasoning = g.kind == .reasoning;
            const is_assistant = g.kind == .entry and b.same(entry.Kind, "assistant");
            const is_tools = g.kind == .tools;
            if (!is_reasoning and !is_assistant and !is_tools) continue;
            if (is_assistant and !g.activity_footer and g.key != s.markdown.streaming_key and !s.streams.contains(g.key)) continue;

            const list_idx = seg_idx + hist_off;
            const row_top: f32 = if (list_idx == 0) top_pad else 0;
            const gap = semanticGap(f, s, seg_idx, total);

            if (is_tools) {
                var tools_animating = false;
                for (s.tool_arrivals.values()) |arrival| {
                    if (arrival.group == g.key and !arrival.finished(c.now)) {
                        tools_animating = true;
                        break;
                    }
                }
                if (!tools_animating) {
                    for (s.tool_flips.values()) |flip| {
                        if (flip.group == g.key and !flip.finished(c.now)) {
                            tools_animating = true;
                            break;
                        }
                    }
                }
                if (tools_animating and !c.paused()) c.animate();
                const th = toolHeight(f, g);
                const content_h = snapHeight(c.scale, th + gap);
                try s.row_heights.put(f.s.allocator, g.key, content_h);
                s.list.updateItemHeight(list_idx, content_h + row_top);
                continue;
            }

            if (is_reasoning) {
                const open = stepOpen(f, g);
                const progress = s.turnFoldProgress(g.key, open);
                const folding = s.turn_folds.contains(g.key);
                const shows_body = progress > 0.001;
                const src = if (shows_body) try reasoningSource(f, g) else "";
                const pacer_shown: usize = if (shows_body) (try paced(f, g, src)).shown else 0;
                const stamp = ReplyMeasure{
                    .shown = pacer_shown,
                    .revision = f.store.dirty_chat,
                    .key = g.key,
                    .width = width,
                    .font_size = f.s.chat_font_size,
                    .scale = c.scale,
                    .live = g.live,
                    .revealing = false,
                    .omit_avatar = g.omit_avatar,
                    .open = open,
                    .top_pad = row_top,
                    .gap = gap,
                    .has_usage = false,
                    .kind = .reasoning,
                };
                const wrap = g.live and seg_idx + 1 == total and progress == 1 and !folding;
                const cached = !folding and s.measured_tail[slot_i] != null and std.meta.eql(s.measured_tail[slot_i].?, stamp);
                const have_wrap = s.reply_wrap != null and s.reply_wrap.?.key == g.key;
                if (cached and (!wrap or (have_wrap and !s.reply_wrap.?.height.active))) continue;
                var h: f32 = 24;
                if (cached and have_wrap) {
                    h = s.reply_wrap.?.advance(f);
                } else if (shows_body) {
                    const doc = try document(f, g.key, src[0..pacer_shown]);
                    const prose_h = try ReasoningProse.init(f, g, doc, width).measure();
                    if (wrap) {
                        ReplyWrap.measure(s, stamp, prose_h, 26);
                        h = s.reply_wrap.?.advance(f);
                    } else {
                        h = 24 + 2 * progress + s.reasoningHeight(g.key, prose_h, progress);
                        if (have_wrap) s.reply_wrap = null;
                    }
                }
                if (entry.Attachments) |files| {
                    h += try attachments(f, b.keyId(g.key, "attachments"), rect(0, 0, width, 0), files, false, false);
                }
                const content_h = snapHeight(c.scale, h + gap);
                try s.row_heights.put(f.s.allocator, g.key, content_h);
                s.list.updateItemHeight(list_idx, content_h + row_top);
                s.measured_tail[slot_i] = stamp;
            } else {
                const pacer = try paced(f, g, entry.Text);
                const revealing = pacer.active(c.now);
                const has_usage = !g.live and !g.activity_footer and !revealing and s.markdown.streaming_key != g.key and s.usage.contains(g.start);
                const finish = ReplyFinish.sample(f, g, revealing, has_usage);
                const stamp = ReplyMeasure{
                    .shown = pacer.shown,
                    .revision = f.store.dirty_chat,
                    .key = g.key,
                    .width = width,
                    .font_size = f.s.chat_font_size,
                    .scale = c.scale,
                    .live = g.activity_footer,
                    .revealing = revealing,
                    .omit_avatar = g.omit_avatar,
                    .open = true,
                    .top_pad = row_top,
                    .gap = gap,
                    .has_usage = has_usage,
                    .finishing = finish.incoming < 1,
                    .kind = .entry,
                };
                const cached = if (s.measured_tail[slot_i]) |old| std.meta.eql(old, stamp) else false;
                // A completed run may still have paced text waiting to appear.
                const at_tail = seg_idx + 1 == total and (g.activity_footer or revealing or stamp.finishing);
                if (cached and !at_tail) continue;
                const measured = if (cached and s.reply_wrap != null and s.reply_wrap.?.key == g.key) blk: {
                    // Advance on animation-only frames without laying out Markdown again.
                    const wrap = &s.reply_wrap.?;
                    if (!wrap.height.active and !stamp.finishing) continue;
                    break :blk wrap.advance(f) + finish.height(wrap.footer);
                } else blk: {
                    const doc = try cachedDocument(f, g.key, entry.Text[0..pacer.shown], !g.live and !revealing and pacer.shown == entry.Text.len);
                    const area = rect(0, 0, width, 0);
                    const prose = try measureReply(f, g.key, doc, area);
                    var extra: f32 = if (!g.omit_avatar) 28 else 0;
                    const footer: f32 = if (g.activity_footer) activity_height else if (!g.live and !revealing) try receiptHeight(f, g, area, false) else 0;
                    if (entry.Attachments) |files| {
                        extra += try attachments(f, b.keyId(g.key, "attachments"), area, files, false, false);
                    }
                    if (!at_tail) {
                        if (s.reply_wrap != null and s.reply_wrap.?.key == g.key) s.reply_wrap = null;
                        break :blk extra + prose + finish.height(footer);
                    }
                    ReplyWrap.measure(s, stamp, prose, extra);
                    s.reply_wrap.?.footer = footer;
                    break :blk s.reply_wrap.?.advance(f) + finish.height(footer);
                };
                const content_h = snapHeight(c.scale, measured + gap);
                try s.row_heights.put(f.s.allocator, g.key, content_h);
                s.list.updateItemHeight(list_idx, content_h + row_top);
                s.measured_tail[slot_i] = stamp;
            }
        }
        s.reply_intro = ReplyIntro.layout(f, start_seg, total, hist_off);
    }

    if (s.show_now and f.run != null) {
        const now_i = recovery_end;
        const now_idx = now_i + hist_off;
        const row_top: f32 = if (now_idx == 0) top_pad else 0;
        const now_h = nowRowHeight(f) * statusProgress(f, null);
        const content_h = snapHeight(c.scale, now_h + 14);
        const nk = rowKeyFor(f, s, failed_run, has_recovery, now_idx, total, approval_end, async_end, recovery_end, now_end, queue_end);
        try s.row_heights.put(f.s.allocator, nk, content_h);
        s.list.updateItemHeight(now_idx, content_h + row_top);
    }

    if (queue_end > now_end and !(s.queue_collapsed and s.queued_runs.items.len > 1)) {
        const runs = f.snap.Runs orelse &.{};
        for (s.queued_runs.items, 0..) |run_idx, q_idx| {
            if (run_idx >= runs.len) continue;
            const run = runs[run_idx];
            if (s.queue_edit.isEditing(run.ID) or s.queue_edit.isExiting(run.ID)) continue;
            const i = now_end + q_idx;
            const list_idx = i + hist_off;
            const row_top: f32 = if (list_idx == 0) top_pad else 0;
            const row_gap: f32 = if (i + 1 < queue_end) 10 else 6;
            const qh = try measureQueuedItemHeight(f, run, width);
            const content_h = snapHeight(c.scale, qh + row_gap);
            const qk = b.keyId(b.id("chat.row.queue"), run.ID);
            try s.row_heights.put(f.s.allocator, qk, content_h);
            s.list.updateItemHeight(list_idx, content_h + row_top);
        }
    }
}

fn paintArchivedBanner(f: *b.Frame, r: b.R) !void {
    const c = f.c;
    const p = c.palette;
    const bar = rect(r.x + 12, r.y + 4, @max(0, r.w - 24), 36);
    try c.border(bar, 12, b.ui.theme.withAlpha(p.warning, 0.10), b.ui.theme.withAlpha(p.warning, 0.28), 1);
    try c.icon(.archive, rect(bar.x + 12, bar.y + (bar.h - 14) / 2, 14, 14), p.warning);
    if (f.s.machines.host != null) return c.labelWeight(bar.inset(.{ .left = 34 }), f.s.tr("Archived session", "已归档会话"), 12.5, .medium, p.text, false);
    const btn_lbl = f.s.tr("Unarchive", "取消归档");
    const btn_w = @ceil(44 + try b.textWidth(c, btn_lbl, 12, b.weight(560)));
    const btn_r = rect(bar.right() - btn_w - 6, bar.y + (bar.h - 28) / 2, btn_w, 28);
    if ((try w.button(c, b.id("chat.unarchive"), btn_r, .{ .label = btn_lbl, .leading = .rotate_ccw, .variant = .secondary })).clicked) {
        try f.emit(.{ .unarchive_thread = .{ .ThreadID = f.thread.ID } });
    }
    try c.labelWeight(rect(bar.x + 34, bar.y, @max(0, btn_r.x - bar.x - 42), bar.h), f.s.tr("This session is archived.", "此会话已归档，可随时恢复。"), 12.5, .medium, p.text, false);
}

// The list accepts wheel events across the pane, but the messages occupy a
// centered column. Keep the texture width stable across rows. Include any
// painted overflow (shadows, wide attachments, etc.) before dropping a gutter.
fn scrollColumn(scene: *const b.ui.scene.Scene, first: usize, end: usize, view: b.ui.scene.Box, pane: b.R, scale: f32) b.ui.scene.Box {
    const gutter: i32 = @intFromFloat(@floor(@max(0, (pane.w - b.columnWidth(pane)) * 0.5 - 48) * scale));
    if (gutter == 0) return view;
    var column = view;
    column.left += gutter;
    column.right -= gutter;
    for (scene.items.items[first..end]) |it| {
        const area = it.area.intersect(view);
        if (area.empty()) continue;
        column.left = @min(column.left, area.left);
        column.right = @max(column.right, area.right);
    }
    return column;
}

test "scroll texture skips wide gutters but includes overflowing row pixels" {
    const Box = b.ui.scene.Box;
    var scene = b.ui.scene.Scene.init(std.testing.allocator, 3200, 1500, @splat(0));
    defer scene.deinit();
    const pane = rect(0, 0, 1600, 750);
    const view = Box.full(3200, 1500);
    try scene.box(.{ 0, 0, 3200, 1500 }, 0, @splat(1)); // stationary background
    try scene.box(.{ 820, 50, 1560, 50 }, 0, @splat(1));
    const initial = scrollColumn(&scene, 1, 2, view, pane, 2);
    try std.testing.expectEqual(@as(i32, 1752), initial.right - initial.left);
    try scene.box(.{ 680, 90, 2120, 100 }, 0, @splat(1));
    const overflow = scrollColumn(&scene, 1, 3, view, pane, 2);
    try std.testing.expectEqual(scene.items.items[2].area.left, overflow.left);
    try std.testing.expectEqual(scene.items.items[2].area.right, overflow.right);
    const small = Box.full(800, 600);
    try std.testing.expectEqual(small, scrollColumn(&scene, 1, 3, small, rect(0, 0, 640, 480), 1.25));
}

const chat_overscan = 26;

// Replacing a height estimate above the last painted overscan shifts every
// cached row and the scroll anchor together. Express the cache coordinates
// relative to that shift, without changing the list's scroll physics.
fn measureHistoryRow(s: *State, index: usize, height: f64, scale: f32) void {
    if (@import("builtin").os.tag != .macos) return s.list.updateItemHeight(index, height);
    const y = s.list.scroll_y;
    const delta = height - s.list.rowHeight(index);
    const pixels = delta * scale;
    const outside = s.painted_scroll_y == y and delta != 0 and @round(pixels) == pixels and
        s.list.rowOffset(index + 1) + chat_overscan < y;
    s.list.updateItemHeight(index, height);
    if (outside and s.list.scroll_y == y + delta) {
        // Several height estimates can be resolved in the same frame. Move
        // both references with the anchor so the next measurement still
        // sees the same viewport. Wheel input moves only the list itself.
        s.scroll_cache_origin += delta;
        s.painted_scroll_y = s.list.scroll_y;
    }
}

fn measurePaintedRow(s: *State, change: SizeChange) void {
    const before = s.list.scroll_y;
    s.list.applyRowMeasurement(change.index, change.height, change.anchor);
    if (change.anchor != 0 and !s.list.following_bottom) {
        // This frame already includes the adjusted origin. The next wheel
        // event should move the ring by the user's input alone.
        s.scroll_cache_origin += s.list.scroll_y - before;
        s.painted_scroll_y = s.list.scroll_y;
    }
}

test "only whole pixel measurements above the painted rows preserve the scroll cache" {
    if (@import("builtin").os.tag != .macos) return;
    const a = std.testing.allocator;
    var s = try State.init(a);
    defer s.deinit(a);
    s.list.setStickToBottom(false);
    s.list.setViewportHeight(210);
    try s.list.setItemCount(60);
    s.list.scrollTo(450);
    s.painted_scroll_y = s.list.scroll_y;
    const height = s.list.totalHeight();
    measureHistoryRow(&s, 2, 102.5, 2);
    try std.testing.expectEqual(58.5, s.scroll_cache_origin);
    try std.testing.expectEqual(height, s.list.totalHeight() - s.scroll_cache_origin);
    try std.testing.expectEqual(450, s.list.scroll_y - s.scroll_cache_origin);
    s.painted_scroll_y = s.list.scroll_y;
    measureHistoryRow(&s, 9, 48, 2); // Ends inside overscan
    s.painted_scroll_y = s.list.scroll_y;
    measureHistoryRow(&s, 1, 63.25, 2); // Half a device pixel
    s.painted_scroll_y = s.list.scroll_y;
    measureHistoryRow(&s, 11, 46, 2); // Visible row
    try std.testing.expectEqual(58.5, s.scroll_cache_origin);
}

test "consecutive history measurements keep the same painted rows until real input moves them" {
    if (@import("builtin").os.tag != .macos) return;
    const a = std.testing.allocator;
    var s = try State.init(a);
    defer s.deinit(a);
    s.list.setStickToBottom(false);
    s.list.setViewportHeight(210);
    try s.list.setItemCount(60);
    s.list.scrollTo(450);
    s.painted_scroll_y = s.list.scroll_y;
    measureHistoryRow(&s, 3, 102.5, 2);
    measureHistoryRow(&s, 2, 25, 2);
    measureHistoryRow(&s, 1, 98, 2);
    try std.testing.expectEqual(450, s.list.scroll_y - s.scroll_cache_origin);
    try std.testing.expectEqual(s.painted_scroll_y.?, s.list.scroll_y);
    const origin = s.scroll_cache_origin;
    s.list.scrollTo(s.list.scroll_y - 19);
    measureHistoryRow(&s, 0, 84, 2);
    try std.testing.expectEqual(origin, s.scroll_cache_origin);
    try std.testing.expect(s.painted_scroll_y.? != s.list.scroll_y);
}

pub fn paint(f: *b.Frame, pane: b.R, bottom_inset: f32, plan_visible: bool, history_anchor: ?Anchor) !void {
    return paintWithHeader(f, pane, 0, bottom_inset, plan_visible, history_anchor);
}

pub fn paintWithHeader(f: *b.Frame, pane: b.R, top_inset: f32, bottom_inset: f32, plan_visible: bool, history_anchor: ?Anchor) !void {
    const c = f.c;
    const s = &f.s.timeline;
    s.releaseBubbleLayouts();
    s.wanted_details = .empty;
    const p = c.palette;
    const failed_run = failedRunFor(f);
    const has_recovery = failed_run != null and !(s.segments.items.len > 0 and s.segments.items[s.segments.items.len - 1].start < f.store.timeline.len and b.same(f.store.timeline[s.segments.items[s.segments.items.len - 1].start].Kind, "result"));
    const q_rows = queueRowCount(s);
    const count = s.segments.items.len + @as(usize, @intFromBool(has_recovery)) + @as(usize, @intFromBool(s.show_now)) + q_rows;
    const has_docked_asks = s.approvals.items.len > 0 or s.async_asks.items.len > 0 or s.ask.hasExiting();

    // An empty chat still needs a stable backdrop while a sidebar spinner is moving.
    if (b.ui.gpu.tracks_drawables and count == 0 and c.scene.moving_column != null and c.scene.scroll_base == null)
        c.scene.scroll_base = c.scene.items.items.len;

    // Centered New Session Canvas uses the full pane around the centered composer dock.
    if (count == 0 and !has_docked_asks and !f.store.has_older and b.composer.isNewSessionCanvas(f)) {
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
    const top_pad: f32 = if (plan_visible) 30 else 16;
    const r = rect(pane.x, pane.y + archived_h, pane.w, @max(0, pane.h - bottom_inset - archived_h));
    if (r.isEmpty()) return;
    s.shapes.begin(c.serial);
    s.rows_painted = 0;
    s.paint_offset = 0;
    s.measurements.clearRetainingCapacity();
    if (count == 0 and !f.store.has_older) {
        try s.list.setItemCount(0);
        s.row_keys.clearRetainingCapacity();
        if (f.store.timeline_pending) {
            if (!s.waitingForHistory(c) and f.store.connected) {
                try c.label(rect(r.x, r.y + (r.h - 22) / 2, r.w, 22), f.s.tr("Loading conversation…", "正在加载会话…"), 13, p.text_muted, true);
            }
        } else if (!has_docked_asks) {
            if (f.s.bot_active) try b.bot.welcome(f, r) else if (f.s.machines.host == null) try welcome(f, r);
        }
        if (!f.s.bot_active and s.navigator.markers.items.len > 0) {
            try b.chat_navigator.handleInput(f, r);
            try b.chat_navigator.paint(f, r);
        }
    } else {
        const total = s.segments.items.len;
        const approval_end = total;
        const async_end = total;
        const recovery_end = async_end + @as(usize, @intFromBool(has_recovery));
        const now_end = recovery_end + @as(usize, @intFromBool(s.show_now));
        const queue_end = now_end + q_rows;
        const tail = count + @as(usize, @intFromBool(s.history_slot));
        const col_w = b.columnWidth(r);
        const sig = layoutSig(col_w, f.s.chat_font_size, c.scale);
        const layout_changed = s.layout_sig != sig;
        var active_anchor = history_anchor;
        if (layout_changed) {
            if (active_anchor == null and !s.list.following_bottom and s.list.itemCount() > 0) {
                const first_vis = @max(@as(usize, @intFromBool(s.history_slot)), s.list.visibleRange(r.h, 0).first);
                if (first_vis < s.list.itemCount()) {
                    active_anchor = .{
                        .index = first_vis,
                        .offset = s.list.rowOffset(first_vis) - s.list.scroll_y,
                        .pending_scroll = s.list.target_y - s.list.scroll_y,
                    };
                }
            }
            s.layout_sig = sig;
            s.row_heights.clearRetainingCapacity();
            s.reasoning_heights.clearRetainingCapacity();
            s.measured_tail = @splat(null);
            s.reply_wrap = null;
            s.segment_keys_dirty = true;
        }
        try syncRowHeights(f, col_w, layout_changed, failed_run, has_recovery, top_pad, total, approval_end, async_end, recovery_end, now_end, queue_end, tail);
        if (active_anchor) |anchor| anchor.restore(&s.list);
        try premeasureAroundViewport(f, col_w, r.h, top_pad, total);
        try measureLiveTail(f, col_w, failed_run, has_recovery, top_pad, total, approval_end, async_end, recovery_end, now_end, queue_end);
        layoutTurnFolds(f, col_w, c.scale, r.h);
        if (active_anchor) |anchor| anchor.restore(&s.list);
        b.chat_navigator.resolvePendingJump(f);
        const idle_history = total != 0 and !s.history_slot and !has_docked_asks and !has_recovery and !s.show_now and
            q_rows == 0 and f.run == null and !f.s.bot_active and f.s.machines.host == null;
        var full_height: ?f64 = null;
        if (idle_history and f.store.has_older and s.list.following_bottom and s.list.totalHeight() < r.h) {
            if (SessionHeights.keyFor(f)) |key| full_height = s.session_heights.get(key);
            // Keep an unknown tail offscreen only while its first read is
            // pending. A slow read falls back to the regular top inset.
            const reading = f.store.connected and (f.store.bootstrap_hydrated or f.store.refresh_snapshot or
                f.store.pending_snapshot != null or f.store.loading_older);
            if (full_height == null and s.painted_scroll_y == null and reading and s.waitingForHistory(c)) return;
        }
        s.loading_since = null;
        const list_first_item = c.scene.items.items.len;
        b.chat_navigator.advance(f);
        if (!f.s.bot_active) try b.chat_navigator.handleInput(f, r);
        s.history_moving = false;
        s.live_row_painted = false;
        if (s.history_arrivals.count() != 0 and !motionAllowed(f)) s.history_arrivals.clearRetainingCapacity();
        var rows_end: usize = list_first_item;
        var row_clip: usize = undefined;
        var paint_rect: b.R = r;
        try handleQueueDrag(f);
        s.queue_drag.slot_rects = @splat(.{});
        s.queue_drag.slot_count = 0;
        var incoming_scroll = false;
        for (c.events.items) |ev| {
            if (ev.target == b.id("chat.list") and ev.input == .scroll) {
                incoming_scroll = true;
                break;
            }
        }
        // Suppress row hover highlights & hover-reveal action buttons while actively scrolling
        // (matching native macOS scroll views) so buttons do not strobe at 120 Hz or invalidate scroll-blit.
        const suppress_row_hover = c.pressed == null and !c.selection.state.dragging and (s.list.isActivelyScrolling() or incoming_scroll or s.navigator.scroll != null);
        s.suppress_row_hover = suppress_row_hover;
        defer s.suppress_row_hover = false;
        const saved_hovered = c.hovered;
        if (suppress_row_hover) c.hovered = null;
        const regions_before = c.layer.regions.items.len;
        const paint_above = if (archived_h == 0) top_inset else 0;
        s.paint_window_ctx = .{
            .top_pad = top_pad,
            .paint_above = paint_above,
            .paint_below = bottom_inset,
            .full_height = full_height,
            .total = total,
        };
        {
            defer if (suppress_row_hover) {
                c.hovered = saved_hovered;
            };
            try w.virtualListViewWithOptions(c, b.id("chat.list"), r, &s.list, tail + 1, row, .{
                .before_paint = beforePaintList,
                // Paint scrolled rows behind the top translucent glass header and bottom floating editor
                // without moving the scroll endpoints or hit-test bounds.
                .paint_above = paint_above,
                .paint_below = bottom_inset,
                .paint_overscan = chat_overscan,
                .out_rows_end = &rows_end,
                .out_row_clip = &row_clip,
                .out_paint_rect = &paint_rect,
            });
        }
        try paintQueueDragOverlay(f, r);
        // The scroll offset includes wheel inertia, trackpad momentum, navigation and follow-tail
        // corrections. Keep all rows and the lens that reads them in paint order.
        // Without glass there is no later lens boundary to return to at rest.
        const scroll_changed = s.painted_scroll_y != null and s.painted_scroll_y.? != s.list.scroll_y;
        const actively_scrolling = s.list.isActivelyScrolling() or s.navigator.scroll != null;
        const arrivals = blk: {
            if (s.history_arrivals.count() != 0 or s.tool_arrivals.count() != 0 or s.tool_flips.count() != 0) break :blk true;
            var ait = s.arrival_times.valueIterator();
            while (ait.next()) |started| {
                if (c.now - started.* < 0.35) break :blk true;
            }
            break :blk false;
        };
        // The last fade frame can simply hide the thumb. Keep presenting
        // the mounted column across timer ticks without requesting a frame.
        const mounted = if (comptime @hasDecl(b.ui.gpu.Renderer, "hasChatLayers"))
            if (c.renderer) |renderer| renderer.hasChatLayers() else false
        else
            false;
        // A completed, scrollable conversation may be the first surface
        // shown after launch. Mount it once, without adding any wakeups.
        const retained = if (comptime @hasDecl(b.ui.gpu.Renderer, "canShareScrollBase"))
            if (c.renderer) |renderer| renderer.canShareScrollBase() and s.list.maxScroll() > 0.5 else false
        else
            false;
        const scroll_tail = b.ui.gpu.tracks_drawables and (s.list.scrollbar_alpha > 0 or mounted or retained);
        const streaming_auto_follow = s.list.following_bottom and
            (f.run != null or s.reply_wrap != null or s.live_row_painted) and
            (scroll_changed or s.list.scroll_y > 0.5);
        const live_scroll = (f.run != null or arrivals or s.reply_wrap != null or s.live_row_painted) and
            (actively_scrolling or incoming_scroll or !s.list.following_bottom or streaming_auto_follow);
        const track_bands = live_scroll or retained;
        // Keep the stationary chrome (FireFly plaid, radial washes, sidebar, header) frozen
        // behind the chat list across all disclosures, folds, inspections, hovers, and scrolls.
        // Auto-follow can advance the chat while the user's gesture still belongs to the sidebar.
        const sidebar = if (c.scene.scroll_blit) |blit| blit.sidebar else false;
        const side_scroll = sidebar and s.list.following_bottom;
        // The retained chat already has independent layers for the thread
        // list. Let the sidebar keep its blit if the chat cannot be mounted.
        const keep_chat = sidebar and retained;
        if (c.scene.scroll_blit == null or actively_scrolling or (scroll_changed and !side_scroll)) {
            if (rows_end > list_first_item or s.history_moving or p.glass_level <= 0.005 or scroll_changed or actively_scrolling)
                c.scene.scroll_base = list_first_item;
        }
        if ((scroll_changed or actively_scrolling or streaming_auto_follow or scroll_tail) and
            (keep_chat or (!side_scroll and c.scene.scroll_base == list_first_item)) and
            rows_end > list_first_item and
            !c.scroll_edge_fade and
            !s.queue_drag.active and
            !s.queue_edit.enter_tween.active and
            !s.queue_edit.exit_tween.active and
            !s.ask.isAnimating() and
            !s.history_moving and
            s.turn_folds.count() == 0 and
            s.reply_intro == null and
            s.launch == null and
            (live_scroll or (!arrivals and s.reply_wrap == null and s.measurements.items.len == 0 and !s.live_row_painted)))
        {
            const q = c.pixels(paint_rect);
            const sb_box = b.ui.scene.Box{
                .left = @intFromFloat(@floor(q[0])),
                .top = @intFromFloat(@floor(q[1])),
                .right = @intFromFloat(@ceil(q[0] + q[2])),
                .bottom = @intFromFloat(@ceil(q[1] + q[3])),
            };
            if (!sb_box.empty()) {
                // Only hash hover/press/focus IDs that belong to a painted chat-row control,
                // so hovering chrome/sidebar/composer never invalidates the scroll layer cache.
                const eff_hovered: ?u64 = if (suppress_row_hover) null else c.hovered;
                var row_hovered: u64 = 0;
                var row_pressed: u64 = 0;
                var row_focused: u64 = 0;
                const list_id = b.id("chat.list");
                // Layout holds the previous frame until endFrame.
                for (c.layer.regions.items[regions_before..]) |region| {
                    const reg = region.hit;
                    if (reg.id == list_id) continue;
                    if (eff_hovered != null and reg.id == eff_hovered.?) row_hovered = reg.id;
                    if (c.pressed != null and reg.id == c.pressed.?) row_pressed = reg.id;
                    if (c.layout.focused != null and reg.id == c.layout.focused.?) row_focused = reg.id;
                }
                var h = std.hash.Wyhash.init(0x5c2011b1);
                h.update(std.mem.asBytes(&s.thread));
                h.update(std.mem.asBytes(&s.layout_sig));
                // Live scroll checks the painted pixels by band. An offscreen delta can
                // change all three values without changing any visible rows.
                if (!track_bands) {
                    h.update(std.mem.asBytes(&s.revision));
                    const item_count = s.list.itemCount();
                    const total_h = s.list.totalHeight() - s.scroll_cache_origin;
                    h.update(std.mem.asBytes(&item_count));
                    h.update(std.mem.asBytes(&total_h));
                }
                h.update(std.mem.asBytes(&c.scale));
                h.update(std.mem.asBytes(&p.dark));
                h.update(std.mem.asBytes(&p.preset));
                h.update(std.mem.asBytes(&p.glass_level));
                h.update(std.mem.asBytes(&s.content_version));
                // The live ring hashes the actual ink of each band. When
                // row hover returns after a gesture, only its controls
                // change. Keep the other bands, including the live timer.
                if (!track_bands or !b.ui.gpu.tracks_drawables) {
                    h.update(std.mem.asBytes(&row_hovered));
                    h.update(std.mem.asBytes(&row_pressed));
                    h.update(std.mem.asBytes(&row_focused));
                }
                const sel_active = c.selection.state.dragging or c.selection.state.hasSelection();
                h.update(std.mem.asBytes(&sel_active));
                const exp_n = s.expanded.count() +% s.step_choice.count() *% 17 +% s.live_collapsed.count() *% 23 +% s.inspected.count() *% 31 +% s.plan_expanded.count() *% 131 +% s.changes_expanded.count() *% 257 +% s.hooks_expanded.count() *% 521 +% s.diff_files_expanded.count() *% 1031;
                h.update(std.mem.asBytes(&exp_n));
                const scale_f64: f64 = @max(1.0, @as(f64, c.scale));
                c.scene.scroll_base = list_first_item;
                c.scene.scroll_blit = .{
                    .first = list_first_item,
                    .end = rows_end,
                    .rect = scrollColumn(c.scene, list_first_item, rows_end, sb_box, paint_rect, c.scale),
                    .clip = c.scene.active_clip,
                    .recompose_window = true,
                    .live = track_bands,
                    .min_top = if (track_bands and archived_h == 0 and top_inset > 0 and b.ui.gpu.tracks_drawables)
                        @intFromFloat(@max(0, @floor((pane.y - top_inset) * c.scale)))
                    else
                        null,
                    .max_bottom = if (track_bands) @intFromFloat(@ceil((pane.y + pane.h) * c.scale)) else 0,
                    .scroll_transition = scroll_changed or scroll_tail,
                    .row_clip = row_clip,
                    .decoration_tick = if (actively_scrolling and b.ui.gpu.tracks_drawables) b.live_shimmer.indicatorTime(f, c.workbench_time) else null,
                    .scroll_y_px = @intFromFloat(@round((s.list.scroll_y - s.scroll_cache_origin) * scale_f64)),
                    .content_key = h.final(),
                };
            }
        }
        s.painted_scroll_y = s.list.scroll_y;
        if (idle_history and !f.store.has_older and !f.store.bootstrap_hydrated and s.measurements.items.len == 0 and !s.history_moving) {
            if (SessionHeights.keyFor(f)) |key| s.session_heights.remember(key, s.list.totalHeight());
        }
        if (!f.s.bot_active) try b.chat_navigator.paint(f, r);
    }
    for (s.measurements.items) |m| measurePaintedRow(s, m);
    if (c.scene.scroll_blit == null) s.scroll_cache_origin = 0;
    if (s.measurements.items.len > 0 and !c.paused()) c.requestFrame();
    const remaining = s.list.maxScroll() - s.list.scroll_y;
    const want_bottom = !s.list.following_bottom and remaining > 40 and r.h >= 38;
    const show_bottom = if (want_bottom or c.state.contains(b.id("chat.bottom.show")))
        try c.springWith(b.id("chat.bottom.show"), 0.24, 0.22, 0.004, if (want_bottom) 1 else 0)
    else
        0;
    if (show_bottom > 0.01 and r.h >= 38) {
        // Centered "Scroll to bottom" / "回到底部" real frosted Liquid Glass floating pill (h=32, r=16).
        const lbl = f.s.tr("Scroll to bottom", "回到底部");
        const tw = try b.textWidth(c, lbl, 12, .medium);
        const icon_s: f32 = 13;
        const gap: f32 = 6;
        const pad_x: f32 = 14;
        const content_w = icon_s + gap + tw;
        const pill_w = @min(@max(96, r.w - 32), pad_x * 2 + content_w);
        const pill = rect(r.x + (r.w - pill_w) / 2, r.bottom() - 40, pill_w, 32);
        const hit = if (want_bottom) try c.control(b.id("chat.bottom"), pill, true) else w.Interaction{};
        const pill_first = c.scene.items.items.len;
        const pill_clip = c.scene.clips.items.len;
        {
            const press = try w.ButtonPress.begin(c, b.id("chat.bottom"), hit);
            defer press.apply(c, pill);
            if (want_bottom) press.trackPointer(c, pill);
            try b.ui.glass.paintFloatingLiquidPill(
                c,
                pill,
                pill.h * 0.5,
                hit.hovered,
                hit.pressed,
                hit.focused,
                press.hover,
                press.lean(c, pill),
                std.math.clamp(press.amount, 0, 1),
                press.light,
            );
            const start_x = pill.x + @max(pad_x * 0.6, (pill.w - content_w) * 0.5);
            try c.icon(.chevron_down, rect(start_x, pill.y + (pill.h - icon_s) * 0.5, icon_s, icon_s), b.ui.glass.buttonInk(p, .glass, false));
            try c.labelStyled(rect(start_x + icon_s + gap, pill.y, @max(0, pill.right() - pad_x * 0.6 - (start_x + icon_s + gap)), pill.h), lbl, .{ .px = 12, .weight = .medium, .color = p.text, .ellipsis = false });
        }
        if (show_bottom < 0.998) {
            const vis = std.math.clamp(show_bottom, 0, 1);
            if (c.scheduler.reduce_motion) {
                c.scene.applyPoseAndOpacity(pill_first, pill_clip, 0, 0, 1, 1, 0, 0, vis);
            } else {
                const sc = 0.86 + 0.14 * show_bottom;
                const dy = (1 - show_bottom) * 7.0 * c.scale;
                c.scene.applyPoseAndOpacity(pill_first, pill_clip, 0, dy, sc, sc, (pill.x + pill.w * 0.5) * c.scale, pill.bottom() * c.scale, vis);
            }
        }
        if (hit.clicked) {
            if (c.scheduler.reduce_motion or remaining <= 40) s.list.setStickToBottom(true) else s.list.onScroll(.wheel, s.list.maxScroll(), c.dt);
            c.requestFrame();
        }
    }
    s.trimDocuments(f.s.allocator, c.serial, 8 << 20);
}

const AskDockMetrics = struct {
    content_h: f32 = 0,
    natural_h: f32 = 0,
    animated_h: f32 = 0,
    count: usize = 0,
    has_live: bool = false,
};

fn syncAskDockMotion(f: *b.Frame) !void {
    const s = &f.s.timeline;
    const c = f.c;
    var live_ids: std.ArrayList(u64) = .empty;
    if (f.snap.Approvals) |all_approvals| {
        for (s.approvals.items) |idx| {
            if (idx >= all_approvals.len) continue;
            const ap = all_approvals[idx];
            const id = b.keyId(b.id("ask"), ap.ID);
            const key = b.keyId(id, ap.Digest);
            if (s.ask.isOptimisticallyHidden(id, key, c.now)) continue;
            try live_ids.append(c.temp(), id);
        }
    }
    const entries = f.store.timeline;
    for (s.async_asks.items) |ei| {
        if (ei >= entries.len) continue;
        try live_ids.append(c.temp(), ask_card.asyncDraftId(entries[ei]));
    }
    try s.ask.stepDockMotion(c, live_ids.items);
}

fn countDockItems(f: *b.Frame) usize {
    const s = &f.s.timeline;
    const c = f.c;
    var total: usize = 0;
    if (f.snap.Approvals) |all_approvals| {
        for (s.approvals.items) |idx| {
            if (idx >= all_approvals.len) continue;
            const ap = all_approvals[idx];
            const id = b.keyId(b.id("ask"), ap.ID);
            const key = b.keyId(id, ap.Digest);
            if (s.ask.isOptimisticallyHidden(id, key, c.now)) continue;
            total += 1;
        }
    }
    const entries = f.store.timeline;
    for (s.async_asks.items) |ei| {
        if (ei >= entries.len) continue;
        total += 1;
    }
    for (s.ask.exiting.items) |*ex| {
        if (ex.reservedHeight() > 0) total += 1;
    }
    return total;
}

fn measureAskDock(f: *b.Frame, width: f32, max_h: f32) !AskDockMetrics {
    const s = &f.s.timeline;
    const c = f.c;
    try syncAskDockMotion(f);
    if ((s.approvals.items.len == 0 and s.async_asks.items.len == 0 and !s.ask.hasExiting()) or width <= 1 or max_h <= 1) {
        return .{};
    }
    // When a single live card occupies the dock, pass max_h directly into the card
    // so its header/tabs and submit/approve footer stay pinned while its body scrolls.
    const single_budget: f32 = if (countDockItems(f) == 1) max_h else 0;
    var m: AskDockMetrics = .{};
    const rm = c.scheduler.reduce_motion;
    if (f.snap.Approvals) |all_approvals| {
        for (s.approvals.items) |idx| {
            if (idx >= all_approvals.len) continue;
            const ap = all_approvals[idx];
            const id = b.keyId(b.id("ask"), ap.ID);
            const key = b.keyId(id, ap.Digest);
            if (s.ask.isOptimisticallyHidden(id, key, c.now)) continue;
            const ch = try ask_card.measureApprovalBounded(f, &s.ask, width, single_budget, ap);
            if (ch > 0) {
                const ep = s.ask.enterProgress(id);
                const reveal: f32 = if (rm) 1.0 else (0.08 + 0.92 * ep);
                if (m.count > 0) {
                    m.content_h += 8;
                    m.animated_h += 8 * reveal;
                }
                m.content_h += ch;
                m.animated_h += ch * reveal;
                m.count += 1;
                m.has_live = true;
            }
        }
    }
    const entries = f.store.timeline;
    for (s.async_asks.items) |ei| {
        if (ei >= entries.len) continue;
        const ae = entries[ei];
        const ch = try ask_card.measureAsyncEventBounded(f, &s.ask, width, single_budget, ae);
        if (ch > 0) {
            const ep = s.ask.enterProgress(ask_card.asyncDraftId(ae));
            const reveal: f32 = if (rm) 1.0 else (0.08 + 0.92 * ep);
            if (m.count > 0) {
                m.content_h += 8;
                m.animated_h += 8 * reveal;
            }
            m.content_h += ch;
            m.animated_h += ch * reveal;
            m.count += 1;
            m.has_live = true;
        }
    }
    for (s.ask.exiting.items) |*ex| {
        const eh = ex.reservedHeight();
        if (eh > 0) {
            if (m.count > 0) {
                m.content_h += 8;
                m.animated_h += 8;
            }
            m.content_h += eh;
            m.animated_h += eh;
            m.count += 1;
        }
    }
    if (m.count == 0) return .{};
    m.natural_h = @min(m.content_h, max_h);
    m.animated_h = @min(m.animated_h, max_h);
    return m;
}

pub fn askDockHeight(f: *b.Frame, width: f32, max_h: f32) !f32 {
    const s = &f.s.timeline;
    s.ask_dock_max_h = max_h;
    const m = try measureAskDock(f, width, max_h);
    if (m.count == 0 or m.animated_h <= 0) {
        s.ask_dock_rect = .{};
        s.ask_dock_scroll = 0;
        return 0;
    }
    return m.animated_h;
}

/// Paint pending approvals and `ask_user` cards anchored to the bottom of the chat pane
/// directly above the composer with true Liquid Glass refraction over the scrolling feed.
pub fn paintAskDock(f: *b.Frame, dock_rect: b.R) !void {
    const c = f.c;
    const s = &f.s.timeline;
    if (dock_rect.isEmpty()) {
        s.ask_dock_rect = .{};
        s.ask_dock_scroll = 0;
        return;
    }
    const max_h = if (s.ask_dock_max_h > 1) s.ask_dock_max_h else dock_rect.h;
    const m = try measureAskDock(f, dock_rect.w, max_h);
    if (m.count == 0 or m.content_h <= 0) {
        s.ask_dock_rect = .{};
        s.ask_dock_scroll = 0;
        return;
    }
    const single_budget: f32 = if (m.count == 1) max_h else 0;
    const natural_rect = rect(dock_rect.x, dock_rect.bottom() - m.natural_h, dock_rect.w, m.natural_h);
    s.ask_dock_rect = if (m.has_live) natural_rect else .{};

    const dock_id = b.id("chat.ask_dock");
    if (m.has_live) try c.region(dock_id, natural_rect, false, .default);
    const max_scroll = if (m.has_live) @max(@as(f32, 0), m.content_h - m.natural_h) else 0;
    var dock_scroll: f32 = 0;
    if (max_scroll > 0.5) {
        const sres = try c.smoothScroll(dock_id, &s.ask_dock_scroll, max_scroll, .{
            .hit_rect = natural_rect,
            .keyboard_page = natural_rect.h,
            .keyboard_line = 48,
        });
        dock_scroll = sres.snapped;
    } else {
        s.ask_dock_scroll = 0;
    }

    const clipped = max_scroll > 0.5;
    const old_wheel = c.layer.wheel;
    const old_clip = c.layer.clip;
    const old_hit_clip = c.layer.hit_clip;
    if (clipped) {
        c.layer.wheel = dock_id;
        c.layer.clip = old_clip.intersect(natural_rect);
        c.layer.hit_clip = c.layer.hitClip().intersect(natural_rect);
        try c.scene.pushClip(c.pixels(natural_rect), 14 * c.scale);
    }

    const exiting_count = s.ask.exiting.items.len;
    var y = if (clipped) natural_rect.y - dock_scroll else dock_rect.bottom() - m.content_h;
    var painted: usize = 0;
    if (f.snap.Approvals) |all_approvals| {
        for (s.approvals.items) |idx| {
            if (idx >= all_approvals.len) continue;
            const ap = all_approvals[idx];
            const id = b.keyId(b.id("ask"), ap.ID);
            const key = b.keyId(id, ap.Digest);
            if (s.ask.isOptimisticallyHidden(id, key, c.now)) continue;
            if (painted > 0) y += 8;
            const card_first = c.scene.items.items.len;
            const card_clip = c.scene.clips.items.len;
            const h = try ask_card.paintApproval(f, &s.ask, rect(dock_rect.x, y, dock_rect.w, single_budget), ap);
            ask_card.applyCardEntrance(c, rect(dock_rect.x, y, dock_rect.w, h), s.ask.enterProgress(id), card_first, card_clip);
            y += h;
            painted += 1;
        }
    }
    const entries = f.store.timeline;
    for (s.async_asks.items) |ei| {
        if (ei >= entries.len) continue;
        const ae = entries[ei];
        if (painted > 0) y += 8;
        const card_first = c.scene.items.items.len;
        const card_clip = c.scene.clips.items.len;
        const res = try ask_card.paintAsyncEvent(f, &s.ask, rect(dock_rect.x, y, dock_rect.w, single_budget), ae);
        ask_card.applyCardEntrance(c, rect(dock_rect.x, y, dock_rect.w, res.height), s.ask.enterProgress(ask_card.asyncDraftId(ae)), card_first, card_clip);
        y += res.height;
        painted += 1;
        if (res.dismissed) {
            try s.dismissed_async_asks.put(f.s.allocator, asyncDismissKey(f.store.active_thread, ae), {});
            s.revision = null;
            c.requestFrame();
        }
    }
    for (s.ask.exiting.items[0..exiting_count]) |*ex| {
        const eh = ex.reservedHeight();
        if (eh <= 0) continue;
        if (painted > 0) y += 8;
        try ask_card.paintExitingCard(f, rect(dock_rect.x, y, dock_rect.w, eh), ex);
        y += eh;
        painted += 1;
    }

    if (clipped) {
        try c.scene.popClip();
        c.layer.wheel = old_wheel;
        c.layer.clip = old_clip;
        c.layer.hit_clip = old_hit_clip;
        try ask_card.paintThinScrollbar(c, natural_rect, dock_scroll, m.content_h);
    }
}

test "Bot iMessage bubble geometry keeps short messages oblong and clusters tails on the last message only" {
    const t = std.testing;
    const font: f32 = 14;
    const single_h = font * imessage_line_ratio + 2 * imessage_pady;
    const min_w = imessageMinBubbleWidth(font);
    try t.expect(single_h <= 34);
    try t.expect(min_w >= 52);
    try t.expect(min_w >= single_h * 1.5);

    const solo: BotCluster = .{};
    try t.expect(solo.hasTail());
    const solo_r = solo.radii(true, min_w, single_h);
    for (solo_r) |rad| try t.expect(rad < single_h * 0.48);

    const first_out: BotCluster = .{ .prev_same = false, .next_same = true };
    const mid_out: BotCluster = .{ .prev_same = true, .next_same = true };
    const last_out: BotCluster = .{ .prev_same = true, .next_same = false };
    try t.expect(!first_out.hasTail());
    try t.expect(!mid_out.hasTail());
    try t.expect(last_out.hasTail());
    try t.expectEqual(imessage_stack_radius, first_out.radii(true, 160, single_h)[2]);
    try t.expectEqual(imessage_stack_radius, mid_out.radii(true, 160, single_h)[1]);
    try t.expectEqual(imessage_stack_radius, mid_out.radii(true, 160, single_h)[2]);
    try t.expectEqual(imessage_stack_radius, last_out.radii(true, 160, single_h)[1]);
    try t.expect(last_out.radii(true, 160, single_h)[2] > imessage_stack_radius);

    // Incoming cluster tightens the left-side corners (TL=0, BL=3).
    try t.expectEqual(imessage_stack_radius, first_out.radii(false, 160, single_h)[3]);
    try t.expectEqual(imessage_stack_radius, last_out.radii(false, 160, single_h)[0]);

    // Incoming Bot bubbles spring-pop smoothly from bottom-left and settle at 320ms.
    const compact_start = botIncomingPose(0, single_h).?;
    try t.expectApproxEqAbs(@as(f32, 0.76), compact_start.scale, 0.001);
    try t.expectApproxEqAbs(@as(f32, 18.0), compact_start.dy, 0.001);
    try t.expect(compact_start.opacity < 0.2);
    const compact_mid = botIncomingPose(0.18, single_h).?;
    try t.expect(compact_mid.scale > 0.98 and compact_mid.opacity == 1.0);
    try t.expect(botIncomingPose(0.32, single_h) == null);

    const tall_start = botIncomingPose(0, 240).?;
    try t.expectApproxEqAbs(@as(f32, 0.89), tall_start.scale, 0.001);
    try t.expect(botIncomingPose(0.32, 240) == null);

    const typing_start = botTypingPopPose(0);
    try t.expectApproxEqAbs(@as(f32, 0.62), typing_start.scale, 0.001);
    try t.expectEqual(@as(f32, 0), typing_start.opacity);
    const typing_end = botTypingPopPose(1);
    try t.expectApproxEqAbs(@as(f32, 1.0), typing_end.scale, 0.001);
    try t.expectApproxEqAbs(@as(f32, 0.0), typing_end.dy, 0.001);
    try t.expectApproxEqAbs(@as(f32, 1.0), typing_end.opacity, 0.001);
}

test "fadeStreamingTail fades crossing bullet dots, code pills, and text as a whole line without hard slicing" {
    const t = std.testing;
    var scene = b.ui.scene.Scene.init(t.allocator, 640, 320, @splat(0));
    defer scene.deinit();
    // Line 1: fully above limit_px (y = 20..40)
    try scene.box(.{ 20, 20, 200, 18 }, 4, @splat(1));
    // Line 2 (crossing limit_px = 58): bullet dot (y = 53..57, above limit!), green code pill (y = 46..66), text (y = 49..63)
    try scene.box(.{ 12, 53, 4, 4 }, 2, @splat(1));
    try scene.box(.{ 24, 46, 90, 20 }, 5, @splat(1));
    try scene.box(.{ 120, 49, 80, 14 }, 0, @splat(1));
    // Line 3: well below limit_px (y = 74..94)
    try scene.box(.{ 24, 74, 100, 20 }, 5, @splat(1));

    const clips_before = scene.clips.items.len;
    try fadeStreamingTail(&scene, 0, 58, 1, false);
    // No rectangular scissor clip added for normal prose lines.
    try t.expectEqual(clips_before, scene.clips.items.len);
    // Line 1 stays fully opaque.
    try t.expectApproxEqAbs(@as(f32, 1.0), scene.items.items[0].i.params[3], 0.001);
    // All 3 sibling items on Line 2 share the exact same soft fade (0 < op < 1), never split.
    const dot_op = scene.items.items[1].i.params[3];
    const pill_op = scene.items.items[2].i.params[3];
    const text_op = scene.items.items[3].i.params[3];
    try t.expect(dot_op > 0.05 and dot_op < 0.95);
    try t.expectApproxEqAbs(pill_op, dot_op, 0.001);
    try t.expectApproxEqAbs(pill_op, text_op, 0.001);
    // Line 3 is completely faded out while still past the fade band.
    try t.expectEqual(@as(f32, 0.0), scene.items.items[4].i.params[3]);
}

test "a live turn reuses timer state and label storage as seconds advance" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "timer");
    defer store.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const turn = Segment{ .kind = .turn, .start = 0, .end = 0, .key = 715, .live = true };
    const Case = struct { width: f32, language: b.app.i18n.Language, reduce_motion: bool };
    for ([_]Case{
        .{ .width = 440, .language = .en, .reduce_motion = false },
        .{ .width = 86, .language = .zh_CN, .reduce_motion = true },
    }) |case| {
        const c = try b.C.init(a, null);
        defer c.deinit();
        var f = b.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
        work.language = case.language;
        c.scheduler.reduce_motion = case.reduce_motion;
        var layout_bytes: usize = 0;
        var controls: usize = 0;
        for (10..40) |second| {
            try c.beginFrame(800, 600, 1.25, @floatFromInt(second));
            try turnLine(&f, turn, rect(8, 8, case.width, 32), "", @intCast(second), 1);
            try t.expect(c.scene.items.items.len > 1);
            if (case.reduce_motion) try t.expect(!c.scheduler.frameRequested());
            _ = try c.finishFrame(false);
            if (second == 10) {
                layout_bytes = c.text.layouts.bytes;
                controls = c.state.count();
            } else {
                try t.expectEqual(layout_bytes, c.text.layouts.bytes);
                try t.expectEqual(controls, c.state.count());
            }
        }
    }
}

test "hovering turn header shows right-aligned start time and hovering user bubble shows sent time" {
    const t = std.testing;
    const a = t.allocator;
    const ts_same_day = timestamp("2026-12-19T14:58:56Z").?;
    const now_same_day = @divFloor(timestamp("2026-12-19T15:05:00Z").?, 1_000_000);
    const same_day_str = try formatLocalTimestamp(a, ts_same_day);
    defer a.free(same_day_str);
    try t.expectEqual(@as(usize, 14), same_day_str.len); // MM-DD HH:MM:SS
    try t.expectEqual(@as(u8, '-'), same_day_str[2]);
    try t.expectEqual(@as(u8, ' '), same_day_str[5]);
    try t.expectEqual(@as(u8, ':'), same_day_str[8]);
    try t.expectEqual(@as(u8, ':'), same_day_str[11]);

    const ts_prev_day = timestamp("2026-12-18T14:58:56Z").?;
    const prev_day_str = try formatLocalTimestamp(a, ts_prev_day);
    defer a.free(prev_day_str);
    try t.expectEqual(@as(usize, 14), prev_day_str.len); // MM-DD HH:MM:SS
    try t.expect(!std.mem.eql(u8, same_day_str, prev_day_str));

    const ts_prev_month = timestamp("2025-11-18T14:58:56Z").?;
    const prev_month_str = try formatLocalTimestamp(a, ts_prev_month);
    defer a.free(prev_month_str);
    try t.expectEqual(@as(usize, 14), prev_month_str.len); // MM-DD HH:MM:SS
    try t.expect(!std.mem.eql(u8, prev_day_str, prev_month_str));

    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "hover-time");
    defer store.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    state.language = .zh_CN;
    state.now_unix = now_same_day;

    const snap = try b.p.parse(b.p.Snapshot, a,
        \\{"CutoffSeq":4,"Projects":[{"ID":"p1","Name":"Proj"}],"Threads":[{"ID":"t1","ProjectID":"p1","Runtime":"agy"}],
        \\"Runs":[{"ID":"r1","ThreadID":"t1","State":"completed","Runtime":"agy","StartedAt":"2026-12-19T14:58:56Z","FinishedAt":"2026-12-19T15:02:12Z"}],
        \\"Timeline":[
        \\  {"ID":"e1","Seq":1,"RunID":"r1","Kind":"input","StartedAt":"2026-12-19T14:58:56Z","Text":"构建最新安装包"},
        \\  {"ID":"e2","Seq":2,"RunID":"r1","Kind":"tool","Title":"run_command","StartedAt":"2026-12-19T14:58:58Z","EndedAt":"2026-12-19T15:02:00Z"},
        \\  {"ID":"e3","Seq":3,"RunID":"r1","Kind":"assistant","StartedAt":"2026-12-19T15:02:05Z","EndedAt":"2026-12-19T15:02:12Z","Text":"Done"}
        \\]}
    );
    try store.select("p1", "t1");
    try store.applySnapshot(snap, "t1");

    try c.beginFrame(800, 600, 1, 1.0);
    c.instant_transition = true;
    var f = b.Frame{
        .c = c,
        .s = &state,
        .store = &store,
        .snap = store.snapshot.?.value,
        .thread = store.snapshot.?.value.Threads.?[0],
    };
    _ = try segments(&f);
    // Segment 0 = user input, Segment 1 = turn header
    try t.expect(state.timeline.segments.items.len >= 2);
    const turn_seg = state.timeline.segments.items[1];
    try t.expectEqual(Kind.turn, turn_seg.kind);
    try t.expectEqual(ts_same_day, turn_seg.started_at_us.?);

    // 1. Turn header: unhovered emits fewer items than hovered, with zero height shift.
    const head_area = rect(40, 80, 620, 32);
    c.hovered = null;
    const base_items = c.scene.items.items.len;
    const h_idle = try turnHeader(&f, turn_seg, head_area);
    const count_idle = c.scene.items.items.len - base_items;

    c.hovered = turn_seg.key;
    const hover_items_start = c.scene.items.items.len;
    const h_hover = try turnHeader(&f, turn_seg, head_area);
    const count_hover = c.scene.items.items.len - hover_items_start;
    try t.expectEqual(h_idle, h_hover);
    try t.expect(count_hover > count_idle);

    // 2. User bubble: unhovered vs hovered emits extra glyphs for sent timestamp + action icons, with zero height shift.
    const user_entry = store.timeline[0];
    const user_key = entryKey("t1", user_entry);
    const user_area = rect(40, 20, 620, 0);
    c.pointer = .{ .x = 0, .y = 0 };
    const u_idle_start = c.scene.items.items.len;
    const uh_idle = try userBubble(&f, user_key, user_area, user_entry, false);
    const u_idle_count = c.scene.items.items.len - u_idle_start;

    state.timeline.releaseBubbleLayouts();
    try c.beginFrame(800, 600, 1, 2.0);
    c.instant_transition = true;
    c.pointer = .{ .x = user_area.right() - 20, .y = user_area.y + 12 };
    const u_hover_start = c.scene.items.items.len;
    const uh_hover = try userBubble(&f, user_key, user_area, user_entry, false);
    const u_hover_count = c.scene.items.items.len - u_hover_start;
    try t.expectEqual(uh_idle, uh_hover);
    // 3 icon buttons (3 items) + sent timestamp glyphs (>8 items) > 3.
    try t.expect(u_hover_count >= u_idle_count + 9);
}

test "cold start reconciling stale bootstrap cache with first live snapshot does not replay latest completed message" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "cold-reconcile");
    defer store.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();

    // 1. Frame 1: hydrate from a stale ui-bootstrap-cache.bin (only older turn e1..e2).
    const cached_snap = try b.p.parse(b.p.Snapshot, a,
        \\{"CutoffSeq":2,"Projects":[{"ID":"p1","Name":"Proj"}],"Threads":[{"ID":"t1","ProjectID":"p1","Runtime":"agy"}],
        \\"Runs":[{"ID":"r1","ThreadID":"t1","State":"completed","Runtime":"agy"}],
        \\"Timeline":[
        \\  {"ID":"e1","Seq":1,"RunID":"r1","Kind":"input","Text":"older question"},
        \\  {"ID":"e2","Seq":2,"RunID":"r1","Kind":"assistant","Status":"completed","Text":"older answer"}
        \\]}
    );
    try store.select("p1", "t1");
    try store.applySnapshot(cached_snap, "t1");
    store.timeline_cutoff = 0;
    store.bootstrap_hydrated = true;

    try c.beginFrame(900, 600, 1, 1.0);
    var f1 = b.Frame{
        .c = c,
        .s = &state,
        .store = &store,
        .snap = store.snapshot.?.value,
        .thread = store.snapshot.?.value.Threads.?[0],
    };
    _ = try prepare(&f1);
    // Reconcile the offline cache with the first live snapshot before animating new events.
    try t.expect(!state.timeline.known_seeded);
    try t.expect(state.timeline.bootstrap_seen);
    try t.expectEqual(@as(usize, 0), state.timeline.arrival_times.count());

    // 2. Frame 2: daemon connects and first live snapshot arrives with a newer completed turn (e3..e4).
    store.connected = true;
    const live_snap = try b.p.parse(b.p.Snapshot, a,
        \\{"CutoffSeq":10,"Projects":[{"ID":"p1","Name":"Proj"}],"Threads":[{"ID":"t1","ProjectID":"p1","Runtime":"agy"}],
        \\"Runs":[{"ID":"r2","ThreadID":"t1","State":"completed","Runtime":"agy"},{"ID":"r1","ThreadID":"t1","State":"completed","Runtime":"agy"}],
        \\"Timeline":[
        \\  {"ID":"e1","Seq":1,"RunID":"r1","Kind":"input","Text":"older question"},
        \\  {"ID":"e2","Seq":2,"RunID":"r1","Kind":"assistant","Status":"completed","Text":"older answer"},
        \\  {"ID":"e3","Seq":3,"RunID":"r2","Kind":"input","Text":"build latest"},
        \\  {"ID":"e4","Seq":4,"RunID":"r2","Kind":"assistant","Status":"completed","Text":"Completed full build summary with table and checksum."}
        \\]}
    );
    try store.applySnapshot(live_snap, "t1");
    try t.expect(!store.bootstrap_hydrated);

    try c.beginFrame(900, 600, 1, 1.15);
    c.instant_transition = false;
    var f2 = b.Frame{
        .c = c,
        .s = &state,
        .store = &store,
        .snap = store.snapshot.?.value,
        .thread = store.snapshot.?.value.Threads.?[0],
    };
    _ = try prepare(&f2);
    try t.expect(state.timeline.known_seeded);
    try t.expect(!state.timeline.bootstrap_seen);
    // Latest completed message must NOT be treated as a live arrival or trigger a second reveal.
    try t.expectEqual(@as(usize, 0), state.timeline.arrival_times.count());
    const tail_seg = state.timeline.segments.getLast();
    const tail_entry = store.timeline[tail_seg.start];
    const pacer = try paced(&f2, tail_seg, tail_entry.Text);
    try t.expectEqual(tail_entry.Text.len, pacer.shown);
    try t.expect(!pacer.active(1.15));

    // 3. Frame 3: a genuinely new message arriving after live seeding still animates normally.
    const next_snap = try b.p.parse(b.p.Snapshot, a,
        \\{"CutoffSeq":12,"Projects":[{"ID":"p1","Name":"Proj"}],"Threads":[{"ID":"t1","ProjectID":"p1","Runtime":"agy"}],
        \\"TimelineDelta":true,"Timeline":[
        \\  {"ID":"e5","Seq":5,"RunID":"r3","Kind":"input","Text":"brand new message"}
        \\]}
    );
    try store.applySnapshot(next_snap, "t1");
    try c.beginFrame(900, 600, 1, 2.0);
    c.instant_transition = false;
    var f3 = b.Frame{
        .c = c,
        .s = &state,
        .store = &store,
        .snap = store.snapshot.?.value,
        .thread = store.snapshot.?.value.Threads.?[0],
    };
    _ = try prepare(&f3);
    try t.expect(state.timeline.arrival_times.contains(state.timeline.segments.getLast().key));
}

test "upward scroll across rich history keeps total height and scrollbar stable without fake-top jumps" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "scroll-stability");
    defer store.deinit();
    store.connected = true;
    try store.select("p1", "t1");

    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(a);
    try json.appendSlice(a,
        \\{"Threads":[{"ID":"t1","ProjectID":"p1","Runtime":"agy"}],"Timeline":[
    );
    const sample_replies = [_][]const u8{
        "## Root Cause Analysis\\n\\nI checked [chat.zig](file:///Users/tester/SampleProjects/Kephal/gui/src/views/workbench/chat.zig#L7731-L7780) and [widgets.zig](file:///Users/tester/SampleProjects/Kephal/gui/src/ui/widgets.zig#L1465-L1560).\\n\\n- Unmeasured rows start at 44 DIP instead of a content-aware estimate.\\n- Scrolling upward measures rows lazily above the viewport, growing total height and pushing the scrollbar thumb back down.\\n- Speculative measurement runs before input and during scrollbar fade.\\n\\n```zig\\nfn estimateHeight(text: []const u8, width: f32) f32 {\\n    var lines: f32 = 1;\\n    for (text) |ch| if (ch == '\\\\n') { lines += 1; };\\n    return lines * 24.0;\\n}\\n```\\n\\nEverything below stays anchored once initial estimates match real content.",
        "### 中文排查总结\\n\\n在历史会话中向上滑动时，如果未测量行只使用固定占位高度，右侧滚动条会不断缩短并向下跳动，看起来像在反复分页加载。\\n\\n| 阶段 | 原因 | 修复策略 |\\n| --- | --- | --- |\\n| 首次同步 | 所有未测量行默认为 44 DIP | 按正文、代码块、表格和气泡结构做零分配估算 |\\n| 滚动帧 | 输入处理后才绘制新行并延迟更新高度 | 在绘制和滚动条计算前完成可见区预测量 |\\n| 静止淡出 | 滚动条淡出帧继续触发离屏预测量 | 静止和淡出期间跳过投机性离屏测量 |\\n\\n> [!NOTE]\\n> 完整历史依然保持一次性读取，无需额外 IPC 请求，且静止时严格回到 0 FPS。",
        "Here is a longer paragraph explaining the interaction between `VirtualList.applyRowMeasurement`, `measureHistoryRow`, and Core Animation retained layers on macOS. When `rowOffset(index + 1) <= scroll_y`, updating an item height shifts both `totalHeight()` and `scroll_y` by the exact delta so visible pixels remain locked. However, if the initial height was 44 DIP and the measured height is 900 DIP, the scrollbar ratio jumps downward sharply as you approach the top.\\n\\n1. Compute zero-allocation content estimates for Markdown replies, user bubbles, plans, diffs, diagnostics, hooks, and recovery bars.\\n2. Re-estimate offscreen rows immediately when `layout_sig` changes on resize or font change.\\n3. Pre-measure rows entering the post-input painted window before painting rows or the scrollbar.",
    };
    var seq: usize = 1;
    for (0..30) |turn| {
        if (seq > 1) try json.append(a, ',');
        try json.print(a,
            \\{{"Seq":{d},"ID":"u{d}","RunID":"r{d}","Kind":"input","Text":"Turn {d}: 查一下为啥往上滑动历史消息时右侧滚动条还会突然跳动，检查 [chat.zig](file:///Users/tester/SampleProjects/Kephal/gui/src/views/workbench/chat.zig) 并彻底解决。"}}
        , .{ seq, turn, turn, turn });
        seq += 1;
        try json.print(a,
            \\,{{"Seq":{d},"ID":"t{d}","RunID":"r{d}","Kind":"tool","Title":"shell","Text":"zig build test","Status":"completed"}}
        , .{ seq, turn, turn });
        seq += 1;
        if (turn % 5 == 0) {
            try json.print(a,
                \\,{{"Seq":{d},"ID":"p{d}","RunID":"r{d}","Kind":"plan","Text":"{{\"steps\":[{{\"step\":\"Inspect layout\",\"status\":\"completed\"}},{{\"step\":\"Fix estimator\",\"status\":\"completed\"}}]}}"}}
            , .{ seq, turn, turn });
            seq += 1;
        } else if (turn % 7 == 0) {
            try json.print(a,
                \\,{{"Seq":{d},"ID":"d{d}","RunID":"r{d}","Kind":"diagnostic","Title":"warning","Text":"Cached layout width changed after sidebar toggle; refreshing estimates."}}
            , .{ seq, turn, turn });
            seq += 1;
        }
        try json.print(a,
            \\,{{"Seq":{d},"ID":"a{d}","RunID":"r{d}","Kind":"assistant","Status":"completed","Text":"{s}"}}
        , .{ seq, turn, turn, sample_replies[turn % sample_replies.len] });
        seq += 1;
    }
    try json.appendSlice(a, "]}");

    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, json.items), "t1");

    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(a, 960, 720, false);
    defer tester.deinit();
    var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    tester.setView(ChatTestView.draw, &f);
    try tester.frame();

    const s = &work.timeline;
    const initial_total = s.list.totalHeight();
    const rail = rect(952, 0, 8, 712);
    const initial_bar = s.list.scrollbarGeometry(rail, 2, 28).?;
    try t.expect(initial_total > 8000);

    // Scroll continuously from bottom all the way to top using trackpad samples.
    var prev_thumb_y = initial_bar.thumb.y;
    var max_downward_thumb_jump: f32 = 0;
    var post_paint_measurements: usize = 0;
    var steps_taken: usize = 0;
    while (s.list.scroll_y > 0.5 and steps_taken < 200) : (steps_taken += 1) {
        try tester.trackpad(480, 360, -240);
        try tester.advance(16);
        post_paint_measurements += s.measurements.items.len;
        const bar = s.list.scrollbarGeometry(rail, 2, 28).?;
        if (bar.thumb.y > prev_thumb_y) {
            max_downward_thumb_jump = @max(max_downward_thumb_jump, bar.thumb.y - prev_thumb_y);
        }
        prev_thumb_y = bar.thumb.y;
    }
    try t.expectEqual(@as(f64, 0), s.list.scroll_y);
    try t.expectEqual(@as(usize, 0), post_paint_measurements);

    const final_total = s.list.totalHeight();
    const rel_err = @abs(final_total - initial_total) / @max(1.0, final_total);
    // Initial estimated height must be close to the fully measured document height
    // (before this fix, flat 44 DIP underestimated by >80% and jumped repeatedly).
    try t.expect(rel_err < 0.15);
    try t.expect(max_downward_thumb_jump < 4.0);

    // Idle hold & scrollbar fade frames after stopping in mid-history must not mutate totalHeight.
    s.list.scrollTo(final_total * 0.45);
    try tester.advance(16);
    const rest_total = s.list.totalHeight();
    const rest_y = s.list.scroll_y;
    for (0..20) |_| {
        try tester.advance(50);
        try t.expectEqual(rest_total, s.list.totalHeight());
        try t.expectEqual(rest_y, s.list.scroll_y);
    }
}

test "window resize immediately re-estimates offscreen rows and keeps scroll anchor" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "resize-estimates");
    defer store.deinit();
    store.connected = true;
    try store.select("p1", "t1");

    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(a);
    try json.appendSlice(a,
        \\{"Threads":[{"ID":"t1","ProjectID":"p1","Runtime":"agy"}],"Timeline":[
    );
    for (0..24) |i| {
        if (i > 0) try json.append(a, ',');
        try json.print(a,
            \\{{"Seq":{d},"ID":"m{d}","Kind":"assistant","Status":"completed","Text":"Message {d}: This is a multi-sentence paragraph designed to wrap into significantly more lines when the chat column narrows during a window resize or when opening a workspace side panel."}}
        , .{ i + 1, i, i });
    }
    try json.appendSlice(a, "]}");
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, json.items), "t1");

    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(a, 1040, 600, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    tester.setView(ChatTestView.draw, &f);
    try tester.frame();

    const s = &work.timeline;
    const wide_total = s.list.totalHeight();
    s.list.scrollTo(wide_total * 0.5);
    try tester.advance(16);
    const anchor_before = s.list.visibleRange(s.list.viewport_h, 0).first;

    // Narrow the viewport significantly so wrapped paragraphs become taller immediately.
    tester.width = 520;
    try tester.advance(16);
    try t.expect(s.list.totalHeight() > wide_total * 1.15);
    const anchor_after = s.list.visibleRange(s.list.viewport_h, 0).first;
    try t.expectEqual(anchor_before, anchor_after);
}

test "history_cache prepend estimates all older rows immediately so fast upward jumps stay accurate" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "history-prepend-estimates");
    defer store.deinit();
    store.connected = true;
    try store.select("p1", "t1");

    var live_json: std.ArrayList(u8) = .empty;
    defer live_json.deinit(a);
    try live_json.appendSlice(a,
        \\{"Threads":[{"ID":"t1","ProjectID":"p1","Runtime":"agy"}],"HasOlder":true,"Timeline":[
    );
    for (0..6) |i| {
        if (i > 0) try live_json.append(a, ',');
        const seq = 1000 + i * 2;
        try live_json.print(a,
            \\{{"Seq":{d},"ID":"lu{d}","RunID":"lr{d}","Kind":"input","Text":"Recent question {d}"}},{{"Seq":{d},"ID":"la{d}","RunID":"lr{d}","Kind":"assistant","Status":"completed","Text":"Recent reply {d} with a short summary paragraph and `inline code`."}}
        , .{ seq, i, i, i, seq + 1, i, i, i });
    }
    try live_json.appendSlice(a, "]}");
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, live_json.items), "t1");

    var old_json: std.ArrayList(u8) = .empty;
    defer old_json.deinit(a);
    try old_json.appendSlice(a, "{\"Before\":1000,\"Entries\":[");
    for (0..40) |i| {
        if (i > 0) try old_json.append(a, ',');
        const seq = 1 + i * 2;
        try old_json.print(a,
            \\{{"Seq":{d},"ID":"ou{d}","RunID":"or{d}","Kind":"input","Text":"历史问题 {d}：请分析长对话向上滚动时高度估算偏差导致的滚动条跳动问题。"}},{{"Seq":{d},"ID":"oa{d}","RunID":"or{d}","Kind":"assistant","Status":"completed","Text":"### 历史回复 {d}\n\n这段回复包含多行中英文混排说明、列表与代码块：\n\n- 第一条：检查 `syncRowHeights` 中的初始行高估算。\n- 第二条：检查 `beforePaintList` 在绘制前对新进入视口行的精确测量。\n\n```zig\nconst height = estimateMarkdownHeight(text, width, 14, 1.64, false, false);\n```"}}
        , .{ seq, i, i, i, seq + 1, i, i, i });
    }
    try old_json.appendSlice(a, "]}");

    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(a, 960, 720, false);
    defer tester.deinit();
    var view: b.Store = undefined;
    var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    tester.setView(ChatTestView.draw, &f);
    try tester.frame();

    // Complete history arrives once via HistoryCache and prepends 80 historical segments.
    const Cache = @typeInfo(@TypeOf(store.history_cache.?)).pointer.child;
    const Source = struct {
        data: []const u8,
        pub fn read(self: @This(), before: i64) !std.json.Parsed(b.p.History) {
            try std.testing.expectEqual(@as(i64, 1000), before);
            return b.p.parse(b.p.History, std.testing.allocator, self.data);
        }
    };
    store.history_cache = try Cache.collect(a, 1000, Source{ .data = old_json.items }, .{});
    store.dirty_chat += 1;
    f.store = try store.historyView(&view);
    try tester.advance(16);

    const s = &work.timeline;
    const after_prepend_total = s.list.totalHeight();
    // 40 historical turns with rich Markdown + 6 recent turns must immediately reflect real height (>> 44 DIP/row).
    try t.expect(after_prepend_total > 12_000);

    // Rapid wheel flicks all the way to the top: total height must stay close and measurements stay zero.
    var ticks: usize = 0;
    while ((s.list.scroll_y > 0 or s.list.isScrolling()) and ticks < 200) : (ticks += 1) {
        if (ticks % 4 == 0 and s.list.target_y > 0) try tester.wheel(480, 360, -900);
        try tester.advance(16);
        try t.expectEqual(@as(usize, 0), s.measurements.items.len);
    }
    try t.expectEqual(@as(f64, 0), s.list.scroll_y);
    const fully_measured_total = s.list.totalHeight();
    const rel_err = @abs(fully_measured_total - after_prepend_total) / @max(1.0, fully_measured_total);
    try t.expect(rel_err < 0.15);
}

test "right-clicking inside modals, popovers, or open context menus never penetrates to chat messages" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "context-pass-through");
    defer store.deinit();
    store.connected = true;
    try store.select("p1", "t1");
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a,
        \\{"Threads":[{"ID":"t1","ProjectID":"p1","Runtime":"agy"}],"Timeline":[
        \\  {"Seq":1,"ID":"u1","RunID":"r1","Kind":"input","Text":"Hello from user message"},
        \\  {"Seq":2,"ID":"a1","RunID":"r1","Kind":"assistant","Status":"completed","Text":"Detailed assistant reply paragraph spanning the middle of the chat viewport."}
        \\]}
    ), "t1");

    const Host = struct {
        frame: b.Frame,
        modal_open: bool = false,
        popover_open: bool = false,
        fn paintModalBody(c: *b.C, r: b.R) !void {
            try c.region(b.id("test.settings.page"), r, true, .default);
        }
        fn paintPopoverBody(c: *b.C, r: b.R) !void {
            try c.region(b.id("test.popover.body"), r, false, .default);
        }
        fn draw(c: *b.C, view: b.R) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            self.frame.c = c;
            self.frame.snap = if (self.frame.store.snapshot) |snap| snap.value else .{};
            const prev = c.user_data;
            c.user_data = &self.frame;
            defer c.user_data = prev;
            const anchor = try prepare(&self.frame);
            try paintWithHeader(&self.frame, view, 0, 0, false, anchor);
            try b.chat_annotations.paintContextMenu(&self.frame);
            if (self.popover_open) {
                _ = try w.popover(c, b.id("test.popover"), rect(160, 20, 40, 20), .{ .w = 420, .h = 260 }, &self.popover_open, paintPopoverBody);
            }
            if (self.modal_open) {
                _ = try w.glassModal(c, view, rect(60, 20, 680, 420), .{
                    .id = b.id("test.settings.modal"),
                    .open = &self.modal_open,
                    .motion = .none,
                    .content = paintModalBody,
                });
            }
        }
    };

    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(a, 800, 480, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    var host = Host{ .frame = .{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} } };
    tester.setView(Host.draw, &host);
    try tester.frame();

    // 1. Direct right-click over the assistant message opens the chat context menu.
    const msg_pt = b.Point{ .x = 320, .y = 120 };
    try tester.ctx.feed(.{ .context = msg_pt });
    try tester.frame();
    try t.expect(work.timeline.annotations.context_open);
    const opened_serial = work.timeline.annotations.context_opened_serial;

    // 2. Right-clicking INSIDE the open context menu must NOT penetrate to re-open/move it.
    const menu_pt = b.Point{ .x = msg_pt.x + 24, .y = msg_pt.y + 20 };
    try tester.ctx.feed(.{ .context = menu_pt });
    try tester.frame();
    try t.expect(work.timeline.annotations.context_open);
    try t.expectEqual(opened_serial, work.timeline.annotations.context_opened_serial);

    // 3. Opening a modal (Settings) clears any lingering chat menu and blocks right-clicks inside the modal.
    host.modal_open = true;
    try tester.frame();
    try t.expect(tester.ctx.has_modal);
    try tester.ctx.feed(.{ .context = msg_pt });
    try tester.frame();
    try t.expect(host.modal_open);
    try t.expect(!work.timeline.annotations.context_open);
    host.modal_open = false;
    try tester.frame();
    try tester.frame();

    // 4. Right-clicking INSIDE a non-modal popover over the chat message must NOT penetrate.
    host.popover_open = true;
    try tester.frame();
    try tester.ctx.feed(.{ .context = msg_pt });
    try tester.frame();
    try t.expect(host.popover_open);
    try t.expect(!work.timeline.annotations.context_open);
}

test "scrolled-up live turn receives new messages silently without nudging viewport or scroll trajectory" {
    const t = std.testing;
    const a = t.allocator;

    const Fixture = struct {
        fn buildSnap(alloc: std.mem.Allocator, cutoff: i64, state: []const u8, extra_entries: []const u8) !std.json.Parsed(b.p.Snapshot) {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(alloc);
            try buf.print(alloc,
                \\{{"CutoffSeq":{d},"Threads":[{{"ID":"t1","ProjectID":"p1","Runtime":"codex"}}],
                \\"Runs":[{{"ID":"r1","ThreadID":"t1","State":"{s}","Runtime":"codex","StartedAt":"2026-12-26T10:00:00Z"}}],
                \\"Timeline":[{{"Seq":1,"ID":"u1","RunID":"r1","Kind":"input","Text":"持续优化，确保达到目标"}}
            , .{ cutoff, state });
            var seq: usize = 2;
            for (0..35) |step| {
                try buf.print(alloc,
                    \\,{{"Seq":{d},"ID":"t{d}_1","RunID":"r1","Kind":"tool","Title":"shell","Text":"zig build test","Status":"completed","StartedAt":"2026-12-26T10:00:01Z","EndedAt":"2026-12-26T10:00:02Z"}}
                    \\,{{"Seq":{d},"ID":"t{d}_2","RunID":"r1","Kind":"tool","Title":"read","Text":"{{\"path\":\"chat.zig\"}}","Status":"completed","StartedAt":"2026-12-26T10:00:02Z","EndedAt":"2026-12-26T10:00:03Z"}}
                    \\,{{"Seq":{d},"ID":"a{d}","RunID":"r1","Kind":"assistant","Phase":"commentary","Status":"completed","Text":"第 {d} 轮验证已通过，检查了多选框、本地 CEF 回归以及实时输出节奏。接下来继续验证下一组场景。"}}
                , .{ seq, step, seq + 1, step, seq + 2, step, step + 1 });
                seq += 3;
            }
            const live_tools = [_][]const u8{ "shell", "read", "search", "edit", "web_search", "mcp", "computer", "grep" };
            for (live_tools, 0..) |title, ti| {
                const st_str = if (ti + 1 == live_tools.len and extra_entries.len == 0) "running" else "completed";
                try buf.print(alloc,
                    \\,{{"Seq":{d},"ID":"lt{d}","RunID":"r1","Kind":"tool","Title":"{s}","Text":"arg {d}","Status":"{s}","StartedAt":"2026-12-26T10:01:00Z"}}
                , .{ seq, ti, title, ti, st_str });
                seq += 1;
            }
            if (extra_entries.len > 0) try buf.appendSlice(alloc, extra_entries);
            try buf.appendSlice(alloc, "]}");
            return b.p.parse(b.p.Snapshot, alloc, buf.items);
        }

        const Host = struct {
            frame: b.Frame,
            fn draw(c: *b.C, area: b.R) !void {
                const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
                self.frame.c = c;
                self.frame.snap = self.frame.store.snapshot.?.value;
                self.frame.run = null;
                try b.sidebar.prepare(&self.frame);
                try self.frame.s.compose.bind(&self.frame);
                const prev = c.user_data;
                c.user_data = &self.frame;
                defer c.user_data = prev;
                const anchor = try prepare(&self.frame);
                try paintWithHeader(&self.frame, area, 43, 170, false, anchor);
            }
        };
    };

    var store = try b.Store.init(a, "scrolled-live-silent");
    defer store.deinit();
    store.connected = true;
    try store.select("p1", "t1");
    try store.applySnapshot(try Fixture.buildSnap(a, 1, "running", ""), "t1");

    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(a, 960, 760, true);
    defer tester.deinit();
    var host = Fixture.Host{ .frame = .{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} } };
    tester.setView(Fixture.Host.draw, &host);
    try tester.frame();
    try tester.advance(400);
    const s = &work.timeline;

    // 1. Near-bottom scrolled up (~100 DIP, "回到底部" visible): superseding an 8-row live tool
    //    group with a short new assistant reply must defer folding so maxScroll() never shrinks
    //    into scroll_y and anchor Y / scroll_y stay locked at 0.00 DIP drift.
    try tester.wheel(480, 360, -100);
    for (0..40) |_| try tester.advance(16);
    try t.expect(!s.list.following_bottom);
    try t.expect(s.list.maxScroll() - s.list.scroll_y > 40);
    const near_anchor = s.list.visibleRange(s.list.viewport_h, 0).first;
    const near_anchor_y = s.list.rowOffset(near_anchor) - s.list.scroll_y;
    const near_scroll = s.list.scroll_y;

    try store.applySnapshot(try Fixture.buildSnap(a, 2, "running",
        \\,{"Seq":200,"ID":"new_a1","RunID":"r1","Kind":"assistant","Phase":"commentary","Status":"inProgress","Text":"新消息开始输出。"}
    ), "t1");
    for (0..30) |_| {
        try tester.advance(16);
        try t.expectApproxEqAbs(near_anchor_y, s.list.rowOffset(near_anchor) - s.list.scroll_y, 0.01);
        try t.expectApproxEqAbs(near_scroll, s.list.scroll_y, 0.01);
        try t.expectEqual(@as(usize, 0), s.turn_folds.count());
        try t.expectEqual(@as(usize, 0), s.arrival_times.count());
        try t.expectEqual(@as(usize, 0), s.measurements.items.len);
    }
    try t.expect(s.deferred_folds.count() > 0);

    // 2. Mid-history stationary: new tool bursts & assistant replies arrive silently at 0 FPS
    //    without offscreen fold/arrival animations, and new offscreen tool rows immediately
    //    receive full height instead of being stuck at 14 DIP.
    s.list.scrollTo(@max(0, s.list.maxScroll() - 1500));
    try tester.advance(16);
    try tester.advance(16);
    try t.expect(!s.list.following_bottom);
    const mid_anchor = s.list.visibleRange(s.list.viewport_h, 0).first;
    const mid_anchor_y = s.list.rowOffset(mid_anchor) - s.list.scroll_y;
    const mid_scroll = s.list.scroll_y;

    try store.applySnapshot(try Fixture.buildSnap(a, 3, "running",
        \\,{"Seq":200,"ID":"new_a1","RunID":"r1","Kind":"assistant","Phase":"commentary","Status":"completed","Text":"新消息开始输出，并且已经完成了这一小段总结。"}
        \\,{"Seq":201,"ID":"new_t1","RunID":"r1","Kind":"tool","Title":"shell","Text":"echo 1","Status":"running"}
    ), "t1");
    for (0..30) |_| {
        try tester.advance(16);
        try t.expectApproxEqAbs(mid_anchor_y, s.list.rowOffset(mid_anchor) - s.list.scroll_y, 0.01);
        try t.expectApproxEqAbs(mid_scroll, s.list.scroll_y, 0.01);
        try t.expectEqual(@as(usize, 0), s.turn_folds.count());
        try t.expectEqual(@as(usize, 0), s.tool_arrivals.count());
        try t.expectEqual(@as(usize, 0), s.tool_flips.count());
        try t.expectEqual(@as(usize, 0), s.arrival_times.count());
        try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());
    }
    const tail_idx = s.segments.items.len - 1 + @as(usize, @intFromBool(s.history_slot));
    try t.expect(s.list.rowHeight(tail_idx) >= 60.0);

    // 3. Active wheel scroll trajectory comparison (live messages arriving mid-scroll vs
    //    undisturbed control): scroll_y, target_y, velocity, motion match identically and
    //    hardware scroll_blit stays enabled.
    var ctrl_store = try b.Store.init(a, "scrolled-live-control");
    defer ctrl_store.deinit();
    ctrl_store.connected = true;
    try ctrl_store.select("p1", "t1");
    try ctrl_store.applySnapshot(try Fixture.buildSnap(a, 3, "running",
        \\,{"Seq":200,"ID":"new_a1","RunID":"r1","Kind":"assistant","Phase":"commentary","Status":"completed","Text":"新消息开始输出，并且已经完成了这一小段总结。"}
        \\,{"Seq":201,"ID":"new_t1","RunID":"r1","Kind":"tool","Title":"shell","Text":"echo 1","Status":"running"}
    ), "t1");
    var ctrl_work = try b.WorkbenchState.init(a);
    defer ctrl_work.deinit();
    const ctrl_tester = try b.ui.tester.Tester.init(a, 960, 760, true);
    defer ctrl_tester.deinit();
    var ctrl_host = Fixture.Host{ .frame = .{ .c = ctrl_tester.ctx, .s = &ctrl_work, .store = &ctrl_store, .snap = .{} } };
    ctrl_tester.setView(Fixture.Host.draw, &ctrl_host);
    try ctrl_tester.frame();
    try ctrl_tester.advance(400);
    const cs = &ctrl_work.timeline;

    const start_y = @max(0, cs.list.maxScroll() - 1200);
    s.list.scrollTo(start_y);
    cs.list.scrollTo(start_y);
    try tester.advance(16);
    try ctrl_tester.advance(16);

    try tester.wheel(480, 360, -300);
    try ctrl_tester.wheel(480, 360, -300);
    try tester.advance(16);
    try ctrl_tester.advance(16);

    try store.applySnapshot(try Fixture.buildSnap(a, 4, "running",
        \\,{"Seq":200,"ID":"new_a1","RunID":"r1","Kind":"assistant","Phase":"commentary","Status":"completed","Text":"新消息开始输出，并且已经完成了这一小段总结。"}
        \\,{"Seq":201,"ID":"new_t1","RunID":"r1","Kind":"tool","Title":"shell","Text":"echo 1","Status":"completed"}
        \\,{"Seq":202,"ID":"new_t2","RunID":"r1","Kind":"tool","Title":"read","Text":"{\"path\":\"mod.zig\"}","Status":"completed"}
        \\,{"Seq":203,"ID":"new_a2","RunID":"r1","Kind":"assistant","Phase":"commentary","Status":"inProgress","Text":"又一条新消息开始流式输出，确保滚动轨迹不受任何干扰。"}
    ), "t1");

    for (0..12) |_| {
        try tester.advance(16);
        try ctrl_tester.advance(16);
        try t.expectApproxEqAbs(cs.list.scroll_y, s.list.scroll_y, 0.01);
        try t.expectApproxEqAbs(cs.list.target_y, s.list.target_y, 0.01);
        try t.expectApproxEqAbs(cs.list.velocity, s.list.velocity, 0.1);
        try t.expectEqual(cs.list.motion, s.list.motion);
        try t.expectEqual(@as(usize, 0), s.turn_folds.count());
        if (ctrl_tester.ctx.scene.scroll_blit != null) {
            try t.expect(tester.ctx.scene.scroll_blit != null);
        }
    }

    // 4. Downward wheel scroll while not at bottom: new message arriving mid-trajectory
    //    must keep scroll_y, target_y, velocity, and motion identical to control too.
    for (0..30) |_| {
        try tester.advance(16);
        try ctrl_tester.advance(16);
    }
    try tester.wheel(480, 360, 260);
    try ctrl_tester.wheel(480, 360, 260);
    try tester.advance(16);
    try ctrl_tester.advance(16);
    try store.applySnapshot(try Fixture.buildSnap(a, 5, "running",
        \\,{"Seq":200,"ID":"new_a1","RunID":"r1","Kind":"assistant","Phase":"commentary","Status":"completed","Text":"新消息开始输出，并且已经完成了这一小段总结。"}
        \\,{"Seq":201,"ID":"new_t1","RunID":"r1","Kind":"tool","Title":"shell","Text":"echo 1","Status":"completed"}
        \\,{"Seq":202,"ID":"new_t2","RunID":"r1","Kind":"tool","Title":"read","Text":"{\"path\":\"mod.zig\"}","Status":"completed"}
        \\,{"Seq":203,"ID":"new_a2","RunID":"r1","Kind":"assistant","Phase":"commentary","Status":"completed","Text":"又一条新消息开始流式输出，确保滚动轨迹不受任何干扰。"}
        \\,{"Seq":204,"ID":"new_t3","RunID":"r1","Kind":"tool","Title":"grep","Text":"scroll","Status":"running"}
    ), "t1");
    for (0..10) |_| {
        try tester.advance(16);
        try ctrl_tester.advance(16);
        try t.expectApproxEqAbs(cs.list.scroll_y, s.list.scroll_y, 0.01);
        try t.expectApproxEqAbs(cs.list.target_y, s.list.target_y, 0.01);
        try t.expectApproxEqAbs(cs.list.velocity, s.list.velocity, 0.1);
        try t.expectEqual(cs.list.motion, s.list.motion);
    }

    // 5. Live turn completing while the reader is scrolled up inside it keeps the turn
    //    expanded and preserves the exact reading position with 0.00 DIP drift.
    for (0..30) |_| try tester.advance(16);
    const comp_anchor = s.list.visibleRange(s.list.viewport_h, 0).first;
    const comp_anchor_y = s.list.rowOffset(comp_anchor) - s.list.scroll_y;
    const comp_scroll = s.list.scroll_y;
    try store.applySnapshot(try Fixture.buildSnap(a, 6, "completed",
        \\,{"Seq":200,"ID":"new_a1","RunID":"r1","Kind":"assistant","Phase":"commentary","Status":"completed","Text":"新消息开始输出，并且已经完成了这一小段总结。"}
        \\,{"Seq":201,"ID":"new_t1","RunID":"r1","Kind":"tool","Title":"shell","Text":"echo 1","Status":"completed"}
        \\,{"Seq":202,"ID":"new_t2","RunID":"r1","Kind":"tool","Title":"read","Text":"{\"path\":\"mod.zig\"}","Status":"completed"}
        \\,{"Seq":203,"ID":"new_a2","RunID":"r1","Kind":"assistant","Phase":"commentary","Status":"completed","Text":"又一条新消息开始流式输出，确保滚动轨迹不受任何干扰。"}
        \\,{"Seq":204,"ID":"new_t3","RunID":"r1","Kind":"tool","Title":"grep","Text":"scroll","Status":"completed"}
        \\,{"Seq":205,"ID":"final_a","RunID":"r1","Kind":"assistant","Phase":"final_answer","Status":"completed","Text":"全部完成。"}
    ), "t1");
    for (0..25) |_| {
        try tester.advance(16);
        try t.expectApproxEqAbs(comp_anchor_y, s.list.rowOffset(comp_anchor) - s.list.scroll_y, 0.01);
        try t.expectApproxEqAbs(comp_scroll, s.list.scroll_y, 0.01);
    }
    try t.expect(s.expanded.contains(turnKey("t1", "r1")));

    // 6. Returning to bottom drains deferred folds cleanly and sticks to maxScroll().
    s.list.setStickToBottom(true);
    try tester.advance(16);
    try t.expectEqual(@as(usize, 0), s.deferred_folds.count());
    try t.expect(s.list.following_bottom);
    try t.expectApproxEqAbs(s.list.maxScroll(), s.list.scroll_y, 0.01);
}

test "live turn completing near bottom keeps final open tool block deferred until returning to bottom" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "near-bottom-turn-complete");
    defer store.deinit();
    store.connected = true;
    try store.select("p1", "t1");

    const makeSnap = struct {
        fn build(alloc: std.mem.Allocator, cutoff: i64, state: []const u8, done_answer: bool) !std.json.Parsed(b.p.Snapshot) {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(alloc);
            try buf.print(alloc,
                \\{{"CutoffSeq":{d},"Threads":[{{"ID":"t1","ProjectID":"p1","Runtime":"codex"}}],
                \\"Runs":[{{"ID":"r1","ThreadID":"t1","State":"{s}","Runtime":"codex","StartedAt":"2026-12-26T10:00:00Z"}}],
                \\"Timeline":[{{"Seq":1,"ID":"u1","RunID":"r1","Kind":"input","Text":"检查列表"}}
            , .{ cutoff, state });
            var seq: usize = 2;
            for (0..18) |i| {
                try buf.print(alloc,
                    \\,{{"Seq":{d},"ID":"a{d}","RunID":"r1","Kind":"assistant","Phase":"commentary","Status":"completed","Text":"历史步骤 {d} 输出内容，确保对话高度超过多屏视口。"}}
                , .{ seq, i, i });
                seq += 1;
            }
            const kinds = [_][]const u8{ "shell", "read", "search", "edit", "web_search", "mcp", "computer", "grep" };
            for (kinds, 0..) |k, ti| {
                const st_str = if (!done_answer and ti + 1 == kinds.len) "running" else "completed";
                try buf.print(alloc,
                    \\,{{"Seq":{d},"ID":"lt{d}","RunID":"r1","Kind":"tool","Title":"{s}","Text":"item {d}","Status":"{s}"}}
                , .{ seq, ti, k, ti, st_str });
                seq += 1;
            }
            if (done_answer) {
                try buf.print(alloc,
                    \\,{{"Seq":{d},"ID":"final","RunID":"r1","Kind":"assistant","Phase":"final_answer","Status":"completed","Text":"已完成。"}}
                , .{seq});
            }
            try buf.appendSlice(alloc, "]}");
            return b.p.parse(b.p.Snapshot, alloc, buf.items);
        }
    }.build;

    const Host = struct {
        frame: b.Frame,
        fn draw(c: *b.C, area: b.R) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            self.frame.c = c;
            self.frame.snap = self.frame.store.snapshot.?.value;
            self.frame.run = null;
            try b.sidebar.prepare(&self.frame);
            try self.frame.s.compose.bind(&self.frame);
            const prev = c.user_data;
            c.user_data = &self.frame;
            defer c.user_data = prev;
            const anchor = try prepare(&self.frame);
            try paintWithHeader(&self.frame, area, 43, 170, false, anchor);
        }
    };

    try store.applySnapshot(try makeSnap(a, 1, "running", false), "t1");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(a, 960, 760, true);
    defer tester.deinit();
    var host = Host{ .frame = .{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} } };
    tester.setView(Host.draw, &host);
    try tester.frame();
    try tester.advance(400);

    const s = &work.timeline;
    try tester.wheel(480, 360, -100);
    for (0..40) |_| try tester.advance(16);
    try t.expect(!s.list.following_bottom);
    const anchor_idx = s.list.visibleRange(s.list.viewport_h, 0).first;
    const anchor_y = s.list.rowOffset(anchor_idx) - s.list.scroll_y;
    const scroll_before = s.list.scroll_y;

    try store.applySnapshot(try makeSnap(a, 2, "completed", true), "t1");
    for (0..25) |_| {
        try tester.advance(16);
        try t.expectApproxEqAbs(anchor_y, s.list.rowOffset(anchor_idx) - s.list.scroll_y, 0.01);
        try t.expectApproxEqAbs(scroll_before, s.list.scroll_y, 0.01);
    }
    try t.expect(s.deferred_folds.count() > 0);
}

test "tool and CUA handoffs keep live status visible and heights monotonic without Frame-0 flicker" {
    const t = std.testing;
    const a = t.allocator;
    var store = try b.Store.init(a, "cua-tool-handoff-no-flicker");
    defer store.deinit();
    store.connected = true;
    try store.select("p1", "t1");

    const buildSnap = struct {
        fn make(alloc: std.mem.Allocator, cutoff: i64, tail_entries: []const u8) !std.json.Parsed(b.p.Snapshot) {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(alloc);
            try buf.print(alloc,
                \\{{"CutoffSeq":{d},"Threads":[{{"ID":"t1","ProjectID":"p1","Runtime":"codex"}}],
                \\"Runs":[
                \\  {{"ID":"q1","ThreadID":"t1","State":"queued","Runtime":"codex","Input":"交还的样式重新设计一下 UI展示层向ego-lite靠近 特效也是 你可以启动ego-lite去截图复刻","CreatedAt":"2026-12-26T11:34:00Z"}},
                \\  {{"ID":"r1","ThreadID":"t1","State":"running","Runtime":"codex","StartedAt":"2026-12-26T11:30:00Z"}}
                \\],
                \\"Timeline":[{{"Seq":1,"ID":"u1","RunID":"r1","Kind":"input","Text":"开始验证交接"}}
            , .{cutoff});
            var seq: usize = 2;
            for (0..12) |step| {
                try buf.print(alloc,
                    \\,{{"Seq":{d},"ID":"p_t{d}","RunID":"r1","Kind":"tool","Title":"shell","Text":"echo {d}","Status":"completed","StartedAt":"2026-12-26T11:30:01Z","EndedAt":"2026-12-26T11:30:02Z"}}
                    \\,{{"Seq":{d},"ID":"p_a{d}","RunID":"r1","Kind":"assistant","Phase":"commentary","Status":"completed","Text":"第 {d} 轮验证完成：跨标签测试里，代理从标签 5 发起交接，旧引用被拒绝。"}}
                , .{ seq, step, step, seq + 1, step, step });
                seq += 2;
            }
            try buf.appendSlice(alloc, tail_entries);
            try buf.appendSlice(alloc, "]}");
            return b.p.parse(b.p.Snapshot, alloc, buf.items);
        }
    }.make;

    const Host = struct {
        frame: b.Frame,
        fn draw(c: *b.C, area: b.R) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            self.frame.c = c;
            self.frame.snap = self.frame.store.snapshot.?.value;
            self.frame.run = null;
            try b.sidebar.prepare(&self.frame);
            try self.frame.s.compose.bind(&self.frame);
            const prev = c.user_data;
            c.user_data = &self.frame;
            defer c.user_data = prev;
            const anchor = try prepare(&self.frame);
            try paintWithHeader(&self.frame, area, 43, 170, false, anchor);
        }
    };

    try store.applySnapshot(try buildSnap(a, 1, ""), "t1");
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    work.language = .zh_CN;
    const tester = try b.ui.tester.Tester.init(a, 960, 760, true);
    defer tester.deinit();
    var host = Host{ .frame = .{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} } };
    tester.setView(Host.draw, &host);
    try tester.frame();
    try tester.advance(400);

    const s = &work.timeline;
    const q_cancel = b.keyId(b.keyId(b.id("queued.run"), "q1"), "cancel");
    const status_id = b.keyId(b.id("trace.now"), "r1");
    const hitY = struct {
        fn get(tst: *b.ui.tester.Tester, id: u64) ?f32 {
            for (tst.ctx.layout.hitRegions()) |hit| {
                if (hit.id == id and !hit.rect.intersect(hit.clip).isEmpty()) return hit.rect.y;
            }
            return null;
        }
    }.get;

    // 1. assistant commentary -> first tool group with a queued bubble below:
    //    The status must stay visible without a dip in height or scroll position.
    const before_h = s.list.totalHeight();
    const before_scroll = s.list.scroll_y;
    const before_status_y = hitY(tester, status_id) orelse return error.MissingStatus;
    const before_queue_y = hitY(tester, q_cancel) orelse return error.MissingQueue;

    const t1 =
        \\,{"Seq":100,"ID":"ed1","RunID":"r1","Kind":"tool","Title":"edit","Text":"{\"path\":\"invoke.cjs\"}","Status":"inProgress","StartedAt":"2026-12-26T11:34:10Z"}
    ;
    try store.applySnapshot(try buildSnap(a, 2, t1), "t1");
    var prev_h = before_h;
    var prev_scroll = before_scroll;
    for (0..8) |fi| {
        try tester.advance(16);
        try t.expect(s.list.totalHeight() >= prev_h - 0.01);
        try t.expect(s.list.scroll_y >= prev_scroll - 0.01);
        const sy = hitY(tester, s.segments.getLast().key) orelse return error.MissingToolHeader;
        if (fi == 0) try t.expectApproxEqAbs(before_status_y, sy, 1.0);
        try t.expectApproxEqAbs(before_queue_y, hitY(tester, q_cancel) orelse return error.MissingQueue, 0.5);
        try t.expectEqual(@as(usize, 0), s.measurements.items.len);
        try t.expectApproxEqAbs(@as(f32, 0), s.paint_offset, 0.01);
        prev_h = s.list.totalHeight();
        prev_scroll = s.list.scroll_y;
    }
    try tester.advance(400);

    // 2. edit -> CUA (get_window_state) -> consecutive CUA (zoom failed -> click):
    //    distinct category arrives smoothly without measurements/paint_offset; consecutive
    //    CUA calls merge onto one row with in-place flip and zero height/scroll drift.
    const t2 =
        \\,{"Seq":100,"ID":"ed1","RunID":"r1","Kind":"tool","Title":"edit","Text":"{\"path\":\"invoke.cjs\"}","Status":"completed","StartedAt":"2026-12-26T11:34:10Z","EndedAt":"2026-12-26T11:34:11Z"}
        \\,{"Seq":101,"ID":"cua1","RunID":"r1","Kind":"tool","Title":"kephal_computer / get_window_state","Text":"{\"window_id\":123}","Status":"inProgress","StartedAt":"2026-12-26T11:34:12Z"}
    ;
    prev_h = s.list.totalHeight();
    try store.applySnapshot(try buildSnap(a, 3, t2), "t1");
    for (0..8) |_| {
        try tester.advance(16);
        try t.expect(s.list.totalHeight() >= prev_h - 0.01);
        try t.expect(hitY(tester, s.segments.getLast().key) != null);
        try t.expectEqual(@as(usize, 0), s.measurements.items.len);
        try t.expectApproxEqAbs(@as(f32, 0), s.paint_offset, 0.01);
        prev_h = s.list.totalHeight();
    }
    try tester.advance(400);

    const t3 =
        \\,{"Seq":100,"ID":"ed1","RunID":"r1","Kind":"tool","Title":"edit","Text":"{\"path\":\"invoke.cjs\"}","Status":"completed","StartedAt":"2026-12-26T11:34:10Z","EndedAt":"2026-12-26T11:34:11Z"}
        \\,{"Seq":101,"ID":"cua1","RunID":"r1","Kind":"tool","Title":"kephal_computer / get_window_state","Text":"{\"window_id\":123}","Status":"completed","StartedAt":"2026-12-26T11:34:12Z","EndedAt":"2026-12-26T11:34:13Z"}
        \\,{"Seq":102,"ID":"cua2","RunID":"r1","Kind":"tool","Title":"kephal_computer / zoom","Text":"{}","Status":"failed","StartedAt":"2026-12-26T11:34:13Z","EndedAt":"2026-12-26T11:34:14Z"}
    ;
    const pre_flip_h = s.list.totalHeight();
    const pre_flip_scroll = s.list.scroll_y;
    try store.applySnapshot(try buildSnap(a, 4, t3), "t1");
    for (0..8) |_| {
        try tester.advance(16);
        try t.expectApproxEqAbs(pre_flip_h, s.list.totalHeight(), 0.01);
        try t.expectApproxEqAbs(pre_flip_scroll, s.list.scroll_y, 0.01);
        try t.expectEqual(@as(usize, 0), s.measurements.items.len);
        try t.expectApproxEqAbs(@as(f32, 0), s.paint_offset, 0.01);
    }
    try tester.advance(400);

    // 3. Tool initially classified as MCP, then updated to kephal_computer (merges into
    //    preceding CUA slot): stale tool_arrivals must be pruned immediately so toolRowsHeight
    //    never collapses below 2 * 28 = 56 DIP.
    const t4a = t3 ++
        \\,{"Seq":103,"ID":"re1","RunID":"r1","Kind":"tool","Title":"MCP","Text":"{}","Status":"inProgress","StartedAt":"2026-12-26T11:34:15Z"}
    ;
    try store.applySnapshot(try buildSnap(a, 5, t4a), "t1");
    try tester.advance(16);
    try t.expectEqual(@as(usize, 1), s.tool_arrivals.count());

    const t4b = t3 ++
        \\,{"Seq":103,"ID":"re1","RunID":"r1","Kind":"tool","Title":"kephal_computer / click","Text":"{\"x\":10,\"y\":20}","Status":"inProgress","StartedAt":"2026-12-26T11:34:15Z"}
    ;
    try store.applySnapshot(try buildSnap(a, 6, t4b), "t1");
    for (0..6) |_| {
        try tester.advance(16);
        try t.expectEqual(@as(usize, 0), s.tool_arrivals.count());
        try t.expectApproxEqAbs(pre_flip_h, s.list.totalHeight(), 0.01);
        try t.expectApproxEqAbs(@as(f32, 56.0), toolRowsHeight(&host.frame, s.segments.getLast()), 0.01);
        try t.expectEqual(@as(usize, 0), s.measurements.items.len);
        try t.expectApproxEqAbs(@as(f32, 0), s.paint_offset, 0.01);
    }

    // 4. Slightly scrolled up (rem = 25 DIP, below the 40 DIP "回到底部" pill threshold):
    //    incoming tool must not move scroll_y or trigger post-paint measurement jolts.
    try tester.advance(400);
    try tester.wheel(480, 360, -25);
    for (0..30) |_| try tester.advance(16);
    try t.expect(!s.list.following_bottom);
    const nudged_scroll = s.list.scroll_y;
    const nudged_header_y = hitY(tester, s.segments.getLast().key) orelse return error.MissingToolHeader;
    const t5 = t4b ++
        \\,{"Seq":104,"ID":"sh1","RunID":"r1","Kind":"tool","Title":"shell","Text":"echo ok","Status":"inProgress","StartedAt":"2026-12-26T11:34:16Z"}
    ;
    try store.applySnapshot(try buildSnap(a, 7, t5), "t1");
    for (0..6) |_| {
        try tester.advance(16);
        try t.expectApproxEqAbs(nudged_scroll, s.list.scroll_y, 0.01);
        try t.expectApproxEqAbs(nudged_header_y, hitY(tester, s.segments.getLast().key) orelse return error.MissingToolHeader, 0.5);
        try t.expectEqual(@as(usize, 0), s.measurements.items.len);
        try t.expectApproxEqAbs(@as(f32, 0), s.paint_offset, 0.01);
    }

    // 5. The first tool header must be visible immediately after reasoning.
    s.list.setStickToBottom(true);
    try tester.advance(16);
    const t6 = t5 ++
        \\,{"Seq":105,"ID":"rs1","RunID":"r1","Kind":"reasoning","Text":"检查窗口句柄并准备点击。","Status":"inProgress"}
    ;
    try store.applySnapshot(try buildSnap(a, 8, t6), "t1");
    try tester.advance(400);
    const t7 = t5 ++
        \\,{"Seq":105,"ID":"rs1","RunID":"r1","Kind":"reasoning","Text":"检查窗口句柄并准备点击。","Status":"completed"}
        \\,{"Seq":106,"ID":"cua3","RunID":"r1","Kind":"tool","Title":"kephal_computer / click","Text":"{\"x\":42,\"y\":84}","Status":"inProgress"}
    ;
    try store.applySnapshot(try buildSnap(a, 9, t7), "t1");
    for (0..4) |_| {
        try tester.advance(16);
        try t.expect(hitY(tester, s.segments.getLast().key) != null);
        try t.expectEqual(@as(usize, 0), s.measurements.items.len);
    }

    // 6. A burst can interrupt the reveal of the preceding reasoning row,
    // then push it outside the last three measured rows before it settles.
    const tools_open = t7 ++
        \\,{"Seq":107,"ID":"run2","RunID":"r1","Kind":"tool","Title":"shell","Text":"ls","Status":"completed"}
        \\,{"Seq":108,"ID":"run3","RunID":"r1","Kind":"tool","Title":"edit","Text":"file.zig","Status":"completed"}
        \\,{"Seq":109,"ID":"run4","RunID":"r1","Kind":"tool","Title":"shell","Text":"test","Status":"completed"}
    ;
    const thinking = tools_open ++
        \\,{"Seq":110,"ID":"thought1","RunID":"r1","Kind":"reasoning","Text":"检查工作区和输入框的位置。","Status":"completed"}
    ;
    const next_tool = thinking ++
        \\,{"Seq":111,"ID":"run5","RunID":"r1","Kind":"tool","Title":"shell","Text":"test","Status":"completed"}
    ;
    const second_thought = next_tool ++
        \\,{"Seq":112,"ID":"thought2","RunID":"r1","Kind":"reasoning","Text":"核对窗口大小。","Status":"completed"}
    ;
    const second_tool = second_thought ++
        \\,{"Seq":113,"ID":"run6","RunID":"r1","Kind":"tool","Title":"edit","Text":"test","Status":"completed"}
    ;
    const commentary = second_tool ++
        \\,{"Seq":114,"ID":"update","RunID":"r1","Kind":"assistant","Phase":"commentary","Text":"已经确认。","Status":"completed"}
    ;
    const settled_thought = commentary ++
        \\,{"Seq":115,"ID":"thought3","RunID":"r1","Kind":"reasoning","Text":"检查完整内容。","Status":"completed"}
    ;
    const final_tool = settled_thought ++
        \\,{"Seq":116,"ID":"run7","RunID":"r1","Kind":"tool","Title":"read","Text":"test","Status":"completed"}
    ;
    const batched = final_tool ++
        \\,{"Seq":117,"ID":"thought4","RunID":"r1","Kind":"reasoning","Text":"检查结果。","Status":"completed"}
        \\,{"Seq":118,"ID":"run8","RunID":"r1","Kind":"tool","Title":"shell","Text":"test","Status":"inProgress"}
    ;
    try store.applySnapshot(try buildSnap(a, 10, tools_open), "t1");
    for (0..32) |_| try tester.advance(16);
    // Track the last settled commentary above the two outgoing steps.
    const marker = s.segments.items.len - 4;
    try t.expect(b.same(store.timeline[s.segments.items[marker].start].Kind, "assistant"));
    const marker_y = s.list.rowOffset(marker) - s.list.scroll_y;
    try t.expect(marker_y > 0 and marker_y < s.list.viewport_h);
    var y = marker_y;
    const events = [_]struct { data: []const u8, frames: usize }{
        .{ .data = thinking, .frames = 4 },
        .{ .data = next_tool, .frames = 3 },
        .{ .data = second_thought, .frames = 2 },
        .{ .data = second_tool, .frames = 2 },
        .{ .data = commentary, .frames = 27 },
        .{ .data = settled_thought, .frames = 31 },
        .{ .data = final_tool, .frames = 30 },
        .{ .data = batched, .frames = 30 },
    };
    for (events, 11..) |event, cutoff| {
        try store.applySnapshot(try buildSnap(a, @intCast(cutoff), event.data), "t1");
        for (0..event.frames) |frame| {
            try tester.advance(16);
            const tail = s.segments.getLast();
            const next_y = s.list.rowOffset(marker) - s.list.scroll_y;
            // No single frame should displace the text by half a tool row.
            try t.expect(@abs(next_y - y) < 14);
            try t.expectApproxEqAbs(before_queue_y, hitY(tester, q_cancel) orelse return error.MissingQueue, 0.5);
            try t.expectEqual(0, s.measurements.items.len);
            if (tail.kind == .tools) {
                try t.expect(hitY(tester, tail.key) != null);
                if (frame == 0) try t.expect(s.reply_intro != null and s.turn_folds.count() != 0);
            }
            y = next_y;
        }
    }
    try t.expect(s.reply_intro == null and s.turn_folds.count() == 0);
    try t.expect(s.list.following_bottom and s.list.scroll_y == s.list.maxScroll());

    // Reduced motion must publish the final geometry in the arrival frame.
    tester.ctx.scheduler.reduce_motion = true;
    const instant = batched ++
        \\,{"Seq":119,"ID":"thought5","RunID":"r1","Kind":"reasoning","Text":"结束检查。","Status":"completed"}
        \\,{"Seq":120,"ID":"run9","RunID":"r1","Kind":"tool","Title":"read","Text":"file.zig","Status":"inProgress"}
    ;
    try store.applySnapshot(try buildSnap(a, 19, instant), "t1");
    try tester.advance(16);
    const snapped = s.list.scroll_y;
    try t.expect(s.reply_intro == null and hitY(tester, s.segments.getLast().key) != null);
    try tester.advance(16);
    try t.expectEqual(snapped, s.list.scroll_y);
    try t.expectEqual(0, s.turn_folds.count());
}

test "only session changes and their first uncached page snap, including a switch during a send" {
    const t = std.testing;
    const c = try b.C.init(t.allocator, null);
    defer c.deinit();
    var state = try b.WorkbenchState.init(t.allocator);
    defer state.deinit();
    var store = try b.Store.init(t.allocator, "session-launch");
    defer store.deinit();
    try c.beginFrame(900, 640, 1, 1);
    var f = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{}, .project = .{ .ID = "p" } };
    try store.select("p", "");
    _ = try prepare(&f);
    recordLaunch(&f, rect(100, 100, 300, 50), "first");
    try store.select("p", "created");
    try t.expect(!snapSession(&f));
    _ = try prepare(&f);
    try t.expect(state.timeline.launch != null);
    state.timeline.loading_since = c.now;
    store.timeline_pending = false;
    try t.expect(!snapSession(&f));

    try store.select("p", "other");
    try t.expect(snapSession(&f));
    _ = try prepare(&f);
    try t.expect(state.timeline.launch == null);
    state.timeline.loading_since = c.now;
    try t.expect(!snapSession(&f));
    store.timeline_pending = false;
    try t.expect(snapSession(&f));
    _ = try prepare(&f);
    try t.expect(!snapSession(&f));
    _ = try c.finishFrame(false);
}

test "session switches paint history at its resting pose on the first populated frame" {
    const t = std.testing;
    const a = t.allocator;
    const Tester = b.ui.tester.Tester;
    const tester = try Tester.init(a, 960, 720, false);
    defer tester.deinit();

    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    var store = try b.Store.init(a, "session-snap");
    defer store.deinit();
    store.connected = true;

    const snap_t1_json =
        \\{"CutoffSeq":2,"Projects":[{"ID":"p1","Name":"Proj"}],"Threads":[
        \\  {"ID":"t1","ProjectID":"p1","Runtime":"agy","Title":"First","LastActiveAt":"first"},
        \\  {"ID":"t2","ProjectID":"p1","Runtime":"agy","Title":"Second","LastActiveAt":"second"}
        \\],"Runs":[],"Timeline":[
        \\  {"Seq":1,"ID":"a1","Kind":"input","Text":"Thread one question"},
        \\  {"Seq":2,"ID":"a2","Kind":"assistant","Status":"completed","Text":"Thread one reply"}
        \\]}
    ;
    const snap_t2_json =
        \\{"CutoffSeq":4,"Projects":[{"ID":"p1","Name":"Proj"}],"Threads":[
        \\  {"ID":"t1","ProjectID":"p1","Runtime":"agy","Title":"First","LastActiveAt":"first"},
        \\  {"ID":"t2","ProjectID":"p1","Runtime":"agy","Title":"Second","LastActiveAt":"second"}
        \\],"Runs":[],"Timeline":[
        \\  {"Seq":1,"ID":"b1","Kind":"input","Text":"First question in second thread"},
        \\  {"Seq":2,"ID":"b2","Kind":"assistant","Status":"completed","Text":"First answer in second thread"},
        \\  {"Seq":3,"ID":"b3","Kind":"input","Text":"Follow up question in second thread"},
        \\  {"Seq":4,"ID":"b4","Kind":"assistant","Status":"completed","Text":"Latest answer in second thread"}
        \\]}
    ;

    const Host = struct {
        state: *b.WorkbenchState,
        store: *b.Store,
        fn draw(c: *b.C, view: b.R) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            const snap = self.store.snapshot.?.value;
            const thread = blk: {
                for (snap.Threads orelse &.{}) |th| if (b.same(th.ID, self.store.active_thread)) break :blk th;
                break :blk b.p.Thread{};
            };
            var frame = b.Frame{ .c = c, .s = self.state, .store = self.store, .snap = snap, .thread = thread };
            const prev = c.user_data;
            c.user_data = &frame;
            defer c.user_data = prev;
            const anchor = try prepare(&frame);
            try paintWithHeader(&frame, view, 0, 120, false, anchor);
        }
    };
    var host = Host{ .state = &state, .store = &store };
    tester.setView(Host.draw, &host);

    const Check = struct {
        fn settled(ui: *Tester, timeline: *const State, rows: usize) !void {
            try t.expectEqual(rows, timeline.segments.items.len);
            try t.expect(timeline.rows_painted >= rows);
            try t.expect(timeline.known_seeded and !timeline.isCompletionAnimating(ui.ctx.now));
            try t.expectEqual(0, timeline.arrival_times.count());
            var glyphs: usize = 0;
            for (ui.ctx.scene.items.items) |it| {
                try t.expectApproxEqAbs(@as(f32, 1), it.i.transform0[0], 0.0001);
                try t.expectApproxEqAbs(@as(f32, 1), it.i.transform1[1], 0.0001);
                if (it.i.params[0] == 2) {
                    try t.expectApproxEqAbs(@as(f32, 1), it.i.params[3], 0.0001);
                    glyphs += 1;
                }
            }
            try t.expect(glyphs > 0);
            try t.expectEqual(0, ui.ctx.animationRate());
        }
    };

    try store.select("p1", "t1");
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, snap_t1_json), "t1");
    try tester.frame();
    try Check.settled(tester, &state.timeline, 2);

    // A delayed snapshot never replays the old thread or stages the new rows.
    try store.select("p1", "t2");
    try tester.advance(16);
    try t.expect(store.timeline_pending and !state.timeline.known_seeded);
    try t.expectEqual(0, state.timeline.segments.items.len);
    try tester.advance(150);
    try t.expectEqual(0, tester.ctx.animationRate());
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, snap_t2_json), "t2");
    try tester.advance(16);
    try Check.settled(tester, &state.timeline, 4);
    try t.expect(state.timeline.loading_since == null);
    try tester.advance(16);
    try t.expectEqual(b.ui.scene.Mode.unchanged, tester.mode);
    try t.expect(!tester.frameRequested());

    // Switch back before the daemon replies. A valid preview is already complete.
    try store.select("p1", "t1");
    try t.expect(!store.timeline_pending and store.refresh_snapshot and store.timeline_cutoff == 0);
    try tester.advance(8);
    try Check.settled(tester, &state.timeline, 2);
    try t.expectEqualStrings("a2", store.timeline[1].ID);
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, snap_t1_json), "t1");
    try tester.advance(8);
    try Check.settled(tester, &state.timeline, 2);

    // Rapid selection with data ready in the same frame, with and without reduced motion.
    for ([_]bool{ false, true }) |reduced| {
        tester.ctx.scheduler.reduce_motion = reduced;
        try store.select("p1", "t1");
        try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, snap_t1_json), "t1");
        try tester.advance(8);
        try Check.settled(tester, &state.timeline, 2);
        try store.select("p1", "t2");
        try store.applySnapshot(try b.p.parse(b.p.Snapshot, a, snap_t2_json), "t2");
        try tester.advance(8);
        try Check.settled(tester, &state.timeline, 4);
    }
}
