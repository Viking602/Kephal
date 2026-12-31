const std = @import("std");
const ui = @import("ui");
const core = @import("core");
const p = @import("app").protocol;
const g = @import("drawing.zig");
const studio = @import("mod.zig");
const attention = @import("dag_attention.zig");
const route = @import("dag_route.zig");
const tr = studio.tr;
const Point = g.Point;
const Rect = g.Rect;
const rect = g.rect;
const Editor = core.editor_core.EditorCore;
const eq = std.mem.eql;
const width: f32 = 264;
pub const canvas_id = g.id("dag.viewport");
pub const minimap_id = g.id("dag.minimap");

pub const Status = enum { idle, active, succeeded, failed, waiting, cancelled };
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

const PluginField = enum { name, category, version, description, inputs, outputs, filename };
const plugin_fields = [_]PluginField{ .name, .category, .version, .description, .inputs, .outputs, .filename };
pub const PluginCommand = enum { create, test_run, delete };

pub const State = struct {
    workflow: p.DagWorkflow = .{},
    workflows: []const p.WorkflowMeta = &.{},
    node_plugins: []const p.NodePlugin = &.{},
    /// Borrowed each frame from the GUI catalog for the node inspector pick lists.
    runtimes: []const p.RuntimeInfo = &.{},
    providers: []const p.ProviderConfig = &.{},
    /// True only when a Jev provider is configured & enabled AND the user opted into DAG Judge.
    jev_dag_enabled: bool = false,
    nodes: std.ArrayList(p.DAGNode) = .empty,
    edges: std.ArrayList(p.DAGEdge) = .empty,
    string_pool: std.ArrayList([]u8) = .empty,
    snapshot_runs: std.ArrayList(NodeRun) = .empty,
    run_history: []const p.DAGRunRecord = &.{},
    run_id: []const u8 = "",
    run_active: bool = false,
    run_summary: []const u8 = "",
    /// The pending possible_timeout of the last applied snapshot, and the
    /// run of that snapshot ("" after a run list reply, which is newer).
    attention: ?p.DAGRunAttention = null,
    attention_run: []const u8 = "",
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
    editor_page: usize = 0,
    lead_agent: usize = 0,
    lead_menu: bool = false,
    goal: Editor,
    launch_flow: ?*const fn (?*anyopaque, p.DagWorkflow, []const u8, []const u8) void = null,
    page_reveal: g.PageReveal = .{},
    plugin_selection: ?u64 = null,
    plugin_scroll: f32 = 0,
    plugin_script: Editor,
    plugin_search: Editor,
    plugin_form: [plugin_fields.len]Editor,
    plugin_json: Editor,
    plugin_section: usize = 0,
    plugin_code_mode: usize = 0,
    plugin_form_scroll: f32 = 0,
    plugin_json_error: bool = false,
    plugin_command: ?*const fn (?*anyopaque, PluginCommand, p.NodePlugin) void = null,
    save_plugin: ?*const fn (?*anyopaque, p.NodePlugin) void = null,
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
    pick_open: [@typeInfo(Pick).@"enum".field_names.len]bool = @splat(false),
    ed_prompt: Editor,
    ed_timeout: Editor,
    ed_soft_timeout: Editor,
    ed_wf_soft_timeout: Editor,
    /// False until the workflow soft timeout editor shows the loaded value.
    wf_synced: bool = false,
    ed_max_loops: Editor,
    ed_join: Editor,
    ed_edge_label: Editor,
    ed_edge_port: Editor,

    pub fn init(a: std.mem.Allocator) !State {
        var form: [plugin_fields.len]Editor = undefined;
        var initialized: usize = 0;
        errdefer for (form[0..initialized]) |*editor| editor.deinit();
        for (&form) |*editor| {
            editor.* = try Editor.init(a, .{ .multiline = false });
            initialized += 1;
        }
        var manifest = try Editor.init(a, .{});
        errdefer manifest.deinit();
        var goal = try Editor.init(a, .{ .multiline = false });
        errdefer goal.deinit();
        var plugin_script = try Editor.init(a, .{});
        errdefer plugin_script.deinit();
        var plugin_search = try Editor.init(a, .{ .multiline = false });
        errdefer plugin_search.deinit();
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
        var ed_soft_timeout = try Editor.init(a, .{ .multiline = false });
        errdefer ed_soft_timeout.deinit();
        var ed_wf_soft_timeout = try Editor.init(a, .{ .multiline = false });
        errdefer ed_wf_soft_timeout.deinit();
        var ed_max_loops = try Editor.init(a, .{ .multiline = false });
        errdefer ed_max_loops.deinit();
        var ed_join = try Editor.init(a, .{ .multiline = false });
        errdefer ed_join.deinit();
        var ed_edge_label = try Editor.init(a, .{ .multiline = false });
        errdefer ed_edge_label.deinit();
        return .{
            .dsl_editor = dsl_editor,
            .goal = goal,
            .plugin_form = form,
            .plugin_json = manifest,
            .plugin_script = plugin_script,
            .plugin_search = plugin_search,
            .ed_title = ed_title,
            .ed_runner = ed_runner,
            .ed_model = ed_model,
            .ed_effort = ed_effort,
            .ed_sandbox = ed_sandbox,
            .ed_prompt = ed_prompt,
            .ed_timeout = ed_timeout,
            .ed_soft_timeout = ed_soft_timeout,
            .ed_wf_soft_timeout = ed_wf_soft_timeout,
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
        for (&d.plugin_form) |*editor| editor.deinit();
        d.plugin_json.deinit();
        d.goal.deinit();
        d.plugin_script.deinit();
        d.plugin_search.deinit();
        d.ed_title.deinit();
        d.ed_runner.deinit();
        d.ed_model.deinit();
        d.ed_effort.deinit();
        d.ed_sandbox.deinit();
        d.ed_prompt.deinit();
        d.ed_timeout.deinit();
        d.ed_soft_timeout.deinit();
        d.ed_wf_soft_timeout.deinit();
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
        // A reload of the shown workflow (after a save or a daemon event) keeps
        // the selected node and the camera.
        const reload = workflow.id.len != 0 and std.mem.eql(u8, workflow.id, d.workflow.id);
        const keep_selected: ?u64 = if (reload) blk: {
            const sel = d.selected orelse break :blk null;
            for (source_nodes) |n| if (nodeId(n.id) == sel) break :blk sel;
            break :blk null;
        } else null;
        d.nodes.deinit(a);
        d.edges.deinit(a);
        d.nodes = next_nodes;
        d.edges = next_edges;
        d.workflow = workflow;
        d.workflow.nodes = d.nodes.items;
        d.workflow.edges = d.edges.items;
        d.selected = keep_selected orelse if (d.nodes.items.len != 0) nodeId(d.nodes.items[0].id) else null;
        d.selected_edge = null;
        d.synced_node = null;
        d.synced_edge = null;
        d.drag = null;
        d.middle = null;
        d.wiring = null;
        if (!reload) {
            d.cam_anim = .{};
            d.fit_pending = true;
        }
        d.runs = &.{};
        d.run_id = "";
        d.run_active = false;
        d.run_summary = "";
        d.attention = null;
        d.attention_run = "";
        d.wf_synced = false;
        d.inspector_scroll = 0;
        d.dsl_mode = false;
        d.validation_open = false;
    }

    /// Project a protocol DAGRunSnapshot into the canvas run state.
    pub fn applyRunSnapshot(d: *State, a: std.mem.Allocator, snap: p.DAGRunSnapshot) !void {
        d.run_id = snap.run.id;
        d.run_summary = snap.run.summary;
        d.run_active = std.ascii.eqlIgnoreCase(snap.run.state, "running") or std.ascii.eqlIgnoreCase(snap.run.state, "waiting") or std.ascii.eqlIgnoreCase(snap.run.state, "waiting_human");
        d.snapshot_runs.clearRetainingCapacity();
        for (snap.nodes orelse &.{}) |nr| {
            const st: Status = if (std.ascii.eqlIgnoreCase(nr.state, "running") or std.ascii.eqlIgnoreCase(nr.state, "ready"))
                .active
            else if (std.ascii.eqlIgnoreCase(nr.state, "succeeded") or std.ascii.eqlIgnoreCase(nr.state, "completed") or std.ascii.eqlIgnoreCase(nr.state, "done"))
                .succeeded
            else if (std.ascii.eqlIgnoreCase(nr.state, "failed") or std.ascii.eqlIgnoreCase(nr.state, "error"))
                .failed
            else if (std.ascii.eqlIgnoreCase(nr.state, "cancelled") or std.ascii.eqlIgnoreCase(nr.state, "canceled"))
                .cancelled
            else if (std.ascii.eqlIgnoreCase(nr.state, "waiting") or std.ascii.eqlIgnoreCase(nr.state, "waiting_human") or std.ascii.eqlIgnoreCase(nr.state, "blocked"))
                .waiting
            else if (std.ascii.eqlIgnoreCase(nr.state, "cancelled") or std.ascii.eqlIgnoreCase(nr.state, "canceled"))
                .cancelled
            else
                .idle;
            // A possible timeout shows its hint on the node until someone confirms.
            const asks = if (snap.attention) |att| std.mem.eql(u8, att.node_id, nr.node_id) else false;
            try d.snapshot_runs.append(a, .{
                .node_id = nr.node_id,
                .status = st,
                .output = if (asks) snap.attention.?.hint else nr.last_summary,
            });
        }
        d.runs = d.snapshot_runs.items;
        d.attention = snap.attention;
        d.attention_run = snap.run.id;
        if (snap.attention) |att| d.run_summary = att.hint;
    }

    /// The pending possible_timeout of a run, from the newest source.
    pub fn attentionFor(d: *const State, run_id: []const u8) ?p.DAGRunAttention {
        return attention.forRun(d.attention_run, d.attention, d.run_history, run_id);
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
        d.zoom = std.math.clamp(zoom, 0.38, 1.85);
        const shift = pt.sub(d.worldToScreen(world));
        d.pan_x += shift.x;
        d.pan_y += shift.y;
    }
    fn computeFit(d: *const State) ?struct { pan_x: f32, pan_y: f32, zoom: f32 } {
        if (d.nodes.items.len == 0 or d.viewport.w <= 72 or d.viewport.h <= 72) return null;
        var bounds: Rect = .{};
        for (d.nodes.items) |n| bounds = bounds.united(rect(@floatCast(n.x), @floatCast(n.y), width, nodeHeight(n)));
        if (masterBounds(d)) |master| bounds = bounds.united(master);
        const zoom = std.math.clamp(@min((d.viewport.w - 72) / @max(1, bounds.w), (d.viewport.h - 72) / @max(1, bounds.h)), 0.38, 1.85);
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
        const clamped_zoom = std.math.clamp(target_zoom, 0.38, 1.85);
        const same = @abs(clamped_zoom - d.zoom) < 0.001 and @abs(target_pan_x - d.pan_x) < 0.5 and @abs(target_pan_y - d.pan_y) < 0.5;
        if (same or c.paused() or c.instant_transition) {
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
        const next_zoom = std.math.clamp(base_zoom * factor, 0.38, 1.85);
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
            c.animate();
        }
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
        const is_gate = eq(u8, kind_str, "human_gate") or eq(u8, kind_str, "gate");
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
        const er = try edgeRoutes(d, a, null);
        for (er.routes, er.owners) |rt, ei| {
            for (rt.pts[0 .. rt.pts.len - 1], rt.pts[1..]) |p0, p1| {
                if (distToSegSq(screen_pt, d.worldToScreen(p0), d.worldToScreen(p1)) <= 64) return ei;
            }
        }
        return null;
    }

    fn input(d: *State, c: *g.C, s: *studio.StudioState) !void {
        var zoom_moved = false;
        var zoom_trackpad = false;
        var zoom_ended = false;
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
                        const in_pt = Point{ .x = @floatCast(node.x), .y = @as(f32, @floatCast(node.y)) + 56 };
                        const dx = wpt.x - in_pt.x;
                        const dy = wpt.y - in_pt.y;
                        const nr = rect(@floatCast(node.x), @floatCast(node.y), width, nodeHeight(node));
                        if (dx * dx + dy * dy <= 34 * 34 or nr.contains(wpt)) {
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
            .scroll => |v| if (e.target == canvas_id) {
                const prev_zoom = d.zoom;
                d.zoomAt(v.at, d.zoom * @exp(std.math.clamp(-v.dy / 360, -3, 3)));
                if (@abs(d.zoom - prev_zoom) > 0.0001) zoom_moved = true;
                if (v.source == .trackpad) zoom_trackpad = true;
            },
            .end_trackpad => if (e.target == canvas_id) {
                zoom_ended = true;
            },
            else => {},
        };
        try c.holdScrollCadence(canvas_id, zoom_moved, zoom_trackpad, zoom_ended);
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
fn isRoot(d: *const State, n: p.DAGNode) bool {
    for (d.edges.items) |edge| if (!edge.backEdge and !eq(u8, edge.from, edge.to) and eq(u8, n.id, edge.to)) return false;
    return true;
}
fn masterBounds(d: *const State) ?Rect {
    if (d.run_id.len == 0 or d.nodes.items.len == 0) return null;
    var left = d.nodes.items[0].x;
    var sum: f32 = 0;
    var roots: usize = 0;
    for (d.nodes.items) |n| {
        left = @min(left, n.x);
        if (isRoot(d, n)) {
            sum += @as(f32, @floatCast(n.y)) + nodeHeight(n) / 2;
            roots += 1;
        }
    }
    const first = d.nodes.items[0];
    const center = if (roots != 0) sum / g.num(roots) else @as(f32, @floatCast(first.y)) + nodeHeight(first) / 2;
    return rect(@as(f32, @floatCast(left)) - width - 108, @round(center - 74), width, 148);
}
pub fn nodeHeight(n: p.DAGNode) f32 {
    return @max(148, 94 + 24 * g.num(outputs(n).len));
}
fn portY(n: p.DAGNode, port: []const u8) f32 {
    const ports = outputs(n);
    const index = for (ports, 0..) |name, i| {
        if (eq(u8, name, port)) break i;
    } else 0;
    return 66 + (g.num(index) + 0.5) / g.num(ports.len) * @max(20, nodeHeight(n) - 98);
}

const EdgeRoutes = struct {
    routes: []const route.Route,
    /// owners[i] is the index in State.edges of routes[i].
    owners: []const usize,
};

/// Routes every edge whose two nodes exist. With a UI context the routes
/// also get label boxes; hit tests pass null.
fn edgeRoutes(d: *const State, a: std.mem.Allocator, c: ?*g.C) !EdgeRoutes {
    const boxes = try a.alloc(Rect, d.nodes.items.len);
    for (d.nodes.items, boxes) |n, *b| b.* = rect(@floatCast(n.x), @floatCast(n.y), width, nodeHeight(n));
    var ends: std.ArrayList(route.End) = .empty;
    var owners: std.ArrayList(usize) = .empty;
    for (d.edges.items, 0..) |e, ei| {
        const from_i = d.findIndexById(e.from) orelse continue;
        const to_i = d.findIndexById(e.to) orelse continue;
        const from = d.nodes.items[from_i];
        const to = d.nodes.items[to_i];
        const lbl = edgeLabel(e);
        const label_w: f32 = if (c != null and lbl.len > 0)
            @min(route.label_max_w, (try c.?.text.measure(lbl, .{ .px = route.label_px * c.?.scale }, 0)).width / c.?.scale + 18)
        else
            0;
        try ends.append(a, .{
            .from = from_i,
            .to = to_i,
            .start = .{ .x = @as(f32, @floatCast(from.x)) + width, .y = @as(f32, @floatCast(from.y)) + portY(from, e.fromPort) },
            .end = .{ .x = @floatCast(to.x), .y = @as(f32, @floatCast(to.y)) + 56 },
            .back = e.backEdge,
            .label_w = label_w,
        });
        try owners.append(a, ei);
    }
    return .{ .routes = try route.routeAll(a, boxes, ends.items, d.orthogonal_edges), .owners = owners.items };
}

fn edgeLabel(e: p.DAGEdge) []const u8 {
    return if (e.label.len > 0) e.label else if (!eq(u8, e.fromPort, "next")) e.fromPort else "";
}

/// An opaque backing cuts the edge line under the text. A floating label
/// sits on top of the nodes and uses the panel color.
fn paintEdgeLabel(c: *g.C, d: *const State, box: Rect, text: []const u8, ink: g.Color, floating: bool) !void {
    const at = d.worldToScreen(.{ .x = box.x, .y = box.y });
    const r = rect(at.x, at.y, box.w * d.zoom, box.h * d.zoom);
    try c.box(r, r.h / 2, if (floating) c.palette.panel_opaque else c.palette.bg2);
    try g.pill(c, r, text, ink, route.label_px * d.zoom);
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
    return switch (p.dagExecution(n.kind, n.runner)) {
        .agent => .agent,
        .shell => .shell,
        .judge => .judge,
        .human => .human_gate,
    };
}

fn displayRunner(n: p.DAGNode) []const u8 {
    const resolved = p.dagRunner(n.kind, n.runner, "");
    return if (kind(n) == .agent or (kind(n) == .judge and !isJevRunner(resolved))) n.runner else resolved;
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
        .cancelled => tr(lang, "cancelled", "已取消"),
    };
}
fn statusColor(c: *g.C, status: Status) g.Color {
    return switch (status) {
        .idle => c.palette.text_subtle,
        .active => c.palette.run_accent,
        .succeeded => c.palette.success,
        .failed => c.palette.danger,
        .waiting => c.palette.warning,
        // The run sidebar shows a cancelled run in the same subtle ink.
        .cancelled => c.palette.text_subtle,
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

fn drawPolylineFlowDot(c: *g.C, pts: []const Point, zoom: f32, ink: g.Color, phase: f32) !void {
    if (pts.len < 2) return;
    var total_len: f32 = 0;
    for (pts[0 .. pts.len - 1], pts[1..]) |a, b| {
        const dx = b.x - a.x;
        const dy = b.y - a.y;
        total_len += @sqrt(dx * dx + dy * dy);
    }
    if (total_len < 4) return;
    var target = total_len * std.math.clamp(phase, 0, 1);
    for (pts[0 .. pts.len - 1], pts[1..]) |a, b| {
        const dx = b.x - a.x;
        const dy = b.y - a.y;
        const seg = @sqrt(dx * dx + dy * dy);
        if (target <= seg or seg < 0.001) {
            const frac = if (seg > 0.001) std.math.clamp(target / seg, 0, 1) else 0;
            const pt = Point{ .x = a.x + dx * frac, .y = a.y + dy * frac };
            try g.dot(c, pt, 5.5 * zoom, g.theme.withAlpha(ink, 0.28));
            try g.dot(c, pt, 3.0 * zoom, ink);
            return;
        }
        target -= seg;
    }
}

fn drawNode(c: *g.C, s: *studio.StudioState, n: p.DAGNode) !void {
    const d = &s.dag;
    const z = d.zoom;
    const at = d.worldToScreen(.{ .x = @floatCast(n.x), .y = @floatCast(n.y) });
    const r = rect(at.x, at.y, width * z, nodeHeight(n) * z);
    const run = d.execution(n);
    const is_running = s.host_connected and run.status == .active and (d.run_id.len == 0 or d.run_active);
    const glow: f32 = if (is_running) 1 else 0;
    if (r.outset(.all(36 * z)).intersect(d.viewport).isEmpty()) return;
    const key = nodeId(n.id);
    const k = kind(n);
    const accent = kindColor(c, k);
    const tint = statusColor(c, run.status);
    try c.region(key, r, true, .grab);
    const is_hovered = c.hovered == key;
    const hover_t = try c.tween(g.itemId(g.id("dag.node.hover"), n.id), if (is_hovered) 1.0 else 0.0, 0.14, .softEase);
    const card_rad = 12 * z;
    const breath_pulse: f32 = if (c.scheduler.reduce_motion)
        0.55
    else
        @floatCast(0.5 - 0.5 * @cos(2.0 * std.math.pi * (@mod(c.workbench_time, 2.4) / 2.4)));
    if (hover_t > 0.01 and glow <= 0.005) {
        var sq = c.pixels(r);
        sq[1] += (3.0 + 2.0 * hover_t) * z * c.scale;
        try c.scene.shadow(sq, card_rad * c.scale, g.theme.withAlpha(accent, 0.14 * hover_t), (9.0 + 4.0 * hover_t) * z * c.scale, c.pixels(r), false);
    }
    if (glow > 0.005) {
        const glow_col = if (c.palette.run_accent[3] > 0.01) c.palette.run_accent else c.palette.accent;
        const halo_a = (0.30 + 0.22 * breath_pulse + (if (!c.palette.dark) @as(f32, 0.06) else 0)) * glow;
        const ring_a = (0.50 + 0.30 * breath_pulse + (if (!c.palette.dark) @as(f32, 0.08) else 0)) * glow;
        const spread = (1.0 + 3.0 * breath_pulse) * z;
        const halo_r = r.outset(.all(spread));
        const blur_px = (20.0 + 12.0 * breath_pulse) * z * c.scale;
        try c.scene.shadow(c.pixels(halo_r), (card_rad + spread) * c.scale, g.theme.withAlpha(glow_col, halo_a), blur_px * 0.5, c.pixels(r), false);
        try c.border(r.outset(.all(3.0 * z)), card_rad + 3.0 * z, .{ 0, 0, 0, 0 }, g.theme.withAlpha(glow_col, ring_a), 2.0 * z);
        if (!c.paused()) c.animate();
    }
    const fill = if (!c.palette.dark) g.theme.hex(0xFFFFFF) else if (c.palette.preset == .graphite) g.theme.mix(c.palette.panel_opaque, g.theme.hex(0x2A2A30), 0.35) else g.theme.mix(c.palette.panel_opaque, g.theme.hex(0x26224A), 0.22);
    const node_bd = if (key == d.selected) accent else g.theme.mix(c.palette.border_strong, accent, hover_t * 0.65);
    try c.border(r, card_rad, fill, node_bd, if (key == d.selected) 2 else 1 + 0.5 * hover_t);
    {
        try c.scene.pushClip(c.pixels(r), card_rad * c.scale);
        defer c.scene.popClip() catch unreachable;
        const head = c.pixels(rect(r.x, r.y, r.w, 38 * z));
        try c.scene.gradient(head, 0, false, .{ head[0], 0, head[0] + head[2], 0 }, &.{ .{ .at = 0, .color = g.theme.withAlpha(accent, if (c.palette.dark) 0.10 else 0.08) }, .{ .at = 1, .color = g.theme.withAlpha(accent, 0.02) } });
        try c.box(rect(r.x, r.y, r.w, 2.5 * z), 0, g.theme.withAlpha(accent, 0.92));
    }
    try c.icon(switch (k) {
        .agent => .bot,
        .shell => .terminal,
        .judge => .sparkles,
        .human_gate => .shield_check,
    }, rect(r.x + 13 * z, r.y + 9 * z, 20 * z, 20 * z), accent);
    try c.labelWeight(rect(r.x + 44 * z, r.y, r.w - 78 * z, 38 * z), g.fallback(n.title, n.id), 12.5 * z, g.w.numericWeight(640), c.palette.text, false);
    const ring = Point{ .x = r.right() - 19 * z, .y = r.y + 19 * z };
    const ring_pulse: f32 = if (is_running)
        breath_pulse
    else
        0;
    const radius = (if (is_running) 6 + 2 * ring_pulse else @as(f32, 6)) * z;
    try c.border(rect(ring.x - radius, ring.y - radius, radius * 2, radius * 2), radius, c.palette.panel_opaque, tint, 1.7 * z);
    try g.dot(c, ring, 2.3 * z, tint);
    try c.box(rect(r.x + z, r.y + 38 * z, r.w - 2 * z, z), 0, g.theme.dividerColor(c.palette));

    // Input port dot + hit region
    const in_pt = Point{ .x = r.x, .y = r.y + 56 * z };
    const port_hit = 30 * z;
    try c.region(inPortId(n.id), rect(in_pt.x - port_hit * 0.5, in_pt.y - port_hit * 0.5, port_hit, port_hit), false, .crosshair);
    try g.dot(c, in_pt, 5.5 * z, accent);
    try c.label(rect(r.x + 13 * z, r.y + 47 * z, 60 * z, 22 * z), tr(s.language, "Input", "输入"), 11.5 * z, c.palette.text_muted, false);

    // Output port dots + draggable wiring hit regions
    for (outputs(n), 0..) |out, i| {
        const y = r.y + portY(n, out) * z;
        const pid = outPortId(n.id, i);
        const out_r = rect(r.right() - port_hit * 0.5, y - port_hit * 0.5, port_hit, port_hit);
        try c.region(pid, out_r, false, .crosshair);
        const hovered = c.hovered == pid;
        try g.dot(c, .{ .x = r.right(), .y = y }, (if (hovered) @as(f32, 6.5) else 5.5) * z, if (hovered) c.palette.accent else accent);
        try c.label(rect(r.right() - 107 * z, y - 10 * z, 103 * z, 20 * z), out, 11.5 * z, c.palette.text_muted, true);
    }

    const runtime = g.fallback(displayRunner(n), if (k == .human_gate) tr(s.language, "Human", "人工") else kindLabel(s.language, k));
    const badge = if (n.model.len == 0) runtime else try std.fmt.allocPrint(c.temp(), "{s} / {s}", .{ runtime, n.model });
    try g.pill(c, rect(r.x + 12 * z, r.bottom() - 32 * z, r.w - 100 * z, 22 * z), badge, accent, 11.5 * z);
    try c.label(rect(r.right() - 80 * z, r.bottom() - 32 * z, 73 * z, 22 * z), statusLabel(s.language, run.status), 11.5 * z, tint, true);
}

fn resetJevModel(d: *State, n: *p.DAGNode, was_jev: bool) !void {
    if (was_jev == isJevNode(n.*)) return;
    n.model = "";
    try d.ed_model.setText("");
    d.pick_open[@backingInt(Pick.model)] = false;
}

fn setNodeKind(d: *State, n: *p.DAGNode, next: Kind) !void {
    // The kind selector only creates ordinary judges. Jev is an explicit
    // runner choice, including when a legacy shell or gate masked it.
    const had_jev = std.ascii.eqlIgnoreCase(n.kind, "jev") or isJevRunner(n.runner);
    if (isJevRunner(n.runner)) n.runner = "";
    n.kind = switch (next) {
        .agent => "agent",
        .shell => "shell",
        .judge => "judge",
        .human_gate => "gate",
    };
    // A stale runner can override the new kind in the workflow engine.
    if (kind(n.*) != next) n.runner = "";
    try resetJevModel(d, n, had_jev);
    try d.ed_runner.setText(displayRunner(n.*));
    d.pick_open = @splat(false);
    if (next == .human_gate and (n.outputs == null or n.outputs.?.len < 2)) {
        n.outputs = &.{ "approved", "rejected" };
    }
}

fn syncNodeEditors(d: *State, n: p.DAGNode) !void {
    try d.ed_title.setText(n.title);
    try d.ed_runner.setText(displayRunner(n));
    try d.ed_model.setText(n.model);
    try d.ed_effort.setText(n.effort);
    try d.ed_sandbox.setText(n.sandbox);
    d.pick_open = @splat(false);
    try d.ed_prompt.setText(if (n.prompt.len > 0) n.prompt else n.desc);
    var buf: [32]u8 = undefined;
    try d.ed_timeout.setText(if (n.timeout_sec > 0) try std.fmt.bufPrint(&buf, "{d}", .{n.timeout_sec}) else "");
    try d.ed_max_loops.setText(if (n.max_loops > 0) try std.fmt.bufPrint(&buf, "{d}", .{n.max_loops}) else "");
    try d.ed_soft_timeout.setText(attention.format(&buf, n.agent_soft_timeout_sec));
    try d.ed_join.setText(n.join);
}

const Pick = enum { runner, model, effort, sandbox };

/// The lead agents of the launch capsule. A node without a runner runs on the
/// lead agent (daemon dag/engine.zig startJob).
const lead_agents = [_][]const u8{ "claude", "codex", "agy", "pi", "dim", "opencode" };

/// The node sandbox modes that the daemon names (daemon/src/sandbox/launch.zig NodeSandbox).
const sandbox_modes = [_][]const u8{ "readonly", "blackboard", "container", "host" };

/// The pick lists of the node inspector. Models follow the runner and efforts follow the model.
const Picks = struct { runners: []const []const u8, models: []const []const u8, efforts: []const []const u8 };

const isJevRunner = p.isJevRunner;

fn isJevNode(n: p.DAGNode) bool {
    return isJevRunner(p.dagRunner(n.kind, n.runner, ""));
}

fn runtimeKey(raw: []const u8) []const u8 {
    if (isJevRunner(raw)) return "jev";
    return g.fallback(p.canonicalRuntimeId(raw), raw);
}

fn addPick(a: std.mem.Allocator, list: *std.ArrayList([]const u8), value: []const u8) !void {
    if (value.len == 0) return;
    for (list.items) |item| if (eq(u8, item, value)) return;
    try list.append(a, value);
}

/// Values of the probed runtimes and the enabled custom providers, with the
/// rules of the workbench model catalog.
fn nodePicks(a: std.mem.Allocator, d: *const State) !Picks {
    var runners: std.ArrayList([]const u8) = .empty;
    var models: std.ArrayList([]const u8) = .empty;
    var efforts: std.ArrayList([]const u8) = .empty;
    var chosen: ?[]const []const u8 = null;
    const typed_raw = try d.ed_runner.dupeRange(.{ .start = 0, .end = d.ed_runner.textLen() }, a);
    const typed = std.mem.trim(u8, typed_raw, " \t");
    const runner = runtimeKey(p.dagRunner("", typed, lead_agents[d.lead_agent]));
    const model_raw = try d.ed_model.dupeRange(.{ .start = 0, .end = d.ed_model.textLen() }, a);
    const model = std.mem.trim(u8, model_raw, " \t");
    for (d.runtimes) |rt| {
        const id = runtimeKey(g.fallback(rt.ID, rt.Name));
        if (rt.Available) try addPick(a, &runners, id);
        if (!std.ascii.eqlIgnoreCase(id, runner)) continue;
        for (rt.Models orelse &.{}) |m| {
            try addPick(a, &models, m.id);
            for (m.efforts orelse &.{}) |level| try addPick(a, &efforts, level);
            const hit = if (model.len == 0) m.is_default else eq(u8, m.id, model) or eq(u8, m.resolved_id, model);
            if (hit) chosen = m.efforts orelse &.{};
        }
    }
    if (d.jev_dag_enabled) {
        try addPick(a, &runners, "jev");
    }
    if (isJevRunner(runner)) {
        if (d.jev_dag_enabled) {
            for (d.providers) |prov| {
                if (!prov.enabled or !p.isJevApi(prov.api)) continue;
                for (prov.models orelse &.{}) |m| {
                    if (!m.enabled or m.id.len == 0) continue;
                    const qualified = try std.fmt.allocPrint(a, "{s}/{s}", .{ prov.id, m.id });
                    try addPick(a, &models, qualified);
                }
            }
        }
        return .{ .runners = runners.items, .models = models.items, .efforts = &.{} };
    }
    for (d.providers) |prov| {
        if (!prov.enabled or p.isJevApi(prov.api) or std.ascii.eqlIgnoreCase(runner, "agy")) continue;
        for (p.providerAgents(prov)) |agent| {
            if (std.ascii.eqlIgnoreCase(runtimeKey(agent), runner)) break;
        } else continue;
        for (prov.models orelse &.{}) |m| {
            if (!m.enabled or m.is_group or m.id.len == 0) continue;
            if (m.agents) |allowed| if (allowed.len > 0) {
                for (allowed) |agent| {
                    if (std.ascii.eqlIgnoreCase(runtimeKey(agent), runner)) break;
                } else continue;
            };
            const qualified = try std.fmt.allocPrint(a, "{s}/{s}", .{ prov.id, m.id });
            try addPick(a, &models, qualified);
            for (m.efforts orelse &.{}) |level| try addPick(a, &efforts, level);
            if (eq(u8, qualified, model) or eq(u8, m.id, model)) chosen = m.efforts orelse &.{};
        }
    }
    return .{ .runners = runners.items, .models = models.items, .efforts = chosen orelse efforts.items };
}

/// A node text field with a pick list under `row`. Typing stays free and a
/// pick replaces the text. Returns the text after a change.
fn pickField(c: *g.C, d: *State, comptime field: Pick, r: Rect, row: Rect, placeholder: []const u8, options: []const []const u8) !?[]const u8 {
    const key = "dag.ed." ++ @tagName(field);
    const ed = &@field(d, "ed_" ++ @tagName(field));
    const open = &d.pick_open[@backingInt(field)];
    var changed = (try g.w.textInput(c, g.id(key), r, ed, .{ .placeholder = placeholder, .font = .{ .px = 12 }, .trailing_inset = 18 })).changed;
    const button = rect(r.right() - 24, r.y + (r.h - 20) / 2, 20, 20);
    if ((try g.w.iconButton(c, g.id(key ++ ".pick"), button, .chevron_down, .{ .active = open.*, .disabled = options.len == 0 })).clicked) open.* = !open.*;
    const text = std.mem.trim(u8, ed.text(), " \t");
    const current = for (options, 0..) |o, i| {
        if (eq(u8, o, text)) break i;
    } else std.math.maxInt(usize);
    const pick = try g.w.contextMenu(c, g.id(key ++ ".menu"), row, options, current, open);
    if (pick.changed) {
        try ed.setText(options[pick.index]);
        changed = true;
    }
    return if (changed) ed.text() else null;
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
            try c.labelWeight(rect(x, y, @max(0, w - 28), 24), tr(lang, "Edge inspector", "连线属性"), 13.5, .semibold, c.palette.text, false);
            if (try g.iconButton(c, g.id("dag.insp.close"), rect(x + w - 24, y, 24, 24), .x, tr(lang, "Close", "关闭"))) {
                d.selected_edge = null;
                c.requestFrame();
                return;
            }
            y += 30;
            const route_txt = try std.fmt.allocPrint(c.temp(), "{s} → {s}", .{ e.from, e.to });
            try g.pill(c, rect(x, y, w, 24), route_txt, c.palette.accent, 11.5);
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
    const node_att = if (node) |n| if (d.attentionFor(d.run_id)) |att| eq(u8, att.node_id, n.id) else false else false;
    const base_h: f32 = if (node == null) 160 else if (d.inspector_tab == .edit) 630 else if (gate) 510 else 420;
    const content_h = base_h + (if (node_att and d.inspector_tab == .run) @as(f32, 40) else 0);
    g.wheelOffset(c, owner, &d.inspector_scroll, content_h, r.h);
    var y = r.y + 10 - d.inspector_scroll;
    try c.labelWeight(rect(x, y, @max(0, w - 28), 24), tr(lang, "Node inspector", "节点检查器"), 13.5, .semibold, c.palette.text, false);
    if (node != null and try g.iconButton(c, g.id("dag.insp.close"), rect(x + w - 24, y, 24, 24), .x, tr(lang, "Close", "关闭"))) {
        d.selected = null;
        c.requestFrame();
        return;
    }
    y += 28;
    const n_ptr = node orelse {
        try c.label(rect(x, y + 8, w, 24), tr(lang, "Select a workflow node or edge", "选择一个工作流节点或连线"), 12.5, c.palette.text_muted, false);
        try workflowSettings(c, x, y + 44, w, s);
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
        if (k_res.changed) try setNodeKind(d, n_ptr, @fromBackingInt(@intCast(k_res.index)));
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
        var picks = try nodePicks(c.temp(), d);
        if (try pickField(c, d, .runner, rect(x, y, half, 27), rect(x, y, w, 27), "codex", picks.runners)) |text| {
            const was_jev = isJevNode(n_ptr.*);
            if (std.ascii.eqlIgnoreCase(n_ptr.kind, "jev") and !isJevRunner(text)) n_ptr.kind = "judge";
            n_ptr.runner = try d.intern(s.allocator, text);
            try resetJevModel(d, n_ptr, was_jev);
            picks = try nodePicks(c.temp(), d);
        }
        if (try pickField(c, d, .model, rect(x + half + 6, y, half, 27), rect(x, y, w, 27), "default", picks.models)) |text| n_ptr.model = try d.intern(s.allocator, text);
        y += 32;
        try c.label(rect(x, y, half, 16), tr(lang, "Effort", "推理强度"), 11, c.palette.text_muted, false);
        try c.label(rect(x + half + 6, y, half, 16), tr(lang, "Sandbox", "沙箱"), 11, c.palette.text_muted, false);
        y += 17;
        if (try pickField(c, d, .effort, rect(x, y, half, 27), rect(x, y, w, 27), "medium", picks.efforts)) |text| n_ptr.effort = try d.intern(s.allocator, text);
        if (try pickField(c, d, .sandbox, rect(x + half + 6, y, half, 27), rect(x, y, w, 27), "auto", &sandbox_modes)) |text| n_ptr.sandbox = try d.intern(s.allocator, text);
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
        if (kind(n_ptr.*) == .judge and isJevNode(n_ptr.*) and !d.jev_dag_enabled) {
            try c.label(rect(x, y, w, 28), tr(lang, "Enable Jev DAG judge in Settings > Model Providers first.", "请先在「设置 → 模型供应商」配置 Jev 并手动开启 DAG 评审。"), 11, c.palette.warning, false);
            y += 32;
        }
        // Agent and judge nodes run an agent turn, so a soft timeout applies (Jev runs in ms).
        if ((kind(n_ptr.*) == .agent or kind(n_ptr.*) == .judge) and !isJevNode(n_ptr.*)) {
            if (try attention.paintField(c, attention.node_field_id, x, y, w, &d.ed_soft_timeout, lang, tr(lang, "Soft timeout (min)", "软超时（分钟）"))) |sec| n_ptr.agent_soft_timeout_sec = sec;
            y += 50;
        }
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
    try c.labelWeight(rect(x, y, w, 26), g.fallback(n.title, n.id), 13.5, .semibold, c.palette.text, false);
    y += 28;
    try c.label(rect(x, y, w, 19), g.fallback(displayRunner(n), tr(lang, "Default runtime", "默认运行时")), 12.5, c.palette.text_muted, false);
    y += 20;
    try c.label(rect(x, y, w, 19), g.fallback(n.model, tr(lang, "Default model", "默认模型")), 12.5, c.palette.text_muted, false);
    y += 22;
    try c.label(rect(x, y, w, 22), g.firstLine(g.fallback(n.prompt, n.desc)), 12.5, c.palette.text, false);
    y += 28;
    if (isJevNode(n)) {
        try c.label(rect(x, y, w, 28), tr(lang, "Run Jev in a workflow", "请在工作流中运行 Jev"), 12, c.palette.text_muted, false);
    } else if (try g.button(c, g.id("dag.launch"), rect(x, y, w, 28), tr(lang, "Launch node", "启动节点"), .secondary)) s.emit(.{ .dag_launch_node = n });
    y += 33;
    if (try g.button(c, g.id("dag.terminal"), rect(x, y, w, 28), tr(lang, "Open terminal", "打开终端"), .subtle)) s.emit(.{ .dag_open_node_terminal = target });
    y += 36;
    try c.divider(rect(x, y, w, 1));
    y += 8;
    try c.labelWeight(rect(x, y, w, 22), tr(lang, "Run output", "运行输出"), 12.5, .medium, c.palette.text, false);
    y += 24;
    try c.label(rect(x, y, w, 18), statusLabel(lang, run.status), 12, statusColor(c, run.status), false);
    y += 22;
    try g.outputTail(c, rect(x, y, w, 54), g.fallback(run.output, g.fallback(d.run_summary, tr(lang, "No output yet", "暂无输出"))), c.palette.text_muted);
    y += 60;
    if (node_att) y += try attention.paintNodeButtons(c, x, y, w, s, target);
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

/// Workflow fields that apply to all nodes. They show while no node is selected.
fn workflowSettings(c: *g.C, x: f32, y0: f32, w: f32, s: *studio.StudioState) !void {
    const d = &s.dag;
    const lang = s.language;
    if (!d.wf_synced) {
        var buf: [32]u8 = undefined;
        try d.ed_wf_soft_timeout.setText(attention.format(&buf, d.workflow.agent_soft_timeout_sec));
        d.wf_synced = true;
    }
    var y = y0;
    try c.divider(rect(x, y, w, 1));
    y += 10;
    try c.labelWeight(rect(x, y, w, 22), tr(lang, "Workflow settings", "工作流设置"), 12.5, .medium, c.palette.text, false);
    y += 28;
    if (try attention.paintField(c, attention.workflow_field_id, x, y, w, &d.ed_wf_soft_timeout, lang, tr(lang, "Agent soft timeout (min)", "智能体软超时（分钟）"))) |sec| d.workflow.agent_soft_timeout_sec = sec;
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
            if (hit.hovered) try c.box(row, 8, g.w.glassHoverBg(c.palette));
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
        const defaults = [_]struct { kind: []const u8, en: []const u8, zh: []const u8, runner: []const u8, icon: g.w.IconId, require_jev: bool = false }{
            .{ .kind = "agent", .en = "Agent Task", .zh = "智能体任务", .runner = "codex", .icon = .bot },
            .{ .kind = "shell", .en = "Shell Command", .zh = "Shell 命令", .runner = "shell", .icon = .terminal },
            .{ .kind = "judge", .en = "Evaluator / Judge", .zh = "评审节点", .runner = "claude", .icon = .sparkles },
            .{ .kind = "judge", .en = "Jev System-1 Judge", .zh = "Jev 决策评审节点", .runner = "jev", .icon = .sparkles, .require_jev = true },
            .{ .kind = "gate", .en = "Human Gate", .zh = "人工审批门", .runner = "human", .icon = .shield_check },
        };
        for (defaults, 0..) |item, i| {
            if (item.require_jev and !d.jev_dag_enabled) continue;
            const row = rect(inner.x, y, inner.w, 32);
            const hit = try c.control(g.w.childId(g.id("dag.defnode"), i), row, true);
            if (hit.hovered) try c.box(row, 8, g.w.glassHoverBg(c.palette));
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
    const mm = rect(v.right() - 182, v.bottom() - 118, 168, 104);
    try c.region(minimap_id, mm, false, .pointer);
    try c.border(mm, 8, g.theme.withAlpha(c.palette.panel_opaque, 0.88), c.palette.border_strong, 1);

    var bounds = rect(@floatCast(d.nodes.items[0].x), @floatCast(d.nodes.items[0].y), width, nodeHeight(d.nodes.items[0]));
    for (d.nodes.items[1..]) |n| bounds = bounds.united(rect(@floatCast(n.x), @floatCast(n.y), width, nodeHeight(n)));
    if (masterBounds(d)) |master| bounds = bounds.united(master);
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

    if (masterBounds(d)) |master| {
        try c.box(rect(ox + master.x * scale, oy + master.y * scale, master.w * scale, master.h * scale), 2, c.palette.accent);
    }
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
                if (rn.outputs) |outs| {
                    const out_copy = try c.temp().alloc([]const u8, outs.len);
                    for (outs, out_copy) |o, *dst| dst.* = try d.intern(s.allocator, o);
                    cn.outputs = out_copy;
                } else cn.outputs = null;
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

fn pluginField(d: *State, field: PluginField) *Editor {
    return &d.plugin_form[@backingInt(field)];
}
fn loadPluginForm(d: *State, c: *g.C, plug: p.NodePlugin) !void {
    try pluginField(d, .name).setText(plug.name);
    try pluginField(d, .category).setText(plug.category);
    try pluginField(d, .description).setText(plug.description);
    try pluginField(d, .version).setText(plug.version);
    try pluginField(d, .filename).setText(plug.script_name);
    try pluginField(d, .inputs).setText(try std.mem.join(c.temp(), ", ", plug.inputs orelse &.{}));
    try pluginField(d, .outputs).setText(try std.mem.join(c.temp(), ", ", plug.outputs orelse &.{}));
    try d.plugin_script.setText(plug.script_body);
}
fn pluginPorts(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |raw| {
        const port = std.mem.trim(u8, raw, " \t");
        if (port.len > 0) try list.append(a, port);
    }
    return list.items;
}
fn pluginDraft(d: *State, c: *g.C) !?p.NodePlugin {
    const parsed = std.json.parseFromSlice(p.NodePlugin, c.temp(), d.plugin_json.text(), .{ .ignore_unknown_fields = true }) catch {
        d.plugin_json_error = true;
        return null;
    };
    d.plugin_json_error = false;
    var plug = parsed.value;
    if (d.plugin_code_mode == 0) {
        plug.name = pluginField(d, .name).text();
        plug.category = pluginField(d, .category).text();
        plug.description = pluginField(d, .description).text();
        plug.version = pluginField(d, .version).text();
        plug.inputs = try pluginPorts(c.temp(), pluginField(d, .inputs).text());
        plug.outputs = try pluginPorts(c.temp(), pluginField(d, .outputs).text());
        plug.script_name = pluginField(d, .filename).text();
        plug.script_body = d.plugin_script.text();
    }
    return plug;
}
fn pluginSchema(c: *g.C, r: Rect, s: *studio.StudioState, readonly: bool) !void {
    const d = &s.dag;
    try c.labelWeight(rect(r.x + 14, r.y, r.w - 28, 42), tr(s.language, "Declarative Schema & Sandbox", "节点声明、沙盒与参数"), 12.5, .semibold, c.palette.text, false);
    try c.divider(rect(r.x, r.y + 41, r.w, 1));
    const body = r.inset(.{ .top = 42 });
    const owner = g.id("dag.plugin.form");
    const clip = try g.Clip.begin(c, body, owner);
    defer clip.end(c);
    try c.region(owner, body, false, .default);
    g.wheelOffset(c, owner, &d.plugin_form_scroll, 6 * 58 + 36, body.h);
    var y = body.y + 12 - d.plugin_form_scroll;
    const captions = [_][]const u8{ tr(s.language, "Name", "名称"), tr(s.language, "Category", "类别"), tr(s.language, "Version", "版本"), tr(s.language, "Description", "描述"), tr(s.language, "Inputs", "输入端口"), tr(s.language, "Outputs", "输出端口") };
    for (plugin_fields[0..6], captions) |field, caption| {
        try c.labelWeight(rect(r.x + 14, y, r.w - 28, 18), caption, 11.5, .medium, c.palette.text_muted, false);
        _ = try g.w.textInput(c, g.w.childId(owner, @backingInt(field)), rect(r.x + 14, y + 21, r.w - 28, 28), pluginField(d, field), .{ .font = .{ .px = 12 }, .read_only = readonly });
        y += 58;
    }
}
fn pluginActions(c: *g.C, header: Rect, s: *studio.StudioState, plug: p.NodePlugin) !void {
    const d = &s.dag;
    const gap: f32 = g.w.ControlMetrics.glass_gap;
    const del_r = rect(header.right() - 8 - 28, header.y + 7, 28, 28);
    const save_r = rect(del_r.x - gap - 58, header.y + 7, 58, 28);
    const test_r = rect(save_r.x - gap - 28, header.y + 7, 28, 28);
    const test_button = try g.w.iconButton(c, g.id("dag.plugin.test"), test_r, .play, .{ .tooltip = tr(s.language, "Test", "试跑"), .disabled = d.plugin_command == null });
    const save = try g.w.button(c, g.id("dag.plugin.save"), save_r, .{ .label = tr(s.language, "Save", "保存"), .variant = .primary, .disabled = plug.builtin or d.save_plugin == null });
    const del = try g.w.iconButton(c, g.id("dag.plugin.delete"), del_r, .trash, .{ .tooltip = tr(s.language, "Delete", "删除"), .disabled = plug.builtin or d.plugin_command == null });
    if (save.clicked or test_button.clicked) if (try pluginDraft(d, c)) |draft| {
        if (save.clicked) d.save_plugin.?(s.action_context, draft) else d.plugin_command.?(s.action_context, .test_run, draft);
    };
    if (del.clicked) d.plugin_command.?(s.action_context, .delete, plug);
}
fn nodeEditor(c: *g.C, r: Rect, s: *studio.StudioState) !void {
    const d = &s.dag;
    const lw = @min(r.w * 0.45, if (r.w < 760) @as(f32, 176) else if (r.w < 1040) @as(f32, 208) else 248);
    const rail = rect(r.x, r.y, lw, r.h);
    try c.box(rail, 0, g.theme.surfaceFor(c.palette, .rail));
    try c.divider(rect(rail.right() - 1, rail.y, 1, rail.h));
    try c.divider(rect(rail.x, rail.y + 41, rail.w, 1));
    const new_label = tr(s.language, "New", "新建");
    const text_width = (try c.text.measure(new_label, .{ .px = 12.5 * c.scale, .weight = .semibold }, 0)).width / c.scale;
    const new_width = @min(lw * 0.5, @max(78, @ceil(text_width + 44)));
    const new_rect = rect(rail.right() - 8 - new_width, rail.y + 7, new_width, 28);
    if ((try g.w.button(c, g.id("dag.plugin.new"), new_rect, .{ .leading = .plus, .label = new_label, .variant = .primary, .disabled = d.plugin_command == null })).clicked) d.plugin_command.?(s.action_context, .create, .{});
    try c.labelWeight(rect(rail.x + 12, rail.y, @max(0, new_rect.x - rail.x - 18), 42), tr(s.language, "Node Plugins", "节点插件库"), 12.5, .semibold, c.palette.text, false);
    const p_search_r = rect(rail.x + 10, rail.y + 50, lw - 20, 28);
    _ = try g.w.textInput(c, g.id("dag.plugin.search"), p_search_r, &d.plugin_search, .{ .placeholder = tr(s.language, "Filter plugins…", "筛选节点插件…"), .font = .{ .px = 12 }, .leading_inset = 20 });
    try c.icon(.search, rect(p_search_r.x + 8, p_search_r.y + 7.5, 13, 13), c.palette.icon_muted);
    const list = rail.inset(.{ .top = 84, .left = 8, .right = 8 });
    var selected: ?p.NodePlugin = null;
    var clicked: ?p.NodePlugin = null;
    {
        const owner = g.id("dag.plugins");
        const clip = try g.Clip.begin(c, list, owner);
        defer clip.end(c);
        try c.region(owner, list, false, .default);
        const query = try core.search.Query.init(c.temp(), d.plugin_search.text());
        var matches: std.ArrayList(usize) = .empty;
        for (d.node_plugins, 0..) |plug, idx| {
            if (selected == null or d.plugin_selection == g.itemId(owner, plug.id)) selected = plug;
            if (query.literal.len > 0 and (query.matches(plug.name) or query.matchesLiteral(plug.id) or query.matches(plug.category))) {
                try matches.append(c.temp(), idx);
            }
        }
        const count = if (query.literal.len > 0) matches.items.len else d.node_plugins.len;
        g.wheelOffset(c, owner, &d.plugin_scroll, g.num(count) * 38, list.h);
        const visible = core.virtual_list.fixedRange(count, 38, d.plugin_scroll, d.plugin_scroll + list.h, 0, 0);
        for (visible.first..visible.last) |i| {
            const plug = d.node_plugins[if (query.literal.len > 0) matches.items[i] else i];
            const key = g.itemId(owner, plug.id);
            const row = rect(list.x, list.y + g.num(i) * 38 - d.plugin_scroll, list.w, 35);
            const hit = try c.control(key, row, true);
            if (hit.clicked) clicked = plug;
            const is_sel = d.plugin_selection == key;
            if (is_sel or hit.hovered) try g.w.paintGlassRowHighlight(c, row, 8, if (is_sel) 1 else 0, 1);
            try c.labelWeight(row.inset(.symmetric(8, 0)), g.fallback(plug.name, plug.id), 12, .medium, c.palette.text, false);
        }
    }
    const main = r.inset(.{ .left = lw });
    const plug = (clicked orelse selected) orelse {
        const action = try g.w.emptyState(c, main, .workflow_dag, tr(s.language, "No Node Plugins Yet", "暂无节点插件"), tr(s.language, "Create reusable Agent, Shell, or Human Gate node plugins.", "创建可复用的智能体、Shell 或人工审批节点。"), if (d.plugin_command != null) tr(s.language, "Create Node Plugin", "新建节点插件") else "");
        if (action.clicked) d.plugin_command.?(s.action_context, .create, .{});
        d.plugin_selection = null;
        return;
    };
    const key = g.itemId(g.id("dag.plugins"), plug.id);
    if (key != d.plugin_selection) {
        try loadPluginForm(d, c, plug);
        try d.plugin_json.setText(try std.json.Stringify.valueAlloc(c.temp(), plug, .{ .whitespace = .indent_2 }));
        d.plugin_code_mode = 0;
        d.plugin_json_error = false;
        d.plugin_selection = key;
        c.requestFrame();
    }
    const wide = r.w >= 920;
    const form_w = main.w / 2;
    if (!wide) {
        d.plugin_section = try g.pageSegments(c, g.id("dag.plugin.sections"), rect(main.x + 8, main.y + 6.5, @min(147, @max(0, main.w - 154)), 29), .{ tr(s.language, "Schema", "参数配置"), tr(s.language, "Code", "脚本源码") }, null, d.plugin_section);
        try pluginActions(c, main, s, plug);
    }
    const body = main.inset(.{ .top = if (wide) @as(f32, 0) else 42 });
    if (wide or d.plugin_section == 0) try pluginSchema(c, rect(body.x, body.y, if (wide) form_w else body.w, body.h), s, plug.builtin or d.plugin_code_mode == 1);
    if (!wide and d.plugin_section == 0) return;
    const code = body.inset(.{ .left = if (wide) form_w else 0 });
    try c.divider(rect(code.x, code.y, 1, code.h));
    const mode = try g.pageSegments(c, g.id("dag.plugin.mode"), rect(code.x + 10, code.y + 6.5, if (wide) @min(171, @max(0, code.w - 158)) else @min(171, code.w - 20), 29), .{ tr(s.language, "Script", "脚本"), "node.json" }, null, d.plugin_code_mode);
    if (mode != d.plugin_code_mode) if (try pluginDraft(d, c)) |draft| {
        if (mode == 1) try d.plugin_json.setText(try std.json.Stringify.valueAlloc(c.temp(), draft, .{ .whitespace = .indent_2 })) else try loadPluginForm(d, c, draft);
        d.plugin_code_mode = mode;
    };
    if (wide) try pluginActions(c, code, s, plug);
    const filename = d.plugin_code_mode == 0;
    try c.divider(rect(code.x, code.y + 41, code.w, 1));
    const label = try std.fmt.allocPrint(c.temp(), "nodes/{s}/{s}", .{ plug.id, if (filename) "" else "node.json" });
    const path_w = @min(code.w * 0.5, 12 + (try c.text.measure(label, .{ .mono = true, .px = 11 * c.scale }, 0)).width / c.scale);
    try c.labelStyled(rect(code.x + 10, code.y + 42, path_w, 30), label, .{ .px = 11, .mono = true, .color = c.palette.text_subtle });
    if (filename) _ = try g.w.textInput(c, g.id("dag.plugin.filename"), rect(code.x + 12 + path_w, code.y + 45, @min(132, @max(0, code.w - path_w - 24)), 24), pluginField(d, .filename), .{ .font = .{ .mono = true, .px = 11 }, .read_only = plug.builtin });
    if (d.plugin_json_error) try c.label(rect(code.x + 8, code.y + 73, code.w - 16, 20), tr(s.language, "Invalid node.json", "node.json 格式有误"), 11, c.palette.danger, false);
    _ = try g.w.textArea(c, if (filename) g.id("dag.plugin.script") else g.id("dag.plugin.manifest"), code.inset(.{ .top = if (d.plugin_json_error) @as(f32, 96) else 74, .left = 8, .right = 8, .bottom = 8 }), if (filename) &d.plugin_script else &d.plugin_json, .{ .read_only = plug.builtin, .font = .{ .px = 12.5, .mono = true } });
}

pub fn paint(c: *g.C, stage: Rect, s: *studio.StudioState) !void {
    const d = &s.dag;
    const lang = s.language;
    const segment_width: f32 = if (stage.w < 620) (if (lang == .zh_CN) @as(f32, 88) else 104) else (if (lang == .zh_CN) @as(f32, 98) else 118);
    const tw = @min(2 * segment_width + 7, @max(0, stage.w - 24));
    d.editor_page = try g.pageSegments(c, g.id("dag.editors"), rect(stage.x + 12, stage.y + 8.5, tw, 29), .{ tr(lang, "Template Editor", "模板编辑器"), tr(lang, "Node Editor", "节点编辑器") }, .{ .git_fork, .layers }, d.editor_page);
    const first = c.scene.items.items.len;
    const clips = c.scene.clips.items.len;
    defer d.page_reveal.apply(c, d.editor_page, first, clips, 20);
    if (d.editor_page == 1) return nodeEditor(c, stage.inset(.{ .top = 46 }), s);
    const narrow = stage.w < 940;
    const toolbar = stage.inset(.{ .left = tw + 20 });
    return paintTemplate(c, stage, toolbar, narrow, s);
}
fn paintTemplate(c: *g.C, stage: Rect, r: Rect, narrow: bool, s: *studio.StudioState) !void {
    const d = &s.dag;
    const lang = s.language;
    const side = @min(258, @max(176, stage.w * 0.25));
    const header_h: f32 = if (narrow) 84 else 46;
    d.viewport = rect(stage.x + 10, r.y + header_h, @max(0, stage.w - side - 30), @max(0, r.h - header_h - 12));
    if (d.fit_pending and !d.viewport.isEmpty()) {
        d.fit();
        d.fit_pending = false;
    }
    if (!d.dsl_mode) try d.input(c, s);
    d.stepCameraAnim(c);

    // Top Header Toolbar
    const right = r.right() - 12;
    const cap_w = if (narrow) stage.w - 24 else @min(420, @max(220, r.w * 0.51));
    const cap = rect(if (narrow) stage.x + 12 else right - cap_w, if (narrow) stage.y + 46 else stage.y + 8, cap_w, 30);
    const rx = if (narrow) right else cap.x - 8;
    const icon_s: f32 = 28;
    try launchCapsule(c, cap, s);
    // Left: Workflow title / switcher + New / Delete workflow + Run History switcher
    var lx = r.x;
    if (d.workflows.len > 0) {
        const wf_w = @min(190, @max(110, (rx - lx) * 0.45));
        const wf_labels = try c.temp().alloc([]const u8, d.workflows.len);
        var cur_wf: usize = 0;
        for (d.workflows, wf_labels, 0..) |wf, *lbl, i| {
            lbl.* = g.fallback(wf.name, wf.id);
            if (eq(u8, wf.id, d.workflow.id)) cur_wf = i;
        }
        const pick = try g.w.dropdown(c, g.id("dag.wf.select"), rect(lx, r.y + 8, wf_w, 30), wf_labels, cur_wf, &d.wf_menu_open);
        if (pick.changed and pick.index < d.workflows.len) s.emit(.{ .dag_select_workflow = d.workflows[pick.index].id });
        lx += wf_w + 8;
        if (lx + 64 < rx) {
            if (try g.iconButton(c, g.id("dag.wf.new"), rect(lx, r.y + 9, icon_s, icon_s), .plus, tr(lang, "New workflow", "新建工作流"))) {
                s.emit(.{ .dag_create_workflow = tr(lang, "New workflow", "新建工作流") });
            }
            lx += icon_s + 8;
            const is_builtin = cur_wf < d.workflows.len and d.workflows[cur_wf].builtin;
            if ((try g.w.iconButton(c, g.id("dag.wf.del"), rect(lx, r.y + 9, icon_s, icon_s), .trash, .{ .disabled = is_builtin, .tooltip = tr(lang, "Delete workflow", "删除工作流") })).clicked and !is_builtin) {
                s.emit(.{ .dag_delete_workflow = d.workflow.id });
            }
            lx += icon_s + 8;
        }
    } else {
        const title_w = @max(80, rx - lx - (if (d.run_history.len > 0) @as(f32, 136) else 0));
        const heading = rect(lx, r.y + 8, title_w, 30);
        try c.icon(.workflow_dag, rect(heading.x, heading.y + (heading.h - 18) / 2, 18, 18), c.palette.accent);
        try c.labelWeight(heading.inset(.{ .left = 25 }), g.fallback(d.workflow.name, tr(lang, "Workflow studio", "工作流编辑器")), 13.5, .semibold, c.palette.text, false);
        lx += title_w + 8;
    }

    if (d.run_history.len > 0 and rx - lx >= 110) {
        const rh_w = @min(156, rx - lx - 4);
        const r_labels = try c.temp().alloc([]const u8, d.run_history.len);
        var cur_r: usize = 0;
        for (d.run_history, r_labels, 0..) |rec, *lbl, i| {
            const asks = d.attentionFor(rec.id) != null;
            lbl.* = try std.fmt.allocPrint(c.temp(), "{s}{s} ({s})", .{ if (asks) "! " else "", rec.id[0..@min(10, rec.id.len)], rec.state });
            if (eq(u8, rec.id, d.run_id)) cur_r = i;
        }
        const rpick = try g.w.dropdown(c, g.id("dag.run.history"), rect(lx, r.y + 8, rh_w, 30), r_labels, cur_r, &d.run_menu_open);
        if (rpick.changed and rpick.index < d.run_history.len) s.emit(.{ .dag_select_run = d.run_history[rpick.index].id });
    }

    // Canvas or DSL pane
    if (d.dsl_mode) {
        try paintDSLPane(c, d.viewport, s);
    } else {
        const v = d.viewport;
        const clip = try g.Clip.begin(c, v, canvas_id);
        defer clip.end(c);
        try c.region(canvas_id, v, true, .grab);
        try c.box(v, 12, g.theme.surfaceFor(c.palette, .inset));
        var step = 24 * d.zoom;
        while (step < 16) step *= 2;
        while (step > 48) step *= 0.5;
        const dot = std.math.clamp(1.4 * d.zoom, 1.1, 2.2);
        const tint = if (c.palette.dark) g.theme.hex(0xFFFFFF) else g.theme.hex(0x2E2A5C);
        const minor = g.theme.withAlpha(tint, if (c.palette.dark) 0.085 else 0.14);
        const major = g.theme.withAlpha(tint, if (c.palette.dark) 0.165 else 0.25);
        var y = v.y + @mod(d.pan_y, step);
        var iy: i64 = @intFromFloat(-@floor(d.pan_y / step));
        while (y < v.bottom()) : (y += step) {
            var x = v.x + @mod(d.pan_x, step);
            var ix: i64 = @intFromFloat(-@floor(d.pan_x / step));
            while (x < v.right()) : (x += step) {
                const strong = @mod(iy, 4) == 0 and @mod(ix, 4) == 0;
                try g.dot(c, .{ .x = x, .y = y }, if (strong) dot * 0.65 else dot / 2, if (strong) major else minor);
                ix += 1;
            }
            iy += 1;
        }
        if (masterBounds(d)) |world| {
            const pos = d.worldToScreen(.{ .x = world.x, .y = world.y });
            const card = rect(pos.x, pos.y, world.w * d.zoom, world.h * d.zoom);
            var connected_root = false;
            for (d.nodes.items) |node| if (isRoot(d, node)) {
                connected_root = true;
                try g.edge(c, .{ .x = card.right(), .y = card.y + card.h / 2 }, d.worldToScreen(.{ .x = @floatCast(node.x), .y = @as(f32, @floatCast(node.y)) + 56 }), d.zoom, c.palette.accent);
            };
            if (!connected_root) {
                const node = d.nodes.items[0];
                try g.edge(c, .{ .x = card.right(), .y = card.y + card.h / 2 }, d.worldToScreen(.{ .x = @floatCast(node.x), .y = @as(f32, @floatCast(node.y)) + 56 }), d.zoom, c.palette.accent);
            }
            try c.border(card, 12 * d.zoom, c.palette.panel_opaque, c.palette.accent, 1);
            try c.icon(.workflow_dag, rect(card.x + 12 * d.zoom, card.y + 10 * d.zoom, 18 * d.zoom, 18 * d.zoom), c.palette.accent);
            try c.labelWeight(rect(card.x + 38 * d.zoom, card.y, card.w - 48 * d.zoom, 38 * d.zoom), tr(lang, "Master Controller", "主控制器"), 12.5 * d.zoom, .semibold, c.palette.text, false);
            try c.labelStyled(card.inset(.{ .left = 12 * d.zoom, .top = 44 * d.zoom, .right = 12 * d.zoom }), g.fallback(d.run_summary, d.run_id), .{ .px = 11.5 * d.zoom, .mono = true, .color = c.palette.text_muted });
        }

        const er = try edgeRoutes(d, c.temp(), c);
        // Labels with no free place show on hover or selection, above the nodes.
        const Floating = struct { box: Rect, text: []const u8, ink: g.Color };
        var floating: std.ArrayList(Floating) = .empty;
        for (er.routes, er.owners) |rt, ei| {
            const e = d.edges.items[ei];
            const from = d.nodes.items[d.findIndexById(e.from).?];
            const to = d.nodes.items[d.findIndexById(e.to).?];
            const is_sel = d.selected_edge == ei;
            const from_st = d.execution(from).status;
            const to_st = d.execution(to).status;
            const connected_hov = c.hovered == nodeId(from.id) or c.hovered == nodeId(to.id);
            const animate_flow = s.host_connected and !c.paused() and !c.scheduler.reduce_motion and
                (is_sel or connected_hov or d.run_active or from_st == .active or to_st == .active);
            const ink = if (is_sel) c.palette.accent else statusColor(c, from_st);
            const screen_pts = try c.temp().alloc(Point, rt.pts.len);
            for (rt.pts, screen_pts) |wp, *sp| sp.* = d.worldToScreen(wp);
            try g.polyEdge(c, screen_pts, d.zoom, ink, is_sel);
            if (animate_flow) {
                const phase: f32 = @floatCast(@mod(c.workbench_time * 0.55 + @as(f64, @floatFromInt(ei % 5)) * 0.2, 1.0));
                try drawPolylineFlowDot(c, screen_pts, d.zoom, ink, phase);
                c.animateAmbient();
            }
            const lbl = edgeLabel(e);
            if (lbl.len == 0) continue;
            if (rt.label) |box| {
                try paintEdgeLabel(c, d, box, lbl, ink, false);
            } else if (is_sel or connected_hov) {
                const lw = @min(route.label_max_w, (try c.text.measure(lbl, .{ .px = route.label_px * c.scale }, 0)).width / c.scale + 18);
                try floating.append(c.temp(), .{ .box = rect(rt.mid.x - lw / 2, rt.mid.y - route.label_h / 2, lw, route.label_h), .text = lbl, .ink = ink });
            }
        }

        // Live interactive wiring preview
        if (d.wiring) |wire| {
            const a = d.worldToScreen(wire.start_world);
            try g.edge(c, a, wire.cursor_screen, d.zoom, c.palette.accent);
        }

        for (d.nodes.items) |n| try drawNode(c, s, n);
        for (floating.items) |f| try paintEdgeLabel(c, d, f.box, f.text, f.ink, true);
        if (d.nodes.items.len == 0) try c.label(v, tr(lang, "No workflow nodes", "暂无工作流节点"), 16, c.palette.text_muted, true);

        // Possible-timeout notices of every listed run, not only the selected one.
        var notice_buf: [attention.max_notices]attention.Notice = undefined;
        try attention.paintNotices(c, v, s, attention.collect(&notice_buf, d.run_id, d.attention_run, d.attention, d.run_history));

        // Validation banner overlay inside viewport top (below floating canvasTools)
        if (d.validation_open) {
            const b_h: f32 = if (d.validation.ok) 34 else @min(96, 30 + g.num(d.validation.issues.items.len) * 18);
            const vr = rect(v.x + 14, v.y + 56, @min(460, v.w - 28), b_h);
            const bg = if (d.validation.ok) c.palette.success_surface else c.palette.danger_surface;
            const bd = if (d.validation.ok) c.palette.success else c.palette.danger;
            try c.border(vr, 8, bg, g.theme.withAlpha(bd, 0.5), 1);
            const hdr = if (d.validation.ok)
                tr(lang, "Workflow is valid", "工作流校验通过")
            else
                try std.fmt.allocPrint(c.temp(), "{s} ({d})", .{ tr(lang, "Validation issues", "校验发现问题"), d.validation.issues.items.len });
            try c.labelWeight(rect(vr.x + 10, vr.y + 5, vr.w - 40, 22), hdr, 12.5, .medium, bd, false);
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

    if (!d.dsl_mode) try canvasTools(c, s);
    try inspector(c, rect(right - side, d.viewport.y, side, d.viewport.h), s);
}

fn launchCapsule(c: *g.C, cap: Rect, s: *studio.StudioState) !void {
    const d = &s.dag;
    const lang = s.language;
    const names = [_][]const u8{ "Claude", "Codex", "AGY", "Pi", "DimAgent", "OpenCode" };
    try c.border(cap, 9, c.palette.surface, c.palette.border, 1);
    const runner = rect(cap.x + 6, cap.y + 3, @min(89, cap.w * 0.27), 24);
    if (d.launch_flow != null) {
        const selected = try g.w.dropdown(c, g.id("dag.lead"), runner, &names, d.lead_agent, &d.lead_menu);
        if (selected.changed) d.lead_agent = selected.index;
    } else {
        try c.runtimeBrand(lead_agents[d.lead_agent], rect(runner.x + 3, runner.y + 5, 14, 14), null);
        try c.labelWeight(rect(runner.x + 22, runner.y, runner.w - 22, runner.h), names[d.lead_agent], 12, g.w.numericWeight(560), c.palette.text, false);
    }
    try c.divider(rect(runner.right() + 6, cap.y + 8, 1, 14));
    const run = rect(cap.right() - 85, cap.y + 3, 82, 24);
    const field = rect(runner.right() + 12, cap.y + 3, @max(0, run.x - runner.right() - 17), 24);
    const typed = try g.w.textInput(c, g.id("dag.goal"), field, &d.goal, .{ .placeholder = tr(lang, "Optional goal…", "输入任务目标（可选）…"), .font = .{ .px = 12 }, .borderless = true, .read_only = d.launch_flow == null });
    const clicked = (try g.w.button(c, g.id("dag.run"), run, .{ .leading = if (d.run_active) .stop else .play, .label = if (d.run_active) tr(lang, "Cancel", "取消") else tr(lang, "Run Flow", "启动编排"), .variant = if (d.run_active) .secondary else .primary, .disabled = d.nodes.items.len == 0 })).clicked;
    if (clicked or (typed.submitted and d.nodes.items.len != 0)) {
        if (d.run_active) s.emit(.{ .dag_cancel_run = d.run_id }) else if (d.launch_flow) |launch| launch(s.action_context, d.workflow, lead_agents[d.lead_agent], d.goal.text()) else s.emit(.{ .dag_start_run = d.workflow });
    }
}
fn canvasTools(c: *g.C, s: *studio.StudioState) !void {
    const d = &s.dag;
    const lang = s.language;
    const save_btn_w: f32 = 64;
    const dsl_btn_w: f32 = 44;
    const add_btn_w: f32 = if (lang == .zh_CN) 70 else 76;
    const icon_s: f32 = 26;
    // Exact width budget: 6 + add + 5 + 6*icon + 17 + 6 + dsl + 6 + save + 6
    const needed_w: f32 = 12 + add_btn_w + 5 + icon_s * 6 + 17 + 6 + dsl_btn_w + 6 + save_btn_w;
    const bar = rect(d.viewport.x + 14, d.viewport.y + 12, @min(needed_w, @max(0, d.viewport.w - 28)), 36);
    try g.w.paintFloatingGlass(c, bar, 14, true);
    const right = bar.right() - 6;
    var rx = right;
    const btn_y = bar.y + 4;
    const icon_y = bar.y + 5;

    const save_r = rect(rx - save_btn_w, btn_y, save_btn_w, 28);
    if (try g.button(c, g.id("dag.save"), save_r, tr(lang, "Save", "保存"), .secondary)) s.emit(.{ .dag_save_workflow = d.workflow });
    rx = save_r.x - 6;

    const dsl_r = rect(rx - dsl_btn_w, btn_y, dsl_btn_w, 28);
    if ((try g.w.button(c, g.id("dag.dsl"), dsl_r, .{ .label = "DSL", .variant = if (d.dsl_mode) .accent_pill else .subtle })).clicked) {
        if (d.dsl_mode) d.dsl_mode = false else try openDSL(d, s.allocator);
        c.requestFrame();
    }
    rx = dsl_r.x - 6;

    const center = Point{ .x = d.viewport.x + d.viewport.w / 2, .y = d.viewport.y + d.viewport.h / 2 };
    const fit_r = rect(rx - icon_s, icon_y, icon_s, icon_s);
    if (try g.iconButton(c, g.id("dag.fit"), fit_r, .maximize, tr(lang, "Fit to view", "适应画布"))) d.animateFit(c);
    rx = fit_r.x - 3;

    const zin_r = rect(rx - icon_s, icon_y, icon_s, icon_s);
    if (try g.iconButton(c, g.id("dag.zoom.in"), zin_r, .zoom_in, tr(lang, "Zoom in", "放大"))) d.animateZoomAt(c, center, 1.2);
    rx = zin_r.x - 3;

    const zout_r = rect(rx - icon_s, icon_y, icon_s, icon_s);
    if (try g.iconButton(c, g.id("dag.zoom.out"), zout_r, .zoom_out, tr(lang, "Zoom out", "缩小"))) d.animateZoomAt(c, center, 1.0 / 1.2);
    rx = zout_r.x - 5;

    const layout_r = rect(rx - icon_s, icon_y, icon_s, icon_s);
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

    const val_r = rect(rx - icon_s, icon_y, icon_s, icon_s);
    if (try g.iconButton(c, g.id("dag.validate"), val_r, .shield_check, tr(lang, "Validate workflow", "校验工作流"))) {
        d.validation.deinit(s.allocator);
        d.validation = try d.validate(s.allocator);
        d.validation_open = true;
        c.requestFrame();
    }
    rx = val_r.x - 3;

    const ortho_r = rect(rx - icon_s, icon_y, icon_s, icon_s);
    if ((try g.w.iconButton(c, g.id("dag.ortho"), ortho_r, .git_fork, .{ .active = d.orthogonal_edges, .tooltip = tr(lang, "Orthogonal routing", "正交连线") })).clicked) {
        d.orthogonal_edges = !d.orthogonal_edges;
        c.requestFrame();
    }
    rx = ortho_r.x - 5;

    const add_r = rect(rx - add_btn_w, btn_y, add_btn_w, 28);
    if ((try g.w.button(c, g.id("dag.add_node"), add_r, .{ .variant = if (d.add_palette_open) .accent_pill else .subtle, .leading = .plus, .label = tr(lang, "Node", "节点") })).clicked) {
        d.add_palette_open = !d.add_palette_open;
        c.requestFrame();
    }

    if (d.add_palette_open or g.w.popoverMounted(c, g.id("dag.add_palette"))) {
        var env = AddPaletteEnv{ .studio = s };
        const prev_ud = c.user_data;
        c.user_data = &env;
        defer c.user_data = prev_ud;
        const count = if (d.node_plugins.len > 0) d.node_plugins.len else if (d.jev_dag_enabled) @as(usize, 5) else 4;
        _ = try g.w.popover(c, g.id("dag.add_palette"), add_r, .{ .w = 260, .h = 40 + g.num(count) * 36 }, &d.add_palette_open, paintAddNodePalette);
    }
}

test "changing a Jev node to an agent replaces its editor state and model choices" {
    const t = std.testing;
    var d = try State.init(t.allocator);
    defer d.deinit(t.allocator);
    for ([_][]const u8{ "", "agent", "claude", "jev", "openjev-9b" }) |runner| {
        var n: p.DAGNode = .{ .kind = "jev", .runner = runner, .model = "typesafe-jev/jev-latest" };
        try syncNodeEditors(&d, n);
        try t.expectEqualStrings("jev", d.ed_runner.text());
        d.pick_open = @splat(true);
        try setNodeKind(&d, &n, .agent);
        try t.expectEqual(Kind.agent, kind(n));
        try t.expectEqualStrings(if (isJevRunner(runner)) "" else runner, d.ed_runner.text());
        try t.expectEqualStrings("", d.ed_model.text());
        try t.expectEqualStrings("", n.model);
        try t.expect(!d.pick_open[@backingInt(Pick.model)]);
    }
}

test "a shell or gate cannot reactivate a previous Jev judge" {
    const t = std.testing;
    var d = try State.init(t.allocator);
    defer d.deinit(t.allocator);
    for ([_]Kind{ .shell, .human_gate }) |intermediate| {
        for ([_][]const u8{ "jev", "systemone", "openjev-9b" }) |runner| {
            var n: p.DAGNode = .{ .kind = "judge", .runner = runner, .model = "provider/jev" };
            try syncNodeEditors(&d, n);
            try setNodeKind(&d, &n, intermediate);
            try t.expectEqual(intermediate, kind(n));
            try t.expectEqualStrings("", n.runner);
            try t.expectEqualStrings("", n.model);
            try setNodeKind(&d, &n, .judge);
            try t.expect(!isJevNode(n));
            try t.expectEqualStrings("", d.ed_runner.text());
            // Also repair a legacy workflow already saved with a hidden runner.
            n.kind = if (intermediate == .shell) "shell" else "gate";
            n.runner = runner;
            n.model = "provider/jev";
            try syncNodeEditors(&d, n);
            try setNodeKind(&d, &n, .judge);
            try t.expect(!isJevNode(n));
            try t.expectEqualStrings("", d.ed_model.text());
        }
    }
}

test "Jev service nodes do not launch terminal agents" {
    for ([_]p.DAGNode{
        .{ .kind = "jev" },
        .{ .kind = "jev", .runner = "claude" },
        .{ .kind = "agent", .runner = "systemone" },
    }) |n| {
        try std.testing.expect(isJevNode(n));
        try std.testing.expectEqual(Kind.judge, kind(n));
    }
    try std.testing.expect(!isJevNode(.{ .kind = "judge", .runner = "claude" }));
    for ([_][]const u8{ "human", "shell", "exec" }) |r| {
        const n: p.DAGNode = .{ .kind = "jev", .runner = r };
        try std.testing.expect(!isJevNode(n));
        try std.testing.expectEqualStrings(if (eq(u8, r, "human")) "human" else "shell", displayRunner(n));
    }
}

test "DAG nodePicks exposes jev runner and Jev models only when jev_dag_enabled is true" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    var d = try State.init(t.allocator);
    defer d.deinit(t.allocator);
    const provs = [_]p.ProviderConfig{.{
        .id = "typesafe-jev",
        .name = "TypeSafe AI (Jev)",
        .api = "jev",
        .base_url = "https://api.typesafe.ai",
        .enabled = true,
        .models = &.{.{ .id = "jev-1.16.0", .name = "Jev 1.16", .enabled = true }},
    }};
    d.providers = &provs;
    try d.ed_runner.setText("jev");

    // Disabled: jev is not offered in runners or models.
    d.jev_dag_enabled = false;
    const off_picks = try nodePicks(ar, &d);
    for (off_picks.runners) |r| try t.expect(!std.mem.eql(u8, r, "jev"));
    try t.expectEqual(@as(usize, 0), off_picks.models.len);

    // Enabled: jev appears in runners and Jev models appear in models.
    d.jev_dag_enabled = true;
    const on_picks = try nodePicks(ar, &d);
    var has_jev = false;
    for (on_picks.runners) |r| if (std.mem.eql(u8, r, "jev")) {
        has_jev = true;
    };
    try t.expect(has_jev);
    try t.expectEqual(@as(usize, 1), on_picks.models.len);
    try t.expectEqualStrings("typesafe-jev/jev-1.16.0", on_picks.models[0]);
}
