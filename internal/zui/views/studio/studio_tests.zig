const std = @import("std");
const ui = @import("ui");
const app = @import("app");
const studio = @import("mod.zig");
const g = @import("drawing.zig");
const Tester = ui.tester.Tester;
const a = std.testing.allocator;
const expect = std.testing.expect;
const eq = std.testing.expectEqual;
const near = std.testing.expectApproxEqAbs;
const Host = struct {
    state: studio.StudioState,
    modal: bool = false,
    last: ?studio.StudioAction = null,
    captured: ?[]const u8 = null,
    fn capture(ptr: ?*anyopaque, pane: []const u8) void {
        const h: *Host = @ptrCast(@alignCast(ptr.?));
        h.captured = pane;
    }
    fn view(c: *g.C, r: g.Rect) !void {
        const h: *Host = @ptrCast(@alignCast(c.user_data.?));
        try studio.paint(c, r, &h.state);
        _ = try g.w.glassModal(c, r, g.rect(240, 135, 470, 320), .{ .id = g.id("test.settings"), .open = &h.modal });
    }
    fn receive(ptr: ?*anyopaque, action: studio.StudioAction) void {
        const h: *Host = @ptrCast(@alignCast(ptr.?));
        h.last = action;
    }
    fn bind(h: *Host, t: *Tester) !void {
        h.state.on_action = receive;
        h.state.action_context = h;
        h.state.tern.capture_context = h;
        h.state.tern.request_capture = capture;
        t.setView(view, h);
        try t.frame();
        const stats = t.lastStats();
        const name = std.mem.sliceTo(&stats.adapter_name, 0);
        try expect(name.len > 0 and stats.draw_calls > 0);
        std.debug.print("{s} | {s} | {d} draws | {d} GPU ns\n", .{ @tagName(h.state.mode), name, stats.draw_calls, stats.gpu_ns });
    }
};
fn bounds(t: *Tester, id: u64) !g.Rect {
    for (t.ctx.layout.hitRegions()) |region| if (region.id == id and !region.rect.intersect(region.clip).isEmpty()) return region.rect.intersect(region.clip);
    return error.MissingVisibleControl;
}
fn center(r: g.Rect) g.Point {
    return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
}
fn click(t: *Tester, id: u64) !void {
    const pt = center(try bounds(t, id));
    try eq(@as(?u64, id), t.hitIdAt(pt.x, pt.y));
    try t.click(pt.x, pt.y);
    try t.frame();
}
fn coverage(t: *Tester, px: []const u8, region: g.Rect, ink: g.Color) usize {
    const r = region.intersect(t.ctx.viewport);
    var total: usize = 0;
    for (@as(usize, @intFromFloat(r.y * t.scale))..@as(usize, @intFromFloat(r.bottom() * t.scale))) |y|
        for (@as(usize, @intFromFloat(r.x * t.scale))..@as(usize, @intFromFloat(r.right() * t.scale))) |x| {
            const sample = px[(y * t.width + x) * 4 ..][0..4];
            for (0..3) |i| {
                if (@abs(g.num(sample[2 - i]) - 255 * ink[i]) > 7) break;
            } else {
                total += 1;
            }
        };
    return total;
}
test "DAG Canvas pan, zoom, node drag, Bezier edges & human gate" {
    const t = try Tester.init(a, 1160, 720, true);
    defer t.deinit();
    var host = Host{ .state = try studio.StudioState.init(a) };
    defer host.state.deinit();
    const d = &host.state.dag;
    try d.load(a, .{ .id = "delivery", .name = "Release workflow", .nodes = &.{
        .{ .id = "plan", .kind = "agent", .title = "Plan changes", .runner = "codex", .model = "planner", .x = 0, .y = 0 },
        .{ .id = "build", .kind = "shell", .title = "Build", .x = 390, .y = 172 },
        .{ .id = "judge", .kind = "judge", .title = "Evaluate", .x = 0, .y = 360 },
        .{ .id = "gate", .kind = "human_gate", .title = "Release review", .x = 390, .y = 423, .outputs = &.{ "approved", "rejected" } },
    }, .edges = &.{ .{ .from = "plan", .to = "build" }, .{ .from = "build", .to = "judge" }, .{ .from = "judge", .to = "gate" } } });
    d.runs = &.{ .{ .node_id = "plan", .status = .succeeded }, .{ .node_id = "build", .status = .active }, .{ .node_id = "judge", .status = .failed }, .{ .node_id = "gate", .status = .waiting, .output = "Review artifact" } };
    d.run_id = "run-7";
    d.run_active = true;
    try host.bind(t);
    const px = try t.readbackBGRA(a);
    defer a.free(px);
    const node = try bounds(t, studio.dag_canvas.nodeId("plan"));
    try expect(coverage(t, px, node, t.ctx.palette.accent2) > 30);
    // Sample several interior points away from the midpoint/chord and ports.
    const from = d.worldToScreen(.{ .x = 264, .y = 58 });
    const to = d.worldToScreen(.{ .x = 390, .y = 230 });
    const dx = (to.x - from.x) * 0.48;
    var edge_pixels: usize = 0;
    for ([_]f32{ 0.18, 0.30, 0.72, 0.84 }) |v| {
        const pt = g.bezier(from, .{ .x = from.x + dx, .y = from.y }, .{ .x = to.x - dx, .y = to.y }, to, v);
        const count = coverage(t, px, g.rect(pt.x - 4, pt.y - 4, 9, 9), t.ctx.palette.success);
        try expect(count > 0);
        edge_pixels += count;
    }
    try expect(t.ctx.scheduler.frameRequested());
    const anchor = g.Point{ .x = d.viewport.x + 12, .y = d.viewport.y + 12 };
    const before = d.screenToWorld(anchor);
    const old_zoom = d.zoom;
    try t.wheel(anchor.x, anchor.y, -36);
    try t.frame();
    try expect(d.zoom > old_zoom);
    try near(before.x, d.screenToWorld(anchor).x, 0.001);
    try near(before.y, d.screenToWorld(anchor).y, 0.001);
    const pan = d.pan_x;
    try t.mouseDown(anchor.x, anchor.y);
    try t.moveMouse(anchor.x + 15, anchor.y + 21);
    try t.mouseUp(anchor.x + 20, anchor.y + 25);
    try t.frame();
    try near(pan + 20, d.pan_x, 0.001);
    const pan_y = d.pan_y;
    try expect(host.state.handlePlatformEvent(t.ctx, .{ .pointer_down = .{ .button = .middle, .at = .{ .x = 22, .y = 67 } } }));
    try expect(host.state.handlePlatformEvent(t.ctx, .{ .pointer_move = .{ .x = 30, .y = 72 } }));
    try expect(host.state.handlePlatformEvent(t.ctx, .{ .pointer_up = .{ .button = .middle, .at = .{ .x = 32, .y = 74 } } }));
    try near(pan_y + 7, d.pan_y, 0.001);
    try t.frame();
    const pt = center(try bounds(t, studio.dag_canvas.nodeId("build")));
    const start = d.nodes.items[1];
    try t.mouseDown(pt.x, pt.y);
    try t.moveMouse(pt.x + 24 * d.zoom, pt.y - 13 * d.zoom);
    try t.mouseUp(pt.x + 24 * d.zoom, pt.y - 13 * d.zoom);
    try t.frame();
    try near(start.x + 24, d.nodes.items[1].x, 0.001);
    try near(start.y - 13, d.nodes.items[1].y, 0.001);
    try click(t, g.id("dag.save"));
    try near(start.x + 24, host.last.?.dag_save_workflow.nodes.?[1].x, 0.001);
    try click(t, studio.dag_canvas.nodeId("gate"));
    try click(t, g.id("dag.approve"));
    const gate = host.last.?.dag_resolve_gate;
    try std.testing.expectEqualStrings("run-7", gate.target.run_id);
    try std.testing.expectEqualStrings("gate", gate.target.node_id);
    try std.testing.expectEqualStrings("approved", gate.port);
    try click(t, g.id("dag.revise"));
    try std.testing.expectEqualStrings("rejected", host.last.?.dag_resolve_gate.port);
    try click(t, g.id("dag.run"));
    try std.testing.expectEqualStrings("run-7", host.last.?.dag_cancel_run);
    d.run_active = false;
    try t.frame();
    try click(t, g.id("dag.run"));
    try std.testing.expectEqualStrings("delivery", host.last.?.dag_start_run.id);
    try click(t, g.id("dag.terminal"));
    try std.testing.expectEqualStrings("gate", host.last.?.dag_open_node_terminal.node_id);
    try click(t, g.id("dag.launch"));
    try std.testing.expectEqualStrings("gate", host.last.?.dag_launch_node.id);
    d.zoomAt(anchor, 5);
    try eq(@as(f32, 2), d.zoom);
    d.zoomAt(anchor, 0.01);
    try eq(@as(f32, 0.35), d.zoom);
    try click(t, g.id("dag.fit"));
    host.modal = true;
    try t.frame();
    try t.advance(16);
    try expect(!t.ctx.scheduler.frameRequested() and !t.frameRequested());
    try t.keyDown(.escape, .{});
    try t.frame();
    try expect(t.ctx.scheduler.frameRequested());
    std.debug.print("DAG curved-edge samples: {d} status-colored pixels\n", .{edge_pixels});
}

test "Kanban Board quick add, column moves, filtering and launch actions" {
    const t = try Tester.init(a, 1120, 610, true);
    defer t.deinit();
    var h = Host{ .state = try studio.StudioState.init(a) };
    defer h.state.deinit();
    h.state.mode = .kanban_board;
    const b = &h.state.board;
    try b.load(a, .{ .project_id = "desktop", .items = &.{.{ .id = "existing", .title = "Review metrics", .assigned_agent = "claude", .column = "review", .issue_number = 92, .labels = &.{"High"} }} });
    try h.bind(t);
    try click(t, g.id("board.new"));
    try click(t, g.id("board.draft"));
    try t.textInput("Ship the inspector");
    try t.keyDown(.enter, .{});
    try t.frame();
    const card = h.last.?.board_create_card;
    try std.testing.expectEqualStrings("Ship the inspector", card.title);
    try std.testing.expectEqualStrings("desktop", card.project_id);
    const key = studio.kanban_board.cardId(card.id);
    try eq(studio.kanban_board.Column.backlog, b.cards.items[1].column());
    try click(t, g.w.childId(key, 4));
    try eq(studio.kanban_board.Column.in_progress, h.last.?.board_move_card.column);
    try t.frame();
    const cr = try bounds(t, key);
    const drop = center(b.bounds[3]);
    try t.mouseDown(cr.x + 21, cr.y + 17);
    try t.moveMouse(drop.x, drop.y);
    try t.mouseUp(drop.x, drop.y);
    try t.frame();
    try eq(studio.kanban_board.Column.done, b.cards.items[1].column());
    try eq(studio.kanban_board.Column.done, h.last.?.board_move_card.column);
    try click(t, g.w.childId(key, 1));
    try std.testing.expectEqualStrings(card.id, h.last.?.board_launch_dag);
    try click(t, g.w.childId(key, 2));
    try std.testing.expectEqualStrings(card.id, h.last.?.board_launch_tern);
    try click(t, g.id("board.sync"));
    try expect(h.last.? == .board_sync_github);
    const px = try t.readbackBGRA(a);
    defer a.free(px);
    const covered = coverage(t, px, try bounds(t, key), t.ctx.palette.panel_opaque);
    try expect(covered > 500);
    try click(t, g.id("board.filter"));
    try t.textInput("SHIP");
    try t.frame();
    try std.testing.expectError(error.MissingVisibleControl, bounds(t, studio.kanban_board.cardId("existing")));
    _ = try bounds(t, key);
    try click(t, g.w.childId(key, 3));
    try eq(studio.kanban_board.Column.review, h.last.?.board_move_card.column);
    try t.frame();
    try click(t, g.w.childId(key, 0));
    try expect(h.last.? == .board_delete_card);
    try eq(@as(usize, 1), b.cards.items.len);

    try b.filter.setText("");
    const ids = [_][]const u8{ "one", "two", "three", "four", "five" };
    var items: [ids.len]app.protocol.BoardItem = undefined;
    for (ids, &items) |id, *it| it.* = .{ .id = id, .title = id, .column = "backlog" };
    try b.load(a, .{ .items = &items });
    try t.frame();
    const first = studio.kanban_board.cardId(ids[0]);
    const last = studio.kanban_board.cardId(ids[4]);
    const first_at = center(try bounds(t, first));
    try std.testing.expectError(error.MissingVisibleControl, bounds(t, last));
    try t.wheel(first_at.x, first_at.y, 640);
    try t.frame();
    _ = try bounds(t, last);
    try std.testing.expectError(error.MissingVisibleControl, bounds(t, first));
    try expect(b.scroll[0] > 0);
    try eq(@as(f32, 0), b.scroll[1]);
    std.debug.print("Kanban moved card: {d} surface pixels\n", .{covered});
}

test "Tern DAG parent links, focus, capture and relaunch" {
    const t = try Tester.init(a, 1060, 620, true);
    defer t.deinit();
    var h = Host{ .state = try studio.StudioState.init(a) };
    defer h.state.deinit();
    h.state.mode = .tern_dag;
    h.state.tern.panes = &.{ .{ .id = "review", .parent_id = "lead", .runtime = "claude", .status = .idle, .capture = "Checking changes\nReady" }, .{ .id = "lead", .title = "Coordinator", .status = .running }, .{ .id = "test", .parent_id = "lead", .status = .exited } };
    try h.bind(t);
    const key = studio.tern_dag.paneId("review");
    const parent = try bounds(t, g.w.childId(studio.tern_dag.paneId("lead"), 0));
    const child = try bounds(t, g.w.childId(key, 0));
    const px = try t.readbackBGRA(a);
    defer a.free(px);
    const edge = coverage(t, px, g.rect(parent.x + 222, parent.y - 55, 68, 36), t.ctx.palette.success);
    try expect(edge > 20 and child.x > parent.x);
    try click(t, g.w.childId(key, 0));
    try std.testing.expectEqualStrings("review", h.last.?.tern_focus);
    try click(t, g.w.childId(key, 2));
    try std.testing.expectEqualStrings("review", h.last.?.tern_relaunch);
    try click(t, g.w.childId(key, 1));
    try std.testing.expectEqualStrings("review", h.captured.?);
    try t.frame();
    try expect(h.state.tern.preview == key);
    try click(t, g.id("tern.spawn"));
    try std.testing.expectEqualStrings("review", h.last.?.tern_spawn.parent_id.?);
    try click(t, g.w.childId(key, 3));
    try std.testing.expectEqualStrings("review", h.last.?.tern_close);
    std.debug.print("Tern parent-child link: {d} status-colored pixels\n", .{edge});
}
test "HUD Dashboard live quotas, chart hover and strict 0 FPS modal occlusion" {
    const t = try Tester.init(a, 1100, 760, true);
    defer t.deinit();
    var h = Host{ .state = try studio.StudioState.init(a) };
    defer h.state.deinit();
    h.state.mode = .hud_dashboard;
    const hud = &h.state.hud;
    hud.daemon = .{ .ActiveRuns = 3, .ActiveDAGRuns = 2, .ActiveTerminals = 4 };
    hud.usage = .{ .total_tokens = 1_184_000, .daily = &.{
        .{ .date = "2026-11-29", .total_tokens = 510 },  .{ .date = "2026-11-30", .total_tokens = 920 },
        .{ .date = "2026-12-01", .total_tokens = 700 },  .{ .date = "2026-12-02", .total_tokens = 480 },
        .{ .date = "2026-12-07", .total_tokens = 1200 },
    } };
    hud.estimated_usd = 3.42;
    hud.setClock(1_700_000_000, 0);
    var providers: [6]studio.hud_dashboard.Provider = undefined;
    @memcpy(&providers, hud.providers);
    for (&providers, 0..) |*provider, i| provider.bucket = .{ .label = "Weekly (%)", .used_percent = @floatFromInt(20 + 12 * i), .resets_at = 1_700_003_600 };
    hud.providers = &providers;
    hud.health = &.{ .{ .runtime = "Codex", .available = true, .latency_ms = 87 }, .{ .runtime = "Gemini", .available = false } };
    try h.bind(t);
    try expect(t.frameRequested());
    const px = try t.readbackBGRA(a);
    defer a.free(px);
    const bars = coverage(t, px, hud.chart, g.theme.mix(t.ctx.palette.panel_opaque, t.ctx.palette.accent, 0.60));
    const spark = coverage(t, px, hud.chart, t.ctx.palette.warning);
    try expect(bars > 600 and spark > 40);
    const meter = try bounds(t, g.itemId(g.id("hud.provider"), "codex"));
    const fill = coverage(t, px, g.rect(20, meter.y + 45, meter.x - 22, 22), t.ctx.palette.success);
    try expect(fill > 40);
    try t.moveMouse(hud.chart.x + hud.chart.w / 2, hud.chart.y + 10);
    try t.frame();
    try eq(@as(?usize, 2), hud.hovered_bucket);
    try click(t, g.w.childId(g.id("hud.period"), 1));
    try eq(studio.hud_dashboard.Period.weekly, hud.period);
    const weekly = try studio.hud_dashboard.buckets(a, hud.usage.daily.?, .weekly);
    defer a.free(weekly);
    try eq(@as(usize, 3), weekly.len);
    try eq(@as(i64, 2100), weekly[1].tokens);
    try click(t, g.w.childId(g.id("hud.period"), 2));
    const monthly = try studio.hud_dashboard.buckets(a, hud.usage.daily.?, .monthly);
    defer a.free(monthly);
    try eq(@as(usize, 2), monthly.len);
    try eq(@as(i64, 2380), monthly[1].tokens);
    try click(t, g.itemId(g.id("hud.provider"), "codex"));
    try eq(@as(u8, 1), h.last.?.hud_open_settings_tab);
    try click(t, g.itemId(g.id("hud.provider"), "custom"));
    try eq(@as(u8, 10), h.last.?.hud_open_settings_tab);
    try click(t, g.id("hud.settings"));
    try eq(@as(u8, 4), h.last.?.hud_open_settings_tab);
    try click(t, g.id("hud.refresh"));
    try expect(h.last.? == .hud_refresh_quotas);
    try t.advance(90);
    try expect(t.ctx.scheduler.frameRequested() and t.lastStats().draw_calls > 0);
    h.modal = true;
    try t.frame();
    for (0..5) |_| {
        if (t.frameRequested()) try t.advance(16);
    }
    try expect(t.ctx.scheduler.isPaused(.workbench));
    const baseline = t.ctx.cache.submissions;
    const phase = t.ctx.workbench_time;
    var scheduled: usize = 0;
    for (0..120) |_| {
        _ = t.clock.advance(@as(f64, 1) / 60);
        if (t.frameRequested()) {
            try t.frame();
            scheduled += 1;
        }
    }
    try eq(@as(f64, 0.0), @as(f64, @floatFromInt(scheduled)) / 2);
    try eq(baseline, t.ctx.cache.submissions);
    try t.frame();
    try eq(ui.scene.Mode.unchanged, t.mode);
    try eq(@as(u32, 0), t.lastStats().draw_calls);
    try eq(phase, t.ctx.workbench_time);
    try t.keyDown(.escape, .{});
    try t.frame();
    try expect(!h.modal and t.frameRequested());
    try t.advance(75);
    try expect(t.ctx.workbench_time > phase and t.lastStats().draw_calls > 0);
    std.debug.print("HUD: {d} meter / {d} bar / {d} sparkline pixels; 0.0 FPS over 120 occluded ticks; resumed {d} draws\n", .{ fill, bars, spark, t.lastStats().draw_calls });
}
