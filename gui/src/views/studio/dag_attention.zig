//! Possible-timeout notices of DAG runs and the agent soft timeout field of
//! the Studio editor (docs/headless-dag-orchestration.md section 7.2).
//!
//! An agent node that runs past its soft timeout keeps its turn and asks the
//! user to confirm. The daemon puts the question in the run list and in the
//! run snapshot as an "attention" object. The user answers with
//! dag.node.confirm_timeout: action "continue" waits another window, action
//! "cancel" stops the turn.
const std = @import("std");
const p = @import("app").protocol;
const g = @import("drawing.zig");
const studio = @import("mod.zig");
const tr = studio.tr;
const rect = g.rect;
const Rect = g.Rect;

pub const notice_continue_id = g.id("dag.timeout.continue");
pub const notice_cancel_id = g.id("dag.timeout.cancel");
pub const notice_region_id = g.id("dag.timeout.notice");
pub const node_continue_id = g.id("dag.node.timeout.continue");
pub const node_cancel_id = g.id("dag.node.timeout.cancel");
pub const node_field_id = g.id("dag.ed.soft_timeout");
pub const workflow_field_id = g.id("dag.wf.soft_timeout");
pub const max_notices = 3;
pub const notice_h: f32 = 96;

/// One run that waits for the user to confirm a possible timeout.
pub const Notice = struct { run_id: []const u8, attention: p.DAGRunAttention };

/// The pending attention of a run. The last applied snapshot is the newest
/// copy when it belongs to this run; else the run list row is used.
pub fn forRun(snap_run: []const u8, snap: ?p.DAGRunAttention, history: []const p.DAGRunRecord, run_id: []const u8) ?p.DAGRunAttention {
    if (run_id.len == 0) return null;
    const att = if (std.mem.eql(u8, snap_run, run_id)) snap else for (history) |row| {
        if (std.mem.eql(u8, row.id, run_id)) break row.attention;
    } else null;
    const v = att orelse return null;
    if (!std.mem.eql(u8, v.kind, "possible_timeout") or v.node_id.len == 0) return null;
    return v;
}

/// The runs that wait for a confirmation: the selected run first, then the
/// other listed runs, newest first. At most max_notices.
pub fn collect(buf: *[max_notices]Notice, selected: []const u8, snap_run: []const u8, snap: ?p.DAGRunAttention, history: []const p.DAGRunRecord) []Notice {
    var n: usize = 0;
    if (forRun(snap_run, snap, history, selected)) |att| {
        buf[n] = .{ .run_id = selected, .attention = att };
        n += 1;
    }
    for (history) |row| {
        if (n == max_notices) break;
        if (std.mem.eql(u8, row.id, selected)) continue;
        const att = forRun(snap_run, snap, history, row.id) orelse continue;
        buf[n] = .{ .run_id = row.id, .attention = att };
        n += 1;
    }
    return buf[0..n];
}

fn confirm(s: *studio.StudioState, run_id: []const u8, node_id: []const u8, cancel: bool) void {
    s.emit(.{ .dag_confirm_timeout = .{ .target = .{ .run_id = run_id, .node_id = node_id }, .cancel = cancel } });
}

/// Paint one notice for each run in notices, stacked up from the bottom left
/// of the canvas viewport v (the minimap keeps the bottom right corner).
pub fn paintNotices(c: *g.C, v: Rect, s: *studio.StudioState, notices: []const Notice) !void {
    if (notices.len == 0 or v.w < 280 or v.h < notice_h + 28) return;
    const lang = s.language;
    const pal = c.palette;
    const w = @min(560, v.w - (if (v.w >= 460) @as(f32, 210) else 28));
    var y = v.bottom() - 14;
    for (notices, 0..) |n, i| {
        y -= notice_h;
        if (y < v.y + 56) break;
        const r = rect(v.x + 14, y, w, notice_h);
        y -= 10;
        try c.region(g.w.childId(notice_region_id, i), r, false, .default);
        try g.w.paintFloatingGlass(c, r, 14, true);
        try c.border(r, 14, g.theme.withAlpha(pal.warning, if (pal.dark) 0.10 else 0.06), g.theme.withAlpha(pal.warning, 0.45), 1);
        const badge_r = rect(r.x + 12, r.y + 10, 22, 22);
        try c.box(badge_r, 11, g.theme.withAlpha(pal.warning, if (pal.dark) 0.20 else 0.14));
        try c.icon(.alert_triangle, badge_r.inset(.all(4.5)), pal.warning);
        const att = n.attention;
        const run_short = n.run_id[0..@min(10, n.run_id.len)];
        const title = try std.fmt.allocPrint(c.temp(), "{s} · {s} · {s} {s}", .{ tr(lang, "Possible timeout", "可能超时"), att.node_id, tr(lang, "run", "运行"), run_short });
        try c.labelWeight(rect(badge_r.right() + 8, r.y + 10, @max(0, r.right() - badge_r.right() - 20), 22), title, 12.5, .semibold, pal.text, false);
        const elapsed_min = @divTrunc(@max(0, att.elapsed_sec), 60);
        const soft_min = @divTrunc(@max(0, att.soft_timeout_sec), 60);
        const detail = if (lang == .zh_CN)
            try std.fmt.allocPrint(c.temp(), "已运行 {d} 分钟，超过 {d} 分钟软超时。该轮次仍在运行。", .{ elapsed_min, soft_min })
        else
            try std.fmt.allocPrint(c.temp(), "Running {d} min, past the {d} min soft timeout. The turn still runs.", .{ elapsed_min, soft_min });
        try c.labelStyled(rect(r.x + 14, r.y + 36, r.w - 28, 18), detail, .{ .px = 11.5, .color = pal.text_muted, .tnum = true });
        const bw = @min(150, (r.w - 36) / 2);
        if (try g.button(c, g.w.childId(notice_continue_id, i), rect(r.x + 14, r.y + 58, bw, 28), tr(lang, "Continue waiting", "继续等待"), .primary))
            confirm(s, n.run_id, att.node_id, false);
        if (try g.button(c, g.w.childId(notice_cancel_id, i), rect(r.x + 22 + bw, r.y + 58, bw, 28), tr(lang, "Cancel turn", "取消轮次"), .danger))
            confirm(s, n.run_id, att.node_id, true);
    }
}

/// Paint the confirm buttons of one node in the node inspector. Returns the
/// height used.
pub fn paintNodeButtons(c: *g.C, x: f32, y: f32, w: f32, s: *studio.StudioState, target: studio.NodeTarget) !f32 {
    const lang = s.language;
    const half = (w - 6) / 2;
    if (try g.button(c, node_continue_id, rect(x, y, half, 29), tr(lang, "Continue waiting", "继续等待"), .primary))
        confirm(s, target.run_id, target.node_id, false);
    if (try g.button(c, node_cancel_id, rect(x + half + 6, y, half, 29), tr(lang, "Cancel turn", "取消轮次"), .danger))
        confirm(s, target.run_id, target.node_id, true);
    return 36;
}

/// The editor text of a soft timeout in seconds: "" for the default, "off"
/// for a negative value, else minutes.
pub fn format(buf: []u8, sec: i64) []const u8 {
    if (sec == 0) return "";
    if (sec < 0) return "off";
    const min = @as(f64, @floatFromInt(sec)) / 60.0;
    return std.fmt.bufPrint(buf, "{d}", .{min}) catch "";
}

/// Parse the editor text of a soft timeout to seconds. Empty or 0 gives 0
/// (the daemon default of 30 min). "off" or a negative number gives -1 (no
/// soft timeout). Other numbers are minutes. Returns null for other text.
pub fn parse(text: []const u8) ?i64 {
    const t = std.mem.trim(u8, text, " \t");
    if (t.len == 0) return 0;
    if (std.ascii.eqlIgnoreCase(t, "off") or std.mem.eql(u8, t, "关闭")) return -1;
    const min = std.fmt.parseFloat(f64, t) catch return null;
    if (!std.math.isFinite(min)) return null;
    if (min < 0) return -1;
    if (min == 0) return 0;
    return @max(1, @as(i64, @intFromFloat(@round(@min(min, 1e7) * 60))));
}

/// Paint a labeled soft timeout input. Returns the new value in seconds when
/// the user changed the text to a valid value.
pub fn paintField(c: *g.C, key: u64, x: f32, y: f32, w: f32, editor: anytype, lang: studio.Language, label: []const u8) !?i64 {
    try c.label(rect(x, y, w, 16), label, 11, c.palette.text_muted, false);
    const res = try g.w.textInput(c, key, rect(x, y + 17, w, 27), editor, .{ .placeholder = tr(lang, "Default 30, or off", "默认 30，或 off"), .font = .{ .px = 12 } });
    if (!res.changed) return null;
    return parse(editor.text());
}
