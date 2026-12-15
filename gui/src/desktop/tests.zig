const std = @import("std");
const builtin = @import("builtin");
const root = @import("desktop.zig");
const actions = @import("actions.zig");
const t = std.testing;
const D = root.Desktop;
const Fixture = struct {
    d: D,
    r: *root.ui.vk_renderer.Renderer,
    now: f64 = 1,
    fn init() !Fixture {
        const r = try root.ui.vk_renderer.Renderer.open(null, 1440, 900, 1);
        errdefer r.close();
        var desktop = try D.init(t.allocator, t.io, .{ .persist = false }, r);
        // Animation and theme transitions must start from the same state
        // regardless of the CI host's accessibility and appearance settings.
        desktop.system_reduce_motion = false;
        desktop.system_dark = false;
        return .{ .d = desktop, .r = r };
    }
    fn deinit(f: *Fixture) void {
        f.d.deinit();
        f.r.close();
    }
    fn frame(f: *Fixture) !root.ui.scene.Mode {
        f.now += 1.0 / 60.0;
        const timer = root.ui.vk_renderer.FrameTimer.start();
        const mode = try f.d.frame(1440, 900, 1, f.now, false);
        if (mode != .unchanged) _ = try timer.finish(f.r);
        return mode;
    }
    fn settle(f: *Fixture) !void {
        for (0..240) |_| {
            if (!f.d.frameRequested()) return;
            _ = try f.frame();
        }
        return error.DesktopDidNotSettle;
    }
    fn key(f: *Fixture, code: u32, ctrl: bool) !void {
        try f.d.event(.{ .key_down = .{ .code = code, .scan = 0, .extended = false, .repeated = false, .shift = false, .ctrl = ctrl, .alt = false } });
    }
};
test "desktop workbench backdrop is drawn once before wallpaper and the islands sample it" {
    var f = try Fixture.init();
    defer f.deinit();
    f.d.bind(null);
    for ([_][]const u8{ "", "preset:alpine-dusk", "" }) |wallpaper| {
        f.d.prefs.value.Wallpaper = wallpaper;
        _ = try f.frame();
        const c = f.d.c;
        try t.expectEqual(wallpaper.len > 0, c.wallpaper_visible);
        try t.expectEqual(c.wallpaper_visible, f.d.work.wallpaper_visible);
        var base: usize = 0;
        var wallpaper_layer: ?usize = null;
        var stage_blur: ?usize = null;
        for (c.scene.items.items, 0..) |it, i| {
            if (std.meta.eql(it.i.rect, c.pixels(c.viewport))) {
                if (it.i.params[2] == 4 and it.stops_len == 2) base += 1;
                if (it.i.params[2] == 8 and it.stops_len == 2 and
                    std.meta.eql(c.scene.stops.items[it.stops_start].color, root.ui.theme.hex(0x516d80))) wallpaper_layer = i;
            }
            if (f.d.wallpaper != 0 and it.image == f.d.wallpaper) wallpaper_layer = i;
            if (it.effect == 2 and std.meta.eql(it.i.rect, c.pixels(f.d.work.stage_rect))) stage_blur = i;
        }
        try t.expectEqual(@as(usize, 1), base);
        if (wallpaper.len > 0) {
            try t.expect(wallpaper_layer != null and stage_blur != null and wallpaper_layer.? < stage_blur.?);
        } else try t.expect(stage_blur == null and wallpaper_layer == null);
    }
}

test "Full integrated desktop render & mode switching" {
    var f = try Fixture.init();
    defer f.deinit();
    f.d.bind(null);
    var signatures: [5]u64 = undefined;
    const bytes = try t.allocator.alloc(u8, 1440 * 900 * 4);
    defer t.allocator.free(bytes);
    for ([_]root.wb.StudioMode{ .chat, .dag, .board, .tern, .hud }, 0..) |mode, i| {
        try f.d.switchMode(mode);
        _ = try f.frame();
        try f.r.readback(bytes, 1440 * 4);
        signatures[i] = std.hash.Wyhash.hash(0, bytes);
        for (signatures[0..i]) |old| try t.expect(old != signatures[i]);
    }
    try f.key(0xdc, true);
    for (0..24) |_| _ = try f.frame();
    try t.expect(f.d.work.workspace_rect.w > 100);
    try t.expectEqual(@as(f32, 10), f.d.work.workspace_rect.x - f.d.work.stage_rect.right());
    try f.r.readback(bytes, 1440 * 4);
    try t.expect(std.hash.Wyhash.hash(0, bytes) != signatures[4]);
}
test "GUI and CLI, bottom terminal and changes route to distinct island surfaces" {
    var f = try Fixture.init();
    defer f.deinit();
    const d = &f.d;
    d.bind(null);
    try d.store.select("p", "t");
    try d.store.applySnapshot(try root.app.protocol.parse(root.app.protocol.Snapshot, t.allocator,
        \\{"Projects":[{"ID":"p","Path":"repo","Branch":"main"}],"Threads":[{"ID":"t","ProjectID":"p","Title":"Pull latest","Worktree":"worktree"}]}
    ), "t");
    _ = try f.frame();
    try actions.workAction(d, .{ .set_surface = .cli });
    _ = try f.frame();
    try t.expect(d.prefs.value.CLIMode and d.stageTerminal());
    try t.expect(!d.work.workspace_open and d.work.cli_terminal_rect.isEmpty() and d.pane.terminal.viewport.isEmpty());
    try reply(d, 1, "tern.status", "null",
        \\{"tabs":[{"block_id":"vpty-1","host_label":"Native","live_cwd":"cli-repo"}]}
    );
    _ = try f.frame();
    const cli = d.work.cli_terminal_rect;
    try t.expectEqual(d.work.content_rect.y + 38, cli.y);
    try t.expectEqual(cli.inset(.all(8)), d.pane.terminal.viewport);
    try t.expect(d.pane.terminal.hide_header);
    try t.expectEqualStrings("Native", d.pane.terminal.host_label);
    try t.expectEqualStrings("cli-repo", d.pane.terminal.cwd_hint);
    try t.expectEqual(d.modal.language(), d.pane.language);
    try t.expectEqual(d.modal.language(), d.pane.terminal.language);
    _ = d.c.layout.setFocus(root.wb.id("cli.new"));
    try f.key(13, false);
    _ = try f.frame();
    try t.expect(d.work.cli_composing and !d.terminalVisible());
    try t.expect(d.work.cli_terminal_rect.isEmpty() and d.pane.terminal.viewport.isEmpty());
    try t.expect(d.pane.terminal.terminal == null);
    for (d.c.layout.regions.items) |region| try t.expect(region.id != root.workspace.terminal_view.viewport_id);
    d.prefs.value.Language = "en";
    try f.key('J', true);
    for (0..18) |_| _ = try f.frame();
    try t.expect(!d.stageTerminal() and d.prefs.value.ShowChecks);
    try t.expect(d.work.drawer_rect.h > 100);
    try t.expect(d.pane.terminal.viewport.isEmpty());
    try t.expectEqual(root.workspace.Language.en, d.pane.language);
    try t.expectEqual(d.modal.language(), d.pane.terminal.language);
    try actions.workAction(d, .{ .open_changes = "" });
    for (0..24) |_| _ = try f.frame();
    try t.expect(d.work.workspace_open and d.pane.tab == .changes);
    try t.expect(d.work.drawer_open and d.work.workspace_rect.x == d.work.stage_rect.right() + 10);
    try f.key('J', true);
    for (0..18) |_| _ = try f.frame();
    try t.expect(d.work.drawer_rect.isEmpty() and d.work.workspace_open);
    d.pane.tab = .terminal;
    try data.loadPane(d);
    d.prefs.value.Wallpaper = "preset:alpine-dusk";
    _ = try f.frame();
    try t.expect(!d.pane.terminal.hide_header);
    try t.expectEqualStrings("Pull latest", d.pane.terminal.host_label);
    try t.expectEqualStrings("worktree", d.pane.terminal.cwd_hint);
    const island = d.work.workspace_rect;
    try t.expectEqual(island.inset(.all(1)).inset(.{ .top = 42 + 36 }).inset(.all(8)), d.pane.terminal.viewport);
    var island_blurs: usize = 0;
    for (d.c.scene.items.items) |item| {
        if (item.effect != 2) continue;
        const r = item.i.rect;
        if (r[0] >= island.x and r[1] >= island.y and r[0] + r[2] <= island.right() and r[1] + r[3] <= island.bottom()) island_blurs += 1;
    }
    try t.expectEqual(@as(usize, 1), island_blurs);

    try d.setSurface(.cli);
    try actions.workAction(d, .{ .cli_select_tab = "vpty-1" });
    _ = try f.frame();
    try t.expect(d.terminal_is_cli and d.pane.terminal.hide_header);
    // Right-island navigation must hand off the native input region exactly once.
    const terminal_tab = root.ui.widgets.childId(root.workspace.tabs_id, @backingInt(root.workspace.WorkspaceTab.terminal));
    _ = d.c.layout.setFocus(terminal_tab);
    try f.key(13, false);
    _ = try f.frame();
    var regions: usize = 0;
    for (d.c.layout.regions.items) |region| if (region.id == root.workspace.terminal_view.viewport_id) {
        regions += 1;
    };
    try t.expectEqual(@as(usize, 1), regions);
    try t.expect(!d.terminal_is_cli and !d.stageTerminal() and d.pane.tab == .terminal);
    _ = try f.frame();
    try t.expect(!d.pane.terminal.hide_header and d.pane.terminal.viewport.x > island.x);
}

test "Full integrated Settings modal 0-FPS occlusion + RTX 5070 backdrop hit" {
    var f = try Fixture.init();
    defer f.deinit();
    f.d.bind(null);
    f.d.store.connected = true;
    try f.d.store.select("p", "t");
    const json = "{\"Projects\":[{\"ID\":\"p\"}],\"Threads\":[{\"ID\":\"t\",\"ProjectID\":\"p\",\"Runtime\":\"codex\"}],\"Runs\":[{\"ID\":\"r\",\"ThreadID\":\"t\",\"State\":\"running\"}]}";
    try f.d.store.applySnapshot(try root.app.protocol.parse(root.app.protocol.Snapshot, t.allocator, json), "t");
    _ = try f.frame();
    try t.expect(f.d.frameRequested());
    try f.key(0xbc, true);
    _ = try f.frame();
    try f.settle();
    const paused = f.d.c.workbench_time;
    const id = root.ui.widgets.childId(root.settings.id("settings.tab"), @backingInt(root.settings.SettingsTab.projects));
    for (f.d.c.layout.regions.items) |region| {
        if (region.id == id) {
            try f.d.c.feed(.{ .move = .{ .x = region.rect.x + 10, .y = region.rect.y + 10 } });
            break;
        }
    } else return error.MissingTab;
    try t.expectEqual(root.ui.scene.Mode.hit, try f.frame());
    try t.expectEqual(@as(u32, 0), f.r.stats.blur_passes);
    try f.settle();
    try t.expectEqual(paused, f.d.c.workbench_time);
    try t.expect(!f.d.frameRequested());
    try t.expect(f.d.c.next_wake_at == 0);
    try f.key(27, false);
    _ = try f.frame();
    try t.expect(f.d.frameRequested());
    try t.expect(f.d.c.workbench_time > paused);
}
test "Global keyboard shortcuts & Theme Wave transition" {
    var f = try Fixture.init();
    defer f.deinit();
    f.d.bind(null);
    _ = try f.frame();
    try f.key('K', true);
    _ = try f.frame();
    try t.expect(f.d.modal.palette.open);
    try f.key(27, false);
    try f.key(0xbc, true);
    _ = try f.frame();
    try t.expect(f.d.modal.open);
    try f.key(27, false);
    try f.key('B', true);
    _ = try f.frame();
    try t.expect(f.d.prefs.value.SidebarHidden);
    try actions.workAction(&f.d, .{ .toggle_theme_dark = .{ .x = 45, .y = 22 } });
    _ = try f.frame();
    const wave = f.d.wave orelse return error.MissingThemeWave;
    try t.expect(wave.new != 0);
    try f.settle();
    try t.expect(f.d.wave_frames > 2);
    try t.expect(f.d.c.palette.dark);
    try actions.settingsAction(&f.d, .{ .set_theme_preset = .graphite });
    _ = try f.frame();
    try f.settle();
    try t.expectEqual(root.ui.theme.Preset.graphite, f.d.c.palette.preset);
    try t.expectEqual(root.ui.scene.Mode.unchanged, try f.frame());
}
test "Live Action -> Store -> RPC queue integration" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    var d = try D.init(t.allocator, t.io, .{ .persist = false, .dir = dir }, null);
    defer d.deinit();
    d.bind(null);
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .data_dir = dir, .io = t.io }, null, null);
    try d.select("project", "thread");
    try actions.workAction(&d, .{ .send_message = .{ .ThreadID = d.store.active_thread, .Text = "hello" } });
    try d.settingsTab(.data_storage);
    try actions.settingsAction(&d, .restart_backend_daemon);
    try actions.workspaceAction(&d, .{ .open_file = "notes.md" });
    try actions.studioAction(&d, .{ .board_move_card = .{ .id = "card", .column = .review } });
    const expected = [_]struct { method: []const u8, field: ?[]const u8 = null, value: []const u8 = "" }{
        .{ .method = "run.send", .field = "ThreadID", .value = "thread" }, .{ .method = "storage.stats" },                                      .{ .method = "shutdown" },
        .{ .method = "file", .field = "ProjectID", .value = "project" },   .{ .method = "board.update", .field = "column", .value = "review" },
    };
    const deadline = std.Io.Clock.awake.now(t.io).toMilliseconds() + 5000;
    for (expected) |want| {
        const item = while (std.Io.Clock.awake.now(t.io).toMilliseconds() < deadline) {
            if (d.worker.?.take()) |got| break got;
            try t.io.sleep(.fromMilliseconds(1), .awake);
        } else return error.WorkerTimeout;
        defer item.deinit();
        try t.expectEqualStrings(want.method, item.method);
        if (want.field) |name| {
            const v = try root.app.protocol.parse(std.json.Value, t.allocator, item.params_json);
            defer v.deinit();
            try t.expectEqualStrings(want.value, v.value.object.get(name).?.string);
        }
    }
    try t.expect(d.restarting);
    try t.expectEqual(root.settings.SettingsTab.data_storage, d.modal.tab);
}

const Condition = enum { online, project, thread, document, board, storage, cli_and_provider_saved, provider_deleted, cli_stream, cli_output, cli_closed, restarted, pi_fixture, pi_updated };

const protocol = root.app.protocol;
const data = @import("data.zig");

fn queuedDesktop(dir: std.Io.Dir) !D {
    return queuedDesktopOn(dir, null);
}

fn queuedDesktopOn(dir: std.Io.Dir, surface: ?root.wb.Surface) !D {
    const path = try dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    var d = try D.init(t.allocator, t.io, .{ .persist = false, .surface = surface }, null);
    errdefer d.deinit();
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .data_dir = path, .io = t.io }, null, null);
    return d;
}

fn takeRequest(d: *D, method: []const u8) !*root.app.worker.Completion {
    d.worker.?.flushPending();
    const req = d.worker.?.take() orelse return error.MissingRequest;
    errdefer req.deinit();
    try t.expectEqualStrings(method, req.method);
    return req;
}

fn expectRequest(d: *D, method: []const u8, params: anytype) !u64 {
    const req = try takeRequest(d, method);
    defer req.deinit();
    const expected = try std.json.Stringify.valueAlloc(t.allocator, params, .{});
    defer t.allocator.free(expected);
    try t.expectEqualStrings(expected, req.params_json);
    return req.ticket;
}

fn expectStream(d: *D, method: []const u8, params: anytype) !void {
    const worker = d.terminal_worker orelse return error.MissingStream;
    worker.flushPending();
    const req = worker.take() orelse return error.MissingStream;
    defer req.deinit();
    try t.expectEqualStrings(method, req.method);
    try t.expect(req.streaming);
    const expected = try std.json.Stringify.valueAlloc(t.allocator, params, .{});
    defer t.allocator.free(expected);
    try t.expectEqualStrings(expected, req.params_json);
}

test "bound Tern, GitHub issue and media permission controls enqueue the daemon wire payloads" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    try d.store.select("p", "t");
    d.bind(null);
    d.prefs.value.LastRuntime = "claude";
    d.studio.tern.on_launch.?(d.studio.action_context, .{ .agent_kind = "pi", .initial_prompt = "Review the change", .parent_id = "pane", .extra_args = "" });
    _ = try expectRequest(&d, "tern.spawn", .{ .project_id = "p", .agent_kind = "pi", .initial_prompt = "Review the change" });
    // The Tern DAG preview buttons send Go tern.send: text, or a named key.
    try actions.studioAction(&d, .{ .tern_send = .{ .pane_id = "vpty-3", .kind = "keys", .value = "ctrl+c" } });
    _ = try expectRequest(&d, "tern.send", .{ .block_id = "vpty-3", .kind = "keys", .value = "ctrl+c" });
    try actions.studioAction(&d, .{ .tern_send = .{ .pane_id = "vpty-3", .value = "y\n" } });
    _ = try expectRequest(&d, "tern.send", .{ .block_id = "vpty-3", .kind = "text", .value = "y\n" });
    d.pane.git.hub_state = .closed;
    d.pane.git.selected_item = .{ .kind = .issues, .number = 73 };
    try d.pane.git.hub_search.setText("regression");
    d.pane.git.reopen_issue.?(d.pane.sink.context, 73);
    const reopened = try expectRequest(&d, "github.issue.state", .{ .ProjectID = "p", .ThreadID = "t", .Number = 73, .Action = "reopen" });
    try reply(&d, reopened, "github.issue.state", "{}", "{\"OK\":true}");
    _ = try expectRequest(&d, "github.issue.list", .{ .ProjectID = "p", .ThreadID = "t", .State = "closed", .Query = "regression" });
    _ = try expectRequest(&d, "github.issue.detail", .{ .ProjectID = "p", .ThreadID = "t", .Number = 73 });
    d.pane.browser.remember_media.?(d.pane.sink.context, .{ .tab_id = 7, .request_id = 203, .allow = true, .persist = true });
    _ = try expectRequest(&d, "browser.permission", .{ .tab_id = 7, .id = 203, .allow = true, .persist = true });
    d.pane.sink.emit(.{ .browser_permission_reply = .{ .tab_id = 7, .request_id = 204, .allow = true } });
    _ = try expectRequest(&d, "browser.permission", .{ .tab_id = 7, .id = 204, .allow = true, .persist = false });
    d.pane.sink.emit(.{ .browser_context_menu = .{ .tab_id = 7, .menu_id = 31, .action = "dismiss" } });
    _ = try expectRequest(&d, "browser.context_menu", .{ .tab_id = 7, .id = 31, .action = "dismiss" });
    // Cancel of a page file chooser answers without paths; the page does not wait.
    d.pane.sink.emit(.{ .browser_file_picker = .{ .tab_id = 7, .picker_id = 12, .choose = false } });
    _ = try expectRequest(&d, "browser.file_picker", .{ .tab_id = 7, .id = 12, .paths = &[_][]const u8{} });
    // A chooser that is gone from the state also gets an empty answer.
    d.pane.sink.emit(.{ .browser_file_picker = .{ .tab_id = 7, .picker_id = 13, .choose = true } });
    _ = try expectRequest(&d, "browser.file_picker", .{ .tab_id = 7, .id = 13, .paths = &[_][]const u8{} });
    d.pane.sink.emit(.{ .browser_site_data = .{ .tab_id = 7, .reset_permissions = true } });
    _ = try expectRequest(&d, "browser.reset_site_permissions", .{ .tab_id = 7, .origin = "" });
    const site = try expectRequest(&d, "browser.site_data", .{ .tab_id = 7, .origin = "" });
    try reply(&d, site, "browser.site_data", "{\"tab_id\":7,\"origin\":\"\"}", "{\"cookie_count\":3,\"permissions\":{\"camera\":true}}");
    try t.expectEqual(@as(u64, 7), d.pane.browser.site_data_tab);
    try t.expectEqual(@as(u64, 3), d.pane.browser.site_data.?.cookie_count);
    try t.expect(d.pane.browser.site_data.?.permissions.?.map.get("camera").?);
    d.pane.sink.emit(.{ .browser_command = .{ .tab_id = 7, .command = .reopen_tab } });
    _ = try expectRequest(&d, "browser.reopen_tab", .{ .thread_id = "t" });
}

test "GitHub list replies keep the gh AuthError for the panel and clear it when gh works" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.bind(null);
    try d.store.select("p", "t");
    d.work.workspace_open = true;
    d.pane.tab = .github;
    const git = &d.pane.git;
    git.hub_tab = .pull_requests;
    git.hub_state = .open;
    try data.loadPane(&d);
    const list = try takeRequest(&d, "github.pr.list");
    defer list.deinit();
    // gh is not signed in: the daemon replies an empty list and the gh text.
    try reply(&d, list.ticket, list.method, list.params_json,
        \\{"RepoSlug":"a/b","GHAvailable":true,"GHAuthenticated":false,"AuthError":"To get started with GitHub CLI, please run:  gh auth login\n","PRs":[]}
    );
    try t.expect(git.pr_list_load.status == .ready);
    try t.expectEqual(@as(usize, 0), git.pull_requests.len);
    try t.expectEqualStrings("To get started with GitHub CLI, please run:  gh auth login", git.listAuthError(.pull_requests));
    try t.expectEqualStrings("", git.listAuthError(.issues));

    // The next reply with a list (current-branch PR first) clears the text.
    git.pr_list_load = .{};
    try data.loadPane(&d);
    const again = try takeRequest(&d, "github.pr.list");
    defer again.deinit();
    try reply(&d, again.ticket, again.method, again.params_json,
        \\{"GHAuthenticated":true,"PRs":[{"Number":4,"Title":"Mine","IsCurrentBranch":true},{"Number":9,"Title":"Other"}]}
    );
    try t.expectEqualStrings("", git.listAuthError(.pull_requests));
    try t.expectEqual(@as(usize, 2), git.pull_requests.len);
    try t.expect(git.pull_requests[0].is_current_branch and !git.pull_requests[1].is_current_branch);
}

test "GitHub only requests the active list, keeps its preview on failure and accepts the latest retry" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.bind(null);
    try d.store.select("p", "t");
    d.work.workspace_open = true;
    d.pane.tab = .github;
    const git = &d.pane.git;
    git.hub_tab = .pull_requests;
    git.hub_state = .open;
    try data.loadPane(&d);
    try data.loadPane(&d);
    const list = try takeRequest(&d, "github.pr.list");
    defer list.deinit();
    try t.expect(git.pr_list_load.status == .loading and d.worker.?.take() == null);
    try reply(&d, list.ticket, list.method, list.params_json,
        \\{"PRs":[{"Number":18,"Title":"PR","Body":"Preview"}]}
    );
    try t.expect(git.pr_list_load.status == .ready);
    const key = root.workspace.git_github.ItemKey{ .kind = .pull_requests, .number = 18 };
    git.selected_item = key;
    d.pane.sink.emit(.{ .github_detail = key });
    try data.loadPane(&d);
    const request = try takeRequest(&d, "github.pr.detail");
    defer request.deinit();
    try t.expect(git.detail_load.status == .loading and d.worker.?.take() == null);
    try t.expectEqualStrings("Preview", git.pull_requests[0].list_body);
    data.completion(&d, &.{ .allocator = t.allocator, .ticket = request.ticket, .method = request.method, .outcome = .{ .rpc = error.Timeout } });
    try t.expect(git.detail_load.status == .failed);
    try t.expectEqualStrings("Preview", git.pull_requests[0].list_body);
    d.pane.sink.emit(.{ .github_detail = key });
    const retry = try takeRequest(&d, "github.pr.detail");
    defer retry.deinit();
    try reply(&d, request.ticket, request.method, request.params_json, "{\"Number\":18,\"Body\":\"Late\"}");
    try t.expect(git.detail_load.status == .loading and d.catalog.pr_detail == null);
    try reply(&d, retry.ticket, retry.method, retry.params_json, "{\"Number\":18,\"Body\":\"Fresh\"}");
    try t.expect(git.detail_load.status == .ready);
    try t.expectEqualStrings("Fresh", git.pull_requests[0].body);
    try t.expectEqualStrings("Fresh", d.catalog.pr_detail.?.Body);
}

test "GitHub issue detail survives a list refresh and an earlier issue reply" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    try d.store.select("p", "t");
    d.bind(null);
    d.pane.git.hub_tab = .issues;
    const list =
        \\{"Issues":[{"Number":17,"Title":"Issue"},{"Number":16,"Title":"Previous"}]}
    ;
    try reply(&d, 1, "github.issue.list", "{}", list);
    d.pane.git.selected_item = .{ .kind = .issues, .number = 17 };
    d.pane.sink.emit(.{ .github_detail = d.pane.git.selected_item.? });
    try t.expect(d.pane.git.detail_load.status == .loading);
    const ticket = try expectRequest(&d, "github.issue.detail", .{ .ProjectID = "p", .ThreadID = "t", .Number = 17 });
    try reply(&d, ticket, "github.issue.detail", "{}",
        \\{"Number":17,"Body":"Description","Comments":[{"Author":"user","Body":"Reply"}],"RelatedPRs":[{"Number":10,"Title":"Linked","State":"MERGED","Local":true,"URL":"https://github.com/a/b/pull/10","Body":"Linked body"}]}
    );
    try reply(&d, 3, "github.issue.list", "{}", list);
    try reply(&d, 2, "github.issue.detail", "{}",
        \\{"Number":16,"Body":"Stale"}
    );
    const issue = d.pane.git.issues[0];
    try t.expect(d.pane.git.detail_load.status == .ready);
    try t.expectEqualStrings("Description", issue.body);
    try t.expectEqual(@as(usize, 1), issue.comments.len);
    try t.expectEqualStrings("user", issue.comments[0].author);
    try t.expectEqualStrings("Reply", issue.comments[0].body);
    try t.expectEqual(@as(i64, 10), issue.related.?[0].Number);
    try t.expectEqualStrings("Linked body", issue.related.?[0].Body);
    try t.expectEqualStrings("", d.pane.git.issues[1].body);
    const changed =
        \\{"Issues":[{"Number":17,"Title":"Updated issue","UpdatedAt":"2026-12-12T12:10:00Z"}]}
    ;
    try reply(&d, 4, "github.issue.list", "{}", changed);
    try reply(&d, 5, "github.issue.list", "{}", changed);
    const refreshed = d.pane.git.issues[0];
    try t.expect(refreshed.detail_stale);
    try t.expectEqualStrings("Linked body", refreshed.related.?[0].Body);
}

// Feed a daemon response through the same two consumers used by the UI thread.
fn reply(d: *D, ticket: u64, method: []const u8, params: []const u8, result: []const u8) !void {
    const framing = root.app.ipc_client.framing;
    const json = try std.json.Stringify.valueAlloc(t.allocator, .{ .version = 1, .request_id = "mock", .result = framing.Raw{ .bytes = result } }, .{});
    defer t.allocator.free(json);
    const wire = try framing.decodeResponse(t.allocator, json, "mock");
    defer wire.deinit();
    var item: root.app.worker.Completion = .{ .allocator = t.allocator, .ticket = ticket, .method = method, .params_json = params, .outcome = .{ .rpc = wire } };
    try d.store.consumeCompletion(&item);
    data.completion(d, &item);
}

test "Sync GitHub shows the fetched issues and tells an empty repository from a board that never synced" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    try d.store.select("p", "");
    try d.switchMode(.board);
    const list = try expectRequest(&d, "board.list", .{ .project_id = "p" });
    try reply(&d, list, "board.list", "{\"project_id\":\"p\"}", "{\"project_id\":\"p\",\"repo_slug\":\"\",\"gh_available\":true,\"items\":[]}");
    const board = &d.studio.board;
    try t.expect(board.board_issues == null);

    // The board shows the Kanban tab; Sync GitHub must show what it fetched.
    try actions.studioAction(&d, .board_sync_github);
    const sync = try expectRequest(&d, "board.sync_github", .{ .project_id = "p" });
    try reply(&d, sync, "board.sync_github", "{\"project_id\":\"p\"}",
        \\{"project_id":"p","repo_slug":"acme/kephal","gh_available":true,"items":[],
        \\ "issues":[{"number":28,"title":"Providers RPC is empty","state":"open","url":"https://github.com/acme/kephal/issues/28","labels":["bug"]}]}
    );
    try t.expectEqual(.issues, board.tab);
    try t.expectEqual(@as(i64, 28), board.board_issues.?[0].number);

    // A repository without open issues is a finished sync, not a board that never synced.
    try actions.studioAction(&d, .board_sync_github);
    const empty = try expectRequest(&d, "board.sync_github", .{ .project_id = "p" });
    try reply(&d, empty, "board.sync_github", "{\"project_id\":\"p\"}", "{\"project_id\":\"p\",\"repo_slug\":\"acme/empty\",\"gh_available\":true,\"items\":[],\"issues\":[]}");
    try t.expectEqual(@as(usize, 0), board.board_issues.?.len);
    try t.expectEqualStrings("acme/empty", board.repo_slug);

    // A reply that arrives after the user opened another project reloads that project's board.
    try actions.studioAction(&d, .board_sync_github);
    const late = try expectRequest(&d, "board.sync_github", .{ .project_id = "p" });
    try d.store.select("q", "");
    try reply(&d, late, "board.sync_github", "{\"project_id\":\"p\"}", "{\"project_id\":\"p\",\"repo_slug\":\"acme/kephal\",\"gh_available\":true,\"items\":[],\"issues\":[]}");
    try t.expectEqualStrings("acme/empty", board.repo_slug);
    _ = try expectRequest(&d, "board.list", .{ .project_id = "q" });
}

test "title and notification edits survive consecutive saves, stale replies and re-projection" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    const original =
        \\{"settings":{"future":{"keep":7},"title_generator":{"model":"old","extra":3},"notifications":{"disable_completed":true,"extra":5}}}
    ;
    d.store.settings = try protocol.parse(protocol.SettingsState, t.allocator, original);
    data.project(&d);
    try t.expect(d.modal.data.notifications.disable_completed);
    try t.expectEqualStrings("old", d.modal.data.settings.title_generator.model);
    try reply(&d, 0, "settings.get", "null", original);

    const title: protocol.TitleGeneratorConfig = .{ .disabled = true, .runtime = "codex", .model = "new" };
    try actions.settingsAction(&d, .{ .set_title_generator = title });
    const first = try takeRequest(&d, "settings.save");
    defer first.deinit();
    data.project(&d);
    try t.expectEqualDeep(title, d.modal.data.settings.title_generator);
    const notifications: root.settings.NotificationConfig = .{ .disable_all = true, .disable_waiting_input = true, .disable_error = true, .mute_sound = true };
    try actions.settingsAction(&d, .{ .set_notifications = notifications });
    const second = try takeRequest(&d, "settings.save");
    defer second.deinit();
    data.project(&d);
    try t.expectEqualDeep(notifications, d.modal.data.notifications);

    const body = try protocol.parse(std.json.Value, t.allocator, second.params_json);
    defer body.deinit();
    const flags = body.value.object.get("notifications").?.object;
    inline for (@typeInfo(protocol.NotificationConfig).@"struct".field_names) |name| {
        try t.expectEqual(@field(notifications, name), flags.get(name).?.bool);
    }
    try t.expectEqual(5, flags.get("extra").?.integer);
    try t.expectEqual(3, body.value.object.get("title_generator").?.object.get("extra").?.integer);
    try t.expectEqual(7, body.value.object.get("future").?.object.get("keep").?.integer);
    for ([_]*root.app.worker.Completion{ first, second }) |request| {
        const response = try std.fmt.allocPrint(t.allocator, "{{\"settings\":{s}}}", .{request.params_json});
        defer t.allocator.free(response);
        try reply(&d, request.ticket, request.method, request.params_json, response);
        data.project(&d);
        try t.expectEqualDeep(title, d.modal.data.settings.title_generator);
        try t.expectEqualDeep(notifications, d.modal.data.notifications);
    }
    const stored = d.store.settings.?.value.settings;
    try t.expectEqualDeep(title, stored.title_generator);
    inline for (@typeInfo(protocol.NotificationConfig).@"struct".field_names) |name| {
        try t.expectEqual(@field(notifications, name), @field(stored.notifications, name));
    }
    try reply(&d, second.ticket + 1, "settings.get", "null", "{\"settings\":{}}");
    data.project(&d);
    try t.expectEqualDeep(protocol.TitleGeneratorConfig{}, d.modal.data.settings.title_generator);
    try t.expectEqualDeep(root.settings.NotificationConfig{}, d.modal.data.notifications);
}

test "Settings diff layout, test notification, runtime refresh and HUD tab routing" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    for ([_]bool{ true, false }) |split| {
        d.prefs_dirty = false;
        try actions.settingsAction(&d, .{ .set_diff_split = split });
        try t.expect(d.prefs_dirty);
        try t.expectEqual(split, d.prefs.value.DiffSplit);
        try t.expectEqual(split, d.pane.files.split);
    }
    for ([_][]const u8{ "en", "zh-Hans" }, [_][]const u8{ "Test notification sent", "已发送测试通知" }) |lang, message| {
        d.modal.prefs.Language = lang;
        try actions.settingsAction(&d, .test_notification);
        try t.expect(d.toast_active and d.toast_kind == .info);
        try t.expectEqualStrings(message, d.toast[0..d.toast_len]);
    }
    try actions.settingsAction(&d, .refresh_runtimes);
    _ = try expectRequest(&d, "probe", .{ .Force = true });

    const tabs = [_]root.settings.SettingsTab{ .appearance, .agents, .shortcuts, .data_storage, .usage, .projects, .extensions, .automation, .relay, .cli_terminal, .model_providers, .archived, .sandbox, .about };
    for (tabs, 0..) |tab, i| {
        const next = d.worker.?.next_ticket;
        try actions.studioAction(&d, .{ .hud_open_settings_tab = @intCast(i) });
        try t.expect(d.modal.open);
        try t.expectEqual(tab, d.modal.tab);
        if (tab == .about) try t.expectEqual(next + 1, d.worker.?.next_ticket);
    }
    try actions.studioAction(&d, .{ .hud_open_settings_tab = 255 });
    try t.expectEqual(root.settings.SettingsTab.about, d.modal.tab);
}

test "About checks releases on supported daemons and guides older daemons to Releases" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.modal.prefs.Language = "en";
    try reply(&d, 0, "settings.get", "null", "{\"settings\":{}}");
    const next = d.worker.?.next_ticket;
    try actions.settingsAction(&d, .check_updates);
    try t.expectEqual(next, d.worker.?.next_ticket);
    try t.expect(d.toast_active and d.toast_kind == .info);
    try t.expectEqualStrings("Check GitHub Releases for the latest version.", d.toast[0..d.toast_len]);
    try reply(&d, 0, "settings.get", "null", "{\"settings\":{\"updater\":{}}}");
    try actions.settingsAction(&d, .check_updates);
    const ticket = try expectRequest(&d, "updater.check", .{ .Force = true });
    try reply(&d, ticket, "updater.check", "{}", "{\"check\":{\"status\":\"available\"}}");
    try t.expect(d.toast_kind == .info);
    try t.expectEqualStrings("A new version is available on GitHub Releases.", d.toast[0..d.toast_len]);
}

test "default runtime and composer effort reach active threads and both new-thread paths" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    try reply(&d, 0, "settings.get", "null", "{\"settings\":{}}");
    try actions.settingsAction(&d, .{ .runtime_set_default = .{ .runtime = "Claude Code", .model = "pro", .effort = "low", .make_default = true } });
    const save = try takeRequest(&d, "settings.save");
    defer save.deinit();
    const body = try protocol.parse(protocol.Settings, t.allocator, save.params_json);
    defer body.deinit();
    const runtime = body.value.runtimes.?.map.get("claude").?;
    try t.expectEqualStrings("pro", runtime.model);
    try t.expectEqualStrings("low", runtime.effort);
    try t.expect(d.prefs_dirty);
    try t.expectEqualStrings("claude", d.prefs.value.LastRuntime);
    try t.expectEqualStrings("pro", d.prefs.value.LastModel);
    try t.expectEqualStrings("low", d.prefs.value.LastEffort);

    try d.store.select("p", "active");
    d.prefs_dirty = false;
    try actions.workAction(&d, .{ .select_effort = "medium" });
    _ = try expectRequest(&d, "thread.config", .{ .ThreadID = "active", .Effort = "medium" });
    try t.expect(d.prefs_dirty);
    try t.expectEqualStrings("medium", d.prefs.value.LastEffort);
    try d.store.select("p", "");
    d.prefs_dirty = false;
    const next = d.worker.?.next_ticket;
    try actions.workAction(&d, .{ .select_effort = "high" });
    try actions.workAction(&d, .{ .select_model = .{ .runtime = "Codex", .model = "quick" } });
    try t.expectEqual(next, d.worker.?.next_ticket);
    try t.expect(d.prefs_dirty);
    try t.expectEqualStrings("high", d.prefs.value.LastEffort);
    try actions.workAction(&d, .{ .new_thread = "p" });
    // Matches Go MyGo UI: clicking "new thread" enters blank composer without creating a ghost session!
    try t.expectEqualStrings("p", d.store.active_project);
    try t.expectEqualStrings("", d.store.active_thread);
    try actions.workAction(&d, .{ .set_permission_mode = .{ .mode = "auto" } });
    try actions.workAction(&d, .{ .set_service_tier = .{ .tier = "fast" } });
    try actions.workAction(&d, .{ .send_message = .{ .Text = "# - first message\nsecond line" } });
    const req = try takeRequest(&d, "thread.create");
    defer req.deinit();
    const create = try protocol.parse(protocol.CreateParams, t.allocator, req.params_json);
    defer create.deinit();
    try t.expectEqualStrings("p", create.value.ProjectID);
    try t.expectEqualStrings("first message", create.value.Title);
    try t.expectEqualStrings("codex", create.value.Runtime);
    try t.expectEqualStrings("quick", create.value.Model);
    try t.expectEqualStrings("high", create.value.Effort);
    try t.expectEqualStrings("auto", create.value.PermissionMode);
    try t.expectEqualStrings("fast", create.value.ServiceTier);

    // Completing thread.create dispatches run.send + non-forced thread.generate_title (Go parity)!
    try reply(&d, req.ticket, req.method, req.params_json,
        \\{"ID":"t-new","ProjectID":"p","Title":"first message","Runtime":"codex","Model":"quick"}
    );
    const send_req = try takeRequest(&d, "run.send");
    defer send_req.deinit();
    try t.expect(std.mem.indexOf(u8, send_req.params_json, "\"ThreadID\":\"t-new\"") != null);
    const title_req = try takeRequest(&d, "thread.generate_title");
    defer title_req.deinit();
    try t.expect(std.mem.indexOf(u8, title_req.params_json, "\"ThreadID\":\"t-new\"") != null);
    try t.expect(std.mem.indexOf(u8, title_req.params_json, "\"ExpectedTitle\":\"first message\"") != null);
    try t.expect(std.mem.indexOf(u8, title_req.params_json, "\"Force\":false") != null);

    // Manual regenerate title passes Force:true (Go parity)!
    try actions.workAction(&d, .{ .generate_thread_title = "t-new" });
    const manual_req = try takeRequest(&d, "thread.generate_title");
    defer manual_req.deinit();
    try t.expect(std.mem.indexOf(u8, manual_req.params_json, "\"ThreadID\":\"t-new\"") != null);
    try t.expect(std.mem.indexOf(u8, manual_req.params_json, "\"Force\":true") != null);
}

test "new session canvas displays saved LastRuntime/Model and sends the exact model/agent shown in composer" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.store.connected = true;
    try reply(&d, 0, "snapshot", "{\"ThreadID\":\"\"}",
        \\{"CutoffSeq":1,"Projects":[{"ID":"p1","Name":"shark-cmdb","Path":"/tmp/shark-cmdb"}],"Threads":[]}
    );
    try d.store.select("p1", "");
    d.prefs.value.LastRuntime = "pi";
    d.prefs.value.LastModel = "google-ai-ultra/gemini-4-neon";
    d.prefs.value.LastEffort = "xhigh";

    // 1. Rendering New Session Canvas reflects saved prefs (pi / gemini-4-neon), not hardcoded codex.
    _ = try d.frame(1200, 800, 1, 1.0, false);
    const branch_req = try expectRequest(&d, "git.branches", .{ .ThreadID = "", .ProjectID = "p1" });
    try reply(&d, branch_req, "git.branches", "{}", "{\"current\":\"feat/zui-gui\"}");
    try t.expect(d.work.compose.has_resolved);
    try t.expectEqualStrings("pi", d.work.compose.resolvedRuntime());
    try t.expectEqualStrings("google-ai-ultra/gemini-4-neon", d.work.compose.resolvedModel());

    // 2. If the new-session draft selects Codex / gpt-6.2-sol while prefs still hold pi,
    //    sending from the composer MUST create the thread with Codex / gpt-6.2-sol (exact UI match).
    try d.work.compose.draft().setModel(.{ .runtime = "codex", .model = "gpt-6.2-sol" });
    try d.work.compose.draft().editor.setText("hi from shark-cmdb");
    _ = try d.frame(1200, 800, 1, 1.016, false);
    try t.expectEqualStrings("codex", d.work.compose.resolvedRuntime());
    try t.expectEqualStrings("gpt-6.2-sol", d.work.compose.resolvedModel());

    // Click Send button / trigger Enter on the composer editor.
    _ = d.c.layout.setFocus(root.wb.id("composer.editor"));
    try d.event(.{ .key_down = .{ .code = 13, .scan = 0, .extended = false, .repeated = false, .shift = false, .ctrl = false, .alt = false } });
    _ = try d.frame(1200, 800, 1, 1.032, false);

    const req = try takeRequest(&d, "thread.create");
    defer req.deinit();
    const create = try protocol.parse(protocol.CreateParams, t.allocator, req.params_json);
    defer create.deinit();
    try t.expectEqualStrings("p1", create.value.ProjectID);
    try t.expectEqualStrings("codex", create.value.Runtime);
    try t.expectEqualStrings("gpt-6.2-sol", create.value.Model);
    try t.expectEqualStrings("", create.value.Effort);
    try t.expectEqualStrings("codex", d.prefs.value.LastRuntime);
    try t.expectEqualStrings("gpt-6.2-sol", d.prefs.value.LastModel);
}

test "workbench quota refresh tracks overlapping requests through success and failure" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    try actions.workAction(&d, .{ .refresh_quotas = true });
    try d.rpc("providers.quotas", .{});
    const forced = try takeRequest(&d, "providers.quotas");
    defer forced.deinit();
    try t.expectEqualStrings("{\"force\":true}", forced.params_json);
    try reply(&d, forced.ticket, forced.method, forced.params_json,
        \\{"providers":{"custom":{"provider_id":"custom","quota":{"buckets":[{"used_percent":81}]}}}}
    );
    try t.expect(d.work.quotas_loading);
    const failed = try takeRequest(&d, "providers.quotas");
    defer failed.deinit();
    const failure = root.app.worker.Completion{ .allocator = t.allocator, .method = failed.method, .ticket = failed.ticket, .outcome = .{ .rpc = error.TestQuotaFailure } };
    data.completion(&d, &failure);
    data.project(&d);
    try t.expect(!d.work.quotas_loading);
    try t.expectEqual(@as(f64, 81), d.work.quotas[0].quota.?.buckets.?[0].used_percent);

    // Native subscription updates fetch the daemon's cached probe once per batch.
    d.store.refresh_catalog = false;
    const batch = try protocol.parse(?[]const protocol.DaemonEvent, t.allocator,
        \\[{"kind":"QuotaUpdated","source":"codex"},{"kind":"QuotaUpdated","source":"agy"}]
    );
    defer batch.deinit();
    const events = root.app.worker.Completion{ .allocator = t.allocator, .outcome = .{ .events = batch } };
    data.completion(&d, &events);
    const cached = try takeRequest(&d, "probe");
    defer cached.deinit();
    const params = try protocol.parse(protocol.ProbeParams, t.allocator, cached.params_json);
    defer params.deinit();
    try t.expect(params.value.CachedOnly and !params.value.Force);
}

test "RuntimeInstallFinished immediately refreshes cached runtime availability and drops older stale probes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();

    // Queue an older slow probe before install completes.
    try d.rpc("probe", .{ .Force = true });
    const old_probe = try takeRequest(&d, "probe");
    defer old_probe.deinit();

    const batch = try protocol.parse(?[]const protocol.DaemonEvent, t.allocator,
        \\[{"kind":"RuntimeInstallFinished","source":"installer","thread_id":"opencode"}]
    );
    defer batch.deinit();
    const events = root.app.worker.Completion{ .allocator = t.allocator, .outcome = .{ .events = batch } };
    data.completion(&d, &events);

    const status_req = try takeRequest(&d, "runtime.install.status");
    defer status_req.deinit();
    const fast_probe = try takeRequest(&d, "probe");
    defer fast_probe.deinit();
    const force_probe = try takeRequest(&d, "probe");
    defer force_probe.deinit();

    const fast_params = try protocol.parse(protocol.ProbeParams, t.allocator, fast_probe.params_json);
    defer fast_params.deinit();
    try t.expectEqualStrings("opencode", fast_params.value.Runtime);
    try t.expect(fast_params.value.CachedOnly and !fast_params.value.Force);

    const force_params = try protocol.parse(protocol.ProbeParams, t.allocator, force_probe.params_json);
    defer force_params.deinit();
    try t.expectEqualStrings("opencode", force_params.value.Runtime);
    try t.expect(force_params.value.Force and !force_params.value.CachedOnly);

    // Fast cached probe lands first and marks opencode available.
    try reply(&d, fast_probe.ticket, "probe", fast_probe.params_json,
        \\{"codex":{"ID":"codex","Available":true,"Version":"0.177.4"},"opencode":{"ID":"opencode","Available":true,"Version":"opencode v2.5.1","Path":"C:\\npm\\opencode2.cmd"}}
    );
    try t.expectEqual(@as(usize, 2), d.catalog.runtimes.len);
    try t.expect(d.catalog.runtimes[1].Available);
    try t.expectEqualStrings("opencode v2.5.1", d.catalog.runtimes[1].Version);

    // Older pre-install probe arriving late must not revert opencode back to unavailable.
    try reply(&d, old_probe.ticket, "probe", old_probe.params_json,
        \\{"codex":{"ID":"codex","Available":true,"Version":"0.177.4"},"opencode":{"ID":"opencode","Available":false,"Version":"","Path":""}}
    );
    try t.expect(d.catalog.runtimes[1].Available);
    try t.expectEqualStrings("opencode v2.5.1", d.catalog.runtimes[1].Version);
}

test "Git branch requests follow the worktree across clicks and conversation changes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    const snap =
        \\{"Projects":[{"ID":"p","Path":"D:/repo","Branch":"main"},{"ID":"other","Path":"D:/other"}],
        \\ "Threads":[{"ProjectID":"p","ID":"a","Branch":"old"},{"ProjectID":"p","ID":"b","Worktree":"D:/repo","Branch":"other"},
        \\ {"ProjectID":"p","ID":"c","Worktree":"D:/wt"},{"ProjectID":"p","ID":"d","Worktree":"D:/wt"}]}
    ;
    d.work.workspace_open = false;
    try d.select("p", "a");
    try d.store.applySnapshot(try protocol.parse(protocol.Snapshot, t.allocator, snap), "a");
    d.store.connected = true;
    try data.refreshBranchesIfNeeded(&d);
    const first = try expectRequest(&d, "git.branches", .{ .ThreadID = "a", .ProjectID = "p" });
    const original_scope = d.scope_start;
    try d.select("p", "a");
    try t.expectEqual(original_scope, d.scope_start);
    try d.select("p", "b");
    try data.refreshBranchesIfNeeded(&d);
    try t.expect(d.catalog.branches_loading and !d.catalog.branches_dirty);
    try t.expectEqual(first, d.catalog.branch_ticket);
    try reply(&d, first, "git.branches", "{}", "{\"current\":\"feat/zui-gui\",\"branches\":[{\"name\":\"feat/zui-gui\"}]}");
    try d.event(.{ .focus_change = true });
    try d.select("p", "a");
    try d.select("p", "");
    try d.select("p", "b");
    try data.refreshBranchesIfNeeded(&d);
    data.project(&d);
    try t.expectEqualStrings("feat/zui-gui", d.work.branch_head.?.name);
    try t.expectEqual(@as(usize, 1), d.work.branches.len);
    try t.expect(!d.work.branches_loading and !d.catalog.branches_dirty);
    try t.expectEqual(first, d.catalog.branch_ticket);

    const checkout = try d.submit("git.checkout", .{ .Branch = "topic" });
    _ = try expectRequest(&d, "git.checkout", .{ .Branch = "topic" });
    try d.select("p", "a");
    try reply(&d, checkout, "git.checkout", "{}", "{}");
    const pending = try expectRequest(&d, "git.branches", .{ .ThreadID = "a", .ProjectID = "p" });
    try d.select("p", "c");
    try data.refreshBranchesIfNeeded(&d);
    const wt = try expectRequest(&d, "git.branches", .{ .ThreadID = "c", .ProjectID = "p" });
    try d.select("p", "d");
    try reply(&d, pending, "git.branches", "{}", "{\"current\":\"topic\"}");
    try t.expect(d.catalog.branches_loading and d.catalog.branch_head == null);
    try reply(&d, wt, "git.branches", "{}", "{\"current\":\"wt-tip\"}");
    try t.expectEqualStrings("wt-tip", d.catalog.branch_head.?.name);
    try d.select("other", "");
    try t.expect(d.catalog.branches_dirty and d.catalog.branch_head == null);
}

test "Git branch state tracks active worktree, refreshes on focus and rejects older replies" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    const snap =
        \\{"Projects":[{"ID":"p","Branch":"main"}],"Threads":[{"ProjectID":"p","ID":"t","Branch":"main"},{"ProjectID":"p","ID":"wt","Worktree":"other"}]}
    ;
    d.work.workspace_open = false;
    try d.select("p", "t");
    try d.store.applySnapshot(try protocol.parse(protocol.Snapshot, t.allocator, snap), "t");
    d.store.connected = true;
    try data.refreshBranchesIfNeeded(&d);
    try data.refreshBranchesIfNeeded(&d);
    const initial = try expectRequest(&d, "git.branches", .{ .ThreadID = "t", .ProjectID = "p" });
    try reply(&d, initial, "git.branches", "{}",
        \\{"current":"feat/zui-gui","branches":[{"name":"feat/zui-gui","current":true},{"name":"main"}]}
    );
    data.project(&d);
    try t.expectEqualStrings("feat/zui-gui", d.work.branch_head.?.name);
    try t.expect(!d.work.branches_loading and !d.catalog.branches_dirty);
    try t.expectEqual(@as(usize, 2), d.work.branches.len);

    try d.event(.{ .focus_change = false });
    try t.expect(!d.catalog.branches_dirty);
    try d.event(.{ .focus_change = true });
    try data.refreshBranchesIfNeeded(&d);
    const earlier = try expectRequest(&d, "git.branches", .{ .ThreadID = "t", .ProjectID = "p" });
    try data.requestBranches(&d, "p", "t");
    const later = try expectRequest(&d, "git.branches", .{ .ThreadID = "t", .ProjectID = "p" });
    try reply(&d, later, "git.branches", "{}", "{\"current\":\"new-branch\",\"branches\":[]}");
    try reply(&d, earlier, "git.branches", "{}", "{\"current\":\"old-branch\"}");
    data.project(&d);
    try t.expectEqualStrings("new-branch", d.work.branch_head.?.name);
    try t.expectEqual(@as(usize, 0), d.work.branches.len);

    try data.requestBranches(&d, "p", "t");
    const stale = try expectRequest(&d, "git.branches", .{ .ThreadID = "t", .ProjectID = "p" });
    try d.select("p", "wt");
    try d.store.applySnapshot(try protocol.parse(protocol.Snapshot, t.allocator, snap), "wt");
    try data.refreshBranchesIfNeeded(&d);
    const active = try expectRequest(&d, "git.branches", .{ .ThreadID = "wt", .ProjectID = "p" });
    try reply(&d, stale, "git.branches", "{}", "{\"current\":\"main\"}");
    data.project(&d);
    try t.expect(d.work.branches_loading and d.work.branch_head == null and d.work.branches.len == 0);
    try reply(&d, active, "git.branches", "{}", "{\"branches\":[{\"name\":\"other\",\"current\":true}]}");
    data.project(&d);
    try t.expectEqualStrings("other", d.work.branch_head.?.name);
    try t.expect(!d.work.branches_loading);

    try reply(&d, active + 1, "git.checkout", "{}", "{}");
    const updated = try expectRequest(&d, "git.branches", .{ .ThreadID = "wt", .ProjectID = "p" });
    try reply(&d, updated, "git.branches", "{}", "{\"current\":\"checked-out\"}");
    data.project(&d);
    try t.expectEqualStrings("checked-out", d.work.branch_head.?.name);
}

test "startup hydrates daemon-wide catalogs across initial scope selection" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    const online: root.app.worker.Completion = .{ .allocator = t.allocator, .outcome = .{ .connection = null } };
    try d.store.consumeCompletion(&online);
    _ = try data.drainStore(&d, d.worker.?);
    try t.expect(d.work.quotas_loading);
    const ping = try takeRequest(&d, "ping");
    ping.deinit();
    const settings = try takeRequest(&d, "settings.get");
    defer settings.deinit();
    const snapshot = try takeRequest(&d, "snapshot");
    defer snapshot.deinit();
    try reply(&d, snapshot.ticket, snapshot.method, snapshot.params_json,
        \\{"Projects":[{"ID":"p"}],"Threads":[{"ProjectID":"p","ID":"t"}]}
    );
    try t.expectEqualStrings("t", d.store.active_thread);
    const probe = try takeRequest(&d, "probe");
    defer probe.deinit();
    const params = try protocol.parse(protocol.ProbeParams, t.allocator, probe.params_json);
    defer params.deinit();
    try t.expect(params.value.CachedOnly);
    try reply(&d, probe.ticket, probe.method, probe.params_json,
        \\{"agy":{"Name":"AGY"},"claude":{"Name":"Claude Code"},"codex":{"Name":"Codex"},"dim":{"Name":"DimAgent","Models":[{"id":"pro","efforts":["low","high"],"default_effort":"high","context_window":{"max":12345},"tool_calling":true}],"Capabilities":{"tools":{"State":"available"}}},"pi":{"Name":"Pi"}}
    );
    const usage = try takeRequest(&d, "usage.stats");
    defer usage.deinit();
    try reply(&d, usage.ticket, usage.method, usage.params_json, "{}");
    const quotas = try takeRequest(&d, "providers.quotas");
    defer quotas.deinit();
    try reply(&d, quotas.ticket, quotas.method, quotas.params_json,
        \\{"providers":{"custom":{"provider_id":"custom"}}}
    );
    try reply(&d, settings.ticket, settings.method, settings.params_json,
        \\{"settings":{"model_providers":[{"id":"custom","enabled":true}]}}
    );
    data.project(&d);
    try t.expect(!d.work.quotas_loading and d.work.now_unix > 0);
    try t.expectEqualStrings("custom", d.work.quotas[0].provider_id);
    try t.expectEqual(5, d.modal.data.runtimes.len);
    try t.expectEqual(5, d.work.runtimes.len);
    for (d.work.runtimes, d.modal.data.runtimes, [_][]const u8{ "agy", "claude", "codex", "dim", "pi" }, [_][]const u8{ "AGY", "Claude Code", "Codex", "DimAgent", "Pi" }) |work, modal, id, display| {
        try t.expectEqualStrings(id, work.ID);
        try t.expectEqualStrings(id, modal.ID);
        try t.expectEqualStrings(display, work.Name);
        try t.expectEqualStrings(display, modal.Name);
    }
    const dim = d.work.runtimes[3];
    const model = dim.Models.?[0];
    try t.expectEqualStrings("high", model.default_effort);
    try t.expectEqualStrings("low", model.efforts.?[0]);
    try t.expectEqual(12345, model.context_window.?.max);
    try t.expect(model.tool_calling.?);
    try t.expectEqualStrings("available", dim.Capabilities.?.map.get("tools").?.State);
    try t.expectEqualStrings("custom", d.modal.data.settings.model_providers.?[0].id);
    try t.expectEqualStrings("custom", d.studio.hud.providers[0].id);
    try t.expect(d.store.usage != null);
}

test "Model Studio targets the action runtime and thread config uses the canonical ID" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    try d.store.select("p", "t");
    d.prefs.value.LastRuntime = "agy";
    d.catalog.settings_json = try t.allocator.dupe(u8,
        \\{"settings":{"runtimes":{"agy":{"model":"keep"},"codex":{"other":1}}}}
    );
    try actions.settingsAction(&d, .{ .select_model_default = .{ .provider = "CoDeX", .model = "new", .effort = "high" } });
    const save = try takeRequest(&d, "settings.save");
    defer save.deinit();
    const body = try protocol.parse(protocol.Settings, t.allocator, save.params_json);
    defer body.deinit();
    try t.expectEqualStrings("keep", body.value.runtimes.?.map.get("agy").?.model);
    try t.expectEqualStrings("new", body.value.runtimes.?.map.get("codex").?.model);
    try t.expectEqualStrings("codex", d.prefs.value.LastRuntime);
    try actions.workAction(&d, .{ .select_model = .{ .runtime = "DimAgent", .model = "pro" } });
    const config = try takeRequest(&d, "thread.config");
    defer config.deinit();
    const mutation = try protocol.parse(protocol.ThreadConfigParams, t.allocator, config.params_json);
    defer mutation.deinit();
    try t.expectEqualStrings("dim", mutation.value.Runtime.?);
    try t.expectEqualStrings("t", mutation.value.ThreadID);
    try t.expectError(error.UnknownRuntime, actions.settingsAction(&d, .{ .select_model_default = .{ .provider = "missing", .model = "oops" } }));
}

test "scrolling up at the chat boundary requests older rows and system appearance follows Windows" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.bind(null);
    try d.store.select("p", "t");
    try reply(&d, 0, "snapshot", "{\"ThreadID\":\"t\"}",
        \\{"Threads":[{"ID":"t","ProjectID":"p"}],"Timeline":[{"ID":"last","Seq":80,"Kind":"user","Text":"latest"}],"HasOlder":true}
    );
    try actions.settingsCommand(&d, .{ .set_appearance = .system });
    const dark = root.ui.platform.systemPrefersDark();
    d.system_dark = !dark;
    d.refreshSystemAppearance();
    _ = try d.frame(960, 640, 1, 1, false);
    const branch_req = try expectRequest(&d, "git.branches", .{ .ThreadID = "t", .ProjectID = "p" });
    try reply(&d, branch_req, "git.branches", "{}", "{\"current\":\"\"}");
    const changes = try takeRequest(&d, "changes");
    defer changes.deinit();
    try reply(&d, changes.ticket, changes.method, changes.params_json,
        \\[{"Path":"main.zig","Added":12,"Removed":4},{"Path":"build.zig","Added":3,"Removed":1}]
    );
    try t.expectEqual(@as(usize, 2), d.work.changes.files);
    try t.expectEqual(@as(i64, 15), d.work.changes.added);
    try t.expectEqual(@as(i64, 5), d.work.changes.removed);
    try t.expectEqual(dark, d.c.palette.dark);
    try t.expectEqual(@as(f32, 14), d.work.chat_font_size);
    try t.expect(!d.store.loading_older);
    const bounds = for (d.c.layout.regions.items) |region| {
        if (region.id == root.wb.id("chat.list")) break region.rect;
    } else return error.MissingTimeline;
    try d.c.feed(.{ .scroll = .{ .at = .{ .x = bounds.x + 20, .y = bounds.y + 12 }, .dy = -120, .source = .trackpad } });
    _ = try d.frame(960, 640, 1, 1.016, false);
    const pill = for (d.c.layout.regions.items) |region| {
        if (region.id == root.wb.id("header.changes")) break region.rect;
    } else return error.MissingDiffPill;
    try t.expect(pill.y >= d.work.stage_rect.y and pill.bottom() <= d.work.content_rect.y);
    const request = try takeRequest(&d, "history");
    defer request.deinit();
    try t.expect(d.store.loading_older);
    try d.store.select("p", "other");
    try reply(&d, request.ticket, request.method, request.params_json, "{\"Entries\":[{\"ID\":\"wrong thread\",\"Seq\":5}]}");
    try t.expectEqual(0, d.store.timeline.len);
    try t.expectEqual(0, d.store.oldest_seq);
    try t.expect(!d.store.loading_older and !d.store.has_older);
}

test "history starts one page before the top on upward scroll and stays idle without input" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.bind(null);
    try d.store.select("p", "t");
    var entries: [36]protocol.Entry = undefined;
    var names: [entries.len][16]u8 = undefined;
    for (&entries, &names, 0..) |*e, *name, i| {
        const id = try std.fmt.bufPrint(name, "row{d}", .{i});
        e.* = .{ .Seq = @intCast(81 + i), .ID = id, .RunID = id, .Kind = "input", .Text = "A message" };
    }
    const snap = try std.json.Stringify.valueAlloc(t.allocator, .{ .Threads = .{.{ .ID = "t", .ProjectID = "p" }}, .Timeline = &entries, .HasOlder = true }, .{});
    defer t.allocator.free(snap);
    try reply(&d, 0, "snapshot", "{\"ThreadID\":\"t\"}", snap);
    d.catalog.branches_dirty = false;
    d.refresh_change_summary = false;
    _ = try d.frame(960, 640, 1, 1, false);
    const list = &d.work.timeline.list;
    list.scrollTo(230);
    _ = try d.frame(960, 640, 1, 1.016, false);
    try t.expect(!d.store.loading_older);
    const bounds = for (d.c.layout.regions.items) |region| {
        if (region.id == root.wb.id("chat.list")) break region.rect;
    } else return error.MissingTimeline;
    try d.c.feed(.{ .scroll = .{ .at = .{ .x = bounds.x + 20, .y = bounds.y + 12 }, .dy = -30, .source = .trackpad } });
    _ = try d.frame(960, 640, 1, 1.032, false);
    try t.expect(list.scroll_y > 1 and d.store.loading_older);
    const page = try takeRequest(&d, "history");
    defer page.deinit();
    try reply(&d, page.ticket, page.method, page.params_json,
        \\{"Entries":[{"ID":"early","Seq":80,"Kind":"input","Text":"earlier"}],"HasOlder":true}
    );
    _ = try d.frame(960, 640, 1, 1.048, false);
    try t.expect(!d.store.loading_older);
    try t.expectEqual(80, d.store.oldest_seq);
    try t.expectEqualStrings("earlier", d.store.timeline[0].Text);
}

test "older history requests deduplicate, retry, prepend and stop at exhaustion" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    try d.store.select("p", "t");
    const snap =
        \\{"CutoffSeq":90,"Timeline":[{"ID":"b","Seq":82,"Text":"live"}],"HasOlder":true}
    ;
    try reply(&d, 0, "snapshot", "{\"ThreadID\":\"t\"}", snap);
    try d.loadOlderHistory();
    const failed = try takeRequest(&d, "history");
    defer failed.deinit();
    try t.expectError(error.FileNotFound, failHistory(&d, failed.ticket));
    try t.expect(!d.store.loading_older and d.store.has_older);
    try d.loadOlderHistory();
    try d.loadOlderHistory();
    const page = try takeRequest(&d, "history");
    defer page.deinit();
    try t.expect(d.worker.?.take() == null);
    const params = try protocol.parse(protocol.HistoryParams, t.allocator, page.params_json);
    defer params.deinit();
    try t.expectEqualStrings("t", params.value.ThreadID);
    try t.expectEqual(82, params.value.Before);
    try t.expectEqual(80, params.value.Limit);
    try reply(&d, page.ticket, page.method, page.params_json,
        \\{"Entries":[{"ID":"a","Seq":3,"Kind":"subagent"},{"ID":"b","Seq":82,"Kind":"peer","Text":"stale"}],"HasOlder":true}
    );
    try t.expectEqual(1, d.store.timeline_agent_count);
    try t.expectEqual(3, d.store.oldest_seq);
    try t.expectEqual(2, d.store.timeline.len);
    try t.expectEqualStrings("live", d.store.timeline[1].Text);
    try d.loadOlderHistory();
    const last = try takeRequest(&d, "history");
    defer last.deinit();
    try reply(&d, last.ticket, last.method, last.params_json,
        \\{"Entries":[{"ID":"first","Seq":1}],"HasOlder":false}
    );
    try d.store.applySnapshot(try protocol.parse(protocol.Snapshot, t.allocator, snap), "t");
    try t.expectEqualStrings("first", d.store.timeline[0].ID);
    try t.expectEqual(1, d.store.oldest_seq);
    try t.expect(!d.store.has_older and !d.store.loading_older);
    try d.loadOlderHistory();
    try t.expect(d.worker.?.take() == null);
}

fn failHistory(d: *D, ticket: u64) !void {
    return d.store.consumeCompletion(&.{ .allocator = t.allocator, .ticket = ticket, .method = "history", .outcome = .{ .rpc = error.FileNotFound } });
}

test "desktop terminal slider and font edits preserve the full saved transparency object" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "layout.json", .data =
        \\{"TerminalAppearance":{"BackgroundTransparency":{"Set":true,"Value":81,"future":9},"CursorOpacity":{"Set":true,"Value":37}}}
    });
    const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    var d = try D.init(t.allocator, t.io, .{ .dir = path, .persist = true }, null);
    defer d.deinit();
    var terminal: root.settings.Terminal = .{ .background_transparency = 0 };
    try actions.settingsAction(&d, .{ .set_terminal = terminal });
    try d.flush();
    terminal.background_transparency = null;
    terminal.size = 18;
    try actions.settingsAction(&d, .{ .set_terminal = terminal });
    try d.flush();
    const saved = try root.app.prefs.load(t.allocator, t.io, path);
    defer saved.deinit();
    const style = saved.value.TerminalAppearance.?.object;
    const percent = style.get("BackgroundTransparency").?.object;
    try t.expect(percent.get("Set").?.bool);
    try t.expectEqual(0, percent.get("Value").?.integer);
    try t.expectEqual(9, percent.get("future").?.integer);
    try t.expectEqual(37, style.get("CursorOpacity").?.object.get("Value").?.integer);
    try t.expectEqual(18, saved.value.terminalStyle().size);
}

test "terminal appearance projects Go and legacy JSON into the live terminal" {
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    const cases = [_]struct {
        json: []const u8,
        size: f32,
        expected: root.workspace.terminal_view.Appearance,
    }{
        .{
            .json =
            \\{"FontSize":19,"BackgroundTransparency":{"Set":true,"Value":81},"CursorShape":2,"CursorOpacity":{"Set":true,"Value":37},"Foreground":{"R":1,"G":2,"B":3,"A":128},"Background":"#102030","CursorColor":"#ef225540"}
            ,
            .size = 19,
            .expected = .{ .bg_transparency_set = true, .bg_transparency = 81, .cursor_shape = .bar, .cursor_opacity = 37, .cursor_opacity_set = true, .fg_color = root.ui.theme.rgba(1, 2, 3, 128.0 / 255.0), .bg_color = root.ui.theme.hex(0x102030), .cursor_color = root.ui.theme.rgba(239, 34, 85, 64.0 / 255.0) },
        },
        .{
            .json =
            \\{"FontSize":78,"BackgroundTransparency":0,"CursorOpacity":0,"CursorShape":"underline","Foreground":{"R":1,"G":2,"B":3,"A":0},"Background":"#abcdef80"}
            ,
            .size = 40,
            .expected = .{ .bg_transparency_set = true, .cursor_shape = .underline, .cursor_opacity = 0, .cursor_opacity_set = true, .bg_color = root.ui.theme.rgba(171, 205, 239, 128.0 / 255.0) },
        },
        .{
            .json =
            \\{"FontSize":3,"BackgroundTransparency":{"Set":false,"Value":70},"CursorStyle":1,"CursorOpacity":{"Set":false,"Value":0},"CursorColor":"#invalid"}
            ,
            .size = 8,
            .expected = .{ .cursor_shape = .block },
        },
        .{ .json =
        \\{"CursorStyle":"bar","BackgroundTransparency":54,"CursorOpacity":74}
        , .size = 13, .expected = .{ .cursor_shape = .bar, .bg_transparency_set = true, .bg_transparency = 54, .cursor_opacity = 74, .cursor_opacity_set = true } },
        .{ .json = "{}", .size = 13, .expected = .{} },
    };
    for (cases) |case| {
        d.prefs.value.TerminalAppearance = try std.json.parseFromSliceLeaky(std.json.Value, d.prefs.arena.allocator(), case.json, protocol.parse_options);
        data.project(&d);
        try t.expectEqual(case.size, d.pane.terminal.font_size);
        try t.expectEqualDeep(case.expected, d.pane.terminal.appearance);
    }
}

const cli_status =
    \\{"tabs":[{"block_id":"ext-1","host_kind":"external","title":"Window","focused":true,"shown":true},
    \\{"block_id":"vpty-2","parent_id":"ext-1","title":"Saved title","live_title":"Active shell","agent_kind":"codex","host_kind":"builtin","host_id":"builtin","host_label":"Native","shell_label":"PowerShell","cwd":"saved","live_cwd":"live","live":true},
    \\{"block_id":"vpty-3","host_kind":"builtin","title":"Stopped","cwd":"original","exited":0}],
    \\"last_spawned_block_id":"vpty-2","capabilities":{"config":{"host":"builtin","shell":"pwsh"},"hosts":[{"id":"builtin","name":"Built-in host"}],"shells":[{"id":"pwsh","name":"PowerShell 7"}]}}
;

test "CLI status reconciles saved, spawned, focused and first tabs across thread scopes" {
    var d = try D.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.scope_start = 1000;
    d.prefs.value.ActiveCLIBlockID = "vpty-3";
    try reply(&d, 1, "tern.status", "null", cli_status);
    try t.expectEqualStrings("vpty-3", d.work.active_cli_block);
    try t.expect(d.activeCliTab().?.exited);
    try t.expectEqualStrings("original", d.activeCliTab().?.cwd);
    try t.expectEqualStrings("ext-1", d.studio.tern.panes[1].parent_id);
    try t.expectEqualStrings("Active shell", d.studio.tern.panes[1].title);
    try t.expectEqual(root.studio.tern_dag.Status.exited, d.studio.tern.panes[2].status);
    try t.expectEqual(@as(usize, 3), d.work.cli_tabs.len);
    try t.expectEqualStrings("Built-in host", d.work.cli_host_label);
    try t.expectEqualStrings("PowerShell 7", d.work.cli_shell_label);
    try d.setActiveCliBlock("missing");
    try reply(&d, 2, "tern.status", "null", cli_status);
    const active = d.activeCliTab().?;
    try t.expectEqualStrings("vpty-2", active.block_id);
    try t.expectEqualStrings("codex", active.agent_kind);
    try t.expectEqualStrings("Active shell", active.title);
    try t.expectEqualStrings("live", active.cwd);
    try t.expectEqualStrings("Native", active.host_label);
    try t.expectEqualStrings("PowerShell", active.shell_label);
    try t.expect(active.live and !active.exited);
    try reply(&d, 3, "tern.status", "null",
        \\{"tabs":[{"block_id":"first"},{"block_id":"focused","focused":true}],"capabilities":{"default_host":"wt","hosts":[{"id":"wt","name":"Windows Terminal"}],"shell_label":"cmd"}}
    );
    try t.expectEqualStrings("focused", d.work.active_cli_block);
    try t.expectEqualStrings("Windows Terminal", d.work.cli_host_label);
    try t.expectEqualStrings("cmd", d.work.cli_shell_label);
    try reply(&d, 4, "tern.status", "null",
        \\{"tabs":[{"block_id":"first"},{"block_id":"last"}]}
    );
    try t.expectEqualStrings("first", d.work.active_cli_block);
    try reply(&d, 5, "tern.status", "null", "{\"tabs\":null}");
    try t.expectEqualStrings("", d.prefs.value.ActiveCLIBlockID);
    try t.expect(d.work.cli_composing and d.work.cli_tabs.len == 0 and d.studio.tern.focused == null);
}

test "desktop routes CLI and GUI terminal attach, stream, input, resize and restart by target" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    try d.store.select("project", "gui");
    try d.setSurface(.cli);
    const status = try expectRequest(&d, "tern.status", null);
    _ = try expectRequest(&d, "tern.config.get", .{ .force = false });
    try reply(&d, status, "tern.status", "null", cli_status);
    const owner = &d.attachment;
    const initial = .{ .Cols = @as(u16, 80), .Rows = @as(u16, 24) };
    const first = try expectRequest(&d, "tern.pty.attach", .{ .block_id = "vpty-2", .attachment = owner, .protocol = @as(u8, 1), .size = initial });
    data.project(&d);
    try t.expect(d.pane.terminal.connecting and !d.pane.terminal.exited);
    try d.select("next-project", "gui");
    try t.expect(d.scope_start > first);
    try reply(&d, first, "tern.pty.attach", "{}", "{\"Protocol\":1}");
    try t.expect(d.terminal_ready and !d.catalog.pending_terminal);
    try expectStream(&d, "tern.pty.stream", .{ .block_id = "vpty-2", .attachment = owner, .after = @as(i64, 0) });
    _ = try expectRequest(&d, "tern.pty.layout", .{ .block_id = "vpty-2", .attachment = owner });
    _ = try expectRequest(&d, "tern.pty.resize", .{ .block_id = "vpty-2", .attachment = owner, .pane = @as(i32, 0), .size = initial });
    d.terminal_pane = 7;
    try actions.workspaceAction(&d, .{ .terminal_input = "\x00\xff" });
    _ = try expectRequest(&d, "tern.pty.input", .{ .block_id = "vpty-2", .attachment = owner, .pane = @as(i32, 7), .input = "AP8=" });
    const measured = .{ .Cols = @as(u16, 118), .Rows = @as(u16, 32) };
    try actions.workspaceAction(&d, .{ .terminal_resize = .{ .cols = measured.Cols, .rows = measured.Rows } });
    _ = try expectRequest(&d, "tern.pty.resize", .{ .block_id = "vpty-2", .attachment = owner, .pane = @as(i32, 7), .size = measured });
    try actions.workspaceAction(&d, .terminal_restart);
    _ = try expectRequest(&d, "tern.reopen", .{ .block_id = "vpty-2" });
    try d.pane.terminal.feed("previous session");
    try actions.workAction(&d, .{ .cli_select_tab = "vpty-3" });
    _ = try expectRequest(&d, "tern.focus", .{ .block_id = "vpty-3" });
    const late = try expectRequest(&d, "tern.pty.attach", .{ .block_id = "vpty-3", .attachment = owner, .protocol = @as(u8, 1), .size = initial });
    data.project(&d);
    try t.expect(d.terminal_worker == null and d.pane.terminal.exited and d.pane.terminal.connecting);
    var clean = try d.pane.terminal.terminal.?.snapshotGrid(t.allocator);
    defer clean.deinit();
    try t.expect(clean.at(0, 0).?.codepoint != 'p');
    try actions.workAction(&d, .{ .cli_select_tab = "ext-1" });
    _ = try expectRequest(&d, "tern.focus", .{ .block_id = "ext-1" });
    try t.expect(!d.terminalVisible() and d.pane.terminal.terminal == null);
    d.work.surface = .desktop;
    d.work.workspace_open = true;
    d.pane.tab = .terminal;
    try actions.workspaceAction(&d, .terminal_restart);
    const gui = try expectRequest(&d, "terminal.attach", .{ .ThreadID = "gui", .Attachment = owner, .protocol = @as(u8, 1), .Reopen = true, .size = initial });
    // Neither a successful nor a failed attach from the previous block may take this stream.
    try reply(&d, late, "tern.pty.attach", "{}", "{\"Protocol\":1}");
    data.completion(&d, &.{ .allocator = t.allocator, .ticket = late, .method = "tern.pty.attach", .outcome = .{ .rpc = error.Canceled } });
    try t.expect(!d.terminal_ready and d.catalog.pending_terminal and !d.terminal_is_cli);
    try reply(&d, gui, "terminal.attach", "{}", "{\"Protocol\":1}");
    try expectStream(&d, "terminal.stream", .{ .ThreadID = "gui", .Attachment = owner, .after = @as(i64, 0) });
    _ = try expectRequest(&d, "terminal.layout", .{ .ThreadID = "gui", .Attachment = owner });
    _ = try expectRequest(&d, "terminal.resize", .{ .ThreadID = "gui", .Attachment = owner, .pane = @as(i32, 0), .size = initial });
    try actions.workspaceAction(&d, .{ .terminal_input = "hi" });
    _ = try expectRequest(&d, "terminal.input", .{ .ThreadID = "gui", .Attachment = owner, .pane = @as(i32, 0), .input = "aGk=" });
    try actions.workspaceAction(&d, .terminal_restart);
    const stop = try expectRequest(&d, "terminal.stop", .{ .ThreadID = "gui", .Attachment = owner });
    try reply(&d, stop, "terminal.stop", "{\"ThreadID\":\"gui\"}", "true");
    const retry = try takeRequest(&d, "terminal.attach");
    defer retry.deinit();
    const denied = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"mock","error":{"code":"conflict","message":"attachment rejected"}}
    , "mock");
    defer denied.deinit();
    data.completion(&d, &.{ .allocator = t.allocator, .ticket = retry.ticket, .method = retry.method, .outcome = .{ .rpc = denied } });
    try t.expect(!d.catalog.pending_terminal and !d.terminal_ready and d.pane.terminal.terminal == null);
    try actions.workspaceAction(&d, .terminal_restart);
    _ = try expectRequest(&d, "terminal.attach", .{ .ThreadID = "gui", .Attachment = owner, .protocol = @as(u8, 1), .Reopen = true, .size = initial });
}

test "CLI launch, mutation replies and events refresh status and terminal controls open settings or clear" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.work.surface = .cli;
    d.scope_start = 100;
    try reply(&d, 1, "snapshot", "{}", "{\"Projects\":[]}");
    _ = try expectRequest(&d, "tern.status", null);
    _ = try expectRequest(&d, "tern.config.get", .{ .force = false });
    try reply(&d, 2, "tern.config.get", "{}", "{\"host_label\":\"Native\",\"shell_label\":\"sh\"}");
    try actions.workspaceAction(&d, .terminal_clear);
    try actions.workAction(&d, .open_terminal_settings);
    try t.expect(d.modal.open and d.modal.tab == .cli_terminal);
    _ = try expectRequest(&d, "tern.config.get", .{ .force = false });
    d.modal.show(.appearance);
    try actions.workspaceAction(&d, .terminal_open_settings);
    try t.expect(d.modal.open and d.modal.tab == .cli_terminal);
    _ = try expectRequest(&d, "tern.config.get", .{ .force = false });
    d.work.cli_composing = true;
    try actions.workAction(&d, .{ .cli_spawn = .{ .project_id = "p", .agent = "codex", .prompt = "hello" } });
    const spawn = try expectRequest(&d, "tern.spawn", .{ .project_id = "p", .agent_kind = "codex", .initial_prompt = "hello" });
    try reply(&d, spawn, "tern.spawn", "{}", "{\"block_id\":\"vpty-2\"}");
    try t.expect(!d.work.cli_composing and d.prefs_dirty);
    try t.expectEqualStrings("vpty-2", d.prefs.value.ActiveCLIBlockID);
    const status = try expectRequest(&d, "tern.status", null);
    try reply(&d, status, "tern.status", "null", cli_status);
    const attach = try takeRequest(&d, "tern.pty.attach");
    defer attach.deinit();
    try d.pane.terminal.feed("keep?");
    try actions.workspaceAction(&d, .terminal_clear);
    var grid = try d.pane.terminal.terminal.?.snapshotGrid(t.allocator);
    defer grid.deinit();
    try t.expect(grid.at(0, 0).?.codepoint != 'k' and grid.cursor.x == 0 and grid.cursor.y == 0);
    data.completion(&d, &.{ .allocator = t.allocator, .ticket = attach.ticket, .method = attach.method, .outcome = .{ .rpc = error.Canceled } });
    try t.expect(!d.catalog.pending_terminal and d.pane.terminal.terminal == null);
    try actions.workAction(&d, .{ .cli_close_tab = "vpty-2" });
    const close = try expectRequest(&d, "tern.close", .{ .block_id = "vpty-2" });
    try t.expectEqualStrings("ext-1", d.work.active_cli_block);
    try reply(&d, close, "tern.close", "{\"block_id\":\"vpty-2\"}", "true");
    _ = try expectRequest(&d, "tern.status", null);
    try actions.workAction(&d, .{ .cli_reopen_tab = "vpty-3" });
    const reopen = try expectRequest(&d, "tern.reopen", .{ .block_id = "vpty-3" });
    try reply(&d, reopen, "tern.reopen", "{\"block_id\":\"vpty-3\"}", "{\"block_id\":\"vpty-3\"}");
    _ = try expectRequest(&d, "tern.status", null);
    try reply(&d, 9, "tern.focus", "{\"block_id\":\"ext-1\"}", "true");
    _ = try expectRequest(&d, "tern.status", null);
    const batch = try protocol.parse(?[]const protocol.DaemonEvent, t.allocator, "[{\"kind\":\"tern.updated\"},{\"kind\":\"tern.closed\"}]");
    defer batch.deinit();
    data.completion(&d, &.{ .allocator = t.allocator, .outcome = .{ .events = batch } });
    _ = try expectRequest(&d, "tern.status", null);
    try actions.workAction(&d, .{ .cli_spawn = .{ .project_id = "p", .agent = "shell", .prompt = "" } });
    _ = try expectRequest(&d, "tern.spawn", .{ .project_id = "p", .agent_kind = "shell" });
}

test "CLI detection, forced refresh and saved config use the Tern RPC schema" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    try d.settingsTab(.cli_terminal);
    const get = try takeRequest(&d, "tern.config.get");
    defer get.deinit();
    try t.expectEqualStrings("{\"force\":false}", get.params_json);
    try reply(&d, get.ticket, get.method, get.params_json,
        \\{"config":{"host":"builtin","shell":"nushell","program_resume":false},"hosts":[{"id":"builtin","name":"Native","kind":"builtin","available":true}],"shells":[{"id":"nushell","name_zh":"Nu","available":true,"path":"nu.exe"}],"launch_preview":"nu.exe"}
    );
    const caps = d.store.cli_capabilities.?.value;
    data.project(&d);
    try t.expectEqualStrings("Native", d.work.cli_host_label);
    try t.expectEqualStrings("Nu", d.work.cli_shell_label);
    try t.expectEqualStrings("nu.exe", d.modal.data.cli_capabilities.launch_preview);
    try t.expectEqualStrings("builtin", caps.hosts.?[0].id);
    try t.expectEqualStrings("nu.exe", caps.shells.?[0].path);
    try t.expectEqualStrings("nu.exe", caps.launch_preview);
    try t.expectEqualStrings("nushell", caps.config.shell);
    try t.expect(!caps.config.program_resume.?);
    try actions.refreshCliTerminal(&d);
    const refresh = try takeRequest(&d, "tern.config.get");
    defer refresh.deinit();
    try t.expectEqualStrings("{\"force\":true}", refresh.params_json);
    d.catalog.settings_json = try t.allocator.dupe(u8, "{\"settings\":{\"future\":17}}");
    var cfg = caps.config;
    cfg.host = "custom";
    cfg.custom_host_path = "host.exe";
    cfg.custom_host_args = "--cwd {cwd}";
    cfg.custom_shell_path = "nu.exe";
    cfg.custom_shell_args = "--login";
    cfg.tern_path = "tern.exe";
    try actions.saveCliTerminal(&d, cfg);
    const save = try takeRequest(&d, "tern.config.save");
    defer save.deinit();
    const sent = try protocol.parse(protocol.CliTerminal, t.allocator, save.params_json);
    defer sent.deinit();
    try t.expectEqualStrings("tern.exe", sent.value.tern_path);
    try t.expectEqualStrings("--cwd {cwd}", sent.value.custom_host_args);
    try t.expectEqualStrings("--login", sent.value.custom_shell_args);
    try t.expect(!sent.value.program_resume.?);
    try reply(&d, save.ticket, save.method, save.params_json, "{\"config\":{\"host\":\"custom\"}}");
    try t.expectEqualStrings("custom", d.store.cli_capabilities.?.value.config.host);
    try t.expect(d.store.refresh_settings);
}

test "provider CRUD, endpoint discovery and catalog refresh preserve settings and model extensions" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.catalog.settings_json = try t.allocator.dupe(u8,
        \\{"settings":{"future":9,"cli_terminal":{"host":"builtin","shell":"nushell"},"model_providers":null}}
    );
    var cfg: protocol.ProviderConfig = .{ .id = "local", .name = "Local", .api = "openai", .base_url = "http://localhost", .enabled = true };
    try actions.saveProvider(&d, cfg);
    const create = try takeRequest(&d, "settings.save");
    defer create.deinit();
    const response =
        \\{"settings":{"future":9,"cli_terminal":{"host":"builtin","shell":"nushell"},"model_providers":[{"id":"local","future_provider":7,"models":[{"id":"one","enabled":false,"limits":{"max":99}},{"id":"manual","enabled":true}]}]}}
    ;
    try reply(&d, create.ticket, create.method, create.params_json, response);
    const probe = try takeRequest(&d, "probe");
    probe.deinit();
    const quotas = try takeRequest(&d, "providers.quotas");
    quotas.deinit();
    try actions.testProviderConnection(&d, cfg, "one");
    const test_req = try takeRequest(&d, "providers.test_connection");
    defer test_req.deinit();
    const test_params = try protocol.parse(protocol.TestProviderConnectionParams, t.allocator, test_req.params_json);
    defer test_params.deinit();
    try t.expectEqualStrings("one", test_params.value.test_model);
    try reply(&d, test_req.ticket, test_req.method, test_req.params_json, "{\"ok\":true,\"latency_ms\":5}");
    try t.expect(std.mem.indexOf(u8, d.catalog.provider_status, "5 ms") != null);
    try actions.fetchProviderModels(&d, cfg);
    const fetch = try takeRequest(&d, "providers.fetch_models");
    defer fetch.deinit();
    try reply(&d, fetch.ticket, fetch.method, fetch.params_json,
        \\{"models":[{"id":"one","enabled":true},{"id":"new","enabled":true,"future_model":11}]}
    );
    try t.expectEqual(3, d.catalog.fetched_models.len);
    try t.expect(!d.catalog.fetched_models[0].enabled);
    cfg.name = "Renamed";
    cfg.enabled = false;
    cfg.agents = &.{"pi"};
    cfg.models = d.catalog.fetched_models;
    try actions.saveProvider(&d, cfg);
    const edit = try takeRequest(&d, "settings.save");
    defer edit.deinit();
    const body = try protocol.parse(std.json.Value, t.allocator, edit.params_json);
    defer body.deinit();
    const saved = body.value.object.get("model_providers").?.array.items[0].object;
    try t.expectEqualStrings("Renamed", saved.get("name").?.string);
    try t.expect(!saved.get("enabled").?.bool);
    try t.expectEqual(7, saved.get("future_provider").?.integer);
    try t.expectEqual(99, saved.get("models").?.array.items[0].object.get("limits").?.object.get("max").?.integer);
    try t.expectEqual(11, saved.get("models").?.array.items[1].object.get("future_model").?.integer);
    try actions.deleteProvider(&d, "local");
    const del = try takeRequest(&d, "settings.save");
    defer del.deinit();
    const deleted = try protocol.parse(std.json.Value, t.allocator, del.params_json);
    defer deleted.deinit();
    try t.expectEqual(0, deleted.value.object.get("model_providers").?.array.items.len);
    try t.expectEqual(9, deleted.value.object.get("future").?.integer);
    try t.expectEqualStrings("nushell", deleted.value.object.get("cli_terminal").?.object.get("shell").?.string);
}
test "consecutive Model Studio saves preserve daemon fields outside the editor" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    var d = try D.init(t.allocator, t.io, .{ .persist = false, .dir = dir }, null);
    defer d.deinit();
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .data_dir = dir, .io = t.io }, null, null);
    d.catalog.settings_json = try t.allocator.dupe(u8,
        \\{"settings":{"future":7,"runtimes":{"pi":{"custom":12}},"model_providers":[{"id":"local","other":true}]}}
    );
    try actions.settingsAction(&d, .{ .runtime_set_default = .{ .runtime = "pi", .model = "demo", .effort = "low" } });
    try actions.settingsAction(&d, .{ .provider_save = .{ .id = "local", .base_url = "http://localhost" } });
    const result = try root.app.protocol.parse(std.json.Value, t.allocator, d.catalog.settings_json.?);
    defer result.deinit();
    const settings = result.value.object.get("settings").?.object;
    const runtime = settings.get("runtimes").?.object.get("pi").?.object;
    const provider = settings.get("model_providers").?.array.items[0].object;
    try t.expectEqual(7, settings.get("future").?.integer);
    try t.expectEqual(12, runtime.get("custom").?.integer);
    try t.expectEqualStrings("demo", runtime.get("model").?.string);
    try t.expect(provider.get("other").?.bool);
    try t.expectEqualStrings("http://localhost", provider.get("base_url").?.string);
}
fn waitFor(d: *D, condition: Condition, old_pid: u32) !void {
    const deadline = std.Io.Clock.awake.now(t.io).toMilliseconds() + 15000;
    while (std.Io.Clock.awake.now(t.io).toMilliseconds() < deadline) {
        try d.drain();
        const done = switch (condition) {
            .online => d.store.connected and d.store.daemon_pid != null and d.store.snapshot != null and d.starter == null,
            .pi_fixture, .pi_updated => blk: {
                const expected = if (condition == .pi_fixture) "1.8.0" else "1.10.0";
                for (d.catalog.runtimes) |rt| {
                    if (!std.mem.eql(u8, rt.ID, "pi") or !std.mem.eql(u8, rt.Version, expected)) continue;
                    if (condition == .pi_fixture) break :blk std.mem.eql(u8, std.fs.path.dirname(rt.Path) orelse "", d.config.dir);
                    const st = d.catalog.install_status orelse break :blk false;
                    const jobs = st.jobs orelse break :blk false;
                    const job = jobs.map.get("pi") orelse break :blk false;
                    break :blk std.mem.eql(u8, job.state, "succeeded") and std.mem.eql(u8, job.version, expected);
                }
                break :blk false;
            },
            .project => d.store.active_project.len > 0,
            .thread => d.store.active_thread.len > 0,
            .document => std.mem.eql(u8, d.pane.files.editor.text(), "desktop fixture"),
            .board => d.studio.board.cards.items.len > 0,
            .storage => d.store.storage != null,
            .cli_stream => d.terminal_is_cli and d.terminal_ready and d.terminal_seq > 0,
            .cli_output => blk: {
                const term = if (d.pane.terminal.terminal) |*vt| vt else break :blk false;
                var grid = try term.snapshotGrid(t.allocator);
                defer grid.deinit();
                const marker = "WAVE2-PTY";
                if (grid.cols < marker.len) break :blk false;
                for (0..grid.rows) |row| {
                    for (marker, 0..) |ch, col| {
                        if (grid.at(col, row).?.codepoint != ch) break;
                    } else break :blk true;
                }
                break :blk false;
            },
            .cli_closed => d.work.cli_tabs.len == 0 and d.work.cli_composing and d.terminal_worker == null,
            .cli_and_provider_saved, .provider_deleted => blk: {
                const state = d.store.settings orelse break :blk false;
                const list = state.value.settings.model_providers orelse &.{};
                const exists = for (list) |provider| {
                    if (std.mem.eql(u8, provider.id, "desktop-fixture")) break true;
                } else false;
                break :blk state.value.settings.cli_terminal.program_resume == false and exists == (condition == .cli_and_provider_saved);
            },
            .restarted => d.store.daemon_pid != null and d.store.daemon_pid.? != old_pid and !d.restarting and d.store.connected and d.starter == null,
        };
        if (done) return;
        try t.io.sleep(.fromMilliseconds(10), .awake);
    }
    std.debug.print("Private daemon timeout waiting for {s}, last response {s}\n", .{ @tagName(condition), d.toast[0..d.toast_len] });
    return error.DesktopDaemonTimeout;
}
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
fn shutdownFixture(client: root.app.Client) void {
    const result = client.call(t.allocator, "ping", "", "null", 1000) catch return;
    defer result.deinit();
    var waiter = if (result.peer_pid) |pid| root.ui.platform.ProcessWaiter.open(pid) else null;
    defer if (waiter) |*w| w.close();
    const stop = client.shutdown(t.allocator) catch return;
    stop.deinit();
    if (waiter) |*w| w.wait(10000);
}
fn fixtureDaemon() []const u8 {
    if (std.c.getenv("KEPHAL_TEST_DAEMON_EXE")) |env| return std.mem.span(env);
    return if (builtin.os.tag == .windows) "../bin/kephal.exe" else "../bin/kephal";
}

test "desktop recovers after a failed initial launch and an unexpected backend exit without manual retry" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(base);
    const dir = try std.fs.path.join(t.allocator, &.{ base, "data" });
    defer t.allocator.free(dir);
    const name = if (builtin.os.tag == .windows) "recover.exe" else "recover";
    const exe = try std.fs.path.join(t.allocator, &.{ base, name });
    defer t.allocator.free(exe);
    const client = root.app.Client{ .data_dir = dir, .io = t.io };
    defer shutdownFixture(client);
    var d = try D.init(t.allocator, t.io, .{ .dir = dir, .daemon_exe = exe }, null);
    defer d.deinit();
    d.bind(null);
    try d.connect();
    const deadline = std.Io.Clock.awake.now(t.io).toMilliseconds() + 5000;
    while (!d.recovering or d.starter != null) {
        if (std.Io.Clock.awake.now(t.io).toMilliseconds() >= deadline) return error.NoAutomaticRetry;
        try d.drain();
        try t.io.sleep(.fromMilliseconds(10), .awake);
    }
    try t.expect(!d.store.connected and !d.was_connected);
    try std.Io.Dir.cwd().copyFile(fixtureDaemon(), tmp.dir, name, t.io, .{});
    try waitFor(&d, .online, 0);
    try t.expect(!d.recovering);
    const old = d.store.daemon_pid.?;
    shutdownFixture(client);
    try waitFor(&d, .restarted, old);
    try t.expect(!d.recovering);
    std.debug.print("Recovered cold start and backend loss (PID {d} -> {d})\n", .{ old, d.store.daemon_pid.? });
}

test "Isolated desktop daemon round trips and active backend replacement" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const a = t.allocator;
    const io = t.io;
    try tmp.dir.createDir(io, "project", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "project/notes.txt", .data = "desktop fixture" });
    const path = try tmp.dir.realPathFileAlloc(io, "project", a);
    defer a.free(path);
    // The CLI tab starts the login shell of the host, and a login shell can be zsh.
    // zsh without startup files in ZDOTDIR opens zsh-newuser-install, which takes the
    // typed line. The daemon and its PTY children inherit this ZDOTDIR.
    try tmp.dir.createDir(io, "zdot", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "zdot/.zshrc", .data = "" });
    const zdot = try tmp.dir.realPathFileAlloc(io, "zdot", a);
    defer a.free(zdot);
    if (builtin.os.tag != .windows) {
        const zdot_z = try a.dupeSentinel(u8, zdot, 0);
        defer a.free(zdot_z);
        _ = setenv("ZDOTDIR", zdot_z.ptr, 1);
    }
    defer if (builtin.os.tag != .windows) {
        _ = unsetenv("ZDOTDIR");
    };
    // Keep Git discovery within the fixture even though the test directory lives inside a checkout.
    const init_repo = try std.process.run(a, io, .{ .argv = &.{ "git", "init", "--quiet", path } });
    defer a.free(init_repo.stdout);
    defer a.free(init_repo.stderr);
    if (!init_repo.term.success()) return error.PrivateRepositoryInitFailed;
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    const dir = try std.fs.path.join(a, &.{ base, "data" });
    defer a.free(dir);
    const src_exe = fixtureDaemon();
    const dst_exe = if (builtin.os.tag == .windows) "fixture.exe" else "fixture";
    try std.Io.Dir.cwd().copyFile(src_exe, tmp.dir, dst_exe, io, .{});
    const exe = try tmp.dir.realPathFileAlloc(io, dst_exe, a);
    defer a.free(exe);
    const client = root.app.Client{ .data_dir = dir, .io = io };
    defer shutdownFixture(client);
    var d = try D.init(a, io, .{ .dir = dir, .daemon_exe = exe }, null);
    defer d.deinit();
    d.bind(null);
    try d.connect();
    try waitFor(&d, .online, 0);
    const old = d.store.daemon_pid.?;
    if (builtin.os.tag == .windows) {
        // The private daemon resolves CLIs only inside its own data directory.
        try tmp.dir.writeFile(io, .{ .sub_path = "data/pi.cmd", .data = "@echo off\r\n" ++
            "if \"%1\"==\"--version\" (\r\n" ++
            "  if exist \"%~dp0updated\" (echo 1.10.0) else (echo 1.8.0)\r\n" ++
            "  exit /b 0\r\n" ++
            ")\r\n" ++
            "if not \"%*\"==\"update --self\" exit /b 9\r\n" ++
            "echo ready>\"%~dp0updated\"\r\n" });
        try d.rpc("probe", .{ .Runtime = "pi", .Force = true });
        try waitFor(&d, .pi_fixture, 0);
        try actions.settingsAction(&d, .{ .runtime_install_method = .{ .runtime = "pi", .method = "", .upgrade = true } });
        // No manual status or version poll. Both must arrive via the completion event.
        try waitFor(&d, .pi_updated, 0);
    }
    try d.rpc("project.import", .{ .Path = path });
    try waitFor(&d, .project, 0);
    try d.createThread(d.store.active_project);
    try waitFor(&d, .thread, 0);
    try actions.workspaceAction(&d, .{ .open_file = "notes.txt" });
    try waitFor(&d, .document, 0);
    try d.switchMode(.board);
    try actions.studioAction(&d, .{ .board_create_card = .{ .title = "Desktop integration", .column = "backlog" } });
    try waitFor(&d, .board, 0);
    try d.settingsTab(.data_storage);
    try waitFor(&d, .storage, 0);
    try actions.saveCliTerminal(&d, .{ .host = "builtin", .shell = "auto", .program_resume = false });
    try actions.saveProvider(&d, .{ .id = "desktop-fixture", .name = "Fixture", .api = "openai-completions", .enabled = false });
    try waitFor(&d, .cli_and_provider_saved, 0);
    try actions.deleteProvider(&d, "desktop-fixture");
    try waitFor(&d, .provider_deleted, 0);
    try d.setSurface(.cli);
    try actions.workAction(&d, .{ .cli_spawn = .{ .agent = "shell", .prompt = "", .project_id = d.store.active_project } });
    try waitFor(&d, .cli_stream, 0);
    try actions.workspaceAction(&d, .{ .terminal_input = "echo WAVE2-PTY\r" });
    try waitFor(&d, .cli_output, 0);
    try actions.workAction(&d, .{ .cli_close_tab = d.work.active_cli_block });
    try waitFor(&d, .cli_closed, 0);
    try actions.settingsAction(&d, .restart_backend_daemon);
    try waitFor(&d, .restarted, old);
    try d.flush();
    const persisted = try root.app.prefs.load(a, io, dir);
    defer persisted.deinit();
    try t.expectEqualStrings(d.store.active_thread, persisted.value.Thread);
    std.debug.print("Isolated daemon project, thread, file, board, storage and restart succeeded (PID {d} -> {d})\n", .{ old, d.store.daemon_pid.? });
}

test "Git pane preferences persist on release, reload and reset to automatic sizes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    var f = try Fixture.init();
    defer f.deinit();
    f.d.bind(null);
    f.d.config.dir = dir;
    f.d.config.persist = true;
    _ = try f.frame();
    f.d.c.pressed = 123;
    f.d.pane.git.layout = .{ .Branches = 196, .Details = 434.5, .Bottom = 261 };
    _ = try f.frame();
    try t.expect(f.d.prefs.value.GitLog.Branches == null);
    f.d.c.pressed = null;
    _ = try f.frame();
    var restored = try D.init(t.allocator, t.io, .{ .dir = dir, .persist = true }, null);
    defer restored.deinit();
    try t.expectEqualDeep(f.d.pane.git.layout, restored.pane.git.layout);
    f.d.pane.git.layout = .{};
    _ = try f.frame();
    const saved = try root.app.prefs.load(t.allocator, t.io, dir);
    defer saved.deinit();
    try t.expectEqualDeep(f.d.pane.git.layout, saved.value.GitLog);
}

test "Wallpaper upload, clarity veil, retained scene and atomic preferences" {
    var f = try Fixture.init();
    defer f.deinit();
    f.d.bind(null);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    const path = try std.fs.path.join(t.allocator, &.{ dir, "wall.bmp" });
    defer t.allocator.free(path);
    var bmp: [58]u8 = @splat(0);
    @memcpy(bmp[0..2], "BM");
    inline for (.{ 2, 10, 14, 18, 22, 34 }, .{ 58, 54, 40, 1, 1, 4 }) |offset, value| std.mem.writeInt(u32, bmp[offset..][0..4], value, .little);
    bmp[26] = 1;
    bmp[28] = 24;
    bmp[54] = 0x31;
    bmp[55] = 0x67;
    bmp[56] = 0xed;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "wall.bmp", .data = &bmp });
    f.d.config.dir = dir;
    f.d.config.persist = true;
    try actions.settingsAction(&f.d, .{ .set_wallpaper = path });
    try actions.settingsAction(&f.d, .{ .set_wallpaper_clarity = 0 });
    _ = try f.frame();
    try t.expect(f.d.wallpaper != 0);
    const bytes = try t.allocator.alloc(u8, 1440 * 900 * 4);
    defer t.allocator.free(bytes);
    try f.r.readback(bytes, 1440 * 4);
    const before = std.hash.Wyhash.hash(0, bytes);
    try actions.settingsAction(&f.d, .{ .set_wallpaper_clarity = 100 });
    _ = try f.frame();
    try f.r.readback(bytes, 1440 * 4);
    try t.expect(std.hash.Wyhash.hash(0, bytes) != before);
    try f.settle();
    try t.expectEqual(root.ui.scene.Mode.unchanged, try f.frame());
    const saved = try root.app.prefs.load(t.allocator, t.io, dir);
    defer saved.deinit();
    try t.expectEqualStrings(path, saved.value.Wallpaper);
    try t.expectEqual(@as(i32, 100), saved.value.WallpaperTextClarity.?);
}

test "desktop keeps a hovered semantic toast alive and Escape restores Settings under a lightbox" {
    var f = try Fixture.init();
    defer f.deinit();
    const d = &f.d;
    d.bind(null);
    _ = try f.frame();
    d.noticeKind(.success, "Copied");
    _ = try f.frame();
    f.now += 0.4;
    _ = try f.frame();
    try d.c.feed(.{ .move = .{ .x = 720, .y = 33 } });
    _ = try f.frame();
    f.now += 4;
    _ = try f.frame();
    try t.expect(d.toast_active and d.toast_kind == .success and !d.frameRequested());
    try d.c.feed(.leave);
    _ = try f.frame();
    f.now += 1.2;
    _ = try f.frame();
    try t.expect(!d.toast_active and !d.frameRequested());
    d.notice("Disconnected");
    try t.expectEqual(root.ui.widgets.Toast.Kind.err, d.toast_kind);
    try d.settingsTab(.appearance);
    d.work.lightbox.openImage("missing.png", "Preview");
    _ = try f.frame();
    try t.expect(d.overlay() and d.c.layout.focus_trap == root.wb.id("lightbox"));
    try f.key(27, false);
    _ = try f.frame();
    try t.expect(!d.work.lightbox.open and d.modal.open and d.overlay());
    try f.key(27, false);
    _ = try f.frame();
    try t.expect(!d.overlay());
}

test "workspace file replies replace mention paths and changing scope drops old suggestions" {
    var f = try Fixture.init();
    defer f.deinit();
    const d = &f.d;
    d.bind(null);
    try reply(d, 1, "files", "{}", "[{\"Name\":\"src\",\"Path\":\"src\",\"Directory\":true},{\"Path\":\"README.md\"}]");
    try t.expectEqual(@as(usize, 1), d.work.mention_files.len);
    try t.expectEqualStrings("README.md", d.work.mention_files[0]);
    try reply(d, 2, "files", "{}", "[{\"Path\":\"src/main.zig\"}]");
    try t.expectEqualStrings("src/main.zig", d.work.mention_files[0]);
    try data.scopeChanged(d, true);
    try t.expectEqual(@as(usize, 0), d.work.mention_files.len);
}

test "default-app chat links enforce the workspace boundary before opening a file" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.bind(null);
    try d.store.select("p", "t");
    try d.store.applySnapshot(try protocol.parse(protocol.Snapshot, t.allocator,
        \\{"Projects":[{"ID":"p","Path":"C:/project"}],"Threads":[{"ID":"t","ProjectID":"p","Worktree":"C:/work tree"}]}
    ), "t");
    try t.expectError(error.FileOutsideWorkspace, actions.workAction(&d, .{ .open_external_link = "%2e%2e/outside.txt" }));
    try t.expectError(error.InvalidFilePath, actions.workAction(&d, .{ .open_external_link = "docs/a%00b.txt" }));
    try t.expectError(error.FileOutsideWorkspace, actions.workAction(&d, .{ .reveal_link = "%2e%2e/screenshot.png" }));
    try t.expectError(error.InvalidFilePath, actions.workAction(&d, .{ .reveal_link = "docs/a%00b.png" }));
    try t.expectError(error.InvalidFilePath, actions.workAction(&d, .{ .reveal_link = "https://example.org/demo.png" }));
    // External non-image file outside all registered projects stays blocked.
    const outside_txt = if (@import("builtin").os.tag == .windows) "C:/other/secret.txt" else "/other/secret.txt";
    try t.expectError(error.FileOutsideWorkspace, actions.workAction(&d, .{ .open_external_link = outside_txt }));
    try t.expectError(error.FileOutsideWorkspace, actions.workAction(&d, .{ .open_link = outside_txt }));
    // User-facing error toast translates FileOutsideWorkspace instead of dumping raw Zig error names.
    d.work.language = .zh_CN;
    d.noticeError(error.FileOutsideWorkspace);
    try t.expect(d.toast_active);
    try t.expectEqualStrings("该文件不在当前工作区内", d.toast[0..d.toast_len]);
    d.work.language = .en;
    d.noticeError(error.FileOutsideWorkspace);
    try t.expectEqualStrings("File is outside the current workspace", d.toast[0..d.toast_len]);
}

test "external local images open in lightbox and multi-folder Workspace paths resolve by alias" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const img_dir = "external";
    try tmp.dir.createDirPath(t.io, img_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "external/vm-combined.png", .data = "not-a-real-png-just-exists" });
    const abs_img = try tmp.dir.realPathFileAlloc(t.io, "external/vm-combined.png", t.allocator);
    defer t.allocator.free(abs_img);
    const missing_img = try std.fmt.allocPrint(t.allocator, "{s}.missing.png", .{abs_img});
    defer t.allocator.free(missing_img);

    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.bind(null);
    try d.store.select("ws", "t");
    const ws_json = if (@import("builtin").os.tag == .windows)
        \\{"Projects":[{"ID":"ws","Kind":"workspace","Path":"C:/data/workspaces/ws","Folders":[{"Alias":"shark-h5","Path":"C:/repos/shark-h5"}]}],"Threads":[{"ID":"t","ProjectID":"ws","Worktree":"C:/data/workspaces/ws"}]}
    else
        \\{"Projects":[{"ID":"ws","Kind":"workspace","Path":"/data/workspaces/ws","Folders":[{"Alias":"shark-h5","Path":"/repos/shark-h5"}]}],"Threads":[{"ID":"t","ProjectID":"ws","Worktree":"/data/workspaces/ws"}]}
    ;
    try d.store.applySnapshot(try protocol.parse(protocol.Snapshot, t.allocator, ws_json), "t");

    // Clicking an existing absolute image outside the workspace opens the in-app Lightbox.
    try actions.workAction(&d, .{ .open_link = abs_img });
    try t.expect(d.work.lightbox.open);
    try t.expectEqualStrings(abs_img, d.work.lightbox.path_buf[0..d.work.lightbox.path_len]);
    // Missing external image reports FileNotFound instead of FileOutsideWorkspace.
    try t.expectError(error.FileNotFound, actions.workAction(&d, .{ .open_link = missing_img }));

    // A real path inside a bound multi-folder Workspace directory resolves to `<Alias>/<rel>`.
    const real_code_url = if (@import("builtin").os.tag == .windows)
        "file:///C:/repos/shark-h5/src/query.ts#L5-L7"
    else
        "/repos/shark-h5/src/query.ts#L5-L7";
    try actions.workAction(&d, .{ .open_link = real_code_url });
    (try takeRequest(&d, "files")).deinit();
    const file = try takeRequest(&d, "file");
    defer file.deinit();
    const args = try protocol.parse(protocol.FileParams, t.allocator, file.params_json);
    defer args.deinit();
    try t.expectEqualStrings("shark-h5/src/query.ts", args.value.Path);

    // Local web preview resolves relative paths against the workspace and blocks traversal.
    try t.expectError(error.FileOutsideWorkspace, actions.workAction(&d, .{ .preview_local_web = "../../evil.html" }));
}

test "a Markdown file citation opens its decoded workspace path and selects the cited lines" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.bind(null);
    try d.store.select("p", "t");
    try d.store.applySnapshot(try protocol.parse(protocol.Snapshot, t.allocator,
        \\{"Projects":[{"ID":"p","Path":"C:/project"}],"Threads":[{"ID":"t","ProjectID":"p","Worktree":"C:/work tree"}]}
    ), "t");
    try actions.workAction(&d, .{ .open_link = "file:///C:/work%20tree/src/a%20b.zig#L2-L3" });
    (try takeRequest(&d, "files")).deinit();
    const file = try takeRequest(&d, "file");
    defer file.deinit();
    const args = try protocol.parse(protocol.FileParams, t.allocator, file.params_json);
    defer args.deinit();
    try t.expectEqualStrings("src/a b.zig", args.value.Path);
    try reply(&d, file.ticket, "file", file.params_json,
        \\{"Path":"src/a b.zig","Text":"before\nsecond\nthird\nafter"}
    );
    try t.expect(d.work.workspace_open and d.pane.tab == .files);
    const ed = &d.pane.files.editor;
    const selected = ed.selectionRange();
    try t.expectEqualStrings("second\nthird", ed.text()[selected.start..selected.end]);
}

test "window resize snaps responsive layout immediately and live OS resize renders synchronously" {
    // 1. Headless layout snap invariance across desktop/compact resize boundaries.
    {
        var f = try Fixture.init();
        defer f.deinit();
        const d = &f.d;
        d.bind(null);
        d.system_reduce_motion = false;
        _ = try d.frame(1440, 900, 1, 1.0, false);
        try t.expectEqual(@as(f32, 284), d.work.content_rect.x);
        // Narrowing below compact threshold snaps sidebar to 48px rail on the resize frame (no lag).
        _ = try d.frame(540, 640, 1, 1.016, false);
        try t.expectEqual(@as(f32, 68), d.work.content_rect.x);
        // Expanding back snaps sidebar back to 264px immediately on the resize frame.
        _ = try d.frame(1200, 800, 1, 1.032, false);
        try t.expectEqual(@as(f32, 284), d.work.content_rect.x);
        // Stationary toggle (Cmd+B without window resize) keeps smooth tween animation.
        try f.key('B', true);
        _ = try d.frame(1200, 800, 1, 1.048, false);
        try t.expect(d.frameRequested());
    }

    // 2. Real macOS/OS window synchronous live-resize + presentsWithTransaction test.
    if (@import("builtin").os.tag == .macos) {
        const LiveHost = struct {
            window: root.ui.platform.Window = undefined,
            desktop: ?*D = null,
            in_paint: bool = false,
            resize_paints: usize = 0,
            deferred_count: usize = 0,
            fn onEvent(ptr: *anyopaque, ev: root.ui.platform.Event) void {
                const self: *@This() = @ptrCast(@alignCast(ptr));
                const d = self.desktop orelse return;
                d.event(ev) catch {};
                if (ev == .resize and !self.in_paint) {
                    const sz = self.window.size();
                    if (sz.w == 0 or sz.h == 0) return;
                    self.in_paint = true;
                    defer self.in_paint = false;
                    const now_s = @as(f64, @floatFromInt(root.ui.platform.now())) / @as(f64, @floatFromInt(self.window.frequency));
                    _ = d.frame(sz.w, sz.h, @as(f32, @floatFromInt(self.window.dpi)) / 96.0, now_s, true) catch return;
                    self.resize_paints += 1;
                    if (d.c.renderer.?.present_deferred) self.deferred_count += 1;
                }
            }
        };
        var host = LiveHost{};
        try host.window.openConfigured(&host, LiveHost.onEvent, true, .{ .width = 900, .height = 640 });
        defer host.window.close();
        const init_sz = host.window.size();
        const renderer = try root.ui.scene.vk.Renderer.open(host.window.surface(), init_sz.w, init_sz.h, @as(f32, @floatFromInt(host.window.dpi)) / 96.0);
        defer renderer.close();
        var d = try D.init(t.allocator, t.io, .{ .persist = false }, renderer);
        defer d.deinit();
        d.bind(&host.window);
        host.desktop = &d;
        const t0 = @as(f64, @floatFromInt(root.ui.platform.now())) / @as(f64, @floatFromInt(host.window.frequency));
        _ = try d.frame(init_sz.w, init_sz.h, @as(f32, @floatFromInt(host.window.dpi)) / 96.0, t0, true);

        // Rapidly resize across 8 sizes including grow, shrink, narrow, and wide.
        const steps = [_][2]u32{
            .{ 1100, 740 },
            .{ 1400, 900 },
            .{ 1600, 960 },
            .{ 1200, 820 },
            .{ 860, 620 },
            .{ 1300, 760 },
            .{ 980, 680 },
            .{ 1440, 900 },
        };
        for (steps) |st| {
            host.window.resize(st[0], st[1]);
        }
        try t.expect(host.resize_paints >= steps.len);
        const final_sz = host.window.size();
        try t.expectEqual(final_sz.w, d.size.w);
        try t.expectEqual(final_sz.h, d.size.h);
        std.debug.print("live macOS resize: {d} synchronous transaction paints, deferred={d}, final={d}x{d}\n", .{
            host.resize_paints,
            host.deferred_count,
            d.size.w,
            d.size.h,
        });
    }
}

test "desktop notifications report OS denied state, localized test toasts, and click-to-focus thread" {
    _ = root.notifications;
    const OutcomeBox = struct {
        outcome: root.ui.platform.NotifyOutcome = .ok,
        fn deliver(ctx: ?*anyopaque, _: root.notifications.Notification) root.ui.platform.NotifyOutcome {
            const box: *@This() = @ptrCast(@alignCast(ctx.?));
            return box.outcome;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.bind(null);
    var box = OutcomeBox{};
    d.notifications.deliver_override = OutcomeBox.deliver;
    d.notifications.deliver_ctx = &box;

    // 1. OS denied -> sets notification_permission_denied & shows localized error toast.
    d.modal.prefs.Language = "zh-Hans";
    box.outcome = .denied;
    try actions.settingsAction(&d, .test_notification);
    try t.expect(d.notifications.os_denied and d.modal.data.notification_permission_denied);
    try t.expect(d.toast_active and d.toast_kind == .err);
    try t.expectEqualStrings("系统已禁用 Kephal 通知权限", d.toast[0..d.toast_len]);

    // 2. Environment unavailable -> localized error toast.
    d.modal.prefs.Language = "en";
    box.outcome = .unavailable;
    try actions.settingsAction(&d, .test_notification);
    try t.expect(d.toast_active and d.toast_kind == .err);
    try t.expectEqualStrings("Desktop notifications are unavailable in this environment", d.toast[0..d.toast_len]);

    // 3. Delivered OK -> clears OS denied banner & shows info toast.
    box.outcome = .ok;
    try actions.settingsAction(&d, .test_notification);
    try t.expect(!d.notifications.os_denied and !d.modal.data.notification_permission_denied);
    try t.expect(d.toast_active and d.toast_kind == .info);
    try t.expectEqualStrings("Test notification sent", d.toast[0..d.toast_len]);

    // 4. Deferred click before snapshot arrives resolves once snapshot hydrates the thread.
    d.modal.open = true;
    d.work.surface = .cli;
    d.notifications.recordClick("kephal-notify|t-target|completed|run-77");
    d.drainNotifications();
    try t.expectEqualStrings("t-target", d.notifications.peekPendingThread().?);

    try d.store.applySnapshot(try protocol.parse(protocol.Snapshot, t.allocator,
        \\{"Projects":[{"ID":"p1","Name":"Kephal"}],"Threads":[{"ID":"t-target","ProjectID":"p1","Title":"Ship glass"},{"ID":"t-task","ProjectID":"p1","Title":"Task session"}]}
    ), "");
    d.consumePendingNotifiedThread();
    try t.expect(d.notifications.peekPendingThread() == null);
    try t.expect(!d.modal.open and d.work.surface == .desktop);
    try t.expectEqualStrings("t-target", d.store.active_thread);

    // 5. Clicking a task notification switches directly out of settings/CLI mode into the task's session.
    d.modal.open = true;
    d.work.surface = .cli;
    d.notifications.recordClick("kephal-notify|t-task|completed|task-9");
    d.drainNotifications();
    try t.expect(!d.modal.open and d.work.surface == .desktop and d.work.mode == .chat);
    try t.expectEqualStrings("t-task", d.store.active_thread);

    // 6. Clicking a test notification (empty thread ID) still requests a frame without changing selection.
    d.c.requested = false;
    d.notifications.recordClick("kephal-notify||test|test-1");
    d.drainNotifications();
    try t.expect(d.c.requested);
    try t.expectEqualStrings("t-task", d.store.active_thread);

    // 7. On Linux, notification clicks restore a minimized Wayland window via bringToFront before focusing the thread.
    if (@import("builtin").os.tag == .linux) {
        var win: root.ui.platform.Window = .{ .mapped = true, .minimized = true, .configured = true };
        defer {
            d.bind(null);
            root.ui.platform.setNotificationHandlers(null, null, null, null);
            win.close();
        }
        d.bind(&win);
        try t.expect(win.isMinimized() and !win.drawable());
        d.modal.open = true;
        d.work.surface = .cli;
        d.notifications.recordClick("kephal-notify|t-target|completed|run-88");
        d.drainNotifications();
        try t.expect(!win.isMinimized() and win.drawable());
        try t.expect(!d.modal.open and d.work.surface == .desktop and d.work.mode == .chat);
        try t.expectEqualStrings("t-target", d.store.active_thread);
    }
}

test "terminal can open in CLI mode and Workspace panel even with zero projects" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    try reply(&d, 1, "snapshot", "{}", "{\"Projects\":[]}");
    try t.expectEqualStrings("", d.store.active_project);
    try t.expectEqualStrings("", d.store.active_thread);

    // 1. CLI mode with zero projects enters launchpad and spawns in home directory (project_id="").
    try actions.workAction(&d, .{ .set_surface = .cli });
    try t.expectEqual(root.wb.Surface.cli, d.work.surface);
    const cli_status_req = try expectRequest(&d, "tern.status", null);
    _ = try expectRequest(&d, "tern.config.get", .{ .force = false });
    try reply(&d, cli_status_req, "tern.status", "null", "{\"tabs\":[]}");
    try t.expect(d.work.cli_composing);
    try actions.workAction(&d, .{ .cli_spawn = .{ .project_id = "", .agent = "shell", .prompt = "" } });
    _ = try expectRequest(&d, "tern.spawn", .{ .project_id = "", .agent_kind = "shell" });

    // 2. Right Workspace panel Terminal with zero projects attaches to "__global__" and forwards I/O.
    const owner = d.attachment[0..];
    const initial = .{ .Cols = @as(u16, 80), .Rows = @as(u16, 24) };
    d.work.surface = .desktop;
    d.work.workspace_open = true;
    d.pane.tab = .terminal;
    try data.loadPane(&d);
    const attach = try expectRequest(&d, "terminal.attach", .{ .ThreadID = "__global__", .Attachment = owner, .protocol = @as(u8, 1), .Reopen = true, .size = initial });
    data.project(&d);
    try t.expectEqualStrings("~", d.pane.terminal.cwd_hint);
    try t.expect(d.pane.terminal.host_label.len > 0);
    try reply(&d, attach, "terminal.attach", "{}", "{\"Protocol\":1}");
    try expectStream(&d, "terminal.stream", .{ .ThreadID = "__global__", .Attachment = owner, .after = @as(i64, 0) });
    _ = try expectRequest(&d, "terminal.layout", .{ .ThreadID = "__global__", .Attachment = owner });
    _ = try expectRequest(&d, "terminal.resize", .{ .ThreadID = "__global__", .Attachment = owner, .pane = @as(i32, 0), .size = initial });
    try actions.workspaceAction(&d, .{ .terminal_input = "ls\r" });
    _ = try expectRequest(&d, "terminal.input", .{ .ThreadID = "__global__", .Attachment = owner, .pane = @as(i32, 0), .input = "bHMN" });
    try actions.workspaceAction(&d, .terminal_restart);
    const stop = try expectRequest(&d, "terminal.stop", .{ .ThreadID = "__global__", .Attachment = owner });
    try reply(&d, stop, "terminal.stop", "{\"ThreadID\":\"__global__\"}", "true");
    _ = try expectRequest(&d, "terminal.attach", .{ .ThreadID = "__global__", .Attachment = owner, .protocol = @as(u8, 1), .Reopen = true, .size = initial });
}

fn paneUpdate(d: *D, ps: ?*data.PaneStream, result_json: []const u8) !void {
    const json = try std.fmt.allocPrint(t.allocator, "{{\"version\":1,\"request_id\":\"mock\",\"result\":{s}}}", .{result_json});
    defer t.allocator.free(json);
    const result = try root.app.ipc_client.framing.decodeResponse(t.allocator, json, "mock");
    defer result.deinit();
    if (ps) |stream| try data.applyPaneUpdate(d, stream, result) else _ = try data.applyTerminalUpdate(d, result);
}

fn expectPaneStream(d: *D, pane: i32, params: anytype) !void {
    const ps = for (d.terminal_pane_streams.items) |*ps| {
        if (ps.pane == pane) break ps;
    } else return error.MissingStream;
    ps.worker.flushPending();
    const req = ps.worker.take() orelse return error.MissingStream;
    defer req.deinit();
    try t.expectEqualStrings("terminal.stream", req.method);
    try t.expect(req.streaming);
    const expected = try std.json.Stringify.valueAlloc(t.allocator, params, .{});
    defer t.allocator.free(expected);
    try t.expectEqualStrings(expected, req.params_json);
}

test "split terminal panes follow the layout state with one stream and one VT per pane" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    try reply(&d, 1, "snapshot", "{}", "{\"Projects\":[]}");
    data.openTerminalLibrary(&d) catch |err| return if (err == error.LibraryNotFound) error.SkipZigTest else err;
    const owner = d.attachment[0..];
    const initial = .{ .Cols = @as(u16, 80), .Rows = @as(u16, 24) };
    const key = "{\"ThreadID\":\"__global__\"}";
    d.work.surface = .desktop;
    d.work.workspace_open = true;
    d.pane.tab = .terminal;
    try data.loadPane(&d);
    const attach = try expectRequest(&d, "terminal.attach", .{ .ThreadID = "__global__", .Attachment = owner, .protocol = @as(u8, 1), .Reopen = true, .size = initial });
    try reply(&d, attach, "terminal.attach", "{}", "{\"Protocol\":1}");
    try expectStream(&d, "terminal.stream", .{ .ThreadID = "__global__", .Attachment = owner, .after = @as(i64, 0) });
    const first_layout = try expectRequest(&d, "terminal.layout", .{ .ThreadID = "__global__", .Attachment = owner });
    _ = try expectRequest(&d, "terminal.resize", .{ .ThreadID = "__global__", .Attachment = owner, .pane = @as(i32, 0), .size = initial });

    // The root stream names its pane. A newer layout_rev asks for the layout once.
    try paneUpdate(&d, null, "{\"raw\":\"cm9vdA==\",\"seq\":1,\"pane\":1,\"active\":1,\"layout_rev\":1}");
    try t.expectEqual(@as(i32, 1), d.pane.terminal.root_pane);
    _ = try expectRequest(&d, "terminal.layout", .{ .ThreadID = "__global__", .Attachment = owner });
    try paneUpdate(&d, null, "{\"seq\":2,\"pane\":1,\"active\":1,\"layout_rev\":1}");
    try t.expect(d.worker.?.take() == null);

    // A split layout opens one stream for the new pane and makes it active.
    const split =
        \\{"layout":{"split":1,"ratio":0.5,"a":{"pane":1},"b":{"pane":2}},"active":2,"layout_rev":1,
        \\"panes":[{"id":1,"title":"zsh","cwd":"/repo","location":"","ended":false,"exit_code":0},
        \\{"id":2,"title":"","cwd":"/repo","location":"","ended":false,"exit_code":0}]}
    ;
    try reply(&d, first_layout, "terminal.layout", key, split);
    try t.expectEqual(@as(usize, 2), d.pane.terminal.paneCount());
    try t.expectEqual(@as(i32, 2), d.terminal_pane);
    try t.expectEqual(@as(usize, 1), d.terminal_pane_streams.items.len);
    try expectPaneStream(&d, 2, .{ .ThreadID = "__global__", .Attachment = owner, .after = @as(i64, 0), .pane = @as(i32, 2) });
    const second = d.pane.terminal.paneView(2).?;
    try t.expect(second != &d.pane.terminal and second.terminal != null);

    // Keyboard input and resize follow the pane; each pane stream feeds its own VT.
    try actions.workspaceAction(&d, .{ .terminal_input = "ls\r" });
    _ = try expectRequest(&d, "terminal.input", .{ .ThreadID = "__global__", .Attachment = owner, .pane = @as(i32, 2), .input = "bHMN" });
    try actions.workspaceAction(&d, .{ .terminal_resize = .{ .cols = 40, .rows = 24, .pane = 1 } });
    _ = try expectRequest(&d, "terminal.resize", .{ .ThreadID = "__global__", .Attachment = owner, .pane = @as(i32, 1), .size = .{ .Cols = @as(u16, 40), .Rows = @as(u16, 24) } });
    try paneUpdate(&d, &d.terminal_pane_streams.items[0], "{\"raw\":\"cGFuZTI=\",\"seq\":1,\"pane\":2,\"active\":2,\"layout_rev\":1}");
    var grid = try second.terminal.?.snapshotGrid(t.allocator);
    defer grid.deinit();
    try t.expectEqual(@as(u32, 'p'), grid.at(0, 0).?.codepoint);
    var root_grid = try d.pane.terminal.terminal.?.snapshotGrid(t.allocator);
    defer root_grid.deinit();
    try t.expectEqual(@as(u32, 'r'), root_grid.at(0, 0).?.codepoint);

    // Focus and divider ratio requests carry the contract fields.
    try actions.workspaceAction(&d, .{ .terminal_focus_pane = "1" });
    try t.expectEqual(@as(i32, 1), d.terminal_pane);
    _ = try expectRequest(&d, "terminal.focus", .{ .ThreadID = "__global__", .Attachment = owner, .pane = @as(i32, 1) });
    try actions.workspaceAction(&d, .{ .terminal_split_ratio = .{ .split = 1, .ratio = 0.3 } });
    _ = try expectRequest(&d, "terminal.ratio", .{ .ThreadID = "__global__", .Attachment = owner, .split = @as(i32, 1), .ratio = @as(f32, 0.3) });

    // An exited pane stays with its screen and an exit mark (Amendment 1).
    try paneUpdate(&d, &d.terminal_pane_streams.items[0], "{\"seq\":2,\"pane\":2,\"ended\":true,\"layout_rev\":1}");
    try t.expect(d.terminal_ready and d.pane.terminal.paneView(2) != null);
    try t.expect(d.pane.terminal.paneMeta(2).?.ended);
    const after_exit = try expectRequest(&d, "terminal.layout", .{ .ThreadID = "__global__", .Attachment = owner });

    // A reply for another terminal is ignored; closePane drops the pane, its stream and the split tree.
    try reply(&d, after_exit, "terminal.layout", "{\"ThreadID\":\"other\"}", "{\"layout\":{\"pane\":1},\"active\":1,\"layout_rev\":9,\"panes\":[{\"id\":1}]}");
    try t.expectEqual(@as(usize, 2), d.pane.terminal.paneCount());
    try actions.workspaceAction(&d, .{ .terminal_close_pane = "2" });
    const close = try expectRequest(&d, "terminal.closePane", .{ .ThreadID = "__global__", .Attachment = owner, .pane = @as(i32, 2) });
    try reply(&d, close, "terminal.closePane", key, "{\"layout\":{\"pane\":1},\"active\":1,\"layout_rev\":3,\"panes\":[{\"id\":1}]}");
    try t.expect(!d.pane.terminal.hasLayout());
    try t.expectEqual(@as(usize, 0), d.terminal_pane_streams.items.len);
    try t.expectEqual(@as(i32, 1), d.terminal_pane);

    // The last pane ending ends the terminal as before.
    try paneUpdate(&d, null, "{\"seq\":3,\"pane\":1,\"ended\":true,\"layout_rev\":3}");
    try t.expect(!d.terminal_ready and d.pane.terminal.terminal == null);
}

test "slot arenas commit before follow-up RPCs or browser surface open so failures never cause UAF" {
    var f = try Fixture.init();
    defer f.deinit();
    const d = &f.d;
    d.bind(null);
    d.store.connected = true;
    try d.store.select("p1", "t1");
    try d.store.applySnapshot(try protocol.parse(protocol.Snapshot, t.allocator,
        \\{"Projects":[{"ID":"p1","Name":"Repo","Path":"/repo","Branch":"main"}],"Threads":[{"ID":"t1","ProjectID":"p1","Title":"Git check"}]}
    ), "t1");
    // d.worker is null here, so every follow-up d.rpc(...) returns error.DaemonOffline!
    // Previously, git.log / git.commit.detail / changes / browser.status / dag.run.list
    // assigned slices from the local arena BEFORE calling try d.rpc(...) / Surface.open(...),
    // causing defer arena.deinit() to poison memory (0xAA) and SIGSEGV on the very next paint.
    d.work.workspace_open = true;

    d.pane.tab = .git_log;
    try reply(d, 10, "git.log", "{\"Skip\":0}",
        \\{"commits":[{"hash":"abcdef1234567890","short_hash":"abcdef1","subject":"Fix crash","author_name":"Dev","author_email":"dev@example.com","parents":["1111222233334444"],"refs":[{"name":"main","kind":"local"}],"is_head":true}],"has_more":false,"branches":["main"],"current_branch":"main"}
    );
    _ = try f.frame();

    try reply(d, 11, "git.commit.detail", "{}",
        \\{"hash":"abcdef1234567890","short_hash":"abcdef1","subject":"Fix crash","body":"Details","author_name":"Dev","files":[{"path":"src/main.zig","status":"M","added":4,"removed":1}]}
    );
    _ = try f.frame();

    d.pane.tab = .changes;
    try reply(d, 12, "changes", "{}",
        \\[{"Path":"src/main.zig","Status":"M","Added":4,"Removed":1}]
    );
    _ = try f.frame();

    d.pane.tab = .browser;
    try reply(d, 13, "browser.status", "{}",
        \\{"engine":{"running":true,"socket_path":"/nonexistent/kephal-test-invalid.sock"},"tabs":[{"id":1,"title":"Docs","url":"https://example.com","active":true}]}
    );
    _ = try f.frame();

    // Switching PR #1 -> PR #2 must not leave PR #1 referencing a freed pr_detail arena.
    d.pane.tab = .github;
    try reply(d, 14, "github.pr.list", "{}",
        \\{"PRs":[{"Number":1,"Title":"First PR","State":"OPEN","Author":"a"},{"Number":2,"Title":"Second PR","State":"OPEN","Author":"b"}]}
    );
    d.pane.git.selected_item = .{ .kind = .pull_requests, .number = 1 };
    try reply(d, 15, "github.pr.detail", "{}",
        \\{"Number":1,"Body":"Body one","Comments":[{"Author":"x","Body":"c1"}],"Checks":[{"Name":"ci","Status":"COMPLETED","Conclusion":"SUCCESS"}]}
    );
    d.pane.git.selected_item = .{ .kind = .pull_requests, .number = 2 };
    try reply(d, 16, "github.pr.detail", "{}",
        \\{"Number":2,"Body":"Body two","Comments":[{"Author":"y","Body":"c2"}],"Checks":[{"Name":"ci","Status":"COMPLETED","Conclusion":"NEUTRAL"}]}
    );
    // A late reply must not invalidate the check and comment slices of PR #2.
    try reply(d, 15, "github.pr.detail", "{}",
        \\{"Number":1,"Body":"Stale"}
    );
    try t.expectEqual(@as(i64, 2), d.catalog.pr_detail.?.Number);
    try t.expectEqualStrings("ci", d.pane.git.checks[0].title);
    try t.expect(d.pane.git.checks[0].status == .passed);
    try t.expectEqualStrings("c2", d.pane.git.pull_requests[1].comments[0].body);
    try t.expectEqualStrings("", d.pane.git.pull_requests[0].body);
    try t.expectEqual(@as(usize, 0), d.pane.git.pull_requests[0].comments.len);
    try t.expectEqualStrings("Body two", d.pane.git.pull_requests[1].body);
    _ = try f.frame();

    // Switching scope clears stale git/changes references cleanly.
    try d.select("p1", "t2");
    try t.expectEqual(@as(usize, 0), d.pane.files.changes.len);
    try t.expect(d.pane.git.commit_detail == null);
    _ = try f.frame();
}

test "corrupt layout.json does not prevent Desktop init or prefs save recovery" {
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "layout.json", .data = "{corrupt-truncated" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);

    var d = try D.init(a, io, .{ .dir = dir, .persist = true }, null);
    defer d.deinit();
    d.prefs.value.Theme = "spring-missive";
    d.changed();
    try d.flush();

    const recovered = try root.app.prefs.load(a, io, dir);
    defer recovered.deinit();
    try t.expectEqualStrings("spring-missive", recovered.value.Theme);
}

test "macOS openConfigured restores exact bounds without edge shifting, emits move, and preserves normal bounds when zoomed" {
    if (@import("builtin").os.tag != .macos) return;
    const Probe = struct {
        window: root.ui.platform.Window = undefined,
        moves: usize = 0,
        fn onEvent(ptr: *anyopaque, ev: root.ui.platform.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (ev == .move) self.moves += 1;
        }
    };
    var probe = Probe{};
    // First open to discover the primary screen's active DPI scale.
    try probe.window.openConfigured(&probe, Probe.onEvent, true, .{ .width = 1600, .height = 1120 });
    const dpi = probe.window.dpi;
    const scale_num: i32 = @intCast(@max(@as(u32, 1), (dpi + 48) / 96));
    probe.window.close();

    // Open at left edge (x=0, y=90pt) — Stage Manager must NOT shift x right on cold start.
    // Keep bounds (760x560pt) within headless CI's 1024x768 visibleFrame (above Dock, below menu bar).
    const want_x: i32 = 0;
    const want_y: i32 = 90 * scale_num;
    const want_w: u32 = @intCast(760 * scale_num);
    const want_h: u32 = @intCast(560 * scale_num);
    probe = .{};
    try probe.window.openConfigured(&probe, Probe.onEvent, true, .{
        .width = want_w,
        .height = want_h,
        .x = want_x,
        .y = want_y,
        .dpi = dpi,
    });
    defer probe.window.close();
    probe.window.pump();

    const restored = probe.window.bounds() orelse return error.MissingBounds;
    try t.expectEqual(want_x, restored.x);
    try t.expectEqual(want_y, restored.y);
    try t.expectEqual(@as(i32, @intCast(want_w)), restored.w);
    try t.expectEqual(@as(i32, @intCast(want_h)), restored.h);

    // Moving the window emits .move and updates bounds().
    const moved_x: i32 = 80 * scale_num;
    const moved_y: i32 = 120 * scale_num;
    probe.moves = 0;
    probe.window.setPosition(moved_x, moved_y);
    probe.window.pump();
    try t.expect(probe.moves > 0);
    const after_move = probe.window.bounds() orelse return error.MissingBounds;
    try t.expectEqual(moved_x, after_move.x);
    try t.expectEqual(moved_y, after_move.y);

    // Zooming marks isMaximized() true while preserving the normal (pre-zoom) bounds.
    probe.window.caption(.maximize);
    probe.window.pump();
    try t.expect(probe.window.isMaximized());
    const while_max = probe.window.bounds() orelse return error.MissingBounds;
    try t.expectEqual(moved_x, while_max.x);
    try t.expectEqual(moved_y, while_max.y);
    try t.expectEqual(@as(i32, @intCast(want_w)), while_max.w);
    try t.expectEqual(@as(i32, @intCast(want_h)), while_max.h);
}

test "start surface comes from Config.surface, then Prefs.Surface, then CLIMode, and the launch override is never saved" {
    const Surface = root.wb.Surface;
    const Case = struct { json: []const u8, override: ?Surface = null, want: Surface, saved_surface: []const u8, saved_cli: bool };
    const cases = [_]Case{
        // A file from before Surface existed.
        .{ .json = "{\"CLIMode\":true}", .want = .cli, .saved_surface = "tui", .saved_cli = true },
        .{ .json = "{\"Surface\":\"terminal\"}", .want = .cli, .saved_surface = "tui", .saved_cli = true },
        .{ .json = "{\"Surface\":\"desktop\",\"CLIMode\":true}", .want = .desktop, .saved_surface = "desktop", .saved_cli = false },
        .{ .json = "{\"Surface\":\"tmux\",\"CLIMode\":true}", .want = .cli, .saved_surface = "tui", .saved_cli = true },
        .{ .json = "{\"Surface\":\"desktop\"}", .override = .terminal, .want = .terminal, .saved_surface = "desktop", .saved_cli = false },
    };
    for (cases) |case| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(t.io, .{ .sub_path = "layout.json", .data = case.json });
        const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
        defer t.allocator.free(path);
        {
            var d = try D.init(t.allocator, t.io, .{ .dir = path, .persist = true, .surface = case.override }, null);
            defer d.deinit();
            try t.expectEqual(case.want, d.work.surface);
            d.changed();
            try d.flush();
        }
        const saved = try root.app.prefs.load(t.allocator, t.io, path);
        defer saved.deinit();
        try t.expectEqualStrings(case.saved_surface, saved.value.Surface);
        try t.expectEqual(case.saved_cli, saved.value.CLIMode);
    }
}

/// Takes queued requests up to the first one named `method`. A request in `banned` before it fails the test.
fn takeUntil(d: *D, method: []const u8, banned: []const []const u8) !*root.app.worker.Completion {
    d.worker.?.flushPending();
    while (d.worker.?.take()) |req| {
        if (std.mem.eql(u8, req.method, method)) return req;
        defer req.deinit();
        for (banned) |name| if (std.mem.eql(u8, req.method, name)) {
            std.debug.print("request {s} came before {s}\n", .{ req.method, method });
            return error.UnexpectedRequest;
        };
    }
    return error.MissingRequest;
}

/// Takes all queued requests. A request in `banned` fails the test.
fn expectNoRequest(d: *D, banned: []const []const u8) !void {
    d.worker.?.flushPending();
    while (d.worker.?.take()) |req| {
        defer req.deinit();
        for (banned) |name| if (std.mem.eql(u8, req.method, name)) {
            std.debug.print("unexpected request {s}\n", .{req.method});
            return error.UnexpectedRequest;
        };
    }
}

fn replyTo(d: *D, req: *root.app.worker.Completion, result: []const u8) !void {
    defer req.deinit();
    try reply(d, req.ticket, req.method, req.params_json, result);
}

const pane_rpcs = [_][]const u8{ "probe", "git.log", "providers.quotas" };

test "terminal mode with zero projects starts one shell, attaches it, and starts no shell after the exit" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktopOn(tmp.dir, .terminal);
    defer d.deinit();
    d.work.workspace_open = true;
    d.pane.tab = .git_log;
    try reply(&d, 1, "snapshot", "{}", "{\"Projects\":[]}");
    const before_spawn = pane_rpcs ++ [_][]const u8{ "tern.spawn", "tern.pty.attach" };
    try replyTo(&d, try takeUntil(&d, "tern.status", &before_spawn), "{\"tabs\":[]}");
    const spawn = try takeUntil(&d, "tern.spawn", &(pane_rpcs ++ [_][]const u8{"tern.pty.attach"}));
    try t.expectEqualStrings("{\"project_id\":\"\",\"agent_kind\":\"shell\"}", spawn.params_json);
    try replyTo(&d, spawn, "{\"block_id\":\"vpty-1\"}");
    const status = try takeUntil(&d, "tern.status", &(pane_rpcs ++ [_][]const u8{ "tern.spawn", "tern.pty.attach" }));
    // The attach needs libghostty-vt (KEPHAL_GHOSTTY_VT_LIB or the library path of the build).
    data.openTerminalLibrary(&d) catch |err| {
        status.deinit();
        return if (err == error.LibraryNotFound) error.SkipZigTest else err;
    };
    try replyTo(&d, status, "{\"tabs\":[{\"block_id\":\"vpty-1\",\"agent_kind\":\"shell\",\"live\":true}]}");
    const attach = try takeUntil(&d, "tern.pty.attach", &(pane_rpcs ++ [_][]const u8{"tern.spawn"}));
    defer attach.deinit();
    const params = try protocol.parse(struct { block_id: []const u8 }, t.allocator, attach.params_json);
    defer params.deinit();
    try t.expectEqualStrings("vpty-1", params.value.block_id);

    // The shell exits: the daemon drops the tab and the next status has 0 tabs.
    try data.refreshCli(&d);
    try replyTo(&d, try takeUntil(&d, "tern.status", &.{"tern.spawn"}), "{\"tabs\":[]}");
    try expectNoRequest(&d, &.{"tern.spawn"});
    try t.expect(d.work.cli_composing and d.work.cli_tabs.len == 0);
}

test "terminal mode keeps an existing session at start and through a mode change" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktopOn(tmp.dir, .terminal);
    defer d.deinit();
    // A live session attaches, and the attach needs libghostty-vt.
    data.openTerminalLibrary(&d) catch |err| return if (err == error.LibraryNotFound) error.SkipZigTest else err;
    const one_tab = "{\"tabs\":[{\"block_id\":\"vpty-7\",\"agent_kind\":\"shell\",\"live\":true}]}";
    try reply(&d, 1, "snapshot", "{}", "{\"Projects\":[]}");
    try replyTo(&d, try takeUntil(&d, "tern.status", &.{"tern.spawn"}), one_tab);
    try expectNoRequest(&d, &.{"tern.spawn"});
    try t.expectEqualStrings("vpty-7", d.work.active_cli_block);

    const lifecycle = [_][]const u8{ "tern.spawn", "tern.close" };
    try actions.workAction(&d, .{ .set_surface = .desktop });
    try expectNoRequest(&d, &lifecycle);
    try actions.workAction(&d, .{ .set_surface = .terminal });
    try replyTo(&d, try takeUntil(&d, "tern.status", &lifecycle), one_tab);
    try expectNoRequest(&d, &lifecycle);
    try t.expectEqual(root.wb.Surface.terminal, d.work.surface);
    try t.expectEqualStrings("vpty-7", d.work.active_cli_block);
}

test "terminal mode gives plain Ctrl chords to the shell and keeps the app chords" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    const macos = builtin.os.tag == .macos;
    for ([_]root.wb.Surface{ .desktop, .cli, .terminal }) |surface| {
        for ([_]u32{ 'K', 'B', 'J', 'N', 0xdc }) |code| {
            for ([_]bool{ false, true }) |app| {
                d.work.surface = surface;
                d.modal.palette.open = false;
                const key: root.ui.platform.Key = .{ .code = code, .scan = 0, .extended = false, .repeated = false, .shift = app and !macos, .ctrl = true, .alt = false, .super = app and macos };
                const want = switch (surface) {
                    .terminal => app,
                    .cli => code != 'N',
                    .desktop => true,
                };
                t.expectEqual(want, try d.shortcut(key)) catch |err| {
                    std.debug.print("surface {s} key {c} app {}\n", .{ surface.name(), @as(u8, @intCast(code & 0x7f)), app });
                    return err;
                };
            }
        }
    }
    // Ctrl+Shift+N in terminal mode starts a shell at once, with no launchpad.
    (try takeUntil(&d, "tern.spawn", &.{})).deinit();
}

test "thread.delete reply removes the row, moves a deleted selection by the archive rule and maps a refusal to the stop-first notice" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    try d.store.select("p", "gone");
    try reply(&d, 1, "snapshot", "{\"ThreadID\":\"gone\"}",
        \\{"Projects":[{"ID":"p","Name":"P"}],"Threads":[{"ID":"gone","ProjectID":"p"},{"ID":"old","ProjectID":"p","Archived":true},{"ID":"next","ProjectID":"p"},{"ID":"other","ProjectID":"p"}]}
    );
    const hasThread = struct {
        fn in(dd: *D, id: []const u8) bool {
            for (dd.store.snapshot.?.value.Threads orelse &.{}) |th| if (std.mem.eql(u8, th.ID, id)) return true;
            return false;
        }
    }.in;
    try t.expect(hasThread(&d, "gone"));
    d.worker.?.flushPending();
    while (d.worker.?.take()) |req| req.deinit();
    // The selected thread: its row goes and the selection moves to the first thread of the project that is not archived.
    try actions.workAction(&d, .{ .delete_thread = .{ .ThreadID = "gone" } });
    const del = try expectRequest(&d, "thread.delete", .{ .ThreadID = "gone" });
    try reply(&d, del, "thread.delete", "{\"ThreadID\":\"gone\"}", "true");
    try t.expect(!hasThread(&d, "gone"));
    try t.expectEqualStrings("next", d.store.active_thread);
    try t.expectEqualStrings("p", d.store.active_project);
    // A thread that is not selected: its row goes and the selection stays.
    try reply(&d, del + 1, "thread.delete", "{\"ThreadID\":\"other\"}", "true");
    try t.expect(!hasThread(&d, "other"));
    try t.expectEqualStrings("next", d.store.active_thread);
    // The daemon refuses a thread with an active run: the row stays and the notice tells the user to stop it first.
    const refused = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"mock","error":{"code":"conflict","message":"ThreadRunning"}}
    , "mock");
    defer refused.deinit();
    data.completion(&d, &.{ .allocator = t.allocator, .ticket = del + 2, .method = "thread.delete", .params_json = "{\"ThreadID\":\"next\"}", .outcome = .{ .rpc = refused } });
    try t.expect(hasThread(&d, "next"));
    try t.expectEqualStrings(root.app.i18n.tr(d.modal.language(), .delete_session_running), d.toast[0..d.toast_len]);
    try t.expect(std.mem.indexOf(u8, d.toast[0..d.toast_len], "ThreadRunning") == null);
}

var first_output_calls: usize = 0;
fn countFirstOutput() void {
    first_output_calls += 1;
}

test "the first terminal output fires the start mark once, only in terminal mode" {
    for ([_]root.wb.Surface{ .terminal, .cli, .desktop }) |surface| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var d = try queuedDesktopOn(tmp.dir, surface);
        defer d.deinit();
        d.config.on_first_terminal_output = countFirstOutput;
        first_output_calls = 0;
        data.openTerminalLibrary(&d) catch |err| return if (err == error.LibraryNotFound) error.SkipZigTest else err;
        for ([_][]const u8{ "1", "2" }) |seq| {
            const json = try std.fmt.allocPrint(t.allocator, "{{\"version\":1,\"request_id\":\"mock\",\"result\":{{\"raw\":\"aGk=\",\"seq\":{s}}}}}", .{seq});
            defer t.allocator.free(json);
            const result = try root.app.ipc_client.framing.decodeResponse(t.allocator, json, "mock");
            defer result.deinit();
            _ = try data.applyTerminalUpdate(&d, result);
        }
        try t.expectEqual(@as(usize, @intFromBool(surface == .terminal)), first_output_calls);
    }
}

test "Ctrl+Shift+M toggles between desktop and cli surfaces and plain Ctrl+M stays with the view" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    const macos = builtin.os.tag == .macos;
    for ([_]root.wb.Surface{ .desktop, .cli }) |surface| {
        d.work.surface = surface;
        const plain: root.ui.platform.Key = .{ .code = 'M', .scan = 0, .extended = false, .repeated = false, .shift = false, .ctrl = !macos, .alt = false, .super = macos };
        try t.expect(!try d.shortcut(plain));
        try t.expectEqual(surface, d.work.surface);
        var chord = plain;
        chord.shift = true;
        // The shortcut consumes the chord and toggles between Desktop and Terminal.
        try t.expect(try d.shortcut(chord));
        try t.expectEqual(if (surface == .desktop) root.wb.Surface.cli else root.wb.Surface.desktop, d.work.surface);
    }
}

test "terminal mode starts one shell when the empty card is clicked before the first status reply" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktopOn(tmp.dir, .terminal);
    defer d.deinit();
    try reply(&d, 1, "snapshot", "{}", "{\"Projects\":[]}");
    const status = try takeUntil(&d, "tern.status", &.{"tern.spawn"});
    // The person clicks "Open terminal" while the automatic start waits for tern.status.
    try actions.workAction(&d, .{ .cli_spawn = .{ .project_id = "", .agent = "shell", .prompt = "" } });
    try t.expect(d.work.cli_starting);
    const spawn = try takeUntil(&d, "tern.spawn", &.{});
    // The status reply left before the spawn: it shows 0 tabs, and the armed start must not add a 2nd shell.
    try replyTo(&d, status, "{\"tabs\":[]}");
    try expectNoRequest(&d, &.{"tern.spawn"});
    try t.expect(d.work.cli_starting);
    try replyTo(&d, spawn, "{\"block_id\":\"vpty-1\"}");
    try replyTo(&d, try takeUntil(&d, "tern.status", &.{"tern.spawn"}), "{\"tabs\":[{\"block_id\":\"vpty-1\",\"agent_kind\":\"shell\",\"live\":true}]}");
    try t.expect(!d.work.cli_starting and d.work.cli_tabs.len == 1);
    try expectNoRequest(&d, &.{"tern.spawn"});
}

test "a failed session start lets the empty card start a shell again" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktopOn(tmp.dir, .terminal);
    defer d.deinit();
    try reply(&d, 1, "snapshot", "{}", "{\"Projects\":[]}");
    try replyTo(&d, try takeUntil(&d, "tern.status", &.{"tern.spawn"}), "{\"tabs\":[]}");
    const spawn = try takeUntil(&d, "tern.spawn", &.{});
    defer spawn.deinit();
    try t.expect(d.work.cli_starting and d.cli_spawn_in_flight);
    data.completion(&d, &.{ .allocator = t.allocator, .ticket = spawn.ticket, .method = spawn.method, .outcome = .{ .rpc = error.Canceled } });
    try t.expect(!d.work.cli_starting and !d.cli_spawn_in_flight);
}

test "thread.fork selects the new branch session, and edit and resend sends the edit only on the branch" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.store.connected = true;
    try d.store.select("p1", "parent");

    // Edit and resend: fork before the message, then run.send the edited text on the branch.
    try actions.workAction(&d, .{ .branch_thread = .{ .thread_id = "parent", .entry_id = "e3", .title = "Parent (branch)", .text = "edited text" } });
    const fork = try takeRequest(&d, "thread.fork");
    {
        defer fork.deinit();
        const P = struct { ThreadID: []const u8 = "", EntryID: []const u8 = "", Before: bool = false, Title: []const u8 = "" };
        const params = try std.json.parseFromSlice(P, t.allocator, fork.params_json, .{});
        defer params.deinit();
        try t.expectEqualStrings("parent", params.value.ThreadID);
        try t.expectEqualStrings("e3", params.value.EntryID);
        try t.expect(params.value.Before);
        try t.expectEqualStrings("Parent (branch)", params.value.Title);
        try reply(&d, fork.ticket, fork.method, fork.params_json,
            \\{"ID":"branch-1","ProjectID":"p1","Title":"Parent (branch)","ForkedFrom":"parent"}
        );
    }
    const send = try takeRequest(&d, "run.send");
    {
        defer send.deinit();
        try t.expect(std.mem.indexOf(u8, send.params_json, "\"ThreadID\":\"branch-1\"") != null);
        try t.expect(std.mem.indexOf(u8, send.params_json, "\"Text\":\"edited text\"") != null);
        try t.expect(std.mem.indexOf(u8, send.params_json, "parent") == null);
    }
    try t.expectEqualStrings("branch-1", d.store.active_thread);
    try t.expectEqualStrings("p1", d.store.active_project);
}

test "branch session asks for the latest persisted timeline without a local history page" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.store.connected = true;
    try d.store.select("p1", "parent");
    try actions.workAction(&d, .{ .branch_thread = .{ .thread_id = "parent", .title = "Parent (branch)" } });
    const fork = try takeRequest(&d, "thread.fork");
    defer fork.deinit();
    const params = try std.json.parseFromSlice(struct { ThreadID: []const u8, Latest: bool, Title: []const u8 }, t.allocator, fork.params_json, .{});
    defer params.deinit();
    try t.expect(params.value.Latest);
    try t.expectEqualStrings("parent", params.value.ThreadID);
    try t.expectEqualStrings("Parent (branch)", params.value.Title);
    try reply(&d, fork.ticket, fork.method, fork.params_json,
        \\{"ID":"fresh-branch","ProjectID":"p1","Title":"Parent (branch)","ForkedFrom":"parent"}
    );
    try t.expectEqualStrings("fresh-branch", d.store.active_thread);
    d.worker.?.flushPending();
    while (d.worker.?.take()) |req| {
        defer req.deinit();
        try t.expect(!std.mem.eql(u8, req.method, "run.send"));
    }
}

test "branch from here forks through the message and opens the branch without sending" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.store.connected = true;
    try d.store.select("p1", "parent");
    try actions.workAction(&d, .{ .branch_thread = .{ .thread_id = "parent", .entry_id = "e2" } });
    const fork = try takeRequest(&d, "thread.fork");
    defer fork.deinit();
    try t.expect(std.mem.indexOf(u8, fork.params_json, "\"Before\":false") != null);
    try t.expect(std.mem.indexOf(u8, fork.params_json, "\"EntryID\":\"e2\"") != null);
    try reply(&d, fork.ticket, fork.method, fork.params_json,
        \\{"ID":"branch-2","ProjectID":"p1","Title":"Parent","ForkedFrom":"parent"}
    );
    try t.expectEqualStrings("branch-2", d.store.active_thread);
    d.worker.?.flushPending();
    while (d.worker.?.take()) |req| {
        defer req.deinit();
        try t.expect(!std.mem.eql(u8, req.method, "run.send"));
    }
}

test "a failed github RPC shows the daemon error detail next to the error name" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.store.connected = true;

    // A daemon with error details: the notice shows the name and the first gh stderr line.
    const with_detail = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"mock","error":{"code":"operation_failed","message":"GhCommandFailed","detail":"HTTP 404: Not Found (https://api.github.com/repos/o/r/pulls)"}}
    , "mock");
    defer with_detail.deinit();
    data.completion(&d, &.{ .allocator = t.allocator, .ticket = 1, .method = "github.pr.comment", .params_json = "{}", .outcome = .{ .rpc = with_detail } });
    try t.expectEqualStrings("GhCommandFailed: HTTP 404: Not Found (https://api.github.com/repos/o/r/pulls)", d.toast[0..d.toast_len]);

    // An older daemon sends no detail: the notice stays the error name.
    const without = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"mock","error":{"code":"operation_failed","message":"GhNotAuthenticated"}}
    , "mock");
    defer without.deinit();
    data.completion(&d, &.{ .allocator = t.allocator, .ticket = 2, .method = "github.pr.comment", .params_json = "{}", .outcome = .{ .rpc = without } });
    try t.expectEqualStrings("GhNotAuthenticated", d.toast[0..d.toast_len]);

    // A long detail is cut at a UTF-8 boundary inside the notice buffer.
    var small: [12]u8 = undefined;
    const e: root.app.ipc_client.framing.RpcError = .{ .code = "x", .message = "Gh", .detail = "  \u{4e2d}\u{6587}\u{6587}\u{6587}\n" };
    const cut = e.noticeText(&small);
    try t.expect(std.unicode.utf8ValidateSlice(cut));
    try t.expectEqualStrings("Gh: \u{4e2d}\u{6587}", cut);
}

test "sandbox.config.get survives scope changes, surfaces errors instead of hanging, and parses Windows backends" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.store.connected = true;

    // 1. Daemon error on sandbox.config.get must populate sandbox_status rather than leaving "Loading...".
    const err_resp = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"mock","error":{"code":"method_not_found","message":"MethodNotFound"}}
    , "mock");
    defer err_resp.deinit();
    data.completion(&d, &.{ .allocator = t.allocator, .ticket = 1, .method = "sandbox.config.get", .params_json = "{}", .outcome = .{ .rpc = err_resp } });
    data.project(&d);
    try t.expectEqual(@as(usize, 0), d.modal.data.sandbox_backends.len);
    try t.expectEqualStrings("MethodNotFound", d.modal.data.sandbox_status);

    // 2. Selecting the sandbox tab clears stale error and submits sandbox.config.get.
    try actions.settingsAction(&d, .{ .select_tab = .sandbox });
    const req_ticket = try expectRequest(&d, "sandbox.config.get", struct {}{});
    data.project(&d);
    try t.expectEqualStrings("", d.modal.data.sandbox_status);

    // 3. Even if scope_start advances while sandbox.config.get is in flight, its global reply must not be dropped.
    d.scope_start = req_ticket + 50;
    const caps_json =
        \\{"config":{"backend":"none","network":true},"backends":[{"id":"none","name":"None (host)","name_zh":"不隔离（宿主机）","desc":"Host","desc_zh":"宿主机","kind":"none","available":true,"implemented":true},{"id":"windows-sandbox","name":"Windows Sandbox","name_zh":"Windows Sandbox","desc":"Hyper-V","desc_zh":"Hyper-V","kind":"vm","available":false,"implemented":false,"reason":"Not installed","reason_zh":"未安装"},{"id":"wsl","name":"WSL","name_zh":"WSL","desc":"WSL","desc_zh":"WSL","kind":"vm","available":true,"implemented":false,"path":"C:\\WINDOWS\\system32\\wsl.exe","reason":"Detected; not supported yet","reason_zh":"已检测到，暂不支持"},{"id":"docker","name":"Docker","name_zh":"Docker","desc":"Docker","desc_zh":"Docker","kind":"container","available":false,"implemented":false,"reason":"Not installed","reason_zh":"未安装"}],"policy_preview":"No sandbox: processes run on the host with your full user rights."}
    ;
    try reply(&d, req_ticket, "sandbox.config.get", "{}", caps_json);
    data.project(&d);
    try t.expectEqual(@as(usize, 4), d.modal.data.sandbox_backends.len);
    try t.expectEqualStrings("none", d.modal.data.sandbox_backends[0].id);
    try t.expectEqualStrings("wsl", d.modal.data.sandbox_backends[2].id);
    try t.expect(d.modal.data.sandbox_backends[2].available);
    try t.expectEqualStrings("", d.modal.data.sandbox_status);
    try t.expectEqualStrings("No sandbox: processes run on the host with your full user rights.", d.modal.data.sandbox_policy_preview);
}


test "DAG studio reloads keep the selected workflow" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.store.connected = true;
    d.work.mode = .dag;
    try reply(&d, 1, "dag.studio.get", "{\"template_id\":\"w2\"}",
        \\{"workflow":{"id":"w2","name":"Second","nodes":[{"id":"a"},{"id":"b"}],"edges":[]},"workflows":[{"id":"w1","name":"First"},{"id":"w2","name":"Second"}],"nodes":[]}
    );
    try t.expectEqualStrings("w2", d.studio.dag.workflow.id);
    // A reload of the same workflow keeps the selected node.
    const dag_canvas = root.studio.dag_canvas;
    d.studio.dag.selected = dag_canvas.nodeId("b");
    try reply(&d, 4, "dag.studio.get", "{\"template_id\":\"w2\"}",
        \\{"workflow":{"id":"w2","name":"Second","nodes":[{"id":"a"},{"id":"b"}],"edges":[]},"workflows":[],"nodes":[]}
    );
    try t.expectEqual(dag_canvas.nodeId("b"), d.studio.dag.selected.?);
    // A run method reloads the run list only; the canvas keeps its workflow.
    try reply(&d, 2, "dag.run.cancel", "{\"run_id\":\"r1\"}", "{}");
    _ = try expectRequest(&d, "dag.run.list", .{ .project_id = d.store.active_project, .limit = @as(i64, 20) });
    try expectNoRequest(&d, &.{"dag.studio.get"});
    // Other dag.* replies reload the studio for the selected workflow, not the first one.
    try reply(&d, 3, "dag.node.save", "{}", "{}");
    _ = try expectRequest(&d, "dag.studio.get", .{ .template_id = "w2" });
    var runs = try takeRequest(&d, "dag.run.list");
    runs.deinit();
    // A studio reload from an event also asks for the selected workflow.
    try data.loadStudio(&d);
    _ = try expectRequest(&d, "dag.studio.get", .{ .template_id = "w2" });
}


test "a DAG run snapshot with a possible timeout shows the hint" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.store.connected = true;
    d.work.mode = .dag;
    try reply(&d, 1, "dag.run.get", "{\"run_id\":\"r1\"}",
        \\{"attention":{"kind":"possible_timeout","node_id":"a","attempt":1,"elapsed_sec":1805,"soft_timeout_sec":1800,"hint":"Agent node a has run 30 min"},"run":{"id":"r1","state":"running","summary":""},"nodes":[{"node_id":"a","state":"running","last_summary":"","attention":{"kind":"possible_timeout"}}],"attempts":[]}
    );
    try t.expectEqualStrings("Agent node a has run 30 min", d.studio.dag.run_summary);
    try t.expectEqualStrings("Agent node a has run 30 min", d.studio.dag.runs[0].output);
}

test "a DAG soft timeout confirm sends dag.node.confirm_timeout and the run list keeps every notice" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.store.connected = true;
    d.work.mode = .dag;
    // The user confirms on the older run r1, not the newest one.
    try actions.studioAction(&d, .{ .dag_confirm_timeout = .{ .target = .{ .run_id = "r1", .node_id = "a" }, .cancel = false } });
    const ticket = try expectRequest(&d, "dag.node.confirm_timeout", .{ .run_id = "r1", .node_id = "a", .action = "continue" });
    try actions.studioAction(&d, .{ .dag_confirm_timeout = .{ .target = .{ .run_id = "r1", .node_id = "a" }, .cancel = true } });
    _ = try expectRequest(&d, "dag.node.confirm_timeout", .{ .run_id = "r1", .node_id = "a", .action = "cancel" });
    d.studio.dag.run_id = try d.own("r1");
    try reply(&d, ticket, "dag.node.confirm_timeout", "{\"run_id\":\"r1\",\"node_id\":\"a\",\"action\":\"continue\"}",
        \\{"run":{"id":"r1","state":"running"},"nodes":[],"attempts":[]}
    );
    const list = try expectRequest(&d, "dag.run.list", .{ .project_id = d.store.active_project, .limit = @as(i64, 20) });
    // The list keeps the selected run r1 and reads the attention of every row.
    try reply(&d, list, "dag.run.list", "{}",
        \\{"runs":[{"id":"r2","state":"running","summary":"newest","attention":{"kind":"possible_timeout","node_id":"b","attempt":1,"elapsed_sec":1900,"soft_timeout_sec":1800}},{"id":"r1","state":"running","summary":"older"}]}
    );
    try t.expectEqualStrings("r1", d.studio.dag.run_id);
    try t.expectEqualStrings("older", d.studio.dag.run_summary);
    _ = try expectRequest(&d, "dag.run.get", .{ .run_id = "r1" });
    const att = d.studio.dag.attentionFor("r2") orelse return error.MissingAttention;
    try t.expectEqualStrings("b", att.node_id);
    try t.expectEqual(@as(i64, 1900), att.elapsed_sec);
    try t.expect(d.studio.dag.attentionFor("r1") == null);
}

test "a DAG node cancelled after a possible timeout shows as cancelled" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    d.store.connected = true;
    d.work.mode = .dag;
    try reply(&d, 1, "dag.run.get", "{\"run_id\":\"r1\"}",
        \\{"run":{"id":"r1","state":"cancelled","summary":""},"nodes":[{"node_id":"a","state":"cancelled","last_summary":"","attention":{"kind":"timeout_cancelled"}},{"node_id":"b","state":"cancelled","last_summary":""},{"node_id":"c","state":"done","last_summary":""}],"attempts":[]}
    );
    try t.expect(d.studio.dag.runs[0].status == .cancelled);
    try t.expect(d.studio.dag.runs[1].status == .cancelled);
    try t.expect(d.studio.dag.runs[2].status == .succeeded);
    try t.expect(!d.studio.dag.run_active);
}

test "slash catalog, visible browser tab and app language reach the daemon (Go commandsFor, syncBrowserVisibility, sync_language)" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    try d.store.select("p", "t");
    d.store.connected = true;
    // runtime.commands: one request per key; the reply feeds the composer.
    try actions.workAction(&d, .{ .load_runtime_commands = "claude" });
    try actions.workAction(&d, .{ .load_runtime_commands = "claude" });
    const params = "{\"Runtime\":\"claude\",\"Worktree\":\"\",\"ProjectPath\":\"\"}";
    const rc = try expectRequest(&d, "runtime.commands", .{ .Runtime = "claude", .Worktree = "", .ProjectPath = "" });
    try reply(&d, rc, "runtime.commands", params, "[{\"name\":\"deploy\",\"kind\":\"skill\",\"scope\":\"plugin\",\"path\":\"/p/SKILL.md\"}]");
    data.project(&d);
    try t.expectEqualStrings("claude", d.work.runtime_commands_runtime);
    try t.expectEqual(@as(usize, 1), d.work.runtime_commands.len);
    try t.expectEqualStrings("deploy", d.work.runtime_commands[0].name);
    // A loaded key sends nothing more.
    try actions.workAction(&d, .{ .load_runtime_commands = "claude" });
    d.worker.?.flushPending();
    try t.expect(d.worker.?.take() == null);

    // browser.visible: the shown tab, then none when the pane hides.
    var rec: @import("rich").browser_shm.BrowserTabRecord = .{ .snapshot = .{ .tab_id = 5, .url = "https://a.example/" } };
    d.pane.browser.tabs = (&rec)[0..1];
    d.pane.browser.active_tab = 5;
    d.work.workspace_open = true;
    d.pane.tab = .browser;
    data.project(&d);
    _ = try expectRequest(&d, "browser.visible", .{ .tab_ids = &[_]u64{5} });
    data.project(&d);
    d.pane.tab = .files;
    data.project(&d);
    _ = try expectRequest(&d, "browser.visible", .{ .tab_ids = &[_]u64{} });

    // A new app language goes to the running engine.
    d.pane.browser.language = .zh_CN;
    data.project(&d);
    _ = try expectRequest(&d, "browser.sync_language", .{ .language = "zh-CN" });
    data.project(&d);
    d.worker.?.flushPending();
    try t.expect(d.worker.?.take() == null);
}

test "Issue #27: Settings refresh_usage tracks loading across quotas+probe and reports success or failure" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    try actions.settingsAction(&d, .refresh_usage);
    data.project(&d);
    try t.expect(d.modal.data.quotas_loading);
    try t.expectEqualStrings("", d.modal.data.quotas_refresh_error);
    try t.expect(!d.modal.data.quotas_refresh_ok);

    const u_req = try takeRequest(&d, "usage.stats");
    defer u_req.deinit();
    const q_req = try takeRequest(&d, "providers.quotas");
    defer q_req.deinit();
    const p_req = try takeRequest(&d, "probe");
    defer p_req.deinit();

    // 1. Complete providers.quotas -> still loading while probe is in flight.
    try reply(&d, q_req.ticket, "providers.quotas", q_req.params_json, "{\"providers\":{},\"updated_at\":1700000000}");
    data.project(&d);
    try t.expect(d.modal.data.quotas_loading);

    // 2. Complete manual probe -> loading clears and quotas_refresh_ok becomes true.
    try reply(&d, p_req.ticket, "probe", p_req.params_json, "{}");
    data.project(&d);
    try t.expect(!d.modal.data.quotas_loading);
    try t.expect(d.modal.data.quotas_refresh_ok);
    try t.expectEqualStrings("", d.modal.data.quotas_refresh_error);

    // 3. A failed refresh surfaces a readable error and clears loading.
    try actions.settingsAction(&d, .refresh_usage);
    const usage2 = try takeRequest(&d, "usage.stats");
    defer usage2.deinit();
    const quotas2 = try takeRequest(&d, "providers.quotas");
    defer quotas2.deinit();
    const probe2 = try takeRequest(&d, "probe");
    defer probe2.deinit();
    const err_resp = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"mock","error":{"code":"upstream","message":"OpenCode Go returned HTTP 404"}}
    , "mock");
    defer err_resp.deinit();
    data.completion(&d, &.{ .allocator = t.allocator, .ticket = quotas2.ticket, .method = "providers.quotas", .params_json = quotas2.params_json, .outcome = .{ .rpc = err_resp } });
    try reply(&d, probe2.ticket, "probe", probe2.params_json, "{}");
    data.project(&d);
    try t.expect(!d.modal.data.quotas_loading);
    try t.expect(!d.modal.data.quotas_refresh_ok);
    try t.expectEqualStrings("OpenCode Go returned HTTP 404", d.modal.data.quotas_refresh_error);
}

test "answer_async_ask steers active run with fallback to run.send without touching composer draft" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    try d.store.select("p1", "t1");
    try d.work.compose.restore(d.a, "p1", .{ .ThreadID = "t1", .Text = "keep my draft" });
    d.work.compose.current = root.wb.keyId(root.wb.keyId(root.wb.id("draft"), "p1"), "t1");

    // 1. Active run -> dispatches run.steer and preserves composer draft.
    try actions.workAction(&d, .{ .answer_async_ask = .{ .thread_id = "t1", .run_id = "run-1", .text = "Keep cache?: Yes" } });
    const steer_req = try takeRequest(&d, "run.steer");
    defer steer_req.deinit();
    try t.expect(std.mem.indexOf(u8, steer_req.params_json, "\"ThreadID\":\"t1\"") != null);
    try t.expect(std.mem.indexOf(u8, steer_req.params_json, "\"RunID\":\"run-1\"") != null);
    try t.expect(std.mem.indexOf(u8, steer_req.params_json, "\"Text\":\"Keep cache?: Yes\"") != null);
    try t.expectEqualStrings("keep my draft", d.work.compose.draft().editor.text());

    // 2. If run.steer errors (run completed in flight), automatically falls back to run.send without error toast or draft change.
    const steer_err = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"mock","error":{"code":"conflict","message":"run is not active"}}
    , "mock");
    defer steer_err.deinit();
    data.completion(&d, &.{ .allocator = t.allocator, .ticket = steer_req.ticket, .method = "run.steer", .params_json = steer_req.params_json, .outcome = .{ .rpc = steer_err } });
    try t.expect(!d.toast_active);
    const fallback_req = try takeRequest(&d, "run.send");
    defer fallback_req.deinit();
    try t.expect(std.mem.indexOf(u8, fallback_req.params_json, "\"ThreadID\":\"t1\"") != null);
    try t.expect(std.mem.indexOf(u8, fallback_req.params_json, "\"Text\":\"Keep cache?: Yes\"") != null);
    try t.expectEqualStrings("keep my draft", d.work.compose.draft().editor.text());

    // 3. Idle thread (empty run_id) -> dispatches run.send directly.
    try actions.workAction(&d, .{ .answer_async_ask = .{ .thread_id = "t1", .run_id = "", .text = "Next?: Build" } });
    const idle_req = try takeRequest(&d, "run.send");
    defer idle_req.deinit();
    try t.expect(std.mem.indexOf(u8, idle_req.params_json, "\"Text\":\"Next?: Build\"") != null);
    try t.expectEqualStrings("keep my draft", d.work.compose.draft().editor.text());
}

test "attachFilePaths attaches copied files and folders to composer and queue edit with dedup and error resilience" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "spec.pdf", .data = "%PDF-1.7\nhello" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "shot.png", .data = "\x89PNG\r\n\x1a\n" });
    try tmp.dir.createDir(t.io, "docs", .default_dir);

    const root_dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root_dir);
    const pdf_path = try std.fs.path.join(t.allocator, &.{ root_dir, "spec.pdf" });
    defer t.allocator.free(pdf_path);
    const png_path = try std.fs.path.join(t.allocator, &.{ root_dir, "shot.png" });
    defer t.allocator.free(png_path);
    const dir_path = try std.fs.path.join(t.allocator, &.{ root_dir, "docs" });
    defer t.allocator.free(dir_path);
    const missing_path = try std.fs.path.join(t.allocator, &.{ root_dir, "missing.txt" });
    defer t.allocator.free(missing_path);

    var d = try queuedDesktop(tmp.dir);
    defer d.deinit();
    try d.store.select("p1", "t1");
    try d.work.compose.restore(d.a, "p1", .{ .ThreadID = "t1", .Text = "" });
    d.work.compose.current = root.wb.keyId(root.wb.keyId(root.wb.id("draft"), "p1"), "t1");

    // 1. Composer: attaches valid files & folders, skips missing path, deduplicates identical paths.
    try actions.attachFilePaths(&d, &.{ pdf_path, missing_path, png_path, dir_path, pdf_path }, false);
    const comp_files = d.work.compose.draft().files.items;
    try t.expectEqual(@as(usize, 3), comp_files.len);
    try t.expectEqualStrings("spec.pdf", comp_files[0].name);
    try t.expectEqualStrings("application/pdf", comp_files[0].mimeType);
    try t.expectEqual(@as(i64, 14), comp_files[0].sizeBytes);
    try t.expectEqualStrings("shot.png", comp_files[1].name);
    try t.expectEqualStrings("image/png", comp_files[1].mimeType);
    try t.expectEqualStrings("docs", comp_files[2].name);
    try t.expectEqual(@as(i64, 0), comp_files[2].sizeBytes);

    // 2. Queue edit target attaches to inline queue editor without mutating composer draft.
    try d.work.timeline.queue_edit.start(d.a, .{ .ID = "run-q1", .ThreadID = "t1", .Input = "queued text" });
    try actions.attachFilePaths(&d, &.{ pdf_path, png_path }, true);
    try t.expectEqual(@as(usize, 2), d.work.timeline.queue_edit.files.items.len);
    try t.expectEqualStrings("spec.pdf", d.work.timeline.queue_edit.files.items[0].name);
    try t.expectEqualStrings("shot.png", d.work.timeline.queue_edit.files.items[1].name);
    try t.expectEqual(@as(usize, 3), d.work.compose.draft().files.items.len);
}
