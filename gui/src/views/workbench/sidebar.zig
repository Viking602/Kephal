const std = @import("std");
const b = @import("mod.zig");
const w = b.w;
const rect = b.rect;
const dag_tree = @import("sidebar_dag_tree.zig");
const subagent_tree = @import("sidebar_subagent_tree.zig");
const Editor = b.core.editor_core.EditorCore;
const A = std.mem.Allocator;

pub const DateBucket = enum {
    today,
    yesterday,
    prev_7_days,
    older,

    pub fn label(self: DateBucket, s: *const b.WorkbenchState) []const u8 {
        return switch (self) {
            .today => s.tr("Today", "今天"),
            .yesterday => s.tr("Yesterday", "昨天"),
            .prev_7_days => s.tr("Previous 7 days", "最近 7 天"),
            .older => s.tr("Older", "更早"),
        };
    }
};

pub const NavItem = struct {
    project: []u8,
    thread: []u8,

    fn deinit(self: *NavItem, a: A) void {
        a.free(self.project);
        a.free(self.thread);
    }
};

const Row = union(enum) {
    device,
    device_note,
    request: f32,
    project: usize,
    thread: usize,
    date_header: DateBucket,
    project_overflow: struct { project_index: usize, hidden_count: usize, expanded: bool },
    dag: dag_tree.DagRow,
    subagent: subagent_tree.TreeRow,
};

const RowEntry = struct {
    kind: Row,
    // Indices only. No cached row may borrow strings from a network reply.
    computer: ?usize = null,
    project_key: u64 = 0,
    in_overflow: bool = false,
    subagent_parent_key: u64 = 0,

    fn source(self: RowEntry, f: *const b.Frame) ?b.machines.Choice {
        return if (self.computer) |i| f.computers[i] else null;
    }
    fn thread(self: RowEntry, f: *const b.Frame) b.p.Thread {
        return if (self.source(f)) |dev| dev.catalog.threads[self.kind.thread] else f.snap.Threads.?[self.kind.thread];
    }
    fn selected(self: RowEntry, f: *const b.Frame) bool {
        const v = f.s.machines;
        if (self.source(f)) |dev| {
            const host = v.host orelse return false;
            return b.same(host.peer_id, dev.peer_id) and b.same(v.thread_id, dev.threads[self.kind.thread].ID);
        }
        return v.host == null and !f.s.bot_active and b.same(self.thread(f).ID, f.store.active_thread);
    }
    fn activate(self: RowEntry, f: *b.Frame) !void {
        if (self.source(f)) |dev| return f.emit(.{ .machine = .{ .select = .{
            .peer_id = try f.c.temp().dupe(u8, dev.peer_id),
            .thread_id = try f.c.temp().dupe(u8, dev.threads[self.kind.thread].ID),
        } } });
        const t = self.thread(f);
        try f.emit(.{ .select_thread = .{ .project = t.ProjectID, .thread = t.ID } });
    }
};

const FoldAnim = struct {
    tween: b.core.motion.Tween,
    open: bool,
};

const CliRow = union(enum) {
    tab: usize,
    dag: dag_tree.DagRow,
};

const Index = std.AutoHashMapUnmanaged(u64, usize);

/// Borrow no snapshot pointers. Prefer the pointer target, then visible
/// running sessions, then the remaining rows in display order.
const PreviewRows = struct {
    revision: u64 = 0,
    indices: [b.Store.preview_capacity]usize = undefined,
    len: usize = 0,
    priority_end: usize = 0,

    fn add(self: *PreviewRows, index: usize, pointed: bool, running: bool) void {
        const at = if (pointed) 0 else if (running) self.priority_end else self.len;
        if (at >= self.indices.len) return;
        self.len = @min(self.len + 1, self.indices.len);
        std.mem.copyBackwards(usize, self.indices[at + 1 .. self.len], self.indices[at .. self.len - 1]);
        self.indices[at] = index;
        if (running or pointed) self.priority_end = @min(self.priority_end + 1, self.len);
    }
};

pub const State = struct {
    machines: b.machines.State = .{},

    mode: enum { expanded, rail, hidden } = .expanded,
    /// Sidebar of the terminal surface. Separate from `mode`, so Desktop and TUI keep their own sidebar state.
    terminal_open: bool = false,
    width: f32 = 264,
    drag_active: bool = false,
    drag_start_collapsed: bool = false,
    drag_start_x: f32 = 0,
    drag_raw_w: f32 = 264,
    last_grip_click: f64 = -10,
    expand_in_compact: bool = false,
    compact: bool = false,
    search_open: bool = false,
    focus_search: bool = false,
    presets_open: bool = false,
    running_only: bool = false,
    scope_open: bool = false,
    scope_anchor: b.R = .{},
    scope_search: Editor,
    scope_scroll: f32 = 0,
    project_filter_ids: std.AutoHashMapUnmanaged(u64, void) = .empty,
    expanded_projects: std.AutoHashMapUnmanaged(u64, void) = .empty,
    max_visible_per_project: usize = 5,
    rail_flyout_project: ?u64 = null,
    rail_flyout_anchor: b.R = .{},
    nav_history: std.ArrayList(NavItem) = .empty,
    nav_index: usize = 0,
    nav_last_seen_thread: u64 = 0,
    nav_suppress_record: bool = false,
    dag_tree: dag_tree.TreeState = .{},
    subagent_tree: subagent_tree.TreeState = .{},
    cli_rows: std.ArrayList(CliRow) = .empty,
    search: Editor,
    rename: Editor,
    list: b.core.virtual_list.VirtualList,
    companions: b.core.virtual_list.VirtualList,
    companions_closed: bool = false,
    rows: std.ArrayList(RowEntry) = .empty,
    preview_rows: PreviewRows = .{},
    projects: Index = .empty,
    threads: Index = .empty,
    runs: Index = .empty,
    collapsed: std.AutoHashMapUnmanaged(u64, void) = .empty,
    project_folds: std.AutoHashMapUnmanaged(u64, FoldAnim) = .empty,
    overflow_folds: std.AutoHashMapUnmanaged(u64, FoldAnim) = .empty,
    seen: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    revision: ?u64 = null,
    active_run_count: usize = 0,
    activity_revision: ?u64 = null,
    wait_phases: std.AutoHashMapUnmanaged(u64, WaitPhase) = .empty,
    filter_hash: ?u64 = null,
    menu: bool = false,
    renaming: bool = false,
    archive_confirm_open: bool = false,
    confirm_archive_from_menu: bool = false,
    delete_confirm_open: bool = false,
    target: u64 = 0,
    anchor: b.R = .{},
    sel_row_index: ?usize = null,
    sel_list_rect: b.R = .{},
    sel_pill_painted: bool = false,
    sel_last_scroll: f64 = 0,
    sel_last_y: f32 = 0,
    sel_last_h: f32 = 36,
    sel_tracked: bool = false,
    sel_scrub: w.liquid.ScrubState = .{},
    sel_lens_start: usize = 0,
    cli_glide_row_index: ?usize = null,
    cli_glide_list_rect: b.R = .{},
    cli_glide_painted: bool = false,
    cli_glide_last_scroll: f64 = 0,
    cli_glide_last_y: f32 = 0,
    cli_glide_last_h: f32 = 42,
    cli_glide_tracked: bool = false,
    cli_scrub: w.liquid.ScrubState = .{},
    cli_lens_start: usize = 0,
    painted_scroll_y: ?f64 = null,
    suppress_row_hover: bool = false,
    painted_cli_scroll_y: ?f64 = null,

    pub fn showSearch(s: *State) void {
        s.mode = .expanded;
        s.search_open = true;
        s.focus_search = true;
    }

    fn railVisible(s: *const State) bool {
        return s.mode == .rail or (s.compact and !s.expand_in_compact and !s.search_open and s.search.textLen() == 0);
    }

    pub fn toggle(s: *State) void {
        s.mode = if (s.mode == .hidden or s.railVisible()) .expanded else .rail;
        s.expand_in_compact = s.mode == .expanded;
        s.rail_flyout_project = null;
    }

    pub fn canGoBack(s: *const State) bool {
        return s.nav_history.items.len > 1 and s.nav_index > 0;
    }

    pub fn canGoForward(s: *const State) bool {
        return s.nav_history.items.len > 1 and s.nav_index + 1 < s.nav_history.items.len;
    }

    pub fn recordNavigation(s: *State, a: A, project: []const u8, thread: []const u8) !void {
        if (thread.len == 0) return;
        const h = hash(thread);
        if (s.nav_last_seen_thread == h) return;
        s.nav_last_seen_thread = h;
        if (s.nav_suppress_record) {
            s.nav_suppress_record = false;
            return;
        }
        // Truncate any forward entries after nav_index.
        if (s.nav_history.items.len > 0 and s.nav_index + 1 < s.nav_history.items.len) {
            for (s.nav_history.items[s.nav_index + 1 ..]) |*item| item.deinit(a);
            s.nav_history.shrinkRetainingCapacity(s.nav_index + 1);
        }
        const p_copy = try a.dupe(u8, project);
        errdefer a.free(p_copy);
        const t_copy = try a.dupe(u8, thread);
        errdefer a.free(t_copy);
        try s.nav_history.append(a, .{ .project = p_copy, .thread = t_copy });
        // Bound history length cleanly.
        if (s.nav_history.items.len > 64) {
            var oldest = s.nav_history.orderedRemove(0);
            oldest.deinit(a);
        }
        s.nav_index = s.nav_history.items.len - 1;
    }

    pub fn init(a: A) !State {
        var search = try Editor.init(a, .{ .multiline = false });
        errdefer search.deinit();
        var rename = try Editor.init(a, .{ .multiline = false });
        errdefer rename.deinit();
        var scope_search = try Editor.init(a, .{ .multiline = false });
        errdefer scope_search.deinit();
        var list = b.core.virtual_list.VirtualList.init(a);
        list.setEstimatedHeight(38);
        list.preserve_anchor = false;
        var companions = b.core.virtual_list.VirtualList.init(a);
        companions.setEstimatedHeight(50);
        return .{ .search = search, .rename = rename, .scope_search = scope_search, .list = list, .companions = companions };
    }

    pub fn setCollapsedProjects(s: *State, a: A, map: ?b.p.Map(bool)) !void {
        s.collapsed.clearRetainingCapacity();
        if (map) |m| {
            var it = m.map.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.*) try s.collapsed.put(a, hash(entry.key_ptr.*), {});
            }
        }
        s.filter_hash = null;
    }

    pub fn setProjectCollapsed(s: *State, a: A, project_id: []const u8, collapsed: bool) !void {
        const key = hash(project_id);
        if (collapsed) {
            try s.collapsed.put(a, key, {});
        } else {
            _ = s.collapsed.remove(key);
        }
        s.filter_hash = null;
    }

    pub fn isProjectCollapsed(s: *const State, project_id: []const u8) bool {
        return s.collapsed.contains(hash(project_id));
    }

    pub fn deinit(s: *State, a: A) void {
        s.search.deinit();
        s.rename.deinit();
        s.scope_search.deinit();
        s.list.deinit();
        s.companions.deinit();
        s.dag_tree.deinit(a);
        s.subagent_tree.deinit(a);
        for (s.nav_history.items) |*item| item.deinit(a);
        s.nav_history.deinit(a);
        inline for (.{ "rows", "cli_rows", "projects", "threads", "runs", "wait_phases", "seen", "collapsed", "project_folds", "overflow_folds", "project_filter_ids", "expanded_projects" }) |name|
            @field(s, name).deinit(a);
    }
};

/// The project that a DAG run from the GUI starts in: the one project that the
/// sidebar scope shows, else `fallback` (the active project).
pub fn scopedProjectId(s: *const State, projects: []const b.p.Project, fallback: []const u8) []const u8 {
    if (s.project_filter_ids.count() != 1) return fallback;
    for (projects) |pr| if (s.project_filter_ids.contains(hash(pr.ID))) return pr.ID;
    return fallback;
}

fn hash(key: []const u8) u64 {
    return b.keyId(b.id("sidebar.row"), key);
}

/// Parses an RFC 3339 date prefix (YYYY-MM-DD) into days since Unix epoch.
fn parseDateDays(raw: []const u8) ?i64 {
    return b.app.time.dateDays(raw, 2);
}

/// Parses an RFC 3339 timestamp (YYYY-MM-DDTHH:MM:SS...) into Unix seconds.
pub fn parseIsoUnix(raw: []const u8) ?i64 {
    const days = parseDateDays(raw) orelse return null;
    var secs: i64 = days * 86400;
    if (raw.len >= 19 and (raw[10] == 'T' or raw[10] == 't' or raw[10] == ' ') and raw[13] == ':' and raw[16] == ':') {
        const hh = std.fmt.parseUnsigned(u8, raw[11..13], 10) catch 0;
        const mm = std.fmt.parseUnsigned(u8, raw[14..16], 10) catch 0;
        const ss = std.fmt.parseUnsigned(u8, raw[17..19], 10) catch 0;
        if (hh < 24 and mm < 60 and ss <= 60) {
            secs += @as(i64, hh) * 3600 + @as(i64, mm) * 60 + @as(i64, ss);
        }
        // Handle explicit ±HH:MM timezone suffix if present after seconds/fractional seconds.
        var tz_idx: usize = 19;
        if (tz_idx < raw.len and raw[tz_idx] == '.') {
            tz_idx += 1;
            while (tz_idx < raw.len and std.ascii.isDigit(raw[tz_idx])) tz_idx += 1;
        }
        if (tz_idx + 6 <= raw.len and (raw[tz_idx] == '+' or raw[tz_idx] == '-') and raw[tz_idx + 3] == ':') {
            const tzh = std.fmt.parseUnsigned(u8, raw[tz_idx + 1 .. tz_idx + 3], 10) catch 0;
            const tzm = std.fmt.parseUnsigned(u8, raw[tz_idx + 4 .. tz_idx + 6], 10) catch 0;
            const off = @as(i64, tzh) * 3600 + @as(i64, tzm) * 60;
            secs += if (raw[tz_idx] == '+') -off else off;
        }
    }
    return secs;
}

fn formatRelativeTime(f: *const b.Frame, last_active_at: []const u8) ![]const u8 {
    if (f.s.now_unix <= 0 or last_active_at.len < 10) return "";
    const at = parseIsoUnix(last_active_at) orelse return "";
    const diff = f.s.now_unix - at;
    const en = f.s.language == .en;
    if (diff < 60) return if (en) "now" else "刚刚";
    const mins = @divTrunc(diff, 60);
    if (mins < 60) return if (en)
        std.fmt.allocPrint(f.c.temp(), "{d}m", .{mins})
    else
        std.fmt.allocPrint(f.c.temp(), "{d}分钟", .{mins});
    const hours = @divTrunc(mins, 60);
    if (hours < 24) return if (en)
        std.fmt.allocPrint(f.c.temp(), "{d}h", .{hours})
    else
        std.fmt.allocPrint(f.c.temp(), "{d}小时", .{hours});
    const days = @divTrunc(hours, 24);
    if (days < 30) return if (en)
        std.fmt.allocPrint(f.c.temp(), "{d}d", .{days})
    else
        std.fmt.allocPrint(f.c.temp(), "{d}天", .{days});
    const months = @max(@as(i64, 1), @divTrunc(days, 30));
    return if (en)
        std.fmt.allocPrint(f.c.temp(), "{d}mo", .{months})
    else
        std.fmt.allocPrint(f.c.temp(), "{d}月", .{months});
}

pub const WaitPhase = enum {
    none,
    answer,
    approval,
    confirmation,
    tool,

    fn badge(phase: WaitPhase, s: *const b.WorkbenchState) []const u8 {
        return switch (phase) {
            .none => "",
            .answer => s.tr("Awaiting answer", "等待回答"),
            .approval => s.tr("Awaiting approval", "等待审批"),
            .confirmation => s.tr("Needs confirmation", "需要确认"),
            .tool => s.tr("Waiting", "等待中"),
        };
    }
};

fn waitPhase(f: *const b.Frame, run: b.p.Run) WaitPhase {
    if (b.same(run.State, "needs_reconcile")) return .confirmation;
    for (f.snap.Approvals orelse &.{}) |ap| {
        if (b.same(ap.ThreadID, run.ThreadID) and (ap.RunID.len == 0 or b.same(ap.RunID, run.ID)) and
            (ap.State.len == 0 or b.same(ap.State, "pending")) and ap.Decision.len == 0 and !b.ask_card.isNonblockingApproval(ap))
        {
            return if (b.ask_card.isQuestion(ap.Method)) .answer else .approval;
        }
    }
    const entries: []const b.p.Entry = if (b.same(run.ThreadID, f.store.active_thread)) f.store.timeline else if (f.snap.ExtraTimelines) |others| blk: {
        if (others.map.get(run.ThreadID)) |history| break :blk history.Entries orelse &.{};
        break :blk &.{};
    } else &.{};
    var it = std.mem.reverseIterator(entries);
    while (it.next()) |entry| {
        if (!b.same(entry.RunID, run.ID)) continue;
        if (entry.EndedAt.len != 0 or !(b.same(entry.Kind, "tool") or b.same(entry.Kind, "subagent"))) continue;
        if (b.same(entry.Status, "human_wait") or b.same(entry.Status, "blocked")) return .tool;
        const agent_wait = entry.agentEvent() == .wait;
        if (b.same(entry.Status, "waiting") or entry.Status.len == 0 or b.same(entry.Status, "inProgress") or b.same(entry.Status, "running")) {
            if (agent_wait and b.subagent_card.hasRunningChild(f, run, entries)) return .none;
            return if (agent_wait or b.same(entry.Status, "waiting")) .tool else .none;
        }
    }
    return .none;
}

pub fn currentWaitPhase(f: *const b.Frame, run: b.p.Run) WaitPhase {
    return f.s.side.wait_phases.get(hash(run.ThreadID)) orelse waitPhase(f, run);
}

pub fn waitBadge(f: *const b.Frame, run: b.p.Run) []const u8 {
    return currentWaitPhase(f, run).badge(f.s);
}

fn elapsedLabel(f: *const b.Frame, run: b.p.Run) ![]const u8 {
    const start = parseIsoUnix(b.fallback(run.StartedAt, run.CreatedAt)) orelse return "";
    if (f.s.now_unix <= 0) return "";
    const secs: u64 = @intCast(@max(0, f.s.now_unix - start));
    const en = f.s.language == .en;
    if (secs < 60) return if (en) std.fmt.allocPrint(f.c.temp(), "{d}s", .{secs}) else std.fmt.allocPrint(f.c.temp(), "{d} 秒", .{secs});
    const hours = secs / 3600;
    const mins = (secs / 60) % 60;
    const rem_secs = secs % 60;
    if (hours > 0) {
        return if (en)
            std.fmt.allocPrint(f.c.temp(), "{d}h {d:0>2}m {d:0>2}s", .{ hours, mins, rem_secs })
        else
            std.fmt.allocPrint(f.c.temp(), "{d} 小时 {d:0>2} 分 {d:0>2} 秒", .{ hours, mins, rem_secs });
    }
    return if (en)
        std.fmt.allocPrint(f.c.temp(), "{d}m {d:0>2}s", .{ mins, rem_secs })
    else
        std.fmt.allocPrint(f.c.temp(), "{d} 分 {d:0>2} 秒", .{ mins, rem_secs });
}

fn paintEtchedDivider(c: *b.C, x: f32, y: f32, width: f32) !void {
    if (width <= 0) return;
    const bevel_col = if (c.palette.dark) b.ui.theme.rgba(0, 0, 0, 0.28) else b.ui.theme.rgba(255, 255, 255, 0.68);
    try c.divider(rect(x, y, width, 1));
    try c.box(rect(x, y + 1, width, 1), 0, bevel_col);
}

/// Crisp Codex-style 12px mini arc ring spinner for running sidebar sessions.
fn paintMiniArcSpinner(f: *b.Frame, cx: f32, cy: f32, radius: f32) !void {
    const c = f.c;
    if (rect(cx - radius, cy - radius, radius * 2, radius * 2).intersect(c.layer.clip).isEmpty()) return;
    const p = c.palette;
    const arc_col = p.marker;
    const track_alpha: f32 = if (p.dark) 0.24 else 0.18;
    const stroke: f32 = 1.6;
    const d = radius * 2;
    try c.border(rect(cx - radius, cy - radius, d, d), radius, .{ 0, 0, 0, 0 }, b.ui.theme.withAlpha(arc_col, track_alpha), stroke * 0.92);
    const paused = c.scheduler.isPaused(.workbench);
    if (!paused) {
        c.animateSubtle();
        if (c.scene.moving_column == null) c.scene.moving_column = .{
            .first = c.scene.items.items.len,
            .right = @intFromFloat(@ceil(c.layer.clip.right() * c.scale)),
        };
    }
    const time = b.live_shimmer.indicatorTime(f, c.workbench_time);
    const spinner = b.ui.widgets.Spinner{ .period_ms = 1050, .reduce_motion = paused };
    // Limit f32 drift on long sessions without a second modulo per frame.
    const elapsed_ms = time * 1000;
    const base_angle = spinner.angle(@floatCast(elapsed_ms - @floor(elapsed_ms / 1050) * 1050));
    const sweep: f32 = 0.75 * std.math.pi;
    const steps: usize = 12;
    const ring_r = radius - stroke * 0.45;
    const dot_r = stroke * 0.52;
    for (0..steps) |i| {
        const frac = b.num(i) / b.num(steps - 1);
        const ang = base_angle - (1.0 - frac) * sweep;
        const px = cx + ring_r * @cos(ang);
        const py = cy + ring_r * @sin(ang);
        const op = 0.28 + 0.72 * frac;
        try c.box(rect(px - dot_r, py - dot_r, dot_r * 2, dot_r * 2), dot_r, b.ui.theme.withAlpha(arc_col, op));
    }
}

fn naturalRowHeight(kind: Row) f32 {
    return switch (kind) {
        .device => 32,
        .device_note => 30,
        .request => |h| h,
        .project => 34,
        .thread => 38,
        .date_header => 26,
        .project_overflow => 28,
        .dag => 36,
        .subagent => 34,
    };
}

fn projectHasThreads(f: *const b.Frame, project_id: []const u8) bool {
    for (f.snap.Threads orelse &.{}) |t| {
        if (t.Archived) continue;
        if (subagent_tree.isDagRole(t.Role)) continue;
        if (f.s.side.subagent_tree.isNestedChildThread(t.ID)) continue;
        if (b.same(t.ProjectID, project_id)) return true;
    }
    return false;
}

fn startFold(f: *b.Frame, map: *std.AutoHashMapUnmanaged(u64, FoldAnim), key: u64, open: bool) !void {
    const c = f.c;
    const target: f64 = if (open) 1 else 0;
    const cur: f64 = if (map.get(key)) |existing|
        std.math.clamp(existing.tween.value, 0, 1)
    else if (open)
        0
    else
        1;
    const snap = c.paused() or c.instant_transition or c.scheduler.reduce_motion;
    const dur: f64 = if (snap) 0 else if (open) 0.24 else 0.20;
    const ease: b.core.motion.Easing = if (open) .disclosureOpen else .easeInOutCubic;
    var tw = b.core.motion.Tween.init(if (snap) target else cur, target, dur, ease);
    if (!snap and tw.active) {
        tw.retargetProportional(target, dur, 0.08, ease);
    }
    if (!tw.active) {
        _ = map.remove(key);
        return;
    }
    try map.put(f.s.allocator, key, .{ .tween = tw, .open = open });
    c.animate();
}

fn stepFoldMap(c: *b.C, map: *std.AutoHashMapUnmanaged(u64, FoldAnim)) bool {
    if (map.count() == 0) return false;
    var done_keys: [32]u64 = undefined;
    var done_count: usize = 0;
    var closed_finished = false;
    const snap = c.paused() or c.instant_transition or c.scheduler.reduce_motion;
    var it = map.iterator();
    while (it.next()) |entry| {
        const anim = entry.value_ptr;
        if (snap) {
            anim.tween.snap();
        } else {
            _ = anim.tween.step(c.dt);
        }
        if (anim.tween.active) {
            if (!c.paused()) c.animate();
        } else if (done_count < done_keys.len) {
            done_keys[done_count] = entry.key_ptr.*;
            done_count += 1;
            if (!anim.open) closed_finished = true;
        }
    }
    for (done_keys[0..done_count]) |k| _ = map.remove(k);
    return closed_finished;
}

fn stepFolds(f: *b.Frame) void {
    const s = &f.s.side;
    const proj_closed = stepFoldMap(f.c, &s.project_folds);
    const ov_closed = stepFoldMap(f.c, &s.overflow_folds);
    const sub_closed = subagent_tree.stepFolds(f.c, &s.subagent_tree);
    if (proj_closed or ov_closed or sub_closed) s.filter_hash = null;
}

fn rowThreadKey(f: *const b.Frame, row_idx: usize) u64 {
    const s = &f.s.side;
    if (row_idx < s.rows.items.len and s.rows.items[row_idx].kind == .thread)
        return hash(s.rows.items[row_idx].thread(f).ID);
    return hash(f.store.active_thread);
}

fn prepareThreadGlide(f: *b.Frame, list_r: b.R) !void {
    const s = &f.s.side;
    const c = f.c;
    var active_idx: ?usize = null;
    if (!f.s.surface.usesSessions() and f.s.mode == .chat) {
        for (s.rows.items, 0..) |item, idx| {
            if (item.kind == .thread and item.selected(f)) {
                active_idx = idx;
                break;
            }
        }
    }
    const scale_f64: f64 = @max(1.0, @as(f64, c.scale));
    const snapped_scroll: f32 = @floatCast(@round(s.list.scroll_y * scale_f64) / scale_f64);
    var scrub_items: std.ArrayList(w.liquid.ScrubItem) = .empty;
    if (!s.renaming and !s.menu and !s.archive_confirm_open and !s.delete_confirm_open and !s.scope_open and c.layout.focus_trap == null) {
        for (s.rows.items, 0..) |item, idx| {
            switch (item.kind) {
                .thread => {
                    const row_h: f32 = @floatCast(s.list.rowHeight(idx));
                    if (row_h <= 2.0) continue;
                    const full_h = naturalRowHeight(item.kind);
                    try scrub_items.append(c.temp(), .{
                        .id = hash(item.thread(f).ID),
                        .key = hash(item.thread(f).ID),
                        .index = idx,
                        .doc_y = @as(f32, @floatCast(s.list.rowOffset(idx))) + 1.0,
                        .h = @max(10, full_h - 2.0),
                    });
                },
                else => {},
            }
        }
    }
    const scrub = try w.liquid.scrubList(c, b.id("sidebar.sel.scrub"), scrub_items.items, .{
        .viewport = list_r,
        .scroll_y = snapped_scroll,
        .max_scroll = @floatCast(s.list.maxScroll()),
        .active_index = active_idx,
    });
    if (scrub.auto_scroll_dy != 0) {
        const max_s = s.list.maxScroll();
        s.list.scroll_y = std.math.clamp(s.list.scroll_y + @as(f64, scrub.auto_scroll_dy), 0, max_s);
    }
    if (scrub.commit_index) |ci| {
        if (ci < s.rows.items.len and s.rows.items[ci].kind == .thread) {
            const item = s.rows.items[ci];
            active_idx = ci;
            if (!item.selected(f)) try item.activate(f);
        }
    }
    s.sel_scrub = scrub;
    s.sel_row_index = active_idx;
    s.sel_list_rect = list_r;
    s.sel_pill_painted = false;
    s.sel_lens_start = 0;
}

fn paintThreadGlideIfNeeded(f: *b.Frame) !void {
    const s = &f.s.side;
    if (s.sel_pill_painted) return;
    s.sel_pill_painted = true;
    const c = f.c;
    const list_r = s.sel_list_rect;
    if (list_r.isEmpty()) return;

    const scrub = s.sel_scrub;
    const scale_f64: f64 = @max(1.0, @as(f64, c.scale));
    const snapped_scroll = @round(s.list.scroll_y * scale_f64) / scale_f64;
    const snapped_f32: f32 = @floatCast(snapped_scroll);
    const scroll_dy = snapped_scroll - s.sel_last_scroll;
    s.sel_last_scroll = snapped_scroll;
    s.sel_last_y -= @floatCast(scroll_dy);
    const y_id = b.id("sidebar.sel.y");
    var lens = w.liquid.Pose{ .bounds = .{} };
    const has_target = s.sel_row_index != null or scrub.dragging;
    var alpha_val = try c.tween(b.id("sidebar.sel.alpha"), if (has_target) 1.0 else 0.0, 0.15, .softEase);
    var pill_y = s.sel_last_y;
    var pill_h = s.sel_last_h;
    var row_clip: ?b.R = null;
    if (scrub.dragging) {
        const drag_doc_y = scrub.drag_doc_y.?;
        const target_h = @max(10, scrub.drag_h);
        const drag_key = if (scrub.preview_index) |pi| rowThreadKey(f, pi) else b.id("sidebar.sel.drag");
        if (!s.sel_tracked or alpha_val <= 0.01) (try c.memory(y_id)).rect_anim = null;
        s.sel_tracked = true;
        lens = try w.liquid.travel(c, y_id, drag_key, rect(0, drag_doc_y, list_r.w, target_h), .{
            .horizontal = false,
            .squeeze = 0.05,
            .keyboard = false,
            .held = true,
            .dragging = true,
            .list_pill = true,
        });
        pill_y = list_r.y + (lens.bounds.y - snapped_f32);
        pill_h = lens.bounds.h;
        s.sel_last_y = pill_y;
        s.sel_last_h = pill_h;
    } else if (s.sel_row_index) |idx| {
        const row_h: f32 = @floatCast(s.list.rowHeight(idx));
        const full_h = naturalRowHeight(s.rows.items[idx].kind);
        const row_top: f32 = list_r.y + @as(f32, @floatCast(s.list.rowOffset(idx) - snapped_scroll));
        const target_h: f32 = @max(10, full_h - 2.0);
        const active_hash = rowThreadKey(f, idx);
        if (!s.sel_tracked or alpha_val <= 0.01) (try c.memory(y_id)).rect_anim = null;
        s.sel_tracked = true;
        const local_y: f32 = @as(f32, @floatCast(s.list.rowOffset(idx))) + 1.0;
        lens = try w.liquid.travel(c, y_id, active_hash, rect(0, local_y, list_r.w, target_h), .{
            .horizontal = false,
            .squeeze = 0.05,
            .keyboard = c.focus_visible,
            .held = scrub.held,
            .dragging = false,
            .list_pill = true,
        });
        pill_y = list_r.y + (lens.bounds.y - snapped_f32);
        pill_h = lens.bounds.h;
        s.sel_last_y = pill_y;
        s.sel_last_h = pill_h;
        if (row_h < full_h - 0.25) {
            if (row_h < 2.0) return;
            const rev = std.math.clamp(row_h / full_h, 0.0, 1.0);
            const smooth = rev * rev * (3.0 - 2.0 * rev);
            alpha_val *= smooth;
            if (!c.scheduler.reduce_motion) pill_y -= (1.0 - smooth) * 4.0;
            row_clip = rect(list_r.x, row_top, list_r.w, row_h);
        }
    } else if (alpha_val <= 0.01) {
        s.sel_tracked = false;
    }
    const rail = list_r.w < 60;
    const inset_x: f32 = if (rail) 1 else 6;
    const base_w = @max(0, list_r.w - 2 * inset_x);
    lens.rest_alpha = scrub.rest_alpha;
    const has_bud = scrub.bud_amount > 0.01 and scrub.bud_index != null and !scrub.dragging;
    if (has_bud) {
        lens.bud_bounds = rect(list_r.x + inset_x, list_r.y + scrub.bud_doc_y - snapped_f32, base_w, scrub.bud_h);
        lens.bud_amount = scrub.bud_amount;
    }
    if ((alpha_val > 0.01 and pill_h > 10) or has_bud) {
        // Apply volume-conserving inward waist compression from `lens.bounds.w` during
        // vertical glide/drag so the liquid glass capsule visibly flows without ever colliding
        // with the sidebar walls.
        const waist = if (lens.bounds.w > 0 and list_r.w > 0) std.math.clamp(lens.bounds.w / list_r.w, 0.94, 1.0) else 1.0;
        const pill_w = base_w * waist;
        const pill_r = if (alpha_val > 0.01 and pill_h > 10)
            rect(list_r.x + (list_r.w - pill_w) * 0.5, pill_y, pill_w, pill_h)
        else
            rect(list_r.x + inset_x, list_r.y, 0, 0);
        const visible_main = !pill_r.isEmpty() and !pill_r.intersect(list_r).isEmpty();
        const visible_bud = if (lens.bud_bounds) |br| !br.intersect(list_r).isEmpty() else false;
        // The list scissor crops the full pill and its shadow as a row scrolls out.
        if (visible_main or visible_bud) {
            if (w.liquid.inFlight(c, y_id) or scrub.active()) c.scene.moving_column = .{
                .first = c.scene.items.items.len,
                .right = @intFromFloat(@ceil(list_r.right() * c.scale)),
            };
            const paint_op = if (visible_main) alpha_val else 1.0;
            const paint_r = if (visible_main) pill_r else (lens.bud_bounds orelse pill_r);
            if (!visible_main) lens.rest_alpha = 0;
            if (row_clip) |rc| {
                const clipped = c.layer.clip.intersect(rc);
                if (clipped.isEmpty()) return;
                try c.scene.pushClip(c.pixels(clipped), 0);
                defer c.scene.popClip() catch unreachable;
                try lens.paint(c, paint_r, 8, paint_op);
            } else {
                try lens.paint(c, paint_r, 8, paint_op);
            }
            s.sel_lens_start = c.scene.items.items.len;
        }
    }
}

fn syncRowHeights(f: *b.Frame) !void {
    const s = &f.s.side;
    const rows = s.rows.items;
    if (s.list.itemCount() != rows.len) try s.list.setItemCount(rows.len);
    const query_empty = s.search.text().len == 0;
    const single_scope = s.project_filter_ids.count() == 1;
    const allow_proj_folds = query_empty and !s.running_only;
    const allow_ov_folds = allow_proj_folds and !single_scope;

    const subRowFactor = struct {
        fn get(st: *const State, item: RowEntry) f32 {
            if (item.subagent_parent_key == 0) return 1.0;
            if (st.subagent_tree.folds.get(item.subagent_parent_key)) |anim| {
                return @floatCast(std.math.clamp(anim.tween.value, 0, 1));
            }
            return 1.0;
        }
    }.get;

    var i: usize = 0;
    while (i < rows.len) {
        const pkey = rows[i].project_key;
        if (pkey == 0) {
            s.list.updateItemHeight(i, naturalRowHeight(rows[i].kind) * subRowFactor(s, rows[i]));
            i += 1;
            continue;
        }
        var end = i + 1;
        while (end < rows.len and rows[end].project_key == pkey) : (end += 1) {}
        const ov_p: f32 = if (allow_ov_folds)
            (if (s.overflow_folds.get(pkey)) |anim| @floatCast(std.math.clamp(anim.tween.value, 0, 1)) else 1.0)
        else
            1.0;
        const proj_p: f32 = if (allow_proj_folds)
            (if (s.project_folds.get(pkey)) |anim| @floatCast(std.math.clamp(anim.tween.value, 0, 1)) else 1.0)
        else
            1.0;

        if (ov_p >= 0.9999 and proj_p >= 0.9999) {
            for (rows[i..end], i..) |item, k| {
                s.list.updateItemHeight(k, naturalRowHeight(item.kind) * subRowFactor(s, item));
            }
        } else {
            var ov_total: f32 = 0;
            var core_total: f32 = 0;
            for (rows[i..end]) |item| {
                const nat = naturalRowHeight(item.kind) * subRowFactor(s, item);
                if (item.in_overflow) ov_total += nat else core_total += nat;
            }
            const ov_budget = ov_total * ov_p;
            const proj_budget = (core_total + ov_budget) * proj_p;
            var cum_ov: f32 = 0;
            var cum_proj: f32 = 0;
            for (rows[i..end], i..) |item, k| {
                const nat = naturalRowHeight(item.kind) * subRowFactor(s, item);
                const h_ov: f32 = if (item.in_overflow) blk: {
                    const rem = @max(@as(f32, 0), ov_budget - cum_ov);
                    cum_ov += nat;
                    break :blk @min(nat, rem);
                } else nat;
                const h_final: f32 = blk: {
                    const rem = @max(@as(f32, 0), proj_budget - cum_proj);
                    cum_proj += h_ov;
                    break :blk @min(h_ov, rem);
                };
                s.list.updateItemHeight(k, h_final);
            }
        }
        i = end;
    }
}

pub fn classifyDate(last_active_at: []const u8, now_unix: i64) ?DateBucket {
    if (now_unix <= 0 or last_active_at.len < 10) return null;
    const item_days = parseDateDays(last_active_at) orelse return null;
    const today_days = @divFloor(now_unix, 86400);
    const diff = today_days - item_days;
    if (diff <= 0) return .today;
    if (diff == 1) return .yesterday;
    if (diff <= 7) return .prev_7_days;
    return .older;
}

pub fn prepare(f: *b.Frame) !void {
    const s = &f.s.side;
    const a = f.s.allocator;
    const projects = f.snap.Projects orelse &.{};
    const threads = f.snap.Threads orelse &.{};
    const runs_changed = s.active_run_count != f.store.active_runs.len;
    if (runs_changed or s.revision != f.store.dirty_sidebar) {
        s.projects.clearRetainingCapacity();
        s.threads.clearRetainingCapacity();
        s.runs.clearRetainingCapacity();
        for (projects, 0..) |p, i| try s.projects.put(a, hash(p.ID), i);
        for (threads, 0..) |t, i| {
            const key = hash(t.ID);
            try s.threads.put(a, key, i);
            const seen = try s.seen.getOrPut(a, key);
            if (!seen.found_existing) seen.value_ptr.* = hash(t.LastActiveAt);
        }
        for (f.store.active_runs, 0..) |run, i| try s.runs.put(a, hash(run.ThreadID), i);
        s.active_run_count = f.store.active_runs.len;
        s.revision = f.store.dirty_sidebar;
        s.filter_hash = null;
    }
    if (runs_changed or s.activity_revision != f.store.dirty_chat) {
        s.wait_phases.clearRetainingCapacity();
        // Reconciliation is stationary and therefore absent from the active-run index.
        // Runs arrive in `ORDER BY ordinal DESC`, so older completed runs must not clear an active reconciliation badge.
        for (f.snap.Runs orelse &.{}) |run| {
            if (b.same(run.State, "needs_reconcile")) {
                try s.wait_phases.put(a, hash(run.ThreadID), .confirmation);
            }
        }
        for (f.store.active_runs) |run| try s.wait_phases.put(a, hash(run.ThreadID), waitPhase(f, run));
        s.activity_revision = f.store.dirty_chat;
    }
    if (s.threads.get(hash(f.store.active_thread))) |i| {
        f.thread = threads[i];
        if (s.seen.getPtr(hash(f.thread.ID))) |seen| seen.* = hash(f.thread.LastActiveAt);
        try s.recordNavigation(a, f.thread.ProjectID, f.thread.ID);
    }
    if (s.projects.get(hash(b.fallback(f.store.active_project, f.thread.ProjectID)))) |i| f.project = projects[i];
    f.launch_project = f.project;
    // A session surface starts terminals in the project that the sidebar scope shows.
    if (f.s.surface.usesSessions() and s.project_filter_ids.count() == 1) {
        var it = s.project_filter_ids.keyIterator();
        if (s.projects.get(it.next().?.*)) |i| f.launch_project = projects[i];
    }
    if (s.runs.get(hash(f.store.active_thread))) |i| f.run = f.store.active_runs[i];
}

fn projectMatchesScope(s: *const State, project_id: []const u8) bool {
    if (s.project_filter_ids.count() == 0) return true;
    return s.project_filter_ids.contains(hash(project_id));
}

fn groupByDevice(f: *const b.Frame) bool {
    return f.s.surface == .desktop and !f.s.side.railVisible() and f.s.machines.status.anyNetworkEnabled();
}

fn filterFingerprint(f: *const b.Frame) u64 {
    const s = &f.s.side;
    var h = std.hash.Wyhash.init(0x51deba2);
    h.update(std.mem.asBytes(&s.running_only));
    h.update(std.mem.asBytes(&groupByDevice(f)));
    h.update(std.mem.asBytes(&s.machines.local_closed));
    h.update(std.mem.asBytes(&f.s.machines.tree_revision));
    h.update(std.mem.asBytes(&f.s.machines.revision));
    h.update(std.mem.asBytes(&f.s.machines.offline));
    h.update(std.mem.asBytes(&f.s.surface));
    h.update(std.mem.asBytes(&s.railVisible()));
    h.update(f.s.machines.thread_id);
    if (f.s.machines.host) |host| h.update(host.peer_id);
    h.update(s.search.text());
    const fcount = s.project_filter_ids.count();
    h.update(std.mem.asBytes(&fcount));
    var it = s.project_filter_ids.keyIterator();
    var xor_ids: u64 = 0;
    while (it.next()) |k| xor_ids ^= k.*;
    h.update(std.mem.asBytes(&xor_ids));
    const ecount = s.expanded_projects.count();
    h.update(std.mem.asBytes(&ecount));
    var eit = s.expanded_projects.keyIterator();
    var xor_exp: u64 = 0;
    while (eit.next()) |k| xor_exp ^= k.*;
    h.update(std.mem.asBytes(&xor_exp));
    const ccount = s.collapsed.count();
    h.update(std.mem.asBytes(&ccount));
    var cit = s.collapsed.keyIterator();
    var xor_col: u64 = 0;
    while (cit.next()) |k| xor_col ^= k.*;
    h.update(std.mem.asBytes(&xor_col));
    const pfcount = s.project_folds.count();
    const ofcount = s.overflow_folds.count();
    h.update(std.mem.asBytes(&pfcount));
    h.update(std.mem.asBytes(&ofcount));
    const dlen = f.s.dag_runs.len;
    h.update(std.mem.asBytes(&dlen));
    for (f.s.dag_runs) |dr| {
        h.update(dr.id);
        h.update(dr.state);
    }
    const dexp = s.dag_tree.expanded.count();
    h.update(std.mem.asBytes(&dexp));
    const sub_fp = s.subagent_tree.fingerprint();
    h.update(std.mem.asBytes(&sub_fp));
    h.update(std.mem.asBytes(&f.store.dirty_chat));
    h.update(std.mem.asBytes(&f.store.dirty_sidebar));
    const runs_len = f.store.active_runs.len;
    h.update(std.mem.asBytes(&runs_len));
    h.update(std.mem.asBytes(&f.s.now_unix));
    h.update(f.store.active_thread);
    return h.final();
}

fn sortThreadsByLastActive(threads: []const b.p.Thread, indices: []usize) void {
    const Ctx = struct {
        threads: []const b.p.Thread,
        pub fn lessThan(ctx: @This(), a_idx: usize, b_idx: usize) bool {
            const ta = parseIsoUnix(ctx.threads[a_idx].LastActiveAt);
            const tb = parseIsoUnix(ctx.threads[b_idx].LastActiveAt);
            if (ta != null and tb != null) {
                if (ta.? != tb.?) return ta.? > tb.?;
            } else if (ta != null) {
                return true;
            } else if (tb != null) {
                return false;
            }
            return a_idx < b_idx;
        }
    };
    std.mem.sort(usize, indices, Ctx{ .threads = threads }, Ctx.lessThan);
}

fn appendDevice(f: *b.Frame, dev: b.machines.Choice, index: usize) !void {
    const s = &f.s.side;
    const alloc = f.s.allocator;
    const a = f.c.temp();
    const query = if (b.contains(dev.name, s.search.text())) "" else s.search.text();
    try s.rows.append(alloc, .{ .kind = .device, .computer = index });
    if (dev.group == null) return;
    const start = s.rows.items.len;
    const folders = dev.catalog.projects;
    const threads = dev.catalog.threads;
    var ids: Index = .empty;
    const groups = try a.alloc(std.ArrayList(usize), folders.len + 1);
    @memset(groups, .empty);
    for (folders, 0..) |folder, i| try ids.put(a, hash(folder.ID), i);
    for (threads, 0..) |t, i| {
        if (t.Archived or (s.running_only and dev.threads[i].ActiveRunID.len == 0)) continue;
        const pi = ids.get(hash(t.ProjectID)) orelse folders.len;
        if (query.len > 0 and !b.contains(t.Title, query) and !b.contains(t.Branch, query) and !b.contains(t.Model, query) and !b.contains(t.Runtime, query) and !(pi < folders.len and b.contains(folders[pi].Name, query))) continue;
        try groups[pi].append(a, i);
    }
    for ([_]bool{ true, false }) |pinned| for (folders, 0..) |folder, i| {
        if (folder.Pinned != pinned or folder.Archived) continue;
        const list = groups[i].items;
        if (list.len == 0 and (s.running_only or !b.contains(folder.Name, query))) continue;
        const key = hash(folder.ID);
        try s.rows.append(alloc, .{ .kind = .{ .project = i }, .computer = index });
        const filtered = query.len > 0 or s.running_only;
        if (!filtered and s.collapsed.contains(key) and !s.project_folds.contains(key)) continue;
        sortThreadsByLastActive(threads, list);
        const expanded = s.expanded_projects.contains(key);
        const show_all = filtered or expanded or s.overflow_folds.contains(key);
        var hidden: usize = 0;
        for (list, 0..) |ti, pos| {
            var entry = RowEntry{ .kind = .{ .thread = ti }, .computer = index, .project_key = key };
            entry.in_overflow = pos >= s.max_visible_per_project and !entry.selected(f) and !filtered;
            if (entry.in_overflow) {
                hidden += 1;
                if (!show_all) continue;
            }
            try s.rows.append(alloc, entry);
        }
        if (hidden > 0) try s.rows.append(alloc, .{ .kind = .{ .project_overflow = .{ .project_index = i, .hidden_count = hidden, .expanded = expanded } }, .computer = index, .project_key = key });
    };
    const orphans = groups[folders.len].items;
    sortThreadsByLastActive(threads, orphans);
    for (orphans) |ti| try s.rows.append(alloc, .{ .kind = .{ .thread = ti }, .computer = index });
    if (s.rows.items.len == start) try s.rows.append(alloc, .{ .kind = .device_note, .computer = index });
}

fn rebuild(f: *b.Frame) !void {
    const s = &f.s.side;
    try subagent_tree.syncActiveNativeCache(f, &s.subagent_tree);
    const grouped = groupByDevice(f);
    if (grouped and f.computers.len == 0) f.computers = try b.machines.choices(f.c.temp(), f.s.machines);
    const stamp = filterFingerprint(f);
    if (s.filter_hash == stamp) return;
    const alloc = f.s.allocator;
    s.rows.clearRetainingCapacity();
    try subagent_tree.computeNestedChildThreads(f, &s.subagent_tree);
    subagent_tree.beginRebuild(&s.subagent_tree, alloc);
    if (grouped) try s.rows.append(alloc, .{ .kind = .device });
    if (!grouped or !s.machines.local_closed) try appendLocalRows(f);
    if (grouped) {
        if (f.s.machines.pending()) |pending|
            try s.rows.append(alloc, .{ .kind = .{ .request = if (pending.outgoing) 120 else 157 } });
        for (f.computers, 0..) |device, i| try appendDevice(f, device, i);
    }
    s.filter_hash = stamp;
}

fn appendLocalRows(f: *b.Frame) !void {
    const s = &f.s.side;
    const a = f.c.temp();
    const alloc = f.s.allocator;
    const query = s.search.text();
    const projects = f.snap.Projects orelse &.{};
    const threads = f.snap.Threads orelse &.{};
    const groups = try a.alloc(std.ArrayList(usize), projects.len + 1);
    @memset(groups, .empty);
    for (threads, 0..) |t, i| {
        if (t.Archived) continue;
        if (subagent_tree.isDagRole(t.Role)) continue;
        if (s.subagent_tree.isNestedChildThread(t.ID)) continue;
        const pi = s.projects.get(hash(t.ProjectID)) orelse projects.len;
        if (pi < projects.len and projects[pi].Archived) continue;
        if (!projectMatchesScope(s, t.ProjectID)) continue;
        if (s.running_only and !s.runs.contains(hash(t.ID))) continue;
        if (query.len > 0 and !b.contains(t.Title, query) and !b.contains(t.Branch, query) and !b.contains(t.Model, query) and !b.contains(t.Runtime, query) and !(pi < projects.len and b.contains(projects[pi].Name, query))) continue;
        try groups[pi].append(a, i);
    }
    for (groups) |*g| sortThreadsByLastActive(threads, g.items);

    const dag_runs = f.s.dag_runs;
    const placed_dags = try a.alloc(bool, dag_runs.len);
    @memset(placed_dags, false);

    // Emit project groups with optional date headers, collapsible overflow, nested subagents, and nested DAG runs.
    const single_scope = s.project_filter_ids.count() == 1;
    for ([_]bool{ true, false }) |pinned| for (projects, 0..) |p, i| {
        if (p.Pinned != pinned) continue;
        if (!projectMatchesScope(s, p.ID)) continue;
        if (groups[i].items.len == 0 and (p.Archived or s.running_only or !b.contains(p.Name, query))) continue;
        const pkey = hash(p.ID);
        try s.rows.append(alloc, .{ .kind = .{ .project = i } });
        const project_collapsed = s.collapsed.contains(pkey) and query.len == 0 and !s.running_only;
        const project_folding = s.project_folds.contains(pkey) and query.len == 0 and !s.running_only;
        if (project_collapsed and !project_folding) continue;

        const list = groups[i].items;
        const expanded = s.expanded_projects.contains(pkey) or query.len > 0 or single_scope or s.running_only;
        const overflow_folding = s.overflow_folds.contains(pkey) and query.len == 0 and !single_scope and !s.running_only;
        const limit = if (expanded or overflow_folding or list.len <= s.max_visible_per_project) list.len else s.max_visible_per_project;
        var core_emitted: usize = 0;
        for (list, 0..) |ti, idx| {
            const t = threads[ti];
            const is_active = b.same(t.ID, f.store.active_thread);
            if (idx >= limit and !is_active) continue;
            const is_overflow_row = idx >= s.max_visible_per_project and !is_active and query.len == 0 and !single_scope and !s.running_only;
            try s.rows.append(alloc, .{ .kind = .{ .thread = ti }, .project_key = pkey, .in_overflow = is_overflow_row });
            if (!is_overflow_row) core_emitted += 1;
            var sub_rows: std.ArrayList(subagent_tree.TreeRow) = .empty;
            try subagent_tree.appendParentRows(f, &s.subagent_tree, t, a, &sub_rows);
            for (sub_rows.items) |sr| {
                try s.rows.append(alloc, .{
                    .kind = .{ .subagent = sr },
                    .project_key = pkey,
                    .in_overflow = is_overflow_row,
                    .subagent_parent_key = sr.parent_key,
                });
            }
            if (!s.dag_tree.hidden and dag_runs.len > 0) {
                var dag_rows: std.ArrayList(dag_tree.DagRow) = .empty;
                const ck = try std.fmt.allocPrint(a, "thread:{s}", .{t.ID});
                try dag_tree.appendCallerRows(a, a, dag_runs, ck, &s.dag_tree.expanded, placed_dags, &dag_rows);
                for (dag_rows.items) |dr| try s.rows.append(alloc, .{ .kind = .{ .dag = dr }, .project_key = pkey, .in_overflow = is_overflow_row });
            }
        }
        if (list.len > s.max_visible_per_project and query.len == 0 and !single_scope) {
            const hidden = if (expanded) 0 else list.len -| core_emitted;
            if (hidden > 0 or expanded) {
                try s.rows.append(alloc, .{
                    .kind = .{ .project_overflow = .{ .project_index = i, .hidden_count = hidden, .expanded = expanded } },
                    .project_key = pkey,
                    .in_overflow = false,
                });
            }
        }
    };

    for (groups[projects.len].items) |ti| {
        const t = threads[ti];
        try s.rows.append(alloc, .{ .kind = .{ .thread = ti } });
        var sub_rows: std.ArrayList(subagent_tree.TreeRow) = .empty;
        try subagent_tree.appendParentRows(f, &s.subagent_tree, t, a, &sub_rows);
        for (sub_rows.items) |sr| {
            try s.rows.append(alloc, .{
                .kind = .{ .subagent = sr },
                .subagent_parent_key = sr.parent_key,
            });
        }
        if (!s.dag_tree.hidden and dag_runs.len > 0) {
            var dag_rows: std.ArrayList(dag_tree.DagRow) = .empty;
            const ck = try std.fmt.allocPrint(a, "thread:{s}", .{t.ID});
            try dag_tree.appendCallerRows(a, a, dag_runs, ck, &s.dag_tree.expanded, placed_dags, &dag_rows);
            for (dag_rows.items) |dr| try s.rows.append(alloc, .{ .kind = .{ .dag = dr } });
        }
    }

    // Append orphan DAG runs (e.g. started from CLI or an unshown thread)
    if (!s.dag_tree.hidden and dag_runs.len > 0) {
        var orphan_rows: std.ArrayList(dag_tree.DagRow) = .empty;
        try dag_tree.appendOrphanRows(a, a, dag_runs, &s.dag_tree.expanded, placed_dags, &orphan_rows);
        for (orphan_rows.items) |dr| try s.rows.append(alloc, .{ .kind = .{ .dag = dr } });
    }
}

fn paintHighlightedLabel(c: *b.C, r: b.R, text: []const u8, query: []const u8, px: f32, weight: w.FontWeight, ink: w.Color) !void {
    if (query.len > 0) {
        if (std.ascii.findIgnoreCase(text, query)) |pos| {
            const prefix_w = if (pos > 0) try b.textWidth(c, text[0..pos], px, weight) else 0;
            const match_w = try b.textWidth(c, text[pos .. pos + query.len], px, weight);
            if (prefix_w < r.w) {
                const hx = r.x + prefix_w - 1;
                const hw = @min(@max(0, r.right() - hx), match_w + 3);
                if (hw > 2) {
                    const hl = rect(hx, r.y + (r.h - (px + 4)) / 2, hw, px + 4);
                    try c.box(hl, 4, c.palette.highlight_bg);
                }
            }
        }
    }
    try c.labelWeight(r, text, px, weight, ink, false);
}

fn row(c: *b.C, index: usize, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = &f.s.side;
    try paintThreadGlideIfNeeded(f);
    const first = c.scene.items.items.len;
    defer if (b.ui.gpu.tracks_drawables) c.scene.markListRow(first, @floatCast(s.list.rowOffset(index) * c.scale));
    const entry = s.rows.items[index];
    const full_h = naturalRowHeight(entry.kind);
    const folding_row = (entry.project_key != 0 and
        (s.project_folds.contains(entry.project_key) or (entry.in_overflow and s.overflow_folds.contains(entry.project_key)))) or
        (entry.subagent_parent_key != 0 and s.subagent_tree.folds.contains(entry.subagent_parent_key));
    const reveal = std.math.clamp(r.h / full_h, 0.0, 1.0);
    if (folding_row and reveal < 0.999) {
        if (r.h < 1.0) return;
        const prev_clip = c.layer.clip;
        const slot_clip = prev_clip.intersect(r);
        if (slot_clip.isEmpty()) return;
        try c.scene.pushClip(c.pixels(slot_clip), 0);
        c.layer.clip = slot_clip;
        defer {
            c.layer.clip = prev_clip;
            c.scene.popClip() catch unreachable;
        }
        const first_item = c.scene.items.items.len;
        const first_clip = c.scene.clips.items.len;
        const reg_start = c.layer.regions.items.len;
        try paintRowContent(c, f, entry, rect(r.x, r.y, r.w, full_h));
        const smooth = reveal * reveal * (3.0 - 2.0 * reveal);
        const alpha = std.math.clamp(smooth * 1.15, 0.0, 1.0);
        const dy = if (c.scheduler.reduce_motion) @as(f32, 0) else -(1.0 - smooth) * 4.0 * c.scale;
        c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy, 1, 1, 0, 0, alpha);
        if (reveal < 0.6) c.layer.regions.shrinkRetainingCapacity(reg_start);
        return;
    }
    try paintRowContent(c, f, entry, r);
}

fn paintRowContent(c: *b.C, f: *b.Frame, entry: RowEntry, r: b.R) !void {
    const device = entry.source(f);
    const projects = if (device) |dev| dev.catalog.projects else f.snap.Projects orelse &.{};
    const s = &f.s.side;
    const rail = r.w < 60;
    const tile = r.inset(.symmetric(if (rail) 1 else 6, 1));
    const indent: f32 = if (!rail and groupByDevice(f)) 8 else 0;
    const query = s.search.text();
    switch (entry.kind) {
        .device => try b.machines.heading(f, device, tile),
        .device_note => try b.machines.note(f, device.?.group.?, tile),
        .request => if (f.s.machines.pending()) |pending| try b.machines.request(f, tile.inset(.{ .bottom = 4 }), pending),
        .date_header => |bucket| {
            if (rail) return;
            try c.labelWeight(rect(tile.x + 16, tile.y + 4, tile.w - 24, tile.h - 4), bucket.label(f.s), 11, .medium, c.palette.text_subtle, false);
        },
        .project_overflow => |ov| {
            if (rail) return;
            const project = projects[ov.project_index];
            const pkey = hash(project.ID);
            const key = b.keyId(b.id("side.more"), project.ID);
            const v = try c.control(key, tile, true);
            if (v.hovered or v.focused) try c.box(tile, 7, c.palette.sidebar_row_hover);
            if (v.clicked) {
                const now_expanded = !s.expanded_projects.remove(pkey);
                if (now_expanded) try s.expanded_projects.put(f.s.allocator, pkey, {});
                try startFold(f, &s.overflow_folds, pkey, now_expanded);
                s.filter_hash = null;
                c.requestFrame();
            }
            const lbl = if (ov.expanded)
                f.s.tr("Show less", "收起")
            else if (f.s.language == .en)
                try std.fmt.allocPrint(c.temp(), "Show {d} more", .{ov.hidden_count})
            else
                try std.fmt.allocPrint(c.temp(), "展开另外 {d} 个", .{ov.hidden_count});
            const ov_p: f32 = if (s.overflow_folds.get(pkey)) |anim|
                @floatCast(std.math.clamp(anim.tween.value, 0, 1))
            else if (ov.expanded)
                1.0
            else
                0.0;
            try b.live_shimmer.paintDownChevron(c, rect(tile.x + indent + 17, tile.y + (tile.h - 12) / 2, 12, 12), ov_p, c.palette.text_subtle);
            try c.labelWeight(rect(tile.x + indent + 35, tile.y, tile.w - 42 - indent, tile.h), lbl, 12, .medium, c.palette.text_subtle, false);
        },
        .dag => |dag_item| {
            try dag_tree.paintRow(f, &s.dag_tree, dag_item, r);
        },
        .subagent => |sub_item| {
            try subagent_tree.paintRow(f, &s.subagent_tree, sub_item, r);
        },
        .project => |i| {
            const project = projects[i];
            const project_key = hash(project.ID);
            const key = b.keyId(b.id("side.project"), project.ID);
            if (rail) {
                const v = try c.control(key, tile, true);
                const hover = !s.suppress_row_hover and tile.contains(c.pointer) and c.layout.focus_trap == null;
                if (hover or v.clicked) {
                    s.rail_flyout_project = project_key;
                    s.rail_flyout_anchor = tile;
                }
                if (hover or s.rail_flyout_project == project_key) try c.box(tile, 8, c.palette.sidebar_row_hover);
                const folded = s.collapsed.contains(project_key);
                const rail_ic: w.IconId = if (project.isWorkspace()) .layers else if (folded) .folder else .folder_open;
                try c.icon(rail_ic, rect(tile.x + (tile.w - 16) / 2, tile.y + (tile.h - 16) / 2, 16, 16), if (s.rail_flyout_project == project_key) c.palette.accent else c.palette.icon_muted);
                return;
            }
            const is_ws = project.isWorkspace();
            const trailing_w: f32 = if (is_ws) 60 else 30;
            // Project header h=32, r=8: .folder_open/.folder (or .layers for Workspace), 13.5px medium name,
            // inline monospace branch / folder count, trailing edit (for Workspace) + SquarePen new-session button.
            const hdr_r = rect(tile.x, tile.y, @max(0, tile.w - trailing_w), tile.h);
            const v = try c.control(key, hdr_r, true);
            if (v.clicked) {
                const now_collapsed = !s.collapsed.remove(project_key);
                if (now_collapsed) try s.collapsed.put(f.s.allocator, project_key, {});
                if (device != null or projectHasThreads(f, project.ID)) {
                    try startFold(f, &s.project_folds, project_key, !now_collapsed);
                } else {
                    _ = s.project_folds.remove(project_key);
                }
                s.filter_hash = null;
                if (device == null) try f.emit(.{ .toggle_project_collapsed = .{ .project_id = project.ID, .collapsed = now_collapsed } });
                c.requestFrame();
            }
            if (v.hovered or v.focused) try c.box(hdr_r, 8, c.palette.sidebar_row_hover);
            const folded = s.collapsed.contains(project_key);
            const folder_icon: w.IconId = if (is_ws) .layers else if (folded) .folder else .folder_open;
            const icon_ink = if (is_ws) (if (v.hovered) c.palette.accent else b.ui.theme.withAlpha(c.palette.accent, 0.85)) else if (v.hovered) c.palette.text else c.palette.icon_muted;
            try c.icon(folder_icon, rect(hdr_r.x + indent + 8, hdr_r.y + (hdr_r.h - 15.5) / 2, 15.5, 15.5), icon_ink);

            const name = b.fallback(project.Name, project.Path);
            var has_live_collapsed = false;
            if (folded and device == null) {
                for (f.store.active_runs) |run| {
                    if (!b.isAnimatingRun(f, run)) continue;
                    if (s.threads.get(hash(run.ThreadID))) |ti| {
                        if (b.same(f.snap.Threads.?[ti].ProjectID, project.ID)) {
                            has_live_collapsed = true;
                            break;
                        }
                    }
                }
            }
            const spin_reserve: f32 = if (has_live_collapsed) 20 else 0;
            const text_x = hdr_r.x + indent + 31;
            const avail_w = @max(0, hdr_r.right() - text_x - 6 - spin_reserve);
            // A dedicated session worktree can be on a different branch from its project.
            const in_project = device == null and b.same(project.ID, f.project.ID) and (f.thread.Worktree.len == 0 or b.app.store.sameWorkspacePath(f.thread.Worktree, project.Path));
            const ws_count: usize = if (project.Folders) |fls| fls.len else 0;
            const branch = if (is_ws)
                try std.fmt.allocPrint(c.temp(), "{d}{s}", .{ ws_count, f.s.tr(" dirs", " 目录") })
            else if (in_project and f.s.branch_head != null)
                f.s.branch_head.?.name
            else
                std.mem.trim(u8, project.Branch, " \t\r\n");
            const show_branch = branch.len > 0 and !b.same(branch, name) and avail_w > 64;
            const name_full_w = try b.textWidth(c, name, 13.5, .medium);
            // Reserve space for a short branch only when the two labels compete.
            // The branch itself can use all space left after the project name.
            var name_w = avail_w;
            if (show_branch and name_full_w + 2 + 6 + 76 > avail_w) {
                const bm = try c.text.measure(branch, .{ .px = 11 * c.scale, .weight = .regular, .mono = true }, 0);
                const reserve = @min(76, @ceil(bm.width / c.scale) + 2);
                name_w = @max(36, avail_w - reserve - 6);
            }
            try paintHighlightedLabel(c, rect(text_x, hdr_r.y, name_w, hdr_r.h), name, query, 13.5, .medium, c.palette.text);
            if (show_branch) {
                const bx = text_x + @min(name_w, name_full_w) + 6;
                const bw = @max(0, hdr_r.right() - bx - 4 - spin_reserve);
                if (bw >= 16) {
                    try c.labelStyled(rect(bx, hdr_r.y, bw, hdr_r.h), branch, .{
                        .px = 11,
                        .mono = !is_ws,
                        .color = b.ui.theme.withAlpha(c.palette.text_subtle, 0.68),
                    });
                }
            } else if (project.HasChanges) {
                const dx = text_x + @min(name_w, name_full_w) + 5;
                if (dx + 4 < hdr_r.right() - spin_reserve) {
                    try c.box(rect(dx, hdr_r.y + (hdr_r.h - 4) / 2, 4, 4), 2, c.palette.wait_accent);
                }
            }
            if (has_live_collapsed) {
                try paintMiniArcSpinner(f, hdr_r.right() - 10, hdr_r.y + hdr_r.h / 2, 5.0);
            }

            if (is_ws) {
                const edit_key = w.childId(key, 2);
                const edit_r = rect(tile.right() - 58, tile.y + (tile.h - 28) / 2, 28, 28);
                const ed_btn = try c.control(edit_key, edit_r, true);
                if (ed_btn.hovered or ed_btn.focused) try c.box(edit_r, 8, c.palette.sidebar_row_hover);
                const ed_ink = if (ed_btn.hovered or ed_btn.focused) c.palette.text else b.ui.theme.withAlpha(c.palette.text_subtle, 0.7);
                try c.icon(.settings, rect(edit_r.x + (edit_r.w - 13.5) / 2, edit_r.y + (edit_r.h - 13.5) / 2, 13.5, 13.5), ed_ink);
                if (ed_btn.hovered) {
                    const elapsed = c.now - c.hover_since;
                    if (elapsed >= 0.5) try w.tooltip(c, edit_r, f.s.tr("Manage workspace", "管理工作空间")) else c.scheduleWake(0.5 - elapsed);
                }
                if (ed_btn.clicked) try f.emit(.{ .open_workspace_modal = project.ID });
            }

            // Always-visible subtle trailing SquarePen (28×28, 14px) new-session button.
            if (device != null and !device.?.can_create) return;
            const add_key = w.childId(key, 1);
            const add = rect(tile.right() - 28, tile.y + (tile.h - 28) / 2, 28, 28);
            const pen = try c.control(add_key, add, true);
            if (pen.hovered or pen.focused) try c.box(add, 8, c.palette.sidebar_row_hover);
            const pen_ink = if (pen.hovered or pen.focused) c.palette.text else b.ui.theme.withAlpha(c.palette.text_subtle, 0.75);
            try c.icon(.square_pen, rect(add.x + 7, add.y + 7, 14, 14), pen_ink);
            if (pen.hovered) {
                const elapsed = c.now - c.hover_since;
                if (elapsed >= 0.5) try w.tooltip(c, add, f.s.tr("New session", "新建会话")) else c.scheduleWake(0.5 - elapsed);
            }
            if (pen.clicked) {
                if (device) |dev| {
                    try f.emit(.{ .machine = .{ .create = .{ .peer_id = try c.temp().dupe(u8, dev.peer_id), .project_id = try c.temp().dupe(u8, dev.projects[i].ID) } } });
                } else try f.emit(.{ .new_thread = project.ID });
            }
        },
        .thread => |i| {
            const t = entry.thread(f);
            const runtime = @import("model_catalog.zig").canonical(t.Runtime);
            const key = hash(t.ID);
            const v = try c.control(key, tile, true);
            if (v.clicked and !s.sel_scrub.consumed_click) try entry.activate(f);
            if (device == null) if (c.contextClick(key)) |pt| {
                s.target = key;
                s.anchor = rect(pt.x, pt.y, 1, 1);
                s.menu = true;
            };
            const selected = entry.selected(f);
            if (selected) {
                if (!s.sel_pill_painted) try b.ui.glass.paintLiquidActivePill(c, tile, 8, 1);
            } else if (v.hovered and !s.sel_scrub.active()) {
                try c.box(tile, 8, c.palette.sidebar_row_hover);
            }
            const run: ?b.p.Run = if (device) |dev| blk: {
                const remote = dev.threads[i];
                if (remote.ActiveRunID.len == 0 or dev.group.?.failed) break :blk null;
                break :blk .{ .ID = remote.ActiveRunID, .ThreadID = t.ID, .State = remote.ActiveState, .StartedAt = remote.ActiveSince };
            } else if (s.runs.get(key)) |run_index| f.store.active_runs[run_index] else null;
            if (device == null and !selected and !tile.intersect(c.layer.clip).isEmpty() and
                (!s.suppress_row_hover or s.sel_scrub.active()))
            {
                s.preview_rows.add(i, tile.contains(c.pointer) and c.layout.focus_trap == null, run != null);
            }
            const badge = (s.wait_phases.get(key) orelse WaitPhase.none).badge(f.s);
            const waiting = badge.len != 0;
            const running = !waiting and b.isAnimatingRun(f, run);
            // Keep the selected pill in the stationary sidebar. The spinner,
            // title and timer share a row (a wider timer can elide the title).
            const first_ink = c.scene.items.items.len;
            defer if (b.ui.gpu.tracks_drawables and running) c.scene.recordSidebarActivity(first_ink);
            if (rail) {
                const mark = rect(tile.x + (tile.w - 24) / 2, tile.y + (tile.h - 24) / 2, 24, 24);
                if (waiting) try c.box(mark.inset(.all(8.75)), 3.25, c.palette.wait_accent) else if (running) try paintMiniArcSpinner(f, mark.x + 12, mark.y + 12, 6.0) else if (runtime.len > 0) try c.agentTile(runtime, mark, false) else try c.icon(.message_square, mark.inset(.all(3)), c.palette.icon_muted);
                return;
            }

            // Leading 18×18 icon slot: animated 12px mini arc spinner while working,
            // amber dot when awaiting approval, 14.5px brand logo when idle.
            const slot_cx = tile.x + indent + 21;
            const slot_cy = tile.y + tile.h / 2;
            if (waiting) {
                try c.box(rect(slot_cx - 6.5, slot_cy - 6.5, 13, 13), 6.5, b.ui.theme.withAlpha(c.palette.wait_accent, 0.20));
                try c.box(rect(slot_cx - 3.25, slot_cy - 3.25, 6.5, 6.5), 3.25, c.palette.wait_accent);
            } else if (running) {
                try paintMiniArcSpinner(f, slot_cx, slot_cy, 6.0);
            } else {
                const mark = rect(slot_cx - 7.25, slot_cy - 7.25, 14.5, 14.5);
                if (runtime.len > 0) try c.runtimeBrand(runtime, mark, null) else try c.icon(.message_square, mark, c.palette.icon_muted);
            }

            const row_hover = !s.suppress_row_hover and tile.contains(c.pointer) and c.layout.focus_trap == null;
            const duration = if (running) try elapsedLabel(f, run.?) else "";
            const rel_time = if (duration.len == 0 and !waiting) try formatRelativeTime(f, t.LastActiveAt) else "";
            const trail_text = b.fallback(badge, b.fallback(duration, rel_time));
            const trail_weight: w.FontWeight = if (waiting) .medium else .regular;
            var trail_ref: ?b.ui.text.LayoutRef = if (trail_text.len > 0)
                try c.text.layoutLinesReadOnly(c.temp(), trail_text, .{ .px = 11 * c.scale, .weight = trail_weight, .tnum = true }, 0, .none, false)
            else
                null;
            defer if (trail_ref) |*tr| tr.deinit();
            // Time and hover actions share a slot. Swapping them must not
            // reflow the title or move its ellipsis.
            const info_w: f32 = if (trail_ref) |*tr| @ceil(tr.get().metrics.width / c.scale) + 12 else 20;
            const trail_w = if (t.Archived) info_w else @max(48, info_w);
            const sub_summary = s.subagent_tree.parentSummary(key);
            const title_right = if (sub_summary.total > 0)
                try subagent_tree.paintParentToggle(f, &s.subagent_tree, key, sub_summary, tile.right() - trail_w, tile.y, tile.h)
            else
                tile.right() - trail_w;

            const title_first = c.scene.items.items.len;
            try paintHighlightedLabel(
                c,
                rect(tile.x + indent + 38, tile.y, @max(0, title_right - (tile.x + indent + 38)), tile.h),
                b.fallback(t.Title, f.s.tr("New thread", "新会话")),
                query,
                13.5,
                .regular,
                c.palette.text,
            );
            try b.applyGeneratedTitleRise(f, b.id("side.title.rise"), t, title_first);

            if (device == null and row_hover and !t.Archived) {
                const can_settle = !running and !waiting;
                if (can_settle) {
                    const arch_btn = rect(tile.right() - 44, tile.y + (tile.h - 20) / 2, 20, 20);
                    const ab_hit = try c.control(b.keyId(key, "archive_btn"), arch_btn, true);
                    if (ab_hit.hovered) try c.box(arch_btn, 6, b.ui.glass.glassHoverBg(c.palette));
                    try c.icon(.archive, arch_btn.inset(.all(3.5)), if (ab_hit.hovered) c.palette.text else c.palette.text_muted);
                    if (ab_hit.hovered) {
                        const elapsed = c.now - c.hover_since;
                        if (elapsed >= 0.45) try w.tooltip(c, arch_btn, f.s.tr("Archive session", "归档会话")) else c.scheduleWake(0.45 - elapsed);
                    }
                    if (ab_hit.clicked) {
                        s.target = key;
                        s.anchor = arch_btn;
                        s.archive_confirm_open = true;
                    }
                }
                const more_btn = rect(tile.right() - 22, tile.y + (tile.h - 20) / 2, 20, 20);
                const mb_hit = try c.control(b.keyId(key, "more_btn"), more_btn, true);
                if (mb_hit.hovered) try c.box(more_btn, 6, b.ui.glass.glassHoverBg(c.palette));
                try c.icon(.ellipsis, more_btn.inset(.all(3.5)), if (mb_hit.hovered) c.palette.text else c.palette.text_muted);
                if (mb_hit.hovered) {
                    const elapsed = c.now - c.hover_since;
                    if (elapsed >= 0.45) try w.tooltip(c, more_btn, f.s.tr("More actions", "更多操作")) else c.scheduleWake(0.45 - elapsed);
                }
                if (mb_hit.clicked) {
                    s.target = key;
                    s.anchor = more_btn;
                    s.menu = true;
                }
            } else if (trail_text.len > 0) {
                const trail_color: w.Color = if (waiting) c.palette.wait_accent else if (!running)
                    b.ui.theme.withAlpha(c.palette.text_subtle, 0.72)
                else switch (c.palette.preset) {
                    .graphite => c.palette.text_muted,
                    .nebula => if (c.palette.dark) b.ui.theme.hex(0xC4B5FD) else b.ui.theme.withAlpha(c.palette.primary, 0.90),
                    .spring_missive, .velvet_eclipse, .glacier_violet, .wonder_horizon, .aurora_slate => b.ui.theme.withAlpha(c.palette.run_accent, 0.88),
                };
                const trail_layout = trail_ref.?.get();
                try trail_layout.emitGlyphs(c.scene, (tile.right() - 6) * c.scale - trail_layout.metrics.width, (tile.y + tile.h / 2) * c.scale - trail_layout.line_height / 2, trail_color);
            } else if (s.seen.get(key) != hash(t.LastActiveAt)) {
                try c.box(rect(tile.right() - 14, tile.y + (tile.h - 6) / 2, 6, 6), 3, c.palette.marker);
            }
        },
    }
}

fn renameContent(c: *b.C, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = &f.s.side;
    const edit = try w.textInput(c, b.id("rename.input"), rect(r.x + 8, r.y + 8, r.w - 16, 32), &s.rename, .{});
    const ok = (try w.button(c, b.id("rename.save"), rect(r.right() - 98, r.y + 48, 90, 32), .{ .label = f.s.tr("Rename", "重命名"), .variant = .primary })).clicked;
    if (edit.submitted or ok) {
        const title = std.mem.trim(u8, s.rename.text(), " \t\r\n");
        if (title.len == 0) return;
        const i = s.threads.get(s.target) orelse return;
        try f.emit(.{ .rename_thread = .{ .ThreadID = f.snap.Threads.?[i].ID, .Title = try c.temp().dupe(u8, title) } });
        s.renaming = false;
    }
}

fn archiveConfirmContent(c: *b.C, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = &f.s.side;
    const i = s.threads.get(s.target) orelse {
        s.archive_confirm_open = false;
        return;
    };
    const t = f.snap.Threads.?[i];
    const inner = r.inset(.all(20));
    const badge = rect(inner.x, inner.y, 28, 28);
    try c.border(badge, 8, b.ui.theme.withAlpha(c.palette.warning, if (c.palette.dark) 0.18 else 0.12), b.ui.theme.withAlpha(c.palette.warning, 0.34), 1 / c.scale);
    try c.icon(.archive, rect(badge.x + 6.5, badge.y + 6.5, 15, 15), c.palette.warning);
    try c.labelWeight(rect(badge.right() + 10, inner.y, @max(0, inner.right() - badge.right() - 10), 28), f.s.tr("Archive this session?", "确认归档此会话？"), 15, b.weight(640), c.palette.text, false);
    try c.label(rect(inner.x, inner.y + 38, inner.w, 34), b.fallback(t.Title, f.s.tr("New thread", "新会话")), 12.5, c.palette.text_muted, false);
    const actions_y = inner.bottom() - w.ControlMetrics.regular;
    const half_w = @max(0, (inner.w - 8) / 2);
    if ((try w.button(c, b.id("archive.cancel"), rect(inner.x, actions_y, half_w, w.ControlMetrics.regular), .{ .label = f.s.tr("Cancel", "取消"), .variant = .secondary })).clicked) {
        s.archive_confirm_open = false;
        c.requestFrame();
    }
    if ((try w.button(c, b.id("archive.confirm"), rect(inner.x + half_w + 8, actions_y, half_w, w.ControlMetrics.regular), .{ .leading = .archive, .label = f.s.tr("Archive", "归档"), .variant = .primary })).clicked) {
        try f.emit(.{ .archive_thread = .{ .ThreadID = t.ID } });
        s.archive_confirm_open = false;
        c.requestFrame();
    }
}

/// Delete asks first. The daemon refuses to delete a thread with an active run, so for such a
/// thread the dialog shows the stop-first message and has no Delete button.
fn deleteConfirmContent(c: *b.C, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = &f.s.side;
    const i = s.threads.get(s.target) orelse {
        s.delete_confirm_open = false;
        return;
    };
    const t = f.snap.Threads.?[i];
    const tr = b.app.i18n.tr;
    const lang = f.s.language;
    const blocked = if (s.runs.get(s.target)) |run_index| runBlocksDelete(f.store.active_runs[run_index].State) else false;
    const inner = r.inset(.all(20));
    const tone = if (blocked) c.palette.warning else c.palette.danger;
    const badge = rect(inner.x, inner.y, 28, 28);
    try c.border(badge, 8, b.ui.theme.withAlpha(tone, if (c.palette.dark) 0.18 else 0.12), b.ui.theme.withAlpha(tone, 0.34), 1 / c.scale);
    try c.icon(.trash, rect(badge.x + 6.5, badge.y + 6.5, 15, 15), tone);
    try c.labelWeight(rect(badge.right() + 10, inner.y, @max(0, inner.right() - badge.right() - 10), 28), tr(lang, .delete_session_title), 15, b.weight(640), c.palette.text, false);
    try c.label(rect(inner.x, inner.y + 38, inner.w, 36), tr(lang, if (blocked) .delete_session_running else .delete_session_body), 12.5, c.palette.text_muted, false);
    const actions_y = inner.bottom() - w.ControlMetrics.regular;
    if (blocked) {
        if ((try w.button(c, b.id("delete.close"), rect(inner.x, actions_y, inner.w, w.ControlMetrics.regular), .{ .label = tr(lang, .close), .variant = .secondary })).clicked) {
            s.delete_confirm_open = false;
            c.requestFrame();
        }
        return;
    }
    const half_w = @max(0, (inner.w - 8) / 2);
    if ((try w.button(c, b.id("delete.cancel"), rect(inner.x, actions_y, half_w, w.ControlMetrics.regular), .{ .label = tr(lang, .cancel), .variant = .secondary })).clicked) {
        s.delete_confirm_open = false;
        c.requestFrame();
    }
    if ((try w.button(c, b.id("delete.confirm"), rect(inner.x + half_w + 8, actions_y, half_w, w.ControlMetrics.regular), .{ .leading = .trash, .label = tr(lang, .delete), .variant = .danger })).clicked) {
        try f.emit(.{ .delete_thread = .{ .ThreadID = t.ID } });
        s.delete_confirm_open = false;
        c.requestFrame();
    }
}

/// The run states for which the daemon refuses `thread.delete`.
fn runBlocksDelete(state: []const u8) bool {
    for ([_][]const u8{ "dispatching", "running", "cancelling", "needs_reconcile" }) |blocking| if (b.same(state, blocking)) return true;
    return false;
}

fn scopePopoverContent(c: *b.C, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = &f.s.side;
    const projects = f.snap.Projects orelse &.{};
    const threads = f.snap.Threads orelse &.{};
    var y = r.y + 8;
    const notice_h = b.machines.requestHeight(f);
    if (notice_h > 0) {
        try b.machines.scopeNotice(f, rect(r.x + 8, y, r.w - 16, notice_h));
        y += notice_h;
    }
    const sr = try b.searchField(c, b.id("side.scope.search"), rect(r.x + 8, y, r.w - 16, 30), &s.scope_search, f.s.tr("Filter projects…", "筛选项目…"), false);
    if (sr.changed) s.scope_scroll = 0;
    y += 36;
    const query = s.scope_search.text();

    // "All projects" option
    const all_r = rect(r.x + 6, y, r.w - 12, 30);
    const all_selected = s.project_filter_ids.count() == 0;
    const all_hit = try c.control(b.id("side.scope.all"), all_r, true);
    if (all_selected or all_hit.hovered) try b.ui.glass.paintGlassRowHighlight(c, all_r, 8, if (all_selected) 1 else 0, 1);
    try c.icon(.layers, rect(all_r.x + 8, all_r.y + 8, 14, 14), if (all_selected) c.palette.accent else c.palette.icon_muted);
    try c.labelWeight(rect(all_r.x + 28, all_r.y, all_r.w - 52, all_r.h), f.s.tr("All projects", "全部项目"), 12.5, .medium, c.palette.text, false);
    if (all_selected) try c.icon(.check, rect(all_r.right() - 22, all_r.y + 8, 14, 14), c.palette.accent);
    if (all_hit.clicked) {
        s.project_filter_ids.clearRetainingCapacity();
        s.filter_hash = null;
        s.scope_open = false;
        try f.emit(.{ .filter_by_project = "" });
        c.requestFrame();
    }
    y += 34;

    var matched: std.ArrayList(usize) = .empty;
    for (projects, 0..) |proj, idx| {
        if (proj.Archived) continue;
        const name = b.fallback(proj.Name, proj.Path);
        if (query.len > 0 and !b.contains(name, query) and !b.contains(proj.Path, query)) continue;
        try matched.append(c.temp(), idx);
    }

    const list_r = rect(r.x, y, r.w, @max(0, r.bottom() - 42 - y));
    const total_h = b.num(matched.items.len) * 32;
    const max_scroll = @max(0, total_h - list_r.h);
    _ = try c.smoothScroll(b.id("side.scope.scroll"), &s.scope_scroll, max_scroll, .{ .hit_rect = list_r });

    const shift_held = c.shift_down;

    {
        const prev_clip = c.layer.clip;
        const prev_wheel = c.layer.wheel;
        const clipped = list_r.intersect(prev_clip);
        try c.scene.pushClip(c.pixels(clipped), 0);
        c.layer.clip = clipped;
        c.layer.wheel = b.id("side.scope.scroll");
        defer {
            c.layer.clip = prev_clip;
            c.layer.wheel = prev_wheel;
            c.scene.popClip() catch unreachable;
        }
        var py = list_r.y - s.scope_scroll;
        for (matched.items) |idx| {
            const proj = projects[idx];
            const name = b.fallback(proj.Name, proj.Path);
            const pr = rect(r.x + 6, py, r.w - 12, 30);
            py += 32;
            if (pr.bottom() < list_r.y or pr.y > list_r.bottom()) continue;
            const pk = hash(proj.ID);
            const checked = s.project_filter_ids.contains(pk);
            const hit = try c.control(w.childId(b.id("side.scope.item"), idx), pr, true);
            if (checked or hit.hovered) try b.ui.glass.paintGlassRowHighlight(c, pr, 8, if (checked) 1 else 0, 1);
            try c.icon(.folder_git, rect(pr.x + 8, pr.y + 8, 14, 14), if (checked) c.palette.accent else c.palette.icon_muted);
            var tcount: usize = 0;
            for (threads) |th| if (!th.Archived and !subagent_tree.isDagRole(th.Role) and !s.subagent_tree.isNestedChildThread(th.ID) and b.same(th.ProjectID, proj.ID)) {
                tcount += 1;
            };
            const cnt_str = try std.fmt.allocPrint(c.temp(), "{d}", .{tcount});
            const cnt_w: f32 = if (tcount > 0) 20 else 0;
            try c.labelWeight(rect(pr.x + 28, pr.y, @max(0, pr.w - 54 - cnt_w), pr.h), name, 12.5, if (checked) .medium else .regular, c.palette.text, false);
            if (tcount > 0) try c.labelStyled(rect(pr.right() - 24 - cnt_w, pr.y, cnt_w, pr.h), cnt_str, .{ .px = 11, .mono = true, .align_x = .right, .color = c.palette.text_subtle });
            if (checked) try c.icon(.check, rect(pr.right() - 22, pr.y + 8, 14, 14), c.palette.accent);
            if (hit.clicked) {
                if (shift_held) {
                    if (!s.project_filter_ids.remove(pk)) try s.project_filter_ids.put(f.s.allocator, pk, {});
                } else {
                    const was_sole = checked and s.project_filter_ids.count() == 1;
                    s.project_filter_ids.clearRetainingCapacity();
                    if (!was_sole) try s.project_filter_ids.put(f.s.allocator, pk, {});
                    s.scope_open = false;
                }
                s.filter_hash = null;
                try f.emit(.{ .filter_by_project = if (s.project_filter_ids.contains(pk)) proj.ID else "" });
                c.requestFrame();
            }
        }
    }

    try c.divider(rect(r.x + 8, r.bottom() - 38, r.w - 16, 1));
    const footer = rect(r.x + 8, r.bottom() - 33, r.w - 16, 28);
    const reserved = try b.machines.scopeFooter(f, footer);
    if ((try w.button(c, b.id("side.scope.add"), footer.inset(.{ .right = reserved }), .{ .label = f.s.tr("Add project", "添加项目"), .leading = .folder_plus, .variant = .ghost })).clicked) {
        s.scope_open = false;
        try f.emit(.open_project_picker);
    }
}

fn paintRailFlyout(f: *b.Frame, rail_area: b.R) !void {
    const c = f.c;
    const s = &f.s.side;
    const pkey = s.rail_flyout_project orelse return;
    const pi = s.projects.get(pkey) orelse {
        s.rail_flyout_project = null;
        return;
    };
    const project = f.snap.Projects.?[pi];
    const threads = f.snap.Threads orelse &.{};

    var matched: std.ArrayList(usize) = .empty;
    for (threads, 0..) |t, ti| {
        if (!t.Archived and !subagent_tree.isDagRole(t.Role) and !s.subagent_tree.isNestedChildThread(t.ID) and b.same(t.ProjectID, project.ID)) try matched.append(c.temp(), ti);
    }
    sortThreadsByLastActive(threads, matched.items);
    const max_rows = @min(matched.items.len, 8);
    const pop_h: f32 = 46 + @max(@as(f32, 34), b.num(max_rows) * 32 + 8);
    const pop_x = rail_area.right() + 6;
    const pop_y = std.math.clamp(s.rail_flyout_anchor.y - 4, c.viewport.y + 10, @max(c.viewport.y + 10, c.viewport.bottom() - pop_h - 10));
    const pop = rect(pop_x, pop_y, @min(256, @max(140, c.viewport.right() - pop_x - 10)), pop_h);

    // Dismiss on Escape or click outside rail + flyout
    for (c.events.items) |ev| {
        if (ev.input == .key and ev.input.key.code == .escape) {
            s.rail_flyout_project = null;
            _ = c.state.remove(b.id("side.rail.flyout.enter"));
            return;
        }
        if (ev.input == .down) {
            const pt = ev.input.down;
            if (!pop.contains(pt) and !rail_area.contains(pt)) {
                s.rail_flyout_project = null;
                _ = c.state.remove(b.id("side.rail.flyout.enter"));
                return;
            }
        }
    }
    // Also close when pointer leaves both rail and flyout cleanly
    const bridge = rect(rail_area.x, @min(rail_area.y, pop.y), pop.right() - rail_area.x, @max(rail_area.bottom(), pop.bottom()) - @min(rail_area.y, pop.y));
    if (c.pointer.x >= 0 and !bridge.contains(c.pointer)) {
        s.rail_flyout_project = null;
        _ = c.state.remove(b.id("side.rail.flyout.enter"));
        return;
    }

    try c.pushOverlay(null, false);
    defer c.popOverlay();
    const fly_first = c.scene.items.items.len;
    const fly_clips = c.scene.clips.items.len;
    const fly_anim = try c.memory(b.id("side.rail.flyout.enter"));
    const fly_snap = c.paused() or c.instant_transition or c.serial <= 1;
    const pkey_idx: usize = @truncate(pkey);
    if (fly_anim.tween == null or fly_anim.index != pkey_idx) {
        fly_anim.index = pkey_idx;
        fly_anim.tween = .init(0, 1, 0.19, .disclosureOpen);
    } else _ = fly_anim.tween.?.step(c.dt);
    if (fly_snap) fly_anim.tween.?.snap();
    const fly_p: f32 = @floatCast(fly_anim.tween.?.value);
    if (fly_anim.tween.?.active) c.animate();
    defer if (fly_p < 0.999) {
        const op = std.math.clamp(fly_p / 0.62, 0, 1);
        if (c.scheduler.reduce_motion) {
            c.scene.applyPoseAndOpacity(fly_first, fly_clips, 0, 0, 1, 1, 0, 0, op);
        } else {
            const sc: f32 = 0.935 + 0.065 * fly_p;
            const dx = -(1 - fly_p) * 4.0 * c.scale;
            c.scene.applyPoseAndOpacity(fly_first, fly_clips, dx, 0, sc, sc, pop.x * c.scale, (pop.y + pop.h * 0.36) * c.scale, op);
        }
    };

    try c.region(b.id("side.rail.flyout"), pop, false, .default);
    try b.ui.glass.paintOverlayGlass(c, pop, 12, .popover);
    try c.icon(.folder_git, rect(pop.x + 11, pop.y + 12, 15, 15), c.palette.accent);
    try c.labelWeight(rect(pop.x + 31, pop.y + 8, pop.w - 68, 22), b.fallback(project.Name, project.Path), 13, .semibold, c.palette.text, false);
    if ((try w.iconButton(c, b.id("side.rail.flyout.new"), rect(pop.right() - 32, pop.y + 7, 24, 24), .plus, .{ .tooltip = f.s.tr("New thread", "新建会话") })).clicked) {
        s.rail_flyout_project = null;
        try f.emit(.{ .new_thread = project.ID });
        return;
    }
    try c.divider(rect(pop.x + 8, pop.y + 36, pop.w - 16, 1));
    var y = pop.y + 42;
    if (matched.items.len == 0) {
        try c.label(rect(pop.x + 12, y, pop.w - 24, 26), f.s.tr("No active threads", "暂无活跃会话"), 12, c.palette.text_subtle, false);
    } else {
        var fly_items: [8]w.liquid.ScrubItem = undefined;
        var fly_active: ?usize = null;
        for (matched.items[0..max_rows], 0..) |ti, idx| {
            const t = threads[ti];
            fly_items[idx] = .{
                .id = w.childId(b.id("side.rail.flyout.row"), idx),
                .key = hash(t.ID),
                .index = idx,
                .doc_y = b.num(idx) * 32,
                .h = 30,
            };
            if (!f.s.bot_active and b.same(t.ID, f.store.active_thread)) fly_active = idx;
        }
        const fly_view = rect(pop.x + 6, pop.y + 42, pop.w - 12, b.num(max_rows) * 32);
        const fly_scrub = try w.liquid.scrubList(c, b.id("side.rail.flyout.scrub"), fly_items[0..max_rows], .{
            .viewport = fly_view,
            .active_index = fly_active,
            .allow_edge_scroll = false,
            .pad_x = 36,
            .pad_y = 32,
        });
        if (fly_scrub.commit_index) |ci| {
            if (ci < max_rows) {
                const t = threads[matched.items[ci]];
                s.rail_flyout_project = null;
                try f.emit(.{ .select_thread = .{ .project = t.ProjectID, .thread = t.ID } });
                return;
            }
        }
        var hover_rel: ?b.R = null;
        if (!fly_scrub.active()) {
            for (matched.items[0..max_rows], 0..) |ti, idx| {
                const t = threads[ti];
                if (!b.same(t.ID, f.store.active_thread) and c.hovered == w.childId(b.id("side.rail.flyout.row"), idx)) {
                    hover_rel = rect(6, 42 + b.num(idx) * 32, pop.w - 12, 30);
                    break;
                }
            }
        }
        const fly_hl = try c.slidingHighlight(b.id("side.rail.flyout.hl"), hover_rel, c.focus_visible);
        if (fly_hl.alpha > 0.01 and !fly_hl.r.isEmpty()) {
            const hl_r = rect(pop.x + fly_hl.r.x, pop.y + fly_hl.r.y, fly_hl.r.w, fly_hl.r.h);
            try c.box(hl_r, 8, b.ui.theme.withAlpha(c.palette.sidebar_row_hover, c.palette.sidebar_row_hover[3] * fly_hl.alpha));
        }
        var fly_lens_start: ?usize = null;
        const fly_has_bud = fly_scrub.bud_amount > 0.01 and fly_scrub.bud_index != null and !fly_scrub.dragging;
        if (fly_scrub.dragging or fly_active != null or fly_has_bud) {
            var lens = w.liquid.Pose{ .bounds = .{} };
            if (fly_scrub.dragging) {
                const p_idx = fly_scrub.preview_index orelse 0;
                lens = try w.liquid.travel(c, b.id("side.rail.flyout.selection"), fly_items[p_idx].key, rect(0, fly_scrub.drag_doc_y.?, pop.w - 12, 30), .{
                    .horizontal = false,
                    .squeeze = 0.05,
                    .held = true,
                    .dragging = true,
                    .list_pill = true,
                });
            } else if (fly_active) |ai| {
                lens = try w.liquid.travel(c, b.id("side.rail.flyout.selection"), fly_items[ai].key, rect(0, fly_items[ai].doc_y, pop.w - 12, 30), .{
                    .horizontal = false,
                    .squeeze = 0.05,
                    .keyboard = c.focus_visible,
                    .held = fly_scrub.held,
                    .dragging = false,
                    .list_pill = true,
                });
            }
            lens.rest_alpha = fly_scrub.rest_alpha;
            if (fly_has_bud) {
                lens.bud_bounds = rect(pop.x + 6, fly_view.y + fly_scrub.bud_doc_y, pop.w - 12, fly_scrub.bud_h);
                lens.bud_amount = fly_scrub.bud_amount;
            }
            const pill_r = if (fly_scrub.dragging or fly_active != null)
                rect(pop.x + 6 + lens.bounds.x, fly_view.y + lens.bounds.y, lens.bounds.w, lens.bounds.h)
            else
                lens.bud_bounds.?;
            if (!fly_scrub.dragging and fly_active == null) lens.rest_alpha = 0;
            try lens.paint(c, pill_r, 8, 1);
            fly_lens_start = c.scene.items.items.len;
        }
        for (matched.items[0..max_rows], 0..) |ti, idx| {
            const t = threads[ti];
            const tr_r = rect(pop.x + 6, y, pop.w - 12, 30);
            const hit = try c.control(w.childId(b.id("side.rail.flyout.row"), idx), tr_r, true);
            if (!b.same(t.ID, f.store.active_thread)) s.preview_rows.add(ti, tr_r.contains(c.pointer), s.runs.contains(hash(t.ID)));
            const rt = @import("model_catalog.zig").canonical(t.Runtime);
            if (rt.len > 0) try c.runtimeBrand(rt, rect(tr_r.x + 8, tr_r.y + 7, 15, 15), null) else try c.icon(.message_square, rect(tr_r.x + 8, tr_r.y + 7, 15, 15), c.palette.icon_muted);
            try c.labelWeight(rect(tr_r.x + 28, tr_r.y, tr_r.w - 36, tr_r.h), b.fallback(t.Title, f.s.tr("New thread", "新会话")), 12.5, .regular, c.palette.text, false);
            if (hit.clicked and !fly_scrub.consumed_click) {
                s.rail_flyout_project = null;
                try f.emit(.{ .select_thread = .{ .project = t.ProjectID, .thread = t.ID } });
                return;
            }
            y += 32;
        }
        if (fly_lens_start) |ls| _ = c.refraction.markInk(c.scene, ls);
    }
}

fn flatRow(f: *b.Frame, id: u64, r: b.R, icon: w.IconId, label: []const u8, active: bool, reserve: f32) !bool {
    const c = f.c;
    const v = try c.control(id, r, true);
    const active_t = try c.tween(w.childId(id, 776), if (active) 1.0 else 0.0, 0.16, .softEase);
    const hover_t = try c.tween(w.childId(id, 777), if (!active and (v.hovered or v.focused)) 1.0 else 0.0, 0.14, .softEase);
    if (active_t > 0.005) {
        try c.box(r, 8, b.ui.theme.withAlpha(c.palette.sidebar_row_selected, c.palette.sidebar_row_selected[3] * active_t));
    } else if (hover_t > 0.005) {
        try c.box(r, 8, b.ui.theme.withAlpha(c.palette.sidebar_row_hover, c.palette.sidebar_row_hover[3] * hover_t));
    }
    try c.focusRing(v.focused, r, 8);
    const compact = r.w < 90;
    const ix = if (label.len == 0) r.x + (r.w - 15.5) / 2 else r.x + (if (compact) @as(f32, 4) else 10);
    const text_x = ix + (if (compact) @as(f32, 21) else 25.5);
    try c.icon(icon, rect(ix, r.y + (r.h - 15.5) / 2, 15.5, 15.5), if (active) c.palette.accent else c.palette.icon_muted);
    if (label.len != 0) try c.labelWeight(rect(text_x, r.y, @max(0, r.right() - text_x - 2 - reserve), r.h), label, 13.5, .medium, c.palette.text, false);
    return v.clicked;
}

fn modeNav(f: *b.Frame, area: b.R, y: f32) !f32 {
    const c = f.c;
    for ([_]b.StudioMode{ .board, .dag }, 0..) |mode, i| {
        const active = f.s.mode == mode;
        const label = if (i == 0) f.s.tr("Task Board", "任务看板") else f.s.tr("DAG Studio", "DAG 编排");
        const r = rect(area.x + 10, y + b.num(i) * 36, area.w - 20, 34);
        const count = if (i == 0) f.s.board_count else f.s.dag_count;
        const badge = if (count > 0) try std.fmt.allocPrint(c.temp(), "{d}", .{count}) else "";
        const bw = if (badge.len > 0) 12 + try b.textWidth(c, badge, 11, .medium) else 0;
        if (try flatRow(f, if (i == 0) b.id("side.board") else b.id("side.dag"), r, if (i == 0) .layers else .git_fork, label, active, bw))
            try f.emit(.{ .switch_studio_mode = if (active) .chat else mode });
        if (badge.len > 0) {
            const pill = rect(r.right() - bw - 6, r.y + 8, bw, 18);
            try c.box(pill, 9, if (active) c.palette.accent_surface else c.palette.surface_raised);
            try c.labelWeight(pill, badge, 11, .medium, if (active) c.palette.accent else c.palette.text_muted, true);
        }
    }
    try paintEtchedDivider(c, area.x, y + 76, area.w);
    return y + 78;
}

fn companionRow(c: *b.C, index: usize, area: b.R) !void {
    const f = b.Frame.get(c);
    const state = f.s.bots.state;
    const item = state.bots[index];
    const active = f.s.bot_active and b.same(item.id, state.bot_id);
    const r = area.inset(.{ .top = 1, .bottom = 1, .right = 4 });
    const key = b.keyId(b.id("side.bot"), item.id);
    const hit = try c.control(key, r, true);
    const hot = try c.tween(w.childId(key, 777), if (hit.pressed or active) 1 else if (hit.hovered) 0.5 else 0, 0.15, .softEase);
    if (hot > 0) try c.box(r, 8, if (hot <= 0.5) b.ui.theme.mix(@splat(0), c.palette.sidebar_row_hover, hot * 2) else b.ui.theme.mix(c.palette.sidebar_row_hover, c.palette.sidebar_row_selected, hot * 2 - 1));
    try c.focusRing(hit.focused, r, 8);
    const avatar = rect(r.x + 7, r.y + 8, 32, 32);
    try b.bot.avatar(f, avatar, item);
    const x = avatar.right() + 9;
    const w_text = @max(0, r.right() - x - 9);
    const scope = for (f.snap.Projects orelse &.{}) |p| {
        if (b.same(p.ID, item.project_id)) break p.Name;
    } else f.s.tr("All projects", "全部项目");
    const detail = if (item.invalidated) f.s.tr("Project removed", "项目已移除") else b.fallback(try b.bot.preview(c.temp(), item.preview), scope);
    try c.labelWeight(rect(x, r.y + 4, @max(0, w_text - 16), 20), item.name, 13.5, .semibold, c.palette.text, false);
    try c.label(rect(x, r.y + 24, w_text, 18), detail, 12, if (item.invalidated) c.palette.warning else c.palette.text_muted, false);
    if (item.running) try c.box(rect(r.right() - 16, r.y + 13, 6, 6), 3, c.palette.marker);
    if (hit.clicked) {
        if (f.s.side.compact) {
            f.s.side.expand_in_compact = false;
            f.s.bot_details = null;
        }
        try f.emit(.{ .select_bot = item.id });
    }
}

fn companionSection(f: *b.Frame, area: b.R, y: f32) !f32 {
    const c = f.c;
    const s = &f.s.side;
    const count = f.s.bots.state.bots.len;
    const head = rect(area.x + 10, y + 3, @max(0, area.w - 56), 28);
    const hit = try c.control(b.id("side.companions"), head, true);
    const hover = try c.tween(b.id("side.companions.hover"), if (hit.pressed) 1 else if (hit.hovered) 0.7 else 0, 0.15, .softEase);
    if (hover > 0) try c.box(head, 8, b.ui.theme.withAlpha(c.palette.sidebar_row_hover, hover * c.palette.sidebar_row_hover[3]));
    try c.focusRing(hit.focused, head, 8);
    const label = if (count == 0) f.s.tr("New bot", "新建 Bot") else f.s.tr("Assistants", "助手");
    const expansion = try c.tweenInteractive(b.id("side.companions.show"), if (s.companions_closed) 0 else 1, 0.20, .softEase);
    const mark = rect(head.x + 10, head.y + (head.h - 14) / 2, 14, 14);
    if (count == 0) try c.icon(.bot, mark, b.ui.theme.mix(c.palette.icon_muted, c.palette.accent, hover)) else try b.live_shimmer.paintChevron(c, mark, expansion);
    try c.labelWeight(rect(head.x + 30, head.y, @max(0, head.w - 30), head.h), label, 12.5, .medium, c.palette.text_muted, false);
    if (hit.clicked) {
        if (count == 0) try f.emit(.{ .bot_panel = .create }) else s.companions_closed = !s.companions_closed;
        c.requestFrame();
    }
    if (try b.bot.panelButton(c, b.id("side.bot.new"), rect(area.right() - 38, y + 3, 28, 28), .plus, f.s.tr("New bot", "新建 Bot"))) try f.emit(.{ .bot_panel = .create });
    const h: f32 = expansion * @min(50 * b.num(count), std.math.clamp(@floor((area.h - 380) / 50) * 50, 50, if (f.s.bot_active) @as(f32, 400) else 200));
    if (h > 0) try w.virtualListView(c, b.id("side.companions.list"), rect(area.x + 10, y + 34, @max(0, area.w - 16), h), &s.companions, count, companionRow);
    return y + 36 + h;
}

pub const CliCounts = struct {
    running_agents: usize = 0,
    plain_shells: usize = 0,
    live_shells: usize = 0,
};

pub fn isAgentCliTab(tab: b.CliTab) bool {
    const kind = b.cli_stage.effectiveAgentKind(tab);
    return kind.len > 0 and !b.same(kind, "shell");
}

pub fn countCliSessions(tabs: []const b.CliTab) CliCounts {
    var out: CliCounts = .{};
    for (tabs) |tab| {
        if (isAgentCliTab(tab)) {
            if (tab.live and !tab.exited) out.running_agents += 1;
        } else {
            out.plain_shells += 1;
            if (tab.live and !tab.exited) out.live_shells += 1;
        }
    }
    return out;
}

fn rebuildCliRows(f: *b.Frame) !void {
    const s = &f.s.side;
    const alloc = f.s.allocator;
    const temp = f.c.temp();
    s.cli_rows.clearRetainingCapacity();

    // The terminal surface shows one flat list: no DAG rows, no project scope, no running filter.
    const term = f.s.surface.chrome().sidebar_slot == .terminal;
    const dag_runs = if (term) &.{} else f.s.dag_runs;
    const placed_dags = try temp.alloc(bool, dag_runs.len);
    @memset(placed_dags, false);

    for (f.s.cli_tabs, 0..) |tab, i| {
        if (!term and s.running_only and (!tab.live or tab.exited or !isAgentCliTab(tab))) continue;
        if (!term and tab.project_id.len > 0 and !projectMatchesScope(s, tab.project_id)) continue;
        // Skip DAG node terminals when their parent run exists in dag_runs.
        const maybe_run_id = dag_tree.runIdFromTabTitle(tab.title);
        if (maybe_run_id.len > 0) {
            var owned_by_dag = false;
            for (dag_runs) |dr| if (b.same(dr.id, maybe_run_id)) {
                owned_by_dag = true;
                break;
            };
            if (owned_by_dag) continue;
        }
        try s.cli_rows.append(alloc, .{ .tab = i });
        if (!s.dag_tree.hidden and dag_runs.len > 0) {
            var dag_rows: std.ArrayList(dag_tree.DagRow) = .empty;
            const ck = try std.fmt.allocPrint(temp, "cli:{s}", .{tab.block_id});
            try dag_tree.appendCallerRows(temp, temp, dag_runs, ck, &s.dag_tree.expanded, placed_dags, &dag_rows);
            for (dag_rows.items) |dr| try s.cli_rows.append(alloc, .{ .dag = dr });
        }
    }
    if (!s.dag_tree.hidden and dag_runs.len > 0) {
        var orphan_rows: std.ArrayList(dag_tree.DagRow) = .empty;
        try dag_tree.appendOrphanRows(temp, temp, dag_runs, &s.dag_tree.expanded, placed_dags, &orphan_rows);
        for (orphan_rows.items) |dr| try s.cli_rows.append(alloc, .{ .dag = dr });
    }
}

fn cliRow(c: *b.C, index: usize, r: b.R) !void {
    const f = b.Frame.get(c);
    try b.cli_stage.paintTabGlideIfNeeded(f);
    switch (f.s.side.cli_rows.items[index]) {
        .tab => |ti| try b.cli_stage.tabRow(c, ti, r),
        .dag => |dag_item| try dag_tree.paintRow(f, &f.s.side.dag_tree, dag_item, r),
    }
}

fn threadList(f: *b.Frame, r: b.R) !void {
    if (!f.s.surface.chrome().thread_list) {
        if (r.isEmpty()) return;
        try rebuildCliRows(f);
        if (f.s.side.cli_rows.items.len == 0) {
            const empty_msg = if (f.s.side.running_only and f.s.surface.chrome().sidebar_slot != .terminal)
                f.s.tr("No running agents", "暂无运行中的 Agent")
            else
                f.s.tr("No running terminals", "暂无运行中的终端");
            if (r.w >= 60) try f.c.label(rect(r.x + 12, r.y, r.w - 24, 32), empty_msg, 12, f.c.palette.text_subtle, false);
        } else {
            const c = f.c;
            const list_id = b.id("cli.tabs");
            var incoming = false;
            for (c.events.items) |ev| {
                if (ev.target == list_id and ev.input == .scroll) {
                    incoming = true;
                    break;
                }
            }
            const suppress_hover = c.pressed == null and !c.selection.state.dragging and (f.s.cli_tab_list.isActivelyScrolling() or incoming);
            const saved_hover = c.hovered;
            if (suppress_hover) c.hovered = null;
            const list_first = c.scene.items.items.len;
            const regions_before = c.layer.regions.items.len;
            var rows_end: usize = list_first;
            var paint_rect = r;
            {
                defer if (suppress_hover) {
                    c.hovered = saved_hover;
                };
                try w.virtualListViewWithOptions(c, list_id, r, &f.s.cli_tab_list, f.s.side.cli_rows.items.len, cliRow, .{
                    // Read row heights only after the list has bound this frame's tabs and DAG rows.
                    .before_paint = b.cli_stage.prepareTabGlide,
                    .out_rows_end = &rows_end,
                    .out_paint_rect = &paint_rect,
                });
            }
            if (f.s.side.cli_lens_start > 0 and rows_end >= f.s.side.cli_lens_start) {
                _ = c.refraction.markInkAt(c.scene, f.s.side.cli_lens_start, rows_end);
            }
            const scroll_changed = f.s.side.painted_cli_scroll_y != null and f.s.side.painted_cli_scroll_y.? != f.s.cli_tab_list.scroll_y;
            const scrolling = f.s.cli_tab_list.isActivelyScrolling();
            const glide_y_active = w.liquid.inFlight(c, b.id("cli.tab.sel.y")) or f.s.side.cli_scrub.active();
            const glide_a_active = if ((try c.memory(b.id("cli.tab.sel.alpha"))).tween) |tw| tw.active else false;
            if ((scroll_changed or scrolling) and rows_end > list_first and !c.scroll_edge_fade and c.scene.moving_column == null and !glide_y_active and !glide_a_active) {
                const eff_hovered: ?u64 = if (suppress_hover) null else c.hovered;
                var row_hovered: u64 = 0;
                var row_pressed: u64 = 0;
                var row_focused: u64 = 0;
                for (c.layer.regions.items[regions_before..]) |region| {
                    const reg = region.hit;
                    if (reg.id == list_id) continue;
                    if (eff_hovered != null and reg.id == eff_hovered.?) row_hovered = reg.id;
                    if (c.pressed != null and reg.id == c.pressed.?) row_pressed = reg.id;
                    if (c.layout.focused != null and reg.id == c.layout.focused.?) row_focused = reg.id;
                }
                var kh = std.hash.Wyhash.init(0x636c6974);
                const cli_len: usize = f.s.side.cli_rows.items.len;
                const total_h = f.s.cli_tab_list.totalHeight();
                kh.update(std.mem.asBytes(&f.s.side.revision));
                kh.update(std.mem.asBytes(&f.s.side.activity_revision));
                kh.update(std.mem.asBytes(&cli_len));
                kh.update(std.mem.asBytes(&total_h));
                kh.update(std.mem.asBytes(&f.s.side.cli_glide_row_index));
                kh.update(std.mem.asBytes(&r.w));
                kh.update(std.mem.asBytes(&c.scale));
                kh.update(std.mem.asBytes(&c.palette.dark));
                kh.update(std.mem.asBytes(&c.palette.preset));
                kh.update(std.mem.asBytes(&c.palette.glass_level));
                kh.update(std.mem.asBytes(&row_hovered));
                kh.update(std.mem.asBytes(&row_pressed));
                kh.update(std.mem.asBytes(&row_focused));
                const scale_f64: f64 = @max(1.0, @as(f64, c.scale));
                const scroll_px: i32 = @intFromFloat(@round(f.s.cli_tab_list.scroll_y * scale_f64));
                c.attachScrollBlit(list_first, rows_end, paint_rect, scroll_px, kh.final(), true);
            }
            f.s.side.painted_cli_scroll_y = f.s.cli_tab_list.scroll_y;
        }
        return;
    }
    stepFolds(f);
    try rebuild(f);
    try syncRowHeights(f);
    if (!r.isEmpty()) {
        const c = f.c;
        const s = &f.s.side;
        const list_id = b.id("side.list");
        const folding = s.project_folds.count() != 0 or s.overflow_folds.count() != 0;
        if (folding and c.scene.moving_column == null) {
            c.scene.moving_column = .{
                .first = c.scene.items.items.len,
                .right = @intFromFloat(@ceil(r.right() * c.scale)),
            };
        }
        var incoming = false;
        for (c.events.items) |ev| {
            if (ev.target == list_id and ev.input == .scroll) {
                incoming = true;
                break;
            }
        }
        try prepareThreadGlide(f, r);
        const scrub_active = s.sel_scrub.active();
        const suppress_hover = (c.pressed == null and !c.selection.state.dragging and (s.list.isActivelyScrolling() or incoming)) or scrub_active;
        const saved_hover = c.hovered;
        if (suppress_hover) c.hovered = null;
        const list_first = c.scene.items.items.len;
        var row_clip: usize = undefined;
        const regions_before = c.layer.regions.items.len;
        var rows_end: usize = list_first;
        var paint_rect = r;
        {
            defer if (suppress_hover) {
                c.hovered = saved_hover;
            };
            // Direct pointer checks bypass c.hovered. Keep hover actions out
            // of the moving texture until the row under the cursor settles.
            s.suppress_row_hover = suppress_hover;
            defer s.suppress_row_hover = false;
            try w.virtualListViewWithOptions(c, list_id, r, &s.list, s.rows.items.len, row, .{
                .out_rows_end = &rows_end,
                .out_row_clip = &row_clip,
                .out_paint_rect = &paint_rect,
            });
        }
        if (s.sel_lens_start > 0 and rows_end >= s.sel_lens_start) {
            _ = c.refraction.markInkAt(c.scene, s.sel_lens_start, rows_end);
        }
        // The thumb is painted after the virtual rows. Include it in the
        // floating list when the chat owns the scroll surface. The list's
        // own blit still stops at rows_end.
        if (b.ui.gpu.tracks_drawables and rows_end > list_first) c.scene.markThreadList(list_first, c.scene.items.items.len);
        const scroll_changed = s.painted_scroll_y != null and s.painted_scroll_y.? != s.list.scroll_y;
        const scrolling = s.list.isActivelyScrolling();
        const pill_y_active = w.liquid.inFlight(c, b.id("sidebar.sel.y")) or scrub_active;
        const pill_a_active = if ((try c.memory(b.id("sidebar.sel.alpha"))).tween) |tw| tw.active else false;
        const live_list = s.wait_phases.count() != 0 or c.scene.moving_column != null;
        if (suppress_hover and !scrub_active and (scroll_changed or scrolling) and rows_end > list_first and !c.scroll_edge_fade and !folding and !s.renaming and (!live_list or b.ui.gpu.tracks_drawables) and !pill_y_active and !pill_a_active) {
            var row_focused: u64 = 0;
            for (c.layer.regions.items[regions_before..]) |region| {
                const reg = region.hit;
                if (reg.id == list_id) continue;
                if (c.layout.focused != null and reg.id == c.layout.focused.?) row_focused = reg.id;
            }
            var kh = std.hash.Wyhash.init(0x73696465);
            const row_len: usize = s.rows.items.len;
            const col_len: usize = s.collapsed.count();
            const total_h = s.list.totalHeight();
            const active_t = if (f.s.machines.host != null) hash(f.s.machines.conversation.key) else hash(f.store.active_thread);
            kh.update(std.mem.asBytes(&f.s.machines.tree_revision));
            const active_p = hash(f.store.active_project);
            // The filter stamp includes the clock. The scroll cache checks visible labels by band.
            if (!b.ui.gpu.tracks_drawables) {
                kh.update(std.mem.asBytes(&s.revision));
                kh.update(std.mem.asBytes(&s.activity_revision));
                kh.update(std.mem.asBytes(&s.filter_hash));
            }
            kh.update(std.mem.asBytes(&row_len));
            kh.update(std.mem.asBytes(&col_len));
            kh.update(std.mem.asBytes(&total_h));
            kh.update(std.mem.asBytes(&active_t));
            kh.update(std.mem.asBytes(&active_p));
            kh.update(std.mem.asBytes(&s.mode));
            kh.update(std.mem.asBytes(&s.active_run_count));
            kh.update(std.mem.asBytes(&r.w));
            kh.update(std.mem.asBytes(&c.scale));
            kh.update(std.mem.asBytes(&c.palette.dark));
            kh.update(std.mem.asBytes(&c.palette.preset));
            kh.update(std.mem.asBytes(&c.palette.glass_level));
            kh.update(std.mem.asBytes(&row_focused));
            const scale_f64: f64 = @max(1.0, @as(f64, c.scale));
            const scroll_px: i32 = @intFromFloat(@round(s.list.scroll_y * scale_f64));
            c.attachScrollBlit(list_first, rows_end, paint_rect, scroll_px, kh.final(), true);
            if (c.scene.scroll_blit) |*sb| if (sb.first == list_first) {
                sb.live = b.ui.gpu.tracks_drawables;
                sb.sidebar = b.ui.gpu.tracks_drawables;
                sb.row_clip = row_clip;
            };
        }
        s.painted_scroll_y = s.list.scroll_y;
    }
}

fn themeButton(f: *b.Frame, slot: b.R) !void {
    const c = f.c;
    const key = w.childId(b.id("side.utility"), 3);
    const v = try c.control(key, slot, true);
    {
        const press = try w.ButtonPress.begin(c, key, v);
        defer press.apply(c, slot);
        press.trackPointer(c, slot);
        try b.ui.glass.paintHoverLiquidButton(
            c,
            slot,
            w.ControlMetrics.radius(slot.h),
            .subtle,
            v.hovered,
            v.pressed,
            v.focused,
            false,
            false,
            press.hover,
            press.lean(c, slot),
            std.math.clamp(press.amount, 0, 1),
            press.light,
        );
        try c.icon(if (c.palette.dark) .sun else .moon, rect(slot.x + (slot.w - 15.5) / 2, slot.y + (slot.h - 15.5) / 2, 15.5, 15.5), if (v.hovered or v.pressed) c.palette.text else c.palette.icon_muted);
    }
    if (v.hovered) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.5) try w.tooltip(c, slot, f.s.tr("Change theme", "切换主题")) else c.scheduleWake(0.5 - elapsed);
    }
    if (v.clicked)
        try f.emit(.{ .toggle_theme_dark = .{ .x = slot.x + slot.w / 2, .y = slot.y + slot.h / 2 } });
    if (c.contextClick(key) != null) f.s.side.presets_open = true;
    const preset = try w.contextMenu(c, b.id("presets"), slot, &.{
        "FireFly",
        "Nebula Glass",
        "Graphite",
        "Velvet Eclipse",
        "Glacier Violet",
        "Wonder Horizon",
        "Aurora Slate",
    }, @backingInt(c.palette.preset), &f.s.side.presets_open);
    if (preset.changed) try f.emit(.{ .switch_theme_preset = @fromBackingInt(@intCast(preset.index)) });
}

fn utilityIconButton(c: *b.C, key: u64, slot: b.R, icon: w.IconId, active: bool, tip: []const u8) !w.Interaction {
    const v = try c.control(key, slot, true);
    {
        const press = try w.ButtonPress.begin(c, key, v);
        defer press.apply(c, slot);
        press.trackPointer(c, slot);
        try b.ui.glass.paintHoverLiquidButton(
            c,
            slot,
            w.ControlMetrics.radius(slot.h),
            if (active) .accent_subtle else .subtle,
            v.hovered,
            v.pressed,
            v.focused,
            false,
            active,
            press.hover,
            press.lean(c, slot),
            std.math.clamp(press.amount, 0, 1),
            press.light,
        );
        const fg = if (active) b.ui.glass.buttonInk(c.palette, .subtle, false) else if (v.hovered or v.pressed) c.palette.text else c.palette.icon_muted;
        try c.icon(icon, rect(slot.x + (slot.w - 15.5) / 2, slot.y + (slot.h - 15.5) / 2, 15.5, 15.5), fg);
    }
    if (v.hovered and !v.focused and tip.len > 0) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.5) try w.tooltip(c, slot, tip) else c.scheduleWake(0.5 - elapsed);
    }
    return v;
}

fn paintRailWell(c: *b.C, r: b.R) !void {
    const p = c.palette;
    try c.border(r, 11, b.ui.theme.surfaceFor(p, .rail), p.border_subtle, 1 / c.scale);
}

fn paintRail(f: *b.Frame, area: b.R) !void {
    const c = f.c;
    const s = f.s;
    const top = area.y + 7;
    const well_x = area.x + (area.w - 40) / 2;
    const btn_x = area.x + (area.w - 32) / 2;

    const icons = [_]w.IconId{ .plus, .message_square, .layers, .terminal, .git_fork, .folder, .sparkles, .bot };
    const keys = [_]u64{ b.id("new.thread"), b.id("sidebar.toggle"), b.id("side.board"), b.id("rail.cli"), b.id("side.dag"), w.childId(b.id("side.utility"), 1), w.childId(b.id("side.utility"), 2), b.id("side.bot") };
    const tips = [_][]const u8{ if (s.surface.usesSessions()) s.tr("New terminal", "新建终端") else s.tr("New session", "新建会话"), s.tr("Show sidebar", "展开侧栏"), s.tr("Task Board", "任务看板"), s.tr("Terminal", "终端"), s.tr("DAG Studio", "DAG 编排"), s.tr("File explorer", "文件浏览器"), s.tr("Subagents", "子智能体"), s.tr("Bots", "Bot 助手") };
    const well_h = 9 + 33 * b.num(icons.len);
    try paintRailWell(c, rect(well_x, top, 40, well_h));
    for (icons, keys, tips, 0..) |icon, key, tip, i| {
        const y = top + 5 + 33 * b.num(i);
        const slot = rect(btn_x, y, 32, 32);
        const active = switch (i) {
            1 => s.mode == .chat and !s.bot_active and !s.surface.usesSessions(),
            2 => s.mode == .board,
            3 => s.mode == .chat and s.surface.usesSessions(),
            4 => s.mode == .dag,
            5 => s.file_explorer_open,
            6 => s.subagent_drawer.open,
            7 => s.bot_active,
            else => false,
        };
        if ((try utilityIconButton(c, key, slot, icon, active, tip)).clicked) switch (i) {
            0 => if (s.surface.usesSessions()) try b.cli_stage.newSession(f) else if (f.s.machines.host != null) try f.emit(.{ .machine = .new_current }) else try f.emit(.{ .new_thread = f.store.active_project }),
            1 => {
                if (s.mode != .chat) try f.emit(.{ .switch_studio_mode = .chat });
                if (s.surface.usesSessions()) try f.emit(.{ .set_surface = .desktop });
                s.side.mode = .expanded;
                s.side.expand_in_compact = true;
                s.side.rail_flyout_project = null;
                c.requestFrame();
            },
            2 => try f.emit(.{ .switch_studio_mode = if (active) .chat else .board }),
            3 => try f.emit(.{ .set_surface = if (active) .desktop else .cli }),
            4 => try f.emit(.{ .switch_studio_mode = if (active) .chat else .dag }),
            5 => try f.emit(.toggle_file_explorer),
            7 => {
                if (s.surface.usesSessions()) try f.emit(.{ .set_surface = .desktop });
                if (s.bots.state.bots.len == 0) try f.emit(.{ .bot_panel = .create }) else {
                    s.side.companions_closed = false;
                    show(s);
                    c.requestFrame();
                }
            },
            else => {
                const next = !s.subagent_drawer.open;
                s.subagent_drawer.setOpen(next);
                try f.emit(.{ .set_subagents_pane = next });
                c.requestFrame();
            },
        };
    }
    const foot = area.bottom() - 114;
    try c.divider(rect(area.x + 12, top + well_h + 6, @max(0, area.w - 24), 1));
    try threadList(f, rect(area.x + 4, top + well_h + 12, @max(0, area.w - 8), @max(0, foot - top - well_h - 16)));
    try c.divider(rect(area.x + 12, foot, @max(0, area.w - 24), 1));
    try paintRailWell(c, rect(well_x, foot + 5, 40, 104));
    if ((try utilityIconButton(c, w.childId(b.id("side.utility"), 0), rect(btn_x, foot + 8, 32, 32), .search, s.palette_open, s.tr("Command palette (Ctrl+K)", "命令面板 (Ctrl+K)"))).clicked) try f.emit(.open_command_palette);
    try themeButton(f, rect(btn_x, foot + 41, 32, 32));
    if ((try utilityIconButton(c, b.id("side.settings"), rect(btn_x, foot + 74, 32, 32), .settings, s.settings_open, s.tr("Settings (Ctrl+,)", "设置 (Ctrl+,)"))).clicked) try f.emit(.open_settings);
}

fn scopeTriggerLabel(f: *b.Frame) ![]const u8 {
    const s = &f.s.side;
    const projects = f.snap.Projects orelse &.{};
    const selected_count = s.project_filter_ids.count();
    if (selected_count == 0) {
        return f.s.tr("All projects", "全部项目");
    }
    if (selected_count == 1) {
        for (projects) |pr| if (s.project_filter_ids.contains(hash(pr.ID))) return b.fallback(pr.Name, pr.Path);
    }
    return std.fmt.allocPrint(f.c.temp(), "{d} {s}", .{ selected_count, f.s.tr("projects", "个项目") });
}

fn paintScopeAndFilterBar(f: *b.Frame, area: b.R, start_y: f32) !f32 {
    const c = f.c;
    const s = &f.s.side;
    const projects = f.snap.Projects orelse &.{};
    var active_projects: usize = 0;
    var live_count: usize = s.runs.count();
    if (groupByDevice(f)) {
        f.computers = try b.machines.choices(c.temp(), f.s.machines);
        for (f.computers) |dev| {
            for (dev.projects) |project| {
                if (!project.Archived) active_projects += 1;
            }
            for (dev.threads) |thread| {
                if (!thread.Archived and thread.ActiveRunID.len != 0) live_count += 1;
            }
        }
    }
    for (projects) |pr| if (!pr.Archived) {
        active_projects += 1;
    };
    var y = start_y + 4;

    // Shared searchable project scope strip (h=30, capsule, frosted liquid glass) + matching 30×30 Add project button (8 DIP gap)
    if (active_projects > 0 or f.s.surface == .desktop) {
        const trigger_r = rect(area.x + 10, y, @max(0, area.w - 58), 30);
        s.scope_anchor = trigger_r;
        const hit = try c.control(b.id("side.scope.open"), trigger_r, true);
        const filtered = s.project_filter_ids.count() > 0;
        {
            const press = try w.ButtonPress.begin(c, b.id("side.scope.open"), hit);
            defer press.apply(c, trigger_r);
            press.trackPointer(c, trigger_r);
            try b.ui.glass.paintHoverLiquidButton(
                c,
                trigger_r,
                w.ControlMetrics.radius(trigger_r.h),
                if (filtered) .accent_subtle else .subtle,
                hit.hovered,
                hit.pressed,
                hit.focused,
                false,
                filtered or s.scope_open,
                press.hover,
                press.lean(c, trigger_r),
                std.math.clamp(press.amount, 0, 1),
                press.light,
            );
            try c.icon(.folder, rect(trigger_r.x + 10, trigger_r.y + (trigger_r.h - 14) / 2, 14, 14), if (filtered) b.ui.glass.buttonInk(c.palette, .subtle, false) else c.palette.text_subtle);
            const count_str = try std.fmt.allocPrint(c.temp(), "{d}", .{active_projects});
            var cnt_ref = try c.text.layoutLinesReadOnly(c.temp(), count_str, .{ .px = 11.5 * c.scale, .weight = .regular, .tnum = true }, 0, .none, false);
            defer cnt_ref.deinit();
            const cnt_line = cnt_ref.get();
            const cnt_w = @ceil(cnt_line.metrics.width / c.scale);
            const chev_x = trigger_r.right() - 10 - 12.5;
            const cnt_x = chev_x - 5 - cnt_w;
            if (f.s.machines.pending() != null) try c.box(rect(trigger_r.x + 20, trigger_r.y + 16, 6, 6), 3, c.palette.accent);
            const lbl = try scopeTriggerLabel(f);
            try c.labelWeight(rect(trigger_r.x + 30, trigger_r.y, @max(0, cnt_x - trigger_r.x - 34), trigger_r.h), lbl, 13, .medium, if (filtered or hit.hovered or s.scope_open) c.palette.text else c.palette.text_muted, false);
            try cnt_line.emitGlyphs(c.scene, cnt_x * c.scale, (trigger_r.y + trigger_r.h / 2) * c.scale - cnt_line.line_height / 2, b.ui.theme.withAlpha(c.palette.text_subtle, 0.78));
            try c.icon(.chevrons_up_down, rect(chev_x, trigger_r.y + (trigger_r.h - 12.5) / 2, 12.5, 12.5), c.palette.text_subtle);
        }
        if (hit.clicked) {
            s.scope_open = !s.scope_open;
            if (s.scope_open) {
                try s.scope_search.setText("");
                s.scope_scroll = 0;
                if (f.s.surface == .desktop) try f.emit(.{ .machine = .discover });
            }
            c.requestFrame();
        }

        const add_r = rect(area.right() - 40, y, 30, 30);
        const add_hit = try c.control(b.id("side.add_project"), add_r, true);
        {
            const add_press = try w.ButtonPress.begin(c, b.id("side.add_project"), add_hit);
            defer add_press.apply(c, add_r);
            add_press.trackPointer(c, add_r);
            try b.ui.glass.paintHoverLiquidButton(
                c,
                add_r,
                w.ControlMetrics.radius(add_r.h),
                .subtle,
                add_hit.hovered,
                add_hit.pressed,
                add_hit.focused,
                false,
                false,
                add_press.hover,
                add_press.lean(c, add_r),
                std.math.clamp(add_press.amount, 0, 1),
                add_press.light,
            );
            try c.icon(.folder_plus, rect(add_r.x + (add_r.w - 15) / 2, add_r.y + (add_r.h - 15) / 2, 15, 15), if (add_hit.hovered or add_hit.pressed) c.palette.text else c.palette.icon_muted);
        }
        if (add_hit.hovered) {
            const elapsed = c.now - c.hover_since;
            if (elapsed >= 0.5) try w.tooltip(c, add_r, f.s.tr("Add project", "添加项目")) else c.scheduleWake(0.5 - elapsed);
        }
        if (add_hit.clicked) try f.emit(.open_project_picker);
        y += 34;
    }

    // In CLI/Terminal session surfaces, "In progress · N" and "Terminals · M" share
    // a single unified header row rendered below instead of stacking two rows.
    if (f.s.surface.usesSessions()) return y;

    // Desktop chat mode: render "In progress · N" & borderless "Running only" toggle aligned with sidebar axis
    const bar = rect(area.x + 10, y, @max(0, area.w - 20), 24);
    const count_lbl = try std.fmt.allocPrint(c.temp(), "{s} · {d}", .{ f.s.tr("In progress", "进行中"), live_count });
    const toggle_x = try runningOnlyToggle(f, bar.right(), bar.y, bar.w * 0.56);
    var cnt_x = bar.x + 10;
    if (live_count > 0) {
        try c.box(rect(cnt_x, bar.y + 9, 6, 6), 3, c.palette.marker);
        cnt_x += 12;
    }
    try c.labelWeight(
        rect(cnt_x, bar.y, @max(0, toggle_x - cnt_x - 6), bar.h),
        count_lbl,
        11.5,
        .medium,
        if (live_count > 0) c.palette.text else b.ui.theme.withAlpha(c.palette.text_subtle, 0.84),
        false,
    );
    y += 28;
    return y;
}

/// Frosted liquid glass "Running only" toggle (h=24, r=6) that ends at `right`. Returns its left edge.
fn runningOnlyToggle(f: *b.Frame, right: f32, y: f32, max_w: f32) !f32 {
    const c = f.c;
    const s = &f.s.side;
    const toggle_lbl = f.s.tr("Running only", "仅看运行中");
    const tw = @min(max_w, 20 + @ceil(try b.textWidth(c, toggle_lbl, 11.5, .medium)));
    const toggle_r = rect(right - tw, y, tw, 24);
    const hit = try c.control(b.id("side.running_only"), toggle_r, true);
    {
        const press = try w.ButtonPress.begin(c, b.id("side.running_only"), hit);
        defer press.apply(c, toggle_r);
        press.trackPointer(c, toggle_r);
        try b.ui.glass.paintHoverLiquidButton(
            c,
            toggle_r,
            w.ControlMetrics.radius(toggle_r.h),
            if (s.running_only) .accent_subtle else .subtle,
            hit.hovered,
            hit.pressed,
            hit.focused,
            false,
            s.running_only,
            press.hover,
            press.lean(c, toggle_r),
            std.math.clamp(press.amount, 0, 1),
            press.light,
        );
        const toggle_ink = if (s.running_only) b.ui.glass.buttonInk(c.palette, .subtle, false) else if (hit.hovered or hit.pressed) c.palette.text else c.palette.text_muted;
        try c.labelWeight(toggle_r.inset(.symmetric(10, 0)), toggle_lbl, 11.5, .medium, toggle_ink, true);
    }
    if (hit.clicked) {
        s.running_only = !s.running_only;
        s.filter_hash = null;
        c.requestFrame();
    }
    return toggle_r.x;
}

/// True when the sidebar of the current surface takes no width.
pub fn isHidden(s: *const b.WorkbenchState) bool {
    return switch (s.surface.chrome().sidebar_slot) {
        .shared => s.side.mode == .hidden,
        .terminal => !s.side.terminal_open,
    };
}

/// Opens the sidebar of the current surface. The terminal surface leaves the shared state as it is.
pub fn show(s: *b.WorkbenchState) void {
    switch (s.surface.chrome().sidebar_slot) {
        .shared => {
            s.side.mode = .expanded;
            s.side.expand_in_compact = true;
            s.side.rail_flyout_project = null;
        },
        .terminal => s.side.terminal_open = true,
    }
}

/// Sidebar of the terminal surface: absent until opened, fixed width, no rail and no resize grip.
fn paintTerminalSide(f: *b.Frame, r: b.R) !f32 {
    const c = f.c;
    const open = f.s.side.terminal_open;
    const full_w = @min(terminal_side_w, @max(0, r.w - 220));
    const target_w: f32 = if (open) full_w else 0;
    const width = @max(0, try c.tween(
        b.id("sidebar.term.w"),
        target_w,
        if (open) 0.260 else 0.175,
        if (open) .workspaceOpen else .softEase,
    ));
    if (width < 1) return 0;
    const area = rect(r.x, r.y, width, r.h);
    const t = if (full_w > 1) std.math.clamp(width / full_w, 0.0, 1.0) else 1.0;
    const first_glass = c.scene.items.items.len;
    const first_glass_clip = c.scene.clips.items.len;
    try b.ui.glass.paintIslandGlass(c, area, 14, .sidebar);
    if (t < 0.995) {
        c.scene.applyPoseAndOpacity(first_glass, first_glass_clip, 0, 0, 1, 1, 0, 0, std.math.clamp(t * 1.35, 0.0, 1.0));
    }
    const clip = c.layer.clip;
    c.layer.clip = clip.intersect(area);
    defer c.layer.clip = clip;
    try c.scene.pushClip(c.pixels(area.inset(.all(1))), 13 * c.scale);
    defer c.scene.popClip() catch unreachable;
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    const reg_start = c.layer.regions.items.len;
    try paintShelf(f, rect(area.x, area.y, @max(width, full_w), area.h));
    if (t < 0.995) {
        const content_t = std.math.clamp((t - 0.18) / 0.82, 0.0, 1.0);
        const dx = -12.0 * (1.0 - content_t) * c.scale;
        c.scene.applyPoseAndOpacity(first_item, first_clip, dx, 0, 1, 1, 0, 0, content_t);
        if (!open) c.layer.regions.shrinkRetainingCapacity(reg_start);
    }
    return width;
}
const terminal_side_w: f32 = 264;

pub fn paint(f: *b.Frame, r: b.R) !f32 {
    const s = &f.s.side;
    s.preview_rows = .{ .revision = f.store.dirty_sidebar };
    if (f.s.surface.chrome().sidebar_slot == .terminal) return paintTerminalSide(f, r);
    const c = f.c;
    if (c.layout.focus_trap == null) for (c.events.items) |e| {
        if (e.input != .key) continue;
        if (f.s.surface.usesSessions() and e.input.key.mods.primary() and @backingInt(e.input.key.code) == 'N') {
            try b.cli_stage.newSession(f);
        } else if (!f.s.surface.usesSessions() and e.input.key.mods.primary() and @backingInt(e.input.key.code) == 'F') {
            s.showSearch();
        } else if (e.target == b.id("side.search") and e.input.key.code == .escape) {
            try s.search.setText("");
            s.search_open = false;
        }
    };
    if (s.focus_search and c.layout.focus_trap == null) {
        s.focus_search = false;
        c.layout.focused = b.id("side.search");
        s.search.selectAll();
    }
    const rail_w: f32 = 48;
    const min_side_w: f32 = 216;
    const default_side_w: f32 = 264;
    const chat = f.s.surface == .desktop and f.s.mode == .chat;
    const split = f.s.machines.host == null and f.s.workspace_open and !f.s.workspace_bottom;
    const dock_limit = r.w - 10 - (if (split) b.min_split_width else b.min_conversation_width);
    const compact = if (chat) dock_limit < min_side_w else r.w < 590 or (split and r.w - s.width < 490);
    const limit = if (!chat) r.w - 220 else if (compact) @min(300, r.w - 100) else dock_limit;
    const max_side_w: f32 = @max(min_side_w, @min(380, limit));
    const snap_threshold: f32 = 148;
    const expand_drag_min: f32 = 108;

    s.compact = compact;
    if (!compact) s.expand_in_compact = false;
    const was_rail = s.railVisible();

    const grip = b.id("side.resize");
    var grip_released = false;
    var grip_clicked = false;
    var double_clicked = false;
    var direct_resize = false;
    for (c.events.items) |e| if (e.target == grip) {
        switch (e.input) {
            .down => |pt| {
                if (c.now - s.last_grip_click <= 0.35) {
                    double_clicked = true;
                    s.last_grip_click = -10;
                    s.drag_active = false;
                    s.mode = .expanded;
                    s.expand_in_compact = true;
                    s.width = default_side_w;
                    s.rail_flyout_project = null;
                    c.requestFrame();
                } else {
                    s.last_grip_click = c.now;
                    s.drag_active = false;
                    s.drag_start_collapsed = was_rail;
                    s.drag_start_x = pt.x;
                    s.drag_raw_w = if (was_rail) rail_w else std.math.clamp(s.width, min_side_w, max_side_w);
                }
            },
            .move => |pt| if (e.dragging and !double_clicked) {
                if (!s.drag_active and @abs(pt.x - s.drag_start_x) < 3.0) continue;
                s.drag_active = true;
                direct_resize = true;
                s.last_grip_click = -10;
                s.drag_raw_w = pt.x - r.x;
                const live_w = std.math.clamp(s.drag_raw_w, rail_w, max_side_w);
                if (live_w >= min_side_w) s.width = live_w;
                c.requestFrame();
            },
            .up => {
                grip_released = true;
                grip_clicked = e.clicked;
            },
            .key => |k| switch (k.code) {
                .left => {
                    if (!was_rail) {
                        const next = s.width - 16;
                        if (next < min_side_w) {
                            s.mode = .rail;
                            s.rail_flyout_project = null;
                        } else {
                            s.width = next;
                        }
                        c.requestFrame();
                    }
                },
                .right => {
                    if (was_rail) {
                        s.mode = .expanded;
                        s.expand_in_compact = true;
                        s.rail_flyout_project = null;
                    } else {
                        s.width = @min(s.width + 16, max_side_w);
                    }
                    c.requestFrame();
                },
                .enter, .space => {
                    if (was_rail) {
                        s.mode = .expanded;
                        s.expand_in_compact = true;
                        s.rail_flyout_project = null;
                        c.requestFrame();
                    }
                },
                else => {},
            },
            else => {},
        }
    };
    if (s.drag_active and (grip_released or c.pressed != grip)) {
        const live_w = std.math.clamp(s.drag_raw_w, rail_w, max_side_w);
        if (!s.drag_start_collapsed) {
            if (live_w < snap_threshold) {
                s.mode = .rail;
                s.rail_flyout_project = null;
                direct_resize = false;
            } else {
                s.mode = .expanded;
                s.width = @max(live_w, min_side_w);
                direct_resize = true;
            }
        } else {
            if (live_w >= expand_drag_min) {
                s.mode = .expanded;
                s.expand_in_compact = true;
                s.rail_flyout_project = null;
                if (live_w >= min_side_w) {
                    s.width = live_w;
                    direct_resize = true;
                } else {
                    direct_resize = false;
                }
            } else {
                s.mode = .rail;
                direct_resize = false;
            }
        }
        s.drag_active = false;
        c.requestFrame();
    } else if (grip_clicked and !double_clicked and was_rail) {
        // Single-clicking the splitter grabber pill while collapsed in rail mode
        // immediately restores the expanded sidebar.
        s.last_grip_click = -10;
        s.mode = .expanded;
        s.expand_in_compact = true;
        s.rail_flyout_project = null;
        c.requestFrame();
    }

    const rail = s.railVisible();
    if (rail or s.mode == .hidden) s.scope_open = false;
    const expanded_w = @min(@max(min_side_w, s.width), max_side_w);
    const expanded = !rail and s.mode != .hidden;
    const live_drag_w: f32 = if (!s.drag_start_collapsed)
        (if (s.drag_raw_w < snap_threshold) std.math.clamp(s.drag_raw_w, rail_w, snap_threshold) else std.math.clamp(s.drag_raw_w, min_side_w, max_side_w))
    else
        std.math.clamp(s.drag_raw_w, rail_w, max_side_w);
    const target_w: f32 = if (s.mode == .hidden) 0 else if (s.drag_active) live_drag_w else if (rail) rail_w else expanded_w;
    const width_id = b.id("sidebar.w");
    if (s.drag_active or direct_resize or (c.pressed == grip and expanded)) (try c.memory(width_id)).tween = b.core.motion.Tween.init(target_w, target_w, 0, .softEase);
    const width = std.math.clamp(try c.tween(
        width_id,
        target_w,
        if (expanded) 0.260 else 0.175,
        if (expanded) .workspaceOpen else .softEase,
    ), 0, max_side_w);
    if (width < 1) return 0;
    const area = rect(r.x, r.y, width, r.h);
    const floating = chat and compact and width > rail_w;
    if (floating) try c.pushOverlay(null, false);
    defer if (floating) c.popOverlay();
    if (floating) {
        const escape = for (c.events.items) |e| {
            if (e.input == .key and e.input.key.code == .escape and c.layout.focus_trap == null) break true;
        } else false;
        if (try b.paintDrawer(c, b.id("side.scrim"), r, area) or escape) {
            s.expand_in_compact = false;
            s.scope_open = false;
            s.search_open = false;
            try s.search.setText("");
            c.requestFrame();
        }
    } else try b.ui.glass.paintIslandGlass(c, area, 14, .sidebar);

    // Keep the 10px resize splitter interactive in BOTH expanded and collapsed rail modes
    // so dragging right (>= 108px) or clicking/double-clicking always restores the sidebar,
    // and render the centered vertical floating grabber pill matching MyGo 1:1.
    if (s.mode != .hidden) {
        const gutter = rect(area.right(), r.y, 10, r.h);
        try c.region(grip, gutter, true, .resize_horizontal);
        const grip_hov = c.hovered == grip;
        const grip_foc = c.layout.focused == grip and c.focus_visible;
        const in_snap = s.drag_active and ((!s.drag_start_collapsed and width < snap_threshold) or (s.drag_start_collapsed and width >= expand_drag_min));
        const pill_w: f32 = if (in_snap) 3.5 else 3.0;
        const raw_pill_h: f32 = if (in_snap) 68.0 else if (s.drag_active) 58.0 else 44.0;
        const pill_h = @min(raw_pill_h, @max(@as(f32, 0), gutter.h - 24));
        const pill_col = if (in_snap)
            c.palette.accent
        else if (s.drag_active)
            c.palette.accent_fill
        else if (grip_foc)
            b.ui.theme.withAlpha(c.palette.accent_fill, 0.85)
        else if (grip_hov)
            b.ui.theme.withAlpha(c.palette.border_strong, 0.85)
        else
            b.ui.theme.withAlpha(c.palette.border_strong, if (rail) 0.65 else 0.48);
        if ((grip_hov or grip_foc or s.drag_active) and pill_h > 0) {
            try c.box(rect(gutter.x + (gutter.w - pill_w) / 2, gutter.y + (gutter.h - pill_h) / 2, pill_w, pill_h), pill_w / 2, pill_col);
        }
    }
    const clip = c.layer.clip;
    c.layer.clip = clip.intersect(area);
    defer c.layer.clip = clip;
    try c.scene.pushClip(c.pixels(area.inset(.all(1))), 13 * c.scale);
    defer c.scene.popClip() catch unreachable;

    const content_t = std.math.clamp((width - 88.0) / @max(1.0, expanded_w - 88.0), 0.0, 1.0);
    const content_alpha: f32 = @floatCast(b.core.motion.Easing.sample(.easeOut, content_t));
    const rail_alpha = std.math.clamp((108.0 - width) / 56.0, 0.0, 1.0);
    const settled_collapsed = rail and width <= rail_w + 0.5;
    const settled_expanded = expanded and width >= expanded_w - 1.5;

    if (settled_collapsed) {
        try paintRail(f, rect(area.x, area.y, rail_w, area.h));
    } else if (settled_expanded) {
        s.rail_flyout_project = null;
        try paintShelf(f, area);
    } else {
        // Smooth glide cross-fade without muddy double-vision or layout reflow.
        if (content_alpha > 0.01) {
            const first_item = c.scene.items.items.len;
            const first_clip = c.scene.clips.items.len;
            const reg_start = c.layer.regions.items.len;
            try paintShelf(f, rect(area.x, area.y, @max(width, expanded_w), area.h));
            const dx = -12.0 * (1.0 - content_alpha) * c.scale;
            c.scene.applyPoseAndOpacity(first_item, first_clip, dx, 0, 1, 1, 0, 0, content_alpha);
            if (!expanded) c.layer.regions.shrinkRetainingCapacity(reg_start);
        }
        if (rail_alpha > 0.01) {
            const first_item = c.scene.items.items.len;
            const first_clip = c.scene.clips.items.len;
            const reg_start = c.layer.regions.items.len;
            try paintRail(f, rect(area.x, area.y, rail_w, area.h));
            const rdx = -4.0 * (1.0 - rail_alpha) * c.scale;
            c.scene.applyPoseAndOpacity(first_item, first_clip, rdx, 0, 1, 1, 0, 0, rail_alpha);
            if (expanded) c.layer.regions.shrinkRetainingCapacity(reg_start);
        }
        if (expanded) s.rail_flyout_project = null;
    }

    if (rail and s.rail_flyout_project != null) try paintRailFlyout(f, area);
    const extra_h = b.machines.requestHeight(f);
    _ = try w.popover(c, b.id("side.scope.pop"), s.scope_anchor, .{ .w = 248, .h = @min(c.viewport.h - 28, 264 + extra_h) }, &s.scope_open, scopePopoverContent);
    try dag_tree.paintContextMenu(f, &s.dag_tree);
    try subagent_tree.paintContextMenu(f, &s.subagent_tree);

    if (s.threads.get(s.target)) |i| {
        const t = f.snap.Threads.?[i];
        const proj = if (s.projects.get(hash(t.ProjectID))) |pi| f.snap.Projects.?[pi] else b.p.Project{};
        const is_filtered = s.project_filter_ids.count() == 1 and s.project_filter_ids.contains(hash(t.ProjectID));
        const br = if (b.same(t.ID, f.thread.ID)) f.branchHead().name else b.fallback(t.Branch, proj.Branch);
        const wt = b.fallback(t.Worktree, proj.Path);
        const copy_sub = [_]w.RichMenuItem{
            .{ .label = f.s.tr("Copy branch name", "复制分支名"), .icon = .git_branch, .enabled = br.len > 0 },
            .{ .label = f.s.tr("Copy worktree path", "复制工作目录路径"), .icon = .folder_open, .enabled = wt.len > 0 },
            .{ .label = f.s.tr("Copy session ID", "复制会话 ID"), .icon = .copy, .enabled = t.ID.len > 0 },
        };
        const menu_items = [_]w.RichMenuItem{
            .{ .label = f.s.tr("Rename", "重命名"), .icon = .pencil },
            .{ .label = f.s.tr("Generate Title", "生成标题"), .icon = .sparkles },
            .{ .label = f.s.tr("Branch session", "创建分支会话"), .icon = .git_fork },
            .{ .label = if (t.Archived) f.s.tr("Unarchive", "取消归档") else f.s.tr("Archive", "归档"), .icon = .archive },
            .{ .label = if (is_filtered) f.s.tr("Clear project filter", "取消项目筛选") else f.s.tr("Filter by project", "仅看此项目"), .icon = .list_filter, .separator_before = true },
            .{ .label = f.s.tr("Open project settings", "项目设置"), .icon = .settings },
            .{ .label = f.s.tr("Copy", "复制"), .icon = .copy, .children = &copy_sub },
            .{ .label = f.s.tr("Delete", "删除"), .icon = .trash_2, .danger = true, .separator_before = true },
        };
        const choice = try w.richContextMenuWithSub(c, b.id("thread.menu"), s.anchor, &menu_items, &s.menu, .{ .min_width = 192 });
        if (choice.changed) {
            if (choice.sub_index) |sub_idx| {
                if (choice.index == 6) switch (sub_idx) {
                    0 => if (br.len > 0) try f.emit(.{ .copy_text = br }),
                    1 => if (wt.len > 0) try f.emit(.{ .copy_text = wt }),
                    2 => if (t.ID.len > 0) try f.emit(.{ .copy_text = t.ID }),
                    else => {},
                };
            } else switch (choice.index) {
                0 => {
                    try s.rename.setText(t.Title);
                    s.rename.selectAll();
                    s.renaming = true;
                },
                1 => try f.emit(.{ .generate_thread_title = t.ID }),
                2 => try f.sessionAction(t, 0),
                3 => if (t.Archived) {
                    try f.emit(.{ .unarchive_thread = .{ .ThreadID = t.ID } });
                } else if (s.confirm_archive_from_menu) {
                    s.archive_confirm_open = true;
                } else {
                    try f.emit(.{ .archive_thread = .{ .ThreadID = t.ID } });
                },
                4 => {
                    const pk = hash(t.ProjectID);
                    if (is_filtered) {
                        s.project_filter_ids.clearRetainingCapacity();
                        try f.emit(.{ .filter_by_project = "" });
                    } else {
                        s.project_filter_ids.clearRetainingCapacity();
                        try s.project_filter_ids.put(f.s.allocator, pk, {});
                        try f.emit(.{ .filter_by_project = t.ProjectID });
                    }
                    s.filter_hash = null;
                    c.requestFrame();
                },
                5 => try f.emit(.{ .open_project_settings = t.ProjectID }),
                7 => s.delete_confirm_open = true,
                else => {},
            }
        }
        _ = try w.popover(c, b.id("rename.pop"), s.anchor, .{ .w = 260, .h = 88 }, &s.renaming, renameContent);
        const arch_w = @min(@as(f32, 412), @max(260, c.viewport.w - 24));
        const arch_r = rect(c.viewport.x + (c.viewport.w - arch_w) / 2, c.viewport.y + (c.viewport.h - 164) / 2, arch_w, 164);
        _ = try w.glassModal(c, c.viewport, arch_r, .{
            .id = b.id("archive.confirm.modal"),
            .open = &s.archive_confirm_open,
            .radius = 14,
            .dialog_material = true,
            .content = archiveConfirmContent,
        });
        const del_w = @min(@as(f32, 424), @max(280, c.viewport.w - 24));
        const del_r = rect(c.viewport.x + (c.viewport.w - del_w) / 2, c.viewport.y + (c.viewport.h - 166) / 2, del_w, 166);
        _ = try w.glassModal(c, c.viewport, del_r, .{
            .id = b.id("delete.confirm.modal"),
            .open = &s.delete_confirm_open,
            .radius = 14,
            .dialog_material = true,
            .content = deleteConfirmContent,
        });
    } else {
        s.menu = false;
        s.renaming = false;
        s.archive_confirm_open = false;
        s.delete_confirm_open = false;
    }
    return if (floating) rail_w else width;
}

fn paintShelf(f: *b.Frame, area: b.R) !void {
    const c = f.c;
    const s = &f.s.side;
    const chrome = f.s.surface.chrome();
    const term = chrome.sidebar_slot == .terminal;
    const width = area.w;
    var y = area.y + 10;

    const nav_first = c.scene.items.items.len;
    // Right controls: Back / Forward history (when history > 1) + Sidebar collapse toggle (uniform 28×28 circles)
    var right_edge = area.right() - 10;
    const toggle = rect(right_edge - 28, y + 3, 28, 28);
    // The terminal sidebar opens in the same frame as the title bar "Show sidebar" click, so its
    // collapse button needs its own id: a shared id would read that click as a collapse.
    if ((try utilityIconButton(c, if (term) b.id("side.collapse") else b.id("sidebar.toggle"), toggle, .panel_left_close, false, f.s.tr("Collapse sidebar", "收起侧栏"))).clicked) {
        if (term) s.terminal_open = false else s.mode = .rail;
        c.requestFrame();
    }
    right_edge = toggle.x - 4;
    if (chrome.thread_list and s.nav_history.items.len > 1 and width >= 220) {
        const fwd_r = rect(right_edge - 28, y + 3, 28, 28);
        if ((try w.iconButton(c, b.id("side.nav.forward"), fwd_r, .arrow_right, .{ .disabled = !s.canGoForward(), .tooltip = f.s.tr("Forward", "前进") })).clicked and s.canGoForward()) {
            s.nav_index += 1;
            const dest = s.nav_history.items[s.nav_index];
            s.nav_suppress_record = true;
            try f.emit(.nav_forward);
            try f.emit(.{ .select_thread = .{ .project = try c.temp().dupe(u8, dest.project), .thread = try c.temp().dupe(u8, dest.thread) } });
        }
        const back_r = rect(fwd_r.x - 32, y + 3, 28, 28);
        if ((try w.iconButton(c, b.id("side.nav.back"), back_r, .arrow_left, .{ .disabled = !s.canGoBack(), .tooltip = f.s.tr("Back", "后退") })).clicked and s.canGoBack()) {
            s.nav_index -= 1;
            const dest = s.nav_history.items[s.nav_index];
            s.nav_suppress_record = true;
            try f.emit(.nav_back);
            try f.emit(.{ .select_thread = .{ .project = try c.temp().dupe(u8, dest.project), .thread = try c.temp().dupe(u8, dest.thread) } });
        }
        right_edge = back_r.x - 4;
    }

    const new = rect(area.x + 10, y, @max(0, right_edge - area.x - 14), 34);
    const shortcut_lbl = if (term) (if (@import("builtin").os.tag == .macos) "⇧⌘N" else "Ctrl+Shift+N") else if (@import("builtin").os.tag == .macos) "⌘N" else "Ctrl+N";
    // App chords need Shift in the terminal surface, because a plain Ctrl chord goes to the shell.
    const shortcut_w: f32 = if (term) (if (@import("builtin").os.tag == .macos) 38 else 78) else if (@import("builtin").os.tag == .macos) 28 else 46;
    const show_shortcut = new.w >= (if (term) @as(f32, 175) else 145);
    if (try flatRow(f, b.id("new.thread"), new, if (f.s.surface.usesSessions()) .plus else .square_pen, if (f.s.surface.usesSessions()) f.s.tr("New terminal", "新建终端") else f.s.tr("New session", "新建会话"), false, if (show_shortcut) shortcut_w + 6 else 4)) {
        if (term) {
            // The terminal surface has no launchpad: the row starts a shell at once.
            try f.emit(.{ .cli_spawn = .{ .agent = "shell", .prompt = "", .project_id = f.s.surface.spawnProject(f.launch_project.ID) } });
        } else if (f.s.surface.usesSessions()) try b.cli_stage.newSession(f) else if (f.s.machines.host != null) try f.emit(.{ .machine = .new_current }) else try f.emit(.{ .new_thread = f.store.active_project });
    }
    if (show_shortcut) try c.labelStyled(rect(new.right() - shortcut_w - 7, new.y, shortcut_w, 34), shortcut_lbl, .{
        .px = 10.5,
        .mono = true,
        .align_x = .right,
        .color = b.ui.theme.withAlpha(c.palette.text_subtle, 0.68),
    });
    y += 36;
    if (!f.s.surface.usesSessions() and (s.search_open or s.search.text().len != 0)) {
        const search_id = b.id("side.search");
        const focused = c.layout.focused == search_id;
        const field = rect(area.x + 10, y, width - 20, 32);
        const hovered = c.hovered == search_id or field.contains(c.pointer);
        const has_text = s.search.text().len > 0;
        const clear_id = b.id("side.search.clear");
        const drop_d: f32 = 30;
        const pill_r = rect(field.x, field.y, @max(56, field.w - (drop_d + 6)), field.h);
        try b.ui.glass.paintSearchPill(c, pill_r, hovered, focused);
        try c.icon(.search, rect(pill_r.x + 11, pill_r.y + (pill_r.h - 14) / 2, 14, 14), if (focused) c.palette.accent else c.palette.icon_muted);
        _ = try w.textInput(c, search_id, rect(pill_r.x + 28, pill_r.y, @max(0, pill_r.w - 36), pill_r.h), &s.search, .{ .borderless = true, .placeholder = f.s.tr("Search threads", "搜索会话") });
        const clear_slot = rect(field.right() - drop_d, field.y + (field.h - drop_d) * 0.5, drop_d, drop_d);
        if (try w.searchClearAt(c, clear_id, pill_r.right(), clear_slot, true, null, true)) {
            if (has_text) {
                try s.search.setText("");
            } else {
                s.search_open = false;
            }
            c.requestFrame();
        }
        y += 38;
    }
    if (chrome.studio_nav) y = try modeNav(f, area, y);
    if (f.s.surface == .desktop) y = try companionSection(f, area, y);
    if (!term) y = try paintScopeAndFilterBar(f, area, y);
    if (b.ui.gpu.tracks_drawables and chrome.studio_nav) c.scene.markNavigation(nav_first);
    if (f.s.surface.usesSessions()) {
        const hdr = rect(area.x + 10, y, area.w - 20, 28);
        const counts = countCliSessions(f.s.cli_tabs);
        var rx = hdr.right();
        if ((try w.iconButton(c, b.id("cli.side.settings"), rect(rx - 26, hdr.y + 1, 26, 26), .sliders_horizontal, .{ .tooltip = f.s.tr("CLI terminal settings", "终端设置"), .icon_size = 13 })).clicked) {
            try f.emit(.open_terminal_settings);
        }
        rx -= 28;
        if ((try w.iconButton(c, b.id("cli.side.shell"), rect(rx - 26, hdr.y + 1, 26, 26), .plus, .{ .tooltip = f.s.tr("Quick local shell", "快速打开本地 Shell"), .icon_size = 13.5 })).clicked) {
            try f.emit(.{ .cli_spawn = .{ .agent = "shell", .prompt = "", .project_id = f.s.surface.spawnProject(f.launch_project.ID) } });
        }
        rx -= 30;
        // Unified single row: running agents ("进行中 · N") + plain terminal sessions ("终端会话 · M").
        const agent_lbl = try std.fmt.allocPrint(c.temp(), "{s} · {d}", .{ f.s.tr("In progress", "进行中"), counts.running_agents });
        const term_lbl = try std.fmt.allocPrint(c.temp(), "{s} · {d}", .{ f.s.tr("Terminals", "终端会话"), counts.plain_shells });
        const has_agent_dot = counts.running_agents > 0;
        const agent_tw = @ceil(try b.textWidth(c, agent_lbl, 11.5, .medium));
        const max_left = @max(0, rx - hdr.x);
        const agent_pad_l: f32 = if (!term) 5 else 2;
        const agent_pad_r: f32 = if (!term) 6 else 2;
        const agent_w = @min(max_left, agent_pad_l + (if (has_agent_dot) @as(f32, 11) else 0) + agent_tw + agent_pad_r);
        const agent_r = rect(hdr.x, hdr.y + 2, agent_w, 24);
        var agent_hovered = false;
        if (!term) {
            const ahit = try c.control(b.id("side.running_only"), agent_r, true);
            agent_hovered = ahit.hovered;
            {
                const press = try w.ButtonPress.begin(c, b.id("side.running_only"), ahit);
                defer press.apply(c, agent_r);
                press.trackPointer(c, agent_r);
                try b.ui.glass.paintHoverLiquidButton(
                    c,
                    agent_r,
                    w.ControlMetrics.radius(agent_r.h),
                    if (s.running_only) .accent_subtle else .subtle,
                    ahit.hovered,
                    ahit.pressed,
                    ahit.focused,
                    false,
                    s.running_only,
                    press.hover,
                    press.lean(c, agent_r),
                    std.math.clamp(press.amount, 0, 1),
                    press.light,
                );
            }
            if (ahit.hovered and !ahit.focused) {
                const elapsed = c.now - c.hover_since;
                if (elapsed >= 0.45) try w.tooltip(c, agent_r, if (s.running_only) f.s.tr("Show all sessions", "显示全部会话") else f.s.tr("Running agents only", "仅看进行中的 Agent")) else c.scheduleWake(0.45 - elapsed);
            }
            if (ahit.clicked) {
                s.running_only = !s.running_only;
                s.filter_hash = null;
                c.requestFrame();
            }
        }
        var ax = agent_r.x + agent_pad_l;
        if (has_agent_dot and agent_r.w >= 16) {
            try c.box(rect(ax, agent_r.y + 9, 6, 6), 3, c.palette.marker);
            ax += 11;
        }
        const agent_ink = if (!term and s.running_only)
            b.ui.glass.buttonInk(c.palette, .subtle, false)
        else if (agent_hovered or counts.running_agents > 0)
            c.palette.text
        else
            b.ui.theme.withAlpha(c.palette.text_subtle, 0.84);
        try c.labelWeight(rect(ax, agent_r.y, @max(0, agent_r.right() - ax - agent_pad_r + 1), agent_r.h), agent_lbl, 11.5, .medium, agent_ink, false);

        const term_x = agent_r.right() + 6;
        if (rx > term_x + 24) {
            const term_r = rect(term_x, hdr.y + 2, rx - term_x, 24);
            var term_hovered = false;
            if (!term and s.running_only) {
                const thit = try c.control(b.id("cli.side.show_all"), term_r, true);
                term_hovered = thit.hovered;
                if (thit.hovered) try c.box(term_r, term_r.h * 0.5, c.palette.sidebar_row_hover);
                if (thit.clicked) {
                    s.running_only = false;
                    s.filter_hash = null;
                    c.requestFrame();
                }
            }
            var tx = term_r.x + (if (!term and s.running_only) @as(f32, 4) else 0);
            if (counts.live_shells > 0 and term_r.right() - tx >= 16) {
                const dot_alpha: f32 = if (!term and s.running_only and !term_hovered) 0.45 else 1.0;
                try c.box(rect(tx, term_r.y + 9, 6, 6), 3, b.ui.theme.withAlpha(c.palette.success, dot_alpha));
                tx += 10;
            }
            const term_ink = if (!term and s.running_only and !term_hovered)
                b.ui.theme.withAlpha(c.palette.text_subtle, 0.56)
            else if (counts.live_shells > 0 or term_hovered)
                c.palette.text_muted
            else
                b.ui.theme.withAlpha(c.palette.text_subtle, 0.84);
            try c.labelWeight(rect(tx, term_r.y, @max(0, term_r.right() - tx), term_r.h), term_lbl, 11.5, .medium, term_ink, false);
        }
        y += 28;
    }
    const dock_y = area.bottom() - 44;
    try threadList(f, rect(area.x + 3, y, width - 6, @max(0, dock_y - y)));

    // Bottom utility footer: uniform 32px full-capsule frosted Liquid Glass Settings button + four 32×32 circular icon buttons
    try c.divider(rect(area.x, dock_y, width, 1));
    const settings_lbl = f.s.tr("Settings", "设置");
    const settings_tw = try b.textWidth(c, settings_lbl, 13, .medium);
    // The terminal surface keeps only the theme button: no command palette, workspace or subagents.
    const utility = !term;
    const right_group_w: f32 = if (utility) 4 * 32 + 3 * 2 else 32; // 134px or 32px
    const settings_max_w = @max(36, width - 20 - right_group_w - 6);
    const settings_pad_x: f32 = 12;
    const settings_icon: f32 = 14.5;
    const settings_gap: f32 = 6;
    const settings_w = @min(settings_max_w, @ceil(settings_tw) + settings_icon + settings_gap + settings_pad_x * 2);
    const settings_r = rect(area.x + 10, dock_y + 6, settings_w, 32);
    const sv = try c.control(b.id("side.settings"), settings_r, true);
    {
        const press = try w.ButtonPress.begin(c, b.id("side.settings"), sv);
        defer press.apply(c, settings_r);
        press.trackPointer(c, settings_r);
        try b.ui.glass.paintHoverLiquidButton(
            c,
            settings_r,
            w.ControlMetrics.radius(settings_r.h),
            if (f.s.settings_open) .accent_subtle else .subtle,
            sv.hovered,
            sv.pressed,
            sv.focused,
            false,
            f.s.settings_open,
            press.hover,
            press.lean(c, settings_r),
            std.math.clamp(press.amount, 0, 1),
            press.light,
        );
        const icon_ink = if (f.s.settings_open) b.ui.glass.buttonInk(c.palette, .subtle, false) else if (sv.hovered or sv.pressed) c.palette.text else c.palette.icon_muted;
        const label_ink = if (f.s.settings_open or sv.hovered or sv.pressed) c.palette.text else c.palette.text_muted;
        const inner = settings_r.inset(.symmetric(@min(settings_pad_x, settings_r.w * 0.25), 0));
        if (inner.w < settings_icon + settings_gap + 10) {
            try c.icon(.settings, rect(settings_r.x + (settings_r.w - settings_icon) / 2, settings_r.y + (settings_r.h - settings_icon) / 2, settings_icon, settings_icon), icon_ink);
        } else {
            const avail_tw = @max(0, inner.w - settings_icon - settings_gap);
            const tw = @min(avail_tw, settings_tw);
            const content_w = settings_icon + settings_gap + tw;
            const start_x = inner.x + @max(0, (inner.w - content_w) * 0.5);
            try c.icon(.settings, rect(start_x, settings_r.y + (settings_r.h - settings_icon) / 2, settings_icon, settings_icon), icon_ink);
            try c.labelWeight(rect(start_x + settings_icon + settings_gap, settings_r.y, @min(avail_tw, tw + 1), settings_r.h), settings_lbl, 13, .medium, label_ink, false);
        }
    }
    if (sv.hovered and !sv.focused) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.5) try w.tooltip(c, settings_r, f.s.tr("Settings (Ctrl+,)", "设置 (Ctrl+,)")) else c.scheduleWake(0.5 - elapsed);
    }
    if (sv.clicked) try f.emit(.open_settings);

    const icons = [_]w.IconId{ .search, .folder, .sparkles };
    const tips = [_][]const u8{ f.s.tr("Command palette (Ctrl+K)", "命令面板 (Ctrl+K)"), f.s.tr("File explorer", "文件浏览器"), f.s.tr("Subagents", "子智能体") };
    const util_start_x = area.right() - 10 - right_group_w;
    if (utility) for (icons, 0..) |icon, i| {
        const slot = rect(util_start_x + 34 * b.num(i), dock_y + 6, 32, 32);
        const id = w.childId(b.id("side.utility"), i);
        const active = (i == 0 and f.s.palette_open) or (i == 1 and f.s.file_explorer_open) or (i == 2 and f.s.subagent_drawer.open);
        const v = try utilityIconButton(c, id, slot, icon, active, tips[i]);
        if (v.clicked) switch (i) {
            0 => try f.emit(.open_command_palette),
            1 => try f.emit(.toggle_file_explorer),
            else => {
                const next = !f.s.subagent_drawer.open;
                f.s.subagent_drawer.setOpen(next);
                try f.emit(.{ .set_subagents_pane = next });
                c.requestFrame();
            },
        };
    };
    try themeButton(f, rect(util_start_x + @as(f32, if (utility) 34 * 3 else 0), dock_y + 6, 32, 32));
}

test "sidebar preview budget keeps the pointer target and running rows ahead of idle rows" {
    var rows = PreviewRows{};
    for (0..b.Store.preview_capacity + 4) |i| rows.add(i, false, false);
    rows.add(20, false, true);
    rows.add(21, true, false);
    rows.add(22, false, true);
    try std.testing.expectEqual(b.Store.preview_capacity, rows.len);
    try std.testing.expectEqualSlices(usize, &.{ 21, 20, 22, 0, 1 }, rows.indices[0..5]);
}

test "sidebar hover actions stay out of scrolling rows and return at rest" {
    const a = std.testing.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    var store = try b.Store.init(a, "sidebar-test");
    defer store.deinit();
    var f = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{
        .Threads = &.{.{ .ID = "t", .Title = "Thread", .ProjectID = "p" }},
    } };
    try c.beginFrame(320, 200, 1, 10);
    c.pointer = .{ .x = 24, .y = 24 };
    for ([_]bool{ true, false }) |scrolling| {
        state.side.suppress_row_hover = scrolling;
        const first = c.layer.regions.items.len;
        try paintRowContent(c, &f, .{ .kind = .{ .thread = 0 } }, rect(0, 0, 300, 42));
        try std.testing.expectEqual(@as(usize, @intFromBool(!scrolling)), state.side.preview_rows.len);
        for ([_][]const u8{ "archive_btn", "more_btn" }) |action| {
            const id = b.keyId(hash("t"), action);
            const visible = for (c.layer.regions.items[first..]) |reg| {
                if (reg.hit.id == id) break true;
            } else false;
            try std.testing.expectEqual(!scrolling, visible);
        }
    }
}

test "sidebar activity phases gate wakes and report live duration" {
    const a = std.testing.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    var store = try b.Store.init(a, "sidebar-test");
    defer store.deinit();
    try store.select("p", "t");
    store.connected = true;
    var f = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{} };
    try c.beginFrame(240, 200, 1, 10);
    var run = b.p.Run{ .ID = "r", .ThreadID = "t", .State = "needs_reconcile", .StartedAt = "1970-01-01T00:01:00Z" };
    try std.testing.expectEqualStrings("Needs confirmation", waitBadge(&f, run));
    try std.testing.expect(!b.isAnimatingRun(&f, run));
    run.State = "running";
    f.snap.Approvals = &.{.{ .RunID = "r", .ThreadID = "t", .State = "pending" }};
    try std.testing.expectEqualStrings("Awaiting approval", waitBadge(&f, run));
    try std.testing.expect(!b.isAnimatingRun(&f, run));
    f.snap.Approvals = &.{.{ .RunID = "r", .ThreadID = "t", .State = "pending", .Method = "item/tool/requestUserInput" }};
    try std.testing.expectEqualStrings("Awaiting answer", waitBadge(&f, run));
    state.language = .zh_CN;
    try std.testing.expectEqualStrings("等待回答", waitBadge(&f, run));
    try std.testing.expect(!b.isAnimatingRun(&f, run));
    f.snap.Approvals = &.{
        .{ .RunID = "r", .ThreadID = "t", .Method = "item/tool/requestUserInput", .Summary = "{\"isBlocking\":false}" },
        .{ .RunID = "other", .ThreadID = "t", .Method = "item/tool/requestUserInput" },
        .{ .RunID = "r", .ThreadID = "t", .Method = "item/tool/requestUserInput", .Decision = "answered" },
        .{ .RunID = "r", .ThreadID = "other", .Method = "item/tool/requestUserInput" },
    };
    try std.testing.expectEqualStrings("", waitBadge(&f, run));
    try std.testing.expect(b.isAnimatingRun(&f, run));
    f.snap.Approvals = &.{.{ .RunID = "r", .ThreadID = "t", .Method = "item/commandExecution/requestApproval" }};
    try std.testing.expectEqualStrings("等待审批", waitBadge(&f, run));
    state.language = .en;
    f.snap.Approvals = null;
    store.timeline = &.{.{ .RunID = "r", .Kind = "tool", .Title = "wait_agent", .Status = "inProgress" }};
    try std.testing.expectEqualStrings("Waiting", waitBadge(&f, run));
    try std.testing.expect(!b.isAnimatingRun(&f, run));
    store.timeline = &.{};
    try std.testing.expectEqual(@as(f64, 0), c.next_wake_at);
    try std.testing.expect(b.isAnimatingRun(&f, run));
    state.now_unix = 185;
    try std.testing.expectEqualStrings("2m 05s", try elapsedLabel(&f, run));
    state.now_unix = 660;
    try std.testing.expectEqualStrings("10m 00s", try elapsedLabel(&f, run));
    state.now_unix = 3660;
    try std.testing.expectEqualStrings("1h 00m 00s", try elapsedLabel(&f, run));
    state.language = .zh_CN;
    try std.testing.expectEqualStrings("1 小时 00 分 00 秒", try elapsedLabel(&f, run));
    state.now_unix = 660;
    try std.testing.expectEqualStrings("10 分 00 秒", try elapsedLabel(&f, run));
    state.language = .en;
    state.timeline.list.motion = .wheel;
    try paintMiniArcSpinner(&f, 50, 50, 6);
    try std.testing.expect(c.needsFrame());
    try std.testing.expectEqual(@as(f64, 0), c.next_wake_at);
    const dot = c.scene.items.items[c.scene.moving_column.?.first].i.rect;
    try c.beginFrame(240, 200, 1, 10 + 1.0 / 120.0);
    try paintMiniArcSpinner(&f, 50, 50, 6);
    try std.testing.expectEqual(dot, c.scene.items.items[c.scene.moving_column.?.first].i.rect);
    c.scheduler.window_focused = false;
    try c.beginFrame(240, 200, 1, 10.1);
    try paintMiniArcSpinner(&f, 50, 50, 6);
    try std.testing.expect(!std.meta.eql(dot, c.scene.items.items[c.scene.moving_column.?.first].i.rect));
    try std.testing.expect(c.needsFrame());
    c.scheduler.window_visible = false;
    try c.beginFrame(240, 200, 1, 10.2);
    try paintMiniArcSpinner(&f, 50, 50, 6);
    try std.testing.expect(!c.needsFrame());
    try std.testing.expectEqual(@as(f64, 0), c.next_wake_at);
}

test "sidebar project collapse and overflow expand animate smoothly and settle to idle" {
    const a = std.testing.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    c.scheduler.reduce_motion = false;
    c.scheduler.window_visible = true;
    c.scheduler.window_focused = true;
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    var store = try b.Store.init(a, "sidebar-anim-test");
    defer store.deinit();
    try store.select("p1", "t0");

    const proj_list = [_]b.p.Project{
        .{ .ID = "p1", .Name = "Kephal", .Path = "/kephal" },
        .{ .ID = "p2", .Name = "Other", .Path = "/other" },
    };
    const thread_list = [_]b.p.Thread{
        .{ .ID = "t0", .ProjectID = "p1", .Title = "Thread 0" },
        .{ .ID = "t1", .ProjectID = "p1", .Title = "Thread 1" },
        .{ .ID = "t2", .ProjectID = "p1", .Title = "Thread 2" },
        .{ .ID = "t3", .ProjectID = "p1", .Title = "Thread 3" },
        .{ .ID = "t4", .ProjectID = "p1", .Title = "Thread 4" },
        .{ .ID = "t5", .ProjectID = "p1", .Title = "Thread 5" },
        .{ .ID = "t6", .ProjectID = "p1", .Title = "Thread 6" },
        .{ .ID = "o0", .ProjectID = "p2", .Title = "Other 0" },
    };
    const snap = b.p.Snapshot{ .Projects = &proj_list, .Threads = &thread_list };
    const area = rect(0, 0, 260, 600);
    const p1_key = hash("p1");

    const H = struct {
        fn tick(ctx: *b.C, st: *b.WorkbenchState, st_store: *b.Store, sn: b.p.Snapshot, r: b.R, now: f64) !void {
            var frame = b.Frame{ .c = ctx, .s = st, .store = st_store, .snap = sn };
            ctx.user_data = &frame;
            defer ctx.user_data = null;
            try ctx.beginFrame(260, 600, 1, now);
            try prepare(&frame);
            try threadList(&frame, r);
        }
        fn overflowHeight(st: *const b.WorkbenchState, pkey: u64) f64 {
            var sum: f64 = 0;
            for (st.side.rows.items, 0..) |entry, idx| {
                if (entry.project_key == pkey and entry.in_overflow) sum += st.side.list.rowHeight(idx);
            }
            return sum;
        }
        fn projectChildrenHeight(st: *const b.WorkbenchState, pkey: u64) f64 {
            var sum: f64 = 0;
            for (st.side.rows.items, 0..) |entry, idx| {
                if (entry.project_key == pkey) sum += st.side.list.rowHeight(idx);
            }
            return sum;
        }
    };

    // Initial steady frame: 5 visible threads + overflow toggle = 5*38 + 28 = 218.
    try H.tick(c, &state, &store, snap, area, 1.0);
    try std.testing.expectEqual(@as(f64, 218), H.projectChildrenHeight(&state, p1_key));
    try std.testing.expectEqual(@as(f64, 0), H.overflowHeight(&state, p1_key));

    // 1. Expand overflow ("Show 2 more"): height sweeps smoothly 0 -> 76.
    {
        var frame = b.Frame{ .c = c, .s = &state, .store = &store, .snap = snap };
        try state.side.expanded_projects.put(a, p1_key, {});
        try startFold(&frame, &state.side.overflow_folds, p1_key, true);
        state.side.filter_hash = null;
    }
    try H.tick(c, &state, &store, snap, area, 1.08);
    const mid_ov = H.overflowHeight(&state, p1_key);
    try std.testing.expect(mid_ov > 1.0 and mid_ov < 75.0);
    try std.testing.expect(c.needsFrame());
    try H.tick(c, &state, &store, snap, area, 1.40);
    try std.testing.expectEqual(@as(f64, 76), H.overflowHeight(&state, p1_key));
    try std.testing.expectEqual(@as(usize, 0), state.side.overflow_folds.count());

    // 2. Collapse overflow ("Show less"): height sweeps smoothly 76 -> 0 and drops rows on settle.
    {
        var frame = b.Frame{ .c = c, .s = &state, .store = &store, .snap = snap };
        _ = state.side.expanded_projects.remove(p1_key);
        try startFold(&frame, &state.side.overflow_folds, p1_key, false);
        state.side.filter_hash = null;
    }
    try H.tick(c, &state, &store, snap, area, 1.48);
    const mid_ov_close = H.overflowHeight(&state, p1_key);
    try std.testing.expect(mid_ov_close > 1.0 and mid_ov_close < 75.0);
    try H.tick(c, &state, &store, snap, area, 1.80);
    try std.testing.expectEqual(@as(f64, 0), H.overflowHeight(&state, p1_key));
    try std.testing.expectEqual(@as(usize, 0), state.side.overflow_folds.count());

    // 3. Collapse project folder: children sweep smoothly 218 -> 0 and are removed on settle.
    {
        var frame = b.Frame{ .c = c, .s = &state, .store = &store, .snap = snap };
        try state.side.collapsed.put(a, p1_key, {});
        try startFold(&frame, &state.side.project_folds, p1_key, false);
        state.side.filter_hash = null;
    }
    try H.tick(c, &state, &store, snap, area, 1.88);
    const mid_proj_close = H.projectChildrenHeight(&state, p1_key);
    try std.testing.expect(mid_proj_close > 1.0 and mid_proj_close < 217.0);
    try H.tick(c, &state, &store, snap, area, 2.20);
    try std.testing.expectEqual(@as(f64, 0), H.projectChildrenHeight(&state, p1_key));
    try std.testing.expectEqual(@as(usize, 0), state.side.project_folds.count());

    // 4. Expand project folder and reverse mid-flight, then expand to full height cleanly.
    {
        var frame = b.Frame{ .c = c, .s = &state, .store = &store, .snap = snap };
        _ = state.side.collapsed.remove(p1_key);
        try startFold(&frame, &state.side.project_folds, p1_key, true);
        state.side.filter_hash = null;
    }
    try H.tick(c, &state, &store, snap, area, 2.28);
    const mid_proj_open = H.projectChildrenHeight(&state, p1_key);
    try std.testing.expect(mid_proj_open > 1.0 and mid_proj_open < 217.0);
    // Reverse mid-flight back to closed: stays monotonic from current progress without jumping to 218.
    {
        var frame = b.Frame{ .c = c, .s = &state, .store = &store, .snap = snap };
        try state.side.collapsed.put(a, p1_key, {});
        try startFold(&frame, &state.side.project_folds, p1_key, false);
        state.side.filter_hash = null;
    }
    try H.tick(c, &state, &store, snap, area, 2.31);
    const mid_proj_rev = H.projectChildrenHeight(&state, p1_key);
    try std.testing.expect(mid_proj_rev < mid_proj_open);
    try H.tick(c, &state, &store, snap, area, 2.55);
    try std.testing.expectEqual(@as(f64, 0), H.projectChildrenHeight(&state, p1_key));
    try std.testing.expectEqual(@as(usize, 0), state.side.project_folds.count());
    // Expand again to full height and settle.
    {
        var frame = b.Frame{ .c = c, .s = &state, .store = &store, .snap = snap };
        _ = state.side.collapsed.remove(p1_key);
        try startFold(&frame, &state.side.project_folds, p1_key, true);
        state.side.filter_hash = null;
    }
    try H.tick(c, &state, &store, snap, area, 2.90);
    try std.testing.expectEqual(@as(f64, 218), H.projectChildrenHeight(&state, p1_key));
    try std.testing.expectEqual(@as(usize, 0), state.side.project_folds.count());

    // 5. Reduced motion snaps immediately without keeping active fold tweens.
    c.scheduler.reduce_motion = true;
    {
        var frame = b.Frame{ .c = c, .s = &state, .store = &store, .snap = snap };
        try state.side.collapsed.put(a, p1_key, {});
        try startFold(&frame, &state.side.project_folds, p1_key, false);
        state.side.filter_hash = null;
    }
    try std.testing.expectEqual(@as(usize, 0), state.side.project_folds.count());
    try H.tick(c, &state, &store, snap, area, 3.00);
    try std.testing.expectEqual(@as(f64, 0), H.projectChildrenHeight(&state, p1_key));
}

test "sidebar grouping follows network switches independently of discovery and saved peers" {
    const t = std.testing;
    const c = try b.C.init(t.allocator, null);
    defer c.deinit();
    var store = try b.Store.init(t.allocator, "device-switch");
    defer store.deinit();
    var state = try b.WorkbenchState.init(t.allocator);
    defer state.deinit();
    const snap = b.p.Snapshot{
        .Projects = &.{.{ .ID = "local", .Name = "Local" }},
        .Threads = &.{.{ .ID = "one", .ProjectID = "local", .Title = "Chat" }},
    };
    const saved = b.p.Tailnet.Peer{ .mode = .lan, .peer_id = "a", .node_id = "desk", .outgoing = true };
    const modes = [_]b.p.Tailnet.Mode{ .lan, .system, .embedded };
    for (modes, 0..) |mode, i| {
        for ([_]bool{ true, false }, 0..) |enabled, j| {
            try c.beginFrame(320, 720, 1, b.num(2 * i + j + 1));
            var f = b.Frame{ .c = c, .s = &state, .store = &store, .snap = snap };
            state.machines.status.networks = &.{.{ .mode = mode, .enabled = enabled }};
            state.machines.status.peers = if (enabled) &.{} else &.{saved};
            // A collapsed device must never hide projects in the ungrouped list.
            state.side.machines.local_closed = true;
            try prepare(&f);
            try rebuild(&f);
            const rows = state.side.rows.items;
            if (enabled) {
                try t.expectEqual(1, rows.len);
                try t.expect(rows[0].kind == .device and rows[0].computer == null);
            } else {
                try t.expectEqual(0, f.computers.len);
                try t.expectEqual(2, rows.len);
                try t.expect(rows[0].kind == .project and rows[1].kind == .thread);
            }
            _ = try c.finishFrame(false);
        }
    }
}

test "sidebar keeps this computer first across discovery, collapse and remote selection" {
    const t = std.testing;
    const c = try b.C.init(t.allocator, null);
    defer c.deinit();
    var store = try b.Store.init(t.allocator, "device-order");
    defer store.deinit();
    var state = try b.WorkbenchState.init(t.allocator);
    defer state.deinit();
    const snap = b.p.Snapshot{ .Projects = &.{.{ .ID = "p", .Name = "Local" }} };
    const desk = b.p.Tailnet.Peer{ .mode = .lan, .peer_id = "a", .node_id = "desk", .name = "Desk", .outgoing = true };
    state.machines.status.networks = &.{.{ .mode = .lan, .enabled = true }};
    state.machines.status.peers = &.{desk};
    for ([_]bool{ false, true, false }, 0..) |closed, i| {
        try c.beginFrame(320, 720, 1, b.num(i + 1));
        var f = b.Frame{ .c = c, .s = &state, .store = &store, .snap = snap };
        state.side.machines.local_closed = closed;
        if (i == 1) {
            state.machines.status.peers = &.{ desk, .{ .mode = .lan, .peer_id = "b", .node_id = "laptop", .outgoing = true } };
            state.machines.tree_revision += 1;
        }
        if (i == 2) state.machines.host = desk;
        try prepare(&f);
        try rebuild(&f);
        const rows = state.side.rows.items;
        try t.expect(rows[0].kind == .device and rows[0].computer == null);
        if (!closed) try t.expect(rows[1].kind == .project and rows[1].computer == null);
        const first_remote: usize = if (closed) 1 else 2;
        try t.expectEqual(first_remote + state.machines.status.peers.len, rows.len);
        for (rows[first_remote..], 0..) |entry, idx| {
            try t.expect(entry.kind == .device and entry.computer == idx);
        }
        _ = try c.finishFrame(false);
    }
}

test "sidebar orders project threads by LastActiveAt descending so newly active historical sessions move to top" {
    const a = std.testing.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "side-sort");
    defer store.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();

    const projects = [_]b.p.Project{.{ .ID = "p1", .Name = "shark-cmdb", .Path = "/tmp/shark-cmdb" }};
    var threads = [_]b.p.Thread{
        .{ .ID = "t-5h", .ProjectID = "p1", .Title = "5小时前", .LastActiveAt = "2026-12-14T03:00:00Z" },
        .{ .ID = "t-16m", .ProjectID = "p1", .Title = "16分钟前", .LastActiveAt = "2026-12-14T08:00:00Z" },
        .{ .ID = "t-45m", .ProjectID = "p1", .Title = "45分钟前", .LastActiveAt = "2026-12-14T15:30:00+08:00" }, // 07:30Z
    };
    const snap = b.p.Snapshot{ .Projects = &projects, .Threads = &threads };
    try c.beginFrame(320, 720, 1, 1.0);
    var frame = b.Frame{ .c = c, .s = &state, .store = &store, .snap = snap };
    try prepare(&frame);
    try rebuild(&frame);
    _ = try c.finishFrame(false);

    try std.testing.expectEqual(@as(usize, 4), state.side.rows.items.len);
    try std.testing.expect(state.side.rows.items[0].kind == .project);
    try std.testing.expectEqualStrings("t-16m", threads[state.side.rows.items[1].kind.thread].ID);
    try std.testing.expectEqualStrings("t-45m", threads[state.side.rows.items[2].kind.thread].ID);
    try std.testing.expectEqualStrings("t-5h", threads[state.side.rows.items[3].kind.thread].ID);

    // Sending a new message in t-5h bumps its LastActiveAt -> immediately promoted to top!
    threads[0].LastActiveAt = "2026-12-14T08:20:00Z";
    store.dirty_sidebar += 1;
    try c.beginFrame(320, 720, 1, 2.0);
    var frame2 = b.Frame{ .c = c, .s = &state, .store = &store, .snap = snap };
    try prepare(&frame2);
    try rebuild(&frame2);
    _ = try c.finishFrame(false);

    try std.testing.expectEqualStrings("t-5h", threads[state.side.rows.items[1].kind.thread].ID);
    try std.testing.expectEqualStrings("t-16m", threads[state.side.rows.items[2].kind.thread].ID);
    try std.testing.expectEqualStrings("t-45m", threads[state.side.rows.items[3].kind.thread].ID);
}

test "terminal sidebar measures the first shell and added tabs before selection" {
    const t = std.testing;
    const c = try b.C.init(t.allocator, null);
    defer c.deinit();
    var state = try b.WorkbenchState.init(t.allocator);
    defer state.deinit();
    var store = try b.Store.init(t.allocator, "terminal-sidebar");
    defer store.deinit();
    var frame = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{} };
    c.user_data = &frame;
    defer c.user_data = null;
    const tabs = [_]b.CliTab{
        .{ .block_id = "first", .live = true },
        .{ .block_id = "second", .live = true },
    };
    for ([_]b.Surface{ .terminal, .cli }) |surface| {
        state.surface = surface;
        for ([_]usize{ 1, 2, 1 }) |count| {
            state.cli_tabs = tabs[0..count];
            state.active_cli_block = tabs[count - 1].block_id;
            try c.beginFrame(260, 200, 1, c.now + 0.016);
            try threadList(&frame, rect(0, 0, 260, 200));
            _ = try c.finishFrame(false);
            try t.expectEqual(count, state.cli_tab_list.itemCount());
            try t.expectEqual(@as(?usize, count - 1), state.side.cli_glide_row_index);
            try t.expect(state.side.cli_glide_painted);
        }
    }
}

test "sidebar CLI session counts separate running agents from plain shells and filter agents only" {
    const t = std.testing;
    const tabs = [_]b.CliTab{
        .{ .block_id = "b1", .agent_kind = "shell", .live = true }, // plain shell
        .{ .block_id = "b2", .agent_kind = "shell", .live_agent = "claude", .live = true }, // shell running claude
        .{ .block_id = "b3", .agent_kind = "codex", .live = true }, // direct codex tab
        .{ .block_id = "b4", .agent_kind = "agy", .live = false, .exited = true }, // exited agent
        .{ .block_id = "b5", .agent_kind = "shell", .live = false, .exited = true }, // exited plain shell
    };
    const counts = countCliSessions(&tabs);
    try t.expectEqual(@as(usize, 2), counts.running_agents);
    try t.expectEqual(@as(usize, 2), counts.plain_shells);
    try t.expectEqual(@as(usize, 1), counts.live_shells);
    try t.expect(!isAgentCliTab(tabs[0]));
    try t.expect(isAgentCliTab(tabs[1]));
    try t.expect(isAgentCliTab(tabs[2]));
}

test "CLI sidebar paints the first shell and newly added tabs on their first frame" {
    const t = std.testing;
    const c = try b.C.init(t.allocator, null);
    defer c.deinit();
    var store = try b.Store.init(t.allocator, "cli-tabs");
    defer store.deinit();
    var state = try b.WorkbenchState.init(t.allocator);
    defer state.deinit();
    state.surface = .cli;
    const tabs = [_]b.CliTab{
        .{ .block_id = "vpty-1", .live = true },
        .{ .block_id = "vpty-2", .live = true },
    };
    for ([_]usize{ 0, 1, 2, 1 }, 0..) |count, i| {
        state.cli_tabs = tabs[0..count];
        state.active_cli_block = if (count == 0) "" else tabs[count - 1].block_id;
        try c.beginFrame(320, 400, 1, @floatFromInt(i + 1));
        var frame = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{} };
        c.user_data = &frame;
        defer c.user_data = null;
        try threadList(&frame, rect(0, 0, 320, 400));
        _ = try c.finishFrame(false);
        try t.expectEqual(count, state.cli_tab_list.itemCount());
        if (count > 0) try t.expectEqual(@as(?usize, count - 1), state.side.cli_glide_row_index);
    }
}

test "sidebar thread list supports press-hold lift, vertical drag scrub commit, cancel outside, and 0 FPS settle" {
    const t = std.testing;
    const a = t.allocator;
    const projects = [_]b.p.Project{.{ .ID = "p1", .Name = "Akivili", .Path = "D:/code/Akivili" }};
    const threads = [_]b.p.Thread{
        .{ .ID = "t1", .ProjectID = "p1", .Title = "排查并优化全局按钮圆角样式", .LastActiveAt = "2026-12-27T08:00:00Z" },
        .{ .ID = "t2", .ProjectID = "p1", .Title = "构建最新版本", .LastActiveAt = "2026-12-27T07:00:00Z" },
        .{ .ID = "t3", .ProjectID = "p1", .Title = "查看问题 80、84、85", .LastActiveAt = "2026-12-27T06:00:00Z" },
    };
    const snap = b.p.Snapshot{ .Projects = &projects, .Threads = &threads };
    const area = rect(0, 0, 1280, 720);

    const H = struct {
        fn tick(c: *b.C, state: *b.WorkbenchState, store: *b.Store, s: b.p.Snapshot, r: b.R, now: f64) ![]const b.WorkbenchAction {
            // The shelf bounds are in DIP. beginFrame expects backing pixels.
            try c.beginFrame(@intFromFloat(r.w * 2), @intFromFloat(r.h * 2), 2, now);
            var frame = b.Frame{ .c = c, .s = state, .store = store, .snap = s };
            c.user_data = &frame;
            defer c.user_data = null;
            try prepare(&frame);
            _ = try paint(&frame, r);
            _ = try c.finishFrame(false);
            return frame.actions.items;
        }
        fn regionOf(c: *b.C, target: u64) ?b.R {
            for (c.layout.regions.items) |reg| {
                if (reg.id == target) return reg.rect;
            }
            return null;
        }
        fn crystalLensCount(c: *b.C) usize {
            var n: usize = 0;
            for (c.scene.items.items) |it| {
                if (it.effect == 1 and it.blur == 0 and it.i.border[2] > 0.5 and it.i.border[3] > 0 and it.i.color[3] == 0) n += 1;
            }
            return n;
        }
    };

    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "side-scrub");
    defer store.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    store.active_project = try a.dupe(u8, "p1");
    store.active_thread = try a.dupe(u8, "t1");

    var now: f64 = 1.0;
    for (0..40) |_| {
        now += 0.016;
        _ = try H.tick(c, &state, &store, snap, area, now);
    }
    try t.expectEqual(@as(u32, 0), c.animationRate());

    const r1 = H.regionOf(c, hash("t1")) orelse return error.MissingRow1;
    const r2 = H.regionOf(c, hash("t2")) orelse return error.MissingRow2;
    const r3 = H.regionOf(c, hash("t3")) orelse return error.MissingRow3;

    // 1. Press & hold on active thread t1 -> immediately lifts crystal glass droplet.
    try c.feed(.{ .down = .{ .x = r1.x + 60, .y = r1.y + r1.h / 2 } });
    now += 0.016;
    _ = try H.tick(c, &state, &store, snap, area, now);
    now += 0.032;
    _ = try H.tick(c, &state, &store, snap, area, now);
    try t.expect(state.side.sel_scrub.held);
    try t.expect(!state.side.sel_scrub.dragging);
    try t.expect(H.crystalLensCount(c) >= 1);

    // 2. Drag down across t2 to t3 -> previews without emitting premature select_thread actions.
    try c.feed(.{ .move = .{ .x = r3.x + 60, .y = r3.y + r3.h / 2 } });
    now += 0.016;
    const mid_actions = try H.tick(c, &state, &store, snap, area, now);
    try t.expect(state.side.sel_scrub.dragging);
    try t.expectEqual(@as(usize, 0), mid_actions.len);
    try t.expect(c.scene.scroll_blit == null);
    try t.expect(H.crystalLensCount(c) >= 1);

    // 3. Release on t3 -> commits select_thread for t3 once.
    try c.feed(.{ .up = .{ .x = r3.x + 60, .y = r3.y + r3.h / 2 } });
    now += 0.016;
    const commit_actions = try H.tick(c, &state, &store, snap, area, now);
    try t.expectEqual(@as(usize, 1), commit_actions.len);
    try t.expectEqualStrings("t3", commit_actions[0].select_thread.thread);
    a.free(store.active_thread);
    store.active_thread = try a.dupe(u8, "t3");

    for (0..80) |_| {
        now += 0.016;
        _ = try H.tick(c, &state, &store, snap, area, now);
    }
    try t.expectEqual(@as(u32, 0), c.animationRate());
    try t.expectEqual(@as(usize, 0), H.crystalLensCount(c));

    // 4. Drag far outside sidebar and release -> cancels with zero emitted actions.
    try c.feed(.{ .down = .{ .x = r3.x + 60, .y = r3.y + r3.h / 2 } });
    now += 0.016;
    _ = try H.tick(c, &state, &store, snap, area, now);
    try c.feed(.{ .move = .{ .x = 460, .y = r1.y + r1.h / 2 } });
    now += 0.016;
    _ = try H.tick(c, &state, &store, snap, area, now);
    try t.expect(state.side.sel_scrub.dragging);
    try c.feed(.{ .up = .{ .x = 460, .y = r1.y + r1.h / 2 } });
    now += 0.016;
    const cancel_actions = try H.tick(c, &state, &store, snap, area, now);
    try t.expectEqual(@as(usize, 0), cancel_actions.len);

    // 5. Normal click on t2 still selects immediately.
    try c.feed(.{ .down = .{ .x = r2.x + 60, .y = r2.y + r2.h / 2 } });
    now += 0.016;
    _ = try H.tick(c, &state, &store, snap, area, now);
    try c.feed(.{ .up = .{ .x = r2.x + 60, .y = r2.y + r2.h / 2 } });
    now += 0.016;
    const click_actions = try H.tick(c, &state, &store, snap, area, now);
    try t.expectEqual(@as(usize, 1), click_actions.len);
    try t.expectEqualStrings("t2", click_actions[0].select_thread.thread);
}
