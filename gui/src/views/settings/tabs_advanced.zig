const cli = @import("cli.zig");
pub const terminalActions = cli.actions;
const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const studio = @import("model_studio.zig");
const automation_tab = @import("automation_tab.zig");
const extensions_tab = @import("extensions_tab.zig");
const relay_tab = @import("relay_tab.zig");
const sandbox_projects = @import("sandbox_projects.zig");
pub const providerId = studio.providerId;
pub const modelId = studio.modelId;
pub const projectButtons = sandbox_projects.projectButtons;
const matches = @import("settings_modal.zig").matches;
const Pane = l.Pane;
const id = m.id;

pub fn paint(p: *Pane) !void {
    switch (p.f.s.tab) {
        .projects => try sandbox_projects.paintProjects(p),
        .extensions => try extensions_tab.paint(p),
        .automation => try automation_tab.paint(p),
        .relay => try relay_tab.paint(p),
        .cli_terminal => try cli.paint(p),
        .model_providers => try studio.paint(p),
        .archived => try archived(p),
        .sandbox => try sandbox_projects.paintSandbox(p),
        else => unreachable,
    }
}

fn archived(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    try p.section(s.local("Session archive", "会话归档"));
    const query = try s.editor(id("archived.search"), "", false);
    _ = try w.textInput(f.c, id("archived.search"), p.row(34), query, .{ .placeholder = s.tr(.search_sessions) });
    var count: usize = 0;
    for (s.data.threads) |thread| {
        if (!thread.Archived or (!matches(thread.Title, query.text()) and !matches(thread.ID, query.text()))) continue;
        count += 1;
        const key = m.keyed(id("archived"), thread.ID);
        try p.section(m.fallback(thread.Title, thread.ID));
        const r = p.row(32);
        try l.button(f, w.childId(key, 0), l.column(r, 0, 2, 8), s.tr(.restore_session), .secondary, .{ .thread_unarchive = thread.ID });
        const confirming = s.confirm_delete == key;
        if ((try w.button(f.c, w.childId(key, 1), l.column(r, 1, 2, 8), .{ .label = if (confirming) s.tr(.delete_session_title) else s.tr(.delete), .variant = if (confirming) .danger else .secondary })).clicked) {
            if (confirming) {
                try f.emit(.{ .thread_delete = thread.ID });
                s.confirm_delete = null;
            } else {
                s.confirm_delete = key;
                f.c.requestFrame();
            }
        }
    }
    if (count == 0) try p.note(s.local("No matching archived sessions", "没有匹配的归档会话"));
}
