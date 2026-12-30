//! Git multi-lane topology log, 14 git.action operations, and full GitHub PR/Issue workflow.
//! Selection uses commit or item identity so refreshed snapshots never redirect an action.
const std = @import("std");
const ui = @import("ui");
const core = @import("core");
const protocol = @import("app").protocol;
const diff = @import("files_diff.zig");
const md_preview = @import("markdown_preview.zig");
const ws = @import("mod.zig");
const photos = @import("github_avatars.zig");
const tr = ws.tr;
const Sink = ws.ActionSink;
const w = ui.widgets;
const rect = w.rect;
const Rect = w.Rect;
const C = w.UiContext;
const Point = core.geometry.Vec2;
const List = core.virtual_list.VirtualList;
const Editor = core.editor_core.EditorCore;
const Color = ui.theme.Color;
const num = ui.scene.number;
const str = []const u8;

pub const HubTab = enum { pull_requests, issues, checks };
pub const HubStateFilter = enum { open, closed, merged, all };
pub const PRDetailTab = enum { conversation, checks, files };
pub const PRLink = struct {
    repo: str,
    number: u32,
    tab: PRDetailTab,

    /// Leave comment anchors, diff permalinks and check-run URLs intact for GitHub.
    pub fn parse(url: str) ?PRLink {
        const prefix = "https://github.com/";
        if (!std.ascii.startsWithIgnoreCase(url, prefix) or std.mem.findAny(u8, url, "?#") != null) return null;
        const path = std.mem.trimEnd(u8, url[prefix.len..], "/");
        var parts = std.mem.splitScalar(u8, path, '/');
        const owner = parts.first();
        const name = parts.next() orelse return null;
        for ([_]str{ owner, name }) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return null;
            for (part) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.') return null;
        }
        if (!std.mem.eql(u8, parts.next() orelse return null, "pull")) return null;
        const raw = parts.next() orelse return null;
        for (raw) |ch| if (!std.ascii.isDigit(ch)) return null;
        const number = std.fmt.parseInt(u32, raw, 10) catch return null;
        if (number == 0) return null;
        const tab: PRDetailTab = if (parts.next()) |page| blk: {
            if (parts.next() != null) return null;
            if (std.mem.eql(u8, page, "checks")) break :blk .checks;
            if (std.mem.eql(u8, page, "files")) break :blk .files;
            return null;
        } else .conversation;
        return .{ .repo = path[0 .. owner.len + 1 + name.len], .number = number, .tab = tab };
    }

    pub fn matches(link: PRLink, url: str) bool {
        const other = parse(url) orelse return false;
        return link.number == other.number and std.ascii.eqlIgnoreCase(link.repo, other.repo);
    }
};
pub const ItemKey = struct { kind: HubTab, number: i64 };
pub const HubLoad = struct {
    ticket: u64 = 0,
    status: enum { idle, loading, ready, failed } = .idle,
    started: f64 = 0,
    completed: ?f64 = null,
    filter: HubStateFilter = .all,

    pub fn fresh(self: HubLoad, now: f64, filter: HubStateFilter) bool {
        const end = self.completed orelse return false;
        return self.status == .ready and self.filter == filter and now >= end and now - end < 20;
    }
};

pub const Status = enum {
    open,
    merged,
    draft,
    closed,
    passed,
    failed,
    running,
    pub fn label(s: Status, lang: ws.Language) str {
        return switch (s) {
            .open => tr(lang, "Open", "开放"),
            .merged => tr(lang, "Merged", "已合并"),
            .draft => tr(lang, "Draft", "草稿"),
            .closed => tr(lang, "Closed", "已关闭"),
            .passed => tr(lang, "Passed", "已通过"),
            .failed => tr(lang, "Failed", "失败"),
            .running => tr(lang, "Running", "运行中"),
        };
    }
    pub fn tone(s: Status) w.Tone {
        return switch (s) {
            .open, .passed => .success,
            .draft => .neutral,
            .closed, .failed => .danger,
            .merged => .accent,
            .running => .warning,
        };
    }
};

pub const Comment = struct { author: str, body: str, created_at: str = "" };
pub const RelatedPR = struct {
    Number: i64,
    Title: str,
    Author: str = "",
    Body: str = "",
    HeadRef: str = "",
    BaseRef: str = "",
    Additions: i64 = 0,
    Deletions: i64 = 0,
    ChangedFiles: i64 = 0,
    URL: str,
    State: str,
    IsDraft: bool = false,
    Repository: str = "",
    Local: bool = false,

    fn status(pr: RelatedPR) Status {
        if (std.ascii.eqlIgnoreCase(pr.State, "merged")) return .merged;
        if (std.ascii.eqlIgnoreCase(pr.State, "closed")) return .closed;
        return if (pr.IsDraft) .draft else .open;
    }
};
pub const Item = struct {
    number: i64,
    title: str,
    status: Status,
    author: str = "",
    url: str = "",
    updated_at: str = "",
    // Owned by the list, independent of detail refreshes and their arena.
    list_body: str = "",
    body: str = "",
    comments: []const Comment = &.{},
    related: ?[]const RelatedPR = null,
    loaded_at: ?f64 = null,
    detail_stale: bool = false,
    head_ref: str = "",
    base_ref: str = "",
    additions: i64 = 0,
    deletions: i64 = 0,
    changed_files: i64 = 0,
    comments_count: i64 = 0,
    review_decision: str = "",
    check_summary: str = "",
    is_current_branch: bool = false,
    labels: []const str = &.{},
};

// ============================================================================
// Multi-lane Git Commit Topology Graph (ported from MyGo git_log_graph.go)
// ============================================================================

pub const GitGraphEdge = struct {
    from_col: u16,
    to_col: u16,
    color_idx: u16,
};

pub const GitGraphPass = struct {
    col: u16,
    color_idx: u16,
};

pub const GitGraphRow = struct {
    lane: u16 = 0,
    color_idx: u16 = 0,
    max_cols: u16 = 1,
    in_start: usize = 0,
    in_len: usize = 0,
    out_start: usize = 0,
    out_len: usize = 0,
    pass_start: usize = 0,
    pass_len: usize = 0,
    is_head: bool = false,
    is_merge: bool = false,
    has_incoming: bool = false,
};

pub const GitGraph = struct {
    rows: std.ArrayList(GitGraphRow) = .empty,
    in_edges: std.ArrayList(GitGraphEdge) = .empty,
    out_edges: std.ArrayList(GitGraphEdge) = .empty,
    passes: std.ArrayList(GitGraphPass) = .empty,
    global_max_cols: u16 = 1,

    pub fn deinit(self: *GitGraph, a: std.mem.Allocator) void {
        self.rows.deinit(a);
        self.in_edges.deinit(a);
        self.out_edges.deinit(a);
        self.passes.deinit(a);
        self.* = .{};
    }

    pub fn clear(self: *GitGraph) void {
        self.rows.clearRetainingCapacity();
        self.in_edges.clearRetainingCapacity();
        self.out_edges.clearRetainingCapacity();
        self.passes.clearRetainingCapacity();
        self.global_max_cols = 1;
    }

    pub fn inEdges(self: *const GitGraph, row: GitGraphRow) []const GitGraphEdge {
        const start: usize = row.in_start;
        const len: usize = row.in_len;
        if (start > self.in_edges.items.len or len > self.in_edges.items.len - start) return &.{};
        return self.in_edges.items[start..][0..len];
    }
    pub fn outEdges(self: *const GitGraph, row: GitGraphRow) []const GitGraphEdge {
        const start: usize = row.out_start;
        const len: usize = row.out_len;
        if (start > self.out_edges.items.len or len > self.out_edges.items.len - start) return &.{};
        return self.out_edges.items[start..][0..len];
    }
    pub fn passCols(self: *const GitGraph, row: GitGraphRow) []const GitGraphPass {
        const start: usize = row.pass_start;
        const len: usize = row.pass_len;
        if (start > self.passes.items.len or len > self.passes.items.len - start) return &.{};
        return self.passes.items[start..][0..len];
    }
};

const LaneSlot = struct {
    expect_hash: str = "",
    color_idx: u16 = 0,
};

/// Compute deterministic multi-lane commit topology for commits ordered top-to-bottom.
pub fn buildGitGraph(a: std.mem.Allocator, commits: []const protocol.GitCommitInfo, out: *GitGraph) !void {
    out.clear();
    if (commits.len == 0) return;
    try out.rows.ensureTotalCapacity(a, commits.len);

    var lanes: std.ArrayList(LaneSlot) = .empty;
    defer lanes.deinit(a);
    var converging: std.ArrayList(u16) = .empty;
    defer converging.deinit(a);
    var next_color: u16 = 0;

    for (commits) |cm| {
        const parents = cm.parents orelse &.{};
        var row = GitGraphRow{
            .is_head = cm.is_head,
            .is_merge = parents.len > 1,
            .in_start = out.in_edges.items.len,
            .out_start = out.out_edges.items.len,
            .pass_start = out.passes.items.len,
        };

        // 1. Find active lanes expecting this commit.
        var commit_lane: ?u16 = null;
        var commit_color: u16 = 0;
        converging.clearRetainingCapacity();
        for (lanes.items, 0..) |slot, i| {
            if (slot.expect_hash.len > 0 and std.mem.eql(u8, slot.expect_hash, cm.hash)) {
                if (commit_lane == null) {
                    commit_lane = @intCast(i);
                    commit_color = slot.color_idx;
                } else {
                    try converging.append(a, @intCast(i));
                }
            }
        }

        const lane_idx: u16 = if (commit_lane) |cl| blk: {
            row.has_incoming = true;
            try out.in_edges.append(a, .{ .from_col = cl, .to_col = cl, .color_idx = commit_color });
            break :blk cl;
        } else blk: {
            const ci = next_color;
            next_color +%= 1;
            var free_slot: ?u16 = null;
            for (lanes.items, 0..) |*slot, i| {
                if (slot.expect_hash.len == 0) {
                    slot.* = .{ .expect_hash = cm.hash, .color_idx = ci };
                    free_slot = @intCast(i);
                    break;
                }
            }
            if (free_slot) |fs| {
                commit_color = ci;
                break :blk fs;
            }
            const idx: u16 = @intCast(lanes.items.len);
            try lanes.append(a, .{ .expect_hash = cm.hash, .color_idx = ci });
            commit_color = ci;
            break :blk idx;
        };

        for (converging.items) |from_col| {
            row.has_incoming = true;
            try out.in_edges.append(a, .{ .from_col = from_col, .to_col = lane_idx, .color_idx = lanes.items[from_col].color_idx });
            lanes.items[from_col] = .{};
        }

        // Record pass-through rails belonging to other branches.
        for (lanes.items, 0..) |slot, i| {
            if (i == lane_idx or slot.expect_hash.len == 0) continue;
            try out.passes.append(a, .{ .col = @intCast(i), .color_idx = slot.color_idx });
        }

        row.lane = lane_idx;
        row.color_idx = commit_color;

        // 2. Outgoing parent edges in bottom half.
        if (parents.len == 0) {
            lanes.items[lane_idx] = .{};
        } else {
            const p0 = parents[0];
            var existing_p0: ?u16 = null;
            for (lanes.items, 0..) |slot, i| {
                if (slot.expect_hash.len > 0 and std.mem.eql(u8, slot.expect_hash, p0)) {
                    existing_p0 = @intCast(i);
                    break;
                }
            }
            if (existing_p0 != null and existing_p0.? != lane_idx) {
                try out.out_edges.append(a, .{ .from_col = lane_idx, .to_col = existing_p0.?, .color_idx = commit_color });
                lanes.items[lane_idx] = .{};
            } else {
                lanes.items[lane_idx] = .{ .expect_hash = p0, .color_idx = commit_color };
                try out.out_edges.append(a, .{ .from_col = lane_idx, .to_col = lane_idx, .color_idx = commit_color });
            }

            for (parents[1..]) |pk| {
                var existing_pk: ?u16 = null;
                for (lanes.items, 0..) |slot, i| {
                    if (slot.expect_hash.len > 0 and std.mem.eql(u8, slot.expect_hash, pk)) {
                        existing_pk = @intCast(i);
                        break;
                    }
                }
                if (existing_pk) |ex| {
                    try out.out_edges.append(a, .{ .from_col = lane_idx, .to_col = ex, .color_idx = lanes.items[ex].color_idx });
                } else {
                    const ci = next_color;
                    next_color +%= 1;
                    var new_col: u16 = 0;
                    var found = false;
                    for (lanes.items, 0..) |*slot, i| {
                        if (slot.expect_hash.len == 0) {
                            slot.* = .{ .expect_hash = pk, .color_idx = ci };
                            new_col = @intCast(i);
                            found = true;
                            break;
                        }
                    }
                    if (!found) {
                        new_col = @intCast(lanes.items.len);
                        try lanes.append(a, .{ .expect_hash = pk, .color_idx = ci });
                    }
                    try out.out_edges.append(a, .{ .from_col = lane_idx, .to_col = new_col, .color_idx = ci });
                }
            }
        }

        row.in_len = out.in_edges.items.len - row.in_start;
        row.out_len = out.out_edges.items.len - row.out_start;
        row.pass_len = out.passes.items.len - row.pass_start;

        var max_col: u16 = lane_idx;
        for (out.inEdges(row)) |e| max_col = @max(max_col, @max(e.from_col, e.to_col));
        for (out.outEdges(row)) |e| max_col = @max(max_col, @max(e.from_col, e.to_col));
        for (out.passCols(row)) |ps| max_col = @max(max_col, ps.col);
        row.max_cols = max_col + 1;
        out.global_max_cols = @max(out.global_max_cols, row.max_cols);
        out.rows.appendAssumeCapacity(row);

        while (lanes.items.len > 0 and lanes.items[lanes.items.len - 1].expect_hash.len == 0) {
            _ = lanes.pop();
        }
    }
}

const graph_lane_step: f32 = 13.0;
const graph_left_pad: f32 = 12.0;
const graph_max_cols: u16 = 7;

fn graphColumnWidth(global_max_cols: u16) f32 {
    const cols = std.math.clamp(global_max_cols, 1, graph_max_cols);
    return graph_left_pad + num(cols) * graph_lane_step + 8;
}

fn laneColor(p: ui.theme.Palette, color_idx: u16) Color {
    if (p.preset == .graphite) {
        const mono = [_]Color{ p.primary, p.info, p.success, p.warning, p.text_muted, p.danger };
        return mono[color_idx % mono.len];
    }
    const palette_cols = [_]Color{
        p.accent,
        p.accent2,
        p.info,
        p.success,
        p.danger,
        p.warning,
        ui.theme.mix(p.accent, p.info, 0.45),
        ui.theme.mix(p.accent2, p.danger, 0.45),
    };
    return palette_cols[color_idx % palette_cols.len];
}

fn drawLine(c: *C, start: Point, end: Point, width: f32, ink: Color) !void {
    if (!std.math.isFinite(start.x) or !std.math.isFinite(start.y) or !std.math.isFinite(end.x) or !std.math.isFinite(end.y)) return;
    const d = end.sub(start);
    const len = @sqrt(d.x * d.x + d.y * d.y);
    if (!std.math.isFinite(len) or len < 0.001) return;
    const scale = c.scale;
    const r = width * scale / 2;
    try c.scene.box(.{ -r, -r, len * scale + 2 * r, 2 * r }, r, ink);
    const item = &c.scene.items.items[c.scene.items.items.len - 1];
    item.i.transform0 = .{ d.x / len, -d.y / len, start.x * scale, 1 };
    item.i.transform1 = .{ d.y / len, d.x / len, start.y * scale, 3 };
    item.classes = 1;
    item.area = .{
        .left = @intFromFloat(@floor(@min(start.x, end.x) * scale - r - 2)),
        .top = @intFromFloat(@floor(@min(start.y, end.y) * scale - r - 2)),
        .right = @intFromFloat(@ceil(@max(start.x, end.x) * scale + r + 2)),
        .bottom = @intFromFloat(@ceil(@max(start.y, end.y) * scale + r + 2)),
    };
}

fn cubicPt(a: Point, b: Point, cp: Point, d: Point, t: f32) Point {
    const u = 1 - t;
    return .{
        .x = u * u * u * a.x + 3 * u * u * t * b.x + 3 * u * t * t * cp.x + t * t * t * d.x,
        .y = u * u * u * a.y + 3 * u * u * t * b.y + 3 * u * t * t * cp.y + t * t * t * d.y,
    };
}

fn drawCubic(c: *C, p0: Point, p1: Point, p2: Point, p3: Point, width: f32, ink: Color) !void {
    const spans: usize = 8;
    var prev = p0;
    for (1..spans + 1) |i| {
        const next = cubicPt(p0, p1, p2, p3, num(i) / num(spans));
        try drawLine(c, prev, next, width, ink);
        prev = next;
    }
}

fn laneX(bounds: Rect, col: u16) f32 {
    const clamped = @min(col, graph_max_cols - 1);
    return bounds.x + graph_left_pad + num(clamped) * graph_lane_step;
}

fn paintGitGraphCell(c: *C, bounds: Rect, graph: *const GitGraph, row: GitGraphRow) !void {
    if (bounds.w <= 2 or bounds.h <= 2) return;
    const p = c.palette;
    const stroke: f32 = 1.8;
    const y_top = bounds.y;
    const y_bot = bounds.bottom();
    const cy = bounds.y + bounds.h * 0.5;
    const nx = laneX(bounds, row.lane);
    const dot_r: f32 = if (row.is_head) 3.8 else 3.4;
    const cut_r: f32 = dot_r + if (row.is_head) @as(f32, 3.0) else 2.0;

    // 1. Pass-through vertical rails.
    for (graph.passCols(row)) |ps| {
        const x = laneX(bounds, ps.col);
        try drawLine(c, .{ .x = x, .y = y_top }, .{ .x = x, .y = y_bot }, stroke, ui.theme.withAlpha(laneColor(p, ps.color_idx), 0.80));
    }

    // 2. Incoming top-half edges.
    for (graph.inEdges(row)) |e| {
        const col = ui.theme.withAlpha(laneColor(p, e.color_idx), 0.90);
        const x0 = laneX(bounds, e.from_col);
        const x1 = laneX(bounds, e.to_col);
        if (e.from_col == e.to_col) {
            const end_y = cy - cut_r;
            if (end_y > y_top) try drawLine(c, .{ .x = x0, .y = y_top }, .{ .x = x1, .y = end_y }, stroke, col);
        } else {
            const dx = x0 - x1;
            const dy = y_top - cy;
            const dist = @sqrt(dx * dx + dy * dy);
            const end_x = if (dist > 0.01) x1 + (dx / dist) * cut_r else x1;
            const end_y = if (dist > 0.01) cy + (dy / dist) * cut_r else cy - cut_r;
            const mid_y = y_top + (end_y - y_top) * 0.55;
            try drawCubic(c, .{ .x = x0, .y = y_top }, .{ .x = x0, .y = mid_y }, .{ .x = end_x, .y = mid_y }, .{ .x = end_x, .y = end_y }, stroke, col);
        }
    }

    // 3. Outgoing bottom-half edges.
    for (graph.outEdges(row)) |e| {
        const col = ui.theme.withAlpha(laneColor(p, e.color_idx), 0.90);
        const x0 = laneX(bounds, e.from_col);
        const x1 = laneX(bounds, e.to_col);
        if (e.from_col == e.to_col) {
            const start_y = cy + cut_r;
            if (y_bot > start_y) try drawLine(c, .{ .x = x0, .y = start_y }, .{ .x = x1, .y = y_bot }, stroke, col);
        } else {
            const dx = x1 - x0;
            const dy = y_bot - cy;
            const dist = @sqrt(dx * dx + dy * dy);
            const start_x = if (dist > 0.01) x0 + (dx / dist) * cut_r else x0;
            const start_y = if (dist > 0.01) cy + (dy / dist) * cut_r else cy + cut_r;
            const mid_y = start_y + (y_bot - start_y) * 0.45;
            try drawCubic(c, .{ .x = start_x, .y = start_y }, .{ .x = start_x, .y = mid_y }, .{ .x = x1, .y = mid_y }, .{ .x = x1, .y = y_bot }, stroke, col);
        }
    }

    // 4. Commit node dot (HEAD double-ring, merge hollow dot, regular solid dot).
    const node_col = laneColor(p, row.color_idx);
    if (row.is_head) {
        const outer = dot_r + 2.3;
        try c.border(rect(nx - outer, cy - outer, outer * 2, outer * 2), outer, .{ 0, 0, 0, 0 }, ui.theme.withAlpha(node_col, 0.58), 1.4);
        try c.box(rect(nx - dot_r, cy - dot_r, dot_r * 2, dot_r * 2), dot_r, node_col);
    } else if (row.is_merge) {
        try c.border(rect(nx - dot_r, cy - dot_r, dot_r * 2, dot_r * 2), dot_r, .{ 0, 0, 0, 0 }, node_col, 1.8);
    } else {
        try c.box(rect(nx - dot_r, cy - dot_r, dot_r * 2, dot_r * 2), dot_r, node_col);
    }
}

// ============================================================================
// IDs & State
// ============================================================================

fn id(comptime name: str) u64 {
    return std.hash.Wyhash.hash(0, "workspace.git." ++ name);
}

pub const ids = struct {
    pub const detail_back = id("hub.dismiss");
    pub const branch = id("branches");
    pub const push = id("sync.Push");
    pub const pull = id("sync.Pull");
    pub const fetch = id("sync.Fetch");
    pub const log = id("log");
    pub const preview = id("preview");
    pub const issue_more = id("issue.more");
    pub const issue_menu = id("issue.menu");
    pub const hub_tabs = id("hub.tabs");
    pub const items = id("hub.items");
    pub const comment = id("hub.comment");
    pub const submit = id("hub.submit");
    pub const merge = id("hub.merge");
    pub const approve = id("hub.approve");
    pub const close = id("hub.close");
    pub const reopen_issue = id("hub.reopen.issue");
    // New Git Log & Ops IDs
    pub const log_search = id("log.search");
    pub const branch_sidebar_toggle = id("log.sidebar.toggle");
    pub const details_toggle = id("log.details.toggle");
    pub const branches_split = id("log.split.branches");
    pub const details_split = id("log.split.details");
    pub const bottom_split = id("log.split.bottom");
    pub const git_ops_menu = id("log.ops.menu");
    pub const load_more = id("log.load_more");
    pub const commit_ctx_menu = id("log.commit.ctx");
    pub const op_input = id("log.op.input");
    pub const op_confirm = id("log.op.confirm");
    pub const op_cancel = id("log.op.cancel");
    pub const op_modal = id("log.op.modal");
    pub const restore_file = id("log.restore_file");
    // New GitHub Workflow IDs
    pub const hub_state = id("hub.state");
    pub const hub_loading = id("hub.loading");
    pub const hub_retry = id("hub.retry");
    pub const hub_search = id("hub.search");
    pub const hub_refresh = id("hub.refresh");
    pub const related = id("issue.related");
    pub const jump_related = id("issue.jump-related");
    pub const detail_scroll = id("hub.pr_detail.scroll");
    pub const new_pr = id("hub.new_pr");
    pub const pr_title = id("hub.create.title");
    pub const pr_base = id("hub.create.base");
    pub const pr_head = id("hub.create.head");
    pub const pr_body = id("hub.create.body");
    pub const pr_draft = id("hub.create.draft");
    pub const pr_create_submit = id("hub.create.submit");
    pub const pr_create_cancel = id("hub.create.cancel");
    pub const pr_detail_tabs = id("hub.detail.tabs");
    pub const watch_pr = id("hub.watch_pr");
    pub const merge_method = id("hub.merge_method");
    pub const delete_branch = id("hub.delete_branch");
    pub const request_changes = id("hub.request_changes");
    pub const review_comment = id("hub.review_comment");
    pub const pr_ready_draft = id("hub.pr.ready_draft");
    pub const pr_reopen_close = id("hub.pr.reopen_close");
    pub const agent_fix_all = id("hub.agent_fix_all");
};

pub fn commitId(hash: str) u64 {
    return std.hash.Wyhash.hash(ids.log, hash);
}
pub fn itemId(key: ItemKey) u64 {
    return std.hash.Wyhash.hash(w.childId(ids.items, @backingInt(key.kind)), std.mem.asBytes(&key.number));
}

pub const PendingGitOp = struct {
    op: ws.GitOpKind,
    target: []u8,
    needs_input: bool,
    destructive: bool,
};

fn opNeedsInput(op: ws.GitOpKind) bool {
    return switch (op) {
        .create_branch, .rename_branch, .amend, .create_tag, .delete_tag, .restore_file => true,
        else => false,
    };
}

fn opIsDestructive(op: ws.GitOpKind) bool {
    return switch (op) {
        .delete_branch, .reset_hard, .reset_mixed, .delete_tag, .restore_file, .rebase => true,
        else => false,
    };
}

fn opLabel(lang: ws.Language, op: ws.GitOpKind) str {
    return switch (op) {
        .create_branch => tr(lang, "Create branch", "新建分支"),
        .rename_branch => tr(lang, "Rename branch", "重命名分支"),
        .delete_branch => tr(lang, "Delete branch", "删除分支"),
        .merge => tr(lang, "Merge", "合并"),
        .rebase => tr(lang, "Rebase", "变基"),
        .cherry_pick => tr(lang, "Cherry-pick", "拣选提交"),
        .revert => tr(lang, "Revert", "撤销提交"),
        .reset_soft => tr(lang, "Reset (soft)", "软重置"),
        .reset_mixed => tr(lang, "Reset (mixed)", "混合重置"),
        .reset_hard => tr(lang, "Reset (hard)", "硬重置"),
        .amend => tr(lang, "Amend HEAD", "修改提交"),
        .create_tag => tr(lang, "Create tag", "新建标签"),
        .delete_tag => tr(lang, "Delete tag", "删除标签"),
        .restore_file => tr(lang, "Restore file", "恢复文件"),
    };
}

pub const Avatar = struct { login: str, texture: u64, width: u32, height: u32, revision: u64 = 0 };
pub const State = struct {
    /// Receives the action sink context and the selected issue number.
    reopen_issue: ?*const fn (?*anyopaque, i64) void = null,
    language: ws.Language = .en,
    allocator: std.mem.Allocator,
    log: protocol.GitLogResult = .{},
    pull_requests: []const Item = &.{},
    issues: []const Item = &.{},
    checks: []const Item = &.{},
    /// Optional rich PR detail loaded from daemon for full Conversation/Checks/Files tabs.
    pr_detail: ?protocol.GitHubPRDetail = null,
    /// Optional CI check logs cached by host (matched by Name or RunID).
    check_logs: []const protocol.GitHubCheckLogResult = &.{},
    hub_tab: HubTab = .pull_requests,
    hub_state: HubStateFilter = .all,
    pr_detail_tab: PRDetailTab = .conversation,
    selected_item: ?ItemKey = null,
    pr_list_load: HubLoad = .{},
    issue_list_load: HubLoad = .{},
    /// AuthError of the last PR / issue list reply (gh missing or not signed in).
    /// The text lives in the same arena as the list.
    pr_auth_error: str = "",
    issue_auth_error: str = "",
    detail_load: HubLoad = .{},
    pending_pr_link: ?[]u8 = null,
    parent_issue: ?struct { number: i64, offset: f32, height: f32, load: HubLoad } = null,
    detail_height: f32 = 0,
    related_offset: f32 = 0,
    snippets: std.ArrayList(md_preview.Snippet) = .empty,
    images: md_preview.ImageResolver = .{},
    selected_commit: ?u64 = null,
    commit_index: usize = 0,
    branch_open: bool = false,
    repo_open: bool = false,
    workspace_folders: []const protocol.WorkspaceFolder = &.{},
    active_repo_index: usize = 0,
    branch_sidebar_open: bool = true,
    layout: @import("app").prefs.GitLogLayout = .{},
    branch_sidebar_scroll: f32 = 0,
    branch_collapsed: [2]bool = .{ false, false },
    details_open: bool = true,
    details_files_scroll: f32 = 0,
    commit_detail: ?protocol.GitCommitDetail = null,
    diff_open: bool = false,
    issue_more: bool = false,
    avatars: []const Avatar = &.{},
    avatar_cache: ?*photos.Cache = null,
    first_parent: bool = false,
    git_ops_open: bool = false,
    ctx_commit_open: bool = false,
    ctx_commit_hash: ?[]u8 = null,
    ctx_commit_anchor: Rect = .{},
    pending_op: ?PendingGitOp = null,
    preview: diff.DiffView,
    preview_ready: bool = false,
    preview_file: usize = 0,
    preview_menu: bool = false,
    commit_list: List,
    hub_list: List,
    painted_commit_scroll: ?f64 = null,
    painted_hub_scroll: ?f64 = null,
    detail_offset: f32 = 0,
    drafts: std.AutoHashMapUnmanaged(ItemKey, Editor) = .empty,
    thread_replies: std.StringHashMapUnmanaged(Editor) = .empty,
    watched_prs: std.AutoHashMapUnmanaged(i64, void) = .empty,
    expanded_check: ?u64 = null,
    // Editors
    log_search: Editor,
    op_input: Editor,
    hub_search: Editor,
    pr_title: Editor,
    pr_base: Editor,
    pr_head: Editor,
    pr_body: Editor,
    pr_draft: bool = false,
    create_pr_open: bool = false,
    merge_method: ws.GitHubMergeMethod = .squash,
    delete_branch: bool = false,
    // Cached graph topology
    graph: GitGraph = .{},
    graph_src_ptr: usize = 0,
    graph_src_len: usize = 0,
    graph_first_hash: u64 = 0,
    // Filtered hub indices scratch
    filtered_indices: std.ArrayList(usize) = .empty,

    pub fn init(a: std.mem.Allocator) !State {
        var log_search = try Editor.init(a, .{ .multiline = false });
        errdefer log_search.deinit();
        var op_input = try Editor.init(a, .{ .multiline = false });
        errdefer op_input.deinit();
        var hub_search = try Editor.init(a, .{ .multiline = false });
        errdefer hub_search.deinit();
        var pr_title = try Editor.init(a, .{ .multiline = false });
        errdefer pr_title.deinit();
        var pr_base = try Editor.init(a, .{ .multiline = false });
        errdefer pr_base.deinit();
        var pr_head = try Editor.init(a, .{ .multiline = false });
        errdefer pr_head.deinit();
        var pr_body = try Editor.init(a, .{});
        errdefer pr_body.deinit();
        try pr_base.setText("main");

        var s: State = .{
            .allocator = a,
            .preview = diff.DiffView.init(a),
            .commit_list = .init(a),
            .hub_list = .init(a),
            .log_search = log_search,
            .op_input = op_input,
            .hub_search = hub_search,
            .pr_title = pr_title,
            .pr_base = pr_base,
            .pr_head = pr_head,
            .pr_body = pr_body,
        };
        s.commit_list.setEstimatedHeight(32);
        s.hub_list.setEstimatedHeight(74);
        return s;
    }

    pub fn activeRepoDir(s: *const State) []const u8 {
        if (s.workspace_folders.len == 0) return "";
        const idx = @min(s.active_repo_index, s.workspace_folders.len - 1);
        return s.workspace_folders[idx].Path;
    }

    pub fn deinit(s: *State) void {
        s.clearPRLink();
        s.clearSnippets();
        s.snippets.deinit(s.allocator);
        if (s.avatar_cache) |cache| cache.destroy(s.allocator);
        s.clearPendingOp();
        if (s.ctx_commit_hash) |h| s.allocator.free(h);
        var iter = s.drafts.valueIterator();
        while (iter.next()) |e| e.deinit();
        s.drafts.deinit(s.allocator);
        var titer = s.thread_replies.iterator();
        while (titer.next()) |entry| {
            s.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit();
        }
        s.thread_replies.deinit(s.allocator);
        s.watched_prs.deinit(s.allocator);
        s.filtered_indices.deinit(s.allocator);
        s.graph.deinit(s.allocator);
        s.log_search.deinit();
        s.op_input.deinit();
        s.hub_search.deinit();
        s.pr_title.deinit();
        s.pr_base.deinit();
        s.pr_head.deinit();
        s.pr_body.deinit();
        s.commit_list.deinit();
        s.hub_list.deinit();
        s.preview.deinit();
        s.* = undefined;
    }

    pub fn clearPendingOp(s: *State) void {
        if (s.pending_op) |op| s.allocator.free(op.target);
        s.pending_op = null;
    }

    pub fn beginGitOp(s: *State, op: ws.GitOpKind, target: str, default_name: str, sink: Sink) !void {
        const needs_in = opNeedsInput(op);
        const destructive = opIsDestructive(op);
        if (!needs_in and !destructive) {
            sink.emit(.{ .git_op = .{ .op = op, .target = target, .name = default_name } });
            return;
        }
        const owned = try s.allocator.dupe(u8, target);
        s.clearPendingOp();
        s.pending_op = .{ .op = op, .target = owned, .needs_input = needs_in, .destructive = destructive };
        try s.op_input.setText(default_name);
    }

    pub fn ensureGraph(s: *State) !void {
        const commits = s.log.commits orelse &.{};
        const ptr = @intFromPtr(commits.ptr);
        const first_h = if (commits.len > 0) std.hash.Wyhash.hash(0, commits[0].hash) else 0;
        if (s.graph_src_ptr == ptr and s.graph_src_len == commits.len and s.graph_first_hash == first_h and s.graph.rows.items.len == commits.len) return;
        try buildGitGraph(s.allocator, commits, &s.graph);
        s.graph_src_ptr = ptr;
        s.graph_src_len = commits.len;
        s.graph_first_hash = first_h;
    }

    /// Discard a late response if the selection changed during the request.
    pub fn setCommitPatch(s: *State, hash: str, raw: str) !bool {
        if (s.selected_commit != commitId(hash)) return false;
        try s.preview.setPatch(raw);
        s.preview_ready = true;
        s.preview_file = 0;
        return true;
    }

    fn paintOffset(s: *const State, c: *C) f32 {
        return @round(s.detail_offset * c.scale) / c.scale;
    }

    pub fn clearPRLink(s: *State) void {
        if (s.pending_pr_link) |url| s.allocator.free(url);
        s.pending_pr_link = null;
    }

    pub fn clearSnippets(s: *State) void {
        for (s.snippets.items) |*entry| entry.deinit();
        s.snippets.clearRetainingCapacity();
    }

    fn snippet(s: *State, c: *C, index: usize, area: Rect, top: f32, source: str) !f32 {
        if (source.len == 0) return 0;
        while (index >= s.snippets.items.len) try s.snippets.append(s.allocator, .{ .cache = .init(s.allocator) });
        return s.snippets.items[index].paintWithImages(c, area, top, source, s.language, s.images);
    }

    /// AuthError of the list of the tab ("" when gh works).
    pub fn listAuthError(s: *const State, kind: HubTab) str {
        return switch (kind) {
            .pull_requests => s.pr_auth_error,
            .issues => s.issue_auth_error,
            .checks => "",
        };
    }

    pub fn listLoad(s: *State, kind: HubTab) *HubLoad {
        return if (kind == .issues) &s.issue_list_load else &s.pr_list_load;
    }

    fn items(s: *const State) []const Item {
        return switch (s.hub_tab) {
            .pull_requests => s.pull_requests,
            .issues => s.issues,
            .checks => s.checks,
        };
    }

    fn matchesHubFilter(s: *const State, item: Item) bool {
        if (s.hub_tab != .checks) {
            const state_ok = switch (s.hub_state) {
                .all => true,
                .open => item.status == .open or item.status == .draft,
                .closed => item.status == .closed,
                .merged => item.status == .merged,
            };
            if (!state_ok) return false;
        }
        const p = s.hub_search.parts();
        if (p[0].len + p[1].len == 0) return true;
        var stack: [256]u8 = undefined;
        const raw: []const u8 = if (p[1].len == 0)
            p[0]
        else if (p[0].len + p[1].len <= stack.len) blk: {
            @memcpy(stack[0..p[0].len], p[0]);
            @memcpy(stack[p[0].len .. p[0].len + p[1].len], p[1]);
            break :blk stack[0 .. p[0].len + p[1].len];
        } else p[0];
        const query = std.mem.trim(u8, raw, " \t\r\n");
        if (query.len == 0) return true;
        return std.ascii.findIgnoreCase(item.title, query) != null or
            std.ascii.findIgnoreCase(item.author, query) != null or
            std.ascii.findIgnoreCase(item.body, query) != null;
    }

    fn reconcileCommit(s: *State, commits: []const protocol.GitCommitInfo) void {
        const selected = s.selected_commit orelse return;
        if (s.commit_index < commits.len and commitId(commits[s.commit_index].hash) == selected) return;
        for (commits, 0..) |commit, i| {
            if (commitId(commit.hash) == selected) {
                s.commit_index = i;
                return;
            }
        }
        s.selected_commit = null;
        s.commit_detail = null;
        s.preview_ready = false;
        s.preview_menu = false;
        s.diff_open = false;
    }

    fn draft(s: *State, key: ItemKey) !*Editor {
        const entry = try s.drafts.getOrPut(s.allocator, key);
        if (!entry.found_existing) {
            errdefer _ = s.drafts.remove(key);
            entry.value_ptr.* = try Editor.init(s.allocator, .{});
        }
        return entry.value_ptr;
    }

    fn threadReplyEditor(s: *State, thread_id: str) !*Editor {
        if (s.thread_replies.getPtr(thread_id)) |ptr| return ptr;
        const owned = try s.allocator.dupe(u8, thread_id);
        errdefer s.allocator.free(owned);
        var ed = try Editor.init(s.allocator, .{ .multiline = false });
        errdefer ed.deinit();
        try s.thread_replies.put(s.allocator, owned, ed);
        return s.thread_replies.getPtr(owned).?;
    }

    fn findCheckLog(s: *const State, check: protocol.GitHubCheck) ?protocol.GitHubCheckLogResult {
        for (s.check_logs) |entry| {
            const ename = if (entry.CheckName.len > 0) entry.CheckName else entry.Name;
            if (check.RunID.len > 0 and std.mem.eql(u8, entry.RunID, check.RunID) and std.mem.eql(u8, ename, check.Name)) return entry;
            if (std.mem.eql(u8, ename, check.Name)) return entry;
        }
        return null;
    }
};

const Rows = struct { state: *State, sink: Sink };
fn rows(c: *C) *Rows {
    return @ptrCast(@alignCast(c.user_data.?));
}

fn rowSurface(c: *C, r: Rect, interaction: w.Interaction, selected: bool) !void {
    const q = r.inset(.all(2));
    if (selected or interaction.hovered) {
        try ui.glass.paintGlassRowHighlight(c, q, 8, if (selected) 1 else 0, 1);
    }
    if (interaction.focused and c.focus_visible) {
        try c.border(q, 8, .{ 0, 0, 0, 0 }, c.palette.focus, 1.5);
    }
}

fn dateLabel(c: *C, unix: i64) !str {
    if (unix <= 0 or unix > 253402300799) return "";
    const time = std.time.epoch.EpochSeconds{ .secs = @intCast(unix) };
    const year = time.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    return std.fmt.allocPrint(c.temp(), "{d}-{d:0>2}-{d:0>2}", .{ year.year, @backingInt(month.month), month.day_index + @as(u8, 1) });
}

fn dateTimeLabel(c: *C, unix: i64) !str {
    if (unix <= 0 or unix > 253402300799) return "";
    const time = std.time.epoch.EpochSeconds{ .secs = @intCast(unix) };
    const year = time.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day_secs = time.getDaySeconds();
    return std.fmt.allocPrint(c.temp(), "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        year.year,
        @backingInt(month.month),
        month.day_index + @as(u8, 1),
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
    });
}

fn relativeTimeLabel(c: *C, unix: i64, lang: ws.Language) !str {
    if (unix <= 0 or unix > 253402300799) return "";
    const now_s = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toSeconds();
    const diff_s = now_s - unix;
    if (diff_s < 0) return dateLabel(c, unix);
    if (diff_s < 60) return tr(lang, "now", "刚刚");
    if (diff_s < 3600) {
        const mins = @divTrunc(diff_s, 60);
        return if (lang == .zh_CN)
            std.fmt.allocPrint(c.temp(), "{d}分钟前", .{mins})
        else
            std.fmt.allocPrint(c.temp(), "{d}m", .{mins});
    }
    if (diff_s < 86400) {
        const hrs = @divTrunc(diff_s, 3600);
        return if (lang == .zh_CN)
            std.fmt.allocPrint(c.temp(), "{d}小时前", .{hrs})
        else
            std.fmt.allocPrint(c.temp(), "{d}h", .{hrs});
    }
    if (diff_s < 7 * 86400) {
        const days = @divTrunc(diff_s, 86400);
        return if (lang == .zh_CN)
            std.fmt.allocPrint(c.temp(), "{d}天前", .{days})
        else
            std.fmt.allocPrint(c.temp(), "{d}d", .{days});
    }
    return dateLabel(c, unix);
}

fn refPillStyle(p: ui.theme.Palette, ref: protocol.GitRefInfo) struct { bg: Color, bd: Color, fg: Color, has_branch_icon: bool } {
    if (std.mem.eql(u8, ref.kind, "head") or ref.current) {
        return .{
            .bg = ui.theme.withAlpha(p.warning, if (p.dark) 0.20 else 0.14),
            .bd = ui.theme.withAlpha(p.warning, if (p.dark) 0.42 else 0.34),
            .fg = p.warning,
            .has_branch_icon = true,
        };
    }
    if (std.mem.eql(u8, ref.kind, "remote")) {
        return .{
            .bg = ui.theme.withAlpha(p.info, if (p.dark) 0.18 else 0.12),
            .bd = ui.theme.withAlpha(p.info, if (p.dark) 0.36 else 0.28),
            .fg = p.info,
            .has_branch_icon = false,
        };
    }
    if (std.mem.eql(u8, ref.kind, "tag")) {
        return .{
            .bg = p.surface,
            .bd = p.border,
            .fg = p.text_muted,
            .has_branch_icon = false,
        };
    }
    return .{
        .bg = ui.theme.withAlpha(p.accent, if (p.dark) 0.18 else 0.12),
        .bd = ui.theme.withAlpha(p.accent, if (p.dark) 0.38 else 0.30),
        .fg = p.accent,
        .has_branch_icon = true,
    };
}

fn paintRefPill(c: *C, x: f32, y: f32, max_w: f32, ref: protocol.GitRefInfo) !f32 {
    if (max_w < 24) return 0;
    const p = c.palette;
    const st = refPillStyle(p, ref);
    const label = if (std.mem.eql(u8, ref.kind, "head") and !std.mem.eql(u8, ref.name, "HEAD"))
        try std.fmt.allocPrint(c.temp(), "HEAD → {s}", .{ref.name})
    else
        ref.name;
    const icon_pad: f32 = if (st.has_branch_icon) 14 else 0;
    const measured = try c.text.measure(label, .{ .px = 10.5 * c.scale, .mono = true, .weight = .medium }, 0);
    const pill_w = @min(max_w, @ceil(measured.width / c.scale) + 12 + icon_pad);
    const pill = rect(x, y, pill_w, 19);
    try c.border(pill, 5.5, st.bg, st.bd, 1 / c.scale);
    if (st.has_branch_icon) {
        try c.icon(.git_branch, rect(pill.x + 5, pill.y + 4, 11, 11), st.fg);
    }
    try c.labelStyled(rect(pill.x + 6 + icon_pad, pill.y, @max(0, pill.w - 11 - icon_pad), pill.h), label, .{
        .px = 10.5,
        .mono = true,
        .weight = .medium,
        .color = st.fg,
        .ellipsis = true,
    });
    return pill_w;
}

fn selectCommitEntry(s: *State, index: usize, hash: str, sink: Sink) void {
    s.commit_index = index;
    s.selected_commit = commitId(hash);
    s.details_open = true;
    s.commit_detail = null;
    s.preview_ready = false;
    s.preview_menu = false;
    s.diff_open = false;
    s.details_files_scroll = 0;
    sink.emit(.{ .git_action = .{ .inspect_commit = hash } });
}

fn commitRow(c: *C, index: usize, row: Rect) !void {
    const data = rows(c);
    const s = data.state;
    const p = c.palette;
    const commits = s.log.commits orelse &.{};
    if (index >= commits.len) return;
    const entry = commits[index];
    const handle = commitId(entry.hash);
    const interaction = try c.control(handle, row, true);
    if (interaction.clicked) {
        selectCommitEntry(s, index, entry.hash, data.sink);
        c.requestFrame();
    }
    if (c.contextClick(handle)) |pt| {
        if (s.ctx_commit_hash) |old| s.allocator.free(old);
        s.ctx_commit_hash = try s.allocator.dupe(u8, entry.hash);
        s.ctx_commit_anchor = rect(pt.x, pt.y, 1, 1);
        s.ctx_commit_open = true;
        c.requestFrame();
    }
    const is_selected = s.selected_commit == handle;
    if (is_selected or interaction.hovered) {
        const q = row.inset(.symmetric(4, 1));
        try ui.glass.paintGlassRowHighlight(c, q, 6, if (is_selected) 1 else 0, 1);
        if (is_selected) {
            try c.box(rect(row.x + 1, row.y + 4, 2.5, @max(0, row.h - 8)), 1.25, p.accent);
        }
    }
    if (interaction.focused and c.focus_visible) {
        try c.border(row.inset(.all(1)), 6, .{ 0, 0, 0, 0 }, p.focus, 1.5);
    }

    const graph_w = graphColumnWidth(s.graph.global_max_cols);
    if (index < s.graph.rows.items.len) {
        try paintGitGraphCell(c, rect(row.x + 2, row.y, graph_w, row.h), &s.graph, s.graph.rows.items[index]);
    }

    const show_hash = row.w >= 260;
    const show_date = row.w >= 330;
    const hash_w: f32 = if (show_hash) 62 else 0;
    const date_w: f32 = if (show_date) 66 else 0;
    var right_x = row.right() - 10;

    if (show_hash) {
        const hash = if (entry.short_hash.len > 0) entry.short_hash else entry.hash[0..@min(7, entry.hash.len)];
        right_x -= hash_w;
        try c.labelStyled(rect(right_x, row.y, hash_w, row.h), hash, .{
            .px = 11,
            .mono = true,
            .align_x = .right,
            .color = p.text_subtle,
        });
        right_x -= 8;
    }
    if (show_date) {
        const rel_date = try relativeTimeLabel(c, entry.author_unix, s.language);
        right_x -= date_w;
        try c.labelStyled(rect(right_x, row.y, date_w, row.h), rel_date, .{
            .px = 11,
            .align_x = .right,
            .color = p.text_muted,
            .ellipsis = true,
        });
        right_x -= 10;
    }

    var x = row.x + graph_w + 6;
    const refs = entry.refs orelse &.{};
    if (refs.len > 0 and right_x > x + 90) {
        const max_pills: usize = @min(refs.len, 2);
        var shown: usize = 0;
        for (refs[0..max_pills]) |ref| {
            const avail = right_x - x - 64;
            if (avail < 40) break;
            const pw = try paintRefPill(c, x, row.y + (row.h - 19) * 0.5, @min(148, avail), ref);
            if (pw <= 0) break;
            x += pw + 5;
            shown += 1;
        }
        if (refs.len > shown and right_x - x > 44) {
            const ov_lbl = try std.fmt.allocPrint(c.temp(), "+{d}", .{refs.len - shown});
            const ov_w: f32 = 24;
            const ov_r = rect(x, row.y + (row.h - 19) * 0.5, ov_w, 19);
            try c.border(ov_r, 5.5, p.surface, p.border_subtle, 1 / c.scale);
            try c.labelStyled(ov_r, ov_lbl, .{ .px = 10, .mono = true, .align_x = .center, .color = p.text_muted });
            x += ov_w + 6;
        }
    }

    if (right_x > x + 12) {
        try c.labelStyled(rect(x, row.y, right_x - x, row.h), entry.subject, .{
            .px = 12.5,
            .weight = if (entry.is_head or is_selected) .medium else .regular,
            .color = if (entry.is_head or is_selected) p.text else p.text_muted,
            .ellipsis = true,
        });
    }
}

fn syncButtons(c: *C, r: Rect, s: *State, sink: Sink) !void {
    const p = c.palette;
    const bar_r = rect(r.x, r.y, r.w, 38);
    try c.box(bar_r, 0, ui.theme.withAlpha(p.toolbar, ui.theme.glassTint(0.44, p.glass_level)));
    try c.divider(rect(bar_r.x, bar_r.bottom() - 1, bar_r.w, 1));

    const branches = s.log.branches orelse &.{};
    const head = protocol.GitHead.resolve(s.log.current_branch, s.log.detached, s.log.head_hash, branches);
    const labels = try c.temp().alloc(str, branches.len);
    var current: usize = branches.len;
    for (branches, labels, 0..) |b, *label, i| {
        label.* = b.name;
        if (head.isCurrent(b)) current = i;
    }

    const btn_y = r.y + 6;
    var left_x = r.x + 8;

    // 1. Toggle branch sidebar
    const sidebar_btn = rect(left_x, btn_y, 26, 26);
    if ((try w.iconButton(c, ids.branch_sidebar_toggle, sidebar_btn, .panel_left, .{
        .active = s.branch_sidebar_open,
        .tooltip = tr(s.language, "Toggle branch sidebar", "切换分支侧边栏"),
    })).clicked) {
        s.branch_sidebar_open = !s.branch_sidebar_open;
        c.requestFrame();
    }
    left_x = sidebar_btn.right() + 6;

    // 1b. Multi-repo Workspace selector pill (shown when active project is a Workspace with multiple folders)
    if (s.workspace_folders.len > 1) {
        const cur_idx = @min(s.active_repo_index, s.workspace_folders.len - 1);
        const repo_labels = try c.temp().alloc([]const u8, s.workspace_folders.len);
        for (s.workspace_folders, repo_labels) |fl, *lbl| {
            lbl.* = if (fl.Alias.len > 0) fl.Alias else std.fs.path.basename(std.mem.trimEnd(u8, fl.Path, "/\\"));
        }
        const cur_lbl = repo_labels[cur_idx];
        const rm = try c.text.measure(cur_lbl, .{ .px = 11.5 * c.scale, .weight = .medium }, 0);
        const rw = std.math.clamp(@ceil(rm.width / c.scale) + 34, 72, 160);
        const repo_r = rect(left_x, btn_y, rw, 26);
        const picked = try w.dropdown(c, id("git.workspace.repo"), repo_r, repo_labels, cur_idx, &s.repo_open);
        if (picked.changed and picked.index < s.workspace_folders.len and picked.index != cur_idx) {
            s.active_repo_index = picked.index;
            s.selected_commit = null;
            s.commit_detail = null;
            sink.emit(.{ .git_log_query = .{ .branch = "", .query = std.mem.trim(u8, s.log_search.text(), " \t\r\n"), .skip = 0, .first_parent = s.first_parent } });
        }
        left_x = repo_r.right() + 6;
    }

    // 2. Scope pill: [全部分支] + [⑂ current_branch v] (branch switcher dropdown `ids.branch`)
    const all_active = s.log.branch_filter.len == 0 or std.mem.eql(u8, s.log.branch_filter, "--all");
    const all_lbl = tr(s.language, "All branches", "全部分支");
    const all_m = try c.text.measure(all_lbl, .{ .px = 11.5 * c.scale, .weight = .medium }, 0);
    const all_w = @ceil(all_m.width / c.scale) + 16;
    const all_r = rect(left_x, btn_y, all_w, 26);
    const all_hit = try c.control(id("git.scope.all"), all_r, true);
    try ui.liquid.latch(c, id("git.scope.all"), all_r, 7, all_active, all_hit);
    try c.labelWeight(all_r, all_lbl, 11.5, .medium, if (all_active) p.text else p.text_muted, true);
    if (all_hit.clicked and !all_active) {
        sink.emit(.{ .git_log_query = .{ .branch = "", .query = std.mem.trim(u8, s.log_search.text(), " \t\r\n"), .skip = 0, .first_parent = s.first_parent } });
    }
    left_x = all_r.right() + 5;

    // Right-side compact icon toolbar (right-to-left) so center search gets exact remaining width
    var right_x = r.right() - 8;

    // Toggle Commit Details Inspector (panel_right)
    const det_btn = rect(right_x - 26, btn_y, 26, 26);
    if ((try w.iconButton(c, ids.details_toggle, det_btn, .panel_right, .{
        .active = s.details_open,
        .tooltip = tr(s.language, "Toggle commit details", "切换提交详情面板"),
    })).clicked) {
        s.details_open = !s.details_open;
        c.requestFrame();
    }
    right_x = det_btn.x - 4;

    // Refresh
    const ref_btn = rect(right_x - 26, btn_y, 26, 26);
    if ((try w.iconButton(c, id("git.log.refresh"), ref_btn, .refresh, .{
        .tooltip = tr(s.language, "Refresh Git log", "刷新 Git 记录"),
    })).clicked) {
        sink.emit(.{ .git_log_query = .{ .branch = s.log.branch_filter, .query = std.mem.trim(u8, s.log_search.text(), " \t\r\n"), .skip = 0, .first_parent = s.first_parent } });
    }
    right_x = ref_btn.x - 6;

    // Hairline separator between sync icons and refresh/inspector icons
    try c.divider(rect(right_x, btn_y + 5, 1, 16));
    right_x -= 6;

    // Push (↑), Pull (↓), Fetch (↻) compact icon buttons preserving ids.push / ids.pull / ids.fetch
    const push_r = rect(right_x - 26, btn_y, 26, 26);
    if ((try w.iconButton(c, ids.push, push_r, .upload, .{
        .disabled = !s.log.is_git,
        .tooltip = tr(s.language, "Push", "推送"),
    })).clicked) sink.emit(.{ .git_sync = .push });
    right_x = push_r.x - 3;

    const pull_r = rect(right_x - 26, btn_y, 26, 26);
    if ((try w.iconButton(c, ids.pull, pull_r, .download, .{
        .disabled = !s.log.is_git,
        .tooltip = tr(s.language, "Pull", "拉取"),
    })).clicked) sink.emit(.{ .git_sync = .pull });
    right_x = pull_r.x - 3;

    const fetch_r = rect(right_x - 26, btn_y, 26, 26);
    if ((try w.iconButton(c, ids.fetch, fetch_r, .rotate_cw, .{
        .disabled = !s.log.is_git,
        .tooltip = tr(s.language, "Fetch all remotes", "获取所有远程"),
    })).clicked) sink.emit(.{ .git_sync = .fetch });
    right_x = fetch_r.x - 6;

    // Optional ahead/behind pill
    if ((s.log.ahead > 0 or s.log.behind > 0) and right_x - left_x > 260) {
        var ab_buf: [32]u8 = undefined;
        const ab = try std.fmt.bufPrint(&ab_buf, "↑{d} ↓{d}", .{ s.log.ahead, s.log.behind });
        const ab_w: f32 = 58;
        try w.badge(c, rect(right_x - ab_w, btn_y + 3, ab_w, 20), ab, .info);
        right_x -= ab_w + 6;
    }

    // Branch switcher dropdown (`ids.branch`)
    const br_w = @min(140, @max(84, (right_x - left_x) * 0.34));
    const branch_rect = rect(left_x, btn_y, br_w, 26);
    if (branches.len > 0) {
        const options = if (current == branches.len)
            try std.mem.concat(c.temp(), str, &.{ labels, &.{if (s.log.detached) tr(s.language, "Detached HEAD", "分离的 HEAD") else tr(s.language, "Switch branch", "切换分支")} })
        else
            labels;
        const pick = try w.dropdown(c, ids.branch, branch_rect, options, current, &s.branch_open);
        if (pick.changed and pick.index < branches.len) sink.emit(.{ .git_checkout = branches[pick.index] });
    } else {
        try c.border(branch_rect, 7, p.surface, p.border_subtle, 1 / c.scale);
        try c.icon(.git_branch, rect(branch_rect.x + 7, branch_rect.y + 7, 12, 12), p.icon_muted);
        try c.labelStyled(branch_rect.inset(.{ .left = 22, .right = 6 }), if (head.name.len != 0) head.name else tr(s.language, "Branches", "分支"), .{ .px = 11.5, .mono = true, .color = p.text_muted, .ellipsis = true });
    }
    left_x = branch_rect.right() + 6;

    // Inline Search field (`ids.log_search`) + First-parent filter (`git.first_parent`)
    const fp_w: f32 = 26;
    const search_avail = right_x - left_x - fp_w - 8;
    const search_w = @min(230, @max(96, search_avail));
    const search_r = rect(left_x, btn_y, search_w, 26);
    const has_log_q = s.log_search.text().len > 0;
    for (c.events.items) |ev| if (ev.target == ids.log_search and ev.input == .key and ev.input.key.code == .escape and has_log_q) {
        try s.log_search.setText("");
        sink.emit(.{ .git_log_query = .{ .branch = s.log.branch_filter, .query = "", .skip = 0, .first_parent = s.first_parent } });
        c.requestFrame();
    };
    const search_res = try w.textInput(c, ids.log_search, search_r, &s.log_search, .{
        .placeholder = tr(s.language, "Search commits, author, hash…", "搜索提交、作者、Hash…"),
        .font = .{ .px = 11.5 },
        .leading_inset = 20,
        .trailing_inset = if (has_log_q) 20 else 0,
    });
    try c.icon(.search, rect(search_r.x + 8, search_r.y + 6.5, 13, 13), p.icon_muted);
    if (has_log_q) {
        const clr = rect(search_r.right() - 21, search_r.y + 4, 18, 18);
        const ch = try c.control(ids.log_search + 101, clr, true);
        if (ch.hovered) try c.box(clr, 9, ui.glass.glassHoverBg(p));
        try c.icon(.x, clr.inset(.all(4)), if (ch.hovered) p.text else p.text_muted);
        if (ch.clicked) {
            try s.log_search.setText("");
            sink.emit(.{ .git_log_query = .{ .branch = s.log.branch_filter, .query = "", .skip = 0, .first_parent = s.first_parent } });
            c.requestFrame();
        }
    }
    if (search_res.submitted) {
        sink.emit(.{ .git_log_query = .{ .branch = s.log.branch_filter, .query = std.mem.trim(u8, s.log_search.text(), " \t\r\n"), .skip = 0, .first_parent = s.first_parent } });
    }

    const fp_btn = rect(search_r.right() + 5, btn_y, fp_w, 26);
    if (fp_btn.right() <= right_x) {
        if ((try w.iconButton(c, id("git.first_parent"), fp_btn, .list_filter, .{
            .active = s.first_parent,
            .tooltip = tr(s.language, "First-parent history only", "仅显示主线提交"),
        })).clicked) {
            s.first_parent = !s.first_parent;
            sink.emit(.{ .git_log_query = .{ .branch = s.log.branch_filter, .query = std.mem.trim(u8, s.log_search.text(), " \t\r\n"), .skip = 0, .first_parent = s.first_parent } });
            c.requestFrame();
        }
    }
}

const PendingGitOpCtx = struct {
    s: *State,
    sink: Sink,
};

fn paintPendingGitOpContent(c: *C, r: Rect) !void {
    const ctx: *PendingGitOpCtx = @ptrCast(@alignCast(c.user_data.?));
    const s = ctx.s;
    const sink = ctx.sink;
    const op = s.pending_op orelse return;
    const p = c.palette;
    const inner = r.inset(.all(20));
    const badge_col = if (op.destructive) p.danger else p.accent;
    const badge = rect(inner.x, inner.y, 28, 28);
    try c.border(badge, 8, ui.theme.withAlpha(badge_col, if (p.dark) 0.18 else 0.12), ui.theme.withAlpha(badge_col, 0.34), 1 / c.scale);
    try c.icon(if (op.destructive) .alert_triangle else .git_branch, rect(badge.x + 6.5, badge.y + 6.5, 15, 15), badge_col);
    const title_txt = if (op.target.len > 0)
        try std.fmt.allocPrint(c.temp(), "{s} ({s})", .{ opLabel(s.language, op.op), op.target[0..@min(12, op.target.len)] })
    else
        opLabel(s.language, op.op);
    try c.labelWeight(rect(badge.right() + 10, inner.y, @max(0, inner.right() - badge.right() - 10), 28), title_txt, 15, w.numericWeight(640), p.text, false);

    var submitted = false;
    if (op.needs_input) {
        const prompt_txt = switch (op.op) {
            .create_branch, .rename_branch => tr(s.language, "Enter the target branch name.", "请输入目标分支名称。"),
            .create_tag, .delete_tag => tr(s.language, "Enter the target tag name.", "请输入目标标签名称。"),
            .amend => tr(s.language, "Enter the updated commit message.", "请输入新的提交说明。"),
            .restore_file => tr(s.language, "Enter the file path to restore.", "请输入要恢复的文件路径。"),
            else => tr(s.language, "Enter the target value to continue.", "请输入目标参数以继续。"),
        };
        try c.label(rect(inner.x, inner.y + 36, inner.w, 22), prompt_txt, 12.5, p.text_muted, false);
        const input_r = rect(inner.x, inner.y + 64, inner.w, w.ControlMetrics.regular);
        const res = try w.textInput(c, ids.op_input, input_r, &s.op_input, .{
            .placeholder = switch (op.op) {
                .create_branch, .rename_branch => tr(s.language, "Branch name…", "分支名称…"),
                .create_tag, .delete_tag => tr(s.language, "Tag name…", "标签名称…"),
                .amend => tr(s.language, "New commit message…", "新的提交说明…"),
                .restore_file => tr(s.language, "File path…", "文件路径…"),
                else => tr(s.language, "Target…", "目标…"),
            },
            .font = .{ .px = 12.5 },
        });
        submitted = res.submitted;
    } else {
        const warn_r = rect(inner.x, inner.y + 40, inner.w, 40);
        try c.border(warn_r, 9, p.danger_surface, ui.theme.withAlpha(p.danger, 0.34), 1 / c.scale);
        const msg = try std.fmt.allocPrint(c.temp(), "{s}: {s}?", .{ tr(s.language, "Confirm destructive action", "确认危险操作"), title_txt });
        try c.labelWeight(warn_r.inset(.symmetric(12, 0)), msg, 12, .medium, p.danger, false);
    }

    const val = std.mem.trim(u8, s.op_input.text(), " \t\r\n");
    const can_confirm = !op.needs_input or val.len > 0;
    const actions_y = inner.bottom() - w.ControlMetrics.regular;
    const half_w = @max(0, (inner.w - 8) / 2);
    const cancel_r = rect(inner.x, actions_y, half_w, w.ControlMetrics.regular);
    const confirm_r = rect(inner.x + half_w + 8, actions_y, half_w, w.ControlMetrics.regular);
    const cancel = (try w.button(c, ids.op_cancel, cancel_r, .{ .variant = .secondary, .label = tr(s.language, "Cancel", "取消") })).clicked;
    const confirm = try w.button(c, ids.op_confirm, confirm_r, .{
        .variant = if (op.destructive) .danger else .primary,
        .label = tr(s.language, "Confirm", "确认"),
        .disabled = !can_confirm,
    });
    if ((confirm.clicked or submitted) and can_confirm) {
        const target_copy = try c.temp().dupe(u8, op.target);
        const name_copy = try c.temp().dupe(u8, val);
        const kind = op.op;
        s.clearPendingOp();
        sink.emit(.{ .git_op = .{ .op = kind, .target = target_copy, .name = name_copy } });
        c.requestFrame();
    } else if (cancel) {
        s.clearPendingOp();
        c.requestFrame();
    }
}

fn paintPendingGitOpModal(c: *C, s: *State, sink: Sink) !void {
    var open = s.pending_op != null;
    const needs_input = if (s.pending_op) |op| op.needs_input else false;
    const mw = @min(@as(f32, 460), @max(280, c.viewport.w - 24));
    const mh: f32 = if (needs_input) 186 else 174;
    const modal_r = rect(c.viewport.x + (c.viewport.w - mw) / 2, c.viewport.y + (c.viewport.h - mh) / 2, mw, mh);
    var ctx = PendingGitOpCtx{ .s = s, .sink = sink };
    const old_ud = c.user_data;
    c.user_data = &ctx;
    defer c.user_data = old_ud;
    const res = try w.glassModal(c, c.viewport, modal_r, .{
        .id = ids.op_modal,
        .open = &open,
        .radius = 14,
        .dialog_material = true,
        .content = paintPendingGitOpContent,
    });
    if (res.dismissed or !open) {
        if (s.pending_op != null) {
            s.clearPendingOp();
            c.requestFrame();
        }
    }
}

fn paintBranchSidebar(c: *C, r: Rect, s: *State, sink: Sink) !void {
    const p = c.palette;
    try c.box(r, 0, ui.theme.surfaceFor(p, .inset));
    const list_r = rect(r.x + 6, r.y + 6, @max(0, r.w - 12), @max(0, r.h - 12));
    const branches = s.log.branches orelse &.{};
    const head = protocol.GitHead.resolve(s.log.current_branch, s.log.detached, s.log.head_hash, branches);
    const wheel = id("sidebar.branch.scroll");
    const old_clip = c.layer.clip;
    const old_wheel = c.layer.wheel;
    c.layer.clip = old_clip.intersect(list_r);
    c.layer.wheel = wheel;
    defer {
        c.layer.clip = old_clip;
        c.layer.wheel = old_wheel;
    }
    try c.scene.pushClip(c.pixels(list_r), 0);
    defer c.scene.popClip() catch unreachable;
    try c.region(wheel, list_r, false, .default);
    var counts = [_]usize{ 0, 0 };
    for (branches) |branch| counts[@intFromBool(branch.remote)] += 1;
    var content: f32 = 120;
    for (counts, 0..) |count, i| if (!s.branch_collapsed[i]) {
        content += num(count) * 27;
    };
    const bres = try c.smoothScroll(wheel, &s.branch_sidebar_scroll, @max(0, content - list_r.h), .{});
    var y = list_r.y - bres.snapped;

    // 1. All branches row
    {
        const row = rect(list_r.x, y, list_r.w, 28);
        const hit = try c.control(id("sidebar.all"), row, true);
        const selected = s.log.branch_filter.len == 0 or std.mem.eql(u8, s.log.branch_filter, "--all");
        if (selected or hit.hovered) try ui.glass.paintGlassRowHighlight(c, row, 7, if (selected) 1 else 0, 1);
        try c.icon(.layers, rect(row.x + 8, row.y + 7.5, 13, 13), if (selected) p.accent else p.icon_muted);
        try c.labelWeight(rect(row.x + 26, row.y, @max(0, row.w - 32), row.h), tr(s.language, "All", "全部"), 12, if (selected) .semibold else .medium, if (selected) p.text else p.text_muted, false);
        if (hit.clicked) sink.emit(.{ .git_log_query = .{ .branch = "", .query = s.log_search.text(), .first_parent = s.first_parent } });
        y += 29;
    }
    // 2. HEAD row (with current branch muted on right)
    {
        const row = rect(list_r.x, y, list_r.w, 28);
        const hit = try c.control(id("sidebar.head"), row, true);
        const selected = std.mem.eql(u8, s.log.branch_filter, "HEAD");
        if (selected or hit.hovered) try ui.glass.paintGlassRowHighlight(c, row, 7, if (selected) 1 else 0, 1);
        try c.icon(.git_branch, rect(row.x + 8, row.y + 7.5, 13, 13), if (selected) p.accent else p.icon_muted);
        try c.labelWeight(rect(row.x + 26, row.y, 44, row.h), "HEAD", 12, if (selected) .semibold else .medium, if (selected) p.text else p.text_muted, false);
        if (head.name.len > 0 and row.w > 96) {
            try c.labelStyled(rect(row.x + 70, row.y, row.w - 76, row.h), head.name, .{
                .px = 11,
                .mono = true,
                .align_x = .right,
                .color = p.text_subtle,
                .ellipsis = true,
            });
        }
        if (hit.clicked) sink.emit(.{ .git_log_query = .{ .branch = "HEAD", .query = s.log_search.text(), .first_parent = s.first_parent } });
        y += 32;
    }

    // 3. Local branches & Remote branches groups
    for (counts, 0..) |count, group| {
        const header = rect(list_r.x, y, list_r.w, 24);
        const has_plus = group == 0;
        const toggle_r = rect(header.x, header.y, header.w - (if (has_plus) @as(f32, 22) else 0), header.h);
        if ((try c.control(w.childId(id("sidebar.group"), group), toggle_r, true)).clicked) {
            s.branch_collapsed[group] = !s.branch_collapsed[group];
        }
        try c.icon(if (s.branch_collapsed[group]) .chevron_right else .chevron_down, rect(header.x + 4, y + 6.5, 11, 11), p.icon_muted);
        try c.labelWeight(rect(header.x + 19, y, @max(0, header.w - (if (has_plus) @as(f32, 64) else 44)), 24), if (group == 0) tr(s.language, "Local branches", "本地分支") else tr(s.language, "Remote branches", "远程分支"), 11, .medium, p.text_muted, false);
        const count_x = if (has_plus) header.right() - 44 else header.right() - 24;
        try c.labelStyled(rect(count_x, y, 20, 24), try std.fmt.allocPrint(c.temp(), "{d}", .{count}), .{ .px = 10.5, .mono = true, .align_x = .right, .color = p.text_subtle });
        if (has_plus) {
            if ((try w.iconButton(c, id("sidebar.new_branch"), rect(header.right() - 20, y + 2, 20, 20), .plus, .{
                .tooltip = tr(s.language, "New branch", "新建分支"),
            })).clicked) {
                try s.beginGitOp(.create_branch, s.log.current_branch, "", sink);
                c.requestFrame();
            }
        }
        y += 26;
        if (s.branch_collapsed[group]) continue;
        for (branches, 0..) |br, bi| {
            if (@intFromBool(br.remote) != group) continue;
            const row = rect(list_r.x, y, list_r.w, 26);
            const selected = std.mem.eql(u8, s.log.branch_filter, br.name);
            const is_cur = head.isCurrent(br);
            const can_checkout = !is_cur;
            const can_delete = !is_cur and !br.remote;
            const trail_w: f32 = (if (can_checkout) @as(f32, 20) else 0) + (if (can_delete) @as(f32, 20) else 0);
            const hit = try c.control(w.childId(id("sidebar.branch"), bi), rect(row.x, row.y, @max(0, row.w - trail_w), row.h), true);
            if (selected or hit.hovered) try ui.glass.paintGlassRowHighlight(c, row, 7, if (selected) 1 else 0, 1);
            if (is_cur) {
                try c.box(rect(row.x + 9, row.y + 10, 6, 6), 3, p.accent);
            } else {
                try c.icon(.git_branch, rect(row.x + 6, row.y + 7, 12, 12), p.icon_muted);
            }
            try c.labelStyled(rect(row.x + 22, row.y, @max(0, row.w - 24 - trail_w), row.h), br.name, .{
                .px = 11.5,
                .mono = true,
                .weight = if (is_cur or selected) .semibold else .regular,
                .color = if (is_cur or selected) p.text else p.text_muted,
                .ellipsis = true,
            });
            if (hit.clicked) {
                const next_branch = if (selected) "" else br.name;
                sink.emit(.{ .git_log_query = .{ .branch = next_branch, .query = s.log_search.text(), .skip = 0, .first_parent = s.first_parent } });
            }
            var ax = row.right();
            if (can_delete) {
                ax -= 20;
                if ((try w.iconButton(c, w.childId(id("sidebar.del"), bi), rect(ax, row.y + 3, 20, 20), .trash, .{
                    .tooltip = tr(s.language, "Delete branch", "删除分支"),
                })).clicked) {
                    try s.beginGitOp(.delete_branch, br.name, "", sink);
                }
            }
            if (can_checkout) {
                ax -= 20;
                if ((try w.iconButton(c, w.childId(id("sidebar.co"), bi), rect(ax, row.y + 3, 20, 20), .corner_down_right, .{
                    .tooltip = if (br.remote) tr(s.language, "Checkout & track", "检出并跟踪") else tr(s.language, "Checkout branch", "切换分支"),
                })).clicked) {
                    sink.emit(.{ .git_checkout = br });
                }
            }
            y += 27;
        }
        y += 4;
    }
}

fn copyToClipboard(c: *C, text: str) void {
    if (c.clipboard) |cb| cb.write(cb.context, text) catch {} else if (c.window) |win| win.clipboardWrite(text) catch {};
}

fn statusColor(p: ui.theme.Palette, status: str) Color {
    if (status.len == 0) return p.text_muted;
    return switch (status[0]) {
        'A' => p.success,
        'D' => p.danger,
        'R', 'C' => p.info,
        else => p.warning,
    };
}

fn paintCommitDetailsPane(c: *C, panel: Rect, s: *State, commits: []const protocol.GitCommitInfo, sink: Sink) !void {
    const p = c.palette;
    try c.box(panel, 0, ui.theme.surfaceFor(p, .inset));

    // Inline diff view mode: shown when user clicked a file OR when test injected a commit patch without commit_detail.
    if (s.diff_open or (s.preview_ready and s.commit_detail == null)) {
        if (s.preview_ready) {
            const file_names = try s.preview.fileNames(c.temp());
            if (file_names.len == 0) {
                try c.label(panel, tr(s.language, "No changed files", "没有已更改文件"), 12.5, p.text_muted, true);
                return;
            }
            var hx = panel.x + 8;
            if (s.commit_detail != null) {
                const back_r = rect(hx, panel.y + 5, 26, 26);
                if ((try w.iconButton(c, id("git.diff.back"), back_r, .arrow_left, .{ .tooltip = tr(s.language, "Back to commit details", "返回提交详情") })).clicked) {
                    s.diff_open = false;
                    c.requestFrame();
                    return;
                }
                hx = back_r.right() + 4;
            }
            const restore_w: f32 = if (panel.w >= 320) 78 else 0;
            const header = rect(hx, panel.y + 5, @max(40, panel.right() - hx - restore_w - 14), 26);
            if (file_names.len > 1) {
                const pick = try w.dropdownWithIcons(c, id("preview.files"), header, file_names, s.preview_file, &s.preview_menu, .files);
                if (pick.changed) s.preview.scroll = 0;
                s.preview_file = pick.index;
            } else {
                try c.fileIcon(file_names[0], rect(header.x, header.y + 5, 16, 16));
                try c.labelStyled(header.inset(.{ .left = 20 }), file_names[0], .{ .px = 12, .color = p.text, .ellipsis = true });
            }
            if (restore_w > 0) {
                const cur_file = file_names[@min(s.preview_file, file_names.len - 1)];
                const commit_hash = if (s.commit_detail) |d| d.hash else if (s.commit_index < commits.len) commits[s.commit_index].hash else "";
                if ((try w.button(c, ids.restore_file, rect(panel.right() - restore_w - 8, panel.y + 5, restore_w, 26), .{
                    .variant = .ghost,
                    .label = tr(s.language, "Restore", "恢复文件"),
                })).clicked) {
                    try s.beginGitOp(.restore_file, commit_hash, cur_file, sink);
                    c.requestFrame();
                }
            }
            try c.divider(rect(panel.x, panel.y + 35, panel.w, 1));
            try diff.paintDiff(c, rect(panel.x, panel.y + 36, panel.w, @max(0, panel.h - 36)), &s.preview, s.preview_file, false, ids.preview, s.language);
        } else {
            if (s.commit_detail != null) {
                if ((try w.iconButton(c, id("git.diff.back"), rect(panel.x + 8, panel.y + 5, 26, 26), .arrow_left, .{ .tooltip = tr(s.language, "Back to commit details", "返回提交详情") })).clicked) {
                    s.diff_open = false;
                    c.requestFrame();
                    return;
                }
            }
            try c.label(panel, tr(s.language, "Loading commit diff…", "正在加载提交差异…"), 12.5, p.text_muted, true);
        }
        return;
    }

    // Commit Overview & Changed Files inspector (aligned 1:1 with production right pane)
    const fallback_cm = if (s.commit_index < commits.len) commits[s.commit_index] else protocol.GitCommitInfo{};
    const det: protocol.GitCommitDetail = if (s.commit_detail) |d|
        (if (s.selected_commit == commitId(d.hash)) d else protocol.GitCommitDetail{
            .hash = fallback_cm.hash,
            .short_hash = fallback_cm.short_hash,
            .parents = fallback_cm.parents,
            .author_name = fallback_cm.author_name,
            .author_email = fallback_cm.author_email,
            .author_unix = fallback_cm.author_unix,
            .subject = fallback_cm.subject,
            .refs = fallback_cm.refs,
        })
    else
        .{
            .hash = fallback_cm.hash,
            .short_hash = fallback_cm.short_hash,
            .parents = fallback_cm.parents,
            .author_name = fallback_cm.author_name,
            .author_email = fallback_cm.author_email,
            .author_unix = fallback_cm.author_unix,
            .subject = fallback_cm.subject,
            .refs = fallback_cm.refs,
        };
    if (det.hash.len == 0) {
        try c.label(panel, tr(s.language, "Select a commit to inspect", "选择一条提交查看详情"), 12.5, p.text_muted, true);
        return;
    }

    const inner_x = panel.x + 12;
    const inner_w = @max(40, panel.w - 24);
    var y = panel.y + 10;

    // 1. Wrapped commit subject
    {
        var subj_lines = try c.text.layoutLines(c.temp(), det.subject, .{ .px = 13 * c.scale, .weight = .semibold }, inner_w * c.scale, .word, false);
        defer subj_lines.deinit();
        const max_h: f32 = 58;
        const lh = @min(max_h, @ceil(subj_lines.metrics.height / c.scale) + 2);
        try c.scene.pushClip(c.pixels(rect(inner_x, y, inner_w, lh)), 0);
        try subj_lines.emitGlyphs(c.scene, inner_x * c.scale, y * c.scale, p.text);
        try c.scene.popClip();
        y += lh + 6;
    }

    // 2. Ref pills
    const refs = det.refs orelse &.{};
    if (refs.len > 0) {
        var rx = inner_x;
        for (refs) |ref| {
            const avail = inner_x + inner_w - rx;
            if (avail < 48) {
                rx = inner_x;
                y += 23;
            }
            const pw = try paintRefPill(c, rx, y, inner_w, ref);
            rx += pw + 5;
        }
        y += 24;
    }

    // 3. Commit body (if present)
    if (det.body.len > 0) {
        var body_lines = try c.text.layoutLines(c.temp(), det.body, .{ .px = 11.5 * c.scale }, inner_w * c.scale, .word, false);
        defer body_lines.deinit();
        const max_bh: f32 = 64;
        const bh = @min(max_bh, @ceil(body_lines.metrics.height / c.scale) + 2);
        try c.scene.pushClip(c.pixels(rect(inner_x, y, inner_w, bh)), 0);
        try body_lines.emitGlyphs(c.scene, inner_x * c.scale, y * c.scale, p.text_muted);
        try c.scene.popClip();
        y += bh + 6;
    }

    // 4. Author + Date row
    {
        const dt = try dateTimeLabel(c, det.author_unix);
        const dt_w: f32 = if (dt.len > 0) 106 else 0;
        const author = if (det.author_email.len > 0)
            try std.fmt.allocPrint(c.temp(), "{s} <{s}>", .{ det.author_name, det.author_email })
        else
            det.author_name;
        try c.labelStyled(rect(inner_x, y, @max(40, inner_w - dt_w - 6), 17), author, .{ .px = 11, .color = p.text_muted, .ellipsis = true });
        if (dt_w > 0) {
            try c.labelStyled(rect(inner_x + inner_w - dt_w, y, dt_w, 17), dt, .{ .px = 10.5, .mono = true, .align_x = .right, .color = p.text_subtle });
        }
        y += 22;
    }

    // 5. Action chips row: [📋 hash] [⑂ 新建分支] [✎ 修改说明] [… actions]   [↑ parent]
    {
        var ax = inner_x;
        const short_h = if (det.short_hash.len > 0) det.short_hash else det.hash[0..@min(7, det.hash.len)];
        const copy_w: f32 = @ceil(num(short_h.len) * 6.8) + 28;
        const copy_r = rect(ax, y, copy_w, 24);
        const copy_hit = try c.control(id("git.det.copy"), copy_r, true);
        try c.border(copy_r, 6, if (copy_hit.hovered) p.surface_hover else p.surface, p.border_subtle, 1 / c.scale);
        try c.icon(.copy, rect(copy_r.x + 6, copy_r.y + 6, 12, 12), p.icon_muted);
        try c.labelStyled(rect(copy_r.x + 21, copy_r.y, copy_r.w - 25, copy_r.h), short_h, .{ .px = 11, .mono = true, .color = p.text });
        if (copy_hit.clicked) copyToClipboard(c, det.hash);
        ax = copy_r.right() + 5;

        const nb_lbl = tr(s.language, "New branch", "新建分支");
        const nb_m = try c.text.measure(nb_lbl, .{ .px = 11 * c.scale, .weight = .medium }, 0);
        const nb_w = @ceil(nb_m.width / c.scale) + 26;
        if (ax + nb_w <= inner_x + inner_w) {
            const nb_r = rect(ax, y, nb_w, 24);
            const nb_hit = try c.control(id("git.det.new_branch"), nb_r, true);
            try c.border(nb_r, 6, if (nb_hit.hovered) p.surface_hover else p.surface, p.border_subtle, 1 / c.scale);
            try c.icon(.git_branch, rect(nb_r.x + 6, nb_r.y + 6, 12, 12), p.icon_muted);
            try c.labelWeight(rect(nb_r.x + 20, nb_r.y, nb_r.w - 24, nb_r.h), nb_lbl, 11, .medium, p.text, false);
            if (nb_hit.clicked) {
                try s.beginGitOp(.create_branch, det.hash, "", sink);
                c.requestFrame();
            }
            ax = nb_r.right() + 5;
        }

        const is_head = fallback_cm.is_head or (s.log.head_hash.len > 0 and std.mem.eql(u8, s.log.head_hash, det.hash));
        if (is_head) {
            const am_lbl = tr(s.language, "Edit message", "修改说明");
            const am_m = try c.text.measure(am_lbl, .{ .px = 11 * c.scale, .weight = .medium }, 0);
            const am_w = @ceil(am_m.width / c.scale) + 26;
            if (ax + am_w > inner_x + inner_w) {
                ax = inner_x;
                y += 28;
            }
            const am_r = rect(ax, y, am_w, 24);
            const am_hit = try c.control(id("git.det.amend"), am_r, true);
            try c.border(am_r, 6, if (am_hit.hovered) p.surface_hover else p.surface, p.border_subtle, 1 / c.scale);
            try c.icon(.pencil, rect(am_r.x + 6, am_r.y + 6, 12, 12), p.icon_muted);
            try c.labelWeight(rect(am_r.x + 20, am_r.y, am_r.w - 24, am_r.h), am_lbl, 11, .medium, p.text, false);
            if (am_hit.clicked) {
                try s.beginGitOp(.amend, det.hash, det.subject, sink);
                c.requestFrame();
            }
            ax = am_r.right() + 5;
        }

        // Second row: compact "More" action button + cascading frosted Liquid Glass menu (`ids.git_ops_menu`)
        // and right-aligned parent jump pill.
        y += 28;
        const ops_lbl = tr(s.language, "More", "更多");
        const ops_m = try c.text.measure(ops_lbl, .{ .px = 11.5 * c.scale, .weight = .medium }, 0);
        const ops_w = @min(@max(@as(f32, 56), inner_w - 86), @ceil(ops_m.width / c.scale) + 34);
        const ops_r = rect(inner_x, y, ops_w, 24);
        const ops_hit = try w.button(c, ids.git_ops_menu, ops_r, .{
            .variant = .subtle,
            .leading = .ellipsis,
            .label = ops_lbl,
        });
        const ops_opened = ops_hit.clicked and !s.git_ops_open;
        if (ops_hit.clicked) {
            s.git_ops_open = !s.git_ops_open;
            c.requestFrame();
        }
        const ops_menu_id = w.childId(ids.git_ops_menu, 1);
        if (s.git_ops_open or w.popoverMounted(c, ops_menu_id)) {
            const branch_sub = [_]w.RichMenuItem{
                .{ .label = opLabel(s.language, .create_branch), .icon = .git_branch },
                .{ .label = opLabel(s.language, .rename_branch), .icon = .pencil },
                .{ .label = opLabel(s.language, .delete_branch), .icon = .trash, .danger = true, .separator_before = true },
            };
            const tag_sub = [_]w.RichMenuItem{
                .{ .label = opLabel(s.language, .create_tag), .icon = .pin },
                .{ .label = opLabel(s.language, .delete_tag), .icon = .trash, .danger = true },
            };
            const reset_sub = [_]w.RichMenuItem{
                .{ .label = opLabel(s.language, .reset_soft), .icon = .rotate_ccw },
                .{ .label = opLabel(s.language, .reset_mixed), .icon = .rotate_ccw, .danger = true },
                .{ .label = opLabel(s.language, .reset_hard), .icon = .alert_triangle, .danger = true, .separator_before = true },
            };
            const ops_items = [_]w.RichMenuItem{
                .{ .label = tr(s.language, "Branch", "分支"), .icon = .git_branch, .children = &branch_sub },
                .{ .label = tr(s.language, "Tag", "标签"), .icon = .pin, .children = &tag_sub },
                .{ .label = opLabel(s.language, .cherry_pick), .icon = .git_commit, .separator_before = true },
                .{ .label = opLabel(s.language, .revert), .icon = .undo_2 },
                .{ .label = opLabel(s.language, .amend), .icon = .pencil },
                .{ .label = opLabel(s.language, .merge), .icon = .git_fork, .separator_before = true },
                .{ .label = opLabel(s.language, .rebase), .icon = .git_compare, .danger = true },
                .{ .label = tr(s.language, "Reset", "重置"), .icon = .rotate_ccw, .danger = true, .children = &reset_sub },
                .{ .label = opLabel(s.language, .restore_file), .icon = .file_text, .danger = true, .separator_before = true },
            };
            const picked = try w.richContextMenuWithSub(c, ops_menu_id, ops_r, &ops_items, &s.git_ops_open, .{
                .min_width = 176,
                .opened_this_frame = ops_opened,
            });
            if (picked.changed) {
                const op: ?ws.GitOpKind = switch (picked.index) {
                    0 => if (picked.sub_index) |si| switch (si) {
                        0 => .create_branch,
                        1 => .rename_branch,
                        2 => .delete_branch,
                        else => null,
                    } else null,
                    1 => if (picked.sub_index) |si| switch (si) {
                        0 => .create_tag,
                        1 => .delete_tag,
                        else => null,
                    } else null,
                    2 => .cherry_pick,
                    3 => .revert,
                    4 => .amend,
                    5 => .merge,
                    6 => .rebase,
                    7 => if (picked.sub_index) |si| switch (si) {
                        0 => .reset_soft,
                        1 => .reset_mixed,
                        2 => .reset_hard,
                        else => null,
                    } else null,
                    8 => .restore_file,
                    else => null,
                };
                if (op) |kind| {
                    try s.beginGitOp(kind, det.hash, if (kind == .amend) det.subject else "", sink);
                    c.requestFrame();
                }
            }
        }

        const parents = det.parents orelse &.{};
        if (parents.len > 0) {
            const p0 = parents[0];
            const p_short = p0[0..@min(7, p0.len)];
            const p_lbl = try std.fmt.allocPrint(c.temp(), "↑ {s}", .{p_short});
            const pw: f32 = 76;
            const pr = rect(inner_x + inner_w - pw, y, pw, 24);
            const phit = try c.control(id("git.det.parent"), pr, true);
            try c.border(pr, 6, if (phit.hovered) p.surface_hover else p.surface, p.border_subtle, 1 / c.scale);
            try c.labelStyled(pr, p_lbl, .{ .px = 11, .mono = true, .align_x = .center, .color = p.text_muted });
            if (phit.clicked) {
                for (commits, 0..) |cm, ci| {
                    if (std.mem.eql(u8, cm.hash, p0)) {
                        selectCommitEntry(s, ci, cm.hash, sink);
                        c.requestFrame();
                        break;
                    }
                }
            }
        }
        y += 32;
    }

    try c.divider(rect(panel.x, y, panel.w, 1));
    y += 8;

    // 6. Changed files summary + scrollable file list
    const files = det.files orelse &.{};
    if (s.commit_detail == null or !std.mem.eql(u8, s.commit_detail.?.hash, det.hash)) {
        try c.label(rect(inner_x, y, inner_w, 28), tr(s.language, "Loading changed files…", "正在加载变更文件…"), 12, p.text_muted, false);
        return;
    }
    {
        const hdr_lbl = try std.fmt.allocPrint(c.temp(), "{d} {s}", .{ files.len, tr(s.language, "changed files", "个已变更文件") });
        const hm = try c.text.measure(hdr_lbl, .{ .px = 11.5 * c.scale, .weight = .medium }, 0);
        const hw = @ceil(hm.width / c.scale) + 6;
        try c.labelWeight(rect(inner_x, y, hw, 20), hdr_lbl, 11.5, .medium, p.text, false);
        var sx = inner_x + hw + 6;
        if (det.total_added > 0) {
            const add_s = try std.fmt.allocPrint(c.temp(), "+{d}", .{det.total_added});
            const am = try c.text.measure(add_s, .{ .px = 11 * c.scale, .mono = true, .weight = .medium }, 0);
            const aw = @ceil(am.width / c.scale) + 4;
            try c.labelStyled(rect(sx, y, aw, 20), add_s, .{ .px = 11, .mono = true, .weight = .medium, .color = p.success });
            sx += aw + 6;
        }
        if (det.total_removed > 0) {
            const rem_s = try std.fmt.allocPrint(c.temp(), "-{d}", .{det.total_removed});
            const rm = try c.text.measure(rem_s, .{ .px = 11 * c.scale, .mono = true, .weight = .medium }, 0);
            const rw = @ceil(rm.width / c.scale) + 4;
            try c.labelStyled(rect(sx, y, rw, 20), rem_s, .{ .px = 11, .mono = true, .weight = .medium, .color = p.danger });
        }
        y += 26;
    }

    const list_r = rect(panel.x + 6, y, @max(0, panel.w - 12), @max(0, panel.bottom() - y - 6));
    if (list_r.h <= 4) return;
    if (files.len == 0) {
        try c.label(list_r, tr(s.language, "No changed files", "没有已更改文件"), 12, p.text_muted, true);
        return;
    }
    const fwheel = id("git.det.files.scroll");
    const old_clip = c.layer.clip;
    const old_wheel = c.layer.wheel;
    c.layer.clip = old_clip.intersect(list_r);
    c.layer.wheel = fwheel;
    defer {
        c.layer.clip = old_clip;
        c.layer.wheel = old_wheel;
    }
    try c.scene.pushClip(c.pixels(list_r), 0);
    defer c.scene.popClip() catch unreachable;
    try c.region(fwheel, list_r, false, .default);
    const total_h = num(files.len) * 28;
    const fres = try c.smoothScroll(fwheel, &s.details_files_scroll, @max(0, total_h - list_r.h), .{});

    var fy = list_r.y - fres.snapped;
    for (files, 0..) |cf, fi| {
        const frow = rect(list_r.x, fy, list_r.w, 28);
        fy += 28;
        if (frow.bottom() < list_r.y or frow.y > list_r.bottom()) continue;
        const fhit = try c.control(w.childId(id("git.det.file"), fi), frow, true);
        if (fhit.hovered) try ui.glass.paintGlassRowHighlight(c, frow, 6, 0, 1);

        const st_lbl = if (cf.status.len > 0) cf.status[0..1] else "M";
        try c.labelStyled(rect(frow.x + 6, frow.y, 14, frow.h), st_lbl, .{
            .px = 11,
            .mono = true,
            .weight = .semibold,
            .align_x = .center,
            .color = statusColor(p, st_lbl),
        });
        try c.fileIcon(cf.path, rect(frow.x + 24, frow.y + 6.5, 15, 15));

        var stat_right = frow.right() - 6;
        if (cf.removed > 0) {
            const ds = try std.fmt.allocPrint(c.temp(), "-{d}", .{cf.removed});
            const dw = @ceil((try c.text.measure(ds, .{ .px = 10.5 * c.scale, .mono = true }, 0)).width / c.scale) + 2;
            stat_right -= dw;
            try c.labelStyled(rect(stat_right, frow.y, dw, frow.h), ds, .{ .px = 10.5, .mono = true, .color = p.danger });
            stat_right -= 5;
        }
        if (cf.added > 0) {
            const as = try std.fmt.allocPrint(c.temp(), "+{d}", .{cf.added});
            const aw = @ceil((try c.text.measure(as, .{ .px = 10.5 * c.scale, .mono = true }, 0)).width / c.scale) + 2;
            stat_right -= aw;
            try c.labelStyled(rect(stat_right, frow.y, aw, frow.h), as, .{ .px = 10.5, .mono = true, .color = p.success });
            stat_right -= 8;
        }

        const base = std.fs.path.basename(cf.path);
        const dir_part = std.fs.path.dirname(cf.path) orelse "";
        const text_x = frow.x + 44;
        const text_w = @max(0, stat_right - text_x);
        if (dir_part.len > 0 and text_w > 90) {
            const bm = try c.text.measure(base, .{ .px = 11.5 * c.scale, .weight = .medium }, 0);
            const bw = @min(text_w * 0.65, @ceil(bm.width / c.scale) + 4);
            try c.labelStyled(rect(text_x, frow.y, bw, frow.h), base, .{ .px = 11.5, .weight = .medium, .color = p.text, .ellipsis = true });
            try c.labelStyled(rect(text_x + bw + 4, frow.y, @max(0, text_w - bw - 4), frow.h), dir_part, .{ .px = 11, .color = p.text_subtle, .ellipsis = true });
        } else {
            try c.labelStyled(rect(text_x, frow.y, text_w, frow.h), base, .{ .px = 11.5, .weight = .medium, .color = p.text, .ellipsis = true });
        }

        if (fhit.clicked) {
            if (s.preview_ready) {
                const names = try s.preview.fileNames(c.temp());
                for (names, 0..) |nm, ni| {
                    if (std.mem.eql(u8, nm, cf.path)) {
                        s.preview_file = ni;
                        s.preview.scroll = 0;
                        break;
                    }
                }
            }
            s.diff_open = true;
            c.requestFrame();
        }
    }
}

// Reserve the whole hit strip so it never steals the commit list scrollbar.
const split_gap: f32 = 8;
const LogSplit = enum {
    branches,
    details,
    bottom,

    fn handle(edge: LogSplit) u64 {
        return switch (edge) {
            .branches => ids.branches_split,
            .details => ids.details_split,
            .bottom => ids.bottom_split,
        };
    }

    fn size(edge: LogSplit, c: *C, saved: *?f32, fallback: f32, min: f32, max: f32) !f32 {
        const key = edge.handle();
        const sign: f32 = if (edge == .branches) 1 else -1;
        const vertical = edge == .bottom;
        // Constrain the displayed size only. A short-lived window resize must
        // not overwrite the user's preferred size.
        var current = std.math.clamp(saved.* orelse fallback, min, max);
        for (c.events.items) |ev| {
            if (ev.target != key) continue;
            const mem = try c.memory(key);
            switch (ev.input) {
                .down => |pt| {
                    mem.scalar = if (vertical) pt.y else pt.x;
                    mem.scroll_x = current;
                    mem.flag = false;
                },
                .move, .up => |pt| {
                    if (ev.input == .move and !ev.dragging) continue;
                    const delta = (if (vertical) pt.y else pt.x) - mem.scalar;
                    if (mem.flag or @abs(delta) >= 2) {
                        mem.flag = true;
                        mem.stamp = 0;
                        saved.* = std.math.clamp(mem.scroll_x + sign * delta, min, max);
                    } else if (ev.clicked) {
                        if (mem.stamp > c.now and @abs(mem.last_click_x - pt.x) < 5 and @abs(mem.last_click_y - pt.y) < 5) {
                            saved.* = null;
                            mem.stamp = 0;
                        } else {
                            mem.stamp = c.now + 0.35;
                            mem.last_click_x = pt.x;
                            mem.last_click_y = pt.y;
                        }
                    }
                },
                .key => |k| {
                    const step: f32 = if (k.mods.shift) 32 else 8;
                    if (k.code == .home) {
                        saved.* = null;
                    } else if (k.code == (if (vertical) w.Key.up else w.Key.left)) {
                        saved.* = std.math.clamp(current - sign * step, min, max);
                    } else if (k.code == (if (vertical) w.Key.down else w.Key.right)) {
                        saved.* = std.math.clamp(current + sign * step, min, max);
                    } else continue;
                    mem.stamp = 0;
                },
                else => continue,
            }
            current = std.math.clamp(saved.* orelse fallback, min, max);
        }
        return current;
    }

    fn paint(edge: LogSplit, c: *C, gap: Rect) !void {
        if (gap.isEmpty()) return;
        const key = edge.handle();
        const vertical = edge == .bottom;
        try c.region(key, gap, true, if (vertical) .resize_vertical else .resize_horizontal);
        const active = c.pressed == key or (c.layout.focused == key and c.focus_visible);
        const hover = c.hovered == key;
        const ink = if (active) c.palette.accent else if (hover) c.palette.border_strong else c.palette.border_subtle;
        const x = gap.x + gap.w / 2;
        const y = gap.y + gap.h / 2;
        try c.box(if (vertical) rect(gap.x, y, gap.w, 1) else rect(x, gap.y, 1, gap.h), 0, ink);
        const len = @min(if (vertical) gap.w else gap.h, if (active) @as(f32, 54) else 36);
        try c.box(if (vertical) rect(x - len / 2, y - 1, len, 3) else rect(x - 1, y - len / 2, 3, len), 1.5, if (active or hover) c.palette.accent else c.palette.border_strong);
    }
};

pub fn paintLog(c: *C, r: Rect, s: *State, sink: Sink) !void {
    try syncButtons(c, r, s, sink);
    const top = r.y + 38;
    try paintPendingGitOpModal(c, s, sink);

    const avail_h = @max(0, r.bottom() - top);
    const commits = s.log.commits orelse &.{};
    s.reconcileCommit(commits);
    try s.ensureGraph();

    const show_details = s.details_open and s.selected_commit != null;
    const side_details = show_details and r.w >= 620;
    const auto_right: f32 = if (side_details)
        std.math.clamp(r.w * (if (s.diff_open) @as(f32, 0.44) else 0.34), if (s.diff_open) @as(f32, 310) else 280, if (s.diff_open) @as(f32, 480) else 380)
    else
        0;
    // Base visibility on the window, not the dragged width. The opposite
    // pane stays put and the list retains enough space for a subject and hash.
    const branches = s.branch_sidebar_open and r.w - auto_right >= 420;
    const left_gap: f32 = if (branches) split_gap else 0;
    const right_gap: f32 = if (side_details) split_gap else 0;
    const budget = r.w - left_gap - right_gap - 260;
    const min_right: f32 = if (s.diff_open) 310 else 280;
    const reserved = if (side_details) std.math.clamp(s.layout.Details orelse auto_right, min_right, budget - @as(f32, if (branches) 128 else 0)) else 0;
    const sidebar_w = if (branches) try LogSplit.branches.size(c, &s.layout.Branches, @min(176, r.w * 0.22), 128, budget - reserved) else 0;
    const right_w = if (side_details) try LogSplit.details.size(c, &s.layout.Details, auto_right, min_right, budget - sidebar_w) else 0;

    if (sidebar_w > 0) {
        try paintBranchSidebar(c, rect(r.x, top, sidebar_w, avail_h), s, sink);
        try LogSplit.branches.paint(c, rect(r.x + sidebar_w, top, left_gap, avail_h));
    }

    const center_w = @max(0, r.w - sidebar_w - left_gap - right_w - right_gap);
    const body = rect(r.x + sidebar_w + left_gap, top, center_w, avail_h);

    if (commits.len == 0) {
        _ = try w.emptyState(c, body, .folder_git, tr(s.language, "No commits", "暂无提交"), "", "");
        return;
    }

    const previous_data = c.user_data;
    var data = Rows{ .state = s, .sink = sink };
    c.user_data = &data;
    defer c.user_data = previous_data;

    // Sticky column header row (提交 | 时间 | 哈希)
    const hdr_h: f32 = 26;
    const hdr_r = rect(body.x, body.y, body.w, hdr_h);
    try c.divider(rect(hdr_r.x, hdr_r.bottom() - 1, hdr_r.w, 1));
    try c.labelWeight(rect(hdr_r.x + 12, hdr_r.y, 80, hdr_h), tr(s.language, "Commit", "提交"), 11, .medium, c.palette.text_subtle, false);
    if (body.w >= 260) {
        try c.labelStyled(rect(hdr_r.right() - 72, hdr_r.y, 62, hdr_h), tr(s.language, "Hash", "哈希"), .{ .px = 11, .weight = .medium, .align_x = .right, .color = c.palette.text_subtle });
    }
    if (body.w >= 330) {
        try c.labelStyled(rect(hdr_r.right() - 146, hdr_r.y, 66, hdr_h), tr(s.language, "Date", "时间"), .{ .px = 11, .weight = .medium, .align_x = .right, .color = c.palette.text_subtle });
    }

    const load_more_h: f32 = if (s.log.has_more) 38 else 0;
    const bottom_details = show_details and !side_details;
    const total_list_area = @max(0, body.h - hdr_h);
    const gap_h: f32 = if (bottom_details) @min(split_gap, total_list_area) else 0;
    const usable_h = total_list_area - gap_h;
    const min_list = @min(usable_h * 0.5, 32 + load_more_h);
    const bottom_h = if (bottom_details) try LogSplit.bottom.size(c, &s.layout.Bottom, @floor(usable_h * 0.5), @min(104, usable_h * 0.5), usable_h - min_list) else 0;
    const height = usable_h - bottom_h;
    const list_h = @max(0, height - load_more_h);
    const list_rect = rect(body.x, body.y + hdr_h, body.w, list_h);
    var incoming_commit_scroll = false;
    for (c.events.items) |ev| {
        if (ev.target == ids.log and ev.input == .scroll) {
            incoming_commit_scroll = true;
            break;
        }
    }
    const suppress_commit_hover = c.pressed == null and !c.selection.state.dragging and (s.commit_list.isActivelyScrolling() or incoming_commit_scroll);
    const saved_commit_hover = c.hovered;
    if (suppress_commit_hover) c.hovered = null;
    const commit_first = c.scene.items.items.len;
    const commit_regions_before = c.layout.regions.items.len;
    var commit_rows_end: usize = commit_first;
    var commit_paint_rect = list_rect;
    {
        defer if (suppress_commit_hover) {
            c.hovered = saved_commit_hover;
        };
        try w.virtualListViewWithOptions(c, ids.log, list_rect, &s.commit_list, commits.len, commitRow, .{
            .out_rows_end = &commit_rows_end,
            .out_paint_rect = &commit_paint_rect,
        });
    }
    const commit_scroll_changed = s.painted_commit_scroll != null and s.painted_commit_scroll.? != s.commit_list.scroll_y;
    const commit_scrolling = s.commit_list.isActivelyScrolling();
    if ((commit_scroll_changed or commit_scrolling) and commit_rows_end > commit_first and !c.scroll_edge_fade) {
        const eff_hovered: ?u64 = if (suppress_commit_hover) null else c.hovered;
        var row_hovered: u64 = 0;
        var row_pressed: u64 = 0;
        var row_focused: u64 = 0;
        for (c.layout.regions.items[commit_regions_before..]) |reg| {
            if (reg.id == ids.log) continue;
            if (eff_hovered != null and reg.id == eff_hovered.?) row_hovered = reg.id;
            if (c.pressed != null and reg.id == c.pressed.?) row_pressed = reg.id;
            if (c.layout.focused != null and reg.id == c.layout.focused.?) row_focused = reg.id;
        }
        var kh = std.hash.Wyhash.init(0x67697463);
        const total_h = s.commit_list.totalHeight();
        kh.update(std.mem.asBytes(&s.graph_src_ptr));
        kh.update(std.mem.asBytes(&s.graph_src_len));
        kh.update(std.mem.asBytes(&s.graph_first_hash));
        kh.update(std.mem.asBytes(&s.selected_commit));
        kh.update(std.mem.asBytes(&total_h));
        kh.update(std.mem.asBytes(&s.language));
        kh.update(std.mem.asBytes(&list_rect.w));
        kh.update(std.mem.asBytes(&c.scale));
        kh.update(std.mem.asBytes(&c.palette.dark));
        kh.update(std.mem.asBytes(&c.palette.preset));
        kh.update(std.mem.asBytes(&c.palette.glass_level));
        kh.update(std.mem.asBytes(&row_hovered));
        kh.update(std.mem.asBytes(&row_pressed));
        kh.update(std.mem.asBytes(&row_focused));
        const scale_f64: f64 = @max(1.0, @as(f64, c.scale));
        const scroll_px: i32 = @intFromFloat(@round(s.commit_list.scroll_y * scale_f64));
        c.attachScrollBlit(commit_first, commit_rows_end, commit_paint_rect, scroll_px, kh.final(), false);
    }
    s.painted_commit_scroll = s.commit_list.scroll_y;

    if (s.log.has_more and height >= load_more_h) {
        const bar_r = rect(body.x, body.y + hdr_h + list_h, body.w, load_more_h);
        try c.box(bar_r, 0, ui.theme.withAlpha(c.palette.toolbar, ui.theme.glassTint(0.28, c.palette.glass_level)));
        try c.divider(rect(bar_r.x, bar_r.y, bar_r.w, 1));

        const more_lbl = tr(s.language, "Load more commits", "加载更多提交");
        const more_m = try c.text.measure(more_lbl, .{ .px = 11.5 * c.scale, .weight = .medium }, 0);
        const btn_h: f32 = 26;
        const btn_w = @min(@max(0, bar_r.w - 24), @max(@as(f32, 112), @ceil(more_m.width / c.scale) + 42));
        const show_count = bar_r.w >= btn_w + 136;
        const btn_x = if (show_count) bar_r.right() - 12 - btn_w else bar_r.x + (bar_r.w - btn_w) * 0.5;
        const more_r = rect(btn_x, bar_r.y + (bar_r.h - btn_h) * 0.5, btn_w, btn_h);
        if (show_count) {
            var cnt_buf: [48]u8 = undefined;
            const cnt_lbl = if (s.language == .zh_CN)
                std.fmt.bufPrint(&cnt_buf, "已加载 {d} 条提交", .{commits.len}) catch ""
            else
                std.fmt.bufPrint(&cnt_buf, "{d} commits loaded", .{commits.len}) catch "";
            try c.labelStyled(rect(bar_r.x + 12, bar_r.y, @max(0, more_r.x - bar_r.x - 20), bar_r.h), cnt_lbl, .{
                .px = 11.5,
                .color = c.palette.text_subtle,
                .tnum = true,
            });
        }
        if ((try w.button(c, ids.load_more, more_r, .{
            .variant = .subtle,
            .label = more_lbl,
            .leading = .chevron_down,
        })).clicked) {
            sink.emit(.{ .git_log_query = .{
                .branch = s.log.branch_filter,
                .query = std.mem.trim(u8, s.log_search.text(), " \t\r\n"),
                .skip = @intCast(commits.len),
                .first_parent = s.first_parent,
            } });
        }
    }

    // Right-click commit context menu
    if (s.ctx_commit_open or w.popoverMounted(c, ids.commit_ctx_menu)) {
        const reset_sub = [_]w.RichMenuItem{
            .{ .label = opLabel(s.language, .reset_soft), .icon = .rotate_ccw },
            .{ .label = opLabel(s.language, .reset_mixed), .icon = .rotate_ccw },
            .{ .label = opLabel(s.language, .reset_hard), .icon = .alert_triangle, .danger = true, .separator_before = true },
        };
        const commit_items = [_]w.RichMenuItem{
            .{ .label = opLabel(s.language, .cherry_pick), .icon = .git_commit },
            .{ .label = opLabel(s.language, .revert), .icon = .undo_2 },
            .{ .label = opLabel(s.language, .amend), .icon = .pencil },
            .{ .label = opLabel(s.language, .create_branch), .icon = .git_branch, .separator_before = true },
            .{ .label = opLabel(s.language, .create_tag), .icon = .pin },
            .{ .label = opLabel(s.language, .merge), .icon = .git_fork, .separator_before = true },
            .{ .label = opLabel(s.language, .rebase), .icon = .git_compare },
            .{ .label = tr(s.language, "Reset", "重置"), .icon = .rotate_ccw, .danger = true, .separator_before = true, .children = &reset_sub },
        };
        const pick = try w.richContextMenuWithSub(c, ids.commit_ctx_menu, s.ctx_commit_anchor, &commit_items, &s.ctx_commit_open, .{ .min_width = 192 });
        if (pick.changed) {
            const target = s.ctx_commit_hash orelse "";
            const chosen_op: ?ws.GitOpKind = if (pick.sub_index) |sub_idx| switch (sub_idx) {
                0 => .reset_soft,
                1 => .reset_mixed,
                2 => .reset_hard,
                else => null,
            } else switch (pick.index) {
                0 => .cherry_pick,
                1 => .revert,
                2 => .amend,
                3 => .create_branch,
                4 => .create_tag,
                5 => .merge,
                6 => .rebase,
                else => null,
            };
            if (chosen_op) |op| {
                try s.beginGitOp(op, target, "", sink);
                c.requestFrame();
            }
        }
    }

    if (side_details) {
        try LogSplit.details.paint(c, rect(body.right(), top, right_gap, avail_h));
        try paintCommitDetailsPane(c, rect(body.right() + right_gap, top, right_w, avail_h), s, commits, sink);
    } else if (bottom_h > 0) {
        try LogSplit.bottom.paint(c, rect(body.x, body.y + hdr_h + height, body.w, gap_h));
        try paintCommitDetailsPane(c, rect(body.x, body.bottom() - bottom_h, body.w, bottom_h), s, commits, sink);
    }
}

// ============================================================================
// GitHub PR & Issue Full Workflow
// ============================================================================

fn avatarColors(p: ui.theme.Palette, login: str) [2]Color {
    if (login.len == 0 or std.ascii.eqlIgnoreCase(login, "you")) return .{ p.surface_raised, p.text_muted };
    const swatches = [_][4]u24{
        .{ 0xDBEAFE, 0x1D4ED8, 0x1E3A5F, 0x93C5FD }, .{ 0xDCFCE7, 0x15803D, 0x14432A, 0x86EFAC },
        .{ 0xEDE9FE, 0x6D28D9, 0x312059, 0xC4B5FD }, .{ 0xFEF3C7, 0xB45309, 0x4A3214, 0xFCD34D },
        .{ 0xFCE7F3, 0xBE185D, 0x4D1D36, 0xF9A8D4 }, .{ 0xCCFBF1, 0x0F766E, 0x13413E, 0x5EEAD4 },
        .{ 0xFFE4E6, 0xBE123C, 0x4C1D28, 0xFDA4AF }, .{ 0xE0E7FF, 0x4338CA, 0x25295A, 0xA5B4FC },
    };
    var hash = std.hash.Fnv1a_32.init();
    for (login) |byte| hash.update(&.{std.ascii.toLower(byte)});
    const sw = swatches[hash.final() % swatches.len];
    const i: usize = if (p.dark) 2 else 0;
    return .{ ui.theme.hex(sw[i]), ui.theme.hex(sw[i + 1]) };
}
fn avatarPhoto(c: *C, s: *State, login: str) !?Avatar {
    for (s.avatars) |p| if (std.ascii.eqlIgnoreCase(photos.normalized(p.login), login) and p.texture != 0 and p.width != 0 and p.height != 0) return p;
    if (c.window == null or !photos.validLogin(login)) return null;
    const renderer = c.renderer orelse return null;
    if (s.avatar_cache == null) s.avatar_cache = try photos.Cache.create(s.allocator, renderer);
    const photo = try s.avatar_cache.?.get(c, login) orelse return null;
    return .{ .login = login, .texture = photo.texture, .width = photo.width, .height = photo.height };
}
fn paintAvatarPill(c: *C, s: *State, x: f32, y: f32, size: f32, author: str) !void {
    const r = rect(x, y, size, size);
    if (r.intersect(c.layer.clip).isEmpty()) return;
    const login = photos.normalized(author);
    const colors = avatarColors(c.palette, login);
    try c.box(r, size / 2, colors[0]);
    if (try avatarPhoto(c, s, login)) |photo| {
        const edge = num(@min(photo.width, photo.height));
        const dx = (1 - edge / num(photo.width)) / 2;
        const dy = (1 - edge / num(photo.height)) / 2;
        try c.scene.image(c.pixels(r), size * c.scale / 2, photo.texture, .{ dx, dy, 1 - dx, 1 - dy }, photo.revision);
    } else if (login.len == 0 or std.ascii.eqlIgnoreCase(login, "you")) {
        try c.icon(.users, r.inset(.all(size * 0.23)), colors[1]);
    } else {
        var ascii = [_]u8{std.ascii.toUpper(login[0])};
        const len = std.unicode.utf8ByteSequenceLength(login[0]) catch 0;
        const text = if (login[0] < 128) ascii[0..] else if (len > 0 and len <= login.len and std.unicode.utf8ValidateSlice(login[0..len])) login[0..len] else "?";
        try c.labelWeight(r, text, std.math.clamp(size * 0.44, 9, 14), w.numericWeight(650), colors[1], true);
    }
    try c.border(r, size / 2, .{ 0, 0, 0, 0 }, ui.theme.withAlpha(c.palette.border, 0.7), 1);
}

fn hubRow(c: *C, index: usize, r: Rect) !void {
    const data = rows(c);
    const s = data.state;
    const real_idx = if (index < s.filtered_indices.items.len) s.filtered_indices.items[index] else return;
    const item = s.items()[real_idx];
    const key = ItemKey{ .kind = s.hub_tab, .number = item.number };
    const hit = try c.control(itemId(key), r, true);
    if (hit.clicked) {
        s.selected_item = key;
        s.parent_issue = null;
        s.detail_height = 0;
        s.detail_offset = 0;
        s.pr_detail_tab = .conversation;
        s.detail_load = .{};
        const fresh = if (item.loaded_at) |time| !item.detail_stale and c.now >= time and c.now - time < 20 else false;
        if (fresh) s.detail_load.status = .ready else if (key.kind != .checks) data.sink.emit(.{ .github_detail = key });
        c.requestFrame();
    }
    const selected = if (s.selected_item) |k| std.meta.eql(k, key) else false;
    try rowSurface(c, r, hit, selected or item.is_current_branch);
    const p = c.palette;
    const lang = s.language;
    const is_pr = s.hub_tab == .pull_requests;
    const status_lbl = item.status.label(lang);
    const status_w: f32 = @max(48, @ceil((try c.text.measure(status_lbl, .{ .px = 10.5 * c.scale, .weight = .medium }, 0)).width / c.scale) + 14);
    try w.badge(c, rect(r.x + 10, r.y + 8, status_w, 18), status_lbl, item.status.tone());

    // Right-side status chips on row 1 (CI check summary + Current branch)
    var right_x = r.right() - 10;
    const title_x = r.x + 10 + status_w + 8;
    if (is_pr and item.check_summary.len > 0 and !std.ascii.eqlIgnoreCase(item.check_summary, "none")) {
        const ci_fail = std.ascii.eqlIgnoreCase(item.check_summary, "fail") or std.ascii.eqlIgnoreCase(item.check_summary, "failure");
        const ci_pass = std.ascii.eqlIgnoreCase(item.check_summary, "pass") or std.ascii.eqlIgnoreCase(item.check_summary, "success");
        const ci_lbl = if (ci_fail) tr(lang, "Failed", "失败") else if (ci_pass) tr(lang, "Checks ✓", "检查 ✓") else tr(lang, "Pending", "进行中");
        const ci_tone: w.Tone = if (ci_fail) .danger else if (ci_pass) .success else .warning;
        const ci_w: f32 = @ceil((try c.text.measure(ci_lbl, .{ .px = 10.5 * c.scale, .weight = .medium }, 0)).width / c.scale) + 12;
        if (right_x - ci_w > title_x + 72) {
            right_x -= ci_w;
            try w.badge(c, rect(right_x, r.y + 8, ci_w, 18), ci_lbl, ci_tone);
            right_x -= 4;
        }
    }
    if (is_pr and item.is_current_branch) {
        const cur_lbl = tr(lang, "Current branch", "当前分支");
        const cur_w: f32 = @ceil((try c.text.measure(cur_lbl, .{ .px = 10.5 * c.scale, .weight = .medium }, 0)).width / c.scale) + 12;
        if (right_x - cur_w > title_x + 72) {
            right_x -= cur_w;
            try w.badge(c, rect(right_x, r.y + 8, cur_w, 18), cur_lbl, .accent);
            right_x -= 6;
        }
    }

    try c.labelStyled(rect(title_x, r.y + 5, @max(0, right_x - title_x), 22), item.title, .{ .px = 13, .weight = w.numericWeight(560), .color = p.text, .ellipsis = true });

    // Row 2: PR branch + diff delta (or Issue labels)
    const has_branch = is_pr and item.head_ref.len > 0;
    const row2_y = r.y + 28;
    if (has_branch) {
        var delta_right = r.right() - 10;
        if (item.deletions > 0) {
            const d_str = try std.fmt.allocPrint(c.temp(), "-{d}", .{item.deletions});
            const dw = @ceil((try c.text.measure(d_str, .{ .px = 10.5 * c.scale, .mono = true, .weight = .medium }, 0)).width / c.scale) + 2;
            delta_right -= dw;
            try c.labelStyled(rect(delta_right, row2_y, dw, 16), d_str, .{ .px = 10.5, .mono = true, .weight = .medium, .color = p.danger });
            delta_right -= 5;
        }
        if (item.additions > 0) {
            const a_str = try std.fmt.allocPrint(c.temp(), "+{d}", .{item.additions});
            const aw = @ceil((try c.text.measure(a_str, .{ .px = 10.5 * c.scale, .mono = true, .weight = .medium }, 0)).width / c.scale) + 2;
            delta_right -= aw;
            try c.labelStyled(rect(delta_right, row2_y, aw, 16), a_str, .{ .px = 10.5, .mono = true, .weight = .medium, .color = p.success });
            delta_right -= 8;
        }
        const br = if (item.base_ref.len > 0)
            try std.fmt.allocPrint(c.temp(), "{s} → {s}", .{ item.head_ref, item.base_ref })
        else
            item.head_ref;
        try c.labelStyled(rect(r.x + 68, row2_y, @max(0, delta_right - (r.x + 68)), 16), br, .{ .px = 10.5, .mono = true, .color = p.text_subtle, .ellipsis = true });
    }

    // Row 3: avatar + #number + author + review decision + comments + date
    const row3_y = if (has_branch) r.y + 47 else r.y + 32;
    if (item.author.len > 0) try paintAvatarPill(c, s, r.x + 68, row3_y, 18, item.author);
    var meta_x = if (item.author.len > 0) r.x + 91 else r.x + 68;
    var meta_right = r.right() - 10;
    if (is_pr and item.review_decision.len > 0) {
        const rev_ok = std.ascii.eqlIgnoreCase(item.review_decision, "APPROVED");
        const rev_chg = std.ascii.eqlIgnoreCase(item.review_decision, "CHANGES_REQUESTED");
        const rev_lbl = if (rev_ok) tr(lang, "Approved", "已批准") else if (rev_chg) tr(lang, "Changes requested", "需修改") else tr(lang, "Review needed", "待审查");
        const rev_tone: w.Tone = if (rev_ok) .success else if (rev_chg) .danger else .neutral;
        const rev_w: f32 = @ceil((try c.text.measure(rev_lbl, .{ .px = 10 * c.scale, .weight = .medium }, 0)).width / c.scale) + 10;
        if (meta_right - rev_w > meta_x + 80) {
            meta_right -= rev_w;
            try w.badge(c, rect(meta_right, row3_y + 1, rev_w, 16), rev_lbl, rev_tone);
            meta_right -= 6;
        }
    }
    const meta = if (item.comments_count > 0)
        try std.fmt.allocPrint(c.temp(), "#{d}  {s}  ·  {d} {s}  ·  {s}", .{ item.number, item.author, item.comments_count, tr(lang, "comments", "评论"), item.updated_at })
    else
        try std.fmt.allocPrint(c.temp(), "#{d}  {s}  {s}", .{ item.number, item.author, item.updated_at });
    try c.labelStyled(rect(meta_x, row3_y, @max(0, meta_right - meta_x), 18), meta, .{ .px = 11.5, .color = p.text_muted, .ellipsis = true });
    meta_x = meta_x; // keep clean
    try c.divider(rect(r.x + 10, r.bottom() - 1, @max(0, r.w - 20), 1));
}

pub fn checkStatus(ch: protocol.GitHubCheck) Status {
    if (std.ascii.eqlIgnoreCase(ch.Conclusion, "FAILURE") or
        std.ascii.eqlIgnoreCase(ch.Conclusion, "TIMED_OUT") or
        std.ascii.eqlIgnoreCase(ch.Conclusion, "ACTION_REQUIRED") or
        std.ascii.eqlIgnoreCase(ch.Conclusion, "CANCELLED") or
        std.ascii.eqlIgnoreCase(ch.Conclusion, "STARTUP_FAILURE") or
        std.ascii.eqlIgnoreCase(ch.Conclusion, "STALE") or
        std.ascii.eqlIgnoreCase(ch.Conclusion, "ERROR") or
        std.ascii.eqlIgnoreCase(ch.Status, "failed")) return .failed;
    if (std.ascii.eqlIgnoreCase(ch.Conclusion, "SUCCESS") or
        std.ascii.eqlIgnoreCase(ch.Conclusion, "NEUTRAL") or
        std.ascii.eqlIgnoreCase(ch.Conclusion, "SKIPPED") or
        std.ascii.eqlIgnoreCase(ch.Status, "passed")) return .passed;
    return .running;
}

fn paintCreatePRForm(c: *C, r: Rect, s: *State, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;
    try c.border(r.inset(.all(6)), 12, ui.glass.glassCardFill(p), ui.glass.glassCardBorder(p), 1);
    const inner = r.inset(.all(14));
    try c.labelWeight(rect(inner.x, inner.y, inner.w - 36, 28), tr(lang, "Create Pull Request", "创建拉取请求"), 14.5, .semibold, p.text, false);
    if ((try w.iconButton(c, ids.pr_create_cancel, rect(inner.right() - 28, inner.y, 28, 28), .x, .{ .tooltip = tr(lang, "Close", "关闭") })).clicked) {
        s.create_pr_open = false;
        c.requestFrame();
        return;
    }
    var y = inner.y + 32;
    _ = try w.textInput(c, ids.pr_title, rect(inner.x, y, inner.w, 30), &s.pr_title, .{ .placeholder = tr(lang, "Pull request title", "PR 标题"), .font = .{ .px = 13 } });
    y += 36;
    const half = (inner.w - 8) / 2;
    _ = try w.textInput(c, ids.pr_head, rect(inner.x, y, half, 28), &s.pr_head, .{ .placeholder = tr(lang, "Head branch (e.g. feat/x)", "源分支"), .font = .{ .px = 12 } });
    _ = try w.textInput(c, ids.pr_base, rect(inner.x + half + 8, y, half, 28), &s.pr_base, .{ .placeholder = tr(lang, "Base branch (e.g. main)", "目标分支"), .font = .{ .px = 12 } });
    y += 34;
    const body_h = @max(54, inner.bottom() - y - 38);
    _ = try w.textArea(c, ids.pr_body, rect(inner.x, y, inner.w, body_h), &s.pr_body, .{ .placeholder = tr(lang, "Description (Markdown supported)…", "描述（支持 Markdown）…"), .font = .{ .px = 12.5 } });
    const foot_y = inner.bottom() - 30;
    const draft_res = try w.checkbox(c, ids.pr_draft, rect(inner.x, foot_y, 130, 28), s.pr_draft, tr(lang, "Draft PR", "草稿 PR"));
    if (draft_res.changed) s.pr_draft = draft_res.checked;
    const title_txt = std.mem.trim(u8, s.pr_title.text(), " \t\r\n");
    const submit = try w.button(c, ids.pr_create_submit, rect(inner.right() - 120, foot_y, 120, 28), .{
        .variant = .primary,
        .label = tr(lang, "Create PR", "创建 PR"),
        .disabled = title_txt.len == 0,
    });
    if (submit.clicked and title_txt.len > 0) {
        const t_copy = try c.temp().dupe(u8, title_txt);
        const b_copy = try c.temp().dupe(u8, s.pr_body.text());
        const base_copy = try c.temp().dupe(u8, std.mem.trim(u8, s.pr_base.text(), " \t\r\n"));
        const head_copy = try c.temp().dupe(u8, std.mem.trim(u8, s.pr_head.text(), " \t\r\n"));
        try s.pr_title.setText("");
        try s.pr_body.setText("");
        s.create_pr_open = false;
        sink.emit(.{ .github_create_pr = .{
            .title = t_copy,
            .body = b_copy,
            .base = base_copy,
            .head = head_copy,
            .draft = s.pr_draft,
        } });
        c.requestFrame();
    }
}

fn discussionLabel(c: *C, area: Rect, y: f32, name: str, count: ?usize) !f32 {
    if (y + 45 >= area.y and y <= area.bottom()) {
        try c.divider(rect(area.x, y + 5, area.w, 1));
        const label = if (count) |n| try std.fmt.allocPrint(c.temp(), "{s}  ·  {d}", .{ name, n }) else name;
        try c.labelWeight(rect(area.x, y + 13, area.w, 24), label, 13, .semibold, c.palette.text, false);
    }
    return y + 44;
}

fn commentEntry(c: *C, s: *State, area: Rect, y: f32, index: usize, author: str, body: str, date: str, review: str) !f32 {
    const x = area.x + 34;
    const width = @max(0, area.w - 34);
    if (y + 27 >= area.y and y <= area.bottom()) {
        try paintAvatarPill(c, s, area.x, y, 24, author);
        const name = if (author.len > 0) author else tr(s.language, "Deleted user", "已注销用户");
        const show_date = date.len >= 10 and area.w > 300 and review.len == 0;
        const tail: f32 = if (review.len > 0) @min(116, width * 0.49) else if (show_date) 80 else 0;
        try c.labelWeight(rect(x, y, @max(0, width - tail), 24), name, 13, .semibold, c.palette.text, false);
        if (review.len > 0) {
            const approved = std.ascii.eqlIgnoreCase(review, "APPROVED");
            const changes = std.ascii.eqlIgnoreCase(review, "CHANGES_REQUESTED");
            const label = if (approved) tr(s.language, "Approved", "已批准") else if (changes) tr(s.language, "Changes requested", "要求修改") else tr(s.language, "Reviewed", "已审查");
            try w.badge(c, rect(area.right() - tail, y + 2, tail, 20), label, if (approved) .success else if (changes) .danger else .neutral);
        } else if (show_date) {
            try c.label(rect(area.right() - tail, y, tail, 24), date[0..10], 11.5, c.palette.text_muted, true);
        }
    }
    const text_h = try s.snippet(c, index, rect(x, area.y, width, area.h), y + 28, body);
    return y + 38 + text_h;
}

fn paintPRConversation(c: *C, area: Rect, s: *State, pr: protocol.GitHubPRDetail, sink: Sink) !f32 {
    const p = c.palette;
    const lang = s.language;
    const start = area.y - s.paintOffset(c);
    var y = start;
    if (pr.Body.len > 0) {
        y += try s.snippet(c, 0, area, y, pr.Body) + 6;
    } else if (s.detail_load.status != .loading) {
        try c.label(rect(area.x, y, area.w, 28), tr(lang, "No description", "暂无描述"), 12.5, p.text_muted, false);
        y += 34;
    }
    const reviews = pr.Reviews orelse &.{};
    const comments = pr.Comments orelse &.{};
    if (reviews.len + comments.len > 0)
        y = try discussionLabel(c, area, y, if (reviews.len > 0) tr(lang, "Reviews and comments", "审查与评论") else tr(lang, "Comments", "评论"), reviews.len + comments.len);
    for (reviews, 0..) |rev, i| y = try commentEntry(c, s, area, y, i + 1, rev.Author, rev.Body, "", rev.State);
    for (comments, 0..) |cm, i| y = try commentEntry(c, s, area, y, reviews.len + i + 1, cm.Author, cm.Body, cm.CreatedAt, "");

    // Inline Review Threads with Diff Hunk, Reply & Resolve/Unresolve
    const threads = pr.ReviewThreads orelse &.{};
    if (threads.len > 0) {
        if (y + 24 >= area.y and y <= area.bottom()) {
            try c.labelWeight(rect(area.x, y, area.w, 22), tr(lang, "Review Threads", "代码审查讨论"), 13, .semibold, p.text, false);
        }
        y += 26;
        for (threads, 0..) |th, ti| {
            const th_comments = th.Comments orelse &.{};
            const hunk_h: f32 = if (th.DiffHunk.len > 0) 44 else 0;
            const comments_h: f32 = num(th_comments.len) * 38;
            const card_h: f32 = 72 + hunk_h + comments_h;
            const card = rect(area.x, y, area.w, card_h);
            if (card.bottom() >= area.y and card.y <= area.bottom()) {
                try c.border(card, 12, p.surface, if (th.IsResolved) p.border_subtle else ui.theme.withAlpha(p.warning, 0.45), 1);
                const loc = try std.fmt.allocPrint(c.temp(), "{s}:{d}", .{ th.Path, if (th.Line > 0) th.Line else th.OriginalLine });
                try c.labelStyled(rect(card.x + 8, card.y + 6, @max(0, card.w - 110), 20), loc, .{ .px = 11.5, .mono = true, .color = p.accent });
                const res_id = w.childId(id("hub.thread.resolve"), ti);
                const res_label = if (th.IsResolved) tr(lang, "Unresolve", "重新打开") else tr(lang, "Resolve", "已解决");
                if ((try w.button(c, res_id, rect(card.right() - 94, card.y + 4, 86, 22), .{ .variant = if (th.IsResolved) .ghost else .secondary, .label = res_label })).clicked) {
                    sink.emit(.{ .github_resolve_thread = .{ .number = pr.Number, .thread_id = th.ID, .resolved = !th.IsResolved } });
                }
                var ty = card.y + 30;
                if (th.DiffHunk.len > 0) {
                    const hr = rect(card.x + 8, ty, card.w - 16, 38);
                    try c.box(hr, 6, p.code_bg);
                    try c.labelStyled(hr.inset(.symmetric(6, 4)), th.DiffHunk, .{ .px = 11, .mono = true, .color = p.text_muted });
                    ty += 42;
                }
                for (th_comments) |tc| {
                    try paintAvatarPill(c, s, card.x + 8, ty + 2, 16, tc.Author);
                    try c.labelWeight(rect(card.x + 28, ty, card.w - 36, 16), tc.Author, 11.5, .medium, p.text, false);
                    var body_l = try c.text.layoutLines(c.temp(), tc.Body, .{ .px = 12 * c.scale }, @max(1, (card.w - 36) * c.scale), .word, false);
                    defer body_l.deinit();
                    try body_l.emitGlyphs(c.scene, (card.x + 28) * c.scale, (ty + 17) * c.scale, p.text_muted);
                    ty += @max(38, 19 + body_l.metrics.height / c.scale + 4);
                }
                const rep_ed = try s.threadReplyEditor(th.ID);
                const rep_in = rect(card.x + 8, card.bottom() - 32, @max(40, card.w - 84), 26);
                const rep_res = try w.textInput(c, w.childId(id("hub.thread.input"), ti), rep_in, rep_ed, .{ .placeholder = tr(lang, "Reply…", "回复…"), .font = .{ .px = 12 } });
                const rep_txt = std.mem.trim(u8, rep_ed.text(), " \t\r\n");
                const rep_btn = try w.button(c, w.childId(id("hub.thread.send"), ti), rect(card.right() - 68, card.bottom() - 32, 60, 26), .{ .variant = .secondary, .label = tr(lang, "Reply", "回复"), .disabled = rep_txt.len == 0 });
                if ((rep_btn.clicked or rep_res.submitted) and rep_txt.len > 0) {
                    sink.emit(.{ .github_reply_thread = .{ .number = pr.Number, .thread_id = th.ID, .body = rep_txt } });
                    try rep_ed.setText("");
                    c.requestFrame();
                }
            }
            y += card_h + 8;
        }
    }

    return y - start;
}

fn paintPRChecksTab(c: *C, area: Rect, s: *State, pr: protocol.GitHubPRDetail, sink: Sink) !f32 {
    const p = c.palette;
    const lang = s.language;
    const checks = pr.Checks orelse &.{};
    const start = area.y - s.paintOffset(c);
    var y = start;
    if (checks.len == 0) {
        try c.label(rect(area.x, area.y + 12, area.w, 26), tr(lang, "No CI checks reported", "暂无 CI 检查"), 13, p.text_muted, true);
        return 40;
    }
    var fail_count: usize = 0;
    var pass_count: usize = 0;
    for (checks) |ch| switch (checkStatus(ch)) {
        .failed => fail_count += 1,
        .passed => pass_count += 1,
        else => {},
    };
    if (y + 30 >= area.y and y <= area.bottom()) {
        const sum_txt = try std.fmt.allocPrint(c.temp(), "{d} {s} · {d} {s}", .{
            pass_count,
            tr(lang, "passed", "通过"),
            fail_count,
            tr(lang, "failed", "失败"),
        });
        try c.labelStyled(rect(area.x, y + 3, @max(0, area.w - 156), 22), sum_txt, .{ .px = 12.5, .weight = .medium, .color = if (fail_count > 0) p.danger else p.success, .tnum = true, .ellipsis = true });
        if (fail_count > 0) {
            if ((try w.button(c, ids.agent_fix_all, rect(area.right() - 148, y, 148, 28), .{ .variant = .primary, .leading = .sparkles, .label = tr(lang, "Fix with Agent", "智能体一键修复") })).clicked) {
                sink.emit(.{ .github_agent_fix = .{ .pr_number = pr.Number, .kind = .check } });
            }
        }
    }
    y += 34;

    for (checks, 0..) |ch, ci| {
        const key = std.hash.Wyhash.hash(id("pr.check"), ch.Name);
        const expanded = s.expanded_check == key;
        const status = checkStatus(ch);
        const failed = status == .failed;
        const passed = status == .passed;
        const log_res = s.findCheckLog(ch);
        const log_h: f32 = if (expanded) 96 else 0;
        const card_h: f32 = 52 + log_h;
        const card = rect(area.x, y, area.w, card_h);
        if (card.bottom() >= area.y and card.y <= area.bottom()) {
            const hit = try c.control(w.childId(id("pr.check.row"), ci), rect(card.x, card.y, @max(0, card.w - (if (failed) @as(f32, 134) else 0)), 50), true);
            if (hit.clicked) {
                s.expanded_check = if (expanded) null else key;
                if (!expanded and log_res == null) {
                    sink.emit(.{ .github_check_log = .{ .pr_number = pr.Number, .name = ch.Name, .run_id = ch.RunID } });
                }
                c.requestFrame();
            }
            try c.border(card, 12, if (hit.hovered) ui.glass.glassHoverBg(p) else ui.glass.glassCardFill(p), if (failed) ui.theme.withAlpha(p.danger, 0.45) else ui.glass.glassCardBorder(p), 1);
            const tone: w.Tone = if (failed) .danger else if (passed) .success else .warning;
            const icon: w.IconId = if (failed) .circle_alert else if (passed) .check_circle else .clock;
            try c.icon(icon, rect(card.x + 10, card.y + 16, 16, 16), if (failed) p.danger else if (passed) p.success else p.warning);
            try c.labelWeight(rect(card.x + 32, card.y + 6, @max(0, card.w - 172), 20), ch.Name, 12.5, .medium, p.text, false);
            const sub = if (ch.Workflow.len > 0) ch.Workflow else ch.Summary;
            try c.label(rect(card.x + 32, card.y + 26, @max(0, card.w - 172), 18), if (sub.len > 0) sub else ch.Status, 11, p.text_muted, false);
            if (failed) {
                if ((try w.button(c, w.childId(id("pr.check.fix"), ci), rect(card.right() - 128, card.y + 11, 120, 28), .{ .variant = .accent_pill, .leading = .sparkles, .label = tr(lang, "Fix with Agent", "智能体修复") })).clicked) {
                    sink.emit(.{ .github_agent_fix = .{ .pr_number = pr.Number, .check_name = ch.Name, .run_id = ch.RunID, .kind = .check } });
                }
            } else {
                const badge_txt = if (ch.Conclusion.len > 0) ch.Conclusion else ch.Status;
                try w.badge(c, rect(card.right() - 88, card.y + 15, 80, 19), if (badge_txt.len > 0) badge_txt else "pending", tone);
            }
            if (expanded) {
                const log_r = rect(card.x + 8, card.y + 52, card.w - 16, 88);
                try c.box(log_r, 8, p.code_bg);
                const text = if (log_res) |lr|
                    (if (lr.Error.len > 0) lr.Error else if (lr.Log.len > 0) lr.Log else tr(lang, "Empty log output.", "日志输出为空。"))
                else
                    tr(lang, "Loading check log…", "正在加载检查日志…");
                const inner_log = log_r.inset(.all(6));
                var log_l = try c.text.layoutLines(c.temp(), text, .{ .px = 11 * c.scale, .mono = true }, @max(1, inner_log.w * c.scale), .word, false);
                defer log_l.deinit();
                const old_c = c.layer.clip;
                c.layer.clip = old_c.intersect(inner_log);
                try c.scene.pushClip(c.pixels(inner_log), 0);
                try log_l.emitGlyphs(c.scene, inner_log.x * c.scale, inner_log.y * c.scale, p.text_muted);
                c.scene.popClip() catch unreachable;
                c.layer.clip = old_c;
            }
        }
        y += card_h + 8;
    }
    return y - start;
}

fn paintPRFilesTab(c: *C, area: Rect, s: *State, pr: protocol.GitHubPRDetail, sink: Sink) !f32 {
    const p = c.palette;
    const lang = s.language;
    const files = pr.Files orelse &.{};
    const start = area.y - s.paintOffset(c);
    var y = start;
    if (files.len == 0) {
        try c.label(rect(area.x, area.y + 12, area.w, 26), tr(lang, "No files changed", "暂无文件变更"), 13, p.text_muted, true);
        return 40;
    }
    for (files, 0..) |f, fi| {
        const row = rect(area.x, y, area.w, 34);
        if (row.bottom() >= area.y and row.y <= area.bottom()) {
            const hit = try c.control(w.childId(id("pr.file"), fi), row, true);
            if (hit.hovered) try c.box(row, 8, ui.glass.glassHoverBg(p));
            if (hit.clicked) sink.emit(.{ .open_file = f.Path });
            const st = if (f.Status.len > 0) f.Status[0..1] else "M";
            const tone: w.Tone = switch (st[0]) {
                'A', 'a' => .success,
                'D', 'd' => .danger,
                'R', 'r' => .info,
                else => .warning,
            };
            try w.badge(c, rect(row.x + 4, row.y + 8, 19, 18), st, tone);
            try c.fileIcon(f.Path, rect(row.x + 28, row.y + 9, 16, 16));
            var add_buf: [24]u8 = undefined;
            var del_buf: [24]u8 = undefined;
            const add_s = try std.fmt.bufPrint(&add_buf, "+{d}", .{f.Additions});
            const del_s = try std.fmt.bufPrint(&del_buf, "−{d}", .{f.Deletions});
            try c.label(rect(row.x + 48, row.y, @max(0, row.w - 134), row.h), f.Path, 12.5, p.text, false);
            try c.labelStyled(rect(row.right() - 82, row.y, 40, row.h), add_s, .{ .px = 11.5, .mono = true, .align_x = .right, .color = p.diff_add });
            try c.labelStyled(rect(row.right() - 40, row.y, 38, row.h), del_s, .{ .px = 11.5, .mono = true, .align_x = .right, .color = p.diff_del });
        }
        y += 36;
    }
    return y - start;
}

fn relatedRow(c: *C, s: *State, row: Rect, pr: RelatedPR, index: usize, issue: i64, sink: Sink) !void {
    const p = c.palette;
    const hit = try c.control(w.childId(ids.related, index), row, true);
    const compact = row.w < 370;
    const status = pr.status();
    const ink = switch (status) {
        .closed => p.danger,
        .merged => p.accent2,
        .draft => p.text_muted,
        else => p.success,
    };
    try c.border(row, 8, if (hit.hovered) p.surface_hover else ui.theme.withAlpha(p.text, if (p.dark) 0.055 else 0.025), if (hit.focused and c.focus_visible) p.accent else p.border_subtle, 1);
    try c.icon(.git_pr, rect(row.x + 10, row.y + (row.h - 16) / 2, 16, 16), ink);
    const ref = try std.fmt.allocPrint(c.temp(), "{s}#{d}", .{ if (pr.Local) "" else pr.Repository, pr.Number });
    const ref_w = @min(row.w * 0.42, (try c.text.measure(ref, .{ .px = 12 * c.scale, .weight = .medium }, 0)).width / c.scale + 6);
    const badge_w: f32 = if (s.language == .zh_CN) 56 else 68;
    const x = row.x + 34;
    const end = row.right() - badge_w - 34;
    try c.labelWeight(rect(x, row.y + 4, if (compact) @max(0, end - x) else ref_w, if (compact) 21 else row.h - 8), ref, 12, .medium, ink, false);
    const tx = if (compact) x else x + ref_w + 3;
    const title = rect(tx, if (compact) row.y + 26 else row.y, @max(0, (if (compact) row.right() - 8 else end) - tx), if (compact) 22 else row.h);
    try c.labelWeight(title, pr.Title, 13, .medium, p.text, false);
    try w.badge(c, rect(end + 4, if (compact) row.y + 5 else row.y + (row.h - 20) / 2, badge_w, 20), status.label(s.language), status.tone());
    try c.icon(if (pr.Local) .chevron_right else .external_link, rect(row.right() - 23, if (compact) row.y + 8 else row.y + (row.h - 14) / 2, 14, 14), p.icon_muted);
    if (hit.hovered) try w.tooltip(c, row, pr.Title);
    if (!hit.clicked) return;
    if (!pr.Local) {
        if (std.mem.startsWith(u8, pr.URL, "https://")) try ui.platform.openUrl(s.allocator, pr.URL);
        return;
    }
    s.parent_issue = .{ .number = issue, .offset = s.detail_offset, .height = s.detail_height, .load = s.detail_load };
    s.selected_item = .{ .kind = .pull_requests, .number = pr.Number };
    s.pr_detail_tab = .conversation;
    s.detail_load = .{};
    s.issue_more = false;
    sink.emit(.{ .github_detail = s.selected_item.? });
    c.requestFrame();
}

fn paintIssueConversation(c: *C, area: Rect, s: *State, item: Item, sink: Sink) !f32 {
    const start = area.y - s.paintOffset(c);
    var y = start;
    const body = if (item.loaded_at == null and item.body.len == 0) item.list_body else item.body;
    if (body.len > 0) {
        y += try s.snippet(c, 0, area, y, body) + 6;
    } else if (s.detail_load.status == .ready) {
        try c.label(rect(area.x, y, area.w, 28), tr(s.language, "No description", "暂无描述"), 12.5, c.palette.text_muted, false);
        y += 34;
    }
    if (s.hub_tab == .issues and (item.loaded_at != null or s.detail_load.status == .ready)) {
        const prs = item.related orelse &.{};
        s.related_offset = y - start;
        y = try discussionLabel(c, area, y, tr(s.language, "Linked pull requests", "关联 PR"), if (item.related != null) prs.len else null);
        if (prs.len == 0) {
            const txt = if (item.related != null) tr(s.language, "No linked pull requests", "暂无关联 PR") else tr(s.language, "Could not load linked PRs. Refresh to retry.", "关联 PR 加载失败，请刷新重试");
            try c.label(rect(area.x, y, area.w, 22), txt, 12.5, c.palette.text_muted, false);
            y += 34;
        }
        for (prs, 0..) |pr, i| {
            const row = rect(area.x, y, area.w, if (area.w < 370) 54 else 40);
            if (!row.intersect(area).isEmpty()) try relatedRow(c, s, row, pr, i, item.number, sink);
            y += row.h + 6;
        }
    }
    if (item.comments.len > 0) y = try discussionLabel(c, area, y, tr(s.language, "Comments", "评论"), item.comments.len);
    for (item.comments, 0..) |comment, i| y = try commentEntry(c, s, area, y, i + 1, comment.author, comment.body, comment.created_at, "");
    return y - start;
}

// The preview and final response share the same wheel target, clip and offset.
// Clamp against the last measurement before painting, even for a wheel burst.
fn detailViewport(c: *C, area: Rect, s: *State, item: Item, pr: ?protocol.GitHubPRDetail, sink: Sink) !void {
    if (area.isEmpty()) return;
    const prev = c.layer.wheel;
    const prev_clip = c.layer.clip;
    c.layer.wheel = ids.detail_scroll;
    c.layer.clip = prev_clip.intersect(area);
    defer {
        c.layer.wheel = prev;
        c.layer.clip = prev_clip;
    }
    try c.region(ids.detail_scroll, area, false, .default);
    const max_opt: ?f32 = if (s.detail_height > 0) @max(0, s.detail_height - area.h) else 0;
    _ = try c.smoothScroll(ids.detail_scroll, &s.detail_offset, max_opt, .{});
    try c.scene.pushClip(c.pixels(area), 0);
    defer c.scene.popClip() catch unreachable;
    const parent = s.parent_issue != null;
    const height = if (pr) |detail| switch (s.pr_detail_tab) {
        .conversation => try paintPRConversation(c, area, s, detail, sink),
        .checks => try paintPRChecksTab(c, area, s, detail, sink),
        .files => try paintPRFilesTab(c, area, s, detail, sink),
    } else try paintIssueConversation(c, area, s, item, sink);
    if (!parent and s.parent_issue != null) {
        s.detail_offset = 0;
        s.detail_height = 0;
        return;
    }
    s.detail_height = height + 6;
    const max_offset = @max(0, s.detail_height - area.h);
    if (s.detail_offset > max_offset) {
        s.detail_offset = max_offset;
        c.requestFrame();
    }
}

fn detailNav(c: *C, r: Rect, s: *State, key: ItemKey, item: Item, sink: Sink) !Rect {
    const pad: f32 = if (r.w >= 600) 22 else 14;
    const nav = r.inset(.{ .top = 9, .left = pad, .right = pad, .bottom = 10 });
    const lang = s.language;
    const label = if (s.parent_issue) |parent| try std.fmt.allocPrint(c.temp(), "{s} #{d}", .{ tr(lang, "Issue", "议题"), parent.number }) else switch (key.kind) {
        .issues => tr(lang, "Back to Issues", "返回议题"),
        .pull_requests => tr(lang, "Back to PRs", "返回 PR"),
        .checks => tr(lang, "Back", "返回"),
    };
    const compact = nav.w < 398;
    const btn_h: f32 = w.ControlMetrics.compact;
    const btn_gap: f32 = w.ControlMetrics.glass_gap;
    const back_w = if (compact) btn_h else 28 + (try c.text.measure(label, .{ .px = 12 * c.scale, .weight = .medium }, 0)).width / c.scale;
    const back = rect(nav.x - 4, nav.y, back_w, btn_h);
    const hit = try c.control(ids.detail_back, back, true);
    if (hit.hovered) try c.box(back, 8, c.palette.surface_hover);
    try c.icon(.chevron_left, rect(back.x + (if (compact) @as(f32, 7) else 4), back.y + 7, 14, 14), c.palette.text_muted);
    if (!compact) try c.labelWeight(back.inset(.{ .left = 21 }), label, 12, .medium, c.palette.text_muted, false);
    try c.labelStyled(rect(back.right() + 6, nav.y, @min(72, @max(0, nav.right() - back.right() - 152)), btn_h), try std.fmt.allocPrint(c.temp(), "#{d}", .{key.number}), .{ .px = 12, .mono = true, .weight = .medium, .color = c.palette.text_muted, .tnum = true });
    if (key.kind == .checks) return nav.inset(.{ .top = 34 });
    var x = nav.right();
    if (key.kind == .issues) {
        x -= btn_h;
        const more = rect(x, nav.y, btn_h, btn_h);
        const more_hit = try w.iconButton(c, ids.issue_more, more, .ellipsis, .{ .tooltip = tr(lang, "More", "更多") });
        if (more_hit.clicked) s.issue_more = !s.issue_more;
        if (s.issue_more or w.popoverMounted(c, ids.issue_menu)) {
            const items = [_]w.RichMenuItem{.{
                .label = if (item.status == .closed) tr(lang, "Reopen Issue", "重新打开") else tr(lang, "Close issue", "关闭议题"),
                .icon = if (item.status == .closed) .refresh_cw else .circle_slash,
                .danger = item.status != .closed,
            }};
            const pick = try w.richContextMenu(c, ids.issue_menu, rect(x, more.bottom(), 24, 1), &items, &s.issue_more, .{
                .opened_this_frame = more_hit.clicked,
            });
            if (pick.changed) {
                if (item.status == .closed) {
                    if (s.reopen_issue) |dispatch| dispatch(sink.context, key.number);
                } else sink.emit(.{ .github_close = key });
            }
        }
        x -= btn_gap;
    }
    const load = s.detail_load;
    if (load.status == .failed) {
        const width: f32 = if (compact) 54 else 120;
        x -= width;
        if ((try w.button(c, ids.hub_retry, rect(x, nav.y, width, btn_h), .{ .label = if (compact) tr(lang, "Retry", "重试") else tr(lang, "Failed · Retry", "加载失败 · 重试"), .variant = .secondary })).clicked) sink.emit(.{ .github_detail = key });
    } else {
        x -= btn_h;
        const refresh = rect(x, nav.y, btn_h, btn_h);
        if (load.status == .loading) {
            const delay = load.started + 0.12 - c.now;
            if (delay > 0 and load.started > 0) {
                try c.region(ids.hub_loading, refresh, false, .default);
                c.scheduleWake(delay);
            } else {
                _ = try w.button(c, ids.hub_loading, refresh, .{ .variant = .ghost, .loading = true });
            }
        } else if ((try w.iconButton(c, ids.hub_refresh, refresh, .refresh, .{ .tooltip = tr(lang, "Refresh", "刷新") })).clicked) sink.emit(.{ .github_detail = key });
    }
    if (item.url.len != 0 and x - back.right() > 118) {
        x -= btn_gap + btn_h;
        if ((try w.iconButton(c, id("hub.open"), rect(x, nav.y, btn_h, btn_h), .external_link, .{ .tooltip = tr(lang, "Open on GitHub", "在 GitHub 打开") })).clicked) try ui.platform.openUrl(s.allocator, item.url);
    }
    const narrow = compact or x - back.right() < 190;
    if (key.kind == .pull_requests) {
        const watched = s.watched_prs.contains(key.number);
        const text = if (watched) tr(lang, "Watching", "监控中") else tr(lang, "Watch", "监控");
        const toggle = if (narrow) try w.iconButton(c, ids.watch_pr, rect(x - btn_gap - btn_h, nav.y, btn_h, btn_h), .eye, .{ .active = watched, .tooltip = text }) else try w.button(c, ids.watch_pr, rect(x - btn_gap - 92, nav.y, 92, btn_h), .{ .variant = if (watched) .accent_pill else .subtle, .leading = .eye, .label = text });
        if (toggle.clicked) {
            if (watched) _ = s.watched_prs.remove(key.number) else try s.watched_prs.put(s.allocator, key.number, {});
            sink.emit(.{ .github_watch_pr = .{ .number = key.number, .watch = !watched } });
            c.requestFrame();
        }
    } else {
        const text = tr(lang, "Work on Issue", "处理议题");
        const work = if (narrow) try w.iconButton(c, id("issue.work"), rect(x - btn_gap - btn_h, nav.y, btn_h, btn_h), .sparkles, .{ .tooltip = text }) else try w.button(c, id("issue.work"), rect(x - btn_gap - 122, nav.y, 122, btn_h), .{ .leading = .sparkles, .label = text, .variant = .accent_pill });
        if (work.clicked) sink.emit(.{ .github_agent_fix = .{ .pr_number = key.number, .kind = .issue } });
    }
    return nav.inset(.{ .top = 35 });
}

fn detailTitle(c: *C, inner: Rect, title: str) !f32 {
    const px: f32 = if (inner.w < 420) 16 else 17;
    const spec = ui.text.FontSpec{ .px = px * c.scale, .weight = .semibold };
    var layout = try c.text.layoutLines(c.temp(), title, spec, @max(1, inner.w * c.scale), .word, false);
    defer layout.deinit();
    const lines = layout.lines.items;
    const line_h: f32 = @max(24, @ceil(layout.line_height / c.scale));
    const two = lines.len > 1;
    const cut = if (two) lines[1].from else title.len;
    try c.labelWeight(rect(inner.x, inner.y, inner.w, line_h), std.mem.trimEnd(u8, title[0..cut], " "), px, .semibold, c.palette.text, false);
    if (two) try c.labelWeight(rect(inner.x, inner.y + line_h, inner.w, line_h), title[cut..], px, .semibold, c.palette.text, false);
    if (lines.len > 2) {
        const box = rect(inner.x, inner.y, inner.w, line_h * 2);
        try c.region(id("hub.long-title"), box, false, .default);
        if (c.hovered == id("hub.long-title")) try w.tooltip(c, box, title);
    }
    return inner.y + (if (two) line_h * 2 else line_h) + 7;
}

fn detailMeta(c: *C, inner: Rect, s: *State, item: Item, pr: ?protocol.GitHubPRDetail) !f32 {
    const p = c.palette;
    const lang = s.language;
    const y = try detailTitle(c, inner, item.title);
    const by = if (item.author.len == 0) tr(lang, "Deleted user", "已注销用户") else item.author;
    const width: f32 = if (lang == .en) 82 else 64;
    const label = if (pr) |v| blk: {
        if (item.status == .open and std.ascii.eqlIgnoreCase(v.Mergeable, "MERGEABLE")) break :blk tr(lang, "Mergeable", "可合并");
        if (item.status == .open and std.ascii.eqlIgnoreCase(v.Mergeable, "CONFLICTING")) break :blk tr(lang, "Conflicts", "有冲突");
        break :blk item.status.label(lang);
    } else item.status.label(lang);
    const conflict = pr != null and item.status == .open and std.ascii.eqlIgnoreCase(pr.?.Mergeable, "CONFLICTING");
    try w.badge(c, rect(inner.x, y + 1, width, 21), label, if (conflict) .danger else item.status.tone());
    const x = inner.x + width + 10;
    try paintAvatarPill(c, s, x, y + 1, 20, item.author);
    const by_w = @min((try c.text.measure(by, .{ .px = 12.5 * c.scale, .weight = .medium }, 0)).width / c.scale + 4, @min(144, inner.w * 0.32));
    try c.labelWeight(rect(x + 26, y, by_w, 22), by, 12.5, .medium, p.text, false);
    const start = x + 26 + by_w + 8;
    var end = inner.right();
    if (pr) |v| {
        if (inner.w >= 400) {
            const adds = try std.fmt.allocPrint(c.temp(), "+{d}", .{v.Additions});
            const dels = try std.fmt.allocPrint(c.temp(), "−{d}", .{v.Deletions});
            for ([_]str{ dels, adds }, [_]Color{ p.danger, p.success }) |text, color| {
                const tw = (try c.text.measure(text, .{ .px = 12 * c.scale, .mono = true, .weight = .medium }, 0)).width / c.scale + 3;
                end -= tw;
                try c.labelStyled(rect(end, y, tw, 22), text, .{ .px = 12, .weight = .medium, .mono = true, .color = color });
                end -= 8;
            }
        }
        if (v.HeadRef.len > 0 and end - start > 60) {
            const refs = try std.fmt.allocPrint(c.temp(), "{s} → {s}", .{ v.HeadRef, v.BaseRef });
            try c.icon(.git_branch, rect(start, y + 4, 14, 14), p.icon_muted);
            const bar = rect(start + 18, y, end - start - 18, 22);
            try c.labelStyled(bar, refs, .{ .mono = true, .px = 11.5, .color = p.text_muted });
            if (c.pointer.x >= bar.x and c.pointer.x <= bar.right() and c.pointer.y >= bar.y and c.pointer.y <= bar.bottom()) try w.tooltip(c, bar, refs);
        }
    } else {
        const linked = item.related orelse &.{};
        if (linked.len > 0 and end - start >= 42) {
            const narrow = end - start < 106;
            const tw: f32 = if (narrow) @min(end - start, 68) else 106;
            const text = if (narrow) try std.fmt.allocPrint(c.temp(), "{d}", .{linked.len}) else try std.fmt.allocPrint(c.temp(), "{s}  {d}", .{ tr(lang, "Linked PRs", "关联 PR"), linked.len });
            end -= tw;
            if ((try w.button(c, ids.jump_related, rect(end, y - 2, tw, 26), .{ .leading = .git_pr, .label = text, .variant = .accent_pill })).clicked) {
                s.detail_offset = s.related_offset;
                c.requestFrame();
            }
        }
        if (item.updated_at.len >= 10 and end - start > 96)
            try c.label(rect(start, y, end - start, 22), item.updated_at[0..10], 12, p.text_muted, false);
    }
    return y + 28;
}

fn detailTabs(c: *C, area: Rect, s: *State, pr: protocol.GitHubPRDetail, available: bool) !void {
    const p = c.palette;
    const lang = s.language;
    const count = if (pr.Files) |files| files.len else 0;
    const checks = if (pr.Checks) |list| list.len else 0;
    const compact = area.w < 320;
    const files = if (available and pr.ChangedFiles > count and !compact)
        try std.fmt.allocPrint(c.temp(), "{d}/{d}", .{ count, pr.ChangedFiles })
    else if (available or pr.ChangedFiles > 0)
        try std.fmt.allocPrint(c.temp(), "{d}", .{@max(pr.ChangedFiles, @as(i64, @intCast(count)))})
    else
        "–";
    const labels = [_]str{
        tr(lang, "Conversation", "讨论"),
        if (available) try std.fmt.allocPrint(c.temp(), "{s}  {d}", .{ tr(lang, "Checks", "检查"), checks }) else tr(lang, "Checks", "检查"),
        try std.fmt.allocPrint(c.temp(), "{s}  {s}", .{ tr(lang, "Files", "文件"), files }),
    };
    var x = area.x;
    try c.divider(rect(x, area.bottom() - 1, area.w, 1));
    var tiles: [3]w.Rect = undefined;
    var hits: [3]w.Interaction = @splat(.{});
    for (&tiles, 0..) |*tile, i| {
        const preferred: f32 = if (lang == .en) switch (i) {
            0 => 104,
            1 => 88,
            else => 120,
        } else switch (i) {
            0 => 64,
            1 => 78,
            else => 118,
        };
        const tw = @min(area.right() - x, if (i == 2) preferred else @min(preferred, area.w / 3));
        tile.* = rect(x + 1, area.y + 3, @max(0, tw - 2), @max(0, area.h - 10));
        x += tw;
    }
    const enabled: usize = if (available) tiles.len else 1;
    const tab_track = tiles[0].united(tiles[tiles.len - 1]).outset(.all(2.5));
    const choice = try ui.liquid.choose(c, ids.pr_detail_tabs, tiles[0..enabled], @backingInt(s.pr_detail_tab), .{ .bar = true, .hits = hits[0..enabled] });
    if (choice.activated and choice.changed) {
        s.pr_detail_tab = @fromBackingInt(@intCast(choice.index));
        s.detail_offset = 0;
        s.detail_height = 0;
        c.requestFrame();
    }
    try choice.paintTrack(c, tab_track, tab_track.h / 2);
    try choice.lens.paint(c, choice.lens.bounds, choice.lens.bounds.h / 2, 1);
    const hov_bg = p.surface_hover;
    for (labels, tiles, hits, 0..) |text, tab, hit, i| {
        if (i >= enabled) _ = try c.control(w.childId(ids.pr_detail_tabs, i), tab, false);
        const active = choice.index == i;
        if (!active and hit.hovered and c.pressed == null) try c.box(tab, tab.h / 2, hov_bg);
        try c.focusRing(hit.focused, tab, tab.h / 2);
        const content_mark = c.scene.items.items.len;
        const content_clip = c.scene.clips.items.len;
        const color = if (active or hit.hovered) p.text else p.text_muted;
        try c.labelStyled(tab, text, .{ .px = 12.5, .weight = if (active) .semibold else .medium, .align_x = .center, .color = color, .tnum = true, .ellipsis = true });
        choice.lens.magnify(c, tab, content_mark, content_clip);
    }
    var end = area.right();
    for (pr.Reviewers orelse &.{}) |user| {
        if (end - x < 34) break;
        end -= 24;
        try paintAvatarPill(c, s, end, area.y + 8, 19, user);
    }
    for (pr.Labels orelse &.{}) |text| {
        const width = @min(108, (try c.text.measure(text, .{ .px = 11 * c.scale }, 0)).width / c.scale + 18);
        if (end - x < width + 10) break;
        end -= width + 5;
        try w.badge(c, rect(end, area.y + 8, width, 19), text, .accent);
    }
}

fn listFeedback(c: *C, area: Rect, s: *State, sink: Sink, state: HubLoad) !void {
    if (area.isEmpty()) return;
    const lang = s.language;
    const width = @min(210, area.w);
    const line = rect(area.x + (area.w - width) / 2, area.y + @min(36, @max(0, (area.h - 64) / 2)), width, 30);
    if (state.status == .loading) {
        const label = if (s.hub_tab == .issues) tr(lang, "Loading issues…", "正在加载议题…") else tr(lang, "Loading pull requests…", "正在加载 PR…");
        _ = try w.button(c, ids.hub_loading, line, .{ .label = label, .variant = .ghost, .loading = true });
    } else if (state.status == .failed) {
        try c.label(line, tr(lang, "GitHub request failed", "GitHub 加载失败"), 13, c.palette.text_muted, true);
        const retry = rect(line.x + @max(0, (width - 90) / 2), line.bottom() + 4, @min(90, width), 28);
        if ((try w.button(c, ids.hub_retry, retry, .{ .label = tr(lang, "Retry", "重试"), .leading = .refresh })).clicked) {
            sink.emit(.{ .github_refresh = s.hub_tab });
            c.requestFrame();
        }
    }
}

fn composerHeight(width: f32, is_pr: bool, item: Item) f32 {
    if (!is_pr or item.status == .merged) return 64;
    if (item.status == .closed) return 104;
    // Wrap the two toolbars independently so a narrow pane keeps full hit areas.
    return 104 + @as(f32, if (width < 560) 36 else 0) + @as(f32, if (width < 590) 36 else 0);
}

fn detailComposer(c: *C, r: Rect, s: *State, key: ItemKey, item: Item, pr: ?protocol.GitHubPRDetail, ready: bool, sink: Sink) !void {
    const lang = s.language;
    const open = item.status == .open or item.status == .draft;
    const can_review = pr != null and open;
    const edit = try s.draft(key);
    try c.divider(rect(r.x, r.y, r.w, 1));
    const stacked = can_review and r.w < 560;
    const bw: f32 = if (can_review) @min(92, (r.w - 12) / 3) else @min(88, r.w * 0.29);
    const controls_w = if (can_review) bw * 3 + 12 else bw;
    const box = rect(r.x, r.y + 11, if (stacked) r.w else @max(0, r.w - controls_w - 10), 46);
    const action_y = if (stacked) box.bottom() + 6 else box.y + 8;
    var shortcut = false;
    for (c.events.items) |*e| {
        if (e.target == ids.comment and e.input == .key and e.input.key.code == .enter and e.input.key.mods.primary()) {
            shortcut = true;
            e.target = null;
        }
    }
    const hint = if (can_review) tr(lang, "Write a comment or review…", "撰写评论或审查意见…") else tr(lang, "Write a comment…", "撰写评论…");
    _ = try w.textArea(c, ids.comment, box, edit, .{ .placeholder = hint, .font = .{ .px = 13 } });
    const bytes = std.mem.trim(u8, edit.text(), " \r\n\t");
    const empty = bytes.len == 0;
    const blocked = !ready or s.detail_load.status == .loading or s.detail_load.status == .failed;
    if (can_review) {
        const approve = rect(r.right() - controls_w, action_y, bw, 30);
        const changes = rect(approve.right() + 6, action_y, bw, 30);
        if ((try w.button(c, ids.approve, approve, .{ .label = tr(lang, "Approve", "批准"), .variant = .secondary, .disabled = blocked or !open })).clicked) {
            if (s.pr_detail != null) {
                sink.emit(.{ .github_review_pr = .{ .number = key.number, .event = .approve, .body = bytes } });
                if (!empty) try edit.setText("");
            } else sink.emit(.{ .github_approve_pr = key.number });
            c.requestFrame();
        }
        if ((try w.button(c, ids.request_changes, changes, .{ .label = tr(lang, "Changes", "要求修改"), .variant = .ghost, .disabled = blocked or empty or !open })).clicked) {
            sink.emit(.{ .github_review_pr = .{ .number = key.number, .event = .request_changes, .body = bytes } });
            try edit.setText("");
            c.requestFrame();
        }
    }
    const send = try w.button(c, ids.submit, rect(r.right() - bw, action_y, bw, 30), .{ .label = tr(lang, "Comment", "评论"), .variant = if (empty) .subtle else .primary, .disabled = empty or blocked });
    if ((send.clicked or shortcut) and !empty and !blocked) {
        sink.emit(.{ .github_comment = .{ .item = key, .text = bytes } });
        try edit.setText("");
        c.requestFrame();
    }
    const detail = pr orelse return;
    const lower = r.bottom() - 32;
    if (!open) {
        if (item.status == .closed and (try w.button(c, ids.pr_reopen_close, rect(r.right() - 96, lower, 96, 30), .{ .label = tr(lang, "Reopen", "重新打开"), .variant = .secondary, .disabled = blocked })).clicked) {
            sink.emit(.{ .github_pr_action = .{ .number = key.number, .action = .reopen } });
        }
        return;
    }
    const options_y = if (r.w < 590) lower - 36 else lower;
    const sw = @min(196, r.w * 0.60);
    const method = try w.segmentedControl(c, ids.merge_method, rect(r.x, options_y + 1, sw, 28), &.{ "Squash", "Merge", "Rebase" }, @backingInt(s.merge_method));
    if (method.changed) s.merge_method = @fromBackingInt(@intCast(method.index));
    const check = try w.checkbox(c, ids.delete_branch, rect(r.x + sw + 9, options_y, @min(110, r.w - sw - 9), 30), s.delete_branch, tr(lang, "Delete branch", "删除分支"));
    if (check.changed) s.delete_branch = check.checked;
    const mw = @min(86, (r.w - 12) / 3);
    const merge = rect(r.right() - mw, lower, mw, 30);
    const draft = rect(merge.x - mw - 6, lower, mw, 30);
    const close = rect(draft.x - mw - 6, lower, mw, 30);
    if ((try w.button(c, ids.pr_reopen_close, close, .{ .label = tr(lang, "Close", "关闭"), .variant = .ghost, .disabled = blocked })).clicked) {
        sink.emit(.{ .github_pr_action = .{ .number = key.number, .action = .close } });
    }
    if ((try w.button(c, ids.pr_ready_draft, draft, .{ .label = if (detail.IsDraft) tr(lang, "Ready", "转为就绪") else tr(lang, "To draft", "转为草稿"), .variant = .subtle, .disabled = blocked })).clicked) {
        sink.emit(.{ .github_pr_action = .{ .number = key.number, .action = if (detail.IsDraft) .ready else .draft } });
    }
    const conflict = std.ascii.eqlIgnoreCase(detail.Mergeable, "CONFLICTING");
    if ((try w.button(c, ids.merge, merge, .{ .label = tr(lang, "Merge", "合并"), .variant = .accent_pill, .disabled = blocked or detail.IsDraft or conflict })).clicked) {
        if (s.pr_detail != null) sink.emit(.{ .github_merge_pr_opts = .{ .number = key.number, .method = s.merge_method, .delete_branch = s.delete_branch } }) else sink.emit(.{ .github_merge_pr = key.number });
    }
}

fn drawer(c: *C, r: Rect, s: *State, key: ItemKey, row: Item, sink: Sink) !void {
    const inner = try detailNav(c, r, s, key, row, sink);
    var item = row;
    const full = if (s.pr_detail) |pr| key.kind == .pull_requests and pr.Number == key.number else false;
    const pr: ?protocol.GitHubPRDetail = if (full) s.pr_detail else if (key.kind == .pull_requests) .{
        .Number = key.number,
        .Title = row.title,
        .Author = row.author,
        .IsDraft = row.status == .draft,
        .HeadRef = row.head_ref,
        .BaseRef = row.base_ref,
        .Additions = row.additions,
        .Deletions = row.deletions,
        .ChangedFiles = row.changed_files,
        .Body = if (row.body.len > 0) row.body else row.list_body,
    } else null;
    if (full) {
        const v = pr.?;
        if (v.Title.len != 0) item.title = v.Title;
        if (v.Author.len != 0) item.author = v.Author;
        item.status = if (std.ascii.eqlIgnoreCase(v.State, "MERGED")) .merged else if (std.ascii.eqlIgnoreCase(v.State, "CLOSED")) .closed else if (v.IsDraft) .draft else .open;
    }
    var y = try detailMeta(c, inner, s, item, pr);
    if (pr) |detail| {
        try detailTabs(c, rect(inner.x, y, inner.w, 36), s, detail, full);
        y += 36;
    } else {
        try c.divider(rect(inner.x, y + 4, inner.w, 1));
        y += 5;
    }
    const compose = key.kind != .checks and (pr == null or s.pr_detail_tab == .conversation);
    const h = if (compose) composerHeight(inner.w, pr != null, item) else 0;
    const footer = rect(inner.x, inner.bottom() - h, inner.w, h);
    const top = y + 14;
    try detailViewport(c, rect(inner.x, top, inner.w, @max(0, footer.y - top - 10)), s, item, pr, sink);
    if (compose and footer.y >= top) try detailComposer(c, footer, s, key, item, pr, full or pr == null or s.detail_load.status == .idle, sink);
}

pub fn paintHub(c: *C, r: Rect, s: *State, sink: Sink) !void {
    const lang = s.language;
    // Resolve back before drawing, so there is no frame with only a header.
    if (s.selected_item != null) for (c.events.items) |ev| {
        if (ev.target != ids.detail_back) continue;
        const clicked = switch (ev.input) {
            .up => ev.clicked,
            .key => |k| k.code == .enter or k.code == .space,
            else => false,
        };
        if (!clicked) continue;
        if (s.parent_issue) |parent| {
            s.selected_item = .{ .kind = .issues, .number = parent.number };
            s.detail_offset = parent.offset;
            s.detail_height = parent.height;
            s.detail_load = parent.load;
            s.parent_issue = null;
        } else {
            s.clearPRLink();
            s.selected_item = null;
            s.detail_load = .{};
            if (s.hub_tab == .pull_requests and !s.pr_list_load.fresh(c.now, s.hub_state))
                sink.emit(.{ .github_refresh = .pull_requests });
        }
        s.clearSnippets();
        s.issue_more = false;
        c.requestFrame();
        break;
    };
    if (s.selected_item) |key| {
        // Do not display or enable actions on a same-number PR until the
        // daemon has confirmed the repository of a link opened from chat.
        if (s.pending_pr_link != null) {
            _ = try detailNav(c, r, s, key, .{ .number = key.number, .title = "", .status = .open }, sink);
            return;
        }
        // A linked PR is addressable even when the PR list was never opened
        // or the current filter excludes merged and closed requests.
        if (s.parent_issue) |parent| {
            for (s.issues) |issue| {
                if (issue.number != parent.number) continue;
                for (issue.related orelse &.{}) |pr| {
                    if (pr.Number == key.number and pr.Local) return drawer(c, r, s, key, .{
                        .number = pr.Number,
                        .title = pr.Title,
                        .status = pr.status(),
                        .url = pr.URL,
                        .author = pr.Author,
                        .list_body = pr.Body,
                        .head_ref = pr.HeadRef,
                        .base_ref = pr.BaseRef,
                        .additions = pr.Additions,
                        .deletions = pr.Deletions,
                        .changed_files = pr.ChangedFiles,
                    }, sink);
                }
            }
            s.parent_issue = null;
        }
        if (key.kind == s.hub_tab) for (s.items()) |item| {
            if (key.number == item.number) return drawer(c, r, s, key, item, sink);
        };
        if (key.kind == .pull_requests and s.hub_tab == .pull_requests) {
            if (s.pr_detail) |pr| {
                if (pr.Number == key.number) return drawer(c, r, s, key, .{
                    .number = pr.Number,
                    .title = pr.Title,
                    .status = .open,
                    .url = pr.URL,
                    .author = pr.Author,
                }, sink);
            }
        }
        s.selected_item = null;
    }
    const new_pr_w: f32 = if (s.hub_tab == .pull_requests) @min(86, r.w * 0.25) else 0;
    const hub_btn_h: f32 = w.ControlMetrics.compact;
    const hub_gap: f32 = w.ControlMetrics.glass_gap;
    const show_checks = s.hub_tab == .checks;
    if (s.hub_tab != .issues and (show_checks or s.checks.len > 0)) {
        if ((try w.button(c, w.childId(ids.hub_tabs, 2), rect(r.x + 8, r.y + 7, @min(116, r.w * 0.35), hub_btn_h), .{ .variant = .ghost, .label = if (show_checks) tr(lang, "Back to PRs", "返回 PR") else tr(lang, "CI checks", "CI 检查") })).clicked) {
            s.hub_tab = if (show_checks) .pull_requests else .checks;
            s.create_pr_open = false;
            s.hub_list.scrollTo(0);
            c.requestFrame();
        }
    }
    const refresh = rect(r.right() - 8 - hub_btn_h - (if (new_pr_w > 0) new_pr_w + hub_gap else 0), r.y + 7, hub_btn_h, hub_btn_h);
    const list_load: HubLoad = if (show_checks) .{} else s.listLoad(s.hub_tab).*;
    if (s.items().len != 0 and list_load.status == .loading) {
        _ = try w.button(c, ids.hub_loading, refresh, .{ .variant = .ghost, .loading = true });
    } else if ((try w.iconButton(c, ids.hub_refresh, refresh, .refresh, .{
        .tooltip = if (list_load.status == .failed) tr(lang, "Refresh failed · Retry", "刷新失败，点击重试") else tr(lang, "Refresh", "刷新"),
        .icon_color = if (list_load.status == .failed) c.palette.danger else null,
    })).clicked) {
        sink.emit(.{ .github_refresh = s.hub_tab });
    }
    if (new_pr_w > 0) {
        if ((try w.button(c, ids.new_pr, rect(r.right() - 8 - new_pr_w, r.y + 7, new_pr_w, hub_btn_h), .{ .variant = if (s.create_pr_open) .secondary else .primary, .leading = .plus, .label = tr(lang, "New PR", "新建 PR") })).clicked) {
            s.create_pr_open = !s.create_pr_open;
            if (s.create_pr_open and s.pr_head.text().len == 0 and s.log.current_branch.len > 0) {
                try s.pr_head.setText(s.log.current_branch);
            }
            c.requestFrame();
        }
    }

    // Row 2: State filter + Live search bar
    const f_top = r.y + 42;
    const is_issues = s.hub_tab == .issues;
    const state_w: f32 = if (s.hub_tab != .checks) @min(if (is_issues) @as(f32, 172) else 220, r.w * 0.44) else 0;
    if (state_w > 0) {
        if (is_issues) {
            if (s.hub_state == .merged) s.hub_state = .open;
            const cur_i: usize = switch (s.hub_state) {
                .open => 0,
                .closed => 1,
                else => 2,
            };
            const st_pick = try w.segmentedControl(c, ids.hub_state, rect(r.x + 8, f_top, state_w, 28), &.{
                tr(lang, "Open", "开放"),
                tr(lang, "Closed", "关闭"),
                tr(lang, "All", "全部"),
            }, cur_i);
            if (st_pick.changed) {
                s.hub_state = switch (st_pick.index) {
                    0 => .open,
                    1 => .closed,
                    else => .all,
                };
                sink.emit(.{ .github_query = .{ .kind = s.hub_tab, .state = @tagName(s.hub_state), .query = std.mem.trim(u8, s.hub_search.text(), " \t\r\n") } });
                c.requestFrame();
            }
        } else {
            const st_pick = try w.segmentedControl(c, ids.hub_state, rect(r.x + 8, f_top, state_w, 28), &.{
                tr(lang, "Open", "开放"),
                tr(lang, "Closed", "关闭"),
                tr(lang, "Merged", "合并"),
                tr(lang, "All", "全部"),
            }, @backingInt(s.hub_state));
            if (st_pick.changed) {
                s.hub_state = @fromBackingInt(@intCast(st_pick.index));
                sink.emit(.{ .github_query = .{ .kind = s.hub_tab, .state = @tagName(s.hub_state), .query = std.mem.trim(u8, s.hub_search.text(), " \t\r\n") } });
                c.requestFrame();
            }
        }
    }
    const search_x = r.x + 8 + (if (state_w > 0) state_w + 6 else 0);
    const hub_sr = rect(search_x, f_top, @max(60, r.right() - search_x - 8), 28);
    const has_hub_q = s.hub_search.text().len > 0;
    const search_res = try w.textInput(c, ids.hub_search, hub_sr, &s.hub_search, .{
        .placeholder = tr(lang, "Search title, author…", "搜索标题、作者…"),
        .font = .{ .px = 12 },
        .leading_inset = 20,
        .trailing_inset = if (has_hub_q) 22 else 0,
    });
    try c.icon(.search, rect(hub_sr.x + 9, hub_sr.y + 7.5, 13, 13), c.palette.icon_muted);
    if (has_hub_q) {
        const clr = rect(hub_sr.right() - 23, hub_sr.y + 5, 18, 18);
        const ch = try c.control(ids.hub_search + 101, clr, true);
        if (ch.hovered) try c.box(clr, 9, ui.glass.glassHoverBg(c.palette));
        try c.icon(.x, clr.inset(.all(4)), if (ch.hovered) c.palette.text else c.palette.text_muted);
        if (ch.clicked) {
            try s.hub_search.setText("");
            sink.emit(.{ .github_query = .{ .kind = s.hub_tab, .state = @tagName(s.hub_state), .query = "" } });
            c.requestFrame();
        }
    }
    if (search_res.submitted) {
        sink.emit(.{ .github_query = .{ .kind = s.hub_tab, .state = @tagName(s.hub_state), .query = std.mem.trim(u8, s.hub_search.text(), " \t\r\n") } });
    }

    try c.divider(rect(r.x, f_top + 33, r.w, 1));
    const body = rect(r.x, f_top + 34, r.w, @max(0, r.bottom() - (f_top + 34)));
    if (s.create_pr_open) {
        try paintCreatePRForm(c, body, s, sink);
        return;
    }

    const all_items = s.items();
    if (!show_checks) {
        const load = s.listLoad(s.hub_tab).*;
        if ((load.status == .failed or load.status == .loading) and all_items.len == 0)
            return listFeedback(c, body, s, sink, load);
    }
    s.filtered_indices.clearRetainingCapacity();
    for (all_items, 0..) |item, idx| {
        if (s.matchesHubFilter(item)) try s.filtered_indices.append(s.allocator, idx);
    }

    if (s.filtered_indices.items.len == 0) {
        if (all_items.len == 0) s.selected_item = null;
        // gh is missing or not signed in: show why the list is empty (Go AuthError).
        const auth_error = s.listAuthError(s.hub_tab);
        if (all_items.len == 0 and auth_error.len > 0) {
            _ = try w.emptyState(c, body, .git_pr, tr(lang, "GitHub CLI is not ready", "GitHub CLI 未就绪"), auth_error, "");
            return;
        }
        _ = try w.emptyState(c, body, .inbox, switch (s.hub_tab) {
            .pull_requests => tr(lang, "No pull requests", "暂无拉取请求"),
            .issues => tr(lang, "No issues", "暂无议题"),
            .checks => tr(lang, "No CI checks", "暂无 CI 检查"),
        }, "", "");
        return;
    }

    const prev = c.user_data;
    var data = Rows{ .state = s, .sink = sink };
    c.user_data = &data;
    defer c.user_data = prev;
    var incoming_hub_scroll = false;
    for (c.events.items) |ev| {
        if (ev.target == ids.items and ev.input == .scroll) {
            incoming_hub_scroll = true;
            break;
        }
    }
    const suppress_hub_hover = c.pressed == null and !c.selection.state.dragging and (s.hub_list.isActivelyScrolling() or incoming_hub_scroll);
    const saved_hub_hover = c.hovered;
    if (suppress_hub_hover) c.hovered = null;
    const hub_first = c.scene.items.items.len;
    const hub_regions_before = c.layout.regions.items.len;
    var hub_rows_end: usize = hub_first;
    var hub_paint_rect = body;
    {
        defer if (suppress_hub_hover) {
            c.hovered = saved_hub_hover;
        };
        try w.virtualListViewWithOptions(c, ids.items, body, &s.hub_list, s.filtered_indices.items.len, hubRow, .{
            .out_rows_end = &hub_rows_end,
            .out_paint_rect = &hub_paint_rect,
        });
    }
    const hub_scroll_changed = s.painted_hub_scroll != null and s.painted_hub_scroll.? != s.hub_list.scroll_y;
    const hub_scrolling = s.hub_list.isActivelyScrolling();
    if ((hub_scroll_changed or hub_scrolling) and hub_rows_end > hub_first and !c.scroll_edge_fade) {
        const eff_hovered: ?u64 = if (suppress_hub_hover) null else c.hovered;
        var row_hovered: u64 = 0;
        var row_pressed: u64 = 0;
        var row_focused: u64 = 0;
        for (c.layout.regions.items[hub_regions_before..]) |reg| {
            if (reg.id == ids.items) continue;
            if (eff_hovered != null and reg.id == eff_hovered.?) row_hovered = reg.id;
            if (c.pressed != null and reg.id == c.pressed.?) row_pressed = reg.id;
            if (c.layout.focused != null and reg.id == c.layout.focused.?) row_focused = reg.id;
        }
        var kh = std.hash.Wyhash.init(0x67697468);
        const items_ptr: usize = @intFromPtr(all_items.ptr);
        const items_len: usize = all_items.len;
        const filt_len: usize = s.filtered_indices.items.len;
        const total_h = s.hub_list.totalHeight();
        const avatar_ver: u64 = if (s.avatar_cache) |cache| cache.upload_version else 0;
        const avatars_ptr: usize = @intFromPtr(s.avatars.ptr);
        const avatars_len: usize = s.avatars.len;
        kh.update(std.mem.asBytes(&s.hub_tab));
        kh.update(std.mem.asBytes(&s.hub_state));
        kh.update(std.mem.asBytes(&s.selected_item));
        kh.update(std.mem.asBytes(&items_ptr));
        kh.update(std.mem.asBytes(&items_len));
        kh.update(std.mem.asBytes(&filt_len));
        kh.update(std.mem.asBytes(&total_h));
        kh.update(std.mem.asBytes(&avatar_ver));
        kh.update(std.mem.asBytes(&avatars_ptr));
        kh.update(std.mem.asBytes(&avatars_len));
        kh.update(std.mem.asBytes(&s.language));
        kh.update(std.mem.asBytes(&body.w));
        kh.update(std.mem.asBytes(&c.scale));
        kh.update(std.mem.asBytes(&c.palette.dark));
        kh.update(std.mem.asBytes(&c.palette.preset));
        kh.update(std.mem.asBytes(&c.palette.glass_level));
        kh.update(std.mem.asBytes(&row_hovered));
        kh.update(std.mem.asBytes(&row_pressed));
        kh.update(std.mem.asBytes(&row_focused));
        const scale_f64: f64 = @max(1.0, @as(f64, c.scale));
        const scroll_px: i32 = @intFromFloat(@round(s.hub_list.scroll_y * scale_f64));
        c.attachScrollBlit(hub_first, hub_rows_end, hub_paint_rect, scroll_px, kh.final(), false);
    }
    s.painted_hub_scroll = s.hub_list.scroll_y;
}
