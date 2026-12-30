//! Handoff cards measure their details and wrapped actions before scrolling.
//! Paint and hit testing then use those same bounds for the entire frame.
const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const ws = @import("mod.zig");
const tr = ws.tr;
const protocol = @import("app").protocol;
const Str = []const u8;

const Actions = struct {
    const Kind = enum { accept, revise, review, worker, cancel };
    bounds: std.EnumArray(Kind, ?w.Rect) = .initFill(null),
    height: f32 = 0,

    fn layout(task: *const protocol.Task, review_id: Str, width: f32) Actions {
        const ready = std.ascii.eqlIgnoreCase(task.State, "ready");
        const reviewing = std.ascii.eqlIgnoreCase(task.State, "reviewing");
        const closed = std.ascii.eqlIgnoreCase(task.State, "accepted") or std.ascii.eqlIgnoreCase(task.State, "cancelled");
        const widths = std.EnumArray(Kind, f32).init(.{
            .accept = if (ready) 78 else 0,
            .revise = if (ready or reviewing) 94 else 0,
            .review = if (review_id.len != 0) 96 else 0,
            .worker = if (task.WorkerThreadID.len != 0) 88 else 0,
            .cancel = if (closed) 0 else 68,
        });
        var result: Actions = .{};
        const gap = w.ControlMetrics.glass_gap;
        var x: f32 = 0;
        var y: f32 = 0;
        for (std.meta.tags(Kind)) |kind| {
            const size = @min(width, widths.get(kind));
            if (size <= 0) continue;
            if (x > 0 and x + size > width) {
                x = 0;
                y = result.height + gap;
            }
            if (kind == .cancel) x = width - size;
            const r = w.rect(x, y, size, w.ControlMetrics.compact);
            result.bounds.set(kind, r);
            x = r.right() + gap;
            result.height = r.bottom();
        }
        return result;
    }

    fn draw(self: *const Actions, c: *w.UiContext, state: *ws.WorkspaceState, card: w.Rect, review_id: Str, index: usize) !void {
        const task = &state.tasks[index];
        const lang = state.language;
        const top = card.bottom() - self.height - 8;
        inline for (comptime std.meta.tags(Kind)) |kind| {
            if (self.bounds.get(kind)) |area| {
                const spec: struct { w.ButtonVariant, Str, ws.WorkspaceAction } = switch (kind) {
                    .accept => .{ .primary, tr(lang, "Accept", "接受"), .{ .task_accept = task.ID } },
                    .revise => .{ .secondary, tr(lang, "Revise", "请求修改"), .{ .task_request_revision = task.ID } },
                    .review => .{ .subtle, tr(lang, "View review", "查看审查"), .{ .task_open_review = review_id } },
                    .worker => .{ .subtle, tr(lang, "Worker", "查看执行"), .{ .task_open_worker = task.WorkerThreadID } },
                    .cancel => .{ .ghost, tr(lang, "Cancel", "取消"), .{ .task_cancel = task.ID } },
                };
                const variant, const label, const action = spec;
                const id = w.childId(std.hash.Wyhash.hash(0, "ws.task." ++ @tagName(kind)), index);
                const r = w.rect(card.x + 10 + area.x, top + area.y, area.w, area.h);
                if ((try w.button(c, id, r, .{ .variant = variant, .label = label })).clicked)
                    state.sink.emit(action);
            }
        }
    }
};

const Card = struct {
    review_id: Str,
    findings: []const protocol.Finding,
    decision: Str,
    info: ui.text.LayoutRef,
    info_h: f32,
    actions: Actions,
    height: f32,

    fn measure(c: *w.UiContext, task: *const protocol.Task, reviews: []const protocol.Review, width: f32) !Card {
        const review: ?*const protocol.Review = for (reviews) |*rev| {
            if ((task.ReviewID.len > 0 and std.mem.eql(u8, rev.ID, task.ReviewID)) or std.mem.eql(u8, rev.TaskID, task.ID))
                break rev;
        } else null;
        const review_id = if (task.ReviewID.len > 0) task.ReviewID else if (review) |rev| rev.ID else "";
        const findings: []const protocol.Finding = if (review) |rev| rev.Verdict.findings orelse &.{} else &.{};
        const findings_h: f32 = if (findings.len > 0) 24 + ui.scene.number(@min(findings.len, 6)) * 26 else 0;
        const text = if (task.Detail.len > 0) task.Detail else if (task.Check.len > 0) task.Check else if (task.Contract.len > 0) task.Contract else task.Request;
        const info = try c.text.layoutLinesReadOnly(c.temp(), text, .{ .px = 12 * c.scale }, @max(1, (width - 24) * c.scale), .word, false);
        const info_h: f32 = if (text.len == 0) 0 else ui.scene.number(std.math.clamp(info.get().lines.items.len, 1, 4)) * 17 + 4;
        const actions = Actions.layout(task, review_id, width - 20);
        return .{
            .review_id = review_id,
            .findings = findings,
            .decision = if (review) |rev| rev.Verdict.decision else "",
            .info = info,
            .info_h = info_h,
            .actions = actions,
            .height = 80 + info_h + findings_h + (if (actions.height > 0) actions.height + 8 else 0),
        };
    }
};

pub fn paint(c: *w.UiContext, r: w.Rect, state: *ws.WorkspaceState) !void {
    const p = c.palette;
    const lang = state.language;
    const hdr = w.rect(r.x, r.y, r.w, 38);
    try c.box(hdr, 0, ui.theme.withAlpha(p.toolbar, ui.theme.glassTint(0.44, p.glass_level)));
    try c.divider(w.rect(hdr.x, hdr.bottom() - 1, hdr.w, 1));
    const title = try std.fmt.allocPrint(c.temp(), "{s} · {d}", .{ tr(lang, "Handoffs", "移交"), state.tasks.len });
    try c.labelStyled(w.rect(hdr.x + 12, hdr.y, hdr.w - 138, hdr.h), title, .{ .px = 12, .weight = w.numericWeight(560), .color = p.text_muted, .tnum = true, .ellipsis = true });
    const action = try w.button(c, w.childId(ws.tabs_id, 44), w.rect(hdr.right() - 118, hdr.y + 5, 108, 28), .{ .label = tr(lang, "Delegate task", "委派任务"), .variant = .secondary, .disabled = state.delegate_task == null });
    if (action.clicked) if (state.delegate_task) |delegate| delegate(state.sink.context);

    const body = w.rect(r.x, hdr.bottom(), r.w, @max(0, r.bottom() - hdr.bottom()));
    if (body.isEmpty()) return;
    if (state.tasks.len == 0) {
        state.handoffs_scroll = 0;
        _ = try w.emptyState(c, body, .git_fork, tr(lang, "No handoffs yet", "暂无任务移交"), tr(lang, "Delegated tasks and Claude review findings appear here.", "跨会话委派的任务与审查结果将显示在此处。"), "");
        return;
    }

    const scroll_id = std.hash.Wyhash.hash(0, "workspace.handoffs.scroll");
    const prev_wheel = c.layer.wheel;
    const prev_clip = c.layer.clip;
    c.layer.wheel = scroll_id;
    c.layer.clip = prev_clip.intersect(body);
    defer {
        c.layer.wheel = prev_wheel;
        c.layer.clip = prev_clip;
    }
    try c.region(scroll_id, body, false, .default);
    const inner = body.inset(.all(12));
    if (inner.w <= 20) return;
    const cards = try c.temp().alloc(Card, state.tasks.len);
    var count: usize = 0;
    defer for (cards[0..count]) |*card| card.info.deinit();
    var content_h: f32 = 0;
    for (state.tasks, cards) |*task, *card| {
        card.* = try Card.measure(c, task, state.reviews, inner.w);
        if (count != 0) content_h += 10;
        content_h += card.height;
        count += 1;
    }

    const max_scroll = @max(0, content_h - inner.h);
    state.handoffs_scroll = std.math.clamp(state.handoffs_scroll, 0, max_scroll);
    const hres = try c.smoothScroll(scroll_id, &state.handoffs_scroll, max_scroll, .{});
    try c.scene.pushClip(c.pixels(body), 0);
    defer c.scene.popClip() catch unreachable;
    var y = inner.y - hres.snapped;

    const stages_en = [_][]const u8{ "Queued", "Impl", "Verify", "Review", "Ready" };
    const stages_zh = [_][]const u8{ "排队", "实现", "校验", "审查", "就绪" };

    for (state.tasks, cards, 0..) |*task, *measured, ti| {
        const card = w.rect(inner.x, y, inner.w, measured.height);
        y += measured.height + 10;
        if (card.intersect(body).isEmpty()) continue;
        const findings = measured.findings;
        const info_h = measured.info_h;
        const st_idx = protocol.taskPipelineStage(task.State);
        const is_blocked = std.ascii.eqlIgnoreCase(task.State, "blocked") or std.ascii.eqlIgnoreCase(task.State, "reconcile");
        const is_done = std.ascii.eqlIgnoreCase(task.State, "accepted") or std.ascii.eqlIgnoreCase(task.State, "ready");
        const border_col = if (is_done) ui.theme.withAlpha(p.success, 0.45) else if (is_blocked) ui.theme.withAlpha(p.warning, 0.45) else ui.glass.glassCardBorder(p);
        try c.border(card, 12, ui.glass.glassCardFill(p), border_col, 1);

        // Title row + Attempt + State pill
        const tile_tone: w.Tone = if (is_done) .success else if (is_blocked) .warning else .accent;
        const tile_ink = if (is_done) p.success else if (is_blocked) p.warning else p.accent;
        const tile_bg = if (is_done) p.success_surface else if (is_blocked) p.warning_surface else p.accent_surface;
        try c.border(w.rect(card.x + 10, card.y + 10, 24, 24), 6, tile_bg, ui.theme.withAlpha(tile_ink, 0.30), 1);
        try c.icon(.bot, w.rect(card.x + 15.75, card.y + 15.75, 12.5, 12.5), tile_ink);
        try c.labelWeight(w.rect(card.x + 42, card.y + 10, @max(0, card.w - 205), 22), if (task.Title.len > 0) task.Title else task.ID, 13.5, .semibold, p.text, false);
        var att_buf: [32]u8 = undefined;
        const att = try std.fmt.bufPrint(&att_buf, "{s} {d}", .{ tr(lang, "Attempt", "尝试"), @max(@as(i64, 1), task.Attempt) });
        try w.badge(c, w.rect(card.right() - 156, card.y + 12, 68, 19), att, .neutral);
        try w.badge(c, w.rect(card.right() - 82, card.y + 12, 72, 19), if (task.State.len > 0) task.State else "queued", tile_tone);

        // 5-stage pipeline strip
        const seg_gap: f32 = 3;
        const seg_w = (card.w - 20 - seg_gap * 4) / 5;
        const pipe_y = card.y + 42;
        for (0..5) |si| {
            const sx = card.x + 10 + ui.scene.number(si) * (seg_w + seg_gap);
            const reached = st_idx >= @as(i32, @intCast(si));
            const active = st_idx == @as(i32, @intCast(si));
            const bar_col = if (is_blocked and si == 2) p.warning else if (st_idx >= 5 or (reached and !active)) p.success else if (active) p.accent else p.border_subtle;
            const bar = w.rect(sx, pipe_y, seg_w, 3);
            if (active) {
                const q = c.pixels(bar);
                try c.scene.gradient(q, 1.5 * c.scale, false, .{ q[0], 0, q[0] + q[2], 0 }, &.{ .{ .at = 0, .color = p.send_grad[0] }, .{ .at = 1, .color = p.send_grad[1] } });
            } else try c.box(bar, 1.5, bar_col);
            const lbl = if (lang == .zh_CN) stages_zh[si] else stages_en[si];
            const lbl_col = if (active) p.accent else if (reached) p.text_muted else p.text_subtle;
            try c.labelWeight(w.rect(sx, pipe_y + 6, seg_w, 16), lbl, 9.5, w.numericWeight(480), lbl_col, true);
        }

        // Detail / Contract / Check summary (wrapped up to 4 lines)
        if (info_h > 0) {
            var info_layout = measured.info.get().*;
            info_layout.line_height = 17 * c.scale;
            const info_clip = w.rect(card.x + 12, card.y + 68, card.w - 24, info_h);
            const ic = c.layer.clip;
            c.layer.clip = ic.intersect(info_clip);
            try c.scene.pushClip(c.pixels(info_clip), 0);
            try info_layout.emitGlyphs(c.scene, info_clip.x * c.scale, info_clip.y * c.scale, p.text_muted);
            c.scene.popClip() catch unreachable;
            c.layer.clip = ic;
        }

        // Review findings if any
        var ay = card.y + 72 + info_h;
        if (findings.len > 0) {
            const verdict_txt = measured.decision;
            const rev_hdr = try std.fmt.allocPrint(c.temp(), "{s} ({d}) {s}", .{ tr(lang, "Review Findings", "审查发现"), findings.len, verdict_txt });
            try c.labelStyled(w.rect(card.x + 12, ay, card.w - 24, 20), rev_hdr, .{ .px = 11.5, .weight = .medium, .color = p.warning, .tnum = true, .ellipsis = true });
            ay += 22;
            for (findings[0..@min(findings.len, 6)], 0..) |fnd, fi| {
                const fr = w.rect(card.x + 12, ay, card.w - 24, 22);
                const loc = try std.fmt.allocPrint(c.temp(), "{s}:{d}", .{ fnd.file, fnd.line });
                const loc_w = @min(160, ui.scene.number(loc.len) * 6.5 + 14);
                const fid = w.childId(std.hash.Wyhash.hash(ti, "ws.finding"), fi);
                const fhit = try c.control(fid, w.rect(fr.x, fr.y, loc_w, 20), fnd.file.len > 0);
                try c.box(w.rect(fr.x, fr.y, loc_w, 20), 6, if (fhit.hovered) p.accent_surface else p.surface);
                try c.labelStyled(w.rect(fr.x + 5, fr.y, loc_w - 10, 20), loc, .{ .px = 11, .mono = true, .color = p.accent });
                if (fhit.clicked and fnd.file.len > 0) {
                    state.sink.emit(.{ .open_file_line = .{ .path = fnd.file, .line = fnd.line } });
                }
                try c.label(w.rect(fr.x + loc_w + 8, fr.y, @max(0, fr.w - loc_w - 8), 20), fnd.issue, 11.5, p.text_muted, false);
                ay += 26;
            }
        }

        try measured.actions.draw(c, state, card, measured.review_id, ti);
    }
}

const PanelTest = struct {
    last: ?ws.WorkspaceAction = null,

    fn record(context: ?*anyopaque, action: ws.WorkspaceAction) void {
        const self: *PanelTest = @ptrCast(@alignCast(context.?));
        self.last = action;
    }

    fn draw(c: *w.UiContext, area: w.Rect) !void {
        try paint(c, area, @ptrCast(@alignCast(c.user_data.?)));
    }

    fn button(tester: *ui.tester.Tester, comptime key: Str, index: usize) !w.Rect {
        const id = w.childId(std.hash.Wyhash.hash(0, "ws.task." ++ key), index);
        for (tester.ctx.layout.hitRegions()) |hit| {
            if (hit.id != id) continue;
            const r = hit.rect;
            try std.testing.expectEqual(r, r.intersect(hit.clip));
            try std.testing.expectEqual(id, tester.hitIdAt(r.x + r.w / 2, r.y + r.h / 2).?);
            return r;
        }
        return error.MissingAction;
    }
};

test "handoff actions wrap inside narrow cards and deliver the linked target in both languages" {
    const t = std.testing;
    var state = try ws.WorkspaceState.init(t.allocator);
    defer state.deinit();
    var log: PanelTest = .{};
    state.sink = .{ .context = &log, .dispatch = PanelTest.record };
    state.tasks = &.{.{ .ID = "task", .State = "ready", .WorkerThreadID = "thread", .Detail = "Verify the update" }};
    state.reviews = &.{.{ .ID = "report", .TaskID = "task", .Verdict = .{ .findings = &.{.{ .file = "a.zig", .line = 42 }} } }};
    const tester = try ui.tester.Tester.init(t.allocator, 300, 520, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    tester.setView(PanelTest.draw, &state);
    for ([_]ws.Language{ .en, .zh_CN }) |language| {
        state.language = language;
        for ([_]u32{ 228, 300, 540 }) |width| {
            tester.width = width;
            try tester.advance(16);
            var used: [5]w.Rect = undefined;
            inline for (.{
                .{ "accept", "task_accept", "task" },
                .{ "revise", "task_request_revision", "task" },
                .{ "review", "task_open_review", "report" },
                .{ "worker", "task_open_worker", "thread" },
                .{ "cancel", "task_cancel", "task" },
            }, 0..) |expected, i| {
                const r = try PanelTest.button(tester, expected[0], 0);
                try t.expect(r.x >= 22 and r.right() <= ui.scene.number(width) - 22);
                for (used[0..i]) |previous| try t.expect(r.intersect(previous).isEmpty());
                used[i] = r;
                log.last = null;
                try tester.click(r.x + r.w / 2, r.y + r.h / 2);
                try tester.advance(16);
                const action = log.last orelse return error.MissingDispatch;
                try t.expectEqualStrings(expected[1], @tagName(action));
                try t.expectEqualStrings(expected[2], @field(action, expected[1]));
            }
            try t.expectEqual(width < 540, used[4].y > used[0].y);
        }
    }
}

test "handoff scroll clamps before painting when action rows collapse on resize" {
    const t = std.testing;
    var state = try ws.WorkspaceState.init(t.allocator);
    defer state.deinit();
    const task = protocol.Task{ .ID = "t", .State = "ready", .WorkerThreadID = "child", .ReviewID = "r" };
    state.tasks = &.{ task, task, task };
    const tester = try ui.tester.Tester.init(t.allocator, 300, 290, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    tester.setView(PanelTest.draw, &state);
    state.handoffs_scroll = 10000;
    try tester.frame();
    const narrow = try PanelTest.button(tester, "cancel", 2);
    const old_scroll = state.handoffs_scroll;
    tester.width = 640;
    try tester.advance(16);
    const wide = try PanelTest.button(tester, "cancel", 2);
    try t.expect(state.handoffs_scroll < old_scroll);
    try t.expectEqual(narrow.bottom(), wide.bottom());
    const resized_scroll = state.handoffs_scroll;
    try tester.trackpad(wide.x + 8, wide.y + 8, -40);
    try tester.advance(16);
    try t.expectApproxEqAbs(resized_scroll - 40, state.handoffs_scroll, 0.01);
    state.tasks = state.tasks[0..1];
    try tester.advance(16);
    try t.expectEqual(0, state.handoffs_scroll);
    _ = try PanelTest.button(tester, "revise", 0);
}
