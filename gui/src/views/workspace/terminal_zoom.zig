//! "Maximize pane" (zoom) of a split terminal (Go nativeTerminalView.zoom).
//! Zoom is GUI-only view state, as in Go: the daemon layout does not change.
//! The zoomed pane fills the terminal area. The other panes keep running.
const std = @import("std");
const term = @import("terminal_view.zig");
const ui = @import("ui");
const ws = @import("mod.zig");
const w = ui.widgets;
const State = term.State;

/// Pane that fills the terminal area, or 0 when every pane shows.
/// Zoom applies only while the layout has 2 or more panes and lists the pane.
pub fn zoomed(s: *const State) i32 {
    if (s.zoom_pane == 0 or s.paneCount() <= 1 or !s.hasPane(s.zoom_pane)) return 0;
    return s.zoom_pane;
}

/// Zoom one pane, or restore every pane with 0.
pub fn set(s: *State, pane: i32) void {
    s.zoom_pane = pane;
    s.dirty = true;
}

/// Go toggleZoomActive: zoom the active pane, or restore every pane when the
/// active pane is already zoomed. Returns false when the terminal has 1 pane.
pub fn toggleActive(s: *State) bool {
    if (s.paneCount() <= 1 or !s.hasPane(s.active_pane)) return false;
    set(s, if (zoomed(s) == s.active_pane) 0 else s.active_pane);
    return true;
}

/// Clear the zoom when the zoomed pane left the layout or one pane remains
/// (Go clears zoom in the same cases when it rebuilds the layout).
pub fn prune(s: *State) void {
    if (s.zoom_pane != 0 and zoomed(s) == 0) s.zoom_pane = 0;
}

/// Header badge of a split terminal (Go "cli-hdr-pane-badge"):
/// "N panes", or "Zoomed · N" while one pane is zoomed.
pub fn badgeLabel(a: std.mem.Allocator, s: *const State) ![]u8 {
    const n = s.paneCount();
    if (zoomed(s) != 0) return std.fmt.allocPrint(a, "{s} · {d}", .{ ws.tr(s.language, "Zoomed", "已最大化"), n });
    return if (s.language == .zh_CN) std.fmt.allocPrint(a, "{d} 窗格", .{n}) else std.fmt.allocPrint(a, "{d} panes", .{n});
}

/// Tooltip of the zoom toggle (Go catalog "Maximize pane" / "Restore panes").
pub fn tooltip(s: *const State, pane: i32) []const u8 {
    return if (zoomed(s) == pane) ws.tr(s.language, "Restore panes", "恢复分屏") else ws.tr(s.language, "Maximize pane", "最大化分屏");
}

pub fn icon(s: *const State, pane: i32) w.IconId {
    return if (zoomed(s) == pane) .minimize_2 else .maximize_2;
}

/// Widget ID of the zoom toggle in the label strip of a pane.
pub fn paneButtonId(pane: i32) u64 {
    return w.childId(term.viewport_id, 0x0600000 + @as(usize, @intCast(@max(0, pane))));
}
