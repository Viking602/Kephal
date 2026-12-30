//! Persist the right workspace per project. Live browser IDs stay in memory.
//! The global fields mirror the current project for older clients and startup.
const std = @import("std");
const root = @import("desktop.zig");
const prefs = root.app.prefs;
const Layout = prefs.ProjectWorkspace;
const D = root.Desktop;

fn legacy(p: *const prefs.Prefs) Layout {
    const last: i32 = @intCast(std.enums.values(prefs.WorkspaceTab).len - 1);
    const raw: prefs.WorkspaceTab = @fromBackingInt(@intCast(std.math.clamp(p.WorkspacePage, 0, last)));
    return .{
        .open = p.ShowWorkspace,
        .bottom = p.WorkspaceBottom,
        .fraction = 1 - p.Main / 100,
        .selected = .{ .tab = if (raw == .runs) .files else raw },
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
    if (layout.selected.tab == .runs) layout.selected.tab = .files;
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
        if (key.tab == .runs) continue;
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
    const Editor = @FieldType(root.workspace.files_diff.State, "filter");
    const Inputs = struct {
        git: Git,
        filter: Editor,

        fn init(a: std.mem.Allocator) !Inputs {
            var filter = try Editor.init(a, .{ .multiline = false });
            errdefer filter.deinit();
            return .{ .git = try Git.init(a), .filter = filter };
        }

        fn exchange(inputs: *Inputs, pane: *root.workspace.WorkspaceState) void {
            inline for (.{ "drafts", "thread_replies", "watched_prs", "hub_search", "log_search", "hub_state", "pr_title", "pr_body", "pr_draft", "pr_base", "pr_head" }) |field| {
                std.mem.swap(@FieldType(Git, field), &@field(inputs.git, field), &@field(pane.git, field));
            }
            std.mem.swap(Editor, &inputs.filter, &pane.files.filter);
        }
    };

    // Store only owned editor state, including undo history and the original
    // disk digest. Never move the tree, cached GPU resources or a pending switch.
    const Files = root.workspace.files_diff.State;
    const Document = struct {
        project: []const u8,
        thread: []const u8,
        dir: ?[]const u8,
        workspace_id: []const u8 = "",
        files: Files,

        fn deinit(doc: *Document) void {
            if (doc.dir) |dir| doc.files.allocator.free(dir);
            doc.files.allocator.free(doc.workspace_id);
            doc.files.deinit();
        }

        fn exchange(doc: *Document, files: *Files) void {
            inline for (.{ "editor", "path", "digest", "workspace_revision", "baseline", "language", "markdown_preview", "file_list_visible", "save_ticket" }) |field| {
                std.mem.swap(@FieldType(Files, field), &@field(doc.files, field), &@field(files, field));
            }
        }

        fn matches(doc: *const Document, d: *const D) bool {
            if (!std.mem.eql(u8, doc.project, d.store.active_project)) return false;
            const id = @import("agenticfs.zig").view(d, d.store.active_thread).id;
            if (id.len > 0 or doc.workspace_id.len > 0) return std.mem.eql(u8, doc.workspace_id, id);
            if (doc.dir) |dir| {
                const next_dir = d.store.workspacePath(d.store.active_project, d.store.active_thread) orelse return false;
                return root.app.store.sameWorkspacePath(dir, next_dir);
            }
            // A new thread may not yet be known to the current snapshot.
            return std.mem.eql(u8, doc.thread, d.store.active_thread);
        }
    };
    entries: std.StringHashMapUnmanaged(*Inputs) = .empty,
    documents: std.ArrayList(Document) = .empty,

    pub fn parkDocument(self: *Drafts, d: *D) !void {
        const id = @import("agenticfs.zig").view(d, d.store.active_thread).id;
        return self.parkIn(d, id, d.store.workspacePath(d.store.active_project, d.store.active_thread));
    }

    pub fn parkIn(self: *Drafts, d: *D, id: []const u8, dir: ?[]const u8) !void {
        const files = &d.pane.files;
        if (files.path.len == 0 or (!files.dirty() and files.save_ticket == null)) return;
        try self.documents.ensureUnusedCapacity(d.a, 1);
        const owned_id = try d.a.dupe(u8, id);
        errdefer d.a.free(owned_id);
        const owned_dir = if (dir) |path| try d.a.dupe(u8, path) else null;
        errdefer if (owned_dir) |path| d.a.free(path);
        var doc = Document{
            .project = d.prefs.value.Project,
            .thread = d.prefs.value.Thread,
            .dir = owned_dir,
            .workspace_id = owned_id,
            .files = try Files.init(d.a),
        };
        doc.exchange(files);
        self.documents.appendAssumeCapacity(doc);
    }

    pub fn restoreDocument(self: *Drafts, d: *D) void {
        for (self.documents.items, 0..) |*doc, i| {
            if (doc.matches(d)) {
                doc.exchange(&d.pane.files);
                var old = self.documents.swapRemove(i);
                old.deinit();
                return;
            }
        }
    }

    pub fn pendingSave(self: *Drafts, ticket: u64) ?*Files {
        for (self.documents.items) |*doc| if (doc.files.save_ticket == ticket) return &doc.files;
        return null;
    }

    pub fn deinit(self: *Drafts, a: std.mem.Allocator) void {
        var entries = self.entries.valueIterator();
        while (entries.next()) |slot| {
            const inputs = slot.*;
            inputs.git.deinit();
            inputs.filter.deinit();
            a.destroy(inputs);
        }
        self.entries.deinit(a);
        for (self.documents.items) |*doc| doc.deinit();
        self.documents.deinit(a);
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
