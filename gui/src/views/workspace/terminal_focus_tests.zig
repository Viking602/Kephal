//! Terminal keyboard focus across layout changes (Go terminal_focus_escape_test.go).
//! The host view registers the same regions as the workspace terminal: a text
//! viewport and chrome buttons inside the pane, plus controls outside it. It then
//! runs the terminal focus rule, so the test needs no native VT library.
const std = @import("std");
const ui = @import("ui");
const term = @import("terminal_view.zig");
const w = ui.widgets;
const a = std.testing.allocator;
const eq = std.testing.expectEqual;

const outside_id: u64 = 0x5151_0001; // A sidebar or titlebar button.
const composer_id: u64 = 0x5151_0002; // A text field outside the terminal.
const overlay_id: u64 = 0x5151_0003; // A modal overlay with a focus trap.
const chrome_id: u64 = 0x5151_0004; // A split button in the terminal header.
const pane = w.rect(300, 0, 600, 500);

const Host = struct {
    t: *ui.tester.Tester,
    state: term.State,
    show_terminal: bool = true,
    overlay: bool = false,

    fn init() !*Host {
        const h = try a.create(Host);
        errdefer a.destroy(h);
        const t = try ui.tester.Tester.init(a, 960, 560, true);
        h.* = .{ .t = t, .state = try term.State.init(a) };
        t.setView(draw, h);
        return h;
    }
    fn deinit(h: *Host) void {
        h.state.deinit();
        h.t.deinit();
        a.destroy(h);
    }
    fn draw(c: *w.UiContext, _: w.Rect) !void {
        const h: *Host = @ptrCast(@alignCast(c.user_data.?));
        _ = try c.control(outside_id, w.rect(10, 10, 120, 28), true);
        try c.region(composer_id, w.rect(10, 60, 200, 28), true, .text);
        if (h.show_terminal) {
            _ = try c.control(chrome_id, w.rect(310, 6, 60, 24), true);
            try c.region(term.viewport_id, w.rect(300, 40, 600, 460), true, .text);
            term.keepFocus(c, &h.state, pane);
        }
        if (h.overlay) _ = try c.control(overlay_id, w.rect(200, 100, 300, 200), true);
    }
    fn frames(h: *Host, n: usize) !void {
        for (0..n) |_| try h.t.frame();
    }
    fn clickAt(h: *Host, r: w.Rect) !void {
        try h.t.click(r.x + r.w / 2, r.y + r.h / 2);
        try h.frames(2);
    }
    fn focused(h: *Host) ?u64 {
        return h.t.ctx.layout.focused;
    }
};

// Go: TestCLITerminalRetainsFocusAcrossMetadataAndRefresh and
// TestCLITerminalRestoresFocusOnTabSwitchOverlayCloseAndTopologyChange.
test "terminal keeps keyboard focus across chrome clicks, window blur, tab switch, overlay close and splits" {
    const h = try Host.init();
    defer h.deinit();
    try h.frames(2);
    try h.clickAt(w.rect(300, 40, 600, 460));
    try eq(@as(?u64, term.viewport_id), h.focused());

    // A click on the terminal header (split button) leaves focus in the terminal.
    try h.clickAt(w.rect(310, 6, 60, 24));
    try eq(@as(?u64, term.viewport_id), h.focused());

    // Window blur drops focus. It comes back only when the window is focused again.
    try h.t.ctx.feed(.blur);
    h.t.ctx.scheduler.window_focused = false;
    try h.frames(2);
    try eq(@as(?u64, null), h.focused());
    h.t.ctx.scheduler.window_focused = true;
    try h.frames(2);
    try eq(@as(?u64, term.viewport_id), h.focused());

    // Tab switch: the terminal leaves the layout, the user clicks the tab button, and
    // the terminal comes back focused.
    h.show_terminal = false;
    try h.frames(2);
    try h.clickAt(w.rect(10, 10, 120, 28));
    h.show_terminal = true;
    try h.frames(2);
    try eq(@as(?u64, term.viewport_id), h.focused());

    // An overlay owns focus while open. On close, focus goes back to its opener
    // outside the terminal; the terminal takes it back.
    h.overlay = true;
    h.t.ctx.layout.setFocusTrap(overlay_id);
    try h.frames(2);
    try std.testing.expect(h.focused() != term.viewport_id);
    h.overlay = false;
    h.t.ctx.layout.setFocusTrap(null);
    _ = h.t.ctx.layout.setFocus(outside_id);
    try h.frames(2);
    try eq(@as(?u64, term.viewport_id), h.focused());
}

test "terminal does not take focus back from a control the user chose outside it" {
    const h = try Host.init();
    defer h.deinit();
    try h.frames(2);
    try h.clickAt(w.rect(300, 40, 600, 460));
    try eq(@as(?u64, term.viewport_id), h.focused());

    // Typing in the composer ends the terminal claim.
    try h.clickAt(w.rect(10, 60, 200, 28));
    try eq(@as(?u64, composer_id), h.focused());
    try h.frames(3);
    try eq(@as(?u64, composer_id), h.focused());

    // A button outside the terminal also keeps focus, also after a blur.
    try h.clickAt(w.rect(300, 40, 600, 460));
    try h.clickAt(w.rect(10, 10, 120, 28));
    try eq(@as(?u64, outside_id), h.focused());
    try h.t.ctx.feed(.blur);
    try h.frames(2);
    try eq(@as(?u64, null), h.focused());
}
