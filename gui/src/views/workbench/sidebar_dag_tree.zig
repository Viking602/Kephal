//! Nested DAG run tree for the sidebar (threads and CLI tabs).
//! Mirrors MyGo internal/ui/sidebar_dag_tree.go while integrating directly into
//! ZUI's virtualized sidebar row stream.
const std = @import("std");
const b = @import("mod.zig");
const w = b.w;
const rect = b.rect;
const A = std.mem.Allocator;

pub const DagRowKind = enum {
    run,
    history_toggle,
    section_header,
};

pub const DagRow = struct {
    kind: DagRowKind,
    run_index: usize = 0,
    caller_hash: u64 = 0,
    indent: u8 = 0,
    count: usize = 0,
    finished_count: usize = 0,
};

pub const TreeState = struct {
    expanded: std.AutoHashMapUnmanaged(u64, void) = .empty,
    menu_open: bool = false,
    menu_run_index: usize = 0,
    menu_anchor: b.R = .{},
    hidden: bool = false,

    pub fn deinit(s: *TreeState, a: A) void {
        s.expanded.deinit(a);
        s.* = .{};
    }

    pub fn toggle(s: *TreeState, a: A, key: u64) !void {
        if (!s.expanded.remove(key)) try s.expanded.put(a, key, {});
    }
};

/// Identifies the session that started a DAG run: "cli:<blockID>" or "thread:<threadID>".
pub fn callerKey(a: A, r: b.p.DAGRunRecord) ![]const u8 {
    const pane = std.mem.trim(u8, r.caller_pane_id, " \t\r\n");
    for ([_][]const u8{ "cli", "thread" }) |kind| {
        const prefix = if (b.same(kind, "cli")) "cli:" else "thread:";
        if (std.mem.startsWith(u8, pane, prefix)) {
            var rest = pane[prefix.len..];
            if (std.mem.lastIndexOfScalar(u8, rest, ':')) |idx| {
                if (idx > 0) rest = rest[0..idx];
            }
            rest = std.mem.trim(u8, rest, " \t\r\n");
            if (rest.len > 0) return std.fmt.allocPrint(a, "{s}:{s}", .{ kind, rest });
        }
    }
    const tid = std.mem.trim(u8, r.caller_thread_id, " \t\r\n");
    if (tid.len > 0) return std.fmt.allocPrint(a, "thread:{s}", .{tid});
    return "";
}

/// Extracts a DAG run ID from a node terminal title like "DAG实时 · 读日志 (dag-bca2c62e)".
pub fn runIdFromTabTitle(title: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, title, " \t\r\n");
    if (trimmed.len < 3 or trimmed[trimmed.len - 1] != ')') return "";
    const open = std.mem.lastIndexOfScalar(u8, trimmed, '(') orelse return "";
    if (open + 1 >= trimmed.len - 1) return "";
    return std.mem.trim(u8, trimmed[open + 1 .. trimmed.len - 1], " \t");
}

pub fn isFinishedState(raw: []const u8) bool {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return false;
    inline for (.{ "completed", "complete", "succeeded", "success", "done", "failed", "failure", "error", "cancelled", "canceled", "aborted", "stopped", "timed_out", "timeout" }) |name| {
        if (std.ascii.eqlIgnoreCase(s, name)) return true;
    }
    return false;
}

pub fn isActiveState(raw: []const u8) bool {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return false;
    inline for (.{ "running", "in_progress", "in-progress", "active", "starting", "pending", "queued", "blocked", "waiting", "waiting_human", "human_wait", "awaiting_human", "interrupted" }) |name| {
        if (std.ascii.eqlIgnoreCase(s, name)) return true;
    }
    return false;
}

pub fn isWaitingState(raw: []const u8) bool {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    inline for (.{ "blocked", "waiting", "waiting_human", "human_wait", "awaiting_human", "pending", "queued", "interrupted" }) |name| {
        if (std.ascii.eqlIgnoreCase(s, name)) return true;
    }
    return false;
}

fn pulseRun(state: []const u8, connected: bool) bool {
    return connected and !isWaitingState(state) and isActiveState(state);
}

test "queued and human-waiting DAGs keep their markers quiet" {
    for ([_][]const u8{ "queued", "blocked", "waiting", "human_wait", "awaiting_human", "pending", "needs_reconcile", "completed" }) |state| {
        try std.testing.expect(!pulseRun(state, true));
    }
    try std.testing.expect(!pulseRun("running", false));
    try std.testing.expect(pulseRun("running", true));
}

pub fn stateColor(state: []const u8, pal: b.ui.theme.Palette) b.w.Color {
    if (isWaitingState(state)) return pal.wait_accent;
    if (isActiveState(state)) return pal.run_accent;
    if (b.contains(state, "fail") or b.contains(state, "err") or b.contains(state, "timeout") or b.contains(state, "timed_out")) return pal.fail_accent;
    if (b.contains(state, "cancel") or b.contains(state, "stop") or b.contains(state, "abort")) return pal.text_subtle;
    return pal.ok_text;
}

pub fn stateLabel(s: *const b.WorkbenchState, raw: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(raw, "waiting_human") or std.ascii.eqlIgnoreCase(raw, "human_wait") or std.ascii.eqlIgnoreCase(raw, "awaiting_human")) return s.tr("Waiting input", "等待输入");
    if (std.ascii.eqlIgnoreCase(raw, "interrupted")) return s.tr("Interrupted", "已中断");
    if (isWaitingState(raw)) return s.tr("Waiting", "等待中");
    if (isActiveState(raw)) return s.tr("Running", "运行中");
    if (b.contains(raw, "fail") or b.contains(raw, "err")) return s.tr("Failed", "失败");
    if (b.contains(raw, "cancel") or b.contains(raw, "stop") or b.contains(raw, "abort")) return s.tr("Stopped", "已停止");
    if (b.contains(raw, "timeout") or b.contains(raw, "timed_out")) return s.tr("Timed out", "超时");
    if (isFinishedState(raw)) return s.tr("Done", "完成");
    return b.fallback(raw, s.tr("Idle", "空闲"));
}

pub fn formatElapsed(a: A, created_at: i64, ended_at: ?i64, now_unix: i64) ![]const u8 {
    if (created_at <= 0) return "";
    const end_ts = ended_at orelse now_unix;
    if (end_ts <= 0 or end_ts < created_at) return "";
    const sec: u64 = @intCast(end_ts - created_at);
    if (sec < 60) return std.fmt.allocPrint(a, "{d}s", .{sec});
    if (sec < 3600) return std.fmt.allocPrint(a, "{d}m{d:0>2}s", .{ sec / 60, sec % 60 });
    return std.fmt.allocPrint(a, "{d}h{d:0>2}m", .{ sec / 3600, (sec % 3600) / 60 });
}

pub fn historyKey(caller_hash: u64) u64 {
    return b.keyId(b.id("dag.hist"), std.mem.asBytes(&caller_hash));
}

pub fn orphansHistoryKey() u64 {
    return b.id("dag.orphans.hist");
}

fn appendSubtree(
    a: A,
    runs: []const b.p.DAGRunRecord,
    parent_idx: usize,
    indent: u8,
    visited: []bool,
    out: *std.ArrayList(DagRow),
) !void {
    if (parent_idx >= runs.len or visited[parent_idx]) return;
    visited[parent_idx] = true;
    try out.append(a, .{ .kind = .run, .run_index = parent_idx, .indent = indent });
    if (indent >= 4) return;
    const pid = runs[parent_idx].id;
    if (pid.len == 0) return;
    for (runs, 0..) |child, ci| {
        if (!visited[ci] and child.parent_run_id.len > 0 and b.same(child.parent_run_id, pid)) {
            try appendSubtree(a, runs, ci, indent + 1, visited, out);
        }
    }
}

fn hasKnownParent(runs: []const b.p.DAGRunRecord, r: b.p.DAGRunRecord) bool {
    if (r.parent_run_id.len == 0) return false;
    for (runs) |other| {
        if (other.id.len > 0 and b.same(other.id, r.parent_run_id)) return true;
    }
    return false;
}

/// Appends nested DAG rows belonging to `caller_key` ("thread:<id>" or "cli:<id>").
/// Marks placed run indices in `placed` so orphan collection skips them.
pub fn appendCallerRows(
    out_alloc: A,
    temp: A,
    runs: []const b.p.DAGRunRecord,
    caller_key_str: []const u8,
    expanded: *const std.AutoHashMapUnmanaged(u64, void),
    placed: []bool,
    out: *std.ArrayList(DagRow),
) !void {
    if (runs.len == 0 or caller_key_str.len == 0) return;
    var active_roots: std.ArrayList(usize) = .empty;
    var finished_roots: std.ArrayList(usize) = .empty;
    for (runs, 0..) |r, i| {
        if (placed[i] or hasKnownParent(runs, r)) continue;
        const ck = try callerKey(temp, r);
        if (!b.same(ck, caller_key_str)) continue;
        if (isFinishedState(r.state)) {
            try finished_roots.append(temp, i);
        } else {
            try active_roots.append(temp, i);
        }
    }
    for (active_roots.items) |ri| {
        try appendSubtree(out_alloc, runs, ri, 1, placed, out);
    }
    if (finished_roots.items.len > 0) {
        const ch = b.keyId(b.id("dag.caller"), caller_key_str);
        const hkey = historyKey(ch);
        try out.append(out_alloc, .{
            .kind = .history_toggle,
            .caller_hash = hkey,
            .indent = 1,
            .count = finished_roots.items.len,
            .finished_count = finished_roots.items.len,
        });
        const show = expanded.contains(hkey);
        for (finished_roots.items) |ri| {
            if (show) {
                try appendSubtree(out_alloc, runs, ri, 2, placed, out);
            } else {
                // Mark as placed so it does not duplicate under orphans.
                markSubtreePlaced(runs, ri, placed);
            }
        }
    }
}

fn markSubtreePlaced(runs: []const b.p.DAGRunRecord, idx: usize, placed: []bool) void {
    if (idx >= runs.len or placed[idx]) return;
    placed[idx] = true;
    const pid = runs[idx].id;
    if (pid.len == 0) return;
    for (runs, 0..) |child, ci| {
        if (!placed[ci] and child.parent_run_id.len > 0 and b.same(child.parent_run_id, pid)) {
            markSubtreePlaced(runs, ci, placed);
        }
    }
}

/// Appends orphan DAG runs (runs whose caller thread/tab is not visible) plus global history.
pub fn appendOrphanRows(
    out_alloc: A,
    temp: A,
    runs: []const b.p.DAGRunRecord,
    expanded: *const std.AutoHashMapUnmanaged(u64, void),
    placed: []bool,
    out: *std.ArrayList(DagRow),
) !void {
    var active_orphans: std.ArrayList(usize) = .empty;
    var finished_orphans: std.ArrayList(usize) = .empty;
    var total_finished: usize = 0;
    for (runs) |r| if (isFinishedState(r.state)) {
        total_finished += 1;
    };
    for (runs, 0..) |r, i| {
        if (placed[i] or hasKnownParent(runs, r)) continue;
        if (isFinishedState(r.state)) {
            try finished_orphans.append(temp, i);
        } else {
            try active_orphans.append(temp, i);
        }
    }
    if (active_orphans.items.len == 0 and finished_orphans.items.len == 0) return;
    try out.append(out_alloc, .{
        .kind = .section_header,
        .count = active_orphans.items.len + finished_orphans.items.len,
        .finished_count = total_finished,
    });
    for (active_orphans.items) |ri| {
        try appendSubtree(out_alloc, runs, ri, 0, placed, out);
    }
    if (finished_orphans.items.len > 0) {
        const hkey = orphansHistoryKey();
        try out.append(out_alloc, .{
            .kind = .history_toggle,
            .caller_hash = hkey,
            .indent = 0,
            .count = finished_orphans.items.len,
            .finished_count = total_finished,
        });
        if (expanded.contains(hkey)) {
            for (finished_orphans.items) |ri| {
                try appendSubtree(out_alloc, runs, ri, 1, placed, out);
            }
        }
    }
}

pub fn countFinished(runs: []const b.p.DAGRunRecord) usize {
    var n: usize = 0;
    for (runs) |r| if (isFinishedState(r.state)) {
        n += 1;
    };
    return n;
}

pub fn paintRow(f: *b.Frame, tree: *TreeState, item: DagRow, r: b.R) !void {
    const c = f.c;
    const p = c.palette;
    const rail = r.w < 60;
    const tile = r.inset(.symmetric(if (rail) 1 else 6, 2));
    const indent_px: f32 = if (rail) 0 else b.num(item.indent) * 14;

    switch (item.kind) {
        .section_header => {
            if (rail) return;
            const title = f.s.tr("DAG Runs", "DAG 运行");
            var edge = tile.right() - 4;
            if (item.finished_count > 0) {
                const clear_lbl = f.s.tr("Clear history", "清除历史");
                const cw = @min(tile.w * 0.5, 14 + try b.textWidth(c, clear_lbl, 10.5, .medium));
                const cr = rect(edge - cw, tile.y + 6, cw, 20);
                const hit = try c.control(b.id("dag.clear_history"), cr, true);
                if (hit.hovered or hit.focused) try c.box(cr, 6, p.surface_hover);
                try c.labelWeight(cr, clear_lbl, 10.5, .medium, if (hit.hovered) p.danger else p.text_subtle, true);
                if (hit.clicked) try f.emit(.clear_dag_history);
                edge = cr.x - 6;
            }
            try c.icon(.git_fork, rect(tile.x + 6, tile.y + 9, 13, 13), p.icon_muted);
            try c.labelWeight(rect(tile.x + 24, tile.y, @max(0, edge - tile.x - 24), tile.h), title, 11.5, .medium, p.text_muted, false);
        },
        .history_toggle => {
            if (rail) return;
            const expanded = tree.expanded.contains(item.caller_hash);
            const row_r = rect(tile.x + indent_px, tile.y, @max(0, tile.w - indent_px), tile.h);
            var clear_w: f32 = 0;
            if (item.finished_count > 0 and row_r.w > 130) {
                const clear_lbl = f.s.tr("Clear", "清除");
                clear_w = 12 + try b.textWidth(c, clear_lbl, 10.5, .medium);
                const cr = rect(row_r.right() - clear_w - 2, row_r.y + 6, clear_w, 20);
                const ch = try c.control(b.keyId(item.caller_hash, "clear"), cr, true);
                if (ch.hovered or ch.focused) try c.box(cr, 6, p.surface_hover);
                try c.labelWeight(cr, clear_lbl, 10.5, .medium, if (ch.hovered) p.danger else p.text_subtle, true);
                if (ch.clicked) try f.emit(.clear_dag_history);
            }
            const toggle_r = rect(row_r.x, row_r.y, @max(0, row_r.w - clear_w - 4), row_r.h);
            const hit = try c.control(item.caller_hash, toggle_r, true);
            if (hit.hovered or hit.focused) try c.box(toggle_r, 7, p.sidebar_row_hover);
            if (hit.clicked) {
                try tree.toggle(f.s.allocator, item.caller_hash);
                f.s.side.filter_hash = null;
                c.requestFrame();
            }
            try c.icon(if (expanded) .chevron_down else .chevron_right, rect(toggle_r.x + 4, toggle_r.y + 10, 12, 12), p.icon_muted);
            const lbl = try std.fmt.allocPrint(c.temp(), "{s} · {d}", .{ f.s.tr("History", "历史"), item.count });
            try c.label(rect(toggle_r.x + 20, toggle_r.y, @max(0, toggle_r.w - 22), toggle_r.h), lbl, 11.5, p.text_subtle, false);
        },
        .run => {
            if (item.run_index >= f.s.dag_runs.len) return;
            const run = f.s.dag_runs[item.run_index];
            const key = b.keyId(b.id("dag.run"), run.id);
            const row_r = rect(tile.x + indent_px, tile.y, @max(0, tile.w - indent_px), tile.h);
            const hit = try c.control(key, row_r, true);
            if (hit.hovered or hit.focused) try c.box(row_r, 8, p.sidebar_row_hover);
            if (hit.clicked) try f.emit(.{ .open_dag_run = .{ .run_id = run.id } });
            if (c.contextClick(key)) |pt| {
                tree.menu_open = true;
                tree.menu_run_index = item.run_index;
                tree.menu_anchor = rect(pt.x, pt.y, 1, 1);
            }
            const dot_ink = stateColor(run.state, p);
            const active = pulseRun(run.state, f.store.connected);
            if (rail) {
                try c.icon(.workflow_dag, rect(row_r.x + 10, row_r.y + 7, 16, 16), dot_ink);
                try b.live_shimmer.paintPulseDot(f, row_r.right() - 8, row_r.bottom() - 8, 3, dot_ink, active);
                return;
            }
            if (item.indent > 0) {
                try c.box(rect(tile.x + indent_px - 6, tile.y + 2, 1, tile.h - 4), 0, p.border_subtle);
            }
            const cy = row_r.y + row_r.h / 2;
            try b.live_shimmer.paintPulseDot(f, row_r.x + 13, cy, 3, dot_ink, active);
            try c.icon(.terminal, rect(row_r.x + 22, cy - 6, 12, 12), p.icon_muted);
            const close = rect(row_r.right() - 24, cy - 10, 20, 20);
            const close_hit = try c.control(b.keyId(key, "close"), close, true);
            if (close_hit.hovered) try c.box(close, 6, p.danger_surface);
            try c.icon(.x, close.inset(.all(4)), if (close_hit.hovered) p.danger else b.ui.theme.withAlpha(p.text_subtle, if (hit.hovered) 1 else 0.55));
            if (close_hit.clicked) try f.emit(.{ .close_dag_run = run.id });
            var end = close.x - 6;
            if ((row_r.contains(c.pointer) and c.layout.focus_trap == null) or hit.focused or c.layout.focused == b.keyId(key, "open")) {
                const open = rect(end - 20, cy - 10, 20, 20);
                const quick = try c.control(b.keyId(key, "open"), open, true);
                if (quick.hovered) try c.box(open, 6, p.accent_surface);
                try c.icon(.git_branch, open.inset(.all(4)), p.accent);
                if (quick.clicked) try f.emit(.{ .open_dag_run = .{ .run_id = run.id } });
                if (quick.hovered) {
                    const elapsed = c.now - c.hover_since;
                    if (elapsed >= 0.5) try w.tooltip(c, open, f.s.tr("Open in DAG", "查看 DAG 画布")) else c.scheduleWake(0.5 - elapsed);
                }
                end = open.x - 6;
            }
            const x = row_r.x + 40;
            const width = @max(0, end - x);
            const title = b.fallback(run.workflow_name, b.fallback(run.workflow_id, run.id));
            try c.labelWeight(rect(x, cy - 14.5, width, 16), title, 12, b.weight(540), p.text, false);
            const detail = try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ run.id, stateLabel(f.s, run.state) });
            try c.labelStyled(rect(x, cy + 2.5, width, 12), detail, .{ .px = 9.5, .mono = true, .color = p.text_subtle });
        },
    }
}

pub fn paintContextMenu(f: *b.Frame, tree: *TreeState) !void {
    const menu_id = b.id("dag.menu");
    if (tree.menu_run_index >= f.s.dag_runs.len) {
        tree.menu_open = false;
        return;
    }
    if (!tree.menu_open and !w.popoverMounted(f.c, menu_id)) return;
    const run = f.s.dag_runs[tree.menu_run_index];
    const active = isActiveState(run.state);
    const Action = enum { open, cancel, close, clear };
    var items_buf: [4]w.RichMenuItem = undefined;
    var acts_buf: [4]Action = undefined;
    var count: usize = 0;

    items_buf[count] = .{ .label = f.s.tr("View DAG Canvas", "查看 DAG 画布"), .icon = .workflow_dag };
    acts_buf[count] = .open;
    count += 1;

    if (active) {
        items_buf[count] = .{ .label = f.s.tr("Cancel Run", "取消运行"), .icon = .circle_stop, .danger = true, .separator_before = true };
        acts_buf[count] = .cancel;
        count += 1;
    }

    items_buf[count] = .{ .label = f.s.tr("Clear history", "清除已结束运行"), .icon = .refresh_cw, .separator_before = true };
    acts_buf[count] = .clear;
    count += 1;

    items_buf[count] = .{ .label = f.s.tr("Close & Remove", "关闭并移除"), .icon = .trash_2, .danger = true, .separator_before = true };
    acts_buf[count] = .close;
    count += 1;

    const choice = try w.richContextMenu(f.c, menu_id, tree.menu_anchor, items_buf[0..count], &tree.menu_open, .{});
    if (!choice.changed or choice.index >= count) return;
    switch (acts_buf[choice.index]) {
        .open => try f.emit(.{ .open_dag_run = .{ .run_id = run.id } }),
        .cancel => try f.emit(.{ .cancel_dag_run = run.id }),
        .close => try f.emit(.{ .close_dag_run = run.id }),
        .clear => try f.emit(.clear_dag_history),
    }
}
