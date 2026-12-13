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
    goal_received: bool = false,
    launch_prompt: [96]u8 = undefined,
    launch: ?studio.tern_dag.LaunchRequest = null,
    fn launchFlow(ptr: ?*anyopaque, wf: app.protocol.DagWorkflow, agent: []const u8, goal: []const u8) void {
        const h: *Host = @ptrCast(@alignCast(ptr.?));
        h.goal_received = std.mem.eql(u8, wf.id, "ship") and std.mem.eql(u8, agent, "codex") and std.mem.eql(u8, goal, "Run checks");
    }
    fn launchPane(ptr: ?*anyopaque, request: studio.tern_dag.LaunchRequest) void {
        const h: *Host = @ptrCast(@alignCast(ptr.?));
        h.launch = request;
        @memcpy(h.launch_prompt[0..request.initial_prompt.len], request.initial_prompt);
        h.launch.?.initial_prompt = h.launch_prompt[0..request.initial_prompt.len];
    }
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
    host.state.tern.host_connected = true;
    d.run_id = "run-7";
    d.run_active = true;
    try host.bind(t);
    const px = try t.readbackBGRA(a);
    defer a.free(px);
    const node = try bounds(t, studio.dag_canvas.nodeId("plan"));
    try expect(coverage(t, px, node, t.ctx.palette.accent2) > 30);
    // Sample several interior points away from the midpoint/chord and ports.
    const from = d.worldToScreen(.{ .x = 264, .y = 91 });
    const to = d.worldToScreen(.{ .x = 390, .y = 228 });
    const dx = (to.x - from.x) * 0.48;
    var edge_pixels: usize = 0;
    for ([_]f32{ 0.18, 0.30, 0.72, 0.84 }) |v| {
        const pt = g.bezier(from, .{ .x = from.x + dx, .y = from.y }, .{ .x = to.x - dx, .y = to.y }, to, v);
        const count = coverage(t, px, g.rect(pt.x - 4, pt.y - 4, 9, 9), t.ctx.palette.success);
        try expect(count > 0);
        edge_pixels += count;
    }
    try expect(t.frameRequested());
    try eq(@as(f64, 0), t.ctx.next_wake_at);
    host.state.tern.host_connected = false;
    try t.frame();
    try expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
    host.state.tern.host_connected = true;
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
    const mx: i32 = @intFromFloat(anchor.x * t.scale);
    const my: i32 = @intFromFloat(anchor.y * t.scale);
    try expect(host.state.handlePlatformEvent(t.ctx, .{ .pointer_down = .{ .button = .middle, .at = .{ .x = mx, .y = my } } }));
    try expect(host.state.handlePlatformEvent(t.ctx, .{ .pointer_move = .{ .x = mx + 8, .y = my + 5 } }));
    try expect(host.state.handlePlatformEvent(t.ctx, .{ .pointer_up = .{ .button = .middle, .at = .{ .x = mx + 10, .y = my + 7 } } }));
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
    const gate_card = try bounds(t, studio.dag_canvas.nodeId("gate"));
    const gate_point = g.Point{ .x = gate_card.x + 20, .y = gate_card.y + 12 };
    try eq(@as(?u64, studio.dag_canvas.nodeId("gate")), t.hitIdAt(gate_point.x, gate_point.y));
    try t.click(gate_point.x, gate_point.y);
    try t.frame();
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
    try eq(@as(f32, 1.85), d.zoom);
    d.zoomAt(anchor, 0.01);
    try eq(@as(f32, 0.38), d.zoom);
    try click(t, g.id("dag.fit"));
    host.modal = true;
    try t.frame();
    try t.advance(260);
    try t.advance(16);
    try expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
    try t.keyDown(.escape, .{});
    try t.frame();
    try expect(t.frameRequested());
    try t.moveMouse(anchor.x, anchor.y);
    d.runs = &.{.{ .node_id = "gate", .status = .waiting }};
    try t.advance(400);
    try t.frame();
    try expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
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
    try click(t, g.w.childId(key, 2));
    try std.testing.expectEqualStrings(card.id, h.last.?.board_launch_tern);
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
    try std.testing.expectError(error.MissingVisibleControl, bounds(t, g.w.childId(key, 2)));
    try click(t, g.id("board.sync"));
    try expect(h.last.? == .board_sync_github);
    try t.advance(300);
    for (0..18) |_| try t.advance(16);
    const settled_px = try t.readbackBGRA(a);
    defer a.free(settled_px);
    const fill = t.ctx.palette.surface_raised;
    const col_bg = g.theme.mix(t.ctx.palette.canvas, t.ctx.palette.surface, if (t.ctx.palette.dark) 0.56 else 0.62);
    const covered = coverage(t, settled_px, try bounds(t, key), g.theme.mix(col_bg, fill, fill[3]));
    try expect(covered > 500);
    try click(t, g.id("board.filter"));
    try t.textInput("SHIP");
    try t.frame();
    try std.testing.expectError(error.MissingVisibleControl, bounds(t, studio.kanban_board.cardId("existing")));
    _ = try bounds(t, key);
    try click(t, key);
    try t.frame();
    try click(t, g.w.childId(g.id("board.insp.col"), 2));
    try eq(studio.kanban_board.Column.review, h.last.?.board_move_card.column);
    try t.frame();
    try click(t, g.w.childId(key, 0));
    try expect(h.last.? == .board_delete_card);
    try t.advance(151);
    try eq(@as(usize, 1), b.cards.items.len);

    try b.filter.setText("");
    const ids = [_][]const u8{ "one", "two", "three", "four", "five", "six", "seven", "eight" };
    var items: [ids.len]app.protocol.BoardItem = undefined;
    for (ids, &items) |id, *it| it.* = .{ .id = id, .title = id, .column = "backlog" };
    try b.load(a, .{ .items = &items });
    try t.frame();
    const first = studio.kanban_board.cardId(ids[0]);
    const last = studio.kanban_board.cardId(ids[ids.len - 1]);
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

test "Tern portal viewport, selection, capture and terminal controls" {
    const t = try Tester.init(a, 1060, 620, true);
    defer t.deinit();
    var h = Host{ .state = try studio.StudioState.init(a) };
    defer h.state.deinit();
    h.state.mode = .tern_dag;
    h.state.tern.panes = &.{ .{ .id = "review", .parent_id = "lead", .runtime = "claude", .status = .idle, .capture = "Checking changes\nReady" }, .{ .id = "lead", .title = "Coordinator", .status = .running }, .{ .id = "test", .parent_id = "lead", .status = .exited } };
    try h.bind(t);
    const key = studio.tern_dag.paneId("review");
    const viewport = try bounds(t, g.id("tern.viewport"));
    try eq(@as(f32, 38), viewport.y);
    try eq(@as(f32, 1060), viewport.w);
    const px = try t.readbackBGRA(a);
    defer a.free(px);
    try expect(coverage(t, px, viewport, g.theme.hex(0x0F111A)) > 100000);
    try click(t, g.id("tern.capture"));
    try std.testing.expectEqualStrings("review", h.captured.?);
    try expect(h.state.tern.preview == key);
    try click(t, g.id("tern.tools"));
    try click(t, g.id("tern.bar.focus"));
    try std.testing.expectEqualStrings("review", h.last.?.tern_focus);
    h.state.tern.focused = key;
    try click(t, g.id("tern.bar.relaunch"));
    try std.testing.expectEqualStrings("review", h.last.?.tern_relaunch);
    try click(t, g.id("tern.spawn"));
    try std.testing.expectEqualStrings("review", h.last.?.tern_spawn.parent_id.?);
    try click(t, g.id("tern.bar.close"));
    try std.testing.expectEqualStrings("review", h.last.?.tern_close);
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
    try near(@as(f64, 0.045), t.ctx.next_wake_at - t.ctx.now, 0.00001);
    try t.advance(800);
    try expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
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
    try t.advance(600);
    try expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
    h.modal = true;
    try t.frame();
    for (0..20) |_| {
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
    try expect(!h.modal);
    try t.advance(75);
    try expect(t.ctx.workbench_time >= phase);
    try eq(@as(f64, 0), t.ctx.next_wake_at);
    std.debug.print("HUD: {d} meter / {d} bar / {d} sparkline pixels; 0.0 FPS over 120 occluded ticks; resumed {d} draws\n", .{ fill, bars, spark, t.lastStats().draw_calls });
}

test "DAG auto-layout, obstacle-avoiding Manhattan routing, port wiring & authoring" {
    const t = try Tester.init(a, 1160, 720, true);
    defer t.deinit();
    var host = Host{ .state = try studio.StudioState.init(a) };
    defer host.state.deinit();
    const d = &host.state.dag;

    // 1. Auto-layout on overlapping diamond graph
    try d.load(a, .{
        .id = "diamond",
        .name = "Diamond Flow",
        .nodes = &.{
            .{ .id = "start", .kind = "agent", .title = "Start", .x = 0, .y = 0 },
            .{ .id = "left", .kind = "shell", .title = "Left", .x = 0, .y = 0 },
            .{ .id = "right", .kind = "judge", .title = "Right", .x = 0, .y = 0 },
            .{ .id = "end", .kind = "human_gate", .title = "End", .x = 0, .y = 0 },
        },
        .edges = &.{
            .{ .from = "start", .to = "left" },
            .{ .from = "start", .to = "right" },
            .{ .from = "left", .to = "end" },
            .{ .from = "right", .to = "end" },
        },
    });
    try d.autoLayout(a);
    try expect(d.nodes.items[0].x < d.nodes.items[1].x);
    try expect(d.nodes.items[1].x == d.nodes.items[2].x);
    try expect(d.nodes.items[1].x < d.nodes.items[3].x);
    try expect(@abs(d.nodes.items[1].y - d.nodes.items[2].y) >= studio.dag_canvas.nodeHeight(d.nodes.items[1]));

    // 2. Obstacle-avoiding Manhattan routing around an intermediate node
    const obs_nodes = [_]app.protocol.DAGNode{
        .{ .id = "a", .x = 0, .y = 100 },
        .{ .id = "blocker", .x = 340, .y = 80 },
        .{ .id = "c", .x = 700, .y = 100 },
    };
    const pts = try studio.dag_canvas.routeEdgeManhattan(a, &obs_nodes, 0, 2, "next", false);
    defer a.free(pts);
    try expect(pts.len >= 4);
    const blocker_rect = g.rect(340, 80, 264, studio.dag_canvas.nodeHeight(obs_nodes[1]));
    for (1..pts.len) |i| {
        const p0 = pts[i - 1];
        const p1 = pts[i];
        const min_x = @min(p0.x, p1.x);
        const max_x = @max(p0.x, p1.x);
        const min_y = @min(p0.y, p1.y);
        const max_y = @max(p0.y, p1.y);
        // Verify segment does not pass through blocker interior
        const hits = max_x > blocker_rect.x and min_x < blocker_rect.right() and max_y > blocker_rect.y and min_y < blocker_rect.bottom();
        try expect(!hits);
    }

    // 3. Interactive port wiring on live canvas + Add/Duplicate/Delete + Validate
    try d.load(a, .{
        .id = "wire",
        .name = "Wire Flow",
        .nodes = &.{
            .{ .id = "a", .kind = "agent", .title = "Source", .x = 40, .y = 120 },
            .{ .id = "b", .kind = "shell", .title = "Target", .x = 420, .y = 120 },
        },
        .edges = &.{},
    });
    d.orthogonal_edges = true;
    d.workflows = &.{ .{ .id = "wire", .name = "Wire Flow" }, .{ .id = "other", .name = "Other Flow" } };
    d.run_history = &.{.{ .id = "run-99", .state = "completed", .summary = "All passed" }};
    try host.bind(t);
    const out_pt = center(try bounds(t, studio.dag_canvas.outPortId("a", 0)));
    const in_pt = center(try bounds(t, studio.dag_canvas.inPortId("b")));
    try t.mouseDown(out_pt.x, out_pt.y);
    try t.moveMouse(in_pt.x, in_pt.y);
    try t.mouseUp(in_pt.x, in_pt.y);
    try t.frame();
    try eq(@as(usize, 1), d.edges.items.len);
    try std.testing.expectEqualStrings("a", d.edges.items[0].from);
    try std.testing.expectEqualStrings("b", d.edges.items[0].to);

    var val = try d.validate(a);
    defer val.deinit(a);
    try expect(val.ok);

    // Duplicate & delete node
    d.selected = studio.dag_canvas.nodeId("a");
    d.selected_edge = null;
    try expect(try d.duplicateSelectedNode(a));
    try eq(@as(usize, 3), d.nodes.items.len);
    try expect(d.deleteSelected());
    try eq(@as(usize, 2), d.nodes.items.len);
}

test "Kanban Handoff pipeline, GitHub Issues import, AI Generate & Card Inspector" {
    const t = try Tester.init(a, 1140, 660, true);
    defer t.deinit();
    var h = Host{ .state = try studio.StudioState.init(a) };
    defer h.state.deinit();
    h.state.mode = .kanban_board;
    const b = &h.state.board;
    try b.load(a, .{
        .project_id = "kephal",
        .items = &.{.{ .id = "c1", .title = "Implement DAG", .column = "backlog", .assigned_agent = "codex" }},
        .issues = &.{.{ .number = 404, .title = "Fix Safari shadow", .state = "OPEN", .body = "Shadow clips on retina", .labels = &.{"bug"} }},
    });
    b.tasks = &.{.{
        .ID = "t-77",
        .Title = "Handoff parser tests",
        .State = "ready",
        .Attempt = 2,
        .Contract = "Add UTF-8 fuzz coverage",
        .Check = "zig build test",
        .WorkerThreadID = "th-worker",
        .ReviewID = "rev-77",
    }};
    b.reviews = &.{.{
        .ID = "rev-77",
        .TaskID = "t-77",
        .Verdict = .{
            .decision = "approve",
            .findings = &.{.{ .file = "src/parser.zig", .line = 128, .issue = "Handle empty buffer" }},
        },
    }};
    try eq(@as(i32, 0), studio.kanban_board.taskPipelineStage("queued"));
    try eq(@as(i32, 1), studio.kanban_board.taskPipelineStage("implementing"));
    try eq(@as(i32, 2), studio.kanban_board.taskPipelineStage("verifying"));
    try eq(@as(i32, 3), studio.kanban_board.taskPipelineStage("reviewing"));
    try eq(@as(i32, 4), studio.kanban_board.taskPipelineStage("ready"));
    try eq(@as(i32, 5), studio.kanban_board.taskPipelineStage("accepted"));

    try h.bind(t);
    // AI Generate Breakdown
    try click(t, g.id("board.ai"));
    try click(t, g.id("board.ai.prompt"));
    try t.textInput("Build auth flow");
    try t.frame();
    try click(t, g.id("board.ai.submit"));
    try std.testing.expectEqualStrings("Build auth flow", h.last.?.board_generate.prompt);

    // Switch to GitHub Issues tab & Import to Backlog
    try click(t, g.w.childId(g.id("board.tabs"), 1));
    try eq(studio.kanban_board.BoardTab.issues, b.tab);
    try click(t, g.w.childId(g.id("board.issue.import"), 0));
    try eq(@as(i64, 404), h.last.?.board_import_issue.number);

    // Switch to Handoffs & Reviews tab -> jump to finding + Accept + Request Revision
    try std.testing.expectError(error.MissingVisibleControl, bounds(t, g.w.childId(g.id("board.tabs"), 2)));
    b.tab = .handoffs;
    try t.frame();
    try t.advance(300);
    try eq(@as(f64, 0), t.ctx.next_wake_at);
    const saved_tasks = b.tasks;
    var task = saved_tasks[0];
    b.tasks = (&task)[0..1];
    h.state.tern.host_connected = true;
    for ([_][]const u8{ "implementing", "verifying", "reviewing" }) |state| {
        task.State = state;
        try t.frame();
        try expect(t.frameRequested() and t.ctx.next_wake_at == 0);
    }
    h.state.tern.host_connected = false;
    try t.frame();
    try expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
    h.state.tern.host_connected = true;
    for ([_][]const u8{ "queued", "ready", "human_wait", "needs_reconcile" }) |state| {
        task.State = state;
        try t.frame();
        try expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
    }
    b.tasks = saved_tasks;
    try t.frame();
    try eq(studio.kanban_board.BoardTab.handoffs, b.tab);
    try click(t, g.w.childId(g.itemId(g.id("board.finding"), "t-77"), 0));
    try std.testing.expectEqualStrings("src/parser.zig", h.last.?.handoff_open_finding.file);
    try eq(@as(i64, 128), h.last.?.handoff_open_finding.line);
    try click(t, g.w.childId(g.id("board.ho.accept"), 0));
    try std.testing.expectEqualStrings("t-77", h.last.?.handoff_accept);
    try click(t, g.w.childId(g.id("board.ho.revise"), 0));
    try std.testing.expectEqualStrings("t-77", h.last.?.handoff_request_revision);
}

test "Tern quick send, custom launch args, DAG badge & HUD Remaining% + ZH i18n" {
    const t = try Tester.init(a, 1120, 760, true);
    defer t.deinit();
    var h = Host{ .state = try studio.StudioState.init(a) };
    defer h.state.deinit();

    // 1. Tern launch composer, quick actions & DAG badge
    h.state.mode = .tern_dag;
    h.state.language = .zh_CN;
    h.state.tern.host_name = "Ghostty";
    h.state.tern.host_connected = true;
    h.state.tern.active_dag_run_id = "dag-run-42";
    h.state.tern.panes = &.{.{ .id = "p-main", .title = "Lead", .runtime = "claude", .status = .running }};
    try h.bind(t);
    h.state.tern.on_launch = Host.launchPane;
    h.state.tern.focused = studio.tern_dag.paneId("p-main");
    try t.frame();
    try click(t, g.id("tern.tools"));
    try click(t, g.id("tern.launch.runtime"));
    try click(t, g.w.childId(g.id("tern.launch.runtime"), 1));
    try click(t, g.id("tern.launch.prompt"));
    try t.textInput("  Build the project.  ");
    try t.frame();
    try click(t, g.id("tern.launch.args"));
    try t.textInput("--model test");
    try t.frame();
    try click(t, g.id("tern.bar.launch"));
    const launch = h.launch.?;
    try std.testing.expectEqualStrings("codex", launch.agent_kind);
    try std.testing.expectEqualStrings("Build the project.", launch.initial_prompt);
    try std.testing.expectEqualStrings("--model test", launch.extra_args);
    try std.testing.expectEqualStrings("p-main", launch.parent_id.?);
    try std.testing.expectEqualStrings("", h.state.tern.initial_prompt.text());
    h.state.tern.on_launch = null;
    try t.frame();
    try click(t, g.id("tern.bar.launch"));
    try std.testing.expectEqualStrings("--model test", h.last.?.tern_launch.extra_args);
    try click(t, g.id("tern.send.approve"));
    try std.testing.expectEqualStrings("text", h.last.?.tern_send.kind);
    try std.testing.expectEqualStrings("y\n", h.last.?.tern_send.value);
    try click(t, g.id("tern.send.ctrlc"));
    try std.testing.expectEqualStrings("keys", h.last.?.tern_send.kind);
    try std.testing.expectEqualStrings("ctrl+c", h.last.?.tern_send.value);
    try click(t, g.id("tern.split.h"));
    try eq(false, h.last.?.tern_split.vertical);
    try click(t, g.id("tern.dag.badge"));
    try std.testing.expectEqualStrings("dag-run-42", h.last.?.tern_open_dag);
    try eq(studio.StudioMode.dag_canvas, h.state.mode);

    // 2. HUD Remaining % across ALL buckets, cache hit ratio & full ZH telemetry
    try near(@as(f64, 80.0), studio.hud_dashboard.remainingPercent(20.0), 0.001);
    try near(@as(f64, 5.0), studio.hud_dashboard.remainingPercent(95.0), 0.001);
    try near(@as(f64, 0.0), studio.hud_dashboard.remainingPercent(120.0), 0.001);
    const ratio = studio.hud_dashboard.cacheHitRatio(.{ .input_tokens = 250, .cache_read_tokens = 750 }).?;
    try near(@as(f64, 75.0), ratio, 0.001);
    try near(@as(f64, 100.0 / 3.0), studio.hud_dashboard.cacheHitRatio(.{ .input_tokens = 100, .cache_read_tokens = 100, .cache_write_tokens = 100 }).?, 0.001);
    try expect(studio.hud_dashboard.cacheHitRatio(.{ .input_tokens = 100, .cache_write_tokens = 100 }) == null);

    h.state.mode = .hud_dashboard;
    h.state.language = .zh_CN;
    const hud = &h.state.hud;
    hud.setClock(1_700_000_000, 0);
    hud.usage = .{
        .total_tokens = 2_450_000,
        .input_tokens = 500_000,
        .output_tokens = 250_000,
        .cache_read_tokens = 1_700_000,
        .completed_runs = 18,
        .failed_runs = 1,
        .avg_tok_per_sec = 84.5,
        .total_duration_ms = 54_000,
        .hourly_turns = &.{ 0, 0, 1, 0, 0, 2, 4, 8, 12, 15, 9, 6, 3, 7, 11, 14, 10, 8, 5, 4, 2, 1, 0, 0 },
        .by_model = &.{.{ .runtime = "claude", .model = "claude-sonnet-4-5", .turns = 12, .total_tokens = 1_500_000, .avg_tok_per_sec = 92.0 }},
        .by_project = &.{.{ .project_id = "Kephal", .threads = 4, .turns = 18, .total_tokens = 2_450_000 }},
        .daily = &.{ .{ .date = "2026-12-01", .total_tokens = 800_000 }, .{ .date = "2026-12-02", .total_tokens = 1_650_000 } },
    };
    hud.active_runs = &.{.{ .ID = "run-live", .Kind = "turn", .State = "running", .Detail = "Verifying parity" }};
    const multi_buckets = [_]app.protocol.QuotaBucket{
        .{ .label = "5h Window", .used_percent = 30, .resets_at = 1_700_007_200 },
        .{ .label = "7d Weekly", .used_percent = 65, .resets_at = 1_700_259_200 },
    };
    hud.providers = &.{
        .{ .id = "claude", .name = "Claude", .buckets = &multi_buckets },
        .{ .id = "codex", .name = "Codex", .bucket = .{ .label = "Weekly", .used_percent = 15, .resets_at = 1_700_086_400 } },
    };
    try t.frame();
    try expect(t.lastStats().draw_calls > 0);
}

test "Kanban manual fields, source and runtime filters, workflow and issue search" {
    const t = try Tester.init(a, 1120, 680, true);
    defer t.deinit();
    var h = Host{ .state = try studio.StudioState.init(a) };
    defer h.state.deinit();
    h.state.mode = .kanban_board;
    const board = &h.state.board;
    try board.load(a, .{ .items = &.{.{ .id = "issue", .title = "Existing", .issue_number = 532, .source = "github" }} });
    try h.bind(t);
    try click(t, g.id("board.new"));
    try click(t, g.id("board.draft"));
    try t.textInput("Release");
    try t.frame();
    try click(t, g.id("board.draft.desc"));
    try t.textInput("  Ship this week.  ");
    try t.frame();
    try click(t, g.id("board.draft.agent"));
    try click(t, g.w.childId(g.id("board.draft.agent"), 1));
    try click(t, g.id("board.draft.workflow"));
    try t.keyDown(.a, .{ .ctrl = true });
    try t.textInput("ReleaseSteps");
    try t.frame();
    try click(t, g.w.childId(g.id("board.draft.column"), 2));
    try click(t, g.id("board.add"));
    const card = h.last.?.board_create_card;
    try std.testing.expectEqualStrings("Release", card.title);
    try std.testing.expectEqualStrings("Ship this week.", card.description);
    try std.testing.expectEqualStrings("codex", card.assigned_agent);
    try std.testing.expectEqualStrings("ReleaseSteps", card.workflow);
    try std.testing.expectEqualStrings("review", card.column);
    const manual = studio.kanban_board.cardId(card.id);
    const issue = studio.kanban_board.cardId("issue");
    try t.frame();
    try click(t, g.w.childId(g.id("board.agent.filter"), 2));
    try t.frame();
    _ = try bounds(t, manual);
    try std.testing.expectError(error.MissingVisibleControl, bounds(t, issue));
    try click(t, g.id("board.source.filter"));
    try click(t, g.w.childId(g.id("board.source.filter"), 1));
    try t.frame();
    try std.testing.expectError(error.MissingVisibleControl, bounds(t, manual));
    try click(t, g.w.childId(g.id("board.agent.filter"), 0));
    try board.filter.setText("#532");
    try t.frame();
    _ = try bounds(t, issue);
    try click(t, g.id("board.source.filter"));
    try click(t, g.w.childId(g.id("board.source.filter"), 0));
    try board.filter.setText("sTePs");
    try t.frame();
    _ = try bounds(t, manual);
    try std.testing.expectError(error.MissingVisibleControl, bounds(t, issue));
}

test "four-provider quota cockpit uses two rows and settles after its last stagger" {
    const t = try Tester.init(a, 1120, 720, true);
    defer t.deinit();
    var h = Host{ .state = try studio.StudioState.init(a) };
    defer h.state.deinit();
    h.state.mode = .hud_dashboard;
    h.state.hud.providers = &.{
        .{ .id = "a", .name = "A", .settings_tab = 1, .bucket = .{ .used_percent = 50 } },
        .{ .id = "b", .name = "B", .settings_tab = 1, .bucket = .{ .used_percent = 50 } },
        .{ .id = "c", .name = "C", .settings_tab = 10, .bucket = .{ .used_percent = 50 } },
        .{ .id = "d", .name = "D", .settings_tab = 10, .bucket = .{ .used_percent = 50 } },
    };
    try h.bind(t);
    const first = try bounds(t, g.itemId(g.id("hud.provider"), "a"));
    const second = try bounds(t, g.itemId(g.id("hud.provider"), "b"));
    const third = try bounds(t, g.itemId(g.id("hud.provider"), "c"));
    const fourth = try bounds(t, g.itemId(g.id("hud.provider"), "d"));
    try eq(first.y, second.y);
    try eq(third.y, fourth.y);
    try eq(first.x, third.x);
    try expect(third.y > first.y);
    try t.advance(420);
    try expect(t.frameRequested() and t.ctx.next_wake_at == 0);
    try t.advance(136);
    try eq(@as(f64, 0), t.ctx.next_wake_at);
    try expect(!t.frameRequested());
    try click(t, g.w.childId(g.id("hud.filter"), 2));
    try t.frame();
    try std.testing.expectError(error.MissingVisibleControl, bounds(t, g.itemId(g.id("hud.provider"), "a")));
    try click(t, g.w.childId(g.id("hud.layout"), 1));
    try expect(h.state.hud.compact_quotas);
}

test "snapshot removal fades a non-interactive card and snaps under reduced motion" {
    const t = try Tester.init(a, 1050, 620, true);
    defer t.deinit();
    var h = Host{ .state = try studio.StudioState.init(a) };
    defer h.state.deinit();
    h.state.mode = .kanban_board;
    const b = &h.state.board;
    for ([_]bool{ false, true }) |reduced| {
        t.ctx.scheduler.reduce_motion = reduced;
        try b.load(a, .{ .items = &.{.{ .id = "exit", .title = "Remove me", .column = "backlog" }} });
        if (t.view == null) try h.bind(t) else try t.frame();
        try t.advance(250);
        try eq(@as(f64, 0), t.ctx.next_wake_at);
        try b.load(a, .{});
        try t.frame();
        try eq(@as(usize, @intFromBool(!reduced)), b.departing.items.len);
        try eq(!reduced, t.frameRequested());
        try std.testing.expectError(error.MissingVisibleControl, bounds(t, studio.kanban_board.cardId("exit")));
        try t.advance(109);
        try eq(@as(usize, @intFromBool(!reduced)), b.departing.items.len);
        try t.advance(2);
        try eq(@as(usize, 0), b.departing.items.len);
        try eq(@as(f64, 0), t.ctx.next_wake_at);
        try expect(!t.frameRequested());
    }
}
test "node editor opens the library, edits a manifest, and returns to template view" {
    const t = try Tester.init(a, 1120, 620, true);
    defer t.deinit();
    var h = Host{ .state = try studio.StudioState.init(a) };
    defer h.state.deinit();
    const d = &h.state.dag;
    d.node_plugins = &.{.{ .id = "shell", .name = "Shell", .category = "exec", .script_name = "run.sh", .script_body = "echo old" }};
    try h.bind(t);
    try click(t, g.w.childId(g.id("dag.editors"), 1));
    _ = try bounds(t, g.id("dag.plugin.script"));
    try std.testing.expectError(error.MissingVisibleControl, bounds(t, studio.dag_canvas.canvas_id));
    try click(t, g.w.childId(g.id("dag.plugin.mode"), 1));
    _ = try bounds(t, g.id("dag.plugin.manifest"));
    try d.plugin_json.setText("{\"id\":\"shell\",\"name\":\"Updated\",\"script_body\":\"echo new\"}");
    try click(t, g.w.childId(g.id("dag.plugin.mode"), 0));
    try std.testing.expectEqualStrings("echo new", d.plugin_script.text());
    try click(t, g.w.childId(g.id("dag.editors"), 0));
    _ = try bounds(t, studio.dag_canvas.canvas_id);
    try t.moveMouse(8, 160);
    try t.advance(200);
    try eq(@as(f64, 0), t.ctx.next_wake_at);
}

test "template launch controls wrap at 940 pixels and deliver the selected lead and goal" {
    const t = try Tester.init(a, 940, 650, true);
    defer t.deinit();
    var h = Host{ .state = try studio.StudioState.init(a) };
    defer h.state.deinit();
    const d = &h.state.dag;
    try d.load(a, .{ .id = "ship", .nodes = &.{.{ .id = "start", .kind = "shell" }} });
    d.launch_flow = Host.launchFlow;
    try h.bind(t);
    const segment = try bounds(t, g.w.childId(g.id("dag.editors"), 0));
    try eq(@as(f32, 24), segment.h);
    try eq(@as(f32, 11), (try bounds(t, g.id("dag.run"))).y);
    t.width = 939;
    try t.ctx.renderer.?.resize(t.width, t.height, t.scale);
    try t.frame();
    try eq(@as(f32, 49), (try bounds(t, g.id("dag.run"))).y);
    try click(t, g.id("dag.lead"));
    try click(t, g.w.childId(g.id("dag.lead"), 1));
    try click(t, g.id("dag.goal"));
    try t.textInput("Run checks");
    try t.frame();
    try click(t, g.id("dag.run"));
    try expect(h.goal_received);
}

test "DAG soft timeout: parse and format the minutes field, collect notices of every run" {
    const att = studio.dag_attention;
    try std.testing.expectEqual(@as(?i64, 0), att.parse(""));
    try std.testing.expectEqual(@as(?i64, 0), att.parse("  0 "));
    try std.testing.expectEqual(@as(?i64, -1), att.parse("off"));
    try std.testing.expectEqual(@as(?i64, -1), att.parse("OFF"));
    try std.testing.expectEqual(@as(?i64, -1), att.parse("-3"));
    try std.testing.expectEqual(@as(?i64, 2700), att.parse("45"));
    try std.testing.expectEqual(@as(?i64, 90), att.parse("1.5"));
    try std.testing.expectEqual(@as(?i64, null), att.parse("soon"));
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("", att.format(&buf, 0));
    try std.testing.expectEqualStrings("off", att.format(&buf, -1));
    try std.testing.expectEqualStrings("45", att.format(&buf, 2700));
    try std.testing.expectEqualStrings("1.5", att.format(&buf, 90));

    // The snapshot of the selected run wins over its list row; other rows add
    // their own notices, newest first; a run without attention adds none.
    const old = app.protocol.DAGRunAttention{ .kind = "possible_timeout", .node_id = "x", .attempt = 1 };
    const fresh = app.protocol.DAGRunAttention{ .kind = "possible_timeout", .node_id = "a", .attempt = 2 };
    const rows = [_]app.protocol.DAGRunRecord{
        .{ .id = "r3", .state = "running" },
        .{ .id = "r2", .state = "running", .attention = old },
        .{ .id = "r1", .state = "running", .attention = .{ .kind = "possible_timeout", .node_id = "b", .attempt = 1 } },
    };
    var notices: [att.max_notices]att.Notice = undefined;
    const got = att.collect(&notices, "r2", "r2", fresh, &rows);
    try eq(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("r2", got[0].run_id);
    try std.testing.expectEqualStrings("a", got[0].attention.node_id);
    try std.testing.expectEqualStrings("r1", got[1].run_id);
    try std.testing.expectEqualStrings("b", got[1].attention.node_id);
    // A confirmed snapshot (no attention) hides the stale list row.
    try eq(@as(usize, 1), att.collect(&notices, "r2", "r2", null, &rows).len);
}

test "DAG soft timeout notices, confirm buttons and soft timeout fields" {
    const att = studio.dag_attention;
    const t = try Tester.init(a, 1160, 720, true);
    defer t.deinit();
    var host = Host{ .state = try studio.StudioState.init(a) };
    defer host.state.deinit();
    const d = &host.state.dag;
    try d.load(a, .{ .id = "soft", .name = "Soft Flow", .agent_soft_timeout_sec = 600, .nodes = &.{
        .{ .id = "a", .kind = "agent", .title = "Agent", .runner = "codex", .x = 0, .y = 0, .agent_soft_timeout_sec = 2700 },
        .{ .id = "s", .kind = "shell", .title = "Shell", .x = 320, .y = 0 },
    }, .edges = &.{} });
    // Two runs wait for a confirmation: r2 is selected and read in full, r1
    // (older) is only a run list row.
    d.run_history = &.{
        .{ .id = "r2", .state = "running" },
        .{ .id = "r1", .state = "running", .attention = .{ .kind = "possible_timeout", .node_id = "a", .attempt = 2, .elapsed_sec = 4000, .soft_timeout_sec = 1800 } },
    };
    try d.applyRunSnapshot(a, .{
        .attention = .{ .kind = "possible_timeout", .node_id = "a", .attempt = 1, .elapsed_sec = 1900, .soft_timeout_sec = 1800, .hint = "Agent node a has run 31 min" },
        .run = .{ .id = "r2", .state = "running" },
        .nodes = &.{.{ .dag_run_id = "r2", .node_id = "a", .state = "running" }},
    });
    try std.testing.expectEqualStrings("Agent node a has run 31 min", d.run_summary);
    try std.testing.expectEqualStrings("Agent node a has run 31 min", d.runs[0].output);
    try host.bind(t);
    try t.frame();

    // 1. One notice per waiting run on the canvas; the older run has one too.
    _ = try bounds(t, g.w.childId(att.notice_region_id, 0));
    try click(t, g.w.childId(att.notice_continue_id, 1));
    var conf = host.last.?.dag_confirm_timeout;
    try std.testing.expectEqualStrings("r1", conf.target.run_id);
    try std.testing.expectEqualStrings("a", conf.target.node_id);
    try expect(!conf.cancel);
    try click(t, g.w.childId(att.notice_cancel_id, 0));
    conf = host.last.?.dag_confirm_timeout;
    try std.testing.expectEqualStrings("r2", conf.target.run_id);
    try expect(conf.cancel);

    // 2. The node inspector (run tab) of the waiting node shows both buttons.
    try std.testing.expectEqual(studio.dag_canvas.nodeId("a"), d.selected.?);
    host.last = null;
    try click(t, att.node_continue_id);
    conf = host.last.?.dag_confirm_timeout;
    try std.testing.expectEqualStrings("r2", conf.target.run_id);
    try std.testing.expectEqualStrings("a", conf.target.node_id);
    try expect(!conf.cancel);
    try click(t, att.node_cancel_id);
    try expect(host.last.?.dag_confirm_timeout.cancel);

    // 3. The node editor shows the soft timeout in minutes and writes seconds.
    d.inspector_tab = .edit;
    try t.frame();
    try std.testing.expectEqualStrings("45", d.ed_soft_timeout.text());
    try click(t, att.node_field_id);
    try t.keyDown(.a, .{ .ctrl = true });
    try t.textInput("90");
    try t.frame();
    try eq(@as(i64, 5400), d.nodes.items[0].agent_soft_timeout_sec);
    try t.keyDown(.a, .{ .ctrl = true });
    try t.textInput("off");
    try t.frame();
    try eq(@as(i64, -1), d.nodes.items[0].agent_soft_timeout_sec);
    try t.keyDown(.a, .{ .ctrl = true });
    try t.keyDown(.backspace, .{});
    try t.frame();
    try eq(@as(i64, 0), d.nodes.items[0].agent_soft_timeout_sec);
    try t.keyDown(.a, .{ .ctrl = true });
    try t.textInput("12");
    try t.frame();

    // A shell node runs no agent turn: no soft timeout field.
    d.selected = studio.dag_canvas.nodeId("s");
    try t.frame();
    try std.testing.expectError(error.MissingVisibleControl, bounds(t, att.node_field_id));

    // 4. With no node selected, the inspector edits the workflow value.
    d.selected = null;
    try t.frame();
    try std.testing.expectEqualStrings("10", d.ed_wf_soft_timeout.text());
    try click(t, att.workflow_field_id);
    try t.keyDown(.a, .{ .ctrl = true });
    try t.textInput("off");
    try t.frame();
    try eq(@as(i64, -1), d.workflow.agent_soft_timeout_sec);

    // 5. A save carries both values.
    try click(t, g.id("dag.save"));
    const saved = host.last.?.dag_save_workflow;
    try eq(@as(i64, -1), saved.agent_soft_timeout_sec);
    try eq(@as(i64, 720), saved.nodes.?[0].agent_soft_timeout_sec);
}
