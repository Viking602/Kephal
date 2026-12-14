const std = @import("std");
const b = @import("mod.zig");
const Tester = b.ui.tester.Tester;
const a = std.testing.allocator;
const expect = std.testing.expect;
const eq = std.testing.expectEqual;
const strings = std.testing.expectEqualStrings;
const rect = b.rect;

const ParityFixture = struct {
    state: b.WorkbenchState,
    store: b.Store,
    t: *Tester,
    actions: []const b.WorkbenchAction = &.{},

    fn init() !ParityFixture {
        return initSized(1440, 900);
    }
    fn initSized(width: u32, height: u32) !ParityFixture {
        const t = try Tester.init(a, width, height, true);
        errdefer t.deinit();
        var store = try b.Store.init(a, "gui:parity");
        errdefer store.deinit();
        try store.select("p1", "t1");
        return .{ .state = try b.WorkbenchState.init(a), .store = store, .t = t };
    }
    fn deinit(f: *ParityFixture) void {
        if (f.t.ctx.renderer) |r| f.state.deinitImages(r);
        f.state.deinit();
        f.store.deinit();
        f.t.deinit();
    }
    fn applyData(f: *ParityFixture, snap: b.p.Snapshot, active_thread: []const u8) !void {
        const json = try std.json.Stringify.valueAlloc(a, snap, .{});
        defer a.free(json);
        try f.store.applySnapshot(try b.p.parse(b.p.Snapshot, a, json), active_thread);
    }
    fn draw(c: *b.C, r: b.R) !void {
        const f: *ParityFixture = @ptrCast(@alignCast(c.user_data.?));
        f.actions = b.paint(c, &f.state, &f.store, r);
        if (f.state.last_error) |err| return err;
    }
    fn start(f: *ParityFixture) !void {
        f.t.setView(draw, f);
        try f.t.frame();
        try f.t.frame();
    }
    fn region(f: *ParityFixture, id: u64) !b.R {
        for (f.t.ctx.layout.regions.items) |h| if (h.id == id) {
            const visible = h.rect.intersect(h.clip);
            if (!visible.isEmpty()) return visible;
        };
        return error.MissingVisibleControl;
    }
    fn click(f: *ParityFixture, id: u64) !void {
        const r = try f.region(id);
        const x = r.x + r.w / 2;
        const y = r.y + r.h / 2;
        try f.t.click(x, y);
        try f.t.frame();
    }
    fn hasAction(f: *const ParityFixture, tag: std.meta.Tag(b.WorkbenchAction)) ?b.WorkbenchAction {
        for (f.actions) |act| if (std.meta.activeTag(act) == tag) return act;
        return null;
    }
};

test "sidebar_dag_tree caller extraction, nested runs, history toggle and clear history" {
    const dag = b.sidebar_dag_tree;
    const c1 = try dag.callerKey(a, .{ .caller_pane_id = "cli:blk-7:pane-0" });
    defer a.free(c1);
    try strings("cli:blk-7", c1);
    const c2 = try dag.callerKey(a, .{ .caller_thread_id = "t1" });
    defer a.free(c2);
    try strings("thread:t1", c2);
    try strings("dag-bca2c62e", dag.runIdFromTabTitle("DAG实时 · 读日志 (dag-bca2c62e)"));
    try expect(dag.isFinishedState("completed") and dag.isActiveState("running") and dag.isWaitingState("human_wait"));
    const el = try dag.formatElapsed(a, 1000, 1125, 2000);
    defer a.free(el);
    try strings("2m05s", el);

    var f = try ParityFixture.init();
    defer f.deinit();
    f.state.now_unix = 1_750_000_000;
    f.state.dag_runs = &.{
        .{ .id = "dag-root", .workflow_name = "CI Pipeline", .state = "running", .caller_thread_id = "t1", .created_at = 1_749_999_940 },
        .{ .id = "dag-child", .workflow_name = "Unit Tests", .state = "running", .parent_run_id = "dag-root", .created_at = 1_749_999_960 },
        .{ .id = "dag-done", .workflow_name = "Deploy", .state = "completed", .caller_thread_id = "t1", .created_at = 1_749_999_000, .ended_at = 1_749_999_120 },
    };
    const projs = [_]b.p.Project{.{ .ID = "p1", .Name = "Kephal", .Branch = "main" }};
    const ths = [_]b.p.Thread{.{ .ID = "t1", .ProjectID = "p1", .Title = "Main session", .Runtime = "codex" }};
    try f.applyData(.{ .Projects = &projs, .Threads = &ths }, "t1");
    try f.start();

    // Active root & nested child runs are rendered directly under caller thread
    try f.click(b.keyId(b.id("dag.run"), "dag-root"));
    const opened = f.hasAction(.open_dag_run) orelse return error.MissingDagOpenAction;
    try strings("dag-root", opened.open_dag_run.run_id);
    _ = try f.region(b.keyId(b.id("dag.run"), "dag-child"));

    // Clear history action on caller's finished history subgroup
    const ch = b.keyId(b.id("dag.caller"), "thread:t1");
    const hkey = dag.historyKey(ch);
    try f.click(b.keyId(hkey, "clear"));
    try expect(f.hasAction(.clear_dag_history) != null);
}

test "session actions fork the active thread and paste another session's title into the submitted message" {
    var f = try ParityFixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    const source = "48b8f3527435059daaaa4444";
    try f.applyData(.{
        .Projects = &.{.{ .ID = "p1", .Name = "Project", .Path = "/tmp/project" }},
        .Threads = &.{
            .{ .ID = "t1", .ProjectID = "p1", .Title = "当前会话", .Runtime = "codex" },
            .{ .ID = source, .ProjectID = "p1", .Title = "修复登录", .Runtime = "claude" },
        },
    }, "t1");
    try f.start();
    try f.click(b.id("header.session.actions"));
    try f.click(b.w.childId(b.id("header.session.menu"), 0));
    const branch = (f.hasAction(.branch_thread) orelse return error.MissingBranch).branch_thread;
    try strings("t1", branch.thread_id);
    try strings("当前会话（分支）", branch.title);
    try strings("", branch.entry_id);
    try expect(branch.text == null);
    try f.t.advance(250);

    const row = try f.region(b.keyId(b.id("sidebar.row"), source));
    try f.t.ctx.feed(.{ .context = .{ .x = row.x + 18, .y = row.y + 8 } });
    try f.t.frame();
    try f.click(b.w.childId(b.id("thread.menu"), 9));
    const copied = (f.hasAction(.copy_text) orelse return error.MissingCopySession).copy_text;
    try strings(source, copied);
    try f.t.clipboard.appendSlice(a, copied);
    try f.t.advance(250);
    try f.click(b.id("composer.editor"));
    try f.t.textInput("继续 ");
    try f.t.keyDown(.v, .{ .ctrl = true });
    try f.t.frame();
    const visible = "继续 【会话 · 修复登录 · " ++ source ++ "】";
    try strings(visible, f.state.compose.draft().editor.text());
    try f.t.keyDown(.enter, .{});
    try f.t.frame();
    const sent = (f.hasAction(.send_message) orelse return error.MissingSend).send_message;
    try strings("t1", sent.ThreadID);
    try strings(visible, sent.Text);

    f.t.clipboard.clearRetainingCapacity();
    try f.t.clipboard.appendSlice(a, "log: " ++ source);
    try f.t.keyDown(.v, .{ .ctrl = true });
    try f.t.frame();
    try strings("log: " ++ source, f.state.compose.draft().editor.text());
}

test "session references render as compact inline blue icon+title tokens in composer, user bubbles and queued bubbles" {
    var f = try ParityFixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    const source = "28f46b9b4d8f76a2a4950f2c";
    const marker = "【会话 · 将客户端侧改为 Rust · " ++ source ++ "】";
    try f.applyData(.{
        .Projects = &.{.{ .ID = "p1", .Name = "Project", .Path = "/tmp/project" }},
        .Threads = &.{
            .{ .ID = "t1", .ProjectID = "p1", .Title = "当前会话", .Runtime = "codex" },
            .{ .ID = source, .ProjectID = "p1", .Title = "将客户端侧改为 Rust", .Runtime = "claude" },
        },
        .Runs = &.{
            .{ .ID = "r-active", .ThreadID = "t1", .State = "running", .Input = "执行中" },
            .{ .ID = "r-queued", .ThreadID = "t1", .State = "queued", .Input = "排队 " ++ marker },
        },
        .Timeline = &.{
            .{ .ID = "e-user", .Seq = 1, .Kind = "input", .Text = "参考 " ++ marker },
        },
    }, "t1");
    try f.start();

    // Paste session ID into composer: underlying text keeps canonical marker, visually shows compact blue icon+title.
    try f.t.clipboard.appendSlice(a, source);
    try f.click(b.id("composer.editor"));
    try f.t.keyDown(.v, .{ .ctrl = true });
    try f.t.frame();
    try strings(marker, f.state.compose.draft().editor.text());

    const ref_col = b.composer.sessionRefColor(f.t.ctx.palette);
    const ed_px = f.t.ctx.pixels(f.state.compose.editor_rect);
    var composer_blue: usize = 0;
    for (f.t.ctx.scene.items.items) |it| {
        const inside_ed = it.i.rect[0] >= ed_px[0] and it.i.rect[1] >= ed_px[1] and
            it.i.rect[0] < ed_px[0] + ed_px[2] and it.i.rect[1] < ed_px[1] + ed_px[3];
        if (inside_ed and @abs(it.i.color[0] - ref_col[0]) < 0.03 and @abs(it.i.color[2] - ref_col[2]) < 0.03 and it.i.color[3] > 0.5) {
            composer_blue += 1;
        }
    }
    try expect(composer_blue >= 10);

    // One Backspace removes the whole reference atomically; Ctrl+Z restores it.
    try f.t.keyDown(.backspace, .{});
    try f.t.frame();
    try strings("", f.state.compose.draft().editor.text());
    try f.t.keyDown(.z, .{ .ctrl = true });
    try f.t.frame();
    try strings(marker, f.state.compose.draft().editor.text());

    // Clicking the rendered session reference inside the sent user bubble navigates to the referenced thread.
    const entry_key = b.chat.entryKey("t1", .{ .ID = "e-user", .Seq = 1, .Kind = "input" });
    const ref_hit_id = b.w.childId(b.keyId(b.w.childId(entry_key, 0), "session.ref"), 0);
    try f.click(ref_hit_id);
    const nav = (f.hasAction(.select_thread) orelse return error.MissingSelectThread).select_thread;
    try strings("p1", nav.project);
    try strings(source, nav.thread);
}

test "sidebar scope filter, running-only, magnetic snap-to-rail, rail flyout, nav history, date buckets and full context menu" {
    const today_unix: i64 = 1_750_000_000; // 2025-06-15
    try eq(b.sidebar.DateBucket.today, b.sidebar.classifyDate("2025-06-15T10:00:00Z", today_unix).?);
    try eq(b.sidebar.DateBucket.yesterday, b.sidebar.classifyDate("2025-06-14T10:00:00Z", today_unix).?);
    try eq(b.sidebar.DateBucket.prev_7_days, b.sidebar.classifyDate("2025-06-10T10:00:00Z", today_unix).?);
    try eq(b.sidebar.DateBucket.older, b.sidebar.classifyDate("2025-05-01T10:00:00Z", today_unix).?);

    var f = try ParityFixture.init();
    defer f.deinit();
    f.state.now_unix = today_unix;
    const projs = [_]b.p.Project{
        .{ .ID = "p1", .Name = "Alpha", .Path = "/tmp/alpha", .Branch = "main", .Pinned = true },
        .{ .ID = "p2", .Name = "Beta", .Path = "/tmp/beta", .Branch = "dev" },
    };
    const ths = [_]b.p.Thread{
        .{ .ID = "t1", .ProjectID = "p1", .Title = "Active thread", .Runtime = "codex", .Branch = "feat/ui", .Worktree = "/tmp/alpha-wt", .LastActiveAt = "2025-06-15T10:00:00Z" },
        .{ .ID = "t2", .ProjectID = "p2", .Title = "Idle thread", .Runtime = "claude", .LastActiveAt = "2025-06-14T10:00:00Z" },
        .{ .ID = "t3", .ProjectID = "p1", .Title = "Archived item", .Runtime = "agy", .Archived = true },
    };
    const active_runs = [_]b.p.Run{.{ .ID = "r1", .ThreadID = "t1", .State = "running" }};
    try f.applyData(.{ .Projects = &projs, .Threads = &ths, .Runs = &active_runs }, "t1");
    try f.start();
    // Date bucket divider headers ("Today"/"Yesterday"/"Previous 7 days") are not emitted in the sidebar list.
    for (f.state.side.rows.items) |side_row| {
        try expect(side_row.kind != .date_header);
    }

    // Multi-project scope filter popover + Add project trigger
    try f.click(b.id("side.scope.open"));
    try expect(f.state.side.scope_open);
    try f.click(b.w.childId(b.id("side.scope.item"), 0));
    const filtered = f.hasAction(.filter_by_project) orelse return error.MissingFilterAction;
    try strings("p1", filtered.filter_by_project);
    try expect(!f.state.side.scope_open);
    try f.click(b.id("side.scope.open"));
    try f.click(b.id("side.scope.all"));
    try f.click(b.id("side.scope.open"));
    try f.click(b.id("side.scope.add"));
    try expect(f.hasAction(.open_project_picker) != null);

    // Running only filter hides idle thread t2
    try f.click(b.id("side.running_only"));
    try expect(f.state.side.running_only);
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.keyId(b.id("sidebar.row"), "t2")));
    try f.click(b.id("side.running_only"));

    // Thread context menu extended actions (Generate Title, Open project settings, Copy branch, Copy worktree)
    const t1_row = try f.region(b.keyId(b.id("sidebar.row"), "t1"));
    try f.t.ctx.feed(.{ .context = .{ .x = t1_row.x + 20, .y = t1_row.y + 8 } });
    try f.t.frame();
    try f.click(b.w.childId(b.id("thread.menu"), 3)); // Generate Title
    try strings("t1", (f.hasAction(.generate_thread_title) orelse return error.MissingGenTitle).generate_thread_title);

    try f.t.ctx.feed(.{ .context = .{ .x = t1_row.x + 20, .y = t1_row.y + 8 } });
    try f.t.frame();
    try f.click(b.w.childId(b.id("thread.menu"), 5)); // Open project settings
    try strings("p1", (f.hasAction(.open_project_settings) orelse return error.MissingProjSettings).open_project_settings);

    try f.t.ctx.feed(.{ .context = .{ .x = t1_row.x + 20, .y = t1_row.y + 8 } });
    try f.t.frame();
    try f.click(b.w.childId(b.id("thread.menu"), 6)); // Copy branch
    try strings("feat/ui", (f.hasAction(.copy_text) orelse return error.MissingCopyBranch).copy_text);

    try f.t.ctx.feed(.{ .context = .{ .x = t1_row.x + 20, .y = t1_row.y + 8 } });
    try f.t.frame();
    try f.click(b.w.childId(b.id("thread.menu"), 7)); // Copy worktree
    try strings("/tmp/alpha-wt", (f.hasAction(.copy_text) orelse return error.MissingCopyWorktree).copy_text);

    // Archive confirmation popover
    f.state.side.confirm_archive_from_menu = true;
    try f.t.ctx.feed(.{ .context = .{ .x = t1_row.x + 20, .y = t1_row.y + 8 } });
    try f.t.frame();
    try f.click(b.w.childId(b.id("thread.menu"), 1));
    try expect(f.state.side.archive_confirm_open);
    try f.click(b.id("archive.confirm"));
    try strings("t1", (f.hasAction(.archive_thread) orelse return error.MissingArchiveConfirm).archive_thread.ThreadID);

    // Navigation history Back/Forward
    try f.store.select("p2", "t2");
    try f.t.frame();
    try expect(f.state.side.canGoBack());
    try f.click(b.id("side.nav.back"));
    try expect(f.hasAction(.nav_back) != null);
    try strings("t1", (f.hasAction(.select_thread) orelse return error.MissingBackSelect).select_thread.thread);
    try expect(f.state.side.canGoForward());
    try f.click(b.id("side.nav.forward"));
    try expect(f.hasAction(.nav_forward) != null);

    // Magnetic snap-to-rail when dragging below 148px + Rail flyout popover
    const grip = try f.region(b.id("side.resize"));
    try f.t.mouseDown(grip.x + 2, 250);
    try f.t.moveMouse(120, 250);
    try f.t.mouseUp(120, 250);
    try f.t.advance(1500);
    try eq(f.state.side.mode, .rail);
    const p1_rail = try f.region(b.keyId(b.id("side.project"), "p1"));
    try f.t.moveMouse(p1_rail.x + 12, p1_rail.y + 12);
    try f.t.frame();
    try expect(f.state.side.rail_flyout_project != null);
    _ = try f.region(b.id("side.rail.flyout"));
}

test "titlebar branch switcher, updater pill and subheader telemetry/worker/reconcile badges" {
    var f = try ParityFixture.init();
    defer f.deinit();
    const projs = [_]b.p.Project{.{ .ID = "p1", .Name = "Kephal", .Branch = "main" }};
    const ths = [_]b.p.Thread{.{ .ID = "t1", .ProjectID = "p1", .Title = "Worker job", .Role = "worker", .Runtime = "claude", .ContextWindow = 200_000 }};
    const runs = [_]b.p.Run{.{ .ID = "r1", .ThreadID = "t1", .State = "needs_reconcile" }};
    const timeline = [_]b.p.Entry{
        .{ .ID = "u1", .Seq = 1, .Kind = "usage", .Text = "{\"input_tokens\":40000,\"output_tokens\":2000,\"duration_ms\":40000}" },
    };
    f.state.branches = &.{
        .{ .name = "main", .current = true },
        .{ .name = "feat/parity", .current = false },
        .{ .name = "origin/release", .remote = true },
    };
    f.state.update_state = .{
        .check = .{ .update_available = true, .latest = .{ .version = "0.2.1" } },
        .job = .{ .status = "ready", .can_restart = true },
    };
    try f.applyData(.{ .Projects = &projs, .Threads = &ths, .Runs = &runs, .Timeline = &timeline }, "t1");
    try f.start();

    // Updater pill action
    try f.click(b.id("updater.pill"));
    try expect(f.hasAction(.open_updater) != null);

    // Branch switcher checkout & create branch
    try f.click(b.id("branch.picker"));
    try expect(f.state.chrome.branch_open);
    try expect(f.hasAction(.refresh_branches) == null);
    try f.click(b.w.childId(b.id("branch.opt"), 1));
    const co = f.hasAction(.checkout_branch) orelse return error.MissingCheckout;
    try strings("feat/parity", co.checkout_branch.branch);

    try f.click(b.id("branch.picker"));
    try f.click(b.id("branch.search"));
    try f.t.textInput("feat/new-branch");
    try f.t.frame();
    try f.click(b.id("branch.create"));
    const cr = f.hasAction(.create_branch) orelse return error.MissingCreateBranch;
    try strings("feat/new-branch", cr.create_branch.branch);
}

test "chat_navigator markers/fisheye/scrub and chat_annotations blockquote injection" {
    try expect(b.chat_navigator.fisheyeWidth(0, true) > b.chat_navigator.fisheyeWidth(30, true));
    try eq(@as(f32, 6), b.chat_navigator.fisheyeWidth(0, false));

    var ann = b.chat_annotations.AnnotationState{};
    defer ann.deinit(a);
    _ = try ann.add(a, "e1", 10, "line one\nline two", "check this", 10, 10);
    const single = try b.chat_annotations.formatForPrompt(a, ann.items.items, "please fix");
    defer a.free(single);
    try strings("> line one\n> line two\ncheck this\n\nplease fix", single);

    _ = try ann.add(a, "e2", 20, "second quote", "", 10, 10);
    const multi = try b.chat_annotations.formatForPrompt(a, ann.items.items, "go");
    defer a.free(multi);
    try strings("[1]\n> line one\n> line two\ncheck this\n\n[2]\n> second quote\n\ngo", multi);

    // End-to-end annotation strip + blockquote submission in composer
    var f = try ParityFixture.init();
    defer f.deinit();
    const projs = [_]b.p.Project{.{ .ID = "p1", .Name = "Kephal" }};
    const ths = [_]b.p.Thread{.{ .ID = "t1", .ProjectID = "p1", .Title = "Chat", .Runtime = "codex" }};
    const timeline = [_]b.p.Entry{
        .{ .ID = "e1", .Seq = 1, .RunID = "r1", .Kind = "user", .Text = "First prompt" },
        .{ .ID = "t1", .Seq = 2, .RunID = "r1", .Kind = "tool", .Title = "read", .Status = "completed", .Text = "{\"path\":\"a.zig\"}" },
        .{ .ID = "t2", .Seq = 3, .RunID = "r1", .Kind = "tool", .Title = "read", .Status = "completed", .Text = "{\"path\":\"b.zig\"}" },
        .{ .ID = "t3", .Seq = 4, .RunID = "r1", .Kind = "tool", .Title = "read", .Status = "completed", .Text = "{\"path\":\"c.zig\"}" },
        .{ .ID = "rs1", .Seq = 5, .RunID = "r1", .Kind = "reasoning", .Text = "Thinking through options" },
        .{ .ID = "e2", .Seq = 6, .RunID = "r1", .Kind = "assistant", .Text = "Detailed response body" },
        .{ .ID = "d1", .Seq = 7, .RunID = "r1", .Kind = "diagnostic", .Title = "error", .Text = "Transient error" },
        .{ .ID = "st1", .Seq = 8, .RunID = "r1", .Kind = "steer", .Text = "Focus on performance" },
        .{ .ID = "e3", .Seq = 9, .RunID = "r2", .Kind = "input", .Text = "Second prompt" },
    };
    try f.applyData(.{ .Projects = &projs, .Threads = &ths, .Timeline = &timeline }, "t1");
    try f.start();
    try eq(@as(usize, 3), f.state.timeline.navigator.markers.items.len);
    try strings("First prompt", f.state.timeline.navigator.markers.items[0].title);
    try strings("Focus on performance", f.state.timeline.navigator.markers.items[1].title);
    try strings("Second prompt", f.state.timeline.navigator.markers.items[2].title);
    _ = try f.region(b.id("chat.nav.rail"));

    const key = b.chat.entryKey("t1", timeline[5]);
    _ = try f.state.timeline.annotations.add(a, "e2", key, "Detailed response", "clarify", 12, 12);
    const extra = try f.state.timeline.annotations.add(a, "e2", key, "Another quote", "", 40, 12);
    try f.t.frame();
    const button = try f.region(b.id("ann.strip.count"));
    try eq(@as(f32, 28), button.h);
    try f.click(b.id("ann.strip.count"));
    try f.t.advance(260);
    const pop = try f.region(b.id("ann.quotes.pop"));
    try eq(@as(f32, 364), pop.w);
    const extra_key = b.keyId(b.id("ann.list.item"), std.mem.asBytes(&extra));
    try f.click(b.keyId(extra_key, "remove"));
    try eq(@as(usize, 1), f.state.timeline.annotations.items.items.len);
    try f.t.keyDown(.escape, .{});
    try f.t.frame();
    try f.t.advance(260);
    try f.click(b.id("composer.editor"));
    try f.t.textInput("Explain more");
    try f.t.keyDown(.enter, .{});
    try f.t.frame();
    const sent = f.hasAction(.send_message) orelse return error.MissingAnnotatedSend;
    try strings("> Detailed response\nclarify\n\nExplain more", sent.send_message.Text);
    try eq(@as(usize, 0), f.state.timeline.annotations.items.items.len);
}

test "composer chips, permission mode, service tier, orchestrator deck, queue vs steer, clipboard image and host command" {
    var f = try ParityFixture.init();
    defer f.deinit();
    const projs = [_]b.p.Project{.{ .ID = "p1", .Name = "Kephal" }};
    const ths = [_]b.p.Thread{.{ .ID = "t1", .ProjectID = "p1", .Title = "Compose", .Runtime = "agy", .Model = "agy-orchestrator" }};
    const runs = [_]b.p.Run{
        .{ .ID = "run-live", .ThreadID = "t1", .State = "running" },
        .{ .ID = "run-q1", .ThreadID = "t1", .State = "queued", .Input = "Queued follow up" },
    };
    f.state.runtimes = &.{
        .{
            .ID = "agy",
            .Name = "AGY",
            .Available = true,
            .Models = &.{.{
                .id = "agy-orchestrator",
                .name = "AGY Orchestrator",
                .service_tiers = &.{ .{ .tier = "standard", .name = "Standard" }, .{ .tier = "fast", .name = "Fast" } },
                .default_service_tier = "standard",
                .orchestrator = .{ .planners = &.{ "gemini-4-neon", "claude-opus-5-5" }, .executors = &.{"gemini-4-hydrogen"} },
            }},
            .Commands = &.{
                .{ .name = "clear-cache", .description = "Host clear", .hostAction = "host.clear_cache" },
                .{ .name = "deploy", .description = "Run deploy skill", .path = "/skills/deploy/SKILL.md" },
            },
        },
        .{
            .ID = "claude",
            .Name = "Claude Code",
            .Available = true,
            .Models = &.{.{ .id = "sonnet", .name = "Sonnet" }},
        },
    };
    try f.applyData(.{ .Projects = &projs, .Threads = &ths, .Runs = &runs }, "t1");
    try f.start();

    // Queued message inline timeline actions (Promote auto-steers on steerable live AGY run)
    const qk = b.keyId(b.id("queued.run"), "run-q1");
    try f.click(b.keyId(qk, "promote"));
    const promo = (f.hasAction(.promote_queued_run) orelse return error.MissingPromote).promote_queued_run;
    try strings("run-q1", promo.RunID);
    try strings("steer", promo.Mode);
    try strings("run-live", promo.ActiveRunID);

    // Permission mode selector (4 canonical MyGo modes: 0=approval-required, 1=auto-accept-edits, 2=auto, 3=full-access)
    try f.click(b.id("composer.perm"));
    try f.click(b.w.childId(b.id("composer.perm.menu"), 1)); // auto-accept-edits
    try strings("auto-accept-edits", (f.hasAction(.set_permission_mode) orelse return error.MissingPerm).set_permission_mode.mode);

    // Service tier selector
    try f.click(b.id("composer.tier"));
    try f.click(b.w.childId(b.id("composer.tier.menu"), 1)); // fast
    try strings("fast", (f.hasAction(.set_service_tier) orelse return error.MissingTier).set_service_tier.tier);

    // AGY Orchestrator deck popover
    try f.click(b.id("composer.orch"));
    try expect(f.state.compose.orch_open);
    try f.click(b.w.childId(b.id("orch.model"), 1)); // claude-opus-5-5
    const orch = f.hasAction(.set_orchestrator) orelse return error.MissingOrch;
    try strings("claude-opus-5-5", orch.set_orchestrator.config.planner_model);
    try f.t.keyDown(.escape, .{});
    try f.t.frame();

    // Structured @agent chip + click to configure effort + /skill chip + Queue (Enter) vs Steer (Alt+Enter)
    try f.click(b.id("composer.editor"));
    try f.t.textInput("@claude");
    try f.t.keyDown(.enter, .{});
    try f.t.frame();
    try eq(@as(usize, 1), f.state.compose.draft().delegations.items.len);
    try f.t.frame(); // render newly-added chip strip (requested via c.requestFrame())
    try f.click(b.w.childId(b.id("composer.chip.agent"), 0));
    try f.click(b.w.childId(b.id("chip.cfg.effort"), 3)); // high
    try strings("high", f.state.compose.draft().delegations.items[0].effort);
    try f.t.keyDown(.escape, .{});
    try f.t.frame();

    try f.click(b.id("composer.editor"));
    try f.t.textInput("/deploy");
    try f.t.keyDown(.enter, .{});
    try f.t.frame();
    try eq(@as(usize, 1), f.state.compose.draft().skills.items.len);

    // Plain Enter while running QUEUES via send_message with structured Delegations & Skills!
    try f.t.keyDown(.enter, .{});
    try f.t.frame();
    const queued_msg = (f.hasAction(.send_message) orelse return error.MissingQueueSend).send_message;
    try strings("claude", queued_msg.Delegations.?[0].agent);
    try strings("high", queued_msg.Delegations.?[0].effort);
    try strings("deploy", queued_msg.Skills.?[0].name);

    f.store.connected = true;
    try f.t.textInput("redirect now");
    try f.t.keyDown(.enter, .{ .alt = true });
    try f.t.frame();
    const steered = (f.hasAction(.steer_run) orelse return error.MissingSteer).steer_run;
    try strings("run-live", steered.RunID);
    try strings("redirect now", steered.Text);

    // Host slash command invokes host_command directly
    try f.t.textInput("/clear-cache");
    try f.t.keyDown(.enter, .{});
    try f.t.frame();
    try strings("host.clear_cache", (f.hasAction(.invoke_host_command) orelse return error.MissingHostCmd).invoke_host_command.action);

    // Clipboard image paste trigger
    f.state.compose.clipboard_has_image = true;
    try f.t.keyDown(.v, .{ .ctrl = true });
    try f.t.frame();
    try expect(f.hasAction(.paste_clipboard_image) != null);
}

test "ask_card acceptForSession, permissions card, async badge, expiry countdown and thinking_orb runtime harmonics" {
    const pal = b.ui.theme.palette(.spring_missive, true);
    const h_claude = b.thinking_orb.runtimeHarmonics("claude", pal);
    const h_codex = b.thinking_orb.runtimeHarmonics("codex", pal);
    const h_agy = b.thinking_orb.runtimeHarmonics("agy", pal);
    try expect(!std.mem.eql(f32, &h_claude.primary, &h_codex.primary));
    try expect(!std.mem.eql(f32, &h_codex.primary, &h_agy.primary));
    try eq(@as(u8, 3), h_agy.rings);

    try expect(b.ask_card.isPermissionApproval("item/permissions/requestApproval"));
    try expect(b.ask_card.isAsyncUserInput("request_user_input_async"));

    var f = try ParityFixture.init();
    defer f.deinit();
    f.state.now_unix = 1_750_000_000;
    const projs = [_]b.p.Project{.{ .ID = "p1", .Name = "Kephal" }};
    const ths = [_]b.p.Thread{.{ .ID = "t1", .ProjectID = "p1", .Title = "Approval", .Runtime = "claude" }};
    const approvals = [_]b.p.Approval{.{
        .ID = "perm1",
        .ThreadID = "t1",
        .Digest = "d1",
        .Method = "item/permissions/requestApproval",
        .State = "pending",
        .Summary = "{\"reason\":\"Allow network access\",\"permissions\":[\"network\",\"filesystem\"]}",
        .ExpiresAt = "2025-06-15T18:00:00Z",
    }};
    try f.applyData(.{ .Projects = &projs, .Threads = &ths, .Approvals = &approvals }, "t1");
    try f.start();
    const key = b.keyId(b.keyId(b.id("ask"), "perm1"), "d1");
    try f.click(b.keyId(key, "session"));
    const dec = (f.hasAction(.decide_approval) orelse return error.MissingAcceptSession).decide_approval;
    try strings("acceptForSession", dec.Decision);
}

test "markdown picture/details/local-web, hybrid mermaid streaming repair & sidecar request, and gallery lightbox" {
    // Markdown safe image URL + <picture> dark/light + <details> splitting
    try expect(b.markdown_view.isSafeImageUrl("assets/diagram.png"));
    try expect(!b.markdown_view.isSafeImageUrl("javascript:alert(1)"));
    try expect(!b.markdown_view.isSafeImageUrl("https://localhost/a.png"));
    try expect(b.markdown_view.isLocalWebPreviewPath("report.html"));

    const pic_src = "<picture><source media=\"(prefers-color-scheme: dark)\" srcset=\"dark.png\"><img src=\"light.png\" alt=\"Hero\"></picture>";
    const dark_md = try b.markdown_view.normalizePictureHtml(a, pic_src, true);
    defer a.free(dark_md);
    try strings("![Hero](dark.png)", dark_md);
    const light_md = try b.markdown_view.normalizePictureHtml(a, pic_src, false);
    defer a.free(light_md);
    try strings("![Hero](light.png)", light_md);

    const det_src = "Before\n<details open><summary>More info</summary>Hidden body</details>\nAfter";
    const segs = (try b.markdown_view.splitDetailsSegments(a, det_src)).?;
    defer a.free(segs);
    try eq(@as(usize, 3), segs.len);
    try expect(segs[1].is_details and segs[1].default_open);
    try strings("More info", segs[1].summary);
    try strings("Hidden body", segs[1].body);

    // Mermaid streaming progressive repair & diagram kind detection
    try eq(b.mermaid_view.DiagramKind.pie, b.mermaid_view.detectDiagramKind("pie title Pets\n  \"Dogs\" : 386"));
    const repaired = try b.mermaid_view.repairStreamingSource(a, "flowchart LR\n  A[Start] --> B[Running");
    defer a.free(repaired);
    try strings("flowchart LR\n  A[Start] --> B[Running]", repaired);
    // Unfinished empty bracket must NOT be repaired into an empty node
    const empty_br = try b.mermaid_view.repairStreamingSource(a, "flowchart LR\nA[");
    defer a.free(empty_br);
    try strings("flowchart LR\nA[", empty_br);

    // Gallery lightbox navigation + rotate + reset
    var lb = b.image_lightbox.LightboxState{};
    const gal = [_][]const u8{ "/tmp/one.png", "/tmp/two.png", "/tmp/three.png" };
    lb.openGallery(&gal, 0, "One");
    try expect(lb.open);
    try eq(@as(usize, 0), lb.gallery_index);
    lb.stepGallery(1);
    try eq(@as(usize, 1), lb.gallery_index);
    try strings("/tmp/two.png", lb.path_buf[0..lb.path_len]);
    lb.stepGallery(-2);
    try eq(@as(usize, 2), lb.gallery_index);
    lb.rotate90();
    try eq(@as(u2, 1), lb.rotation);
    lb.reset();
    try eq(@as(u2, 0), lb.rotation);

    // End-to-end hybrid Mermaid request + local .html preview link inside workbench
    var f = try ParityFixture.init();
    defer f.deinit();
    const projs = [_]b.p.Project{.{ .ID = "p1", .Name = "Kephal" }};
    const ths = [_]b.p.Thread{.{ .ID = "t1", .ProjectID = "p1", .Title = "Media", .Runtime = "codex" }};
    const entries = [_]b.p.Entry{
        .{ .ID = "m1", .Seq = 1, .Kind = "assistant", .Text = "See [Report](report.html)\n\n```mermaid\npie title Share\n  \"A\" : 60\n  \"B\" : 40\n```" },
    };
    try f.applyData(.{ .Projects = &projs, .Threads = &ths, .Timeline = &entries }, "t1");
    f.t.setView(ParityFixture.draw, &f);
    try f.t.frame();
    const req = f.hasAction(.request_mermaid_bitmap) orelse return error.MissingMermaidRequest;
    try expect(b.contains(req.request_mermaid_bitmap.source, "pie title Share"));
    // Second frame does NOT re-emit duplicate bitmap request
    try f.t.frame();
    try expect(f.hasAction(.request_mermaid_bitmap) == null);
}

test "subagent drawer, failed-turn recovery bar, archived banner, and welcome canvas" {
    // 1. Subagent drawer + failed-turn recovery + archived banner
    var f = try ParityFixture.init();
    defer f.deinit();
    const projs = [_]b.p.Project{.{ .ID = "p1", .Name = "Kephal" }};
    const ths = [_]b.p.Thread{.{ .ID = "t1", .ProjectID = "p1", .Title = "Archived Failed", .Runtime = "claude", .Archived = true }};
    const runs = [_]b.p.Run{.{ .ID = "r-fail", .ThreadID = "t1", .State = "failed", .Detail = "context deadline exceeded" }};
    const entries = [_]b.p.Entry{
        .{ .ID = "u1", .Seq = 1, .Kind = "user", .Text = "Run verification" },
        .{ .ID = "s1", .Seq = 2, .Kind = "subagent", .Title = "Verifier", .Text = "{\"runner\":\"codex\",\"status\":\"running\",\"role\":\"QA\"}" },
    };
    const tasks = [_]b.p.Task{.{ .ID = "tk1", .SourceThreadID = "t1", .Title = "Check regressions", .State = "running", .Detail = "Running suite" }};
    try f.applyData(.{ .Projects = &projs, .Threads = &ths, .Runs = &runs, .Timeline = &entries, .Tasks = &tasks }, "t1");
    try f.start();

    // Archived top banner -> Unarchive
    try f.click(b.id("chat.unarchive"));
    try strings("t1", (f.hasAction(.unarchive_thread) orelse return error.MissingUnarchive).unarchive_thread.ThreadID);

    // Failed-turn recovery bar -> Continue & Retry
    const rk = b.keyId(b.id("chat.recovery"), "r-fail");
    try f.click(b.keyId(rk, "continue"));
    try strings("t1", (f.hasAction(.continue_turn) orelse return error.MissingContinue).continue_turn.thread_id);
    try f.click(b.keyId(rk, "retry"));
    try strings("r-fail", (f.hasAction(.retry_turn) orelse return error.MissingRetry).retry_turn.run_id);

    // Subagent slide-over drawer opens from header badge and renders task/subagent items
    try f.click(b.id("header.subagents"));
    try expect(f.state.subagent_drawer.open);
    try f.t.advance(400);
    _ = try f.region(b.id("subagent.drawer.bg"));
    try f.click(b.id("subagent.drawer.close"));
    try expect(!f.state.subagent_drawer.open);

    // 2. Empty welcome canvas: Local vs Worktree toggle + Install Agent guidance card
    var w = try ParityFixture.init();
    defer w.deinit();
    w.state.runtimes = &.{
        .{ .ID = "codex", .Name = "Codex", .Available = false },
    };
    const empty_th = [_]b.p.Thread{.{ .ID = "t2", .ProjectID = "p1", .Title = "New", .Runtime = "codex" }};
    try w.store.select("p1", "t2");
    try w.applyData(.{ .Projects = &projs, .Threads = &empty_th }, "t2");
    try w.start();
    try w.store.select("p1", "");
    try w.applyData(.{ .Projects = &projs }, "");
    w.store.connected = true;
    try w.t.frame();
    try w.click(b.id("composer.worktree"));
    try w.click(b.w.childId(b.id("composer.worktree.menu"), 1));
    try strings("worktree", (w.hasAction(.set_workspace_mode) orelse return error.MissingWorkspaceMode).set_workspace_mode);
    try w.click(b.keyId(b.id("welcome.install"), "codex"));
    try strings("codex", (w.hasAction(.install_runtime) orelse return error.MissingInstallRuntime).install_runtime);
}

test "empty runtime catalog exposes provider actions and accepts a custom model" {
    var f = try ParityFixture.init();
    defer f.deinit();
    f.state.runtimes = &.{.{ .ID = "codex", .Available = true, .Account = .{ .logged_in = true, .auth_method = "api_key" }, .Models = &.{.{ .id = "stale" }} }};
    const project = b.p.Project{ .ID = "p1", .Name = "Example" };
    const thread = b.p.Thread{ .ID = "t1", .ProjectID = "p1", .Runtime = "codex" };
    try f.applyData(.{ .Projects = &.{project}, .Threads = &.{thread} }, "t1");
    try f.start();
    try f.click(b.id("model.open"));
    try f.t.advance(260);
    const pop = try f.region(b.id("model.pop"));
    try eq(@as(f32, 364), pop.w);
    try eq(@as(f32, 356), pop.h);
    try std.testing.expectError(error.MissingVisibleControl, f.region(@import("model_catalog.zig").Catalog.groupKey("codex", false)));
    try eq(@as(f32, 28), (try f.region(b.id("model.providers"))).h);
    try f.click(b.id("model.detect"));
    const detect = f.hasAction(.invoke_host_command) orelse return error.MissingDetect;
    try strings("refresh_runtimes", detect.invoke_host_command.action);
    try f.click(b.id("model.search"));
    try f.t.textInput("my-deployment");
    try f.t.frame();
    try f.click(b.id("model.custom"));
    const model = f.hasAction(.select_model) orelse return error.MissingCustomModel;
    try strings("my-deployment", model.select_model.model);
    try strings("codex", model.select_model.runtime);
}

test "changing the message size reflows a multiline draft and scrolls large text within a short pane" {
    var f = try ParityFixture.initSized(1024, 580);
    defer f.deinit();
    try f.applyData(.{
        .Projects = &.{.{ .ID = "p1", .Name = "Project" }},
        .Threads = &.{.{ .ID = "t1", .ProjectID = "p1", .Runtime = "codex" }},
    }, "t1");
    try f.start();
    const compose = &f.state.compose;
    const draft = &compose.draft().editor;
    const text = "one\n二\nthree\n四\nfive\n六\nseven";
    try draft.setText(text);
    f.state.chat_font_size = 8;
    try f.t.frame();
    const small = compose.editor_rect.h;
    f.state.chat_font_size = 48;
    try f.t.frame();
    try expect(compose.editor_rect.h > small);
    try expect(compose.editor_max_lines < 7);
    try expect(compose.dock_rect.h < f.state.content_rect.h * 0.6);
    try f.click(b.id("composer.editor"));
    draft.moveDocEnd(false);
    try f.t.textInput("!");
    try f.t.frame();
    try expect(draft.scroll_y > 0);
    f.state.chat_font_size = 8;
    try f.t.frame();
    try eq(small, compose.editor_rect.h);
    try eq(@as(f32, 0), draft.scroll_y);
    try strings(text ++ "!", draft.text());
}

test "narrow composer exposes a 30px Steer pill for the current draft" {
    var f = try ParityFixture.initSized(544, 900);
    defer f.deinit();
    const project = b.p.Project{ .ID = "p1", .Name = "Kephal" };
    const thread = b.p.Thread{ .ID = "t1", .ProjectID = "p1", .Runtime = "codex" };
    const run = b.p.Run{ .ID = "r1", .ThreadID = "t1", .State = "running", .Kind = "agent" };
    try f.applyData(.{ .Projects = &.{project}, .Threads = &.{thread}, .Runs = &.{run} }, "t1");
    f.store.connected = true;
    try f.start();
    try f.click(b.id("composer.editor"));
    try f.t.textInput("redirect");
    try f.t.frame();
    const pill = try f.region(b.id("composer.steer"));
    try expect(f.state.compose.dock_rect.w < 560);
    try eq(@as(f32, 30), pill.h);
    try f.click(b.id("composer.steer"));
    const msg = (f.hasAction(.steer_run) orelse return error.MissingSteer).steer_run;
    try strings("r1", msg.RunID);
    try strings("redirect", msg.Text);
}

test "inline queued timeline supports collapse/expand, steer promotion, and inline editing with images" {
    var f = try ParityFixture.init();
    defer f.deinit();
    const projs = [_]b.p.Project{.{ .ID = "p1", .Name = "Kephal" }};
    const ths = [_]b.p.Thread{.{ .ID = "t1", .ProjectID = "p1", .Title = "Queue", .Runtime = "pi", .Model = "gpt-5.4" }};
    const init_atts = [_]b.p.Attachment{.{ .id = "a1", .name = "before.png", .path = "/tmp/before.png", .mimeType = "image/png", .sizeBytes = 64 }};
    // Daemon snapshot `Runs` is ordered `ordinal DESC` (newest first); inline queue renders FIFO (`ordinal ASC`).
    const runs = [_]b.p.Run{
        .{ .ID = "run-q2", .ThreadID = "t1", .State = "queued", .Kind = "agent", .Input = "Second queued", .CreatedAt = "2026-12-10T22:35:20Z" },
        .{ .ID = "run-q1", .ThreadID = "t1", .State = "queued", .Kind = "agent", .Input = "First queued", .CreatedAt = "2026-12-10T22:35:00Z", .Attachments = &init_atts },
        .{ .ID = "run-live", .ThreadID = "t1", .State = "running", .Kind = "agent" },
    };
    try f.applyData(.{ .Projects = &projs, .Threads = &ths, .Runs = &runs }, "t1");
    f.store.connected = true;
    try f.start();

    // 1. Both queued runs live inline in FIFO order (run-q1 above run-q2) and support collapse/expand.
    const q1 = b.keyId(b.id("queued.run"), "run-q1");
    const q2 = b.keyId(b.id("queued.run"), "run-q2");
    const q1_r = try f.region(b.keyId(q1, "promote"));
    const q2_r = try f.region(b.keyId(q2, "promote"));
    try expect(q1_r.y < q2_r.y);
    try f.click(b.id("queue.collapse"));
    try expect(f.state.timeline.queue_collapsed);
    try f.t.frame();
    _ = try f.region(b.id("queue.collapsed.summary"));
    try f.click(b.id("queue.collapsed.summary"));
    try expect(!f.state.timeline.queue_collapsed);
    try f.t.frame();

    // 2. Promote on Pi with image attachment promotes as real-time steer!
    try f.click(b.keyId(q1, "promote"));
    const promo = (f.hasAction(.promote_queued_run) orelse return error.MissingPromote).promote_queued_run;
    try strings("run-q1", promo.RunID);
    try strings("steer", promo.Mode);
    try strings("run-live", promo.ActiveRunID);

    // 3. Inline edit card: animated enter, auto-focuses editor, Esc cancels edit with animated exit without cancelling active run.
    f.t.ctx.scheduler.reduce_motion = false;
    try f.click(b.keyId(q1, "edit"));
    try expect(f.state.timeline.queue_edit.isEditing("run-q1"));
    try eq(@as(usize, 1), f.state.timeline.queue_edit.files.items.len);
    try f.t.frame();
    try expect(f.state.timeline.queue_edit.enter_tween.active);
    try f.t.advance(120);
    try expect(f.state.timeline.queue_edit.enter_tween.value > 0.1 and f.state.timeline.queue_edit.enter_tween.value < 1.0);
    try f.t.advance(160);
    try expect(!f.state.timeline.queue_edit.enter_tween.active);
    try eq(@as(?u64, b.id("queued.edit.editor")), f.t.ctx.layout.focused);
    try f.t.keyDown(.escape, .{});
    try f.t.frame();
    try expect(!f.state.timeline.queue_edit.isActive());
    try expect(f.state.timeline.queue_edit.isExiting("run-q1"));
    try expect(f.hasAction(.cancel_run) == null);
    try f.t.frame();
    try f.t.advance(100);
    try expect(f.state.timeline.queue_edit.exit_tween.active);
    try f.t.advance(140);
    try expect(!f.state.timeline.queue_edit.isExiting("run-q1"));

    // 4. Re-open inline edit: no visible "Add image" button, while clipboard image paste and image-only save still work!
    f.t.ctx.scheduler.reduce_motion = true;
    try f.click(b.keyId(q1, "edit"));
    try expect(f.state.timeline.queue_edit.isEditing("run-q1"));
    try f.t.frame();
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.keyId(q1, "edit.attach")));

    f.state.compose.clipboard_has_image = true;
    _ = f.t.ctx.layout.setFocus(b.id("queued.edit.editor"));
    try f.t.keyDown(.v, .{ .ctrl = true });
    try f.t.frame();
    try expect(f.hasAction(.paste_clipboard_image) != null);

    try f.state.timeline.queue_edit.addAttachment(.{ .id = "a2", .name = "added.png", .path = "/tmp/added.png", .mimeType = "image/png", .sizeBytes = 128 });
    try f.state.timeline.queue_edit.editor.setText("");
    try f.t.frame();
    try f.click(b.keyId(q1, "edit.save"));
    const edited = (f.hasAction(.edit_queued_run) orelse return error.MissingEditQueued).edit_queued_run;
    try strings("run-q1", edited.run_id);
    try strings("", edited.text);
    const out_atts = edited.attachments orelse return error.MissingEditedAttachments;
    try eq(@as(usize, 2), out_atts.len);
    try strings("/tmp/before.png", out_atts[0].path);
    try strings("/tmp/added.png", out_atts[1].path);
    try expect(!f.state.timeline.queue_edit.isActive());

    // 5. Drag-and-drop arbitrary priority reorder across 3 queued runs!
    const runs3 = [_]b.p.Run{
        .{ .ID = "run-q3", .ThreadID = "t1", .State = "queued", .Input = "Third queued", .CreatedAt = "2026-12-10T10:03:00Z" },
        .{ .ID = "run-q2", .ThreadID = "t1", .State = "queued", .Input = "Second queued", .CreatedAt = "2026-12-10T10:02:00Z" },
        .{ .ID = "run-q1", .ThreadID = "t1", .State = "queued", .Input = "First queued", .CreatedAt = "2026-12-10T10:01:00Z" },
        .{ .ID = "run-live", .ThreadID = "t1", .State = "running", .Input = "Active task" },
    };
    const projs3 = [_]b.p.Project{.{ .ID = "p1", .Name = "Kephal" }};
    const ths3 = [_]b.p.Thread{.{ .ID = "t1", .ProjectID = "p1", .Title = "Queue", .Runtime = "pi" }};
    try f.applyData(.{ .Projects = &projs3, .Threads = &ths3, .Runs = &runs3 }, "t1");
    try f.t.frame();
    try f.t.frame();

    const q3 = b.keyId(b.id("queued.run"), "run-q3");
    const drag1 = try f.region(b.keyId(q1, "drag"));
    const drag3 = try f.region(b.keyId(q3, "drag"));
    try expect(drag3.y > drag1.y);

    // Drag run-q3 above run-q1 -> emits reorder_queued_runs ["run-q3", "run-q1", "run-q2"]!
    try f.t.mouseDown(drag3.x + drag3.w / 2, drag3.y + drag3.h / 2);
    try f.t.frame();
    try f.t.moveMouse(drag3.x + drag3.w / 2, drag1.y + 2);
    try f.t.frame();
    try expect(f.state.timeline.queue_drag.active);
    try eq(@as(usize, 0), f.state.timeline.queue_drag.target_idx);
    try f.t.mouseUp(drag3.x + drag3.w / 2, drag1.y + 2);
    try f.t.frame();
    const reordered = (f.hasAction(.reorder_queued_runs) orelse return error.MissingReorder).reorder_queued_runs;
    try strings("t1", reordered.ThreadID);
    try eq(@as(usize, 3), reordered.RunIDs.len);
    try strings("run-q3", reordered.RunIDs[0]);
    try strings("run-q1", reordered.RunIDs[1]);
    try strings("run-q2", reordered.RunIDs[2]);
}

test "slash menu asks the host for the runtime.commands catalog and uses it once loaded (Go commandsFor)" {
    var f = try ParityFixture.init();
    defer f.deinit();
    const projs = [_]b.p.Project{.{ .ID = "p1", .Name = "Kephal" }};
    const ths = [_]b.p.Thread{.{ .ID = "t1", .ProjectID = "p1", .Title = "Compose", .Runtime = "agy", .Model = "agy-orchestrator" }};
    f.state.runtimes = &.{.{
        .ID = "agy",
        .Name = "AGY",
        .Available = true,
        .Models = &.{.{ .id = "agy-orchestrator", .name = "AGY Orchestrator" }},
        .Commands = &.{.{ .name = "deploy", .description = "Probed deploy", .path = "/skills/deploy/SKILL.md" }},
    }};
    try f.applyData(.{ .Projects = &projs, .Threads = &ths }, "t1");
    try f.start();
    try f.click(b.id("composer.editor"));
    try f.t.textInput("/");
    try f.t.frame();
    try strings("agy", (f.hasAction(.load_runtime_commands) orelse return error.MissingCatalogLoad).load_runtime_commands);
    // The host stores the catalog: plugin and project skills replace the probe list.
    f.state.runtime_commands = &.{.{ .name = "$ship", .description = "Ship it", .kind = "skill", .scope = "plugin", .path = "/plugins/ship/SKILL.md" }};
    f.state.runtime_commands_runtime = "agy";
    try f.t.textInput("ship");
    try f.t.frame();
    try f.t.keyDown(.enter, .{});
    try f.t.frame();
    const skills = f.state.compose.draft().skills.items;
    try eq(@as(usize, 1), skills.len);
    try strings("ship", skills[0].name);
    try strings("/plugins/ship/SKILL.md", skills[0].path);
}

test "pasting copied files via keyboard and context menu attaches files instead of pasting bare filename text" {
    var f = try ParityFixture.init();
    defer f.deinit();
    const projs = [_]b.p.Project{.{ .ID = "p1", .Name = "Kephal" }};
    const ths = [_]b.p.Thread{.{ .ID = "t1", .ProjectID = "p1", .Title = "Files", .Runtime = "codex" }};
    const runs = [_]b.p.Run{
        .{ .ID = "run-live", .ThreadID = "t1", .State = "running", .Input = "working" },
        .{ .ID = "run-q1", .ThreadID = "t1", .State = "queued", .Input = "queued" },
    };
    try f.applyData(.{ .Projects = &projs, .Threads = &ths, .Runs = &runs }, "t1");
    try f.start();

    // 1. Composer Cmd/Ctrl+V: Finder puts bare filename text + file URL (+ optional icon image).
    // File paste must win over both text paste and image paste, leaving composer text empty.
    try f.t.clipboard.appendSlice(a, "report.pdf");
    try f.click(b.id("composer.editor"));
    f.state.compose.clipboard_has_files = true;
    f.state.compose.clipboard_has_image = true;
    try f.t.keyDown(.v, .{ .ctrl = true });
    try f.t.frame();
    const first = (f.hasAction(.paste_clipboard_files) orelse return error.MissingFilePaste).paste_clipboard_files;
    try eq(b.PasteTarget.composer, first);
    try expect(f.hasAction(.paste_clipboard_image) == null);
    try strings("", f.state.compose.draft().editor.text());
    f.state.compose.clipboard_has_image = false;

    // 2. Composer right-click -> Paste context menu also attaches copied files without pasting bare filename text.
    const ed_rect = try f.region(b.id("composer.editor"));
    try f.t.ctx.feed(.{ .context = .{ .x = ed_rect.x + 16, .y = ed_rect.y + 12 } });
    try f.t.frame();
    f.state.compose.clipboard_has_files = true;
    const composer_menu = b.w.childId(b.id("composer.editor"), 0xCE71);
    try f.click(b.w.childId(composer_menu, 3)); // Undo(0), Cut(1), Copy(2), Paste(3)
    const menu_paste = (f.hasAction(.paste_clipboard_files) orelse return error.MissingMenuFilePaste).paste_clipboard_files;
    try eq(b.PasteTarget.composer, menu_paste);
    try strings("", f.state.compose.draft().editor.text());

    // 3. Plain text paste still works once no copied files/image are present.
    try f.t.keyDown(.v, .{ .ctrl = true });
    try f.t.frame();
    try expect(f.hasAction(.paste_clipboard_files) == null);
    try strings("report.pdf", f.state.compose.draft().editor.text());

    // 4. Inline queue editor Cmd/Ctrl+V and right-click -> Paste route file paste to queue_edit.
    const q1 = b.keyId(b.id("queued.run"), "run-q1");
    try f.click(b.keyId(q1, "edit"));
    try f.t.frame();
    try eq(@as(?u64, b.id("queued.edit.editor")), f.t.ctx.layout.focused);
    f.state.compose.clipboard_has_files = true;
    try f.t.keyDown(.v, .{ .ctrl = true });
    try f.t.frame();
    const q_key_paste = (f.hasAction(.paste_clipboard_files) orelse return error.MissingQueueFilePaste).paste_clipboard_files;
    try eq(b.PasteTarget.queue_edit, q_key_paste);
    try strings("queued", f.state.timeline.queue_edit.editor.text());

    const q_rect = try f.region(b.id("queued.edit.editor"));
    try f.t.ctx.feed(.{ .context = .{ .x = q_rect.x + 16, .y = q_rect.y + 12 } });
    try f.t.frame();
    f.state.compose.clipboard_has_files = true;
    const q_menu = b.w.childId(b.id("queued.edit.editor"), 0xCE71);
    try f.click(b.w.childId(q_menu, 3));
    const q_menu_paste = (f.hasAction(.paste_clipboard_files) orelse return error.MissingQueueMenuFilePaste).paste_clipboard_files;
    try eq(b.PasteTarget.queue_edit, q_menu_paste);
    try strings("queued", f.state.timeline.queue_edit.editor.text());
}
