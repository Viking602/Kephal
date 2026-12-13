const std = @import("std");
const ui = @import("ui");
const protocol = @import("app").protocol;
const g = @import("drawing.zig");
pub const Language = @import("app").i18n.Language;
pub const dag_canvas = @import("dag_canvas.zig");
pub const dag_attention = @import("dag_attention.zig");
pub const kanban_board = @import("kanban_board.zig");
pub const tern_dag = @import("tern_dag.zig");
pub const hud_dashboard = @import("hud_dashboard.zig");

pub fn tr(lang: Language, en: []const u8, zh: []const u8) []const u8 {
    return if (lang == .zh_CN) zh else en;
}

pub const StudioMode = enum { dag_canvas, kanban_board, tern_dag, hud_dashboard };
pub const NodeTarget = struct { run_id: []const u8, node_id: []const u8 };
pub const FindingTarget = struct { file: []const u8, line: i64 };

pub const StudioAction = union(enum) {
    dag_start_run: protocol.DagWorkflow,
    dag_cancel_run: []const u8,
    dag_resolve_gate: struct { target: NodeTarget, port: []const u8 },
    /// Answer a possible timeout of an agent node (dag.node.confirm_timeout).
    dag_confirm_timeout: struct { target: NodeTarget, cancel: bool },
    dag_save_workflow: protocol.DagWorkflow,
    dag_launch_node: protocol.DAGNode,
    dag_open_node_terminal: NodeTarget,
    dag_select_workflow: []const u8,
    dag_create_workflow: []const u8,
    dag_delete_workflow: []const u8,
    dag_select_run: []const u8,
    dag_resume_run: []const u8,
    dag_delete_run: []const u8,
    board_create_card: protocol.BoardItem,
    board_update_card: protocol.BoardItem,
    board_move_card: struct { id: []const u8, column: kanban_board.Column },
    board_delete_card: []const u8,
    board_sync_github: void,
    board_launch_dag: []const u8,
    board_launch_tern: []const u8,
    board_generate: struct { project_id: []const u8, prompt: []const u8 },
    board_import_issue: protocol.GitHubIssue,
    handoff_accept: []const u8,
    handoff_request_revision: []const u8,
    handoff_cancel: []const u8,
    handoff_open_worker: []const u8,
    handoff_open_finding: FindingTarget,
    tern_spawn: struct { parent_id: ?[]const u8 },
    tern_launch: tern_dag.LaunchRequest,
    tern_attach: []const u8,
    tern_focus: []const u8,
    tern_relaunch: []const u8,
    tern_close: []const u8,
    /// Go "tern.send": kind "text", "paste" or "keys" (named keys such as
    /// ctrl+c and enter) with its value, for the focused pane of a block.
    tern_send: struct { pane_id: []const u8, kind: []const u8 = "text", value: []const u8 },
    tern_split: struct { pane_id: []const u8, vertical: bool },
    tern_open_dag: []const u8,
    hud_refresh_quotas: void,
    hud_open_settings_tab: u8,
};

pub const StudioState = struct {
    allocator: std.mem.Allocator,
    language: Language = .en,
    mode: StudioMode = .dag_canvas,
    dag: dag_canvas.State,
    board: kanban_board.State,
    tern: tern_dag.State,
    hud: hud_dashboard.State = .{},
    action_context: ?*anyopaque = null,
    /// Actions are synchronous. Copy borrowed payloads before queueing work.
    /// Apply incoming snapshots between frames.
    on_action: ?*const fn (?*anyopaque, StudioAction) void = null,
    motion_context: ?*g.C = null,
    painted_mode: ?StudioMode = null,
    mode_enter_at: ?f64 = null,
    pulsing: bool = false,

    pub fn init(a: std.mem.Allocator) !StudioState {
        var dag = try dag_canvas.State.init(a);
        errdefer dag.deinit(a);
        var board = try kanban_board.State.init(a);
        errdefer board.deinit(a);
        var tern = try tern_dag.State.init(a);
        errdefer tern.deinit(a);
        return .{ .allocator = a, .dag = dag, .board = board, .tern = tern };
    }

    /// Keep the state at a stable address while mounted. Call before removing
    /// the view from the host or destroying its UI context.
    pub fn deactivate(s: *StudioState) void {
        s.motion_context = null;
        s.painted_mode = null;
        s.mode_enter_at = null;
        s.hud.reveal_start = null;
        s.dag.drag = null;
        s.dag.middle = null;
        s.dag.wiring = null;
        s.tern.drag = null;
        s.tern.mounted = null;
        s.board.drag = null;
    }

    pub fn deinit(s: *StudioState) void {
        s.deactivate();
        s.dag.deinit(s.allocator);
        s.board.deinit(s.allocator);
        s.tern.deinit(s.allocator);
        s.hud.deinit(s.allocator);
    }

    pub fn emit(s: *StudioState, action: StudioAction) void {
        if (s.on_action) |send| send(s.action_context, action);
    }

    pub fn pulse(s: *StudioState, c: *g.C) f32 {
        if (!s.tern.host_connected or c.paused()) return 0.5;
        s.pulsing = true;
        c.animate();
        return @floatCast((1.0 + @sin(c.workbench_time * (2 * std.math.pi / 2.4))) * 0.5);
    }

    /// Forward native events here before UiContext.platformEvent. A true
    /// result consumes the event. Widget input handles left drag and wheel.
    pub fn handlePlatformEvent(s: *StudioState, c: *g.C, event: ui.platform.Event) bool {
        if (s.mode != .dag_canvas or s.dag.editor_page != 0 or s.painted_mode != .dag_canvas or c.scheduler.modal_occludes_workbench) {
            s.dag.middle = null;
            return false;
        }
        return s.dag.middleEvent(c, event);
    }
};

pub fn paint(c: *g.C, bounds: g.Rect, s: *StudioState) !void {
    const prev_mode = s.painted_mode;
    const mode_changed = s.motion_context != c or prev_mode != s.mode;
    if (mode_changed) s.deactivate();
    s.motion_context = c;
    s.painted_mode = s.mode;
    if (prev_mode != null and prev_mode.? != s.mode) s.mode_enter_at = c.now;
    s.pulsing = false;
    const clip = try g.Clip.begin(c, bounds, null);
    defer clip.end(c);
    try c.box(bounds, 0, c.palette.canvas);
    const first_item = c.scene.items.items.len;
    const first_clip = c.scene.clips.items.len;
    switch (s.mode) {
        .dag_canvas => try dag_canvas.paint(c, bounds, s),
        .kanban_board => try kanban_board.paint(c, bounds, s),
        .tern_dag => try tern_dag.paint(c, bounds, s),
        .hud_dashboard => try hud_dashboard.paint(c, bounds, s),
    }
    if (s.mode_enter_at) |start| {
        const instant = c.paused() or c.instant_transition or c.scheduler.reduce_motion;
        const raw = if (instant) 1.0 else std.math.clamp((c.now - start) / 0.180, 0.0, 1.0);
        if (raw < 1.0) {
            const k: f32 = @floatCast(@import("core").motion.Easing.sample(.easeOutCubic, raw));
            const dy = (1.0 - k) * 8.0 * c.scale;
            const sc = 0.992 + 0.008 * k;
            c.scene.applyPoseAndOpacity(first_item, first_clip, 0, dy, sc, sc, (bounds.x + bounds.w * 0.5) * c.scale, (bounds.y + bounds.h * 0.5) * c.scale, k);
            c.animate();
        } else {
            s.mode_enter_at = null;
        }
    }
}

test {
    _ = @import("studio_tests.zig");
}
