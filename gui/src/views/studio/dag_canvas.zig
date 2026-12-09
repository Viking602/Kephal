const std = @import("std");
const ui = @import("ui");
const core = @import("core");
const p = @import("app").protocol;
const g = @import("drawing.zig");
const studio = @import("mod.zig");
const tr = studio.tr;
const Point = g.Point;
const Rect = g.Rect;
const rect = g.rect;
const Editor = core.editor_core.EditorCore;
const eq = std.mem.eql;
const width: f32 = 264;
pub const canvas_id = g.id("dag.viewport");
pub const minimap_id = g.id("dag.minimap");

pub const Status = enum { idle, active, succeeded, failed, waiting };
pub const NodeRun = struct {
    node_id: []const u8,
    status: Status = .idle,
    output: []const u8 = "",
    approval_port: []const u8 = "approved",
    revision_port: []const u8 = "rejected",
};

const Drag = struct { node: ?u64, last: Point };
const CameraAnim = struct {
    active: bool = false,
    from_pan_x: f32 = 0,
    from_pan_y: f32 = 0,
    from_zoom: f32 = 1,
    to_pan_x: f32 = 0,
    to_pan_y: f32 = 0,
    to_zoom: f32 = 1,
    elapsed: f64 = 0,
    duration: f64 = 0.20,
};
pub const Wiring = struct {
    from_node: []const u8,
    from_port: []const u8,
    start_world: Point,
    cursor_screen: Point,
};
pub const InspectorTab = enum { run, edit };

pub const ValidationReport = struct {
    ok: bool = true,
    issues: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *ValidationReport, a: std.mem.Allocator) void {
        for (self.issues.items) |msg| a.free(msg);
        self.issues.deinit(a);
        self.* = .{};
    }
};

pub const State = struct {
    workflow: p.DagWorkflow = .{},
    workflows: []const p.WorkflowMeta = &.{},
    node_plugins: []const p.NodePlugin = &.{},
    nodes: std.ArrayList(p.DAGNode) = .empty,
    edges: std.ArrayList(p.DAGEdge) = .empty,
    string_pool: std.ArrayList([]u8) = .empty,
    snapshot_runs: std.ArrayList(NodeRun) = .empty,
    run_history: []const p.DAGRunRecord = &.{},
    run_id: []const u8 = "",
    run_active: bool = false,
    run_summary: []const u8 = "",
    runs: []const NodeRun = &.{},
    selected: ?u64 = null,
    selected_edge: ?usize = null,
    inspector_tab: InspectorTab = .run,
    pan_x: f32 = 0,
    pan_y: f32 = 0,
    zoom: f32 = 1,
    cam_anim: CameraAnim = .{},
    viewport: Rect = .{},
    drag: ?Drag = null,
    middle: ?Point = null,
    wiring: ?Wiring = null,
    minimap_drag: bool = false,
    fit_pending: bool = true,
    inspector_scroll: f32 = 0,
    orthogonal_edges: bool = false,
    wf_menu_open: bool = false,
    run_menu_open: bool = false,
    add_palette_open: bool = false,
    dsl_mode: bool = false,
    dsl_error: []const u8 = "",
    validation_open: bool = false,
    validation: ValidationReport = .{},
    serial: usize = 0,
    synced_node: ?u64 = null,
    synced_edge: ?usize = null,
    // Inspector & DSL editors
    dsl_editor: Editor,
    ed_title: Editor,
    ed_runner: Editor,
    ed_model: Editor,
    ed_effort: Editor,
    ed_sandbox: Editor,
    ed_prompt: Editor,
    ed_timeout: Editor,
    ed_max_loops: Editor,
    ed_join: Editor,
    ed_edge_label: Editor,
    ed_edge_port: Editor,

    pub fn init(a: std.mem.Allocator) !State {
        var dsl_editor = try Editor.init(a, .{});
        errdefer dsl_editor.deinit();
        var ed_title = try Editor.init(a, .{ .multiline = false });
        errdefer ed_title.deinit();
        var ed_runner = try Editor.init(a, .{ .multiline = false });
        errdefer ed_runner.deinit();
        var ed_model = try Editor.init(a, .{ .multiline = false });
        errdefer ed_model.deinit();
        var ed_effort = try Editor.init(a, .{ .multiline = false });
        errdefer ed_effort.deinit();
        var ed_sandbox = try Editor.init(a, .{ .multiline = false });
        errdefer ed_sandbox.deinit();
        var ed_prompt = try Editor.init(a, .{});
        errdefer ed_prompt.deinit();
        var ed_timeout = try Editor.init(a, .{ .multiline = false });
        errdefer ed_timeout.deinit();
        var ed_max_loops = try Editor.init(a, .{ .multiline = false });
        errdefer ed_max_loops.deinit();
        var ed_join = try Editor.init(a, .{ .multiline = false });
        errdefer ed_join.deinit();
        var ed_edge_label = try Editor.init(a, .{ .multiline = false });
        errdefer ed_edge_label.deinit();
        return .{
            .dsl_editor = dsl_editor,
            .ed_title = ed_title,
            .ed_runner = ed_runner,
            .ed_model = ed_model,
            .ed_effort = ed_effort,
            .ed_sandbox = ed_sandbox,
            .ed_prompt = ed_prompt,
            .ed_timeout = ed_timeout,
            .ed_max_loops = ed_max_loops,
            .ed_join = ed_join,
            .ed_edge_label = ed_edge_label,
            .ed_edge_port = try Editor.init(a, .{ .multiline = false }),
        };
    }

    pub fn deinit(d: *State, a: std.mem.Allocator) void {
        for (d.string_pool.items) |s| a.free(s);
        d.string_pool.deinit(a);
        d.nodes.deinit(a);
        d.edges.deinit(a);
        d.snapshot_runs.deinit(a);
        d.validation.deinit(a);
        d.dsl_editor.deinit();
        d.ed_title.deinit();
        d.ed_runner.deinit();
        d.ed_model.deinit();
        d.ed_effort.deinit();
        d.ed_sandbox.deinit();
        d.ed_prompt.deinit();
        d.ed_timeout.deinit();
        d.ed_max_loops.deinit();
        d.ed_join.deinit();
        d.ed_edge_label.deinit();
        d.ed_edge_port.deinit();
    }

    fn intern(d: *State, a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
        const copy = try a.dupe(u8, bytes);
        errdefer a.free(copy);
        try d.string_pool.append(a, copy);
        return copy;
    }

    /// Node positions and edge lists are private mutable copies. Strings and nested
    /// protocol data borrow the supplied snapshot until the next load or edit.
    pub fn load(d: *State, a: std.mem.Allocator, workflow: p.DagWorkflow) !void {
        const source_nodes: []const p.DAGNode = workflow.nodes orelse &.{};
        const source_edges: []const p.DAGEdge = workflow.edges orelse &.{};
        var next_nodes = try std.ArrayList(p.DAGNode).initCapacity(a, source_nodes.len);
        errdefer next_nodes.deinit(a);
        next_nodes.appendSliceAssumeCapacity(source_nodes);
        var next_edges = try std.ArrayList(p.DAGEdge).initCapacity(a, source_edges.len);
        errdefer next_edges.deinit(a);
        next_edges.appendSliceAssumeCapacity(source_edges);
        d.nodes.deinit(a);
        d.edges.deinit(a);
        d.nodes = next_nodes;
        d.edges = next_edges;
        d.workflow = workflow;
        d.workflow.nodes = d.nodes.items;
        d.workflow.edges = d.edges.items;
        d.selected = if (d.nodes.items.len != 0) nodeId(d.nodes.items[0].id) else null;
        d.selected_edge = null;
        d.synced_node = null;
        d.synced_edge = null;
        d.drag = null;
        d.middle = null;
        d.wiring = null;
        d.cam_anim = .{};
        d.fit_pending = true;
        d.runs = &.{};
        d.run_id = "";
        d.run_active = false;
        d.run_summary = "";
        d.inspector_scroll = 0;
        d.dsl_mode = false;
        d.validation_open = false;
    }

    /// Project a protocol DAGRunSnapshot into the canvas run state.
    pub fn applyRunSnapshot(d: *State, a: std.mem.Allocator, snap: p.DAGRunSnapshot) !void {
        d.run_id = snap.run.id;
        d.run_summary = snap.run.summary;
        d.run_active = std.ascii.eqlIgnoreCase(snap.run.state, "running") or std.ascii.eqlIgnoreCase(snap.run.state, "waiting");
        d.snapshot_runs.clearRetainingCapacity();
        for (snap.nodes orelse &.{}) |nr| {
            const st: Status = if (std.ascii.eqlIgnoreCase(nr.state, "running"))
                .active
            else if (std.ascii.eqlIgnoreCase(nr.state, "succeeded") or std.ascii.eqlIgnoreCase(nr.state, "completed"))
                .succeeded
            else if (std.ascii.eqlIgnoreCase(nr.state, "failed") or std.ascii.eqlIgnoreCase(nr.state, "error"))
                .failed
            else if (std.ascii.eqlIgnoreCase(nr.state, "waiting") or std.ascii.eqlIgnoreCase(nr.state, "blocked"))
                .waiting
            else
                .idle;
            try d.snapshot_runs.append(a, .{
                .node_id = nr.node_id,
                .status = st,
                .output = nr.last_summary,
            });
        }
        d.runs = d.snapshot_runs.items;
    }

    pub fn worldToScreen(d: *const State, pt: Point) Point {
        return .{ .x = d.viewport.x + d.pan_x + pt.x * d.zoom, .y = d.viewport.y + d.pan_y + pt.y * d.zoom };
    }
    pub fn screenToWorld(d: *const State, pt: Point) Point {
        return .{ .x = (pt.x - d.viewport.x - d.pan_x) / d.zoom, .y = (pt.y - d.viewport.y - d.pan_y) / d.zoom };
    }
    pub fn zoomAt(d: *State, pt: Point, zoom: f32) void {
        d.cam_anim = .{};
        const world = d.screenToWorld(pt);
        d.zoom = std.math.clamp(zoom, 0.35, 2.0);
        const shift = pt.sub(d.worldToScreen(world));
        d.pan_x += shift.x;
        d.pan_y += shift.y;
    }
    fn computeFit(d: *const State) ?struct { pan_x: f32, pan_y: f32, zoom: f32 } {
        if (d.nodes.items.len == 0 or d.viewport.w <= 72 or d.viewport.h <= 72) return null;
        var bounds: Rect = .{};
        for (d.nodes.items) |n| bounds = bounds.united(rect(@floatCast(n.x), @floatCast(n.y), width, nodeHeight(n)));
        const zoom = std.math.clamp(@min((d.viewport.w - 72) / @max(1, bounds.w), (d.viewport.h - 72) / @max(1, bounds.h)), 0.35, 2);
        const pan_x = (d.viewport.w - bounds.w * zoom) / 2 - bounds.x * zoom;
        const pan_y = (d.viewport.h - bounds.h * zoom) / 2 - bounds.y * zoom;
        return .{ .pan_x = pan_x, .pan_y = pan_y, .zoom = zoom };
    }
    pub fn fit(d: *State) void {
        const target = d.computeFit() orelse return;
        d.cam_anim = .{};
        d.zoom = target.zoom;
        d.pan_x = target.pan_x;
        d.pan_y = target.pan_y;
    }
    pub fn animateCameraTo(d: *State, c: *g.C, target_pan_x: f32, target_pan_y: f32, target_zoom: f32) void {
        const clamped_zoom = std.math.clamp(target_zoom, 0.35, 2.0);
        const same = @abs(clamped_zoom - d.zoom) < 0.001 and @abs(target_pan_x - d.pan_x) < 0.5 and @abs(target_pan_y - d.pan_y) < 0.5;
        if (same or c.scheduler.reduce_motion or c.instant_transition) {
            d.cam_anim = .{};
            d.zoom = clamped_zoom;
            d.pan_x = target_pan_x;
            d.pan_y = target_pan_y;
            return;
        }
        d.cam_anim = .{
            .active = true,
            .from_pan_x = d.pan_x,
            .from_pan_y = d.pan_y,
            .from_zoom = d.zoom,
            .to_pan_x = target_pan_x,
            .to_pan_y = target_pan_y,
            .to_zoom = clamped_zoom,
            .elapsed = 0,
            .duration = 0.20,
        };
        c.animate();
    }
    pub fn animateFit(d: *State, c: *g.C) void {
        const target = d.computeFit() orelse return;
        d.animateCameraTo(c, target.pan_x, target.pan_y, target.zoom);
    }
    pub fn animateResetView(d: *State, c: *g.C) void {
        if (d.nodes.items.len == 0 or d.viewport.w <= 72 or d.viewport.h <= 72) {
            d.animateCameraTo(c, 0, 0, 1.0);
            return;
        }
        var bounds: Rect = .{};
        for (d.nodes.items) |n| bounds = bounds.united(rect(@floatCast(n.x), @floatCast(n.y), width, nodeHeight(n)));
        const target_pan_x = (d.viewport.w - bounds.w) / 2 - bounds.x;
        const target_pan_y = (d.viewport.h - bounds.h) / 2 - bounds.y;
        d.animateCameraTo(c, target_pan_x, target_pan_y, 1.0);
    }
    pub fn animateZoomAt(d: *State, c: *g.C, pt: Point, factor: f32) void {
        const base_zoom = if (d.cam_anim.active) d.cam_anim.to_zoom else d.zoom;
        const base_pan_x = if (d.cam_anim.active) d.cam_anim.to_pan_x else d.pan_x;
        const base_pan_y = if (d.cam_anim.active) d.cam_anim.to_pan_y else d.pan_y;
        const next_zoom = std.math.clamp(base_zoom * factor, 0.35, 2.0);
        if (@abs(next_zoom - base_zoom) < 0.0005) return;
        const wx = (pt.x - d.viewport.x - base_pan_x) / base_zoom;
        const wy = (pt.y - d.viewport.y - base_pan_y) / base_zoom;
        const next_pan_x = pt.x - d.viewport.x - wx * next_zoom;
        const next_pan_y = pt.y - d.viewport.y - wy * next_zoom;
        d.animateCameraTo(c, next_pan_x, next_pan_y, next_zoom);
    }
    fn stepCameraAnim(d: *State, c: *g.C) void {
        if (!d.cam_anim.active) return;
        if (d.drag != null or d.middle != null or d.minimap_drag) {
            d.cam_anim = .{};
            return;
        }
        if (c.scheduler.reduce_motion or c.instant_transition) {
            d.pan_x = d.cam_anim.to_pan_x;
            d.pan_y = d.cam_anim.to_pan_y;
            d.zoom = d.cam_anim.to_zoom;
            d.cam_anim = .{};
            return;
        }
        if (!c.paused()) {
            d.cam_anim.elapsed += c.dt;
            const raw = if (d.cam_anim.duration > 0) d.cam_anim.elapsed / d.cam_anim.duration else 1.0;
            if (raw >= 1.0) {
                d.pan_x = d.cam_anim.to_pan_x;
                d.pan_y = d.cam_anim.to_pan_y;
                d.zoom = d.cam_anim.to_zoom;
                d.cam_anim = .{};
                return;
            }
            const t: f32 = @floatCast(core.motion.Easing.sample(.easeOutCubic, raw));
            d.pan_x = std.math.lerp(d.cam_anim.from_pan_x, d.cam_anim.to_pan_x, t);
            d.pan_y = std.math.lerp(d.cam_anim.from_pan_y, d.cam_anim.to_pan_y, t);
            d.zoom = std.math.lerp(d.cam_anim.from_zoom, d.cam_anim.to_zoom, t);
        }
        if (d.cam_anim.active) c.animate();
    }
    pub fn find(d: *State, id: ?u64) ?*p.DAGNode {
        for (d.nodes.items) |*node| if (nodeId(node.id) == id) return node;
        return null;
    }
    fn findIndexById(d: *const State, id: []const u8) ?usize {
        for (d.nodes.items, 0..) |node, i| if (eq(u8, node.id, id)) return i;
        return null;
    }
    fn execution(d: *const State, node: p.DAGNode) NodeRun {
        for (d.runs) |run| if (eq(u8, run.node_id, node.id)) return run;
        return .{ .node_id = node.id };
    }

    pub fn addNode(d: *State, a: std.mem.Allocator, kind_str: []const u8, title_str: []const u8, runner_str: []const u8, plugin_id: []const u8, pos: Point) !*p.DAGNode {
        const id_str = while (true) {
            d.serial += 1;
            const cand = try std.fmt.allocPrint(a, "node-{d}", .{d.serial});
            if (d.findIndexById(cand) == null) {
                try d.string_pool.append(a, cand);
                break cand;
            }
            a.free(cand);
        };
        const title_owned = try d.intern(a, title_str);
        const kind_owned = try d.intern(a, kind_str);
        const runner_owned = try d.intern(a, runner_str);
        const plugin_owned = if (plugin_id.len > 0) try d.intern(a, plugin_id) else "";
        const is_gate = eq(u8, kind_str, "human_gate");
        const node = p.DAGNode{
            .id = id_str,
            .plugin_id = plugin_owned,
            .x = pos.x,
            .y = pos.y,
            .title = title_owned,
            .kind = kind_owned,
            .runner = runner_owned,
            .outputs = if (is_gate) &.{ "approved", "rejected" } else &.{"next"},
        };
        try d.nodes.append(a, node);
        d.workflow.nodes = d.nodes.items;
        d.selected = nodeId(id_str);
        d.selected_edge = null;
        d.synced_node = null;
        return &d.nodes.items[d.nodes.items.len - 1];
    }

    pub fn duplicateSelectedNode(d: *State, a: std.mem.Allocator) !bool {
        const src = (d.find(d.selected) orelse return false).*;
        const new_id = while (true) {
            d.serial += 1;
            const cand = try std.fmt.allocPrint(a, "{s}-{d}", .{ src.id, d.serial });
            if (d.findIndexById(cand) == null) {
                try d.string_pool.append(a, cand);
                break cand;
            }
            a.free(cand);
        };
        var copy = src;
        copy.id = new_id;
        copy.x = src.x + 40;
        copy.y = src.y + 36;
        try d.nodes.append(a, copy);
        d.workflow.nodes = d.nodes.items;
        d.selected = nodeId(new_id);
        d.selected_edge = null;
        d.synced_node = null;
        return true;
    }

    pub fn deleteSelected(d: *State) bool {
        if (d.selected_edge) |eidx| {
            if (eidx < d.edges.items.len) {
                _ = d.edges.orderedRemove(eidx);
                d.workflow.edges = d.edges.items;
                d.selected_edge = null;
                d.synced_edge = null;
                return true;
            }
        }
        const key = d.selected orelse return false;
        var idx: ?usize = null;
        for (d.nodes.items, 0..) |node, i| {
            if (nodeId(node.id) == key) {
                idx = i;
                break;
            }
        }
        const rm_i = idx orelse return false;
        const rm_id = d.nodes.items[rm_i].id;
        // Remove all incident edges
        var ei: usize = 0;
        while (ei < d.edges.items.len) {
            const e = d.edges.items[ei];
            if (eq(u8, e.from, rm_id) or eq(u8, e.to, rm_id)) {
                _ = d.edges.orderedRemove(ei);
            } else ei += 1;
        }
        _ = d.nodes.orderedRemove(rm_i);
        d.workflow.nodes = d.nodes.items;
        d.workflow.edges = d.edges.items;
        d.selected = if (d.nodes.items.len > 0) nodeId(d.nodes.items[@min(rm_i, d.nodes.items.len - 1)].id) else null;
        d.synced_node = null;
        return true;
    }

    pub fn addEdge(d: *State, a: std.mem.Allocator, from_id: []const u8, from_port: []const u8, to_id: []const u8) !bool {
        if (eq(u8, from_id, to_id)) return false;
        const from_idx = d.findIndexById(from_id) orelse return false;
        const to_idx = d.findIndexById(to_id) orelse return false;
        for (d.edges.items) |e| {
            if (eq(u8, e.from, from_id) and eq(u8, e.to, to_id) and eq(u8, e.fromPort, from_port)) return false;
        }
        const back = d.nodes.items[to_idx].x < d.nodes.items[from_idx].x;
        try d.edges.append(a, .{
            .from = d.nodes.items[from_idx].id,
            .fromPort = try d.intern(a, from_port),
            .to = d.nodes.items[to_idx].id,
            .toPort = "in",
            .label = try d.intern(a, if (eq(u8, from_port, "next")) "" else from_port),
            .backEdge = back,
        });
        d.workflow.edges = d.edges.items;
        d.selected_edge = d.edges.items.len - 1;
        d.selected = null;
        d.synced_edge = null;
        return true;
    }

    /// Layered topological layout computing clean non-overlapping (x, y) coordinates.
    pub fn autoLayout(d: *State, a: std.mem.Allocator) !void {
        const n = d.nodes.items.len;
        if (n == 0) return;
        const in_deg = try a.alloc(usize, n);
        defer a.free(in_deg);
        @memset(in_deg, 0);
        const layer = try a.alloc(usize, n);
        defer a.free(layer);
        @memset(layer, 0);
        const visited = try a.alloc(bool, n);
        defer a.free(visited);
        @memset(visited, false);

        var adj = try a.alloc(std.ArrayList(usize), n);
        defer {
            for (adj) |*list| list.deinit(a);
            a.free(adj);
        }
        var preds = try a.alloc(std.ArrayList(usize), n);
        defer {
            for (preds) |*list| list.deinit(a);
            a.free(preds);
        }
        for (adj) |*list| list.* = .empty;
        for (preds) |*list| list.* = .empty;

        for (d.edges.items) |e| {
            if (e.backEdge) continue;
            const u = d.findIndexById(e.from) orelse continue;
            const v = d.findIndexById(e.to) orelse continue;
            if (u == v) continue;
            try adj[u].append(a, v);
            try preds[v].append(a, u);
            in_deg[v] += 1;
        }

        var queue: std.ArrayList(usize) = .empty;
        defer queue.deinit(a);
        for (0..n) |i| if (in_deg[i] == 0) try queue.append(a, i);
        var q_head: usize = 0;
        while (q_head < queue.items.len) : (q_head += 1) {
            const u = queue.items[q_head];
            visited[u] = true;
            for (adj[u].items) |v| {
                if (layer[v] < layer[u] + 1) layer[v] = layer[u] + 1;
                in_deg[v] -|= 1;
                if (in_deg[v] == 0) try queue.append(a, v);
            }
        }
        for (0..n) |i| {
            if (visited[i]) continue;
            var max_p: usize = 0;
            for (preds[i].items) |p_idx| max_p = @max(max_p, layer[p_idx] + 1);
            layer[i] = max_p;
        }

        var max_layer: usize = 0;
        for (layer) |l| max_layer = @max(max_layer, l);

        const col_step_x: f64 = 342;
        const start_x: f64 = 48;
        const center_y: f64 = 240;
        const gap_y: f64 = 46;

        var grp: std.ArrayList(usize) = .empty;
        defer grp.deinit(a);
        for (0..max_layer + 1) |l| {
            grp.clearRetainingCapacity();
            for (0..n) |i| if (layer[i] == l) try grp.append(a, i);
            if (grp.items.len == 0) continue;
            if (l > 0 and grp.items.len > 1) {
                // Insertion sort by barycenter predecessor Y to minimize crossings
                var gi: usize = 1;
                while (gi < grp.items.len) : (gi += 1) {
                    const key_idx = grp.items[gi];
                    const key_y = barycenterY(d.nodes.items, preds[key_idx].items, key_idx);
                    var j = gi;
                    while (j > 0 and barycenterY(d.nodes.items, preds[grp.items[j - 1]].items, grp.items[j - 1]) > key_y) : (j -= 1) {
                        grp.items[j] = grp.items[j - 1];
                    }
                    grp.items[j] = key_idx;
                }
            }
            var total_h: f64 = 0;
            for (grp.items, 0..) |node_idx, pos| {
                total_h += nodeHeight(d.nodes.items[node_idx]);
                if (pos > 0) total_h += gap_y;
            }
            var cur_y = @max(@as(f64, 40), center_y - total_h * 0.5);
            for (grp.items) |node_idx| {
                d.nodes.items[node_idx].x = start_x + @as(f64, @floatFromInt(l)) * col_step_x;
                d.nodes.items[node_idx].y = @round(cur_y);
                cur_y += nodeHeight(d.nodes.items[node_idx]) + gap_y;
            }
        }
        d.workflow.nodes = d.nodes.items;
        d.fit();
    }

    pub fn validate(d: *const State, a: std.mem.Allocator) !ValidationReport {
        var report = ValidationReport{};
        errdefer report.deinit(a);
        if (d.nodes.items.len == 0) {
            try report.issues.append(a, try a.dupe(u8, "Workflow has no nodes"));
        }
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(a);
        for (d.nodes.items) |n| {
            if (n.id.len == 0) {
                try report.issues.append(a, try a.dupe(u8, "Node with empty ID"));
            } else if (seen.contains(n.id)) {
                try report.issues.append(a, try std.fmt.allocPrint(a, "Duplicate node ID: {s}", .{n.id}));
            } else try seen.put(a, n.id, {});
        }
        for (d.edges.items) |e| {
            if (!seen.contains(e.from) or !seen.contains(e.to)) {
                try report.issues.append(a, try std.fmt.allocPrint(a, "Dangling edge: {s} -> {s}", .{ e.from, e.to }));
            }
        }
        // Detect cycles among forward edges
        const n = d.nodes.items.len;
        if (n > 0) {
            const in_deg = try a.alloc(usize, n);
            defer a.free(in_deg);
            @memset(in_deg, 0);
            for (d.edges.items) |e| {
                if (e.backEdge) continue;
                const v = d.findIndexById(e.to) orelse continue;
                if (d.findIndexById(e.from) != null) in_deg[v] += 1;
            }
            var q: std.ArrayList(usize) = .empty;
            defer q.deinit(a);
            for (0..n) |i| if (in_deg[i] == 0) try q.append(a, i);
            var h: usize = 0;
            while (h < q.items.len) : (h += 1) {
                const u = q.items[h];
                for (d.edges.items) |e| {
                    if (e.backEdge or !eq(u8, e.from, d.nodes.items[u].id)) continue;
                    const v = d.findIndexById(e.to) orelse continue;
                    in_deg[v] -|= 1;
                    if (in_deg[v] == 0) try q.append(a, v);
                }
            }
            if (q.items.len < n) {
                try report.issues.append(a, try a.dupe(u8, "Cycle detected in non-back edges (mark loop edges as backEdge)"));
            }
        }
        report.ok = report.issues.items.len == 0;
        return report;
    }

    fn moveDrag(d: *State, pt: Point) void {
        const drag = d.drag orelse return;
        d.cam_anim = .{};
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

    fn hitTestEdge(d: *const State, a: std.mem.Allocator, screen_pt: Point) !?usize {
        for (d.edges.items, 0..) |e, ei| {
            const from_i = d.findIndexById(e.from) orelse continue;
            const to_i = d.findIndexById(e.to) orelse continue;
            const from = d.nodes.items[from_i];
            const to = d.nodes.items[to_i];
            const world_pts = try routeEdgeManhattan(a, d.nodes.items, from_i, to_i, e.fromPort, e.backEdge);
            defer a.free(world_pts);
            if (d.orthogonal_edges or edgeObstructed(d.nodes.items, from_i, to_i, from, to, e.fromPort, e.backEdge)) {
                for (1..world_pts.len) |pi| {
                    const sa = d.worldToScreen(world_pts[pi - 1]);
                    const sb = d.worldToScreen(world_pts[pi]);
                    if (distToSegSq(screen_pt, sa, sb) <= 64) return ei;
                }
            } else {
                const sa = d.worldToScreen(.{ .x = @as(f32, @floatCast(from.x)) + width, .y = @as(f32, @floatCast(from.y)) + portY(from, e.fromPort) });
                const sb = d.worldToScreen(.{ .x = @floatCast(to.x), .y = @as(f32, @floatCast(to.y)) + 58 });
                const handle = std.math.clamp(@abs(sb.x - sa.x) * 0.48, 42 * d.zoom, 210 * d.zoom);
                const c1 = Point{ .x = sa.x + handle, .y = sa.y };
                const c2 = Point{ .x = sb.x - handle, .y = sb.y };
                var prev = sa;
                for (1..17) |si| {
                    const next = g.bezier(sa, c1, c2, sb, g.num(si) / 16);
                    if (distToSegSq(screen_pt, prev, next) <= 64) return ei;
                    prev = next;
                }
            }
        }
        return null;
    }

    fn input(d: *State, c: *g.C, s: *studio.StudioState) !void {
        for (c.events.items) |e| switch (e.input) {
            .down => |pt| {
                // Check output port drag first!
                var started_wire = false;
                for (d.nodes.items) |node| {
                    for (outputs(node), 0..) |port_name, pi| {
                        if (e.target == outPortId(node.id, pi)) {
                            d.wiring = .{
                                .from_node = node.id,
                                .from_port = port_name,
                                .start_world = .{ .x = @as(f32, @floatCast(node.x)) + width, .y = @as(f32, @floatCast(node.y)) + portY(node, port_name) },
                                .cursor_screen = pt,
                            };
                            started_wire = true;
                            break;
                        }
                    }
                    if (started_wire) break;
                }
                if (started_wire) continue;

                if (e.target == canvas_id) {
                    if (try d.hitTestEdge(c.temp(), pt)) |ei| {
                        d.selected_edge = ei;
                        d.selected = null;
                        d.synced_edge = null;
                        c.requestFrame();
                    } else {
                        d.selected_edge = null;
                        d.cam_anim = .{};
                        d.drag = .{ .node = null, .last = pt };
                    }
                } else if (d.find(e.target)) |_| {
                    d.selected = e.target;
                    d.selected_edge = null;
                    d.synced_node = null;
                    d.inspector_scroll = 0;
                    d.cam_anim = .{};
                    d.drag = .{ .node = e.target, .last = pt };
                }
            },
            .move => |pt| {
                if (d.wiring != null) {
                    d.wiring.?.cursor_screen = pt;
                    c.requestFrame();
                } else if (e.dragging) d.moveDrag(pt);
            },
            .up => |pt| {
                if (d.wiring) |wire| {
                    // Check if dropped onto any node's input port or node body
                    const wpt = d.screenToWorld(pt);
                    for (d.nodes.items) |node| {
                        if (eq(u8, node.id, wire.from_node)) continue;
                        const in_pt = Point{ .x = @floatCast(node.x), .y = @as(f32, @floatCast(node.y)) + 58 };
                        const dx = wpt.x - in_pt.x;
                        const dy = wpt.y - in_pt.y;
                        const nr = rect(@floatCast(node.x), @floatCast(node.y), width, nodeHeight(node));
                        if (dx * dx + dy * dy <= 28 * 28 or nr.contains(wpt)) {
                            _ = try d.addEdge(s.allocator, wire.from_node, wire.from_port, node.id);
                            break;
                        }
                    }
                    d.wiring = null;
                    c.requestFrame();
                } else {
                    d.moveDrag(pt);
                    d.drag = null;
                }
            },
            .blur => {
                d.drag = null;
                d.middle = null;
                d.wiring = null;
                d.minimap_drag = false;
            },
            .key => |key| {
                const canvas_focused = e.target == canvas_id or d.find(e.target) != null;
                if (canvas_focused) {
                    if (key.code == .enter or key.code == .space) {
                        if (d.find(e.target) != null) {
                            d.selected = e.target;
                            d.selected_edge = null;
                        }
                    } else if ((key.code == .delete or key.code == .backspace) and !d.dsl_mode) {
                        if (d.deleteSelected()) c.requestFrame();
                    } else if (@backingInt(key.code) == 'D' and key.mods.primary() and !d.dsl_mode) {
                        if (try d.duplicateSelectedNode(s.allocator)) c.requestFrame();
                    } else if (@backingInt(key.code) == '0' and key.mods.primary() and !d.dsl_mode) {
                        d.animateFit(c);
                    } else if (@backingInt(key.code) == '1' and key.mods.primary() and !d.dsl_mode) {
                        d.animateResetView(c);
                    }
                }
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
            d.cam_anim = .{};
        } else if (d.middle) |last| {
            d.cam_anim = .{};
            d.pan_x += pt.x - last.x;
            d.pan_y += pt.y - last.y;
        } else return false;
        d.middle = if (event == .pointer_up) null else pt;
        c.requestFrame();
        return true;
    }
};

fn barycenterY(nodes: []const p.DAGNode, pred_indices: []const usize, self_idx: usize) f64 {
    if (pred_indices.len == 0) return nodes[self_idx].y;
    var sum: f64 = 0;
    for (pred_indices) |pi| sum += nodes[pi].y;
    return sum / @as(f64, @floatFromInt(pred_indices.len));
}

pub fn nodeId(key: []const u8) u64 {
    return g.itemId(g.id("dag.node"), key);
}
pub fn outPortId(key: []const u8, port_index: usize) u64 {
    return g.w.childId(g.itemId(g.id("dag.outport"), key), port_index);
}
pub fn inPortId(key: []const u8) u64 {
    return g.itemId(g.id("dag.inport"), key);
}

fn outputs(n: p.DAGNode) []const []const u8 {
    if (n.outputs) |out| if (out.len != 0) return out;
    return &.{"next"};
}
pub fn nodeHeight(n: p.DAGNode) f32 {
    return @max(136, 104 + g.num(outputs(n).len) * 22);
}
fn portY(n: p.DAGNode, port: []const u8) f32 {
    for (outputs(n), 0..) |name, i| if (eq(u8, name, port)) return 58 + 22 * g.num(i);
    return 58;
}

// ============================================================================
// Obstacle-Avoiding Orthogonal Manhattan Edge Routing
// ============================================================================

fn segHitsRect(a: Point, b: Point, r: Rect) bool {
    const min_x = @min(a.x, b.x);
    const max_x = @max(a.x, b.x);
    const min_y = @min(a.y, b.y);
    const max_y = @max(a.y, b.y);
    return max_x > r.x and min_x < r.right() and max_y > r.y and min_y < r.bottom();
}

fn polyHitsAny(pts: []const Point, obstacles: []const Rect) bool {
    for (1..pts.len) |i| {
        for (obstacles) |obs| {
            if (segHitsRect(pts[i - 1], pts[i], obs)) return true;
        }
    }
    return false;
}

fn edgeObstructed(nodes: []const p.DAGNode, from_i: usize, to_i: usize, from: p.DAGNode, to: p.DAGNode, from_port: []const u8, back_edge: bool) bool {
    if (back_edge or to.x <= from.x + width - 10) return true;
    const sx: f32 = @as(f32, @floatCast(from.x)) + width;
    const sy: f32 = @as(f32, @floatCast(from.y)) + portY(from, from_port);
    const tx: f32 = @floatCast(to.x);
    const ty: f32 = @as(f32, @floatCast(to.y)) + 58;
    const corridor = rect(@min(sx, tx), @min(sy, ty) - 10, @abs(tx - sx), @abs(ty - sy) + 20);
    for (nodes, 0..) |n, idx| {
        if (idx == from_i or idx == to_i) continue;
        const nr = rect(@floatCast(n.x), @floatCast(n.y), width, nodeHeight(n));
        if (!corridor.intersect(nr).isEmpty()) return true;
    }
    return false;
}

/// Compute an obstacle-avoiding orthogonal Manhattan polyline in world coordinates.
/// Caller owns returned slice.
pub fn routeEdgeManhattan(a: std.mem.Allocator, nodes: []const p.DAGNode, from_i: usize, to_i: usize, from_port: []const u8, back_edge: bool) ![]Point {
    const from = nodes[from_i];
    const to = nodes[to_i];
    const p_start = Point{ .x = @as(f32, @floatCast(from.x)) + width, .y = @as(f32, @floatCast(from.y)) + portY(from, from_port) };
    const p_end = Point{ .x = @floatCast(to.x), .y = @as(f32, @floatCast(to.y)) + 58 };
    const stub: f32 = 26;
    const margin: f32 = 16;
    const sx = p_start.x + stub;
    const tx = p_end.x - stub;

    var obstacles: std.ArrayList(Rect) = .empty;
    defer obstacles.deinit(a);
    var min_y: f32 = @min(p_start.y, p_end.y) - 90;
    var max_y: f32 = @max(p_start.y, p_end.y) + 90;
    for (nodes, 0..) |n, idx| {
        const nr = rect(@floatCast(n.x), @floatCast(n.y), width, nodeHeight(n));
        min_y = @min(min_y, nr.y - 36);
        max_y = @max(max_y, nr.bottom() + 36);
        if (idx == from_i or idx == to_i) continue;
        try obstacles.append(a, nr.outset(.all(margin)));
    }

    // 1. Forward direct 4-point Manhattan path if clear
    if (!back_edge and tx >= sx) {
        const mid_x = (sx + tx) * 0.5;
        const direct = [_]Point{ p_start, .{ .x = mid_x, .y = p_start.y }, .{ .x = mid_x, .y = p_end.y }, p_end };
        if (!polyHitsAny(&direct, obstacles.items)) {
            return a.dupe(Point, &direct);
        }
        // Try alternate vertical channels near obstacle edges
        for (obstacles.items) |obs| {
            for ([_]f32{ obs.x - 4, obs.right() + 4 }) |cand_x| {
                if (cand_x < sx or cand_x > tx) continue;
                const alt = [_]Point{ p_start, .{ .x = cand_x, .y = p_start.y }, .{ .x = cand_x, .y = p_end.y }, p_end };
                if (!polyHitsAny(&alt, obstacles.items)) return a.dupe(Point, &alt);
            }
        }
    }

    // 2. Escape around obstacles via horizontal channel (above or below)
    var best_y = max_y;
    var best_cost: f32 = std.math.inf(f32);
    const cand_ys = [_]f32{ max_y, min_y, max_y + 44, min_y - 44 };
    for (cand_ys) |cy| {
        const path = [_]Point{
            p_start,
            .{ .x = sx, .y = p_start.y },
            .{ .x = sx, .y = cy },
            .{ .x = tx, .y = cy },
            .{ .x = tx, .y = p_end.y },
            p_end,
        };
        if (!polyHitsAny(&path, obstacles.items)) {
            const cost = @abs(cy - p_start.y) + @abs(cy - p_end.y);
            if (cost < best_cost) {
                best_cost = cost;
                best_y = cy;
            }
        }
    }
    const detour = [_]Point{
        p_start,
        .{ .x = sx, .y = p_start.y },
        .{ .x = sx, .y = best_y },
        .{ .x = tx, .y = best_y },
        .{ .x = tx, .y = p_end.y },
        p_end,
    };
    return a.dupe(Point, &detour);
}

fn distToSegSq(pt: Point, a: Point, b: Point) f32 {
    const ab = b.sub(a);
    const len_sq = ab.x * ab.x + ab.y * ab.y;
    if (len_sq < 0.0001) {
        const d = pt.sub(a);
        return d.x * d.x + d.y * d.y;
    }
    const t = std.math.clamp(((pt.x - a.x) * ab.x + (pt.y - a.y) * ab.y) / len_sq, 0, 1);
    const proj = Point{ .x = a.x + t * ab.x, .y = a.y + t * ab.y };
    const d = pt.sub(proj);
    return d.x * d.x + d.y * d.y;
}

const Kind = enum { agent, shell, judge, human_gate };
fn kind(n: p.DAGNode) Kind {
    if (eq(u8, n.kind, "human_gate") or eq(u8, n.kind, "gate") or eq(u8, n.runner, "human")) return .human_gate;
    if (eq(u8, n.kind, "shell") or eq(u8, n.kind, "exec")) return .shell;
    if (eq(u8, n.kind, "judge") or eq(u8, n.kind, "jev")) return .judge;
    return .agent;
}
fn kindLabel(lang: studio.Language, k: Kind) []const u8 {
    return switch (k) {
        .agent => tr(lang, "Agent", "智能体"),
        .shell => tr(lang, "Shell", "命令行"),
        .judge => tr(lang, "Judge", "评审"),
        .human_gate => tr(lang, "Human gate", "人工审批"),
    };
}
fn statusLabel(lang: studio.Language, st: Status) []const u8 {
    return switch (st) {
        .idle => tr(lang, "idle", "空闲"),
        .active => tr(lang, "running", "运行中"),
        .succeeded => tr(lang, "succeeded", "成功"),
        .failed => tr(lang, "failed", "失败"),
        .waiting => tr(lang, "waiting", "等待审批"),
    };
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
    const run = d.execution(n);
    const is_running = run.status == .active;
    const glow_key = g.itemId(g.id("dag.node.glow"), n.id);
    const glow = try c.tweenFade(glow_key, if (is_running) 1.0 else 0.0, 0.20, .easeOutCubic);
    if (r.outset(.all(36 * z)).intersect(d.viewport).isEmpty()) return;
    const key = nodeId(n.id);
    const k = kind(n);
    const accent = kindColor(c, k);
    const tint = statusColor(c, run.status);
    try c.region(key, r, true, .grab);
    const card_rad = 12 * z;
    const breath_pulse: f32 = if (c.scheduler.reduce_motion)
        0.55
    else
        @floatCast(0.5 - 0.5 * @cos(2.0 * std.math.pi * (@mod(c.workbench_time, 2.4) / 2.4)));
    if (glow > 0.005) {
        const glow_col = if (c.palette.run_accent[3] > 0.01) c.palette.run_accent else c.palette.accent;
        const halo_a = (0.30 + 0.22 * breath_pulse + (if (!c.palette.dark) @as(f32, 0.06) else 0)) * glow;
        const ring_a = (0.50 + 0.30 * breath_pulse + (if (!c.palette.dark) @as(f32, 0.08) else 0)) * glow;
        const spread = (1.0 + 3.0 * breath_pulse) * z;
        const halo_r = r.outset(.all(spread));
        const blur_px = (20.0 + 12.0 * breath_pulse) * z * c.scale;
        try c.scene.shadow(c.pixels(halo_r), (card_rad + spread) * c.scale, g.theme.withAlpha(glow_col, halo_a), blur_px * 0.5, c.pixels(r), false);
        try c.border(r.outset(.all(3.0 * z)), card_rad + 3.0 * z, .{ 0, 0, 0, 0 }, g.theme.withAlpha(glow_col, ring_a), 2.0 * z);
        if (is_running and !c.scheduler.reduce_motion and !c.paused()) {
            c.scheduleWake(0.033);
        }
    }
    try c.border(r, card_rad, c.palette.panel_opaque, if (key == d.selected) accent else c.palette.border_strong, if (key == d.selected) 2 else 1);
    try c.box(rect(r.x + 12 * z, r.y, r.w - 24 * z, 3 * z), 1.5 * z, accent);
    try c.icon(switch (k) {
        .agent => .bot,
        .shell => .terminal,
        .judge => .sparkles,
        .human_gate => .shield_check,
    }, rect(r.x + 13 * z, r.y + 13 * z, 22 * z, 22 * z), accent);
    try c.label(rect(r.x + 44 * z, r.y + 5 * z, r.w - 78 * z, 38 * z), g.fallback(n.title, n.id), 17 * z, c.palette.text, false);
    const ring = Point{ .x = r.right() - 19 * z, .y = r.y + 24 * z };
    const ring_pulse: f32 = if (is_running)
        (if (c.window == null) s.pulse(c) else breath_pulse)
    else
        0;
    const radius = (if (is_running) 6 + 2 * ring_pulse else @as(f32, 6)) * z;
    try c.border(rect(ring.x - radius, ring.y - radius, radius * 2, radius * 2), radius, c.palette.panel_opaque, tint, 1.7 * z);
    try g.dot(c, ring, 2.3 * z, tint);
    try c.box(rect(r.x + z, r.y + 43 * z, r.w - 2 * z, z), 0, c.palette.border_subtle);

    // Input port dot + hit region
    const in_pt = Point{ .x = r.x, .y = r.y + 58 * z };
    const port_hit = @max(10, 12 * z);
    try c.region(inPortId(n.id), rect(in_pt.x - port_hit * 0.5, in_pt.y - port_hit * 0.5, port_hit, port_hit), false, .crosshair);
    try g.dot(c, in_pt, 5 * z, accent);
    try c.label(rect(r.x + 13 * z, r.y + 47 * z, 60 * z, 22 * z), tr(s.language, "Input", "输入"), 11 * z, c.palette.text_muted, false);

    // Output port dots + draggable wiring hit regions
    for (outputs(n), 0..) |out, i| {
        const y = r.y + (58 + 22 * g.num(i)) * z;
        const pid = outPortId(n.id, i);
        const out_r = rect(r.right() - port_hit * 0.5, y - port_hit * 0.5, port_hit, port_hit);
        try c.region(pid, out_r, false, .crosshair);
        const hovered = c.hovered == pid;
        try g.dot(c, .{ .x = r.right(), .y = y }, (if (hovered) @as(f32, 6.5) else 5) * z, if (hovered) c.palette.accent else accent);
        try c.label(rect(r.right() - 107 * z, y - 10 * z, 103 * z, 20 * z), out, 11 * z, c.palette.text_muted, true);
    }

    const runtime = g.fallback(n.runner, if (k == .human_gate) tr(s.language, "Human", "人工") else kindLabel(s.language, k));
    const badge = if (n.model.len == 0) runtime else try std.fmt.allocPrint(c.temp(), "{s} / {s}", .{ runtime, n.model });
    try g.pill(c, rect(r.x + 12 * z, r.bottom() - 32 * z, r.w - 100 * z, 22 * z), badge, accent, 11 * z);
    try c.label(rect(r.right() - 80 * z, r.bottom() - 32 * z, 73 * z, 22 * z), statusLabel(s.language, run.status), 11 * z, tint, true);
}

fn syncNodeEditors(d: *State, n: p.DAGNode) !void {
    try d.ed_title.setText(n.title);
    try d.ed_runner.setText(n.runner);
    try d.ed_model.setText(n.model);
    try d.ed_effort.setText(n.effort);
    try d.ed_sandbox.setText(n.sandbox);
    try d.ed_prompt.setText(if (n.prompt.len > 0) n.prompt else n.desc);
    var buf: [32]u8 = undefined;
    try d.ed_timeout.setText(if (n.timeout_sec > 0) try std.fmt.bufPrint(&buf, "{d}", .{n.timeout_sec}) else "");
    try d.ed_max_loops.setText(if (n.max_loops > 0) try std.fmt.bufPrint(&buf, "{d}", .{n.max_loops}) else "");
    try d.ed_join.setText(n.join);
}

fn inspector(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const d = &s.dag;
    const lang = s.language;
    try g.panel(c, r);
    const owner = g.id("dag.inspector");
    const clip = try g.Clip.begin(c, r.inset(.all(3)), owner);
    defer clip.end(c);
    try c.region(owner, r, false, .default);

    const x = r.x + 12;
    const w = r.w - 24;

    // Edge Inspector when an edge is selected
    if (d.selected_edge) |ei| {
        if (ei < d.edges.items.len) {
            const e = &d.edges.items[ei];
            if (d.synced_edge != ei) {
                try d.ed_edge_label.setText(e.label);
                try d.ed_edge_port.setText(e.fromPort);
                d.synced_edge = ei;
            }
            var y = r.y + 12;
            try c.labelWeight(rect(x, y, w, 24), tr(lang, "Edge inspector", "连线属性"), 15.5, .semibold, c.palette.text, false);
            y += 30;
            const route_txt = try std.fmt.allocPrint(c.temp(), "{s} → {s}", .{ e.from, e.to });
            try g.pill(c, rect(x, y, w, 24), route_txt, c.palette.accent, 12);
            y += 34;
            try c.label(rect(x, y, w, 18), tr(lang, "Label", "标签"), 11.5, c.palette.text_muted, false);
            y += 20;
            if ((try g.w.textInput(c, g.id("dag.edge.label"), rect(x, y, w, 28), &d.ed_edge_label, .{ .placeholder = tr(lang, "Edge label", "连线标签"), .font = .{ .px = 12 } })).changed) {
                e.label = try d.intern(s.allocator, d.ed_edge_label.text());
            }
            y += 36;
            try c.label(rect(x, y, w, 18), tr(lang, "Source port", "源端口"), 11.5, c.palette.text_muted, false);
            y += 20;
            if ((try g.w.textInput(c, g.id("dag.edge.port"), rect(x, y, w, 28), &d.ed_edge_port, .{ .placeholder = "next", .font = .{ .px = 12 } })).changed) {
                e.fromPort = try d.intern(s.allocator, d.ed_edge_port.text());
            }
            y += 36;
            const back_res = try g.w.checkbox(c, g.id("dag.edge.back"), rect(x, y, w, 26), e.backEdge, tr(lang, "Back edge (loop)", "回边（循环）"));
            if (back_res.changed) e.backEdge = back_res.checked;
            y += 38;
            if (try g.button(c, g.id("dag.del_entity"), rect(x, y, w, 30), tr(lang, "Delete edge", "删除连线"), .danger)) {
                _ = d.deleteSelected();
                c.requestFrame();
            }
            return;
        }
        d.selected_edge = null;
    }

    const node = d.find(d.selected);
    const gate = if (node) |n| kind(n.*) == .human_gate else false;
    const content_h: f32 = if (d.inspector_tab == .edit) 580 else if (gate) 510 else 420;
    g.wheelOffset(c, owner, &d.inspector_scroll, content_h, r.h);
    var y = r.y + 10 - d.inspector_scroll;
    try c.labelWeight(rect(x, y, w, 24), tr(lang, "Node inspector", "节点检查器"), 15.5, .semibold, c.palette.text, false);
    y += 28;
    const n_ptr = node orelse {
        try c.label(rect(x, y + 8, w, 24), tr(lang, "Select a workflow node or edge", "选择一个工作流节点或连线"), 12.5, c.palette.text_muted, false);
        return;
    };
    const sub = try g.w.segmentedControl(c, g.id("dag.insp.tab"), rect(x, y, w, 26), &.{ tr(lang, "Run", "运行"), tr(lang, "Edit", "编辑") }, @backingInt(d.inspector_tab));
    if (sub.changed) {
        d.inspector_tab = @fromBackingInt(@intCast(sub.index));
        d.inspector_scroll = 0;
        if (d.inspector_tab == .edit) {
            try syncNodeEditors(d, n_ptr.*);
            d.synced_node = d.selected;
        }
        c.requestFrame();
    }
    y += 34;

    if (d.inspector_tab == .edit) {
        if (d.synced_node != d.selected) {
            try syncNodeEditors(d, n_ptr.*);
            d.synced_node = d.selected;
        }
        // Kind selector
        const k_idx: usize = @backingInt(kind(n_ptr.*));
        const k_res = try g.w.segmentedControl(c, g.id("dag.ed.kind"), rect(x, y, w, 26), &.{
            tr(lang, "Agent", "智能体"),
            tr(lang, "Shell", "命令"),
            tr(lang, "Judge", "评审"),
            tr(lang, "Gate", "审批"),
        }, k_idx);
        if (k_res.changed) {
            n_ptr.kind = switch (k_res.index) {
                0 => "agent",
                1 => "shell",
                2 => "judge",
                else => "human_gate",
            };
            if (k_res.index == 3 and (n_ptr.outputs == null or n_ptr.outputs.?.len < 2)) {
                n_ptr.outputs = &.{ "approved", "rejected" };
            }
        }
        y += 32;
        try c.label(rect(x, y, w, 16), tr(lang, "Title", "标题"), 11, c.palette.text_muted, false);
        y += 17;
        if ((try g.w.textInput(c, g.id("dag.ed.title"), rect(x, y, w, 27), &d.ed_title, .{ .placeholder = tr(lang, "Node title", "节点标题"), .font = .{ .px = 12 } })).changed) {
            n_ptr.title = try d.intern(s.allocator, d.ed_title.text());
        }
        y += 32;
        const half = (w - 6) / 2;
        try c.label(rect(x, y, half, 16), tr(lang, "Runner", "执行器"), 11, c.palette.text_muted, false);
        try c.label(rect(x + half + 6, y, half, 16), tr(lang, "Model", "模型"), 11, c.palette.text_muted, false);
        y += 17;
        if ((try g.w.textInput(c, g.id("dag.ed.runner"), rect(x, y, half, 27), &d.ed_runner, .{ .placeholder = "codex", .font = .{ .px = 12 } })).changed) {
            n_ptr.runner = try d.intern(s.allocator, d.ed_runner.text());
        }
        if ((try g.w.textInput(c, g.id("dag.ed.model"), rect(x + half + 6, y, half, 27), &d.ed_model, .{ .placeholder = "default", .font = .{ .px = 12 } })).changed) {
            n_ptr.model = try d.intern(s.allocator, d.ed_model.text());
        }
        y += 32;
        try c.label(rect(x, y, half, 16), tr(lang, "Effort", "推理强度"), 11, c.palette.text_muted, false);
        try c.label(rect(x + half + 6, y, half, 16), tr(lang, "Sandbox", "沙箱"), 11, c.palette.text_muted, false);
        y += 17;
        if ((try g.w.textInput(c, g.id("dag.ed.effort"), rect(x, y, half, 27), &d.ed_effort, .{ .placeholder = "medium", .font = .{ .px = 12 } })).changed) {
            n_ptr.effort = try d.intern(s.allocator, d.ed_effort.text());
        }
        if ((try g.w.textInput(c, g.id("dag.ed.sandbox"), rect(x + half + 6, y, half, 27), &d.ed_sandbox, .{ .placeholder = "auto", .font = .{ .px = 12 } })).changed) {
            n_ptr.sandbox = try d.intern(s.allocator, d.ed_sandbox.text());
        }
        y += 32;
        const third = (w - 8) / 3;
        try c.label(rect(x, y, third, 16), tr(lang, "Timeout(s)", "超时(秒)"), 10.5, c.palette.text_muted, false);
        try c.label(rect(x + third + 4, y, third, 16), tr(lang, "Max loops", "最大循环"), 10.5, c.palette.text_muted, false);
        try c.label(rect(x + 2 * (third + 4), y, third, 16), tr(lang, "Join", "汇聚模式"), 10.5, c.palette.text_muted, false);
        y += 17;
        if ((try g.w.textInput(c, g.id("dag.ed.timeout"), rect(x, y, third, 26), &d.ed_timeout, .{ .placeholder = "0", .font = .{ .px = 11.5 } })).changed) {
            n_ptr.timeout_sec = std.fmt.parseInt(i64, std.mem.trim(u8, d.ed_timeout.text(), " "), 10) catch 0;
        }
        if ((try g.w.textInput(c, g.id("dag.ed.loops"), rect(x + third + 4, y, third, 26), &d.ed_max_loops, .{ .placeholder = "0", .font = .{ .px = 11.5 } })).changed) {
            n_ptr.max_loops = std.fmt.parseInt(i64, std.mem.trim(u8, d.ed_max_loops.text(), " "), 10) catch 0;
        }
        if ((try g.w.textInput(c, g.id("dag.ed.join"), rect(x + 2 * (third + 4), y, third, 26), &d.ed_join, .{ .placeholder = "all", .font = .{ .px = 11.5 } })).changed) {
            n_ptr.join = try d.intern(s.allocator, d.ed_join.text());
        }
        y += 32;
        try c.label(rect(x, y, w, 16), tr(lang, "Prompt / Description", "提示词 / 描述"), 11, c.palette.text_muted, false);
        y += 17;
        if ((try g.w.textArea(c, g.id("dag.ed.prompt"), rect(x, y, w, 92), &d.ed_prompt, .{ .placeholder = tr(lang, "Instructions for this node…", "节点执行指令…"), .font = .{ .px = 12 } })).changed) {
            const txt = try d.intern(s.allocator, d.ed_prompt.text());
            n_ptr.prompt = txt;
            n_ptr.desc = txt;
        }
        y += 100;
        if (try g.button(c, g.id("dag.dup_node"), rect(x, y, half, 28), tr(lang, "Duplicate", "复制节点"), .secondary)) {
            _ = try d.duplicateSelectedNode(s.allocator);
            c.requestFrame();
        }
        if (try g.button(c, g.id("dag.del_entity"), rect(x + half + 6, y, half, 28), tr(lang, "Delete", "删除节点"), .danger)) {
            _ = d.deleteSelected();
            c.requestFrame();
        }
        return;
    }

    // Run tab (keeps dag.launch, dag.terminal, dag.approve, dag.revise visible without scrolling!)
    const n = n_ptr.*;
    const run = d.execution(n);
    const target = studio.NodeTarget{ .node_id = n.id, .run_id = d.run_id };
    try g.pill(c, rect(x, y, @min(108, w), 22), kindLabel(lang, kind(n)), kindColor(c, kind(n)), 11.5);
    y += 28;
    try c.labelWeight(rect(x, y, w, 26), g.fallback(n.title, n.id), 15.5, .semibold, c.palette.text, false);
    y += 28;
    try c.label(rect(x, y, w, 19), g.fallback(n.runner, tr(lang, "Default runtime", "默认运行时")), 12.5, c.palette.text_muted, false);
    y += 20;
    try c.label(rect(x, y, w, 19), g.fallback(n.model, tr(lang, "Default model", "默认模型")), 12.5, c.palette.text_muted, false);
    y += 22;
    try c.label(rect(x, y, w, 22), g.firstLine(g.fallback(n.prompt, n.desc)), 12.5, c.palette.text, false);
    y += 28;
    if (try g.button(c, g.id("dag.launch"), rect(x, y, w, 28), tr(lang, "Launch node", "启动节点"), .secondary)) s.emit(.{ .dag_launch_node = n });
    y += 33;
    if (try g.button(c, g.id("dag.terminal"), rect(x, y, w, 28), tr(lang, "Open terminal", "打开终端"), .subtle)) s.emit(.{ .dag_open_node_terminal = target });
    y += 36;
    try c.box(rect(x, y, w, 1), 0, c.palette.border);
    y += 8;
    try c.labelWeight(rect(x, y, w, 22), tr(lang, "Run output", "运行输出"), 14, .semibold, c.palette.text, false);
    y += 24;
    try c.label(rect(x, y, w, 18), statusLabel(lang, run.status), 12, statusColor(c, run.status), false);
    y += 22;
    try g.outputTail(c, rect(x, y, w, 54), g.fallback(run.output, g.fallback(d.run_summary, tr(lang, "No output yet", "暂无输出"))), c.palette.text_muted);
    y += 60;
    if (gate and run.status == .waiting) {
        if (try g.button(c, g.id("dag.approve"), rect(x, y, w, 29), tr(lang, "Approve", "批准"), .primary)) s.emit(.{ .dag_resolve_gate = .{ .target = target, .port = run.approval_port } });
        y += 35;
        if (try g.button(c, g.id("dag.revise"), rect(x, y, w, 29), tr(lang, "Request revision", "要求修改"), .secondary)) s.emit(.{ .dag_resolve_gate = .{ .target = target, .port = run.revision_port } });
        y += 36;
    }
    if (d.run_id.len > 0 and !d.run_active) {
        const half = (w - 6) / 2;
        if (try g.button(c, g.id("dag.run.resume"), rect(x, y, half, 26), tr(lang, "Resume", "恢复运行"), .subtle)) s.emit(.{ .dag_resume_run = d.run_id });
        if (try g.button(c, g.id("dag.run.delete"), rect(x + half + 6, y, half, 26), tr(lang, "Delete run", "删除记录"), .ghost)) s.emit(.{ .dag_delete_run = d.run_id });
    }
}

const AddPaletteEnv = struct { studio: *studio.StudioState };
fn paintAddNodePalette(c: *g.C, r: Rect) !void {
    const env: *AddPaletteEnv = @ptrCast(@alignCast(c.user_data.?));
    const s = env.studio;
    const d = &s.dag;
    const lang = s.language;
    const inner = r.inset(.all(8));
    try c.labelWeight(rect(inner.x + 4, inner.y, inner.w - 8, 22), tr(lang, "Add Node", "添加节点"), 13, .semibold, c.palette.text, false);
    var y = inner.y + 26;
    const center = d.screenToWorld(.{ .x = d.viewport.x + d.viewport.w * 0.5, .y = d.viewport.y + d.viewport.h * 0.5 });
    const pos = Point{ .x = center.x - width * 0.5, .y = center.y - 68 };

    if (d.node_plugins.len > 0) {
        for (d.node_plugins, 0..) |plug, i| {
            const row = rect(inner.x, y, inner.w, 34);
            const hit = try c.control(g.w.childId(g.id("dag.plugin"), i), row, true);
            if (hit.hovered) try c.box(row, 6, c.palette.surface_hover);
            try c.labelWeight(rect(row.x + 8, row.y + 2, row.w - 16, 17), g.fallback(plug.name, plug.id), 12.5, .medium, c.palette.text, false);
            try c.label(rect(row.x + 8, row.y + 18, row.w - 16, 14), g.fallback(plug.category, plug.runner.kind), 10.5, c.palette.text_muted, false);
            if (hit.clicked) {
                const k_str = if (plug.runner.kind.len > 0) plug.runner.kind else "agent";
                _ = try d.addNode(s.allocator, k_str, g.fallback(plug.name, plug.id), g.fallback(plug.runner.runtime, k_str), plug.id, pos);
                d.add_palette_open = false;
                c.requestFrame();
            }
            y += 36;
        }
    } else {
        const defaults = [_]struct { kind: []const u8, en: []const u8, zh: []const u8, runner: []const u8, icon: g.w.IconId }{
            .{ .kind = "agent", .en = "Agent Task", .zh = "智能体任务", .runner = "codex", .icon = .bot },
            .{ .kind = "shell", .en = "Shell Command", .zh = "Shell 命令", .runner = "shell", .icon = .terminal },
            .{ .kind = "judge", .en = "Evaluator / Judge", .zh = "评审节点", .runner = "claude", .icon = .sparkles },
            .{ .kind = "human_gate", .en = "Human Gate", .zh = "人工审批门", .runner = "human", .icon = .shield_check },
        };
        for (defaults, 0..) |item, i| {
            const row = rect(inner.x, y, inner.w, 32);
            const hit = try c.control(g.w.childId(g.id("dag.defnode"), i), row, true);
            if (hit.hovered) try c.box(row, 6, c.palette.surface_hover);
            try c.icon(item.icon, rect(row.x + 8, row.y + 8, 16, 16), c.palette.accent);
            try c.label(rect(row.x + 30, row.y, row.w - 36, row.h), tr(lang, item.en, item.zh), 12.5, c.palette.text, false);
            if (hit.clicked) {
                _ = try d.addNode(s.allocator, item.kind, tr(lang, item.en, item.zh), item.runner, "", pos);
                d.add_palette_open = false;
                c.requestFrame();
            }
            y += 34;
        }
    }
}

fn paintMinimap(c: *g.C, v: Rect, d: *State) !void {
    if (d.nodes.items.len == 0 or v.w < 420 or v.h < 260) return;
    const mm = rect(v.right() - 126, v.bottom() - 78, 120, 72);
    try c.region(minimap_id, mm, false, .pointer);
    try c.border(mm, 8, g.theme.withAlpha(c.palette.panel_opaque, 0.88), c.palette.border_strong, 1);

    var bounds = rect(@floatCast(d.nodes.items[0].x), @floatCast(d.nodes.items[0].y), width, nodeHeight(d.nodes.items[0]));
    for (d.nodes.items[1..]) |n| bounds = bounds.united(rect(@floatCast(n.x), @floatCast(n.y), width, nodeHeight(n)));
    const pad: f32 = 80;
    const wb = bounds.outset(.all(pad));
    const inner = mm.inset(.all(6));
    const scale = @min(inner.w / @max(1, wb.w), inner.h / @max(1, wb.h));
    const ox = inner.x + (inner.w - wb.w * scale) * 0.5 - wb.x * scale;
    const oy = inner.y + (inner.h - wb.h * scale) * 0.5 - wb.y * scale;

    // Interactive pan from minimap click/drag
    for (c.events.items) |ev| if (ev.target == minimap_id) switch (ev.input) {
        .down, .move => |pt| if (ev.input == .down or d.minimap_drag) {
            d.minimap_drag = true;
            d.cam_anim = .{};
            const world_x = (pt.x - ox) / scale;
            const world_y = (pt.y - oy) / scale;
            d.pan_x = v.w * 0.5 - world_x * d.zoom;
            d.pan_y = v.h * 0.5 - world_y * d.zoom;
            c.requestFrame();
        },
        .up, .blur => d.minimap_drag = false,
        else => {},
    };

    for (d.nodes.items) |n| {
        const nr = rect(ox + @as(f32, @floatCast(n.x)) * scale, oy + @as(f32, @floatCast(n.y)) * scale, @max(4, width * scale), @max(3, nodeHeight(n) * scale));
        try c.box(nr, 2, kindColor(c, kind(n)));
    }
    // Current camera viewport rect inside minimap
    const top_left = d.screenToWorld(.{ .x = v.x, .y = v.y });
    const bot_right = d.screenToWorld(.{ .x = v.right(), .y = v.bottom() });
    const vr = rect(ox + top_left.x * scale, oy + top_left.y * scale, (bot_right.x - top_left.x) * scale, (bot_right.y - top_left.y) * scale).intersect(inner);
    try c.border(vr, 2, g.theme.withAlpha(c.palette.accent, 0.12), c.palette.accent, 1);
}

fn openDSL(d: *State, a: std.mem.Allocator) !void {
    d.dsl_error = "";
    const json_str = try std.json.Stringify.valueAlloc(a, d.workflow, .{ .whitespace = .indent_2 });
    defer a.free(json_str);
    try d.dsl_editor.setText(json_str);
    d.dsl_mode = true;
}

fn paintDSLPane(c: *g.C, v: Rect, s: *studio.StudioState) !void {
    const d = &s.dag;
    const lang = s.language;
    try c.box(v, 0, c.palette.code_bg);
    const bar = rect(v.x + 10, v.y + 8, v.w - 20, 30);
    try c.labelWeight(rect(bar.x, bar.y, @max(0, bar.w - 200), bar.h), tr(lang, "Workflow JSON DSL", "工作流 JSON DSL 编辑器"), 13.5, .semibold, c.palette.text, false);
    if (try g.button(c, g.id("dag.dsl.apply"), rect(bar.right() - 188, bar.y, 110, 28), tr(lang, "Apply DSL", "应用到画布"), .primary)) {
        if (p.parse(p.DagWorkflow, s.allocator, d.dsl_editor.text())) |parsed| {
            defer parsed.deinit();
            // Deep copy parsed workflow strings into d.string_pool before load
            var wf = parsed.value;
            wf.id = try d.intern(s.allocator, wf.id);
            wf.name = try d.intern(s.allocator, wf.name);
            wf.description = try d.intern(s.allocator, wf.description);
            const raw_nodes = wf.nodes orelse &.{};
            const copied_nodes = try c.temp().alloc(p.DAGNode, raw_nodes.len);
            for (raw_nodes, copied_nodes) |rn, *cn| {
                cn.* = rn;
                cn.id = try d.intern(s.allocator, rn.id);
                cn.title = try d.intern(s.allocator, rn.title);
                cn.kind = try d.intern(s.allocator, rn.kind);
                cn.runner = try d.intern(s.allocator, rn.runner);
                cn.model = try d.intern(s.allocator, rn.model);
                cn.effort = try d.intern(s.allocator, rn.effort);
                cn.sandbox = try d.intern(s.allocator, rn.sandbox);
                cn.prompt = try d.intern(s.allocator, rn.prompt);
                cn.desc = try d.intern(s.allocator, rn.desc);
                cn.join = try d.intern(s.allocator, rn.join);
                cn.outputs = null;
            }
            const raw_edges = wf.edges orelse &.{};
            const copied_edges = try c.temp().alloc(p.DAGEdge, raw_edges.len);
            for (raw_edges, copied_edges) |re, *ce| {
                ce.* = re;
                ce.from = try d.intern(s.allocator, re.from);
                ce.fromPort = try d.intern(s.allocator, re.fromPort);
                ce.to = try d.intern(s.allocator, re.to);
                ce.toPort = try d.intern(s.allocator, re.toPort);
                ce.label = try d.intern(s.allocator, re.label);
            }
            wf.nodes = copied_nodes;
            wf.edges = copied_edges;
            try d.load(s.allocator, wf);
            d.dsl_error = "";
            c.requestFrame();
            return;
        } else |_| {
            d.dsl_error = tr(lang, "Invalid workflow JSON syntax", "工作流 JSON 语法无效");
            c.requestFrame();
        }
    }
    if (try g.button(c, g.id("dag.dsl.close"), rect(bar.right() - 72, bar.y, 72, 28), tr(lang, "Close", "关闭"), .ghost)) {
        d.dsl_mode = false;
        c.requestFrame();
        return;
    }
    var ed_top = bar.bottom() + 6;
    if (d.dsl_error.len > 0) {
        try c.label(rect(v.x + 10, ed_top, v.w - 20, 20), d.dsl_error, 12, c.palette.danger, false);
        ed_top += 24;
    }
    _ = try g.w.textArea(c, g.id("dag.dsl.editor"), rect(v.x + 10, ed_top, v.w - 20, @max(40, v.bottom() - ed_top - 10)), &d.dsl_editor, .{ .font = .{ .px = 12, .mono = true } });
}

pub fn paint(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const d = &s.dag;
    const lang = s.language;
    const side = @min(258, @max(176, r.w * 0.25));
    d.viewport = rect(r.x + 10, r.y + 55, @max(0, r.w - side - 30), @max(0, r.h - 66));
    if (d.fit_pending and !d.viewport.isEmpty()) {
        d.fit();
        d.fit_pending = false;
    }
    if (!d.dsl_mode) try d.input(c, s);
    d.stepCameraAnim(c);

    // Top Header Toolbar
    const right = r.right() - 12;
    const run_btn_w: f32 = 88;
    const save_btn_w: f32 = 68;
    const dsl_btn_w: f32 = 46;
    const add_btn_w: f32 = if (lang == .zh_CN) 72 else 78;
    const icon_s: f32 = 28;
    var rx = right;

    const run_r = rect(rx - run_btn_w, r.y + 10, run_btn_w, 30);
    const run_btn = try g.w.button(c, g.id("dag.run"), run_r, .{
        .label = if (d.run_active) tr(lang, "Cancel", "取消") else tr(lang, "Run", "运行"),
        .variant = if (d.run_active) .secondary else .primary,
        .leading = if (d.run_active) .stop else .play,
        .disabled = d.nodes.items.len == 0,
    });
    if (run_btn.clicked) s.emit(if (d.run_active) .{ .dag_cancel_run = d.run_id } else .{ .dag_start_run = d.workflow });
    rx = run_r.x - 6;

    const save_r = rect(rx - save_btn_w, r.y + 10, save_btn_w, 30);
    if (try g.button(c, g.id("dag.save"), save_r, tr(lang, "Save", "保存"), .secondary)) s.emit(.{ .dag_save_workflow = d.workflow });
    rx = save_r.x - 6;

    const dsl_r = rect(rx - dsl_btn_w, r.y + 10, dsl_btn_w, 30);
    if ((try g.w.button(c, g.id("dag.dsl"), dsl_r, .{ .label = "DSL", .variant = if (d.dsl_mode) .accent_pill else .subtle })).clicked) {
        if (d.dsl_mode) d.dsl_mode = false else try openDSL(d, s.allocator);
        c.requestFrame();
    }
    rx = dsl_r.x - 6;

    const center = Point{ .x = d.viewport.x + d.viewport.w / 2, .y = d.viewport.y + d.viewport.h / 2 };
    const fit_r = rect(rx - icon_s, r.y + 11, icon_s, icon_s);
    if (try g.iconButton(c, g.id("dag.fit"), fit_r, .maximize, tr(lang, "Fit to view", "适应画布"))) d.animateFit(c);
    rx = fit_r.x - 3;

    const zin_r = rect(rx - icon_s, r.y + 11, icon_s, icon_s);
    if (try g.iconButton(c, g.id("dag.zoom.in"), zin_r, .zoom_in, tr(lang, "Zoom in", "放大"))) d.animateZoomAt(c, center, 1.2);
    rx = zin_r.x - 3;

    const zout_r = rect(rx - icon_s, r.y + 11, icon_s, icon_s);
    if (try g.iconButton(c, g.id("dag.zoom.out"), zout_r, .zoom_out, tr(lang, "Zoom out", "缩小"))) d.animateZoomAt(c, center, 1.0 / 1.2);
    rx = zout_r.x - 5;

    const layout_r = rect(rx - icon_s, r.y + 11, icon_s, icon_s);
    if (try g.iconButton(c, g.id("dag.layout"), layout_r, .layers, tr(lang, "Auto-layout", "自动布局"))) {
        const prev_pan_x = d.pan_x;
        const prev_pan_y = d.pan_y;
        const prev_zoom = d.zoom;
        try d.autoLayout(s.allocator);
        const target_pan_x = d.pan_x;
        const target_pan_y = d.pan_y;
        const target_zoom = d.zoom;
        d.pan_x = prev_pan_x;
        d.pan_y = prev_pan_y;
        d.zoom = prev_zoom;
        d.animateCameraTo(c, target_pan_x, target_pan_y, target_zoom);
        c.requestFrame();
    }
    rx = layout_r.x - 3;

    const val_r = rect(rx - icon_s, r.y + 11, icon_s, icon_s);
    if (try g.iconButton(c, g.id("dag.validate"), val_r, .shield_check, tr(lang, "Validate workflow", "校验工作流"))) {
        d.validation.deinit(s.allocator);
        d.validation = try d.validate(s.allocator);
        d.validation_open = true;
        c.requestFrame();
    }
    rx = val_r.x - 3;

    const ortho_r = rect(rx - icon_s, r.y + 11, icon_s, icon_s);
    if ((try g.w.iconButton(c, g.id("dag.ortho"), ortho_r, .git_fork, .{ .active = d.orthogonal_edges, .tooltip = tr(lang, "Orthogonal routing", "正交连线") })).clicked) {
        d.orthogonal_edges = !d.orthogonal_edges;
        c.requestFrame();
    }
    rx = ortho_r.x - 5;

    const add_r = rect(rx - add_btn_w, r.y + 10, add_btn_w, 30);
    if ((try g.w.button(c, g.id("dag.add_node"), add_r, .{ .variant = if (d.add_palette_open) .accent_pill else .subtle, .leading = .plus, .label = tr(lang, "Node", "节点") })).clicked) {
        d.add_palette_open = !d.add_palette_open;
        c.requestFrame();
    }
    rx = add_r.x - 6;

    // Left: Workflow title / switcher + New / Delete workflow + Run History switcher
    var lx = r.x + 12;
    if (d.workflows.len > 0) {
        const wf_w = @min(190, @max(110, (rx - lx) * 0.45));
        const wf_labels = try c.temp().alloc([]const u8, d.workflows.len);
        var cur_wf: usize = 0;
        for (d.workflows, wf_labels, 0..) |wf, *lbl, i| {
            lbl.* = g.fallback(wf.name, wf.id);
            if (eq(u8, wf.id, d.workflow.id)) cur_wf = i;
        }
        const pick = try g.w.dropdown(c, g.id("dag.wf.select"), rect(lx, r.y + 10, wf_w, 30), wf_labels, cur_wf, &d.wf_menu_open);
        if (pick.changed and pick.index < d.workflows.len) s.emit(.{ .dag_select_workflow = d.workflows[pick.index].id });
        lx += wf_w + 4;
        if (lx + 60 < rx) {
            if (try g.iconButton(c, g.id("dag.wf.new"), rect(lx, r.y + 11, icon_s, icon_s), .plus, tr(lang, "New workflow", "新建工作流"))) {
                s.emit(.{ .dag_create_workflow = tr(lang, "New workflow", "新建工作流") });
            }
            lx += icon_s + 2;
            const is_builtin = cur_wf < d.workflows.len and d.workflows[cur_wf].builtin;
            if ((try g.w.iconButton(c, g.id("dag.wf.del"), rect(lx, r.y + 11, icon_s, icon_s), .trash, .{ .disabled = is_builtin, .tooltip = tr(lang, "Delete workflow", "删除工作流") })).clicked and !is_builtin) {
                s.emit(.{ .dag_delete_workflow = d.workflow.id });
            }
            lx += icon_s + 6;
        }
    } else {
        const title_w = @max(80, rx - lx - (if (d.run_history.len > 0) @as(f32, 136) else 0));
        try g.title(c, rect(lx, r.y + 8, title_w, 34), .workflow_dag, g.fallback(d.workflow.name, tr(lang, "Workflow studio", "工作流编辑器")));
        lx += title_w + 6;
    }

    if (d.run_history.len > 0 and rx - lx >= 110) {
        const rh_w = @min(156, rx - lx - 4);
        const r_labels = try c.temp().alloc([]const u8, d.run_history.len);
        var cur_r: usize = 0;
        for (d.run_history, r_labels, 0..) |rec, *lbl, i| {
            lbl.* = try std.fmt.allocPrint(c.temp(), "{s} ({s})", .{ rec.id[0..@min(10, rec.id.len)], rec.state });
            if (eq(u8, rec.id, d.run_id)) cur_r = i;
        }
        const rpick = try g.w.dropdown(c, g.id("dag.run.history"), rect(lx, r.y + 10, rh_w, 30), r_labels, cur_r, &d.run_menu_open);
        if (rpick.changed and rpick.index < d.run_history.len) s.emit(.{ .dag_select_run = d.run_history[rpick.index].id });
    }

    if (d.add_palette_open) {
        var env = AddPaletteEnv{ .studio = s };
        const prev_ud = c.user_data;
        c.user_data = &env;
        defer c.user_data = prev_ud;
        const count = if (d.node_plugins.len > 0) d.node_plugins.len else 4;
        _ = try g.w.popover(c, g.id("dag.add_palette"), add_r, .{ .w = 220, .h = 40 + g.num(count) * 36 }, &d.add_palette_open, paintAddNodePalette);
    }

    // Canvas or DSL pane
    if (d.dsl_mode) {
        try paintDSLPane(c, d.viewport, s);
    } else {
        const v = d.viewport;
        const clip = try g.Clip.begin(c, v, canvas_id);
        defer clip.end(c);
        try c.region(canvas_id, v, true, .grab);
        try c.box(v, 0, c.palette.bg2);
        var step = 28 * d.zoom;
        while (step < 18) step *= 2;
        const grid_ink = g.theme.mix(c.palette.bg2, c.palette.text_muted, 0.14);
        var y = v.y + @mod(d.pan_y, step);
        while (y < v.bottom()) : (y += step) try c.box(rect(v.x, y, v.w, 1), 0, grid_ink);
        var x = v.x + @mod(d.pan_x, step);
        while (x < v.right()) : (x += step) try c.box(rect(x, v.y, 1, v.h), 0, grid_ink);

        for (d.edges.items, 0..) |e, ei| {
            const from_i = d.findIndexById(e.from) orelse continue;
            const to_i = d.findIndexById(e.to) orelse continue;
            const from = d.nodes.items[from_i];
            const to = d.nodes.items[to_i];
            const is_sel = d.selected_edge == ei;
            const ink = if (is_sel) c.palette.accent else statusColor(c, d.execution(from).status);
            const use_ortho = d.orthogonal_edges or edgeObstructed(d.nodes.items, from_i, to_i, from, to, e.fromPort, e.backEdge);
            if (use_ortho) {
                const world_pts = try routeEdgeManhattan(c.temp(), d.nodes.items, from_i, to_i, e.fromPort, e.backEdge);
                const screen_pts = try c.temp().alloc(Point, world_pts.len);
                for (world_pts, screen_pts) |wp, *sp| sp.* = d.worldToScreen(wp);
                try g.orthoEdge(c, screen_pts, d.zoom, ink, is_sel);
                const lbl = if (e.label.len > 0) e.label else if (!eq(u8, e.fromPort, "next")) e.fromPort else "";
                if (lbl.len > 0 and screen_pts.len >= 2) {
                    const mid = screen_pts[screen_pts.len / 2];
                    const lw = @min(110, 14 + g.num(lbl.len) * 6.2) * d.zoom;
                    try g.pill(c, rect(mid.x - lw * 0.5, mid.y - 10 * d.zoom, lw, 18 * d.zoom), lbl, ink, 10 * d.zoom);
                }
            } else {
                const a = d.worldToScreen(.{ .x = @as(f32, @floatCast(from.x)) + width, .y = @as(f32, @floatCast(from.y)) + portY(from, e.fromPort) });
                const b = d.worldToScreen(.{ .x = @floatCast(to.x), .y = @as(f32, @floatCast(to.y)) + 58 });
                try g.edge(c, a, b, d.zoom, ink);
                const lbl = if (e.label.len > 0) e.label else if (!eq(u8, e.fromPort, "next")) e.fromPort else "";
                if (lbl.len > 0) {
                    const mid = Point{ .x = (a.x + b.x) * 0.5, .y = (a.y + b.y) * 0.5 };
                    const lw = @min(110, 14 + g.num(lbl.len) * 6.2) * d.zoom;
                    try g.pill(c, rect(mid.x - lw * 0.5, mid.y - 9 * d.zoom, lw, 18 * d.zoom), lbl, ink, 10 * d.zoom);
                }
            }
        }

        // Live interactive wiring preview
        if (d.wiring) |wire| {
            const a = d.worldToScreen(wire.start_world);
            try g.edge(c, a, wire.cursor_screen, d.zoom, c.palette.accent);
        }

        for (d.nodes.items) |n| try drawNode(c, s, n);
        if (d.nodes.items.len == 0) try c.label(v, tr(lang, "No workflow nodes", "暂无工作流节点"), 16, c.palette.text_muted, true);

        // Validation banner overlay inside viewport top
        if (d.validation_open) {
            const b_h: f32 = if (d.validation.ok) 34 else @min(96, 30 + g.num(d.validation.issues.items.len) * 18);
            const vr = rect(v.x + 12, v.y + 10, @min(460, v.w - 24), b_h);
            const bg = if (d.validation.ok) c.palette.success_surface else c.palette.danger_surface;
            const bd = if (d.validation.ok) c.palette.success else c.palette.danger;
            try c.border(vr, 9, bg, g.theme.withAlpha(bd, 0.5), 1);
            const hdr = if (d.validation.ok)
                tr(lang, "Workflow is valid", "工作流校验通过")
            else
                try std.fmt.allocPrint(c.temp(), "{s} ({d})", .{ tr(lang, "Validation issues", "校验发现问题"), d.validation.issues.items.len });
            try c.labelWeight(rect(vr.x + 10, vr.y + 5, vr.w - 40, 22), hdr, 12.5, .semibold, bd, false);
            if (try g.iconButton(c, g.id("dag.val.close"), rect(vr.right() - 28, vr.y + 4, 24, 24), .x, tr(lang, "Dismiss", "关闭"))) {
                d.validation_open = false;
                c.requestFrame();
            }
            for (d.validation.issues.items, 0..) |msg, ii| {
                if (ii >= 3) break;
                try c.label(rect(vr.x + 12, vr.y + 28 + g.num(ii) * 18, vr.w - 24, 17), msg, 11.5, c.palette.text, false);
            }
        }

        try paintMinimap(c, v, d);
    }

    try inspector(c, rect(right - side, r.y + 55, side, @max(0, r.h - 66)), s);
}
