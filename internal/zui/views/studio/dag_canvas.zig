const std = @import("std");
const ui = @import("ui");
const p = @import("app").protocol;
const g = @import("drawing.zig");
const studio = @import("mod.zig");
const Point = g.Point;
const Rect = g.Rect;
const rect = g.rect;
const eq = std.mem.eql;
const width: f32 = 264;
pub const canvas_id = g.id("dag.viewport");

pub const Status = enum { idle, active, succeeded, failed, waiting };
pub const NodeRun = struct {
    node_id: []const u8,
    status: Status = .idle,
    output: []const u8 = "",
    approval_port: []const u8 = "approved",
    revision_port: []const u8 = "rejected",
};
const Drag = struct { node: ?u64, last: Point };
pub const State = struct {
    workflow: p.DagWorkflow = .{},
    nodes: std.ArrayList(p.DAGNode) = .empty,
    run_id: []const u8 = "",
    run_active: bool = false,
    run_summary: []const u8 = "",
    runs: []const NodeRun = &.{},
    selected: ?u64 = null,
    pan_x: f32 = 0,
    pan_y: f32 = 0,
    zoom: f32 = 1,
    viewport: Rect = .{},
    drag: ?Drag = null,
    middle: ?Point = null,
    fit_pending: bool = true,
    inspector_scroll: f32 = 0,

    /// Node positions are private mutable copies. Strings, edges and nested
    /// protocol data borrow the supplied snapshot until the next load.
    pub fn load(d: *State, a: std.mem.Allocator, workflow: p.DagWorkflow) !void {
        const source: []const p.DAGNode = workflow.nodes orelse &.{};
        var next = try std.ArrayList(p.DAGNode).initCapacity(a, source.len);
        next.appendSliceAssumeCapacity(source);
        d.nodes.deinit(a);
        d.nodes = next;
        d.workflow = workflow;
        d.workflow.nodes = d.nodes.items;
        d.selected = if (next.items.len != 0) nodeId(next.items[0].id) else null;
        d.drag = null;
        d.middle = null;
        d.fit_pending = true;
        d.runs = &.{};
        d.run_id = "";
        d.run_active = false;
        d.run_summary = "";
        d.inspector_scroll = 0;
    }

    pub fn worldToScreen(d: *const State, pt: Point) Point {
        return .{ .x = d.viewport.x + d.pan_x + pt.x * d.zoom, .y = d.viewport.y + d.pan_y + pt.y * d.zoom };
    }
    pub fn screenToWorld(d: *const State, pt: Point) Point {
        return .{ .x = (pt.x - d.viewport.x - d.pan_x) / d.zoom, .y = (pt.y - d.viewport.y - d.pan_y) / d.zoom };
    }
    pub fn zoomAt(d: *State, pt: Point, zoom: f32) void {
        const world = d.screenToWorld(pt);
        d.zoom = std.math.clamp(zoom, 0.35, 2.0);
        const shift = pt.sub(d.worldToScreen(world));
        d.pan_x += shift.x;
        d.pan_y += shift.y;
    }
    pub fn fit(d: *State) void {
        if (d.nodes.items.len == 0) return;
        var bounds: Rect = .{};
        for (d.nodes.items) |n| bounds = bounds.united(rect(@floatCast(n.x), @floatCast(n.y), width, nodeHeight(n)));
        d.zoom = std.math.clamp(@min((d.viewport.w - 72) / bounds.w, (d.viewport.h - 72) / bounds.h), 0.35, 2);
        d.pan_x = (d.viewport.w - bounds.w * d.zoom) / 2 - bounds.x * d.zoom;
        d.pan_y = (d.viewport.h - bounds.h * d.zoom) / 2 - bounds.y * d.zoom;
    }
    fn find(d: *State, id: ?u64) ?*p.DAGNode {
        for (d.nodes.items) |*node| if (nodeId(node.id) == id) return node;
        return null;
    }
    fn execution(d: *State, node: p.DAGNode) NodeRun {
        for (d.runs) |run| if (eq(u8, run.node_id, node.id)) return run;
        return .{ .node_id = node.id };
    }
    fn moveDrag(d: *State, pt: Point) void {
        const drag = d.drag orelse return;
        const delta = pt.sub(drag.last);
        if (drag.node) |key| {
            if (d.find(key)) |n| {
                n.x += delta.x / d.zoom;
                n.y += delta.y / d.zoom;
            }
        } else {
            d.pan_x += delta.x;
            d.pan_y += delta.y;
        }
        d.drag.?.last = pt;
    }
    fn input(d: *State, c: *g.C) void {
        for (c.events.items) |e| switch (e.input) {
            .down => |pt| {
                if (e.target == canvas_id) {
                    d.drag = .{ .node = null, .last = pt };
                } else if (d.find(e.target)) |_| {
                    d.selected = e.target;
                    d.inspector_scroll = 0;
                    d.drag = .{ .node = e.target, .last = pt };
                }
            },
            .move => |pt| if (e.dragging) d.moveDrag(pt),
            .up => |pt| {
                d.moveDrag(pt);
                d.drag = null;
            },
            .blur => {
                d.drag = null;
                d.middle = null;
            },
            .key => |key| if (key.code == .enter or key.code == .space) {
                if (d.find(e.target) != null) d.selected = e.target;
            },
            .scroll => |v| if (e.target == canvas_id) d.zoomAt(v.at, d.zoom * @exp(std.math.clamp(-v.dy / 360, -3, 3))),
            else => {},
        };
    }
    pub fn middleEvent(d: *State, c: *g.C, event: ui.platform.Event) bool {
        const raw = switch (event) {
            .pointer_down, .pointer_up => |v| if (v.button == .middle) v.at else return false,
            .pointer_move => |v| if (d.middle != null) v else return false,
            .focus_change => |focused| {
                if (!focused) d.middle = null;
                return false;
            },
            else => return false,
        };
        const pt = Point{ .x = g.num(raw.x) / c.scale, .y = g.num(raw.y) / c.scale };
        if (event == .pointer_down) {
            const target = c.hitIdAt(pt.x, pt.y);
            if (target != canvas_id and d.find(target) == null) return false;
        } else if (d.middle) |last| {
            d.pan_x += pt.x - last.x;
            d.pan_y += pt.y - last.y;
        } else return false;
        d.middle = if (event == .pointer_up) null else pt;
        c.requestFrame();
        return true;
    }
};
pub fn nodeId(key: []const u8) u64 {
    return g.itemId(g.id("dag.node"), key);
}
fn outputs(n: p.DAGNode) []const []const u8 {
    if (n.outputs) |out| if (out.len != 0) return out;
    return &.{"next"};
}
fn nodeHeight(n: p.DAGNode) f32 {
    return @max(136, 104 + g.num(outputs(n).len) * 22);
}
fn portY(n: p.DAGNode, port: []const u8) f32 {
    for (outputs(n), 0..) |name, i| if (eq(u8, name, port)) return 58 + 22 * g.num(i);
    return 58;
}
const Kind = enum { agent, shell, judge, human_gate };
fn kind(n: p.DAGNode) Kind {
    if (eq(u8, n.kind, "human_gate") or eq(u8, n.kind, "gate") or eq(u8, n.runner, "human")) return .human_gate;
    if (eq(u8, n.kind, "shell") or eq(u8, n.kind, "exec")) return .shell;
    if (eq(u8, n.kind, "judge") or eq(u8, n.kind, "jev")) return .judge;
    return .agent;
}
fn statusColor(c: *g.C, status: Status) g.Color {
    return switch (status) {
        .idle => c.palette.text_subtle,
        .active => c.palette.run_accent,
        .succeeded => c.palette.success,
        .failed => c.palette.danger,
        .waiting => c.palette.warning,
    };
}
fn kindColor(c: *g.C, k: Kind) g.Color {
    return switch (k) {
        .agent => c.palette.accent2,
        .shell => c.palette.info,
        .judge => c.palette.warning,
        .human_gate => c.palette.success,
    };
}

fn drawNode(c: *g.C, s: *studio.StudioState, n: p.DAGNode) !void {
    const d = &s.dag;
    const z = d.zoom;
    const at = d.worldToScreen(.{ .x = @floatCast(n.x), .y = @floatCast(n.y) });
    const r = rect(at.x, at.y, width * z, nodeHeight(n) * z);
    if (r.outset(.all(8 * z)).intersect(d.viewport).isEmpty()) return;
    const key = nodeId(n.id);
    const k = kind(n);
    const accent = kindColor(c, k);
    const run = d.execution(n);
    const tint = statusColor(c, run.status);
    try c.region(key, r, true, .grab);
    try c.border(r, 12 * z, c.palette.panel_opaque, if (key == d.selected) accent else c.palette.border_strong, if (key == d.selected) 2 else 1);
    try c.box(rect(r.x + 12 * z, r.y, r.w - 24 * z, 3 * z), 1.5 * z, accent);
    try c.icon(switch (k) {
        .agent => .bot,
        .shell => .terminal,
        .judge => .sparkles,
        .human_gate => .shield_check,
    }, rect(r.x + 13 * z, r.y + 13 * z, 22 * z, 22 * z), accent);
    try c.label(rect(r.x + 44 * z, r.y + 5 * z, r.w - 78 * z, 38 * z), g.fallback(n.title, n.id), 17 * z, c.palette.text, false);
    const ring = Point{ .x = r.right() - 19 * z, .y = r.y + 24 * z };
    const radius = (if (run.status == .active) 6 + 2 * s.pulse(c) else @as(f32, 6)) * z;
    try c.border(rect(ring.x - radius, ring.y - radius, radius * 2, radius * 2), radius, c.palette.panel_opaque, tint, 1.7 * z);
    try g.dot(c, ring, 2.3 * z, tint);
    try c.box(rect(r.x + z, r.y + 43 * z, r.w - 2 * z, z), 0, c.palette.border_subtle);
    try g.dot(c, .{ .x = r.x, .y = r.y + 58 * z }, 5 * z, accent);
    try c.label(rect(r.x + 13 * z, r.y + 47 * z, 60 * z, 22 * z), "Input", 11 * z, c.palette.text_muted, false);
    for (outputs(n), 0..) |out, i| {
        const y = r.y + (58 + 22 * g.num(i)) * z;
        try g.dot(c, .{ .x = r.right(), .y = y }, 5 * z, accent);
        try c.label(rect(r.right() - 107 * z, y - 10 * z, 103 * z, 20 * z), out, 11 * z, c.palette.text_muted, true);
    }
    const runtime = g.fallback(n.runner, if (k == .human_gate) "Human" else @tagName(k));
    const badge = if (n.model.len == 0) runtime else try std.fmt.allocPrint(c.temp(), "{s} / {s}", .{ runtime, n.model });
    try g.pill(c, rect(r.x + 12 * z, r.bottom() - 32 * z, r.w - 100 * z, 22 * z), badge, accent, 11 * z);
    try c.label(rect(r.right() - 80 * z, r.bottom() - 32 * z, 73 * z, 22 * z), @tagName(run.status), 11 * z, tint, true);
}

fn inspector(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const d = &s.dag;
    try g.panel(c, r);
    const owner = g.id("dag.inspector");
    const clip = try g.Clip.begin(c, r.inset(.all(3)), owner);
    defer clip.end(c);
    try c.region(owner, r, false, .default);
    const node = d.find(d.selected);
    const gate = if (node) |n| kind(n.*) == .human_gate else false;
    const content_h: f32 = if (gate) 486 else 396;
    g.wheelOffset(c, owner, &d.inspector_scroll, content_h, r.h);
    const x = r.x + 14;
    const y = r.y + 11 - d.inspector_scroll;
    const w = r.w - 28;
    try c.label(rect(x, y, w, 27), "Node inspector", 17, c.palette.text, false);
    const n = (node orelse {
        try c.label(rect(x, y + 39, w, 25), "Select a workflow node", 13, c.palette.text_muted, false);
        return;
    }).*;
    const run = d.execution(n);
    const target = studio.NodeTarget{ .node_id = n.id, .run_id = d.run_id };
    try g.pill(c, rect(x, y + 39, @min(103, w), 22), if (gate) "Human gate" else @tagName(kind(n)), kindColor(c, kind(n)), 12);
    try c.label(rect(x, y + 68, w, 29), g.fallback(n.title, n.id), 17, c.palette.text, false);
    try c.label(rect(x, y + 103, w, 21), g.fallback(n.runner, "Default runtime"), 13, c.palette.text_muted, false);
    try c.label(rect(x, y + 125, w, 21), g.fallback(n.model, "Default model"), 13, c.palette.text_muted, false);
    try c.label(rect(x, y + 148, w, 25), g.firstLine(g.fallback(n.prompt, n.desc)), 13, c.palette.text, false);
    if (try g.button(c, g.id("dag.launch"), rect(x, y + 184, w, 29), "Launch node", .secondary)) s.emit(.{ .dag_launch_node = n });
    if (try g.button(c, g.id("dag.terminal"), rect(x, y + 217, w, 29), "Open terminal", .subtle)) s.emit(.{ .dag_open_node_terminal = target });
    try c.box(rect(x, y + 262, w, 1), 0, c.palette.border);
    try c.label(rect(x, y + 273, w, 26), "Run output", 16, c.palette.text, false);
    try c.label(rect(x, y + 300, w, 20), @tagName(run.status), 12, statusColor(c, run.status), false);
    try g.outputTail(c, rect(x, y + 325, w, 54), g.fallback(run.output, g.fallback(d.run_summary, "No output yet")), c.palette.text_muted);
    if (gate and run.status == .waiting) {
        if (try g.button(c, g.id("dag.approve"), rect(x, y + 394, w, 30), "Approve", .primary)) s.emit(.{ .dag_resolve_gate = .{ .target = target, .port = run.approval_port } });
        if (try g.button(c, g.id("dag.revise"), rect(x, y + 431, w, 30), "Request revision", .secondary)) s.emit(.{ .dag_resolve_gate = .{ .target = target, .port = run.revision_port } });
    }
}

pub fn paint(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const d = &s.dag;
    const side = @min(258, @max(150, r.w * 0.25));
    d.viewport = rect(r.x + 10, r.y + 55, r.w - side - 30, r.h - 66);
    if (d.fit_pending and !d.viewport.isEmpty()) {
        d.fit();
        d.fit_pending = false;
    }
    d.input(c);
    const right = r.right() - 12;
    try g.title(c, rect(r.x + 15, r.y + 8, r.w - 342, 34), .workflow_dag, g.fallback(d.workflow.name, "Workflow studio"));
    const center = Point{ .x = d.viewport.x + d.viewport.w / 2, .y = d.viewport.y + d.viewport.h / 2 };
    if (try g.iconButton(c, g.id("dag.zoom.out"), rect(right - 302, r.y + 9, 30, 30), .zoom_out, "Zoom out")) d.zoomAt(center, d.zoom / 1.2);
    if (try g.iconButton(c, g.id("dag.zoom.in"), rect(right - 267, r.y + 9, 30, 30), .zoom_in, "Zoom in")) d.zoomAt(center, d.zoom * 1.2);
    if (try g.iconButton(c, g.id("dag.fit"), rect(right - 232, r.y + 9, 30, 30), .maximize, "Fit to view")) d.fit();
    if (try g.button(c, g.id("dag.save"), rect(right - 186, r.y + 9, 80, 30), "Save", .secondary)) s.emit(.{ .dag_save_workflow = d.workflow });
    const run = try g.w.button(c, g.id("dag.run"), rect(right - 96, r.y + 9, 96, 30), .{ .label = if (d.run_active) "Cancel" else "Run", .variant = if (d.run_active) .secondary else .primary, .leading = if (d.run_active) .stop else .play, .disabled = d.nodes.items.len == 0 });
    if (run.clicked) s.emit(if (d.run_active) .{ .dag_cancel_run = d.run_id } else .{ .dag_start_run = d.workflow });
    {
        const v = d.viewport;
        const clip = try g.Clip.begin(c, v, canvas_id);
        defer clip.end(c);
        try c.region(canvas_id, v, false, .grab);
        try c.box(v, 0, c.palette.bg2);
        var step = 24 * d.zoom;
        while (step < 16) step *= 2;
        var y = v.y + @mod(d.pan_y, step);
        const grid_ink = g.theme.mix(c.palette.bg2, c.palette.text_muted, 0.23);
        while (y < v.bottom()) : (y += step) {
            var x = v.x + @mod(d.pan_x, step);
            while (x < v.right()) : (x += step) try g.dot(c, .{ .x = x, .y = y }, 1, grid_ink);
        }
        for (d.workflow.edges orelse &.{}) |e| {
            const from = (d.find(nodeId(e.from)) orelse continue).*;
            const to = (d.find(nodeId(e.to)) orelse continue).*;
            const a = d.worldToScreen(.{ .x = @as(f32, @floatCast(from.x)) + width, .y = @as(f32, @floatCast(from.y)) + portY(from, e.fromPort) });
            const b = d.worldToScreen(.{ .x = @floatCast(to.x), .y = @as(f32, @floatCast(to.y)) + 58 });
            try g.edge(c, a, b, d.zoom, statusColor(c, d.execution(from).status));
        }
        for (d.nodes.items) |n| try drawNode(c, s, n);
        if (d.nodes.items.len == 0) try c.label(v, "No workflow nodes", 16, c.palette.text_muted, true);
    }
    try inspector(c, rect(right - side, r.y + 55, side, r.h - 66), s);
}
