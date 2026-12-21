//! Persist the right workspace per project. Live browser IDs stay in memory.
//! The global fields mirror the current project for older clients and startup.
const std = @import("std");
const root = @import("desktop.zig");
const prefs = root.app.prefs;
const Layout = prefs.ProjectWorkspace;
const D = root.Desktop;

fn legacy(p: *const prefs.Prefs) Layout {
    const last: i32 = @intCast(std.enums.values(prefs.WorkspaceTab).len - 1);
    return .{
        .open = p.ShowWorkspace,
        .bottom = p.WorkspaceBottom,
        .fraction = 1 - p.Main / 100,
        .selected = .{ .tab = @fromBackingInt(@intCast(std.math.clamp(p.WorkspacePage, 0, last))) },
    };
}

fn mirror(p: *prefs.Prefs, layout: Layout) void {
    p.ShowWorkspace = layout.open;
    p.WorkspaceBottom = layout.bottom;
    p.WorkspacePage = @backingInt(layout.selected.tab);
    p.Main = (1 - layout.fraction) * 100;
}

pub fn save(d: *D) !void {
    const p = &d.prefs.value;
    const a = d.prefs.arena.allocator();
    if (p.ProjectWorkspaces == null) p.ProjectWorkspaces = .{};
    const entry = try p.ProjectWorkspaces.?.map.getOrPut(a, d.store.active_project);
    if (!entry.found_existing) {
        errdefer _ = p.ProjectWorkspaces.?.map.pop();
        entry.key_ptr.* = try a.dupe(u8, d.store.active_project);
        entry.value_ptr.* = .{};
    }
    const pane = &d.pane;
    const saved = entry.value_ptr;
    const panels = try a.realloc(saved.panels, pane.panels.items.len);
    @memcpy(panels, pane.panels.items);
    saved.* = .{
        .open = d.work.workspace_open,
        .bottom = d.work.workspace_bottom,
        .fraction = d.work.workspace_fraction,
        .expanded = d.work.workspace_open and pane.expanded,
        .launcher = pane.launcher_open,
        .selected = .{ .tab = pane.tab, .issues = pane.git.hub_tab == .issues, .browser_id = pane.browser.active_tab },
        .panels = panels,
    };
    mirror(p, saved.*);
}

pub fn restore(d: *D) !void {
    const p = &d.prefs.value;
    var layout = if (p.ProjectWorkspaces) |layouts| layouts.map.get(d.store.active_project) orelse Layout{} else legacy(p);
    layout.fraction = std.math.clamp(layout.fraction, 0.18, 0.8);
    if ((d.work.surface.usesSessions() or d.work.drawer_open) and layout.selected.tab == .terminal) layout.selected.tab = .files;
    const pane = &d.pane;
    const chrome = try d.c.memory(root.wb.id("ws.chrome"));
    chrome.index = 0;
    chrome.flag = layout.expanded and layout.open;
    pane.expanded = chrome.flag;
    // Don't continue a close/reveal animation with the next project's content.
    inline for ([_][]const u8{ "ws.reveal", "ws.expand" }) |key| {
        if (d.c.state.getPtr(root.wb.id(key))) |mem| mem.tween = null;
    }
    d.work.workspace_open = layout.open;
    d.work.workspace_bottom = layout.bottom;
    d.work.workspace_fraction = layout.fraction;
    pane.tab = layout.selected.tab;
    pane.git.hub_tab = if (layout.selected.issues) .issues else .pull_requests;
    pane.browser.active_tab = layout.selected.browser_id;
    pane.launcher_open = layout.launcher;
    pane.close_requested = false;
    pane.last_active = null;
    pane.focus_dock = null;
    pane.dock_scroll = 0;
    pane.dock_bounds = .{};
    pane.dock_max_scroll = 0;
    pane.launcher_scroll = 0;
    pane.page_motion = .{};
    pane.panels.clearRetainingCapacity();
    for (layout.panels) |key| {
        // A restored browser placeholder is resolved by the next browser status.
        for (pane.panels.items) |existing| {
            if (std.meta.eql(existing, key)) break;
        } else try pane.panels.append(d.a, key);
    }
    mirror(p, layout);
}

// PR and issue numbers are only unique within a repository. Keep editors and
// their undo stacks in memory per project, never in layout.json. Only owned
// input state moves here, never a borrowed response, texture or pending action.
pub const Drafts = struct {
    const Git = root.workspace.git_github.State;
    const Editor = @FieldType(root.workspace.WorkspaceState, "check_input");
    const Inputs = struct {
        git: Git,
        filter: Editor,
        check: Editor,

        fn init(a: std.mem.Allocator) !Inputs {
            var filter = try Editor.init(a, .{ .multiline = false });
            errdefer filter.deinit();
            var check = try Editor.init(a, .{ .multiline = false });
            errdefer check.deinit();
            return .{ .git = try Git.init(a), .filter = filter, .check = check };
        }

        fn exchange(inputs: *Inputs, pane: *root.workspace.WorkspaceState) void {
            inline for (.{ "drafts", "thread_replies", "watched_prs", "hub_search", "log_search", "hub_state", "pr_title", "pr_body", "pr_draft", "pr_base", "pr_head" }) |field| {
                std.mem.swap(@FieldType(Git, field), &@field(inputs.git, field), &@field(pane.git, field));
            }
            std.mem.swap(Editor, &inputs.filter, &pane.files.filter);
            std.mem.swap(Editor, &inputs.check, &pane.check_input);
        }
    };
    entries: std.StringHashMapUnmanaged(*Inputs) = .empty,

    pub fn deinit(self: *Drafts, a: std.mem.Allocator) void {
        var entries = self.entries.valueIterator();
        while (entries.next()) |slot| {
            const inputs = slot.*;
            inputs.git.deinit();
            inputs.check.deinit();
            inputs.filter.deinit();
            a.destroy(inputs);
        }
        self.entries.deinit(a);
    }

    pub fn change(self: *Drafts, d: *D, next: []const u8) !void {
        const previous = d.prefs.value.Project; // Owned by the preferences arena.
        const slot = try self.entries.getOrPut(d.a, previous);
        if (!slot.found_existing) {
            errdefer _ = self.entries.remove(previous);
            const inputs = try d.a.create(Inputs);
            errdefer d.a.destroy(inputs);
            inputs.* = try Inputs.init(d.a);
            slot.value_ptr.* = inputs;
        }
        slot.value_ptr.*.exchange(&d.pane);
        if (self.entries.get(next)) |incoming| incoming.exchange(&d.pane);
    }
};
