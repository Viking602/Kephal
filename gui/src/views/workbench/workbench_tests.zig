const std = @import("std");
const b = @import("mod.zig");
const Tester = b.ui.tester.Tester;
const a = std.testing.allocator;
const expect = std.testing.expect;
const eq = std.testing.expectEqual;
const strings = std.testing.expectEqualStrings;
const rect = b.rect;
const projects = [_]b.p.Project{.{ .ID = "p", .Name = "Kephal", .Branch = "main", .Pinned = true, .Icon = .{ .text = "✦" } }};
const threads = [_]b.p.Thread{.{ .ID = "t", .ProjectID = "p", .Title = "Workbench rendering", .Runtime = "codex", .Model = "core-model" }};
const runs = [_]b.p.Run{.{ .ID = "run", .ThreadID = "t", .State = "running" }};
const markdown = "## Frame pacing\nRender **visible rows** with *emphasis*, `inline code` and [docs](https://example.org).\n\n> [!TIP]\n> Keep the editor focused.\n\n```zig\nconst ticks: u32 = 42;\n```";
const view_rows = [_]b.p.Entry{
    .{ .ID = "q", .Seq = 1, .Kind = "user", .Text = "How does streaming work?" },
    .{ .ID = "md", .Seq = 2, .Kind = "assistant", .Title = "Codex", .Text = markdown },
    .{ .ID = "tool", .Seq = 3, .Kind = "tool", .Title = "Run renderer tests", .RunID = "run", .Status = "inProgress", .Text = "zig build test", .OutputHead = "33 assertions passed" },
    .{ .ID = "agent", .Seq = 4, .Kind = "tool", .Title = "collab:spawnAgent", .Status = "completed", .Text = "Measured scene coverage" },
};
test "live Git HEAD alone drives the branch chip, selection, copy and checkout" {
    var f = try Fixture.init();
    defer f.deinit();
    var saved = threads;
    saved[0].Branch = "main";
    try f.applyData(.{ .Projects = &projects, .Threads = &saved });
    const branches = [_]b.p.GitBranchInfo{
        .{ .name = "feat/zui-gui", .current = true, .worktree = "D:/code/Akivili" },
        .{ .name = "main" },
    };
    f.state.branches = &branches;
    f.state.branch_head = b.p.GitHead.resolve("feat/zui-gui", false, "177b64e", &branches);
    try f.start();
    const picker = try f.region(b.id("branch.picker"));
    const header = b.keyId(b.id("side.project"), "p");
    try expectFontLabel(&f, picker, "feat/zui-gui", 11.5, b.weight(560), true);
    try expectFontLabel(&f, try f.region(header), "feat/zui-gui", 11, .regular, true);
    try f.click(header);
    try f.t.advance(210);
    try eq(picker, try f.region(b.id("branch.picker")));
    try expectFontLabel(&f, try f.region(header), "feat/zui-gui", 11, .regular, true);
    try f.click(b.id("branch.picker"));
    try eq(@as(usize, 0), f.actions.len);
    try f.t.advance(210);
    try expectFontLabel(&f, try f.region(b.w.childId(b.id("branch.opt"), 0)), "feat/zui-gui", 12, b.weight(620), true);
    try expectFontLabel(&f, try f.region(b.w.childId(b.id("branch.opt"), 1)), "main", 12, b.weight(500), true);
    try f.click(b.id("branch.refresh"));
    try expect((try f.one()) == .refresh_branches);
    f.state.branches_loading = true;
    try f.t.frame();
    try eq(picker, try f.region(b.id("branch.picker")));
    try expectFontLabel(&f, picker, "feat/zui-gui", 11.5, b.weight(560), true);
    f.state.branches_loading = false;
    try f.click(b.id("branch.copy"));
    try strings("feat/zui-gui", (try f.one()).copy_text);
    try f.click(b.w.childId(b.id("branch.opt"), 1));
    try strings("main", (try f.one()).checkout_branch.branch);
}

test "opening the branch menu during the initial query never duplicates it" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.apply(&.{}, false, &.{});
    f.state.branches_loading = true;
    try f.start();
    try f.click(b.id("branch.picker"));
    try expect(f.state.chrome.branch_open and f.actions.len == 0);
}

test "branch resolution distinguishes detached, remote, unborn and conflicting refs" {
    const GitHead = b.p.GitHead;
    const refs = [_]b.p.GitBranchInfo{
        .{ .name = "main", .current = true, .remote = true },
        .{ .name = "feat/zui-gui", .current = true },
        .{ .name = "main" },
    };
    const head = GitHead.resolve("main", false, "", &refs);
    try expect(!head.isCurrent(refs[0]) and !head.isCurrent(refs[1]) and head.isCurrent(refs[2]));
    try strings("feat/zui-gui", GitHead.resolve("", false, "", &refs).name);
    try strings("initial", GitHead.resolve("initial", false, "", &.{}).name);
    try strings("", GitHead.resolve("", false, "", &.{}).name);
    const detached = GitHead.resolve("HEAD", true, "abc123456789", &refs);
    try strings("abc1234", detached.name);
    try expect(!detached.isCurrent(.{ .name = "abc1234", .current = true }));
}

test "inline and drawer subagents render the same conversation with independent controls" {
    var f = try Fixture.init();
    defer f.deinit();
    f.t.ctx.scheduler.reduce_motion = true;
    f.state.auto_fold = true;
    f.state.language = .zh_CN;
    f.t.ctx.palette = b.ui.theme.palette(.spring_missive, false);
    const payload =
        \\{"title":"检查渲染逻辑","executorAgent":"codex","model":"gpt-6.2-astra","prompt":"检查子智能体与主会话是否使用了相同的消息样式。","_steps":[
        \\{"id":"think","type":"thinking","text":"**检查布局** 和间距","status":"completed"},
        \\{"id":"read","tool":"Read","arguments":{"file_path":"gui/chat.zig"},"output":"read output","status":"completed"},
        \\{"id":"edit","tool":"Edit","target":"chat.zig","status":"completed"}],
        \\"output":"完成了 **界面检查**，结果如下。\n\n- 状态和正文对齐\n- 支持 \u0060Markdown\u0060"}
    ;
    const rows = [_]b.p.Entry{.{ .ID = "child", .Seq = 1, .Kind = "tool", .Title = "Agent", .Text = payload, .Status = "completed" }};
    try f.apply(&rows, false, &.{});
    try f.start();
    const group = b.chat.entryKey("t", rows[0]);
    const tile = b.w.childId(group, b.id("trace.step"));
    const inline_id = b.keyId(tile, "agent");
    const work = b.keyId(inline_id, "work");
    try f.click(group);
    const pos = try f.region(tile);
    try f.click(tile);
    const header = try f.region(work);
    try expect(header.y >= pos.bottom());
    try expectLabel(&f, pos, "检查渲染逻辑", 12.5, .semibold);
    const copy = b.w.childId(b.keyId(inline_id, "reply"), b.id("message.copy"));
    const folded = try f.region(copy);
    try f.click(work);
    try expect((try f.region(copy)).y > folded.y);
    try f.click(b.keyId(work, "read"));
    try expectFontLabel(&f, f.state.content_rect, "read output", 12.5, .regular, true);
    try f.click(b.id("header.subagents"));
    try f.t.advance(320);
    const drawer = b.w.childId(b.id("subagent.drawer.item"), group);
    try f.click(drawer);
    const other = b.keyId(drawer, "work");
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.keyId(other, "read")));
    try f.click(other);
    try f.click(b.keyId(other, "think"));
    try expect(f.state.timeline.step_choice.get(b.keyId(other, "think")).?);
    try expect(!f.state.timeline.step_choice.contains(b.keyId(work, "think")));
    try expect(!f.state.timeline.inspected.contains(b.keyId(other, "read")));
    try expect(f.state.timeline.inspected.contains(b.keyId(work, "read")));
    try f.click(b.w.childId(b.keyId(drawer, "reply"), b.id("message.copy")));
    try strings("完成了 **界面检查**，结果如下。\n\n- 状态和正文对齐\n- 支持 `Markdown`", (try f.one()).copy_text);
}

test "worker drawer scopes history to the delegated run and opens its actual conversation" {
    var f = try Fixture.init();
    defer f.deinit();
    f.t.ctx.scheduler.reduce_motion = true;
    f.state.auto_fold = true;
    const history = [_]b.p.Entry{
        .{ .ID = "q", .Kind = "user", .RunID = "worker-1", .Text = "Review the implementation" },
        .{ .ID = "read", .Kind = "tool", .RunID = "worker-1", .Title = "Read", .Text = "src/main.zig", .Status = "completed" },
        .{ .ID = "a", .Kind = "assistant", .RunID = "worker-1", .Text = "Final **result**." },
        .{ .ID = "b", .Kind = "assistant", .RunID = "worker-2", .Text = "Other branch." },
    };
    const worker = b.p.Thread{ .ID = "child", .ProjectID = "p", .Runtime = "pi" };
    const task = b.p.Task{ .ID = "task", .SourceThreadID = "t", .WorkerThreadID = "child", .WorkerRunID = "worker-1", .State = "completed" };
    var snap = b.p.Snapshot{ .Projects = &projects, .Threads = &.{ threads[0], worker }, .Tasks = &.{task}, .ExtraTimelines = .{} };
    defer snap.ExtraTimelines.?.map.deinit(a);
    try snap.ExtraTimelines.?.map.put(a, "child", .{ .Entries = &history });
    try f.applyData(snap);
    try f.start();
    try f.click(b.id("header.subagents"));
    try f.t.advance(350);
    const key = b.keyId(b.keyId(b.id("subagent.worker"), "t"), "task");
    try f.click(key);
    try f.click(b.w.childId(b.keyId(key, "reply"), b.id("message.copy")));
    try strings("Final **result**.", (try f.one()).copy_text);
    try f.click(b.keyId(key, "open_thread"));
    const nav = (try f.one()).select_thread;
    try strings("child", nav.thread);
    try strings("p", nav.project);
}

test "concurrent child stays live through parent prose and settles on the matching wait result" {
    var f = try Fixture.init();
    defer f.deinit();
    f.t.ctx.scheduler.reduce_motion = true;
    f.state.language = .zh_CN;
    f.store.connected = true;
    const rows = [_]b.p.Entry{
        .{ .Seq = 1, .Kind = "input", .RunID = "run", .Text = "Review the code" },
        .{ .Seq = 2, .Kind = "tool", .RunID = "run", .Title = "collab:spawnAgent", .Status = "completed", .Text =
        \\{"prompt":"Review","receiverThreadIds":["a"],"agentsStates":{"a":{"status":"running"}}}
        },
        .{ .Seq = 3, .Kind = "assistant", .RunID = "run", .Text = "Continuing the main task." },
        .{ .Seq = 4, .Kind = "tool", .RunID = "run", .Title = "collab:wait", .Status = "completed", .Text =
        \\{"agentsStates":{"a":{"status":"completed","message":"Finished."}}}
        },
    };
    try f.apply(rows[0..3], true, &.{});
    const id = b.chat.entryKey("t", rows[1]);
    const tile = b.w.childId(id, b.id("trace.step"));
    try f.start();
    try f.state.timeline.step_choice.put(a, id, true);
    try f.t.frame();
    try expectLabel(&f, try f.region(tile), "运行中", 12, .regular);
    try f.click(tile);
    try f.apply(&rows, true, &.{});
    try f.t.frame();
    try eq(@as(usize, 1), f.store.timeline_agent_count);
    try expectLabel(&f, try f.region(tile), "已完成", 12, .regular);
    try f.click(b.w.childId(b.keyId(b.keyId(tile, "agent"), "reply"), b.id("message.copy")));
    try strings("Finished.", (try f.one()).copy_text);
}

const Fixture = struct {
    state: b.WorkbenchState,
    store: b.Store,
    t: *Tester,
    actions: []const b.WorkbenchAction = &.{},
    modal: bool = false,
    fn init() !Fixture {
        const t = try Tester.init(a, 1440, 900, true);
        errdefer t.deinit();
        var store = try b.Store.init(a, "gui:2:3");
        errdefer store.deinit();
        try store.select("p", "t");
        return .{ .state = try b.WorkbenchState.init(a), .store = store, .t = t };
    }
    fn deinit(f: *Fixture) void {
        f.state.deinit();
        f.store.deinit();
        f.t.deinit();
    }
    fn apply(f: *Fixture, rows: []const b.p.Entry, active: bool, approvals: []const b.p.Approval) !void {
        const snap = b.p.Snapshot{ .Projects = &projects, .Threads = &threads, .Timeline = rows, .CutoffSeq = @intCast(rows.len), .Runs = if (active) &runs else &.{}, .Approvals = approvals };
        try f.applyData(snap);
    }
    fn applyData(f: *Fixture, snap: b.p.Snapshot) !void {
        const json = try std.json.Stringify.valueAlloc(a, snap, .{});
        defer a.free(json);
        try f.store.applySnapshot(try b.p.parse(b.p.Snapshot, a, json), "t");
    }
    fn draw(c: *b.C, r: b.R) !void {
        const f: *Fixture = @ptrCast(@alignCast(c.user_data.?));
        f.actions = b.paint(c, &f.state, &f.store, r);
        if (f.state.last_error) |err| return err;
        if (f.modal) _ = try b.w.glassModal(c, r, rect(460, 230, 520, 340), .{ .id = b.id("test.settings"), .open = &f.modal });
    }
    fn start(f: *Fixture) !void {
        f.t.setView(draw, f);
        try f.t.frame();
        try f.t.frame();
    }
    fn region(f: *Fixture, id: u64) !b.R {
        for (f.t.ctx.layout.regions.items) |h| if (h.id == id) {
            const visible = h.rect.intersect(h.clip);
            if (!visible.isEmpty()) return visible;
        };
        return error.MissingVisibleControl;
    }
    fn click(f: *Fixture, id: u64) !void {
        const r = try f.region(id);
        const x = r.x + r.w / 2;
        const y = r.y + r.h / 2;
        try eq(id, f.t.hitIdAt(x, y) orelse return error.NoHit);
        try f.t.click(x, y);
        try f.t.frame();
    }
    fn escape(f: *Fixture) !void {
        try f.t.keyDown(.escape, .{});
        try f.t.frame();
    }
    fn one(f: *Fixture) !b.WorkbenchAction {
        try eq(@as(usize, 1), f.actions.len);
        return f.actions[0];
    }
};
fn signature(t: *Tester, src: []const u8, r: b.R) !u64 {
    const left: usize = @intFromFloat(r.x);
    const right: usize = @intFromFloat(r.right());
    const top: usize = @intFromFloat(r.y);
    const bottom: usize = @intFromFloat(r.bottom());
    const base = src[(top * t.width + left) * 4 ..][0..4];
    var changed: usize = 0;
    var hash = std.hash.Wyhash.init(0);
    for (top..bottom) |y| {
        const row = src[(y * t.width + left) * 4 .. (y * t.width + right) * 4];
        hash.update(row);
        for (0..right - left) |i| if (!std.mem.eql(u8, base, row[4 * i ..][0..4])) {
            changed += 1;
        };
    }
    try expect(changed >= 16);
    return hash.final();
}
// Assert the complete ordered glyph run reached the draw list inside the control.
fn expectLabel(f: *Fixture, r: b.R, label: []const u8, px: f32, weight: b.w.FontWeight) !void {
    return expectFontLabel(f, r, label, px, weight, false);
}
fn expectFontLabel(f: *Fixture, r: b.R, label: []const u8, px: f32, weight: b.w.FontWeight, mono: bool) !void {
    return expectShapedLabel(f, r, label, .{ .px = px, .weight = weight, .mono = mono });
}
fn expectShapedLabel(f: *Fixture, r: b.R, label: []const u8, spec: b.ui.text.FontSpec) !void {
    const c = f.t.ctx;
    var scaled = spec;
    scaled.px *= c.scale;
    var line = try c.text.shapeSingleLine(label, scaled);
    defer line.deinit();
    var reference = b.ui.scene.Scene.init(c.temp(), f.t.width, f.t.height, c.palette.canvas);
    defer reference.deinit();
    try line.emit(&reference, 0, 0, c.palette.text);
    var cursor: usize = 0;
    for (reference.items.items) |glyph| {
        while (cursor < c.scene.items.items.len) {
            const it = c.scene.items.items[cursor].i;
            cursor += 1;
            if (std.meta.eql(it.uv, glyph.i.uv) and r.contains(.{ .x = (it.rect[0] + it.rect[2] / 2) / c.scale, .y = (it.rect[1] + it.rect[3] / 2) / c.scale })) break;
        } else return error.MissingRenderedGlyph;
    }
}

fn hasGlass(f: *Fixture, r: b.R) bool {
    const c = f.t.ctx;
    for (c.scene.items.items) |item| if (item.effect == 1 and item.blur > 0 and std.meta.eql(item.i.rect, c.pixels(r))) return true;
    return false;
}

fn rowRect(f: *Fixture, index: usize) b.R {
    const list = &f.state.timeline.list;
    const pane = f.state.content_rect;
    const width = b.columnWidth(pane);
    return rect(pane.x + (pane.w - width) / 2, (f.region(b.id("chat.list")) catch pane).y + @as(f32, @floatCast(list.rowOffset(index) - list.scroll_y)) + 6, width, @floatCast(list.rowHeight(index) - 6));
}
test "1440x900 ambient backdrop, sculpted islands, active pills, floating composer and conversation across themes" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.apply(&view_rows, true, &.{});
    try f.start();
    var previous: [6][10]u64 = undefined;
    var total_blur_passes: u64 = 0;
    f.store.connected = true;
    for ([_]b.ui.theme.Preset{ .spring_missive, .nebula, .graphite, .spring_missive, .nebula, .graphite }, 0..) |preset, i| {
        const dark = i < 3;
        f.t.ctx.palette = b.ui.theme.palette(preset, dark);
        try f.t.advance(32);
        const stats = f.t.lastStats();
        const gpu = std.mem.sliceTo(&stats.adapter_name, 0);
        try expect(gpu.len > 0);
        try expect(stats.draw_calls > 0);
        total_blur_passes += stats.blur_passes;
        const px = try f.t.readbackBGRA(a);
        defer a.free(px);
        const scene = f.t.ctx.scene;
        const viewport = f.t.ctx.pixels(f.t.ctx.viewport);
        var ambient_washes: usize = 0;
        for (scene.items.items) |item| {
            if (std.meta.eql(item.i.rect, viewport) and item.i.params[2] == 8 and item.stops_len >= 2) ambient_washes += 1;
        }
        try expect(ambient_washes >= 2 and hasGlass(&f, f.state.compose.dock_rect));
        const md = rowRect(&f, 2);
        const trace = rowRect(&f, 3);
        const orb = rowRect(&f, 3);
        const areas = [_]b.R{ rect(10, 10, 1420, 40), rect(10, 60, 264, 830), rect(md.x, md.y, md.w, 90), rect(md.x, md.bottom() - 89, md.w, 70), rect(trace.x, trace.y, trace.w, 38), rect(orb.x + 9, orb.y + 5, 24, 24), f.state.compose.dock_rect, rect(0, 0, 1420, 5), try f.region(b.w.childId(b.id("cli.switch"), 0)), try f.region(b.keyId(b.id("sidebar.row"), "t")) };
        for (areas, 0..) |area, j| {
            const hash = try signature(f.t, px, area);
            for (previous[0..i]) |older| try expect(older[j] != hash);
            for (previous[i][0..j]) |other| try expect(other != hash);
            previous[i][j] = hash;
        }
        std.debug.print("{s} {s} | {s} | 1440x900 | 10 BGRA regions | {d} draws, {d} blur passes, {d} ns GPU\n", .{ preset.label(), if (dark) "Dark" else "Light", gpu, stats.draw_calls, stats.blur_passes, stats.gpu_ns });
    }
    try expect(total_blur_passes > 0);
}
test "sidebar keeps mixed-script title glyphs, ink and ellipsis fixed on hover and selection" {
    const ts = [_]b.p.Thread{
        .{ .ID = "t", .ProjectID = "p", .Title = "修复Agent版本与登录信息异常以及后续问题跟进和验收" },
        .{ .ID = "next", .ProjectID = "p", .Title = "other" },
    };
    for ([_]f32{ 1, 1.5 }) |scale| {
        var f = try Fixture.init();
        defer f.deinit();
        f.t.scale = scale;
        f.state.language = .zh_CN;
        f.t.ctx.scheduler.reduce_motion = true;
        const snap = b.p.Snapshot{ .Projects = &projects, .Threads = &ts };
        try f.applyData(snap);
        try f.start();
        const tile = try f.region(b.keyId(b.id("sidebar.row"), "t"));
        var expected: ?u64 = null;
        for (0..4) |step| {
            if (step == 2) {
                try f.store.select("p", "next");
                const json = try std.json.Stringify.valueAlloc(a, snap, .{});
                defer a.free(json);
                try f.store.applySnapshot(try b.p.parse(b.p.Snapshot, a, json), "next");
            }
            if (step == 1 or step == 2) try f.t.moveMouse(tile.x + 50, tile.y + 5) else try f.t.moveMouse(0, 0);
            try f.t.advance(32);
            var hash = std.hash.Wyhash.init(0);
            var glyphs: usize = 0;
            for (f.t.ctx.scene.items.items) |item| {
                const q = item.i.rect;
                const x = (q[0] + q[2] / 2) / scale;
                const y = (q[1] + q[3] / 2) / scale;
                if (item.i.params[0] != 2 or y < tile.y or y >= tile.bottom() or x < tile.x + 36 or x >= tile.right() - 46) continue;
                hash.update(std.mem.asBytes(&item.i));
                glyphs += 1;
            }
            try expect(glyphs > 6);
            if (expected) |ink| try eq(ink, hash.final()) else expected = hash.final();
        }
    }
}
test "session reveal retains the backdrop through rapid switches and matches a full repaint" {
    for ([_]f32{ 1, 1.5 }, [_]bool{ false, true }) |scale, dark| {
        var f = try Fixture.init();
        defer f.deinit();
        f.t.scale = scale;
        const ctx = f.t.ctx;
        const renderer = ctx.renderer.?;
        ctx.palette = b.ui.theme.palette(.spring_missive, dark);
        f.state.language = .zh_CN;
        f.store.connected = true;
        const ts = threads ++ [_]b.p.Thread{.{ .ID = "next", .ProjectID = "p", .Title = "下一次对话", .Runtime = "codex", .Model = "core-model" }};
        var rows: [32]b.p.Entry = undefined;
        for (&rows, 0..) |*entry, i| {
            entry.* = view_rows[i % 2];
            entry.ID = "";
            entry.Seq = @intCast(i + 1);
        }
        var snap = b.p.Snapshot{ .Projects = &projects, .Threads = &ts, .Timeline = &rows, .CutoffSeq = rows.len };
        try f.applyData(snap);
        try f.start();
        try f.t.advance(450);

        // Change the length and content mid-transition without an intervening
        // whole render. Both the sidebar spring and timeline are in flight.
        for ([_][]const u8{ "next", "t" }, 0..) |tid, turn| {
            snap.Timeline = if (turn == 0) &view_rows else &rows;
            const json = try std.json.Stringify.valueAlloc(a, snap, .{});
            defer a.free(json);
            try f.store.select("p", tid);
            try f.store.applySnapshot(try b.p.parse(b.p.Snapshot, a, json), tid);
            try f.t.advance(2);
            for (0..6) |_| {
                try f.t.advance(16);
                const split = ctx.scene.scroll_base orelse return error.MissingRevealBase;
                try expect(split > 0 and split < ctx.scene.items.items.len);
                const retained = ctx.cache.captured_prefix.items.len;
                if (ctx.scene.moving_column) |column| {
                    // The gliding selection and the timeline share a foreground.
                    try expect(retained >= column.first and retained < split);
                } else try eq(split, retained);
                try expect(renderer.valid_backdrop);
                const item = ctx.scene.items.items[split].i;
                try expect(item.params[3] > 0 and item.params[3] < 1);
                try expect(item.transform1[2] > 0);
            }
        }
        for ([_]f64{ 16, 220 }) |step| {
            // Resume the live path after each reference render.
            try f.t.advance(2);
            try f.t.advance(step);
            const result = try f.t.readbackBGRA(a);
            defer a.free(result);
            try renderer.begin();
            try ctx.scene.renderWhole(renderer, false);
            const reference = try f.t.readbackBGRA(a);
            defer a.free(reference);
            try std.testing.expectEqualSlices(u8, reference, result);
        }
    }
}
test "wheel inertia retains the workbench below the scrolling timeline at 150 percent scale" {
    var f = try Fixture.init();
    defer f.deinit();
    f.t.scale = 1.5;
    f.t.ctx.palette = b.ui.theme.palette(.spring_missive, false);
    f.state.language = .zh_CN;
    var rows: [64]b.p.Entry = undefined;
    for (&rows, 0..) |*entry, i| {
        entry.* = if (i % 2 == 0)
            .{ .Kind = "user", .Text = "滚动时检查工具输出和代码块。" }
        else
            .{ .Kind = "assistant", .Text = markdown };
        entry.Seq = @intCast(i + 1);
    }
    try f.apply(&rows, false, &.{});
    try f.start();
    const list = &f.state.timeline.list;
    const viewport = try f.region(b.id("chat.list"));
    const ctx = f.t.ctx;
    const renderer = ctx.renderer.?;
    try f.t.wheel(viewport.x + 80, viewport.y + 60, -480);
    var timings: [32]u64 = undefined;
    var live_samples: usize = 0;
    for (&timings) |*time| {
        const before = list.scroll_y;
        try f.t.advance(2);
        try expect(list.scroll_y < before);
        const split = ctx.scene.scroll_base orelse return error.MissingScrollBase;
        try expect(split > 0 and split < ctx.scene.items.items.len);
        try eq(split, ctx.cache.captured_prefix.items.len);
        if (f.t.lastStats().blur_passes != 0) live_samples += 1;
        time.* = f.t.lastStats().gpu_ns;
    }
    try expect(live_samples > 0 and renderer.valid_backdrop);
    std.mem.sort(u64, &timings, {}, std.sort.asc(u64));
    std.debug.print("scroll at 2 ms intervals | median GPU {d} ns | {d} live glass frames\n", .{ timings[timings.len / 2], live_samples });

    // Compare with a complete repaint using the same glyph atlases and clock.
    const result = try f.t.readbackBGRA(a);
    defer a.free(result);
    try renderer.begin();
    try ctx.scene.renderWhole(renderer, false);
    const reference = try f.t.readbackBGRA(a);
    defer a.free(reference);
    try std.testing.expectEqualSlices(u8, reference, result);
}

test "scrolling paints real rows through the composer lens without moving the tail or exposing controls" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    f.t.ctx.palette = b.ui.theme.palette(.spring_missive, false);
    f.t.ctx.scheduler.reduce_motion = true;
    var rows: [32]b.p.Entry = undefined;
    for (&rows, 0..) |*entry, i| {
        entry.* = if (i % 2 == 0)
            .{ .Kind = "user", .Text = "可以把更新的内容整理一下吗？" }
        else
            .{ .Kind = "assistant", .Text = "## 更新记录\n\n已完成界面调整。滚动浏览聊天记录时，输入框会保持在原位。\n\n- 预览历史消息和代码示例\n- 打开[使用说明](https://example.com)查看详情" };
        entry.Seq = @intCast(i + 1);
    }
    try f.apply(&rows, false, &.{});
    try f.start();
    const list = &f.state.timeline.list;
    const dock = f.state.compose.dock_rect;
    const viewport = try f.region(b.id("chat.list"));
    try expect(list.following_bottom and list.scroll_y == list.maxScroll());
    try expect(viewport.bottom() < dock.y and rowRect(&f, rows.len - 1).bottom() <= viewport.bottom());
    try f.t.trackpad(viewport.x + 100, viewport.y + 100, -400);
    try f.t.endTrackpad(false);
    try f.t.frame();
    try f.t.frame();
    try expect(!list.following_bottom and hasGlass(&f, dock));
    try expect((try f.region(b.id("chat.bottom"))).bottom() <= dock.y);
    const first = try f.t.readbackBGRA(a);
    defer a.free(first);
    var behind_glass = false;
    for (f.t.ctx.layout.regions.items) |hit| {
        if (f.t.ctx.wheels.items[hit.document_index] != b.id("chat.list") or hit.rect.intersect(dock).isEmpty()) continue;
        behind_glass = true;
        try expect(hit.rect.intersect(hit.clip).intersect(dock).isEmpty());
        if (hit.rect.y >= dock.y) try expect(!hit.focusable);
    }
    try expect(behind_glass);
    list.scrollTo(list.scroll_y - 53);
    try f.t.frame();
    const second = try f.t.readbackBGRA(a);
    defer a.free(second);
    // The center of the editor has no controls or caret. Only the backdrop changes.
    const inside = rect(dock.x + 48, dock.y + 40, dock.w - 96, 30);
    try expect(try signature(f.t, first, inside) != try signature(f.t, second, inside));
    try f.click(b.id("composer.editor"));
    try eq(b.id("composer.editor"), f.t.ctx.layout.focused.?);
    try f.t.textInput("第一行\n第二行\n第三行\n第四行");
    try f.t.frame();
    try f.t.frame();
    const grown = f.state.compose.dock_rect;
    try expect(grown.h > dock.h and hasGlass(&f, grown));
    try f.click(b.id("chat.bottom"));
    try f.t.frame();
    try expect(list.following_bottom and list.scroll_y == list.maxScroll());
    try expect(rowRect(&f, rows.len - 1).bottom() < grown.y);
    f.t.ctx.palette.glass_level = 0;
    try f.t.frame();
    try expect(!hasGlass(&f, grown));
}
test "240 mixed entries only paint visible rows, preserve the reader, copy code, expand trace and decide approval" {
    var f = try Fixture.init();
    defer f.deinit();
    var rows: [241]b.p.Entry = undefined;
    for (&rows, 0..) |*row, i| {
        row.* = switch (i % 3) {
            0 => .{ .Kind = "assistant", .Text = "```zig\nconst answer = 42;\n```" },
            1 => .{ .Kind = "tool", .Title = "Build", .Status = "completed", .Text = "Run build", .OutputHead = "Tests passed", .ExitCode = 0 },
            else => .{ .Kind = "user", .Text = "Review the changes." },
        };
        row.Seq = @intCast(i + 1);
    }
    const approvals = [_]b.p.Approval{.{ .ThreadID = "t", .ID = "access", .Digest = "d", .State = "pending", .Method = "shell", .Summary = "Allow this command?" }};
    try f.apply(rows[0..240], false, &approvals);
    try f.start();
    const list = &f.state.timeline.list;
    try expect(list.following_bottom and list.scroll_y == list.maxScroll());
    const tail_count = f.state.timeline.rows_painted;
    try expect(tail_count > 0 and tail_count < 26);
    try f.click(b.keyId(b.keyId(b.keyId(b.id("ask"), "access"), "d"), "submit"));
    const approved = (try f.one()).decide_approval;
    try strings("access", approved.ID);
    try strings("accept", approved.Decision);
    try strings("d", approved.Digest);
    try f.t.trackpad(820, 320, -100000);
    try f.t.endTrackpad(false);
    try f.t.frame();
    try f.t.frame();
    try expect(!list.following_bottom and list.scroll_y == 0);
    const top_count = f.state.timeline.rows_painted;
    try expect(top_count > 0 and top_count < 26);
    const entry = b.chat.entryKey("t", rows[0]);
    try f.click(b.w.childId(b.w.childId(entry, 0), b.id("copy")));
    try strings("const answer = 42;\n", (try f.one()).copy_text);
    const trace = b.chat.entryKey("t", rows[1]);
    const old_height = list.rowHeight(1);
    try f.click(trace);
    try f.t.advance(260);
    try eq(true, f.state.timeline.step_choice.get(trace).?);
    try expect(list.rowHeight(1) > old_height + 20);
    try f.click(trace);
    try eq(false, f.state.timeline.step_choice.get(trace).?);
    try f.apply(&rows, false, &approvals);
    try f.t.frame();
    try expect(list.scroll_y == 0 and !list.following_bottom);
    try f.click(b.id("chat.bottom"));
    try f.t.advance(16);
    try expect(list.following_bottom and list.scroll_y > 0 and list.scroll_y < list.maxScroll());
    try f.t.advance(1000);
    try f.t.frame();
    try expect(list.following_bottom and list.scroll_y == list.maxScroll());
    rows[240].Text = "```zig\nconst answer = 42;\n```\n\nMore streamed text.";
    try f.apply(&rows, false, &approvals);
    try f.t.frame();
    try f.t.frame();
    try expect(list.following_bottom and list.scroll_y == list.maxScroll());
    std.debug.print("Virtual timeline | 240 entries | {d} rows painted at tail, {d} at head | copy, trace, approval, sticky streaming passed\n", .{ tail_count, top_count });
}
// Count antialiased checkmark pixels whose ink is predominantly the accent.
// The shared icon atlas uses fractional coverage even along the check's centerline.
fn checkPixels(f: *Fixture, key: u64) !usize {
    const tile = try f.region(key);
    const fx = tile.right() - 21;
    const fy = tile.y + (tile.h - 13) / 2;
    const x: usize = @intFromFloat(@floor(fx));
    const y: usize = @intFromFloat(@floor(fy));
    const c = f.t.ctx;
    var reference = b.ui.scene.Scene.init(c.temp(), f.t.width, f.t.height, c.palette.canvas);
    try c.icons.drawIcon(&reference, null, .check, rect(fx, fy, 13, 13), c.palette.accent, c.scale);
    const check = reference.items.items[0].i;
    for (c.scene.items.items) |item| {
        if (std.meta.eql(item.i.rect, check.rect) and std.meta.eql(item.i.uv, check.uv) and std.meta.eql(item.i.color, check.color)) break;
    } else return 0;
    const px = try f.t.readbackBGRA(a);
    defer a.free(px);
    const base = px[(y * f.t.width + x) * 4 ..][0..4];
    var count: usize = 0;
    for (y..y + 14) |iy| for (x..x + 14) |ix| {
        const pixel = px[(iy * f.t.width + ix) * 4 ..][0..4];
        var distance: f32 = 0;
        var contrast: f32 = 0;
        for (0..3) |i| {
            const accent = f.t.ctx.palette.accent[i] * 255;
            distance += @abs(b.num(pixel[2 - i]) - accent);
            contrast += @abs(b.num(base[2 - i]) - accent);
        }
        if (contrast > 60 and distance < contrast * 0.3) count += 1;
    };
    return count;
}
fn modelId(rt: []const u8, model: []const u8, provider: []const u8) u64 {
    return b.keyId(b.keyId(b.keyId(b.id("model"), rt), provider), model);
}
test "Chinese IME, keyboard mention and slash menus, a unified model badge, favorites, effort, attachment and send" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.apply(&.{}, false, &.{});
    f.state.runtimes = &.{
        .{ .Name = "codex", .Models = &.{.{ .id = "core-model", .name = "Core" }} },
        .{ .Name = "gemini", .Models = &.{.{ .id = "gemini-pro", .name = "Gemini Pro", .default_effort = "medium", .efforts = &.{ "low", "medium", "high", "xhigh", "max", "ultra" } }} },
        .{ .Name = "claude", .Models = &.{.{ .id = "sonnet", .name = "Sonnet" }} },
    };
    f.state.quotas = &.{
        .{ .provider_id = "codex", .quota = .{ .buckets = &.{.{ .id = "codex:primary", .used_percent = 23 }} } },
        .{ .provider_id = "agy", .quota = .{ .buckets = &.{
            .{ .group = "Claude + GPT Models", .used_percent = 99 },
            .{ .group = "Gemini Models", .used_percent = 85 },
        } } },
    };
    try f.start();
    const figures = b.ui.text.FontSpec{ .px = 11.5, .weight = .semibold, .tnum = true };
    try expectShapedLabel(&f, try f.region(b.id("hud.open")), "77%", figures);
    const editor = b.id("composer.editor");
    try f.click(editor);
    try f.t.imeUpdate("你好", 3);
    try f.t.keyDown(.enter, .{});
    try f.t.frame();
    try expect(f.t.ctx.preedit_underlines > 0 and f.actions.len == 0);
    try f.t.imeCommit("你好");
    try f.t.textInput(" @codex");
    try f.t.frame();
    _ = try f.region(b.w.childId(b.id("composer.suggestions"), 0));
    try f.t.keyDown(.down, .{});
    try f.t.keyDown(.up, .{});
    try f.t.keyDown(.enter, .{});
    try f.t.frame();
    try strings("你好 @codex ", f.state.compose.draft().editor.text());
    try f.t.textInput("/plan");
    try f.t.frame();
    _ = try f.region(b.w.childId(b.id("composer.suggestions"), 0));
    try f.t.keyDown(.escape, .{});
    try f.t.frame();
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.w.childId(b.id("composer.suggestions"), 0)));
    try f.t.keyDown(.backspace, .{});
    try f.t.textInput("n");
    try f.t.frame();
    // A fresh trigger after dismissal should accept the selected command.
    try f.t.textInput(" /plan");
    try f.t.keyDown(.enter, .{});
    try f.t.frame();
    try strings("你好 @codex /plan /plan ", f.state.compose.draft().editor.text());
    try f.click(b.id("model.open"));
    try f.click(b.id("model.search"));
    try f.t.textInput("gemini");
    try f.t.frame();
    const gem = modelId("agy", "gemini-pro", "");
    try f.click(gem);
    const m = (try f.one()).select_model;
    try strings("agy", m.runtime);
    try strings("gemini-pro", m.model);
    try expect(!f.state.compose.picker_open);
    // The next paint must reflect the picker, before a reply or server snapshot.
    try f.t.frame();
    try expectShapedLabel(&f, try f.region(b.id("hud.open")), "15%", figures);
    try f.click(b.id("model.open"));
    try f.t.advance(260);
    try expect(try checkPixels(&f, gem) >= 3);
    try f.click(b.w.childId(gem, 0));
    try expect(f.state.compose.favorites.contains(gem));
    try expect((try f.one()).set_favorite_model.favorite);
    try f.click(b.w.childId(gem, 1));
    try f.t.advance(260);
    try f.click(b.w.childId(b.w.childId(gem, b.id("effort.menu")), 2));
    try strings("high", (try f.one()).select_effort);
    try f.t.keyDown(.escape, .{});
    try f.t.frame();
    try expect(f.state.compose.picker_open and f.state.compose.picker.row_effort == null);
    try f.escape();
    try f.click(b.id("composer.effort"));
    try f.t.advance(260);
    for ([_][]const u8{ "Low", "Medium", "High", "Extra high", "Max", "Ultra" }, 0..) |name, i| {
        try expectLabel(&f, try f.region(b.w.childId(b.id("effort.menu"), i)), name, 10.5, .medium);
    }
    try f.click(b.w.childId(b.id("effort.menu"), 5));
    try strings("ultra", (try f.one()).select_effort);
    try f.escape();
    try f.state.compose.addAttachment(.{ .name = "笔记.md", .path = "notes.md" });
    try f.state.compose.addAttachment(.{ .name = "extra.txt" });
    try f.t.frame();
    try f.click(b.w.childId(b.id("attachment"), 1));
    try eq(@as(usize, 1), f.state.compose.draft().files.items.len);
    try f.click(editor);
    try f.t.keyDown(.enter, .{});
    try f.t.frame();
    const msg = (try f.one()).send_message;
    try strings("你好 @codex /plan /plan", msg.Text);
    try strings("笔记.md", msg.Attachments.?[0].name);
    try strings("t", msg.ThreadID);
    try expect(f.state.compose.draft().editor.text().len == 0);
}
test "active workbench animates, modal settles to zero draws and no frame request, closing immediately resumes" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    try f.apply(&view_rows, true, &.{});
    try f.start();
    try expect(f.t.frameRequested());
    const orb = rowRect(&f, 3);
    const area = rect(orb.x + 9, orb.y + 5, 24, 24);
    const before = try f.t.readbackBGRA(a);
    defer a.free(before);
    try f.t.advance(160);
    const after = try f.t.readbackBGRA(a);
    defer a.free(after);
    try expect(try signature(f.t, before, area) != try signature(f.t, after, area));
    // Unfocused-but-visible keeps animating; occluded/minimized pauses cleanly.
    f.t.ctx.scheduler.window_focused = false;
    try f.t.advance(4);
    try expect(f.t.frameRequested());
    f.t.ctx.scheduler.window_visible = false;
    try f.t.advance(4);
    try expect(!f.t.frameRequested() and f.t.ctx.next_wake_at == 0);
    f.t.ctx.scheduler.window_visible = true;
    f.t.ctx.scheduler.window_focused = true;
    try f.t.advance(4);
    try expect(f.t.frameRequested());
    f.modal = true;
    try f.t.frame();
    // Let the 220ms modal entrance settle before measuring steady 0-FPS modal occlusion.
    try f.t.advance(260);
    try f.t.advance(16);
    const before_idle = f.t.ctx.cache.submissions;
    try f.t.advance(1000);
    try eq(before_idle, f.t.ctx.cache.submissions);
    try expect(f.t.ctx.scheduler.modal_occludes_workbench);
    try expect(!f.t.frameRequested());
    try eq(@as(f64, 0), f.t.ctx.next_wake_at);
    try eq(@as(u32, 0), f.t.lastStats().draw_calls);
    f.modal = false;
    try f.t.frame();
    try expect(f.t.frameRequested());
    try f.t.frame();
    try expect(f.t.frameRequested());
    try f.t.advance(50);
    try expect(f.t.lastStats().draw_calls > 0);
    try f.apply(&view_rows, false, &.{});
    try f.t.frame();
    try f.t.advance(1000);
    try expect(!f.t.frameRequested());
    try eq(@as(f64, 0), f.t.ctx.next_wake_at);
    std.debug.print("Orb scheduler | occluded for 1 s: 0.0 FPS, 0 draws | resumed on dismissal\n", .{});
}

test "stationary and disconnected runs leave the complete Workbench without recurring wakes" {
    var f = try Fixture.init();
    defer f.deinit();
    for ([_][]const u8{ "running", "needs_reconcile", "running", "running" }, 0..) |state, index| {
        const approval: b.p.Approval = .{ .ID = "confirm", .ThreadID = "t", .RunID = "run", .Method = "shell", .State = "pending" };
        const run: b.p.Run = .{ .ID = "run", .ThreadID = "t", .State = state };
        const entry: b.p.Entry = .{ .ID = "tool", .Seq = 4, .RunID = "run", .Kind = "tool", .Title = if (index == 3) "wait_agent" else "shell", .Status = "inProgress" };
        f.store.connected = index != 0;
        try f.applyData(.{ .Projects = &projects, .Threads = &threads, .CutoffSeq = @intCast(4 + index), .Runs = &.{run}, .Timeline = &.{entry}, .Approvals = if (index == 2) &.{approval} else &.{} });
        try f.start();
        try f.t.advance(600);
        try f.t.advance(600);
        try expect(!f.t.frameRequested());
        try eq(@as(f64, 0), f.t.ctx.next_wake_at);
    }
}

fn quotaFillWidth(f: *Fixture, x: f32, y: f32, ink: b.w.Color) !f32 {
    for (f.t.ctx.scene.items.items) |item| {
        const r = item.i.rect;
        if (r[0] == x and r[1] == y and r[3] == 6 and std.meta.eql(item.i.color, ink)) return r[2];
    }
    return error.MissingBucketFill;
}

test "RTX 5070 quota pill follows the selected model and opens a scrollable 392 DIP cockpit snapshot" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    f.state.now_unix = 1700000000;
    try f.apply(&.{}, false, &.{});
    try f.start();
    const pill_id = b.id("hud.open");
    // Go headerQuotaPill hides when no provider quota buckets exist.
    try std.testing.expectError(error.MissingVisibleControl, f.region(pill_id));
    f.state.runtimes = &.{.{ .ID = "codex", .Available = true, .Account = .{ .plan = "Pro", .logged_in = true }, .Quota = .{ .buckets = &.{
        .{ .window_minutes = 300, .used_percent = 22, .resets_at = 1700008040 },
        .{ .window_minutes = 10080, .used_percent = 31, .resets_at = 1700086400000 },
    } } }};
    var other = [_]b.p.QuotaBucket{.{ .label = "Daily tokens", .used_percent = 72 }};
    f.state.quotas = &.{
        .{ .provider_id = "custom", .provider_name = "Custom Cloud", .quota = .{ .buckets = &other } },
        .{ .provider_id = "agy", .quota = .{ .buckets = &.{.{ .window_minutes = 43200, .group = "Gemini Models", .used_percent = 12 }} } },
    };
    try f.t.frame();
    const pill = try f.region(pill_id);
    try eq(@as(f32, 28), pill.h);
    try expectLabel(&f, pill, "配额速览", 11.5, .medium);
    const figures = b.ui.text.FontSpec{ .px = 11.5, .weight = .semibold, .tnum = true };
    try expectShapedLabel(&f, pill, "69%", figures);
    // Low quota on another provider must not replace the current model.
    other[0].used_percent = 85;
    try f.t.frame();
    try expectShapedLabel(&f, pill, "69%", figures);
    try f.state.compose.draft().setModel(.{ .runtime = "codex", .provider = "custom", .model = "custom/core-model" });
    try f.t.frame();
    try expectShapedLabel(&f, pill, "15%", figures);
    try f.t.advance(60);
    const fuel_x = pill.x + 33 + try b.textWidth(f.t.ctx, "配额速览", 11.5, .medium);
    const bar = rect(fuel_x, pill.y + 11.75, 36, 4.5);
    const moving = try f.t.readbackBGRA(a);
    defer a.free(moving);
    try expect(pixelCount(f.t, moving, rect(fuel_x + 9, bar.y, 27, bar.h), f.t.ctx.palette.warning, 4) > 0);
    try f.t.advance(180);
    const pixels = try f.t.readbackBGRA(a);
    defer a.free(pixels);
    try expect(pixelCount(f.t, pixels, bar, f.t.ctx.palette.warning, 4) >= 10);
    try expect(pixelCount(f.t, pixels, rect(fuel_x + 9, bar.y, 27, bar.h), f.t.ctx.palette.warning, 4) == 0);
    try f.click(pill_id);
    try expect(!(try f.one()).refresh_quotas);
    try f.t.advance(210);
    const pop = try f.region(b.id("quota.pop"));
    try eq(@as(f32, 392), pop.w);
    try expectLabel(&f, pop, "刷新配额", 11, .regular);
    const list = try f.region(b.id("quota.list"));
    try expectLabel(&f, list, "Codex", 12.5, .semibold);
    try expectLabel(&f, list, "Pro", 11, .regular);
    try expectLabel(&f, list, "充裕", 10.5, .medium);
    // A prefix changes the subpixel positions of the following glyphs.
    // Compare each complete painted run, including the provider.
    try expectLabel(&f, list, "Codex · 5h 窗口", 11.5, .medium);
    try expectLabel(&f, list, "Codex · 周额度", 11.5, .medium);
    try expectLabel(&f, list, "Gemini 模型 · 月额度", 11.5, .medium);
    const eta = b.ui.text.FontSpec{ .px = 10.5, .tnum = true };
    // The localized clock prefix determines the phase of the ETA.
    var frame = b.Frame{ .c = f.t.ctx, .s = &f.state, .store = &f.store, .snap = .{} };
    const quota = @import("quota_popover.zig");
    const hourly = try quota.countdown(&frame, 1700008040);
    const daily = try quota.countdown(&frame, 1700086400000);
    try expect(std.mem.endsWith(u8, hourly, "2h 14m"));
    try expect(std.mem.startsWith(u8, daily, "明天"));
    try expectShapedLabel(&f, list, hourly, eta);
    try expectShapedLabel(&f, list, daily, eta);
    try expectShapedLabel(&f, list, "78%", figures);
    try expectLabel(&f, list, "Custom Cloud", 12.5, .semibold);
    const success = f.t.ctx.palette.success;
    const first_y = list.y + 2 + 27 + 22;
    const second_y = first_y + 32;
    const first_full = list.w * 78 / 100;
    const second_full = list.w * 69 / 100;
    const first_mid = try quotaFillWidth(&f, list.x, first_y, success);
    const second_mid = try quotaFillWidth(&f, list.x, second_y, success);
    try expect(second_mid > 0 and second_mid / second_full < first_mid / first_full and first_mid < first_full);
    try f.t.advance(210);
    try std.testing.expectApproxEqAbs(first_full, try quotaFillWidth(&f, list.x, first_y, success), 0.01);
    try expect(try quotaFillWidth(&f, list.x, second_y, success) < second_full);
    try f.t.advance(45);
    try std.testing.expectApproxEqAbs(second_full, try quotaFillWidth(&f, list.x, second_y, success), 0.01);
    const open = try f.t.readbackBGRA(a);
    defer a.free(open);
    try expect(b.num(pixelCount(f.t, open, rect(list.x, first_y, first_full, 6), success, 6)) > 4 * first_full);
    try expect(try signature(f.t, open, pop) != try signature(f.t, pixels, pop));
    try f.click(b.id("quota.refresh"));
    try expect((try f.one()).refresh_quotas);
    f.store.connected = true;
    f.state.quotas_loading = true;
    try f.t.frame();
    const loading = try f.t.readbackBGRA(a);
    defer a.free(loading);
    try f.t.advance(170);
    try expect(f.t.frameRequested());
    const tick = try f.t.readbackBGRA(a);
    defer a.free(tick);
    const refresh = try f.region(b.id("quota.refresh"));
    const loader = rect(refresh.x + 7, refresh.y + 5.5, 11, 11);
    try expect(try signature(f.t, loading, loader) != try signature(f.t, tick, loader));
    f.state.quotas_loading = false;
    const many: [20]b.p.QuotaBucket = @splat(other[0]);
    f.state.quotas = &.{.{ .provider_id = "custom", .quota = .{ .buckets = &many } }};
    try f.t.frame();
    try f.t.wheel(list.x + 40, list.y + 25, 360);
    try f.t.advance(120);
    try expect(f.state.quota_list.scroll_y > 0);
    try f.click(b.id("quota.cockpit"));
    try expect((try f.one()) == .open_usage_settings);
    try expect(!f.state.quota_open);
    try f.t.advance(60);
    try expect(b.w.popoverMounted(f.t.ctx, b.id("quota.pop")));
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("quota.refresh")));
    try f.t.advance(100);
    try expect(!b.w.popoverMounted(f.t.ctx, b.id("quota.pop")));
}

const FlowProbe = struct {
    const id = b.id("test.flow");
    const bounds = rect(40, 80, 284, 60);
    const values = [_][]const u8{ "low", "medium", "high", "max", "ultra" };
    const names = [_][]const u8{ "低", "中", "高", "最大", "极致" };
    state: b.ui.effort_slider.EffortSliderState = .{},
    count: usize = values.len,
    index: usize = 1,
    compact: bool = false,
    disabled: bool = false,
    occluded: bool = false,

    fn paint(c: *b.C, view: b.R) !void {
        const self: *FlowProbe = @ptrCast(@alignCast(c.user_data.?));
        const result = try b.ui.effort_slider.flowCapsuleSlider(c, id, bounds, .{
            .levels = values[0..self.count],
            .labels = &names,
            .runtime = "codex",
            .current_index = self.index,
            .default_index = 3,
            .default_label = "默认深度",
            .state = &self.state,
            .compact = self.compact,
            .disabled = self.disabled,
        });
        self.index = result.index;
        if (self.occluded) _ = try b.w.glassModal(c, view, bounds.outset(.all(20)), .{});
    }
};

fn expectFlowShape(f: *Fixture, bounds: b.R, ink: b.ui.theme.Color) !void {
    const q = f.t.ctx.pixels(bounds);
    for (f.t.ctx.scene.items.items) |it| {
        if (!std.meta.eql(it.i.color, ink) or it.i.params[0] != 0) continue;
        for (q, it.i.rect) |wanted, found| {
            if (@abs(wanted - found) > 0.01) break;
        } else return;
    }
    return error.MissingFlowShape;
}

test "RTX 5070 flow capsule renders recessed detents, inset grip, drag tooltip and localized pills" {
    var f = try Fixture.init();
    defer f.deinit();
    var probe = FlowProbe{};
    f.t.setView(FlowProbe.paint, &probe);
    const theme = b.ui.theme;
    const r = FlowProbe.bounds;
    const track = rect(r.x, r.y + 7, r.w, 20);
    const cx = r.x + 10 + 66;
    const cy = track.y + 10;
    const white = theme.hex(0xffffff);
    for ([_]theme.Preset{ .spring_missive, .nebula, .nebula }, [_]bool{ false, false, true }) |preset, dark| {
        const p = theme.palette(preset, dark);
        f.t.ctx.palette = p;
        try f.t.frame();
        const stats = f.t.lastStats();
        try expect(std.mem.sliceTo(&stats.adapter_name, 0).len > 0);
        const base = if (dark) white else if (preset == .nebula) theme.hex(0x221a52) else theme.hex(0x242a35);
        try expectFlowShape(&f, track, theme.withAlpha(base, if (dark) 0.095 else if (preset == .nebula) 0.075 else 0.085));
        try expectFlowShape(&f, rect(cx - 7, cy - 7, 14, 14), white);
        try expectFlowShape(&f, rect(cx - 2.1, cy - 2.1, 4.2, 4.2), p.accent);
        try expectFlowShape(&f, rect(r.x + 10 - 1.6, cy - 1.6, 3.2, 3.2), theme.withAlpha(white, 0.72));
        try expectFlowShape(&f, rect(cx + 66 - 1.75, cy - 1.75, 3.5, 3.5), if (dark) theme.withAlpha(white, 0.25) else theme.rgba(15, 23, 42, 0.22));
        const fill = rect(r.x, track.y, cx + 10 - r.x, 20);
        try expectFlowShape(&f, rect(fill.x + 1, fill.y + 0.5, fill.w - 2, 1.2), theme.withAlpha(white, 0.24));
        var ramp = false;
        var ring = false;
        for (f.t.ctx.scene.items.items) |it| {
            if (it.i.params[2] == 5 and std.meta.eql(it.i.rect, f.t.ctx.pixels(fill))) {
                const stops = f.t.ctx.scene.stops.items[it.stops_start..][0..it.stops_len];
                try eq(@as(usize, 3), stops.len);
                try eq(p.send_grad[0], stops[0].color);
                try eq(theme.mix(p.send_grad[0], p.send_grad[1], 0.5), stops[1].color);
                try eq(p.send_grad[1], stops[2].color);
                ramp = true;
            }
            if (it.i.uv[0] == 1.35 and it.i.radii[0] == 3.2 and it.i.rect[0] == cx + 132 - 3.2) {
                try eq(theme.withAlpha(p.panel_opaque, 0.85), it.i.color);
                try eq(theme.withAlpha(p.accent, 0.75), it.i.border);
                ring = true;
            }
        }
        try expect(ramp and ring and !f.t.frameRequested());
        const pixels = try f.t.readbackBGRA(a);
        defer a.free(pixels);
        _ = try signature(f.t, pixels, track);
    }

    var right = r.x;
    for (FlowProbe.names, 0..) |name, i| {
        const tile = try f.region(b.w.childId(FlowProbe.id, i));
        try expect(tile.y > track.bottom() and tile.x >= right and tile.right() <= r.right());
        try expectLabel(&f, tile, name, 11.5, .medium);
        right = tile.right();
    }
    try f.click(b.w.childId(FlowProbe.id, 2));
    try eq(@as(usize, 2), probe.index);
    try f.t.mouseDown(cx, cy);
    try f.t.moveMouse(r.right() + 10, r.y - 5);
    try f.t.advance(140);
    try eq(@as(usize, 4), probe.index);
    for (f.t.ctx.scene.items.items) |it| {
        if (it.i.rect[3] == 19 and std.meta.eql(it.i.color, f.t.ctx.palette.accent2_fill)) {
            const tip = rect(it.i.rect[0], it.i.rect[1], it.i.rect[2], 19);
            try expect(tip.x >= r.x and tip.right() <= r.right() and tip.bottom() == track.y - 4);
            try expectLabel(&f, tip, "极致", 11, .medium);
            break;
        }
    } else return error.MissingDragTooltip;
    for (f.t.ctx.scene.items.items) |it| {
        const q = it.i.rect;
        if (std.meta.eql(it.i.color, white) and q[2] > 14 and q[3] < 14 and q[3] > 12) {
            try expect(q[0] > r.x and q[0] + q[2] < r.right());
            break;
        }
    } else return error.MissingStretchedThumb;
    try f.t.mouseUp(r.right() + 10, r.y - 5);
    try f.t.advance(600);
    for (f.t.ctx.scene.items.items) |it| try expect(it.i.rect[3] != 19 or !std.meta.eql(it.i.color, f.t.ctx.palette.accent2_fill));

    // A stationary Ultra selection no longer runs the transition pulse.
    probe.state = .{};
    try f.t.frame();
    try f.t.advance(400);
    try expect(!f.t.frameRequested());
    try eq(@as(f64, 0), f.t.ctx.next_wake_at);
    try expect(probe.state.pulse_start == null);
    try f.t.advance(5);
    try eq(@as(u32, 0), f.t.lastStats().draw_calls);
    try f.t.advance(20);
    try eq(@as(u32, 0), f.t.lastStats().draw_calls);
    probe.disabled = true;
    try f.t.frame();
    try expect(probe.state.pulse_start == null);
    try f.t.advance(50);
    try expect(!f.t.frameRequested());
    probe.disabled = false;
    f.t.ctx.scheduler.reduce_motion = true;
    try f.t.frame();
    try expect(!f.t.frameRequested());
    f.t.ctx.scheduler.reduce_motion = false;
    probe.occluded = true;
    try f.t.frame();
    try f.t.advance(100);
    try expect(!f.t.frameRequested());
    probe.occluded = false;
    probe.compact = true;
    probe.count = 1;
    probe.state = .{};
    try f.t.frame();
    try eq(@as(f32, 48), b.ui.effort_slider.flowCapsuleHeight(true));
    try expectFlowShape(&f, rect(r.right() - 8 - 5.5, r.y + 13 - 5.5, 11, 11), white);
    probe.count = 0;
    try f.t.frame();
    try expectLabel(&f, r, "默认深度", 12, .medium);
    try std.testing.expectError(error.MissingVisibleControl, f.region(FlowProbe.id));
    try f.t.advance(100);
    try expect(!f.t.frameRequested());
}

test "RTX 5070 quick config stages a shared model's agent and effort, cancels or applies both" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    const levels = [_][]const u8{ "low", "high", "ultra" };
    f.state.runtimes = &.{
        .{ .ID = "codex", .Models = &.{ .{ .id = "core-model" }, .{ .id = "shared", .name = "Shared Model", .efforts = &levels, .default_effort = "high" } } },
        .{ .ID = "pi", .Models = &.{.{ .id = "other-cli-id", .resolved_id = "shared", .name = "Shared Model", .efforts = &levels, .default_effort = "high" }} },
    };
    try f.apply(&.{}, false, &.{});
    try f.start();
    const row = modelId("codex", "shared", "");
    const badge = b.w.childId(row, 1);
    const menu = b.w.childId(row, b.id("effort.menu"));
    try f.click(b.id("model.open"));
    try f.click(badge);
    try f.click(b.keyId(menu, "pi"));
    try eq(@as(usize, 0), f.actions.len);
    try f.click(b.w.childId(menu, 2));
    try eq(@as(usize, 0), f.actions.len);
    try f.click(b.keyId(menu, "close"));
    try expect(f.state.compose.picker_open and f.state.compose.picker.row_effort == null);
    try f.click(badge);
    const card = try f.region(b.keyId(menu, "popover"));
    try expectLabel(&f, card, "OpenAI (Codex)", 10.5, .medium);
    try expectLabel(&f, card, "深度推理，适合架构设计与跨文件复杂重构。", 11, .regular);
    // The anchored card can overlap its parent on a narrow display.
    f.t.scale = 2;
    try f.t.frame();
    const narrow = try f.region(b.keyId(menu, "popover"));
    try expect(narrow.x >= 4 and narrow.right() <= f.t.ctx.viewport.right() - 4);
    try expect(narrow.y >= 4 and narrow.bottom() <= f.t.ctx.viewport.bottom() - 4);
    try eq(@as(f32, 262), narrow.w);
    try f.click(b.keyId(menu, "pi"));
    try f.click(b.w.childId(menu, 0));
    try f.click(b.keyId(menu, "apply"));
    try eq(@as(usize, 2), f.actions.len);
    try strings("pi", f.actions[0].select_model.runtime);
    try strings("other-cli-id", f.actions[0].select_model.model);
    try strings("low", f.actions[1].select_effort);
    try expect(!f.state.compose.picker_open and f.state.compose.picker.row_effort == null);
}
test "RTX 5070 composer effort popover commits drag, ticks and arrows, then settles at zero FPS" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    f.state.runtimes = &.{.{ .ID = "codex", .Models = &.{.{ .id = "core-model", .efforts = &.{ "low", "medium", "high", "ultra" }, .default_effort = "high" }} }};
    var thread = threads[0];
    thread.Effort = "medium";
    try f.applyData(.{ .Projects = &projects, .Threads = &.{thread} });
    try f.start();
    const pill = try f.region(b.id("composer.effort"));
    try eq(@as(f32, 26), pill.h);
    try expectLabel(&f, pill, "中", 11, .medium);
    try f.click(b.id("model.open"));
    try f.click(b.id("composer.effort"));
    try expect(f.state.compose.effort_open and !f.state.compose.picker_open);
    try f.click(b.id("model.open"));
    try expect(f.state.compose.picker_open and !f.state.compose.effort_open);
    try f.click(b.id("composer.effort"));
    try f.t.advance(260);
    const id = b.id("effort.menu");
    const popup = try f.region(b.keyId(id, "popover"));
    try eq(@as(f32, 276), popup.w);
    try expectLabel(&f, popup, "思考深度", 10.5, .medium);
    try expect(popup.bottom() <= pill.y);
    try expect(hasGlass(&f, popup));
    try f.click(b.id("composer.effort"));
    try expect(!f.state.compose.effort_open);
    try f.click(b.id("composer.effort"));
    try f.t.advance(260);
    try f.click(b.w.childId(id, 0));
    try strings("low", (try f.one()).select_effort);
    const rail = try f.region(id);
    const min_x = rail.x + 11;
    const y = rail.y + rail.h / 2;
    try f.t.mouseDown(min_x, y);
    try f.t.frame();
    try f.t.moveMouse(popup.right() + 8, popup.y - 3);
    try f.t.frame();
    try strings("ultra", (try f.one()).select_effort);
    try f.t.mouseUp(popup.right() + 8, popup.y - 3);
    try f.t.frame();
    try eq(@as(usize, 0), f.actions.len);
    try expect(f.state.compose.effort_open);
    try expectLabel(&f, try f.region(b.id("composer.effort")), "Ultra", 11, .medium);
    try f.click(b.w.childId(id, 1));
    try strings("medium", (try f.one()).select_effort);
    try f.t.keyDown(.right, .{});
    try f.t.frame();
    try strings("high", (try f.one()).select_effort);
    try f.t.moveMouse(2, 2);
    for (0..120) |_| try f.t.advance(16);
    try expect(f.state.compose.effort_open and !f.t.frameRequested());
    try eq(@as(u32, 0), f.t.lastStats().draw_calls);
    try f.escape();
    try expect(!f.state.compose.effort_open);
    try f.click(b.id("composer.effort"));
    try f.t.click(2, 2);
    try f.t.frame();
    try expect(!f.state.compose.effort_open);
    f.state.runtimes = &.{.{ .ID = "codex", .Models = &.{.{ .id = "core-model", .efforts = &.{"low"} }} }};
    try f.t.frame();
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("composer.effort")));
}

test "titlebar quota visibility uses the window width and reserves the dock slot" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.quotas = &.{.{ .provider_id = "codex", .quota = .{ .buckets = &.{.{ .window_minutes = 300, .used_percent = 22 }} } }};
    try f.apply(&.{}, false, &.{});
    try f.start();
    const bottom = try f.region(b.id("drawer.toggle"));
    const right = try f.region(b.id("workspace.toggle"));
    try eq(@as(f32, 4), right.x - bottom.right());
    try eq(@as(f32, 56), right.right() - bottom.x);
    f.t.scale = 1.5; // 1440 device pixels = 960 logical pixels.
    try f.t.frame();
    _ = try f.region(b.id("hud.open"));
    f.t.scale = 1.6;
    try f.t.frame();
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("hud.open")));
    f.state.mode = .board;
    try f.t.frame();
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("drawer.toggle")));
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("workspace.toggle")));
}

test "titlebar actions, DIP exclusions, theme origin and idle-only backend update in Chinese" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    f.store.outdated_version = true;
    f.store.daemon = try b.p.parse(b.p.ConnectInfo, a, "{\"Backend\":\"kephal\",\"BuildID\":\"daemon:1:2\"}");
    f.state.language = .zh_CN;
    f.state.quotas = &.{.{ .provider_id = "codex", .quota = .{ .buckets = &.{.{ .window_minutes = 300, .used_percent = 22 }} } }};
    try f.apply(&view_rows, false, &.{});
    try f.start();
    f.t.scale = 1.5;
    try f.t.frame();
    const desk = try f.region(b.w.childId(b.id("cli.switch"), 0));
    try expectLabel(&f, desk, "桌面", 11.5, b.weight(640));
    try expect(desk.h == 23);
    try f.click(b.w.childId(b.id("cli.switch"), 1));
    try eq(b.Surface.cli, (try f.one()).set_surface);
    try f.click(b.id("hud.open"));
    try expect((try f.one()) == .refresh_quotas);
    try f.click(b.id("quota.cockpit"));
    try expect((try f.one()) == .open_usage_settings);
    try f.click(b.id("drawer.toggle"));
    try expect((try f.one()) == .toggle_drawer);
    try f.click(b.id("workspace.toggle"));
    try expect((try f.one()) == .toggle_workspace_pane);
    f.t.scale = 1;
    try f.t.frame();
    try eq(rect(1392, 16, 32, 28), try f.region(b.id("close")));
    const bar = rect(10, 10, 1420, 40);
    try expectLabel(&f, bar, "Kephal", 14, b.weight(660));
    try expectFontLabel(&f, bar, "main", 11.5, b.weight(560), true);
    try f.click(b.id("branch.picker"));
    try expect((try f.one()) == .refresh_branches);
    try f.t.advance(200);
    try f.escape();
    try f.t.advance(60);
    try expect(b.w.popoverMounted(f.t.ctx, b.id("branch.pop")));
    try expect(f.t.ctx.layout.focus_trap == null);
    try f.t.advance(100);
    try expect(!b.w.popoverMounted(f.t.ctx, b.id("branch.pop")));
    var branchless = projects[0];
    branchless.Branch = "";
    try f.applyData(.{ .Projects = &.{branchless}, .Threads = &threads, .CutoffSeq = 4 });
    f.state.changes = .{ .files = 3, .added = 12, .removed = 7 };
    try f.t.frame();
    try std.testing.expectError(error.MissingRenderedGlyph, expectFontLabel(&f, bar, "main", 11.5, b.weight(560), true));
    const diff = try f.region(b.id("header.changes"));
    try expectLabel(&f, diff, "3 个文件", 11, .medium);
    try expectLabel(&f, diff, "+12", 11, .semibold);
    try expectLabel(&f, diff, "-7", 11, .semibold);
    try f.click(b.id("header.changes"));
    try expect((try f.one()) == .open_changes);
    const tr = try f.region(b.w.childId(b.id("side.utility"), 3));
    const pt = b.Point{ .x = tr.x + 8, .y = tr.y + 9 };
    var excluded = false;
    for (b.titlebarExclusions(&f.state)) |hit| {
        excluded = excluded or hit.contains(.{ .x = 1400, .y = 30 });
        try expect(!hit.contains(pt));
        try expect(!hit.contains(.{ .x = 700, .y = 1 }));
    }
    try expect(excluded);
    try f.t.click(pt.x, pt.y);
    try f.t.frame();
    try eq(b.Point{ .x = tr.x + 16, .y = tr.y + 16 }, (try f.one()).toggle_theme_dark);
    try f.t.ctx.feed(.{ .context = pt });
    try f.t.frame();
    try f.click(b.w.childId(b.id("presets"), 1));
    try eq(b.ui.theme.Preset.nebula, (try f.one()).switch_theme_preset);
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("project.picker")));
    branchless.Name = "";
    branchless.Branch = "main";
    try f.applyData(.{ .Projects = &.{branchless}, .Threads = &threads, .CutoffSeq = 4 });
    try f.t.frame();
    const picker = try f.region(b.id("project.picker"));
    try expectLabel(&f, picker, "打开项目", 12, b.weight(560));
    try f.click(b.id("project.picker"));
    try expect((try f.one()) == .open_project_picker);
    try f.click(b.id("close"));
    try expect((try f.one()) == .close);
    try f.click(b.id("maximize"));
    try expect((try f.one()) == .maximize);
    try f.click(b.id("minimize"));
    try expect((try f.one()) == .minimize);
    try f.click(b.id("restart"));
    try expect((try f.one()) == .restart_daemon);
    f.store.daemon.?.value.ActiveDAGRuns = 1;
    try f.t.frame();
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("restart")));
    f.store.daemon.?.value.ActiveDAGRuns = 0;
    try f.apply(&view_rows, true, &.{});
    try f.t.frame();
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("restart")));
}
test "sidebar resize limits, rail navigation, search, archived filter and thread context actions" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.apply(&.{}, false, &.{});
    try f.start();
    try eq(rect(284, 60, 1146, 830), f.state.stage_rect);
    try eq(@as(f32, 100), f.state.content_rect.y);
    try eq(b.columnWidth(f.state.content_rect) + 12, f.state.compose.dock_rect.w);
    try eq(@as(f32, 42), f.state.stage_rect.bottom() - f.state.compose.dock_rect.bottom());
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("side.search")));
    const footer = try f.region(b.id("side.settings"));
    for (0..4) |i| {
        const item = try f.region(b.w.childId(b.id("side.utility"), i));
        try eq(footer.y + footer.h / 2, item.y + item.h / 2);
        try eq(@as(f32, 32), item.w);
    }
    try f.click(b.id("side.settings"));
    try expect((try f.one()) == .open_settings);
    try f.click(b.w.childId(b.id("side.utility"), 0));
    try expect((try f.one()) == .open_command_palette);
    try f.click(b.w.childId(b.id("side.utility"), 1));
    try expect((try f.one()) == .toggle_workspace_pane);
    try f.click(b.w.childId(b.id("side.utility"), 2));
    try expect(f.state.subagent_drawer.open);
    f.state.subagent_drawer.open = false;
    try f.t.frame();
    try f.click(b.id("side.board"));
    try eq(b.StudioMode.board, (try f.one()).switch_studio_mode);
    f.state.mode = .board;
    try f.t.frame();
    try f.click(b.id("side.board"));
    try eq(b.StudioMode.chat, (try f.one()).switch_studio_mode);
    f.state.mode = .chat;
    try f.t.frame();
    const grip = try f.region(b.id("side.resize"));
    try f.t.mouseDown(grip.x + 2, 250);
    try f.t.moveMouse(420, 250);
    try f.t.mouseUp(420, 250);
    try f.t.frame();
    try eq(@as(f32, 400), f.state.content_rect.x);
    try f.t.mouseDown(393, 250);
    try f.t.moveMouse(180, 250);
    try f.t.mouseUp(180, 250);
    try f.t.frame();
    try eq(@as(f32, 236), f.state.content_rect.x);
    const thread = b.keyId(b.id("sidebar.row"), "t");
    try f.click(b.id("sidebar.toggle"));
    try f.t.advance(32);
    try expect(f.state.content_rect.x > 68 and f.state.content_rect.x < 236);
    try f.t.advance(1500);
    try eq(@as(f32, 68), f.state.content_rect.x);
    try f.click(thread);
    try strings("t", (try f.one()).select_thread.thread);
    try f.click(b.id("sidebar.toggle"));
    try f.t.advance(1500);
    try eq(@as(f32, 236), f.state.content_rect.x);
    try f.t.keyDown(@fromBackingInt('F'), .{ .ctrl = true });
    try f.t.frame();
    _ = try f.region(b.id("side.search"));
    try eq(b.id("side.search"), f.t.ctx.layout.focused.?);
    try f.t.textInput("absent");
    try f.t.frame();
    try std.testing.expectError(error.MissingVisibleControl, f.region(thread));
    try f.t.keyDown(.a, .{ .ctrl = true });
    try f.t.keyDown(.backspace, .{});
    try f.t.frame();
    for (0..3) |i| {
        const tile = try f.region(thread);
        try f.t.ctx.feed(.{ .context = .{ .x = tile.x + 20, .y = tile.y + 8 } });
        try f.t.frame();
        try f.click(b.w.childId(b.id("thread.menu"), i));
        switch (i) {
            0 => {
                try f.click(b.id("rename.input"));
                try f.t.keyDown(.a, .{ .ctrl = true });
                try f.t.textInput("新会话");
                try f.t.keyDown(.enter, .{});
                try f.t.frame();
                try strings("新会话", (try f.one()).rename_thread.Title);
            },
            1 => try strings("t", (try f.one()).archive_thread.ThreadID),
            else => {
                try eq(@as(usize, 0), f.actions.len);
                try f.click(b.id("delete.confirm"));
                try strings("t", (try f.one()).delete_thread.ThreadID);
            },
        }
    }
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("side.archives")));
    try f.applyData(.{ .Projects = &projects, .Threads = &.{ threads[0], .{ .ID = "arch", .ProjectID = "p", .Archived = true, .Title = "Archived thread" } } });
    try f.t.frame();
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("side.archives")));
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.keyId(b.id("sidebar.row"), "arch")));
    _ = try f.region(thread);
}
test "thread menu Delete asks first, sends thread.delete only on confirm and refuses a thread with an active run" {
    var f = try Fixture.init();
    defer f.deinit();
    const two = [_]b.p.Thread{ threads[0], .{ .ID = "busy", .ProjectID = "p", .Title = "Busy thread", .Runtime = "codex" } };
    const busy_run = [_]b.p.Run{.{ .ID = "busy-run", .ThreadID = "busy", .State = "running" }};
    try f.applyData(.{ .Projects = &projects, .Threads = &two, .Runs = &busy_run });
    try f.start();
    const openMenu = struct {
        fn at(fx: *Fixture, thread_id: []const u8) !void {
            const tile = try fx.region(b.keyId(b.id("sidebar.row"), thread_id));
            try fx.t.ctx.feed(.{ .context = .{ .x = tile.x + 20, .y = tile.y + 8 } });
            try fx.t.frame();
        }
    }.at;
    // The menu shows Delete. A click opens the dialog and sends nothing.
    try openMenu(&f, "t");
    try expectShapedLabel(&f, try f.region(b.w.childId(b.id("thread.menu"), 2)), "Delete", .{ .px = 13 });
    try f.click(b.w.childId(b.id("thread.menu"), 2));
    try eq(@as(usize, 0), f.actions.len);
    try expect(f.state.side.delete_confirm_open);
    const dialog = try f.region(b.id("delete.confirm.pop"));
    try expectLabel(&f, dialog, "Permanently delete this session?", 13, .semibold);
    try expectLabel(&f, dialog, "Its messages and history cannot be restored.", 12, .regular);
    // Cancel closes the dialog and sends nothing.
    try f.click(b.id("delete.cancel"));
    try eq(@as(usize, 0), f.actions.len);
    try expect(!f.state.side.delete_confirm_open);
    try f.t.frame();
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("delete.confirm")));
    // Confirm sends thread.delete with the thread id, once.
    try openMenu(&f, "t");
    try f.click(b.w.childId(b.id("thread.menu"), 2));
    try f.click(b.id("delete.confirm"));
    try strings("t", (try f.one()).delete_thread.ThreadID);
    try expect(!f.state.side.delete_confirm_open);
    try f.t.frame();
    try eq(@as(usize, 0), f.actions.len);
    // A thread with an active run gets the stop-first message, no Delete button, and nothing is sent.
    try openMenu(&f, "busy");
    try f.click(b.w.childId(b.id("thread.menu"), 2));
    try eq(@as(usize, 0), f.actions.len);
    try expectLabel(&f, try f.region(b.id("delete.confirm.pop")), "Stop the run before you delete this session.", 12, .regular);
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("delete.confirm")));
    try f.click(b.id("delete.close"));
    try eq(@as(usize, 0), f.actions.len);
    try expect(!f.state.side.delete_confirm_open);
}
test "ask_user submits every selected option with the original approval digest, steer and stop use the current run" {
    var f = try Fixture.init();
    defer f.deinit();
    const approval = b.p.Approval{ .ID = "ask", .ThreadID = "t", .Digest = "v1", .Method = "item/tool/requestUserInput", .State = "pending", .Summary = "{\"questions\":[{\"id\":\"targets\",\"question\":\"Which modules?\",\"multiSelect\":true,\"options\":[{\"label\":\"Core\"},{\"label\":\"UI\"}]},{\"question\":\"When?\",\"options\":[{\"label\":\"Now\"},{\"label\":\"Later\"}]}]}" };
    try f.apply(&.{}, true, &.{approval});
    f.store.connected = true;
    try f.start();
    const key = b.keyId(b.id("ask"), approval.ID);
    const root = b.keyId(key, approval.Digest);
    try f.click(b.keyId(b.keyId(root, "targets"), "UI"));
    try f.click(b.keyId(b.keyId(root, "targets"), "Core"));
    try f.click(b.keyId(root, "next"));
    try f.t.frame();
    try f.click(b.keyId(b.keyId(root, "q-1"), "Now"));
    try f.click(b.keyId(b.keyId(root, "q-1"), "Later"));
    try f.click(b.keyId(root, "submit"));
    const answer = (try f.one()).answer_ask_user;
    try strings("ask", answer.ID);
    try strings("v1", answer.Digest);
    try strings("answer:{\"targets\":[\"Core\",\"UI\"],\"q-1\":[\"Later\"]}", answer.Decision);
    try f.click(b.keyId(root, "decline"));
    try strings("decline", (try f.one()).decide_approval.Decision);
    f.state.compose.send_on_enter = false;
    try f.click(b.id("composer.editor"));
    try f.t.textInput("第一行");
    try f.t.keyDown(.enter, .{});
    try f.t.textInput("继续");
    try f.t.frame();
    try strings("第一行\n继续", f.state.compose.draft().editor.text());
    try eq(@as(usize, 0), f.actions.len);
    try f.t.keyDown(.z, .{ .ctrl = true });
    try f.t.frame();
    try strings("第一行\n", f.state.compose.draft().editor.text());
    try f.t.keyDown(.y, .{ .ctrl = true });
    try f.t.frame();
    try f.t.keyDown(.enter, .{ .ctrl = true });
    try f.t.frame();
    const steer = (try f.one()).steer_run;
    try strings("run", steer.RunID);
    try strings("第一行\n继续", steer.Text);
    try f.click(b.id("stop"));
    try strings("run", (try f.one()).cancel_run.RunID);
}
test "rich timeline lays out all heading levels, callouts, table cells, task nesting, links and Mermaid" {
    var f = try Fixture.init();
    defer f.deinit();
    const src = "# One\n## Two\n### Three\n#### Four\n##### Five\n###### Six\n\n[Reference](https://example.org/guide)\n\n" ++
        "> Quote\n\n> [!NOTE]\n> Note\n\n> [!TIP]\n> Tip\n\n> [!IMPORTANT]\n> Important\n\n> [!WARNING]\n> Warning\n\n> [!CAUTION]\n> Caution\n\n" ++
        "- [x] Parent\n  - [ ] Child\n\n| File | Status |\n| :--- | ---: |\n| 渲染 | **OK** |\n\n```mermaid\ngraph TD\n  A --> B\n```";
    const entry = b.p.Entry{ .ID = "rich", .Seq = 1, .Kind = "assistant", .Text = src };
    try f.apply(&.{entry}, false, &.{});
    try f.start();
    const key = b.chat.entryKey("t", entry);
    const doc = &f.state.timeline.docs.getPtr(key).?.doc;
    var calls: [5]bool = @splat(false);
    var heads: [6]bool = @splat(false);
    var table = false;
    var nested = false;
    var mermaid: ?usize = null;
    var link: u64 = 0;
    for (doc.blocks, 0..) |block, i| {
        if (block.alert) |alert| calls[@backingInt(alert)] = true;
        if (block.kind == .heading) heads[block.level - 1] = true;
        if (block.kind == .table) table = block.cells.len() == 4;
        if (block.kind == .list_item and block.indent_depth > 0 and block.task == .unchecked) nested = true;
        if (block.is_mermaid) mermaid = i;
        for (block.spans.slice(doc.spans), block.spans.start..) |span, si| if (span.url != null) {
            link = b.w.childId(b.w.childId(b.w.childId(key, i), si), 0);
        };
    }
    for (calls) |present| try expect(present);
    for (heads) |present| try expect(present);
    try expect(table and nested);
    try f.click(b.w.childId(b.w.childId(key, mermaid.?), b.id("copy")));
    try strings("graph TD\n  A --> B\n", (try f.one()).copy_text);
    try f.t.trackpad(1000, 240, -5000);
    try f.t.endTrackpad(false);
    try f.t.frame();
    try f.click(link);
    try strings("https://example.org/guide", (try f.one()).open_link);
}

test "provider rail, canonical thread selection, real efforts and custom models on the live picker" {
    const models = @import("model_catalog.zig");
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    f.t.ctx.palette = b.ui.theme.palette(.spring_missive, false);
    const levels = [_][]const u8{ "low", "medium", "high", "xhigh" };
    const ids = [_][]const u8{ "codex", "agy", "dim", "pi" };
    const providers = [_]b.p.RuntimeInfo{
        .{ .ID = "pi", .Name = "Pi Coding Agent", .Models = &.{.{ .id = "pi-chat", .name = "Pi Chat" }} },
        .{ .ID = "dim", .Name = "DimAgent", .Models = &.{.{ .id = "dim-chat", .name = "Dim Chat", .efforts = &levels, .default_effort = "medium" }} },
        .{ .ID = "claude", .Name = "Claude Code" },
        .{ .ID = "agy", .Name = "Antigravity", .Models = &.{.{ .id = "gemini-4-neon", .name = "Gemini 4 Neon", .efforts = &levels, .default_effort = "medium", .context_window = .{ .default = 1_000_000 } }} },
        .{ .ID = "codex", .Name = "OpenAI", .Models = &.{.{ .id = "core-model", .name = "Core" }} },
    };
    f.state.runtimes = &providers;
    f.store.settings = try b.p.parse(b.p.SettingsState, a,
        \\{"settings":{"model_providers":[{"id":"custom-service","name":"Custom service","enabled":true,"agents":["Claude Code"],"models":[{"id":"custom","name":"My deployment","enabled":true}]}]}}
    );
    var thread = threads[0];
    thread.Runtime = "AGY";
    thread.Model = "gemini-4-neon";
    thread.Effort = "xhigh";
    thread.ProviderID = "native-session-034";
    try f.applyData(.{ .Projects = &projects, .Threads = &.{thread} });
    try f.start();
    const dock = try f.region(b.id("model.open"));
    try expectLabel(&f, dock, "Gemini 4 Neon", 11.5, .medium);
    try f.t.keyDown(@fromBackingInt('M'), .{ .ctrl = true });
    try f.t.frame();
    try f.t.advance(260);
    const pop = try f.region(b.id("model.pop"));
    try expect(try checkPixels(&f, modelId("agy", "gemini-4-neon", "")) >= 3);
    for (ids) |id| {
        const rail_key = models.Catalog.groupKey(id, false);
        const icon = try f.region(rail_key);
        try expect(icon.x >= pop.x and icon.right() <= pop.x + 48);
        try f.click(rail_key);
    }
    try std.testing.expectError(error.MissingVisibleControl, f.region(models.Catalog.groupKey("claude", false)));
    const gem = modelId("agy", "gemini-4-neon", "");
    const dim = modelId("dim", "dim-chat", "");
    try f.click(models.Catalog.groupKey("agy", false));
    _ = try f.region(gem);
    try std.testing.expectError(error.MissingVisibleControl, f.region(dim));
    try expect(try checkPixels(&f, gem) >= 3);
    const effort = try f.region(b.w.childId(gem, 1));
    try expect(effort.w >= 24 + try b.textWidth(f.t.ctx, "极高", 11.5, .medium));
    try f.click(b.w.childId(gem, 1));
    try f.t.advance(260);
    const menu = b.w.childId(gem, b.id("effort.menu"));
    const card = try f.region(b.keyId(menu, "popover"));
    try eq(@as(f32, 262), card.w);
    try expect((card.right() <= pop.x or card.x >= pop.right()) and card.x >= 0 and card.right() <= f.t.ctx.viewport.right() and card.bottom() <= f.t.ctx.viewport.bottom());
    try expect(hasGlass(&f, card));
    try expectLabel(&f, card, "Gemini 4 Neon", 12, b.weight(640));
    try expectLabel(&f, card, "AGY", 10, .regular);
    try expectLabel(&f, card, "当前生效", 10.5, .medium);
    try expectLabel(&f, card, "完成", 11, .medium);
    for (levels, [_][]const u8{ "低", "中", "高", "极高" }, 0..) |level, zh, i| {
        try strings(zh, models.effortLabel(&f.state, level));
        const option = try f.region(b.w.childId(menu, i));
        try expectLabel(&f, option, zh, 11.5, .medium);
        try expect(option.w >= 8 + try b.textWidth(f.t.ctx, zh, 11, .medium));
    }
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.w.childId(menu, 4)));
    try f.click(b.w.childId(menu, 2));
    try strings("high", (try f.one()).select_effort);
    try f.click(b.keyId(menu, "done"));
    try expect(f.state.compose.picker_open and f.state.compose.picker.row_effort == null);
    try f.click(b.w.childId(gem, 0));
    try expect((try f.one()).set_favorite_model.favorite);
    try f.click(b.id("rail.favorites"));
    _ = try f.region(gem);
    try eq(@as(usize, 2), f.state.compose.model_list.itemCount());
    try f.click(models.Catalog.groupKey("dim", false));
    try expect(try checkPixels(&f, dim) == 0);
    try f.click(b.w.childId(dim, 1));
    const dim_menu = b.w.childId(dim, b.id("effort.menu"));
    const apply_button = b.keyId(dim_menu, "apply");
    try expectLabel(&f, try f.region(apply_button), "使用此配置", 11, .medium);
    try f.click(b.w.childId(dim_menu, 2));
    try eq(@as(usize, 0), f.actions.len);
    try f.click(b.w.childId(dim_menu, 1));
    try eq(@as(usize, 0), f.actions.len);
    try f.click(apply_button);
    try eq(@as(usize, 2), f.actions.len);
    try strings("dim", f.actions[0].select_model.runtime);
    try strings("medium", f.actions[1].select_effort);
    try expect(!f.state.compose.picker_open);
    try f.click(b.id("model.open"));
    try f.t.advance(260);
    try expect(try checkPixels(&f, dim) >= 3);
    try f.click(b.id("rail.recent"));
    _ = try f.region(gem);
    _ = try f.region(dim);
    try f.click(b.id("rail.all"));
    try f.click(b.id("model.search"));
    try f.t.textInput("custom service");
    try f.t.frame();
    try f.click(modelId("claude", "custom-service/custom", "custom-service"));
    const custom = (try f.one()).select_model;
    try strings("claude", custom.runtime);
    try strings("custom-service", custom.provider);
    try strings("custom-service/custom", custom.model);
    try f.click(b.id("model.open"));
    try f.click(models.Catalog.groupKey("dim", false));
    try f.click(dim);
    try eq(@as(usize, 2), f.actions.len);
    try strings("dim", f.actions[0].select_model.runtime);
    try strings("medium", f.actions[1].select_effort);
    try f.click(b.id("model.open"));
    try f.click(b.id("rail.add"));
    try eq(b.StudioMode.models, (try f.one()).switch_studio_mode);
    try expect(!f.state.compose.picker_open);
    f.state.workspace_open = true;
    f.state.mode = .models;
    try f.t.advance(320);
    try eq(@as(usize, 0), f.actions.len);
    try expect(f.state.workspace_rect.w > 0 and f.state.workspace_rect.x == f.state.stage_rect.right() + 10);
    try f.click(b.id("studio.back"));
    try eq(b.StudioMode.chat, (try f.one()).switch_studio_mode);
    f.t.scale = 2;
    try f.t.advance(1500);
    try eq(@as(f32, 68), f.state.stage_rect.x);
    try eq(f.state.stage_rect.y, f.state.workspace_rect.y);
    try eq(f.state.stage_rect.right() + 10, f.state.workspace_rect.x);
    try f.click(b.id("sidebar.toggle"));
    try f.t.advance(1500);
    try eq(@as(f32, 284), f.state.stage_rect.x);
    try eq(f.state.stage_rect.right() + 10, f.state.workspace_rect.x);
}

test "RTX 5070 chronological tool segment expands into flat inspectable steps between history and prose" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    const states = [_][]const u8{ "completed", "inProgress", "running", "failed", "error", "pending", "queued", "waiting" };
    const expected = [_][]const u8{ "已完成", "进行中", "进行中", "失败", "失败", "等待中", "等待中", "等待中" };
    var rows: [states.len + 1]b.p.Entry = undefined;
    for (states, 0..) |status, i| rows[i] = .{
        .Seq = @intCast(i + 1),
        .Kind = "tool",
        .Title = "read_file",
        .Text = "{\"Arguments\":{\"path\":\"src/main.zig\"}}\nTool output",
        .OutputHead = "inspection output",
        .Status = status,
    };
    rows[states.len] = .{ .Seq = 9, .Kind = "assistant", .Text = "Answer with **emphasis**." };
    try f.apply(&rows, false, &.{});
    f.store.has_older = true;
    try f.start();
    const group = b.chat.entryKey("t", rows[0]);
    const strip = try f.region(group);
    try eq(@as(f32, 26), strip.h);
    try eq(@as(usize, 2), f.state.timeline.segments.items.len);
    try expectShapedLabel(&f, strip, "调用了 8 个工具", .{ .px = 12.5, .weight = b.weight(450), .tnum = true });
    try f.click(group);
    for (rows[0..states.len], expected, 0..) |e, zh, i| {
        const tile = try f.region(b.w.childId(b.chat.entryKey("t", e), b.id("trace.step")));
        try eq(@as(f32, 28), tile.h);
        try eq(strip.bottom() + 28 * b.num(i), tile.y);
        try expectLabel(&f, tile, zh, 12, .regular);
        try expectLabel(&f, tile, "src/main.zig", 12.5, .regular);
    }
    try f.click(b.w.childId(group, b.id("trace.step")));
    try expectFontLabel(&f, f.state.content_rect, "inspection output", 12.5, .regular, true);
    try f.click(group);
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.w.childId(group, b.id("trace.step"))));
    try expectLabel(&f, try f.region(b.id("chat.history")), "加载更早消息", 12.5, .medium);
    try f.click(b.id("chat.history"));
    try expect(!f.state.timeline.list.following_bottom and f.state.timeline.list.scroll_y < 1);
    f.store.loading_older = true;
    try f.t.frame();
    try expectLabel(&f, try f.region(b.id("chat.history")), "正在加载…", 12.5, .medium);
    const copy = b.w.childId(b.chat.entryKey("t", rows[states.len]), b.id("message.copy"));
    const button = try f.region(copy);
    try f.t.moveMouse(button.x + 3, button.y + 4);
    try f.t.frame();
    try expectLabel(&f, f.state.content_rect, "emphasis", 15, .semibold);
    try f.click(copy);
    try strings(rows[states.len].Text, (try f.one()).copy_text);
}

test "parallel tool rows blend their own verbs and badges without shifting or restarting on output" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    f.store.connected = true;
    f.state.auto_fold = true;
    var rows = [_]b.p.Entry{
        .{ .Seq = 1, .Kind = "input", .RunID = "run", .Text = "Build" },
        .{ .Seq = 2, .Kind = "tool", .RunID = "run", .Title = "shell", .Text = "{\"cmd\":\"zig build\"}", .Status = "queued" },
        .{ .Seq = 3, .Kind = "tool", .RunID = "run", .Title = "Edit", .Text = "{\"file_path\":\"/repo/app.js\",\"old_string\":\"a\",\"new_string\":\"b\"}", .Status = "running" },
        .{ .Seq = 4, .Kind = "tool", .RunID = "run", .Title = "shell", .Text = "git status", .Status = "running" },
    };
    try f.apply(&rows, true, &.{});
    try f.start();
    try f.t.advance(400);
    const shell = b.w.childId(b.chat.entryKey("t", rows[1]), b.id("trace.step"));
    const edit = b.w.childId(b.chat.entryKey("t", rows[2]), b.id("trace.step"));
    const other = b.w.childId(b.chat.entryKey("t", rows[3]), b.id("trace.step"));
    const tile = try f.region(shell);
    const edit_tile = try f.region(edit);
    try expectLabel(&f, tile, "等待中", 12, .regular);
    rows[1].Status = "in_progress";
    try f.apply(&rows, true, &.{});
    try f.t.frame();
    try f.t.advance(96);
    try expectLabel(&f, tile, "等待中", 12, .regular);
    try expectLabel(&f, tile, "进行中", 12, .regular);
    try f.t.advance(120);
    try std.testing.expectError(error.MissingRenderedGlyph, expectLabel(&f, tile, "等待中", 12, .regular));
    rows[1].Status = "completed";
    rows[2].Status = "failed";
    try f.apply(&rows, true, &.{});
    try f.t.frame();
    try expectLabel(&f, tile, "进行中", 12, .regular);
    try std.testing.expectError(error.MissingRenderedGlyph, expectLabel(&f, tile, "已完成", 12, .regular));
    try f.t.advance(96);
    try eq(tile, try f.region(shell));
    try eq(edit_tile, try f.region(edit));
    try expectLabel(&f, tile, "进行中", 12, .regular);
    try expectLabel(&f, tile, "已完成", 12, .regular);
    try expectLabel(&f, tile, "已执行", 12.5, .regular);
    try expectLabel(&f, tile, "zig build", 12.5, .regular);
    try expectLabel(&f, edit_tile, "失败", 12, .regular);
    try expectLabel(&f, edit_tile, "进行中", 12, .regular);
    try std.testing.expectError(error.MissingRenderedGlyph, expectLabel(&f, try f.region(other), "已完成", 12, .regular));
    rows[1].Status = "done";
    rows[1].Text = "{\"cmd\":\"zig build\"}\nBuild finished";
    rows[2].Status = "error";
    rows[3].Status = "cancelled";
    try f.apply(&rows, true, &.{});
    try f.t.frame();
    try f.t.advance(120);
    for ([_]b.R{ tile, edit_tile }) |r| try std.testing.expectError(error.MissingRenderedGlyph, expectLabel(&f, r, "进行中", 12, .regular));
    try expectLabel(&f, tile, "已完成", 12, .regular);
    try expectLabel(&f, edit_tile, "失败", 12, .regular);
    try expectLabel(&f, try f.region(other), "已中止", 12, .regular);
    try expectLabel(&f, try f.region(other), "进行中", 12, .regular);
    try f.t.advance(120);
    try std.testing.expectError(error.MissingRenderedGlyph, expectLabel(&f, try f.region(other), "进行中", 12, .regular));
}

test "custom tool phases survive snapshots and a folded row reopens at its final state" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .en;
    f.store.connected = true;
    f.state.auto_fold = true;
    var rows = [_]b.p.Entry{
        .{ .Seq = 1, .Kind = "tool", .RunID = "run", .Title = "shell", .Text = "{\"cmd\":\"zig build\"}", .Status = "Preparing" },
    };
    try f.apply(&rows, true, &.{});
    try f.start();
    try f.t.advance(360);
    const group = b.chat.entryKey("t", rows[0]);
    const key = b.w.childId(group, b.id("trace.step"));
    const tile = try f.region(key);
    try expectLabel(&f, tile, "Preparing", 12, .regular);
    rows[0].Status = "Compiling";
    try f.apply(&rows, true, &.{});
    try f.t.frame();
    try f.t.advance(100);
    try expectLabel(&f, tile, "Preparing", 12, .regular);
    try expectLabel(&f, tile, "Compiling", 12, .regular);
    try f.t.advance(120);
    rows[0].Status = "running";
    try f.apply(&rows, true, &.{});
    try f.t.frame();
    try f.t.advance(96);
    try expectLabel(&f, tile, "Compiling", 12, .regular);
    try expectLabel(&f, tile, "In progress", 12, .regular);
    try f.t.advance(160);
    try f.click(group);
    try f.t.advance(410);
    try std.testing.expectError(error.MissingVisibleControl, f.region(key));
    rows[0].Status = "completed";
    try f.apply(&rows, true, &.{});
    try f.t.frame();
    try f.click(group);
    try f.t.advance(120);
    try expectLabel(&f, tile, "Completed", 12, .regular);
    try std.testing.expectError(error.MissingRenderedGlyph, expectLabel(&f, tile, "In progress", 12, .regular));
}

test "tool pause reverses in place and reduced motion settles without replay" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    f.store.connected = true;
    f.state.auto_fold = true;
    var rows = [_]b.p.Entry{
        .{ .Seq = 1, .Kind = "tool", .RunID = "run", .Title = "read_file", .Status = "running" },
    };
    try f.apply(&rows, true, &.{});
    try f.start();
    try f.t.advance(360);
    const key = b.w.childId(b.chat.entryKey("t", rows[0]), b.id("trace.step"));
    const tile = try f.region(key);
    rows[0].Status = "paused";
    try f.apply(&rows, true, &.{});
    try f.t.frame();
    try f.t.advance(64);
    try expectLabel(&f, tile, "已暂停", 12, .regular);
    const before = try f.t.readbackBGRA(a);
    defer a.free(before);
    rows[0].Status = "running";
    try f.apply(&rows, true, &.{});
    try f.t.frame();
    try expectLabel(&f, tile, "已暂停", 12, .regular);
    const after = try f.t.readbackBGRA(a);
    defer a.free(after);
    try eq(try signature(f.t, before, tile), try signature(f.t, after, tile));
    try f.t.advance(80);
    try std.testing.expectError(error.MissingRenderedGlyph, expectLabel(&f, tile, "已暂停", 12, .regular));
    rows[0].Status = "skipped";
    f.t.ctx.scheduler.reduce_motion = true;
    try f.apply(&rows, true, &.{});
    try f.t.frame();
    f.t.ctx.scheduler.reduce_motion = false;
    try f.t.advance(60);
    try expectLabel(&f, tile, "已跳过", 12, .regular);
    try std.testing.expectError(error.MissingRenderedGlyph, expectLabel(&f, tile, "进行中", 12, .regular));
}

test "live calls rise individually, stagger a batch and never replay on status updates" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    f.state.auto_fold = true;
    var rows = [_]b.p.Entry{
        .{ .Seq = 1, .Kind = "input", .RunID = "run", .Text = "Check files" },
        .{ .Seq = 2, .Kind = "tool", .RunID = "run", .Title = "shell", .Text = "git status", .Status = "running" },
        .{ .Seq = 3, .Kind = "tool", .RunID = "run", .Title = "read_file", .Status = "completed" },
        .{ .Seq = 4, .Kind = "tool", .RunID = "run", .Title = "shell", .Text = "git diff", .Status = "running" },
        .{ .Seq = 5, .Kind = "tool", .RunID = "run", .Title = "shell", .Text = "git log", .Status = "running" },
    };
    try f.apply(rows[0..1], true, &.{});
    try f.start();
    for (0..20) |_| try f.t.advance(16);
    const s = &f.state.timeline;
    const group = b.chat.entryKey("t", rows[1]);
    const first = b.w.childId(group, b.id("trace.step"));
    const second = b.w.childId(b.chat.entryKey("t", rows[2]), b.id("trace.step"));
    const third = b.w.childId(b.chat.entryKey("t", rows[3]), b.id("trace.step"));
    try f.apply(rows[0..2], true, &.{});
    try f.t.frame();
    const initial = s.row_heights.get(group).?;
    try expect(s.tool_arrivals.contains(first));
    for (0..6) |_| try f.t.advance(16);
    const lifting = s.row_heights.get(group).?;
    try std.testing.expectError(error.MissingVisibleControl, f.region(first));
    for (0..16) |_| try f.t.advance(16);
    const single = s.row_heights.get(group).?;
    try expect(initial < lifting and lifting < single);
    const top = (try f.region(first)).y;
    rows[1].Status = "completed";
    try f.apply(rows[0..4], true, &.{});
    try f.t.frame();
    try eq(single, s.row_heights.get(group).?);
    try expect(!s.tool_arrivals.contains(first));
    try expect(s.tool_arrivals.get(second).?.at < s.tool_arrivals.get(third).?.at);
    for (0..6) |_| try f.t.advance(16);
    const partial = s.row_heights.get(group).?;
    try expect(partial > single and partial < single + 56);
    try eq(top, (try f.region(first)).y);
    for (0..18) |_| try f.t.advance(16);
    try eq(single + 56, s.row_heights.get(group).?);
    try eq(top + 28, (try f.region(second)).y);
    try eq(top + 56, (try f.region(third)).y);
    rows[3].Status = "completed";
    try f.apply(rows[0..4], true, &.{});
    try f.t.frame();
    try eq(@as(usize, 0), s.tool_arrivals.count());
    f.t.ctx.scheduler.reduce_motion = true;
    try f.apply(&rows, true, &.{});
    try f.t.frame();
    try eq(@as(usize, 0), s.tool_arrivals.count());
    try eq(single + 84, s.row_heights.get(group).?);
}

test "live tool group and command output reveal progressively, reverse and respect reduced motion" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.auto_fold = false;
    var rows: [7]b.p.Entry = undefined;
    for (&rows, 0..) |*entry, i| entry.* = .{
        .Seq = @intCast(i + 1),
        .Kind = "tool",
        .RunID = "run",
        .Title = "shell",
        .Text = "git status",
        .OutputHead = "line 1\nline 2\nline 3\nline 4\nline 5\nline 6",
        .Status = if (i == 6) "running" else "completed",
    };
    try f.apply(&rows, true, &.{});
    f.store.connected = true;
    try f.start();
    for (0..20) |_| try f.t.advance(16);
    const group = b.chat.entryKey("t", rows[0]);
    const first = b.w.childId(group, b.id("trace.step"));
    const next = b.w.childId(b.chat.entryKey("t", rows[1]), b.id("trace.step"));
    const closed = f.state.timeline.row_heights.get(group).?;
    try f.click(group);
    for (0..3) |_| try f.t.advance(16);
    const during = f.state.timeline.row_heights.get(group).?;
    try expect(during > closed and during < closed + 7 * 28);
    try std.testing.expectError(error.MissingVisibleControl, f.region(next));
    for (0..20) |_| try f.t.advance(16);
    const top = (try f.region(first)).y;
    const base = (try f.region(next)).y;
    try eq(top + 28, base);

    // Coalesce the first click with the first frame after a long idle period.
    const tile = try f.region(first);
    try f.t.click(tile.x + 10, tile.y + 10);
    try f.t.advance(2000);
    try eq(base, (try f.region(next)).y);
    for (0..3) |_| try f.t.advance(16);
    const opening = (try f.region(next)).y;
    try expect(opening > base);
    try eq(top, (try f.region(first)).y);
    for (0..16) |_| try f.t.advance(16);
    const full = (try f.region(next)).y;
    try expect(full > opening);
    try expectFontLabel(&f, f.state.content_rect, "line 1", 12.5, .regular, true);
    try f.click(first);
    for (0..5) |_| try f.t.advance(16);
    const closing = (try f.region(next)).y;
    try expect(closing > base and closing < full);
    try f.click(first);
    for (0..2) |_| try f.t.advance(16);
    const reversed = (try f.region(next)).y;
    try expect(reversed > closing and reversed < full);
    for (0..18) |_| try f.t.advance(16);
    try eq(full, (try f.region(next)).y);
    try f.click(first);
    for (0..16) |_| try f.t.advance(16);
    try eq(base, (try f.region(next)).y);
    try expect(!f.state.timeline.inspected.contains(first));

    f.t.ctx.scheduler.reduce_motion = true;
    try f.click(first);
    try eq(full, (try f.region(next)).y);
    try f.click(first);
    try eq(base, (try f.region(next)).y);
}

test "a streamed trace stays together across telemetry and uses the active step and run" {
    var f = try Fixture.init();
    defer f.deinit();
    const rows = [_]b.p.Entry{
        .{ .Seq = 1, .Kind = "reasoning", .RunID = "run", .Text = "Plan", .Status = "completed" },
        .{ .Seq = 2, .Kind = "usage", .Text = "{}" },
        .{ .Seq = 3, .Kind = "assistant", .RunID = "run" },
        .{ .Seq = 4, .Kind = "subagent", .Title = "delegate_task", .RunID = "run", .Status = "running" },
        .{ .Seq = 5, .Kind = "tool", .Title = "read_file", .RunID = "run", .Status = "completed" },
        .{ .Seq = 6, .Kind = "assistant", .Text = "Finished reading." },
        .{ .Seq = 7, .Kind = "tool", .Title = "read_file", .Text = "{\"Arguments\":{\"path\":\"desktop.zig\"}}" },
    };
    try f.apply(rows[0..5], true, &.{});
    try f.start();
    const strip = try f.region(b.chat.entryKey("t", rows[3]));
    try eq(@as(f32, 26), strip.h);
    try expectLabel(&f, strip, "Waiting for subagent", 12.5, b.weight(450));
    try expectShapedLabel(&f, strip, "2 tool calls", .{ .px = 11.5, .weight = .medium, .tnum = true });
    try expectLabel(&f, try f.region(b.id("trace.stop")), "Interrupt", 11.5, .medium);
    try eq(@as(usize, 2), f.state.timeline.segments.items[2].calls);
    try f.click(b.id("trace.stop"));
    try strings("run", (try f.one()).cancel_run.RunID);
    try f.apply(&rows, false, &.{});
    try f.t.frame();
    const last = try f.region(b.chat.entryKey("t", rows[6]));
    try expectShapedLabel(&f, last, "1 tool call", .{ .px = 12.5, .weight = b.weight(450), .tnum = true });
    try eq(@as(usize, 3), f.state.timeline.segments.items.len);
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("trace.stop")));
}

test "folding and adding a thread target the hovered project and preserve the active thread" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.applyData(.{
        .Projects = &.{ projects[0], .{ .ID = "other", .Name = "Second project", .HasChanges = true } },
        .Threads = &.{ threads[0], .{ .ID = "other-chat", .ProjectID = "other", .Title = "Other chat" } },
    });
    try f.start();
    const header = b.keyId(b.id("side.project"), "other");
    const thread = b.keyId(b.id("sidebar.row"), "other-chat");
    const add = b.w.childId(header, 1);
    const tile = try f.region(header);
    try f.t.moveMouse(tile.x + 6, tile.y + 8);
    try f.t.frame();
    try f.click(add);
    try strings("other", (try f.one()).new_thread);
    try f.click(header);
    try f.t.advance(300);
    try std.testing.expectError(error.MissingVisibleControl, f.region(thread));
    try strings("t", f.store.active_thread);
    try f.click(header);
    try f.t.advance(300);
    _ = try f.region(thread);
}

test "live tail deltas match a full regroup and preserve historical receipts" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    const rows = [_]b.p.Entry{
        .{ .ID = "q", .Seq = 1, .RunID = "old", .Kind = "input", .Text = "first" },
        .{ .ID = "r", .Seq = 2, .RunID = "old", .Kind = "assistant", .Text = "done" },
        .{ .ID = "receipt", .Seq = 3, .RunID = "old", .Kind = "usage", .Text = "{\"output_tokens\":3}" },
        .{ .ID = "next", .Seq = 4, .RunID = "run", .Kind = "input", .Text = "second" },
        .{ .ID = "tool", .Seq = 5, .RunID = "run", .Kind = "tool", .Title = "read", .Status = "running" },
    };
    try f.apply(&rows, true, &.{});
    try f.start();
    const s = &f.state.timeline;
    const updates = [_]b.p.Entry{
        .{ .ID = "tool", .Seq = 5, .RunID = "run", .Kind = "tool", .Title = "read", .Status = "completed" },
        .{ .ID = "edit", .Seq = 6, .RunID = "run", .Kind = "tool", .Title = "fileChange", .Status = "running" },
        .{ .ID = "reply", .Seq = 7, .RunID = "run", .Kind = "assistant", .Text = "streaming" },
        .{ .ID = "r", .Seq = 2, .RunID = "old", .Kind = "assistant", .Text = "corrected" },
    };
    for (updates, 0..) |update, i| {
        try f.t.advance(600);
        const before = f.store.dirty_chat;
        try f.applyData(.{ .Projects = &projects, .Threads = &threads, .Runs = &runs, .TimelineDelta = true, .CutoffSeq = @intCast(6 + i), .Timeline = &.{update} });
        if (i == 3) try expect(f.store.tail_delta_from == null) else try eq(before, f.store.tail_delta_from.?);
        try f.t.advance(2);
        try eq(2, s.usage.get(1).?);
        const copy = try a.dupe(@TypeOf(s.segments.items[0]), s.segments.items);
        defer a.free(copy);
        s.revision = null;
        try f.t.frame();
        try std.testing.expectEqualDeep(copy, s.segments.items);
        try eq(2, s.usage.get(1).?);
    }
}

test "history reveal waits for the first real page after a slow session switch" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    try f.apply(&view_rows, false, &.{});
    try f.start();
    const t = f.t;
    const chat = &f.state.timeline;
    try expect(chat.reveal_start != null);
    try t.advance(350);
    try expect(chat.reveal_start == null);

    try f.store.select("p", "other");
    try t.frame();
    try f.store.select("p", "t");
    try t.frame();
    try t.advance(800);
    try expect(chat.reveal_start == null);
    try f.apply(&view_rows, false, &.{});
    try t.frame();
    try eq(t.ctx.now, chat.reveal_start.?);
    for (0..41) |_| {
        try eq(@min(t.ctx.refreshRate(), b.ui.platform.ambient_frame_hz), t.ctx.animationRate());
        try t.advance(1000.0 / 160.0);
        try expect(t.ctx.scene.scroll_base != null);
    }
    try t.advance(1000.0 / 160.0);
    try expect(chat.reveal_start == null);
    try f.apply(&view_rows, false, &.{});
    try t.frame();
    try expect(chat.reveal_start == null);
}

test "history reveal clocks only visible older rows, preserves the anchor and stops at rest" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    const t = f.t;
    t.scale = 1.5;
    const chat = &f.state.timeline;
    var rows: [90]b.p.Entry = undefined;
    for (&rows, 0..) |*entry, i| entry.* = .{ .Seq = @intCast(i + 1), .Kind = if (i % 2 == 0) "tool" else "user", .Text = if (i % 2 == 0) "" else "一条历史消息", .Title = "read_file", .Status = "completed" };
    try f.applyData(.{ .Projects = &projects, .Threads = &threads, .Timeline = rows[40..], .CutoffSeq = 90, .HasOlder = true });
    try f.start();
    chat.list.scrollTo(0);
    chat.list.following_bottom = false;
    try t.advance(800);
    const anchor = b.chat.entryKey("t", rows[40]);
    const before = try f.region(anchor);
    const near = b.chat.entryKey("t", rows[39]);
    const far = b.chat.entryKey("t", rows[12]);
    try f.applyData(.{ .Projects = &projects, .Threads = &threads, .Timeline = &rows, .CutoffSeq = 90 });
    try t.frame();
    try expect(chat.history_moving);
    try eq(t.ctx.now, chat.history_arrivals.get(near).?.?);
    try expect(chat.history_arrivals.get(far).? == null);
    try expect(!chat.history_arrivals.contains(anchor));
    try expect(!chat.arrival_times.contains(near));
    for (0..33) |_| {
        try eq(@min(t.ctx.refreshRate(), b.ui.platform.ambient_frame_hz), t.ctx.animationRate());
        try t.advance(1000.0 / 160.0);
        try eq(before.y, (try f.region(anchor)).y);
        try expect(chat.history_moving);
        try expect(t.ctx.scene.scroll_base != null);
        try expect(t.mode != .unchanged);
    }
    try t.advance(600);
    try t.frame();
    try expect(!chat.history_moving and !chat.history_arrivals.contains(near));
    try eq(@as(u32, 0), t.ctx.animationRate());

    // Page measurements and several hundred milliseconds of idle time cannot
    // consume the animation of an offscreen row.
    const top = chat.list.scroll_y;
    chat.list.scrollTo(chat.list.rowOffset(13));
    try t.frame();
    try eq(t.ctx.now, chat.history_arrivals.get(far).?.?);
    try t.advance(72);
    try expect(chat.history_moving);
    const animated = try t.readbackBGRA(a);
    defer a.free(animated);
    const renderer = t.ctx.renderer.?;
    try renderer.begin();
    try t.ctx.scene.renderWhole(renderer, false);
    const reference = try t.readbackBGRA(a);
    defer a.free(reference);
    try std.testing.expectEqualSlices(u8, reference, animated);
    try t.advance(320);
    try expect(!chat.history_moving);
    t.ctx.scheduler.reduce_motion = true;
    chat.list.scrollTo(top);
    try t.frame();
    try eq(0, chat.history_arrivals.count());
    try expect(!chat.history_moving);
}

test "a long history page measures from the anchored edge and defers distant Markdown" {
    var f = try Fixture.init();
    defer f.deinit();
    const paragraphs: [56][7]u8 = @splat("Reply\n\n".*);
    var rows: [96]b.p.Entry = undefined;
    for (&rows, 0..) |*entry, i| entry.* = .{ .Seq = @intCast(i + 1), .Kind = "assistant", .Text = std.mem.asBytes(&paragraphs) };
    try f.apply(&rows, false, &.{});
    f.t.setView(Fixture.draw, &f);
    try f.t.frame();
    const chat = &f.state.timeline;
    const list = &chat.list;
    const last = rows.len - 1;
    try expect(list.following_bottom and list.scroll_y == list.maxScroll());
    try expect(list.rowHeight(last) > list.viewport_h);
    try expect(chat.docs.contains(b.chat.entryKey("t", rows[last])));
    try expect(chat.docs.count() <= 5);
    try expect(!chat.segment_keys_dirty);

    list.scrollTo(0);
    try f.t.advance(6.25);
    try expect(chat.docs.contains(b.chat.entryKey("t", rows[0])));
    try expect(chat.docs.count() <= 10);
    try eq(@as(f64, 0), list.scroll_y);
    try expect(list.rowHeight(0) > list.viewport_h);
}

test "prepending history preserves the visible tool and removes the exhausted history pill" {
    var f = try Fixture.init();
    defer f.deinit();
    var rows: [90]b.p.Entry = undefined;
    for (&rows, 0..) |*entry, i| entry.* = .{ .Seq = @intCast(i + 1), .Kind = if (i % 2 == 0) "tool" else "assistant", .Text = if (i % 2 == 0) "" else "Read the file.", .Title = "read_file", .Status = "completed" };
    try f.applyData(.{ .Projects = &projects, .Threads = &threads, .Timeline = rows[40..], .CutoffSeq = 90, .HasOlder = true });
    try f.start();
    try f.t.trackpad(850, 310, -10000);
    try f.t.endTrackpad(false);
    try f.t.frame();
    const key = b.chat.entryKey("t", rows[40]);
    const before = try f.region(key);
    try f.click(b.id("chat.history"));
    try f.applyData(.{ .Projects = &projects, .Threads = &threads, .Timeline = &rows, .CutoffSeq = 90, .HasOlder = false });
    try f.t.frame();
    try f.t.frame();
    try eq(before.y, (try f.region(key)).y);
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("chat.history")));
}

test "RTX 5070 top plan shade shares progress with the latest inline card and preserves the chat viewport" {
    var f = try Fixture.init();
    defer f.deinit();
    var rows = [_]b.p.Entry{
        .{ .ID = "one", .Seq = 1, .Kind = "plan", .Text = "- [ ] Inspect the timeline and verify that a long current step fits on one line beside the progress badges and expand toggle\n- [-] Archive" },
        .{ .ID = "tool", .Seq = 2, .Kind = "tool", .Title = "read_file" },
        .{ .ID = "two", .Seq = 3, .Kind = "tool", .Title = "update_plan", .Text =
        \\{"Arguments":{"plan":[{"step":"Inspect","status":"completed"},{"step":"Verify","status":"in_progress"}]}}
        },
    };
    try f.apply(rows[0..1], false, &.{});
    try f.start();
    const timeline = &f.state.timeline;
    const first = b.chat.entryKey("t", rows[0]);
    const latest = b.chat.entryKey("t", rows[2]);
    try expect(!timeline.plan_expanded.contains(first));
    const first_header = try f.region(first);
    const badge_font = b.ui.text.FontSpec{ .px = 11, .weight = .medium, .tnum = true };
    try eq(@as(f32, 38), first_header.h);
    try expectLabel(&f, first_header, "Execution plan", 12.5, .medium);
    try expectShapedLabel(&f, first_header, "0/2", badge_font);
    try expectShapedLabel(&f, first_header, "1 skipped", badge_font);
    try expectLabel(&f, first_header, "…", 12, .regular);
    try expectLabel(&f, first_header, "Expand", 11, .medium);
    try f.click(first);
    try f.apply(&rows, false, &.{});
    try f.t.frame();
    try f.t.advance(1500);
    try eq(3, timeline.segments.items.len);
    try expect(timeline.plan_expanded.contains(first) and !timeline.plan_expanded.contains(latest));
    try expect(timeline.segments.items[2].kind == .plan and timeline.docs.count() == 0);
    try expectLabel(&f, try f.region(latest), "Verify", 12, .regular);
    const dock = b.keyId(b.id("plan.shade"), "t");
    const closed = try f.region(dock);
    try eq(@as(f32, 24), closed.h);
    try eq(f.state.content_rect.y, closed.y);
    try eq(f.state.content_rect.x + f.state.content_rect.w / 2, closed.x + closed.w / 2);
    const list_rect = try f.region(b.id("chat.list"));
    try eq(closed.y, list_rect.y);
    try expect(list_rect.bottom() > closed.bottom() and list_rect.bottom() < f.state.compose.dock_rect.y);
    try f.click(dock);
    try f.t.advance(1500);
    const opened = try f.region(dock);
    try expect(timeline.dock_expanded and opened.y > closed.y);
    try eq(list_rect, try f.region(b.id("chat.list")));
    try f.escape();
    try expect(!timeline.dock_expanded);
    try f.t.advance(1500);
    try f.click(latest);
    try expect(timeline.plan_expanded.contains(latest) and !timeline.dock_expanded);
    try f.t.frame();
    try f.t.advance(1500);
    try expectLabel(&f, rowRect(&f, 2), "Verify", 12.5, b.weight(450));
    try std.testing.expectError(error.MissingRenderedGlyph, expectLabel(&f, try f.region(latest), "Verify", 12, .regular));
    try f.click(latest);
    try expect(!timeline.plan_expanded.contains(latest));
    rows[2].Text = "- [x] Verified";
    try f.apply(&rows, true, &.{});
    try f.t.frame();
    _ = try f.region(dock);
    try f.apply(&rows, false, &.{});
    try f.t.advance(1500);
    try std.testing.expectError(error.MissingVisibleControl, f.region(dock));
    try f.t.frame();
    const idle = f.t.ctx.renderer.?.submission_id;
    try f.t.advance(1000);
    try eq(idle, f.t.ctx.renderer.?.submission_id);
    try expect(!f.t.frameRequested());
}

test "RTX 5070 plan shade follows the dragged tab, renders the shared orbital checklist and dismisses above a live composer" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    f.t.ctx.scheduler.reduce_motion = true;
    f.t.ctx.palette = b.ui.theme.palette(.spring_missive, false);
    var entry = b.p.Entry{ .Seq = 1, .RunID = "run", .Kind = "plan", .Text =
        \\{"plan":{"explanation":"Keep the original ordering.","steps":[{"step":"Read","status":"completed"},{"step":"Edit","status":"in_progress"},{"step":"Test","status":"failed"},{"step":"Ship","status":"pending"}]}}
    };
    try f.apply(&.{entry}, true, &.{});
    try f.start();
    try expect(std.mem.sliceTo(&f.t.stats.adapter_name, 0).len > 0);
    const key = b.keyId(b.id("plan.shade"), "t");
    const pane = f.state.content_rect;
    const tab = try f.region(key);
    const inline_card = try f.region(b.chat.entryKey("t", entry));
    const badge_font = b.ui.text.FontSpec{ .px = 11, .weight = .medium, .tnum = true };
    try expectLabel(&f, inline_card, "执行计划", 12.5, .medium);
    try expectShapedLabel(&f, inline_card, "1/4", badge_font);
    try std.testing.expectError(error.MissingRenderedGlyph, expectShapedLabel(&f, inline_card, "任务进度 1/4", badge_font));
    try expectShapedLabel(&f, inline_card, "1 失败", badge_font);
    try expectLabel(&f, inline_card, "·", 11, .regular);
    try expectLabel(&f, inline_card, "Edit", 12, .regular);
    try expectLabel(&f, inline_card, "展开", 11, .medium);
    try expect(hasFill(&f, rect(inline_card.x + 11, inline_card.y + 8, 22, 22), b.ui.theme.withAlpha(f.t.ctx.palette.danger, 0.11)));
    try expectShapedLabel(&f, tab, "1/4", .{ .px = 11.5, .weight = .medium, .tnum = true });
    try expect(hasFill(&f, rect(tab.x + 12.25, tab.y + 8.75, 6.5, 6.5), f.t.ctx.palette.fail_accent));
    const x = tab.x + tab.w / 2;
    const y = tab.y + 12;
    try f.t.mouseDown(x, y);
    try f.t.moveMouse(x, y + 92);
    try f.t.frame();
    try eq(tab.y + 92, (try f.region(key)).y);
    try f.t.mouseUp(x, y + 92);
    try f.t.frame();
    try f.t.frame();
    try expect(f.state.timeline.dock_expanded);
    const header = try f.region(b.keyId(key, "header"));
    try eq(@as(f32, 520), header.w);
    try eq(@as(f32, 38), header.h);
    try eq(pane.y, header.y);
    try eq(x, header.x + header.w / 2);
    try expectShapedLabel(&f, header, "任务进度 1/4", badge_font);
    try expectShapedLabel(&f, header, "1 失败", badge_font);
    try expectLabel(&f, header, "收起", 11, .medium);
    const body = try f.region(b.keyId(key, "scroll"));
    try eq(body.bottom(), (try f.region(key)).y);
    try expectLabel(&f, body, "Keep the original ordering.", 12, .regular);
    const p = f.t.ctx.palette;
    const row_x = body.x + 10;
    const last_top = body.bottom() - 12 - 36;
    const active_y = last_top - 72;
    const failed_y = last_top - 36;
    var lens = false;
    var active_capsule = false;
    var failed_capsule = false;
    for (f.t.ctx.scene.items.items) |it| {
        if (it.effect == 1 and it.blur > 0 and it.i.rect[0] == header.x and it.i.rect[2] == header.w) lens = true;
        const q = it.i.rect;
        if (q[0] == row_x and q[2] == body.w - 20 and q[3] == 32 and it.i.radii[0] == 10) {
            active_capsule = active_capsule or q[1] == active_y + 2;
            failed_capsule = failed_capsule or q[1] == failed_y + 2;
        }
    }
    try expect(lens);
    try expect(active_capsule);
    try expect(failed_capsule);
    // The two rail halves meet at the boundary between active and failed rows.
    try expect(hasFill(&f, rect(row_x + 18.25, failed_y - 12, 1.5, 12), b.ui.theme.withAlpha(p.accent, 0.42)));
    try expect(hasFill(&f, rect(row_x + 18.25, failed_y, 1.5, 12), b.ui.theme.withAlpha(p.danger, 0.42)));
    try f.escape();
    try expect(!f.state.timeline.dock_expanded and f.actions.len == 0);
    try f.t.frame();
    try f.click(key);
    try f.t.frame();
    const open_tab = try f.region(key);
    try f.t.mouseDown(x, open_tab.y + 12);
    try f.t.moveMouse(x, open_tab.y - 96);
    try f.t.mouseUp(x, open_tab.y - 96);
    try f.t.frame();
    try expect(!f.state.timeline.dock_expanded);
    try f.t.frame();
    try f.click(key);
    try f.t.frame();
    // A completed idle plan stays available while the sheet is open.
    entry.Text = "- [x] Shipped";
    try f.apply(&.{entry}, false, &.{});
    try f.t.frame();
    const outside = b.keyId(key, "outside");
    try eq(outside, f.t.hitIdAt(pane.x + 12, pane.bottom() - 22).?);
    try f.t.click(pane.x + 12, pane.bottom() - 22);
    try f.t.frame();
    try expect(!f.state.timeline.dock_expanded and f.actions.len == 0);
    try f.t.frame();
    try std.testing.expectError(error.MissingVisibleControl, f.region(key));
    try eq(pane.y, (try f.region(b.id("chat.list"))).y);
}

test "workspace image paths use the same file for the preview, default app and folder" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const resolve = b.markdown_view.workspaceFile;
    const win = @import("builtin").os.tag == .windows;
    const root = if (win) "C:\\project" else "/project";
    const url = if (win) "file:///C:/project/art/图%201.PNG" else "file:///project/art/图%201.PNG";
    try strings("art/图 1.PNG", try resolve(alloc, root, url));
    try strings("art/图 1.PNG", try resolve(alloc, root, "./art%5C图%201.PNG#L1"));
    try strings("art/%20.png", try resolve(alloc, root, "art/%2520.png?raw=1"));
    try std.testing.expectError(error.FileOutsideWorkspace, resolve(alloc, root, "art%5C..%5C..%5Cprivate.png"));
    try std.testing.expectError(error.FileOutsideWorkspace, resolve(alloc, root, "file://host/share/img.png"));
    try std.testing.expectError(error.InvalidFilePath, resolve(alloc, root, "https://example.org/test.png"));

    // Multi-folder Workspaces map explicit real folder paths to `<Alias>/<rel>`.
    const folders = [_]b.p.WorkspaceFolder{
        .{ .Alias = "frontend", .Path = if (win) "C:\\repos\\shark-h5" else "/repos/shark-h5" },
    };
    const ws_root = if (win) "C:\\data\\workspaces\\ws-1" else "/data/workspaces/ws-1";
    const folder_url = if (win) "C:/repos/shark-h5/output/vm.png" else "/repos/shark-h5/output/vm.png";
    try strings("frontend/output/vm.png", try b.markdown_view.workspaceFileWithFolders(alloc, ws_root, &folders, folder_url));
    try std.testing.expectError(error.FileOutsideWorkspace, b.markdown_view.workspaceFileWithFolders(alloc, ws_root, &folders, "../shark-h5/output/vm.png"));

    // External absolute helper allows clean absolute paths and blocks traversal / UNC.
    const ext_url = if (win) "file:///C:/tmp/shot%201.png" else "file:///tmp/shot%201.png";
    const resolved_ext = try b.markdown_view.externalAbsoluteFile(alloc, ext_url);
    try expect(std.mem.endsWith(u8, resolved_ext, "shot 1.png"));
    try std.testing.expectError(error.FileOutsideWorkspace, b.markdown_view.externalAbsoluteFile(alloc, "%2e%2e/outside.png"));
    try std.testing.expectError(error.FileOutsideWorkspace, b.markdown_view.externalAbsoluteFile(alloc, if (win) "C:/tmp/../secret.png" else "/tmp/../secret.png"));
    try std.testing.expectError(error.FileOutsideWorkspace, b.markdown_view.externalAbsoluteFile(alloc, "file://host/share/img.png"));

    // Registered sibling/parent projects resolve clean absolute links for inline preview.
    const registered_projects = [_]b.p.Project{
        .{ .ID = "parent", .Path = if (win) "C:\\repos" else "/repos" },
    };
    const sibling_img = (try b.markdown_view.projectLocalFile(alloc, &registered_projects, folder_url)).?;
    try expect(std.mem.endsWith(u8, sibling_img, "vm.png"));
    try expect((try b.markdown_view.projectLocalFile(alloc, &registered_projects, ext_url)) == null);
}

test "ordinary image links use the worktree, open the gallery and reveal the original URL" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const name = "预览 图.svg";
    try tmp.dir.writeFile(io, .{ .sub_path = "test.PNG", .data = test_png });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const full = try std.fs.path.join(a, &.{ root, name });
    defer a.free(full);
    const link = "%E9%A2%84%E8%A7%88%20%E5%9B%BE.svg?size=2#preview";
    const response = b.p.Entry{ .ID = "preview", .Seq = 1, .Kind = "assistant", .Text = "[界面预览](" ++ link ++ ")\n\n附图 [PNG](test.PNG) 和 [网页](https://example.org/test.png)\n\n- ![附图](test.PNG)" };
    var f = try Fixture.init();
    defer f.deinit();
    f.state.images = .init(a, io);
    defer f.state.deinitImages(f.t.ctx.renderer.?);
    f.t.ctx.scheduler.reduce_motion = true;
    f.state.language = .zh_CN;
    try f.applyData(.{ .Projects = &.{.{ .ID = "p", .Path = "another-project" }}, .Threads = &.{.{ .ID = "t", .ProjectID = "p", .Worktree = root }}, .Timeline = &.{response} });
    try f.start();
    const body = b.chat.entryKey("t", response);
    const img = b.w.childId(b.w.childId(body, 0), 0);
    // The first frame may only have a link. A late texture must reflow
    // the already visible message, including the paragraph below it.
    try eq(@as(f32, 28), (try f.region(img)).h);
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data =
        \\<svg width="640" height="320" viewBox="0 0 640 320" xmlns="http://www.w3.org/2000/svg"><rect width="640" height="320" fill="#72baf2"/></svg>
    });
    try f.t.advance(2200);
    const r = try f.region(img);
    try eq(@as(f32, 480), r.w);
    try eq(@as(f32, 240), r.h);
    try eq(@as(usize, 2), f.state.images.?.entries.count());
    _ = try f.region(b.w.childId(b.w.childId(body, 2), 0));
    const text_block = try selectable(f.t.ctx, b.keyId(b.w.childId(body, 1), "text"));
    try expect(text_block.rect.y > r.bottom());
    const folder = b.keyId(img, "reveal");
    try expect((try f.region(folder)).y > r.bottom());
    try f.click(folder);
    try strings(link, (try f.one()).reveal_link);
    try expect(!f.state.lightbox.open);
    try f.t.ctx.feed(.{ .context = .{ .x = r.x + 8, .y = r.y + 8 } });
    try f.t.frame();
    try strings(link, f.state.timeline.annotations.context_link.items);
    try f.t.frame();
    try f.click(b.w.childId(b.id("chat.ann.menu"), 1));
    try strings(link, (try f.one()).reveal_link);
    try f.t.frame();
    try f.click(img);
    const lb = &f.state.lightbox;
    try expect(lb.open);
    try strings(full, lb.path_buf[0..lb.path_len]);
    try f.click(b.id("lightbox.close"));
    try f.t.frame();
    try expect(!lb.open);
}

test "draft and timeline image thumbnails open the modal, and Tab accepts workspace file mentions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The daemon may retain image data under an extensionless attachment ID.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "attachment", .data = test_png });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "attachment", a);
    defer a.free(path);
    const file = b.p.Attachment{ .path = path, .name = "preview", .mimeType = "image/png" };
    const entry = b.p.Entry{ .Seq = 1, .ID = "photo", .Kind = "assistant", .Attachments = &.{file} };
    var f = try Fixture.init();
    defer f.deinit();
    f.state.images = .init(a, std.testing.io);
    defer f.state.deinitImages(f.t.ctx.renderer.?);
    f.state.mention_files = &.{ "src/codec.zig", "README.md" };
    try f.apply(&.{entry}, false, &.{});
    try f.start();
    try f.click(b.w.childId(b.keyId(b.chat.entryKey("t", entry), "attachments"), 0));
    try expect(f.state.lightbox.open and f.t.ctx.layout.focus_trap == b.id("lightbox"));
    try f.t.keyDown(.escape, .{});
    try f.t.frame();
    try expect(!f.state.lightbox.open);
    try f.state.compose.addAttachment(file);
    try f.t.frame();
    const thumb = b.w.childId(b.id("attachment"), 0);
    try eq(@as(f32, 48), (try f.region(thumb)).h);
    try f.click(thumb);
    try expect(f.state.lightbox.open);
    try f.click(b.id("lightbox.close"));
    try f.click(b.keyId(thumb, "remove"));
    try eq(0, f.state.compose.draft().files.items.len);
    try f.t.frame();
    try f.click(b.id("composer.editor"));
    try expect(f.state.compose.marquee.was_focused);
    try f.t.textInput("@src/");
    try f.t.frame();
    const choice = try f.region(b.w.childId(b.id("composer.suggestions"), 0));
    try eq(@as(f32, 36), choice.h);
    try expectLabel(&f, choice, "File", 12, .regular);
    try f.t.keyDown(.tab, .{});
    try f.t.frame();
    try strings("@src/codec.zig ", f.state.compose.draft().editor.text());
    try eq(b.id("composer.editor"), f.t.ctx.layout.focused.?);
    try expect(f.actions.len == 0);
    try f.t.advance(3000);
    try expect(f.state.compose.marquee.focus_start == null and !f.t.frameRequested());
}

const test_png = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90\x77\x53\xde\x00\x00\x00\x0c\x49\x44\x41\x54\x78\x9c\x63\xf8\xcf\xc0\x00\x00\x03\x01\x01\x00\xc9\xfe\x92\xef\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";

const packaging_ps1 = "file:///D:/code/Akivili/scripts/package-windows.ps1";
const packaging_zip = "file:///D:/code/Akivili/dist/kephal-windows-amd64.zip";
const packaging_result =
    "已完成最新 Release 便携包构建（基于当前工作区代码，通过 [package-windows.ps1](" ++ packaging_ps1 ++ ") 构建）：\n\n" ++
    "- **产物路径**：[kephal-windows-amd64.zip](" ++ packaging_zip ++ ")\n" ++
    "- **文件大小**：40.02 MB（41,967,055 bytes）\n" ++
    "- **生成时间**：2026-12-01 22:42:36\n" ++
    "- **SHA-256**：\x6061F40B9FD1EB811C0A93B85407592B30C74258C83A45ABD24659621368AE9A08\x60\n" ++
    "- **包内内容**（共 55 个文件）：\n" ++
    "  - \x60kephal-windows-amd64/kephal.exe\x60（75,463,168 bytes，\x60windows/amd64\x60，\x60-tags mygo_noinspector\x60）\n" ++
    "  - \x60kephal-windows-amd64/README.md\x60\n" ++
    "  - \x60kephal-windows-amd64/dependencies.txt\x60\n" ++
    "  - \x60kephal-windows-amd64/docs/acceptance.md\x60\n" ++
    "  - \x60kephal-windows-amd64/licenses/*\x60（51 个依赖及 Go 许可文件）\n\n" ++
    "如果还需要同时打 \x60-Dev\x60 版本（\x60kephal-dev-windows-amd64.zip\x60），告诉我即可。";

fn pixelCount(t: *Tester, pixels: []const u8, r: b.R, ink: b.w.Color, tolerance: f32) usize {
    const q = r.intersect(t.ctx.viewport);
    var count: usize = 0;
    for (@as(usize, @intFromFloat(@ceil(q.y)))..@as(usize, @intFromFloat(@ceil(q.bottom())))) |y| {
        for (@as(usize, @intFromFloat(@ceil(q.x)))..@as(usize, @intFromFloat(@ceil(q.right())))) |x| {
            const pixel = pixels[(y * t.width + x) * 4 ..][0..4];
            for (0..3) |k| {
                if (@abs(b.num(pixel[2 - k]) - ink[k] * 255) > tolerance) break;
            } else count += 1;
        }
    }
    return count;
}

fn selectable(c: *b.C, id: u64) !b.ui.selection.Block {
    return c.selection.state.blocks.items[c.selection.indices.get(id) orelse return error.MissingSelectableText];
}

/// Compare translucent fills to the glass captured at the same pixel behind the conversation.
fn compositedPixels(t: *Tester, pixels: []const u8, backdrop: []const u8, r: b.R, fill: b.w.Color) usize {
    const q = r.intersect(t.ctx.viewport);
    var count: usize = 0;
    for (@as(usize, @intFromFloat(@ceil(q.y)))..@as(usize, @intFromFloat(@ceil(q.bottom())))) |y| {
        for (@as(usize, @intFromFloat(@ceil(q.x)))..@as(usize, @intFromFloat(@ceil(q.right())))) |x| {
            const start = (y * t.width + x) * 4;
            for (0..3) |ch| {
                const expected = std.math.lerp(b.num(backdrop[start + ch]), 255 * fill[2 - ch], fill[3]);
                if (@abs(b.num(pixels[start + ch]) - expected) > 2) break;
            } else count += 1;
        }
    }
    return count;
}

fn sampleCapsule(f: *Fixture, pixels: []const u8, backdrop: []const u8, block: b.ui.selection.Block, label: []const u8, file: bool) !void {
    const c = f.t.ctx;
    const start = std.mem.indexOf(u8, block.text, label) orelse return error.MissingCapsuleLabel;
    const end = start + label.len;
    const areas = block.callbacks.rects.?;
    const text_rects = try areas(block.callbacks.ctx, c.temp(), &block, .{ start, end });
    try eq(1, text_rects.len);
    const run = text_rects[0];
    const pal = c.palette;
    const fill = if (file) pal.surface else pal.inline_code_bg;
    const border = if (file) pal.border_subtle else pal.inline_code_border;
    const pill = for (c.scene.items.items) |item| {
        const i = item.i;
        if (!std.meta.eql(i.color, fill) or !std.meta.eql(i.border, border)) continue;
        const r = rect(i.rect[0], i.rect[1], i.rect[2], i.rect[3]);
        if (!r.contains(.{ .x = run.x + run.w / 2, .y = run.y + run.h / 2 })) continue;
        try eq(@as(f32, 5), i.radii[0]);
        try std.testing.expectApproxEqAbs(run.x - r.x, @as(f32, if (file) 21 else 5), 0.02);
        try std.testing.expectApproxEqAbs(r.right() - run.x - run.w, @as(f32, 5), 0.02);
        break r;
    } else return error.MissingCapsule;
    try std.testing.expectApproxEqAbs(@as(f32, if (file) 21 else 19.125), pill.h, 0.02);
    for ([_][2]usize{ .{ 0, start }, .{ end, block.text.len } }) |range| {
        for (try areas(block.callbacks.ctx, c.temp(), &block, range)) |q| {
            try expect(rect(q.x, q.y, q.w, q.h).intersect(pill).isEmpty());
        }
    }
    const interior = pill.inset(.all(2));
    try expect(compositedPixels(f.t, pixels, backdrop, interior, fill) > 10);
    try expect(pixelCount(f.t, pixels, interior, if (file) pal.text else pal.inline_code_fg, 45) > 3);
    if (file) {
        const icon = rect(pill.x + 5, pill.y + (pill.h - 13) / 2, 13, 13);
        try expect(pixelCount(f.t, pixels, icon, fill, 6) < 155);
    }
}

test "FireFly Light packaging conversation has two settled traces, branded replies, mint capsules and aligned nested bullets on RTX 5070" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    f.t.ctx.palette = b.ui.theme.palette(.spring_missive, false);
    var rows = [_]b.p.Entry{
        .{ .Kind = "user", .Text = "构建个最新的zip包" },
        .{ .Kind = "tool", .Title = "read_file", .Text = "{\"path\":\"README.md\"}" },
        .{ .Kind = "tool", .Title = "read_file", .Text = "{\"path\":\"scripts/package-windows.ps1\"}" },
        .{ .Kind = "tool", .Title = "read_file", .Text = "{\"path\":\"dependencies.txt\"}" },
        .{ .Kind = "tool", .Title = "exec_command" },
        .{ .Kind = "tool", .Title = "grep_search" },
        .{ .Kind = "tool", .Title = "grep_search" },
        .{ .Kind = "reasoning" },
        .{ .Kind = "reasoning" },
        .{ .Kind = "reasoning" },
        .{ .Kind = "assistant", .Title = "agy", .Text = "正在执行 \x60scripts/package-windows.ps1\x60 构建最新的 Windows 便携 zip 包，请稍候……" },
        .{ .Kind = "tool", .Title = "exec_command" },
        .{ .Kind = "reasoning" },
        .{ .Kind = "assistant", .Title = "agy", .Text = packaging_result },
    };
    for (&rows, 1..) |*e, seq| e.Seq = @intCast(seq);
    try f.apply(&rows, false, &.{});
    f.state.mode = .hud;
    try f.start();
    const backdrop = try f.t.readbackBGRA(a);
    defer a.free(backdrop);
    f.state.mode = .chat;
    try f.t.advance(300);
    try f.t.frame();
    const c = f.t.ctx;
    // Wider Latin text can wrap the response beyond one viewport. Inspect
    // the request at the top and the response at the bottom.
    const list = &f.state.timeline.list;
    list.setStickToBottom(false);
    list.scrollTo(0);
    try f.t.frame();
    const top = try f.t.readbackBGRA(a);
    defer a.free(top);
    try expect(std.mem.sliceTo(&f.t.stats.adapter_name, 0).len > 0);
    const user = try selectable(c, b.keyId(b.chat.entryKey("t", rows[0]), "bubble.text"));
    try strings(rows[0].Text, user.text);
    const bubble = rect(user.rect.x - 15, user.rect.y - 10, user.rect.w + 30, user.rect.h + 20);
    try expect(try signature(f.t, top, bubble) != try signature(f.t, backdrop, bubble));
    try eq(5, f.state.timeline.segments.items.len);
    for ([_]usize{ 1, 11 }, [_][]const u8{ "调用了 6 个工具", "调用了 1 个工具" }) |i, summary| {
        const bar = try f.region(b.chat.entryKey("t", rows[i]));
        try eq(@as(f32, 26), bar.h);
        try expectShapedLabel(&f, bar, summary, .{ .px = 12.5, .weight = b.weight(450), .tnum = true });
    }
    list.setStickToBottom(true);
    try f.t.frame();
    const pixels = try f.t.readbackBGRA(a);
    defer a.free(pixels);
    var codes: usize = 0;
    var files: usize = 0;
    var bullets: [2]usize = .{ 0, 0 };
    for ([_]usize{ 10, 13 }, [_]usize{ 2, 4 }) |entry, row_index| {
        const r = rowRect(&f, row_index);
        const header = rect(r.x, r.y, r.w, 24);
        try expectLabel(&f, header, "AGY", 12.5, .semibold);
        _ = try signature(f.t, pixels, rect(r.x, r.y + 2, 16, 16));
        const key = b.chat.entryKey("t", rows[entry]);
        const doc = &f.state.timeline.docs.getPtr(key).?.doc;
        for (doc.blocks, 0..) |block, bi| {
            const selected = try selectable(c, b.keyId(b.w.childId(key, bi), "text"));
            if (block.kind == .list_item) {
                const depth = block.indent_depth;
                try expect(depth < 2);
                bullets[depth] += 1;
                try eq(r.x + 16 + b.num(depth) * 18, selected.rect.x);
                const d: f32 = if (depth == 0) 4.5 else 4;
                for (c.scene.items.items) |item| {
                    const q = item.i.rect;
                    if (q[0] != selected.rect.x - 12 or q[2] != d or q[3] != d or q[1] < selected.rect.y or q[1] + d > selected.rect.y + 24.6) continue;
                    try expect(std.meta.eql(c.palette.accent, item.i.color));
                    try expect(pixelCount(f.t, pixels, rect(q[0], q[1], d, d), c.palette.accent, 5) >= 3);
                    break;
                } else return error.MissingListMarker;
            }
            for (block.spans.slice(doc.spans)) |span| {
                if (span.url != null or span.kind == .code) {
                    try sampleCapsule(&f, pixels, backdrop, selected, doc.text(span.text), span.url != null);
                    if (span.url != null) files += 1 else codes += 1;
                }
            }
        }
    }
    try eq(11, codes);
    try eq(2, files);
    try eq([2]usize{ 5, 5 }, bullets);
}

test "chat context menu opens the exact file, mail or web target and clears it on plain text" {
    var f = try Fixture.init();
    defer f.deinit();
    const file = "file:///D:/work%20tree/dist/Kephal-Setup.exe#L2";
    const mail = "mailto:hello@example.org?subject=Kephal";
    const web = "https://example.org/guide";
    const response = b.p.Entry{
        .Seq = 1,
        .Kind = "assistant",
        .Text = "下载 [安装包](" ++ file ++ ") [邮件](" ++ mail ++ ") [帮助](" ++ web ++ ")\n\n运行 `dist/kephal.exe`",
    };
    try f.apply(&.{response}, false, &.{});
    try f.start();
    const c = f.t.ctx;
    const body = b.chat.entryKey("t", response);
    const menu = b.id("chat.ann.menu");
    const goals = [_][]const u8{ file, mail, web, "dist/kephal.exe" };
    var index: usize = 0;
    for (f.state.timeline.docs.getPtr(body).?.doc.spans, 0..) |span, i| {
        if (span.url == null and span.kind != .code) continue;
        const r = if (span.kind == .code) blk: {
            const block = try selectable(c, b.keyId(b.w.childId(body, 1), "text"));
            const range = (try block.callbacks.rects.?(block.callbacks.ctx, c.temp(), &block, .{ "运行 ".len, "运行 dist/kephal.exe".len }))[0];
            break :blk rect(range.x, range.y, range.w, range.h);
        } else try f.region(b.w.childId(b.w.childId(b.w.childId(body, 0), i), 0));
        try c.feed(.{ .context = .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 } });
        try f.t.frame();
        try eq(@as(usize, 0), f.actions.len);
        try strings(goals[index], f.state.timeline.annotations.context_link.items);
        try f.t.frame();
        try f.click(b.w.childId(menu, 0));
        try strings(goals[index], (try f.one()).open_external_link);
        try f.t.frame();
        index += 1;
    }
    try eq(goals.len, index);
    const text = try f.region(b.keyId(b.w.childId(body, 0), "text"));
    try c.feed(.{ .context = .{ .x = text.x + 2, .y = text.y + 8 } });
    try f.t.frame();
    try expect(f.state.timeline.annotations.context_open);
    try strings("", f.state.timeline.annotations.context_link.items);
    try f.click(b.w.childId(menu, 2));
    try strings(response.Text, (try f.one()).copy_text);
}

test "chat drag across styled Chinese, inline code and a nested list copies exact UTF-8 and preserves file activation" {
    var f = try Fixture.init();
    defer f.deinit();
    const user = b.p.Entry{ .Seq = 1, .Kind = "user", .Text = "构建个最新的zip包" };
    const response = b.p.Entry{ .Seq = 2, .Kind = "assistant", .Title = "agy", .Text = "前言：**构建** \x60zip\x60 包。\n\n- 产物 [package-windows.ps1](" ++ packaging_ps1 ++ ")\n  - 子项 \x60README.md\x60 完成。" };
    try f.apply(&.{ user, response }, false, &.{});
    try f.start();
    const c = f.t.ctx;
    const body = b.chat.entryKey("t", response);
    const first_id = b.keyId(b.w.childId(body, 0), "text");
    const last_id = b.keyId(b.w.childId(body, 2), "text");
    const first = try selectable(c, first_id);
    const last = try selectable(c, last_id);
    const beginning = (try first.callbacks.rects.?(first.callbacks.ctx, c.temp(), &first, .{ 0, "前言：".len }))[0];
    const ending = (try last.callbacks.rects.?(last.callbacks.ctx, c.temp(), &last, .{ "子项 ".len, "子项 README.md".len }))[0];
    const from = b.Point{ .x = beginning.x + beginning.w + 0.1, .y = beginning.y + beginning.h / 2 };
    const to = b.Point{ .x = ending.x + ending.w - 0.1, .y = ending.y + ending.h / 2 };
    const before = try f.t.readbackBGRA(a);
    defer a.free(before);
    c.text.trimShapeCache();
    try eq(first_id, f.t.hitIdAt(from.x, from.y).?);
    try f.t.mouseDown(from.x, from.y);
    try f.t.frame();
    try f.t.moveMouse(to.x, to.y);
    try f.t.frame();
    try f.t.mouseUp(to.x, to.y);
    try f.t.frame();
    const expected = "构建 zip 包。\n产物 package-windows.ps1\n子项 README.md";
    const selected = (try c.selectedText(a)).?;
    defer a.free(selected);
    try strings(expected, selected);
    try f.t.keyDown(.c, .{ .ctrl = true });
    try strings(expected, f.t.clipboard.items);
    c.clipboard = null;
    try f.t.keyDown(.c, .{ .ctrl = true });
    try strings(expected, c.copy_request.?);
    const after = try f.t.readbackBGRA(a);
    defer a.free(after);
    for (0..3) |i| {
        const id = b.keyId(b.w.childId(body, i), "text");
        const ranges = try c.selection.rects(c.temp(), id);
        try expect(ranges.len > 0);
        const q = ranges[0];
        const r = rect(q.x, q.y, q.w, q.h);
        try expect(try signature(f.t, before, r) != try signature(f.t, after, r));
        for (c.scene.items.items) |item| {
            if (std.meta.eql(item.i.color, c.palette.selection_bg) and std.meta.eql(item.i.rect, c.pixels(r))) break;
        } else return error.MissingSelectionHighlight;
    }
    const doc = &f.state.timeline.docs.getPtr(body).?.doc;
    for (doc.spans, 0..) |span, i| {
        if (span.url == null) continue;
        try f.click(b.w.childId(b.w.childId(b.w.childId(body, 1), i), 0));
        try strings(packaging_ps1, (try f.one()).open_link);
        break;
    } else return error.MissingFileLink;
    const bubble_id = b.keyId(b.chat.entryKey("t", user), "bubble.text");
    const bubble = try f.region(bubble_id);
    try f.t.mouseDown(bubble.x + 0.1, bubble.y + 4);
    try f.t.moveMouse(bubble.right() - 0.1, bubble.y + 4);
    try f.t.mouseUp(bubble.right() - 0.1, bubble.y + 4);
    try f.t.keyDown(.c, .{ .ctrl = true });
    try strings(user.Text, c.copy_request.?);
}

test "Markdown selection keeps table cell order, RTL style order, tab stops and original code line endings" {
    var f = try Fixture.init();
    defer f.deinit();
    const code = "\tconst zip = 42;\r\n\treturn zip;\r\n";
    const src = "# Heading\n\n> *Quoted*\n\n> [!NOTE]\n> 中文提示\n\n" ++
        "| First | Second |\n| --- | ---: |\n| **שלום** עולם | \x60zip\x60 |\n\n\x60\x60\x60zig\r\n" ++ code ++ "\x60\x60\x60";
    try f.apply(&.{.{ .Seq = 1, .Kind = "assistant", .Text = src }}, false, &.{});
    try f.start();
    const c = f.t.ctx;
    const blocks = c.selection.state.blocks.items;
    const expected = [_][]const u8{ "Heading", "Quoted", "中文提示", "First", "Second", "שלום עולם", "zip", code };
    try eq(expected.len, blocks.len);
    for (blocks, expected) |block, bytes| try strings(bytes, block.text);

    const quote = blocks[1].rect;
    try expectShapedLabel(&f, rect(quote.x, quote.y, quote.w, quote.h), "Quoted", .{ .px = 15, .italic = true });
    const rtl = blocks[5];
    const areas = rtl.callbacks.rects.?;
    const lead = (try areas(rtl.callbacks.ctx, c.temp(), &rtl, .{ 0, "שלום".len }))[0];
    const tail = (try areas(rtl.callbacks.ctx, c.temp(), &rtl, .{ "שלום ".len, rtl.text.len }))[0];
    try expect(tail.x + tail.w <= lead.x);
    try eq(0, rtl.callbacks.hit.?(rtl.callbacks.ctx, &rtl, .{ lead.x + lead.w - 0.01, lead.y + lead.h / 2 }));
    const body = blocks[7];
    const tab = (try body.callbacks.rects.?(body.callbacks.ctx, c.temp(), &body, .{ 0, 1 }))[0];
    var spaces = try c.text.shapeSingleLine("    ", .{ .px = 12.5, .mono = true, .tnum = true });
    defer spaces.deinit();
    try std.testing.expectApproxEqAbs(spaces.width, tab.w, 0.01);
    try eq(0, body.callbacks.hit.?(body.callbacks.ctx, &body, .{ tab.x + 0.1 * tab.w, tab.y + tab.h / 2 }));
    try eq(1, body.callbacks.hit.?(body.callbacks.ctx, &body, .{ tab.x + 0.9 * tab.w, tab.y + tab.h / 2 }));
    try f.t.mouseDown(blocks[0].rect.x + 0.1, blocks[0].rect.y + 4);
    try f.t.moveMouse(body.rect.x + body.rect.w - 1, body.rect.y + body.rect.h - 1);
    try f.t.mouseUp(body.rect.x + body.rect.w - 1, body.rect.y + body.rect.h - 1);
    try f.t.keyDown(.c, .{ .ctrl = true });
    try strings("Heading\nQuoted\n中文提示\nFirst\nSecond\nשלום עולם\nzip\n\tconst zip = 42;\r\n\treturn zip;", f.t.clipboard.items);
}

fn hasFill(f: *Fixture, r: b.R, color: b.w.Color) bool {
    for (f.t.ctx.scene.items.items) |item| {
        if (std.meta.eql(item.i.rect, f.t.ctx.pixels(r)) and std.meta.eql(item.i.color, color)) return true;
    }
    return false;
}

fn expectTurnDivider(f: *Fixture, key: u64) !b.R {
    const bar = try f.region(key);
    try eq(@as(f32, 32), bar.h);
    const divider = rect(bar.x, bar.bottom() - 1, bar.w, 1);
    const p = f.t.ctx.palette;
    const ink = if (p.dark) b.ui.theme.withAlpha(p.border, 0.62) else b.ui.theme.withAlpha(b.ui.theme.hex(0xE5E0D3), 0.82);
    try expect(hasFill(f, divider, ink));
    for (f.t.ctx.scene.items.items) |it| {
        if (it.i.rect[0] == bar.x and it.i.rect[1] == bar.y and it.i.rect[2] == bar.w)
            try expect(!std.meta.eql(it.i.color, p.trace_bar_bg));
    }
    return bar;
}

const interleaved = [_]b.p.Entry{
    .{ .Seq = 1, .RunID = "run", .Kind = "reasoning", .Text = "Inspect the parser.  ", .StartedAt = "2026-12-01T09:00:00+08:00", .EndedAt = "2026-12-01T01:00:01Z" },
    .{ .Seq = 2, .RunID = "run", .Kind = "reasoning", .Text = "Keep the buffered bytes.", .StartedAt = "2026-12-01T01:00:01Z", .EndedAt = "2026-12-01T01:00:03Z" },
    .{ .Seq = 3, .RunID = "run", .Kind = "tool", .Title = "edit_file", .Status = "completed", .StartedAt = "2026-12-01T01:00:03Z", .EndedAt = "2026-12-01T01:00:04Z" },
    .{ .Seq = 4, .RunID = "run", .Kind = "reasoning", .Text = "Check the caller.", .Status = "streaming" },
    .{ .Seq = 5, .RunID = "run", .Kind = "tool", .Title = "read_file", .Text = "{\"path\":\"src/main.zig\"}", .Status = "running" },
    .{ .Seq = 6, .RunID = "run", .Kind = "assistant", .Title = "agy", .Text = "Final **reply**.", .EndedAt = "" },
    .{ .Seq = 7, .RunID = "run", .Kind = "usage", .Text = "{\"input_tokens\":1200,\"output_tokens\":480}" },
};

test "usage is shown below the reply only once the run has finished" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    f.t.ctx.scheduler.reduce_motion = true;
    const timeline = [_]b.p.Entry{
        .{ .Seq = 1, .RunID = "run", .Kind = "assistant", .Text = "需要检查一下", .Status = "completed", .EndedAt = "2026-12-01T01:00:04Z" },
        .{ .Seq = 2, .RunID = "run", .Kind = "usage", .Text = "{\"usage_scope\":\"turn\",\"output_tokens\":480,\"total_tokens\":1800000,\"duration_ms\":4000,\"stream_duration_ms\":600,\"tok_per_sec\":800}" },
    };
    try f.apply(&timeline, true, &.{});
    try f.start();
    try eq(0, f.state.timeline.usage.count());
    const key = b.keyId(b.keyId(b.id("chat.turn"), "t"), "run");
    const header = try f.region(key);
    try std.testing.expectError(error.MissingRenderedGlyph, expectLabel(&f, header, "tok/s", 10.5, .medium));
    try f.apply(&timeline, false, &.{});
    try f.t.advance(500);
    try eq(1, f.state.timeline.usage.count());
    const reply = rowRect(&f, f.state.timeline.segments.items.len - 1);
    const spec = b.ui.text.FontSpec{ .px = 11, .weight = .medium, .tnum = true };
    try expectShapedLabel(&f, reply, "120 tok/s", spec);
    try expectShapedLabel(&f, reply, "· 输出 480", spec);
    try expectShapedLabel(&f, reply, "· 总计 180万 tok", spec);

    const later = timeline ++ [_]b.p.Entry{
        .{ .Seq = 3, .RunID = "run", .Kind = "assistant", .Text = "继续检查" },
        .{ .Seq = 4, .RunID = "run", .Kind = "usage", .Text = "{\"output_tokens\":950,\"total_tokens\":2000000}" },
        .{ .Seq = 5, .RunID = "run", .Kind = "assistant", .Text = "已经完成" },
    };
    try f.apply(&later, false, &.{});
    try f.t.advance(500);
    try eq(1, f.state.timeline.usage.count());
    try eq(3, f.state.timeline.usage.get(4).?);
    try expectShapedLabel(&f, rowRect(&f, f.state.timeline.segments.items.len - 1), "· 总计 200万 tok", spec);
}

test "turn header displays hours, minutes and seconds through live rollovers and completion" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    f.t.ctx.scheduler.reduce_motion = true;
    try f.apply(interleaved[0..4], true, &.{});
    try f.start();
    const key = b.keyId(b.keyId(b.id("chat.turn"), "t"), "run");
    const spec = b.ui.text.FontSpec{ .px = 12, .weight = b.weight(540), .tnum = true };
    try f.t.advance(339_000);
    try expectShapedLabel(&f, try f.region(key), "已工作 5:39", spec);
    try f.t.advance(3_260_000);
    try expectShapedLabel(&f, try f.region(key), "已工作 59:59", spec);
    try f.t.advance(1_000);
    try expectShapedLabel(&f, try f.region(key), "已工作 1:00:00", spec);

    f.state.language = .en;
    try f.t.advance(62_000);
    try expectShapedLabel(&f, try f.region(key), "Working for 1:01:02", spec);
    var finished = runs;
    finished[0].State = "completed";
    finished[0].StartedAt = "2026-12-01T01:00:00Z";
    finished[0].FinishedAt = "2026-12-02T02:01:02Z";
    try f.applyData(.{ .Projects = &projects, .Threads = &threads, .Timeline = &interleaved, .CutoffSeq = interleaved.len, .Runs = &finished });
    try f.t.frame();
    try expectShapedLabel(&f, try f.region(key), "Worked for 25:01:02", spec);
}

test "RTX 5070 live reasoning merges full notes and stays expanded between independent tool disclosures" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    // This test covers the merge and the manual disclosure contract. Auto-fold
    // (6a85262) folds superseded live steps and has its own tests.
    f.state.auto_fold = false;
    f.t.ctx.palette = b.ui.theme.palette(.spring_missive, false);
    f.t.ctx.scheduler.reduce_motion = true;
    try f.apply(interleaved[0..4], true, &.{});
    try f.start();
    try expect(std.mem.sliceTo(&f.t.stats.adapter_name, 0).len > 0);
    const receipt = b.keyId(b.keyId(b.id("chat.turn"), "t"), "run");
    const now = b.keyId(b.id("trace.now"), "run");
    const turn = try expectTurnDivider(&f, receipt);
    try expectShapedLabel(&f, turn, "已工作 0 秒", .{ .px = 12, .weight = b.weight(540), .tnum = true });
    const notes = b.chat.entryKey("t", interleaved[0]);
    const first_tool = b.chat.entryKey("t", interleaved[2]);
    const live_notes = b.chat.entryKey("t", interleaved[3]);
    const second_tool = b.chat.entryKey("t", interleaved[4]);
    const head = try f.region(notes);
    const tail = try f.region(live_notes);
    try eq(@as(f32, 24), head.h);
    try expectShapedLabel(&f, head, "思考了 3 秒 · 2 段", .{ .px = 12, .weight = b.weight(540), .tnum = true });
    try expectShapedLabel(&f, tail, "思考中", .{ .px = 12, .weight = b.weight(540), .tnum = true });
    try strings("Inspect the parser.  \n\nKeep the buffered bytes.", f.state.timeline.docs.get(notes).?.doc.source);
    try expectLabel(&f, rowRect(&f, 1), "Inspect the parser.", 13.5, .regular);
    try expectLabel(&f, rowRect(&f, 1), "Keep the buffered bytes.", 13.5, .regular);
    try expectLabel(&f, rowRect(&f, 3), "Check the caller.", 13.5, .regular);
    const stepbar = try f.region(first_tool);
    try expect(turn.bottom() < head.y and head.bottom() < stepbar.y and stepbar.bottom() < tail.y);
    try expectShapedLabel(&f, stepbar, "调用了 1 个工具", .{ .px = 12.5, .weight = b.weight(450), .tnum = true });
    try eq(tail.y + 1, (try f.region(b.id("trace.stop"))).y);
    try std.testing.expectError(error.MissingVisibleControl, f.region(now));
    for (f.t.ctx.scene.items.items) |it| {
        const q = it.i.rect;
        if (q[0] >= head.x and q[0] < head.x + 29 and q[1] >= head.bottom() and q[1] < stepbar.y)
            try expect(q[2] != 2 or q[3] < 8);
    }
    try f.click(notes);
    try eq(@as(f64, 30), f.state.timeline.list.rowHeight(1));
    try expectLabel(&f, try f.region(notes), "Inspect the parser.", 12, .regular);
    try f.click(b.id("trace.stop"));
    try strings("run", (try f.one()).cancel_run.RunID);
    try f.apply(interleaved[0..5], true, &.{});
    try f.t.frame();
    const active = try f.region(second_tool);
    try eq(@as(f32, 26), active.h);
    try expectLabel(&f, active, "正在读取", 12.5, .medium);
    try expectShapedLabel(&f, active, "调用了 1 个工具", .{ .px = 11.5, .weight = .medium, .tnum = true });
    try eq(false, f.state.timeline.step_choice.get(notes).?);
    try f.click(first_tool);
    _ = try f.region(b.w.childId(first_tool, b.id("trace.step")));
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.w.childId(second_tool, b.id("trace.step"))));
    try f.apply(&interleaved, true, &.{});
    try f.t.frame();
    try f.t.frame();
    try expect((try f.region(second_tool)).y > (try f.region(live_notes)).bottom());
    try expectLabel(&f, rowRect(&f, 5), "reply", 15, .semibold);
    try std.testing.expectError(error.MissingVisibleControl, f.region(now));
    var rows = interleaved;
    rows[5].Status = "completed";
    try f.apply(&rows, true, &.{});
    try f.t.frame();
    try expectLabel(&f, try f.region(now), "正在回复", 12.5, .medium);
    try f.escape();
    try strings("run", (try f.one()).cancel_run.RunID);
}

test "Codex completed reasoning items stay live in the top reasoning header without a duplicate bottom status row" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    f.state.auto_fold = false;
    f.store.connected = true;
    f.t.ctx.scheduler.reduce_motion = true;
    const codex_rows = [_]b.p.Entry{
        .{ .ID = "r1", .Seq = 1, .RunID = "run", .Kind = "reasoning", .Status = "completed", .StartedAt = "2026-04-12T10:00:00Z", .EndedAt = "2026-04-12T10:00:01Z", .Text = "**Restructuring the report**" },
        .{ .ID = "r2", .Seq = 2, .RunID = "run", .Kind = "reasoning", .Status = "completed", .StartedAt = "2026-04-12T10:00:01Z", .EndedAt = "2026-04-12T10:00:02Z", .Text = "**我正在重构报表项目标题**" },
        .{ .ID = "r3", .Seq = 3, .RunID = "run", .Kind = "reasoning", .Status = "completed", .StartedAt = "2026-04-12T10:00:02Z", .EndedAt = "2026-04-12T10:00:02Z", .Text = "**核实报表数据源和口径**" },
    };
    try f.apply(&codex_rows, true, &.{});
    try f.start();
    const notes_key = b.chat.entryKey("t", codex_rows[0]);
    const now = b.keyId(b.id("trace.now"), "run");
    const head = try f.region(notes_key);
    try expectShapedLabel(&f, head, "思考中 · 3 段", .{ .px = 12, .weight = b.weight(540), .tnum = true });
    try eq(head.y + 1, (try f.region(b.id("trace.stop"))).y);
    try std.testing.expectError(error.MissingVisibleControl, f.region(now));

    // Once the next step (e.g. a tool call) starts, the reasoning header settles to its duration.
    const with_tool = codex_rows ++ [_]b.p.Entry{
        .{ .ID = "t1", .Seq = 4, .RunID = "run", .Kind = "tool", .Title = "read_file", .Status = "running", .StartedAt = "2026-04-12T10:00:03Z", .Text = "{\"Path\":\"a.zig\"}" },
    };
    try f.apply(&with_tool, true, &.{});
    try f.t.frame();
    const settled_head = try f.region(notes_key);
    try expectShapedLabel(&f, settled_head, "思考了 2 秒 · 3 段", .{ .px = 12, .weight = b.weight(540), .tnum = true });
}

test "RTX 5070 settled receipt reveals default-open reasoning and separate tool segments above a single final reply" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    f.t.ctx.scheduler.reduce_motion = true;
    try f.apply(&interleaved, false, &.{});
    try f.start();
    try expect(std.mem.sliceTo(&f.t.stats.adapter_name, 0).len > 0);
    const key = b.keyId(b.keyId(b.id("chat.turn"), "t"), "run");
    const header = try expectTurnDivider(&f, key);
    try expectShapedLabel(&f, header, "已工作 4 秒", .{ .px = 12, .weight = .medium, .tnum = true });
    const meta_spec = b.ui.text.FontSpec{ .px = 11.5, .weight = .medium, .tnum = true };
    try expectShapedLabel(&f, header, "调用了 2 个工具", meta_spec);
    try expectShapedLabel(&f, header, "编辑了 1 次", meta_spec);
    try expectShapedLabel(&f, header, "思考 3 次", meta_spec);
    try eq(2, f.state.timeline.segments.items.len);
    try expect(f.state.timeline.segments.items[1].omit_avatar);
    const reply = rowRect(&f, 1);
    try expectLabel(&f, rect(reply.x, reply.y, reply.w, 26), "reply", 15, .semibold);
    const usage_spec = b.ui.text.FontSpec{ .px = 11, .weight = .medium, .tnum = true };
    try expectShapedLabel(&f, reply, "输出 480", usage_spec);
    try expectShapedLabel(&f, reply, "· 总计 1680 tok", usage_spec);
    try f.click(key);
    try f.t.frame();
    try eq(6, f.state.timeline.segments.items.len);
    try expectLabel(&f, rowRect(&f, 1), "Keep the buffered bytes.", 13.5, .regular);
    try expectLabel(&f, rowRect(&f, 3), "Check the caller.", 13.5, .regular);
    const first = b.chat.entryKey("t", interleaved[2]);
    const second = b.chat.entryKey("t", interleaved[4]);
    try f.click(second);
    const tile = try f.region(b.w.childId(second, b.id("trace.step")));
    try eq(@as(f32, 28), tile.h);
    // The turn has settled, but this particular tool has no completion event.
    try expectLabel(&f, tile, "读取", 12.5, .regular);
    try std.testing.expectError(error.MissingRenderedGlyph, expectLabel(&f, tile, "已读取", 12.5, .regular));
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.w.childId(first, b.id("trace.step"))));
    const notes = b.chat.entryKey("t", interleaved[0]);
    try f.click(notes);
    try eq(false, f.state.timeline.step_choice.get(notes).?);
    try eq(@as(f64, 30), f.state.timeline.list.rowHeight(1));
    var untimed = interleaved;
    for (&untimed) |*entry| {
        entry.StartedAt = "";
        entry.EndedAt = "";
    }
    try f.apply(&untimed, false, &.{});
    try f.t.frame();
    try expectShapedLabel(&f, try f.region(key), "调用了 2 个工具", .{ .px = 12, .weight = .medium, .tnum = true });
    try expectShapedLabel(&f, try f.region(key), "思考 3 次", meta_spec);
}

test "opening a receipt above a tall final reply preserves the clicked header on every frame" {
    for ([_]f32{ 1, 1.25 }) |scale| {
        var f = try Fixture.init();
        defer f.deinit();
        f.t.scale = scale;
        f.store.connected = true;
        const earlier: [18][6]u8 = @splat("Past\n\n".*);
        const detail: [5][9]u8 = @splat("Details\n\n".*);
        const reply: [11][7]u8 = @splat("Reply\n\n".*);
        const prefix = [_]b.p.Entry{
            .{ .Seq = 1, .Kind = "user", .Text = "A previous question" },
            .{ .Seq = 2, .Kind = "assistant", .Text = std.mem.asBytes(&earlier) },
            .{ .Seq = 3, .Kind = "user", .Text = "What changed?" },
            .{ .Seq = 4, .Kind = "assistant", .RunID = "run", .Text = std.mem.asBytes(&detail) },
        };
        // Exercise both the transient scroll clamp of a short insert and a
        // multi-screen receipt with 138 tools interleaved with progress notes.
        var entries: [prefix.len + 23 * 7]b.p.Entry = undefined;
        @memcpy(entries[0..prefix.len], &prefix);
        const groups: usize = if (scale == 1) 1 else 23;
        const rows = entries[0 .. prefix.len + groups * 7];
        for (rows[prefix.len..], prefix.len..) |*entry, i| {
            const seq = i + 1;
            entry.* = if ((seq - prefix.len) % 7 == 0)
                .{ .Seq = @intCast(seq), .Kind = "assistant", .RunID = "run", .Text = if (seq == rows.len) std.mem.asBytes(&reply) else "Progress" }
            else
                .{ .Seq = @intCast(seq), .Kind = "tool", .RunID = "run", .Title = "read_file", .Status = "completed" };
        }
        try f.apply(rows, false, &.{});
        try f.start();
        try f.t.advance(500);
        const list = &f.state.timeline.list;
        const key = b.keyId(b.keyId(b.id("chat.turn"), "t"), "run");
        const before = try f.region(key);
        const scroll = list.scroll_y;
        const closed = list.totalHeight();
        try expect(scroll > 0 and list.following_bottom);
        var last = closed;
        // Open, reverse twice while moving, then close all the way.
        for ([_]usize{ 5, 2, 20, 21 }, 0..) |frames, n| {
            const opening = n % 2 == 0;
            try f.click(key);
            for (0..frames) |frame| {
                try f.t.advance(16);
                const head = try f.region(key);
                try eq(before.x, head.x);
                try eq(before.y, head.y);
                try std.testing.expectApproxEqAbs(scroll, list.scroll_y, 0.001);
                const height = list.totalHeight();
                try expect(if (opening) height >= last - 0.001 else height <= last + 0.001);
                if (n == 0 and frame == 0) {
                    try expect(height > closed and height - closed < 20);
                    try eq(@as(f64, 0), list.rowHeight(5));
                    try std.testing.expectError(error.MissingVisibleControl, f.region(b.chat.entryKey("t", rows[4])));
                }
                last = height;
            }
            if (n == 2) {
                try expect(list.rowHeight(5) > 0 and last > closed + 100);
                if (groups > 1) try expect(last - closed > 2 * list.viewport_h);
            }
        }
        try std.testing.expectApproxEqAbs(closed, last, 0.001);
        f.t.ctx.scheduler.reduce_motion = true;
        try f.click(key);
        try f.t.frame();
        try eq(before.y, (try f.region(key)).y);
        try expect(list.totalHeight() > closed + 100);
    }
}

test "all runtime tool rows show the action, target, changes and status without a second tool label" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    const rows = [_]b.p.Entry{
        .{ .Seq = 1, .Kind = "tool", .Title = "File changes", .Text = "--- a/D:\\repo\\chat.zig\n+++ b/D:\\repo\\chat.zig\n@@ -1 +1 @@\n-old\n+new", .Status = "completed" },
        .{ .Seq = 2, .Kind = "tool", .Title = "Shell · powershell.exe -Command '[Console]::OutputEncoding=[Text.Encoding]::UTF8\nGet-Content gui/src/main.zig'", .Status = "completed" },
        .{ .Seq = 3, .Kind = "tool", .Title = "Shell · pwsh -Command '[Console]::OutputEncoding=[Text.Encoding]::UTF8\ngit status -sb'", .Status = "completed" },
        .{ .Seq = 4, .Kind = "tool", .Title = "Edit", .Text = "{\"file_path\":\"/repo/app.js\",\"old_string\":\"a\",\"new_string\":\"b\"}\nUpdated", .Status = "completed" },
        .{ .Seq = 5, .Kind = "tool", .Title = "view_file", .Text = "{\"AbsolutePath\":\"D:/repo/agent.zig\"}", .Status = "completed" },
        .{ .Seq = 6, .Kind = "tool", .Title = "read", .Text = "{\"path\":\"src/pi.ts\"}\ncontents", .Status = "completed" },
        .{ .Seq = 7, .Kind = "tool", .Title = "shell", .Text = "{\"cmd\":\"zig build\"}\nOK", .Status = "completed" },
        .{ .Seq = 8, .Kind = "tool", .Title = "apply_patch", .Text = "{\"patchText\":\"*** Begin Patch\\n*** Update File: example.go\\n@@\\n-old\\n+new\\n*** End Patch\"}", .Status = "completed" },
        .{ .Seq = 9, .Kind = "tool", .Title = "Get-Content -Raw D:/repo/legacy.zig", .Status = "completed" },
    };
    try f.apply(&rows, false, &.{});
    try f.start();
    try eq(3, f.state.timeline.segments.items[0].edits);
    try f.click(b.chat.entryKey("t", rows[0]));
    try f.t.advance(420);
    const labels = [_][3][]const u8{
        .{ "已编辑", "chat.zig", "fileChange" },
        .{ "已读取", "gui/src/main.zig", "Get-Content" },
        .{ "已执行", "git status -sb", "pwsh" },
        .{ "已编辑", "app.js", "Edit" },
        .{ "已读取", "agent.zig", "view_file" },
        .{ "已读取", "src/pi.ts", "read" },
        .{ "已执行", "zig build", "shell" },
        .{ "已编辑", "example.go", "apply_patch" },
        .{ "已读取", "legacy.zig", "Get-Content" },
    };
    for (rows, labels) |entry, parts| {
        const tile = try f.region(b.w.childId(b.chat.entryKey("t", entry), b.id("trace.step")));
        try expectLabel(&f, tile, parts[0], 12.5, .regular);
        try expectLabel(&f, tile, parts[1], 12.5, .regular);
        try std.testing.expectError(error.MissingRenderedGlyph, expectLabel(&f, tile, parts[2], 11, .regular));
        if (b.same(parts[0], "已编辑")) {
            const spec = b.ui.text.FontSpec{ .px = 11.5, .weight = .medium, .tnum = true, .mono = true };
            try expectShapedLabel(&f, tile, "+1", spec);
            try expectShapedLabel(&f, tile, "−1", spec);
        }
        try expectLabel(&f, tile, "已完成", 12, .regular);
    }
    var failed = rows;
    failed[0].Status = "failed";
    try f.apply(&failed, false, &.{});
    try f.t.frame();
    const first = try f.region(b.w.childId(b.chat.entryKey("t", failed[0]), b.id("trace.step")));
    try expectLabel(&f, first, "编辑", 12.5, .regular);
    try expectLabel(&f, first, "失败", 12, .regular);
    try std.testing.expectError(error.MissingRenderedGlyph, expectLabel(&f, first, "已编辑", 12.5, .regular));
}

test "RTX 5070 only genuinely overlapping consecutive tool steps receive a cyan rail" {
    var f = try Fixture.init();
    defer f.deinit();
    var rows = [_]b.p.Entry{
        .{ .Seq = 1, .Kind = "tool", .Title = "ls", .StartedAt = "2026-12-01T01:00:00Z", .EndedAt = "2026-12-01T01:00:01Z" },
        .{ .Seq = 2, .Kind = "tool", .Title = "read_file", .StartedAt = "2026-12-01T01:00:01Z", .EndedAt = "2026-12-01T01:00:02Z" },
    };
    try f.apply(&rows, false, &.{});
    try f.start();
    try expect(std.mem.sliceTo(&f.t.stats.adapter_name, 0).len > 0);
    const key = b.chat.entryKey("t", rows[0]);
    try f.click(key);
    const first = try f.region(b.w.childId(key, b.id("trace.step")));
    const rail = rect(first.x - 9, first.y, 2, 28);
    for (f.t.ctx.scene.items.items) |it| {
        if (it.i.rect[0] == rail.x and it.i.rect[1] == rail.y) try expect(it.i.rect[2] != 2);
    }
    rows[1].StartedAt = "2026-12-01T01:00:00.999Z";
    try f.apply(&rows, false, &.{});
    try f.t.frame();
    const cyan = b.ui.theme.withAlpha(f.t.ctx.palette.run_accent, 0.45);
    try expect(hasFill(&f, rail, cyan));
    try expect(hasFill(&f, rect(rail.x, rail.bottom(), 2, 28), cyan));
}

test "RTX 5070 compressed folders disclose numbered syntax-colored diffs and exact character washes" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    const e = b.p.Entry{ .Seq = 1, .Kind = "changes", .Text =
        \\{"files":[{"path":"z.zig","status":"A","added":5},{"path":"internal/zui/ui/glass.zig","status":"M","diff":"@@ -41,2 +73,2 @@\n const n = 0;\n-const answer = 40;\n+const answer = 42;"},{"path":"internal/zui/ui/App.zig","status":"A","added":3}]}
    };
    try f.apply(&.{e}, false, &.{});
    try f.start();
    try expect(std.mem.sliceTo(&f.t.stats.adapter_name, 0).len > 0);
    const key = b.chat.entryKey("t", e);
    const folder = b.keyId(b.keyId(key, "folder"), "internal/zui/ui");
    const dir = try f.region(folder);
    const toggle = try f.region(key);
    try expectShapedLabel(&f, rect(dir.x, toggle.y, toggle.x - dir.x, toggle.h), "3 个已更改的文件", .{ .px = 12.5, .weight = b.weight(580), .tnum = true });
    const view_id = b.keyId(key, "view");
    try expectLabel(&f, try f.region(view_id), "打开差异", 12, .medium);
    try f.click(view_id);
    try expect((try f.one()) == .open_changes);
    try expectFontLabel(&f, dir, "internal/zui/ui", 12.5, .regular, true);
    const file = b.keyId(key, "internal/zui/ui/glass.zig");
    try std.testing.expectError(error.MissingVisibleControl, f.region(file));
    try f.click(folder);
    try f.t.advance(210);
    const tile = try f.region(file);
    try eq(dir.y + 60, tile.y);
    try expect(tile.x > dir.x);
    try expectFontLabel(&f, tile, "glass.zig", 12.5, .regular, true);
    try expectLabel(&f, tile, "M", 11, .medium);
    try f.click(file);
    const pad = rect(tile.x + 13, tile.bottom() + 36, tile.w - 20, 22);
    const number = b.ui.text.FontSpec{ .px = 11.5, .mono = true, .tnum = true, .liga = false };
    const old = rect(pad.x, pad.y + 22, 44.5, 22);
    const new = rect(pad.x, pad.y + 2 * 22, 44.5, 22);
    try expectShapedLabel(&f, old, "42", number);
    try expectShapedLabel(&f, new, "74", number);
    const palette = f.t.ctx.palette;
    try expect(hasFill(&f, rect(pad.x, old.y, 2.5, 22), b.ui.theme.hex(if (palette.dark) 0xF87171 else 0xDC2626)));
    try expect(hasFill(&f, rect(pad.x, new.y, 2.5, 22), b.ui.theme.hex(if (palette.dark) 0x4ADE80 else 0x16A34A)));
    try expectFontLabel(&f, pad, "const", 12, .regular, true);
    var line = try f.t.ctx.text.shapeSingleLine("const answer = 42;", .{ .px = 12, .mono = true, .tnum = true, .liga = false });
    defer line.deinit();
    const start = line.xForByteOffset("const answer = 4".len);
    const end = line.xForByteOffset("const answer = 42".len);
    var marked: usize = 0;
    var keywords: usize = 0;
    for (f.t.ctx.scene.items.items) |item| {
        const q = item.i.rect;
        if (q[1] < old.y or q[1] >= new.bottom() or q[0] < pad.x or q[0] >= pad.right()) continue;
        try expect(!(q[2] == 9 and q[3] == 2));
        if (item.i.color[3] == b.ui.theme.withAlpha(palette.diff_add, if (q[1] < new.y) (if (palette.dark) @as(f32, 0.28) else 0.24) else 0.26)[3] and q[3] == 18) {
            try std.testing.expectApproxEqAbs(pad.x + 46.5 + start, q[0], 0.1);
            try std.testing.expectApproxEqAbs(end - start, q[2], 0.1);
            marked += 1;
        }
        if (std.meta.eql(item.i.color, f.t.ctx.palette.accent2) and q[0] >= pad.x + 46.5 and q[0] < pad.x + 91.5) keywords += 1;
    }
    try eq(@as(usize, 2), marked);
    try expect(keywords >= 8);
    const pixels = try f.t.readbackBGRA(a);
    defer a.free(pixels);
    _ = try signature(f.t, pixels, rect(new.x, new.y, 210, new.h));
    try f.click(folder);
    try f.t.advance(210);
    try std.testing.expectError(error.MissingVisibleControl, f.region(file));
    try f.click(folder);
    try f.t.advance(210);
    try expect(f.state.timeline.diff_files_expanded.contains(file));
    try expectShapedLabel(&f, new, "74", number);
}

test "RTX 5070 CLI launchpad, tab sidebar, terminal workbench viewport and host actions" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    f.state.surface = .cli;
    f.state.language = .zh_CN;
    f.state.cli_host_label = "Tern";
    f.state.cli_shell_label = "Nushell (nu)";
    try f.apply(&.{}, false, &.{});
    try f.start();
    try f.t.advance(250);
    try expect(std.mem.sliceTo(&f.t.stats.adapter_name, 0).len > 0);
    try expect(f.state.cli_terminal_rect.isEmpty());
    try expectLabel(&f, f.t.ctx.viewport, "暂无运行中的终端", 12, .regular);
    try expectLabel(&f, f.state.stage_rect, "在 Kephal 启动终端", 18.5, b.weight(650));
    var cards: [6]b.R = undefined;
    for ([_][]const u8{ "claude", "codex", "agy", "pi", "dim", "shell" }, 0..) |kind, i| {
        cards[i] = try f.region(b.keyId(b.id("cli.agent"), kind));
        try expectLabel(&f, cards[i], b.cli_stage.displayName(&f.state, kind), 13, .medium);
    }
    try eq(cards[0].y, cards[2].y);
    try eq(cards[0].x, cards[3].x);
    try expect(cards[3].y > cards[0].bottom());
    const target = try f.region(b.id("cli.target"));
    try eq(@as(f32, 32), target.h);
    try expect(target.bottom() < cards[0].y);
    try f.click(b.id("cli.target"));
    try f.click(b.keyId(b.id("cli.target.option"), "codex"));
    try f.t.advance(300);
    try f.click(b.id("cli.prompt"));
    try f.t.textInput("检查布局");
    try f.t.frame();
    try f.click(b.id("cli.launch"));
    const spawn = (try f.one()).cli_spawn;
    try strings("codex", spawn.agent);
    try strings("检查布局", spawn.prompt);
    try strings("p", spawn.project_id);
    try expect(!f.state.cli_composing);
    f.state.cli_tabs = &.{
        .{ .block_id = "alpha", .title = "Parser review", .cwd = "D:/code/Akivili", .live = true, .agent_kind = "codex", .host_kind = "tern", .host_label = "Tern", .shell_label = "nu" },
        .{ .block_id = "beta", .title = "Shell logs", .cwd = "D:/logs", .exited = true },
    };
    f.state.active_cli_block = "alpha";
    try f.t.frame();
    const stage = f.state.stage_rect;
    const head = rect(stage.x, stage.y, stage.w, 38);
    const vt = f.state.cli_terminal_rect;
    try eq(head.bottom(), vt.y);
    try eq(stage.w, vt.w);
    try eq(stage.bottom(), vt.bottom());
    try expect(!vt.isEmpty());
    try expectLabel(&f, head, "Parser review", 12.5, .medium);
    try expectShapedLabel(&f, head, "nu", .{ .px = 11, .mono = true, .weight = b.weight(520) });
    try expectLabel(&f, head, "Tern", 11, .medium);
    const tab = b.keyId(b.id("cli.tab"), "beta");
    const tab_area = try f.region(tab);
    try expectLabel(&f, tab_area, "Shell logs", 13, .medium);
    try expectLabel(&f, tab_area, "D:/logs", 11, .regular);
    try f.click(tab);
    try strings("beta", (try f.one()).cli_select_tab);
    try f.click(b.keyId(tab, "close"));
    try strings("beta", (try f.one()).cli_close_tab);
    // Live CLI tabs hide Reopen; exited tabs expose it (Go parity).
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("cli.reopen")));
    f.state.active_cli_block = "beta";
    try f.t.frame();
    try f.click(b.id("cli.reopen"));
    try strings("beta", (try f.one()).cli_reopen_tab);
    f.state.active_cli_block = "alpha";
    try f.t.frame();
    try f.click(b.id("cli.settings"));
    try expect((try f.one()) == .open_terminal_settings);
    try f.click(b.id("cli.close"));
    try strings("alpha", (try f.one()).cli_close_tab);
    try f.click(b.id("new.thread"));
    try expect(f.state.cli_composing and f.state.cli_terminal_rect.isEmpty());
    try f.click(b.id("cli.back"));
    try strings("alpha", (try f.one()).cli_select_tab);
    try f.t.frame();
    try f.t.keyDown(@fromBackingInt('N'), .{ .ctrl = true });
    try f.t.frame();
    try expect(f.state.cli_composing and f.state.cli_terminal_rect.isEmpty());
    try f.click(b.id("cli.settings"));
    try expect((try f.one()) == .open_terminal_settings);
    f.state.surface = .desktop;
    try f.t.frame();
    try expect(f.state.cli_terminal_rect.isEmpty());
    try std.testing.expectError(error.MissingVisibleControl, f.region(tab));
}

test "thinking, tools and streaming replies share a stable tail even when the next event interrupts a fold" {
    for ([_]f32{ 1, 1.25, 1.5 }) |scale| {
        var f = try Fixture.init();
        defer f.deinit();
        f.store.connected = true;
        f.state.language = .zh_CN;
        f.t.scale = scale;
        var rows: [23]b.p.Entry = undefined;
        for (rows[0..16], 0..) |*entry, i| {
            entry.* = .{ .Seq = @intCast(i + 1), .Kind = "assistant", .Text = "Earlier message." };
        }
        rows[16] = .{ .Seq = 17, .ID = "user", .Kind = "input", .Text = "检查状态", .RunID = "run" };
        for (rows[17..20], 0..) |*entry, i| {
            entry.* = .{ .Seq = @intCast(18 + i), .Kind = "tool", .Title = "shell", .Text = "git status", .Status = "completed", .RunID = "run" };
        }
        rows[20] = .{ .Seq = 21, .ID = "a", .Kind = "assistant", .Text = "开始流式输出", .Status = "streaming", .RunID = "run" };
        rows[21] = .{ .Seq = 22, .Kind = "tool", .Title = "shell", .Text = "git status", .Status = "running", .RunID = "run" };
        rows[22] = .{ .Seq = 23, .ID = "b", .Kind = "assistant", .Text = "第二次流式输出", .Status = "streaming", .RunID = "run" };
        try f.apply(rows[0..17], true, &.{});
        try f.start();
        try f.t.advance(500);
        try f.t.frame();
        const s = &f.state.timeline;
        const stop_id = b.id("trace.stop");
        const home = try f.region(stop_id);
        try expect(s.list.scroll_y > 0);
        var largest: f64 = 0;
        for ([_]usize{ 20, 21, 21, 22, 23, 23, 23 }, 0..) |n, k| {
            if (k == 2) rows[20].Status = "completed";
            if (k == 5) rows[22].Status = "completed";
            if (k == 6) rows[22].Status = "streaming";
            try f.apply(rows[0..n], true, &.{});
            // Interrupt the 280 ms fold in mid-flight at fractional scales.
            const frames: usize = if (scale != 1 and k >= 1 and k <= 3) 7 else 42;
            for (0..frames) |frame| {
                const before = s.list.scroll_y;
                try f.t.advance(8);
                const stop = try f.region(stop_id);
                var targets: usize = 0;
                for (f.t.ctx.layout.regions.items) |hit| {
                    if (hit.id == stop_id and !hit.rect.intersect(hit.clip).isEmpty()) targets += 1;
                }
                try eq(@as(usize, 1), targets);
                try eq(home.x, stop.x);
                try expectLabel(&f, stop, "中断", 11.5, .medium);
                try expect(s.list.following_bottom);
                try std.testing.expectApproxEqAbs(@as(f32, 0), s.paint_offset, 0.2);
                const delta = @abs(s.list.scroll_y - before);
                largest = @max(largest, delta);
                if (frame == 0) try expect(delta <= 4);
                if (k >= 5 or (scale == 1 and k == 2)) {
                    try eq(@as(f64, 0), delta);
                    try std.testing.expectApproxEqAbs(home.y, stop.y, 1);
                }
            }
        }
        std.debug.print("live handoff @{d} | largest movement {d:.2} DIP per 8 ms\n", .{ scale, largest });
        try expect(largest > 0 and largest <= 9);
        try expect(s.reply_intro == null);
        try expectLabel(&f, rowRect(&f, s.segments.items.len - 1), "第二次流式输出", 15, .regular);
        try f.click(stop_id);
        try strings("run", (try f.one()).cancel_run.RunID);
    }
}

test "first live text keeps the standalone status anchored, including a reduced-motion handoff" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    f.state.language = .zh_CN;
    f.state.auto_fold = false;
    var rows: [19]b.p.Entry = undefined;
    for (rows[0..16], 0..) |*entry, i| {
        entry.* = .{ .Seq = @intCast(i + 1), .Kind = "assistant", .Text = "Earlier message." };
    }
    rows[16] = .{ .Seq = 17, .Kind = "input", .Text = "继续", .RunID = "run" };
    rows[17] = .{ .Seq = 18, .Kind = "assistant", .Text = "开始检查。", .Status = "streaming", .RunID = "run" };
    rows[18] = .{ .Seq = 19, .Kind = "tool", .Title = "shell", .Text = "git status", .Status = "running", .RunID = "run" };
    try f.apply(rows[0..17], true, &.{});
    try f.start();
    try f.t.advance(500);
    const home = try f.region(b.id("trace.stop"));
    const s = &f.state.timeline;
    const start = s.list.scroll_y;
    var largest: f64 = 0;
    try f.apply(rows[0..18], true, &.{});
    for (0..8) |frame| {
        const prev = s.list.scroll_y;
        try f.t.advance(8);
        const stop = try f.region(b.id("trace.stop"));
        try eq(home.x, stop.x);
        try std.testing.expectApproxEqAbs(home.y, stop.y, 1);
        largest = @max(largest, @abs(s.list.scroll_y - prev));
        if (frame == 0) try eq(start, s.list.scroll_y);
    }
    std.debug.print("first line | largest movement {d:.2} DIP per 8 ms\n", .{largest});
    try expect(largest <= 4);
    try expect(s.list.scroll_y > start and s.reply_intro != null);
    f.t.ctx.scheduler.reduce_motion = true;
    try f.t.advance(8);
    try expect(s.reply_intro == null);
    try expectLabel(&f, rowRect(&f, s.segments.items.len - 1), "开始检查。", 15, .regular);
    try f.apply(&rows, true, &.{});
    try f.t.advance(8);
    const settled = s.list.scroll_y;
    f.t.ctx.scheduler.reduce_motion = false;
    try f.t.advance(400);
    try eq(settled, s.list.scroll_y);
    try std.testing.expectApproxEqAbs(home.y, (try f.region(b.id("trace.stop"))).y, 1);
}

test "a live reasoning block opens and hands its margin to the reply without a first-frame jump" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    f.state.language = .zh_CN;
    var rows: [19]b.p.Entry = undefined;
    for (rows[0..16], 0..) |*entry, i| {
        entry.* = .{ .Seq = @intCast(i + 1), .Kind = "assistant", .Text = "Earlier message." };
    }
    rows[16] = .{ .Seq = 17, .Kind = "input", .Text = "继续", .RunID = "run" };
    rows[17] = .{ .Seq = 18, .Kind = "reasoning", .Text = "检查状态。\n\n检查输出。\n\n准备回复。", .Status = "streaming", .RunID = "run" };
    rows[18] = .{ .Seq = 19, .Kind = "assistant", .Text = "检查完毕。", .Status = "streaming", .RunID = "run" };
    try f.apply(rows[0..17], true, &.{});
    try f.start();
    try f.t.advance(500);
    try f.t.frame();
    const s = &f.state.timeline;
    const home = try f.region(b.id("trace.stop"));
    for ([_]usize{ 18, 19 }) |n| {
        if (n == 19) rows[17].Status = "completed";
        try f.apply(rows[0..n], true, &.{});
        var largest: f64 = 0;
        for (0..80) |step| {
            const prev = s.list.scroll_y;
            try f.t.advance(8);
            const delta = @abs(s.list.scroll_y - prev);
            if (step == 0) try expect(delta <= 1);
            largest = @max(largest, delta);
            try std.testing.expectApproxEqAbs(@as(f32, 0), s.paint_offset, 0.2);
            try eq(home.x, (try f.region(b.id("trace.stop"))).x);
        }
        std.debug.print("thinking {d} | largest movement {d:.2} DIP per 8 ms\n", .{ n, largest });
        try expect(largest <= 6);
    }
    try std.testing.expectApproxEqAbs(home.y, (try f.region(b.id("trace.stop"))).y, 1);
    try expectLabel(&f, rowRect(&f, s.segments.items.len - 1), "检查完毕。", 15, .regular);
}

test "streaming Chinese wraps smoothly while the live footer stays above the composer" {
    for ([_]f32{ 1, 1.5 }) |scale| {
        var f = try Fixture.init();
        defer f.deinit();
        f.t.scale = scale;
        f.state.language = .zh_CN;
        var rows: [17]b.p.Entry = undefined;
        for (rows[0..16], 0..) |*entry, i| {
            entry.* = .{ .Seq = @intCast(i + 1), .Kind = "assistant", .Text = "Earlier message." };
        }
        const first = "逐行检查回复文字的换行和底部状态栏的相对位置。";
        const more = "新的文字会逐渐展开，历史记录平滑向上移动，中断按钮应当留在原来的位置。";
        const reply = &rows[16];
        reply.* = .{ .ID = "live", .Seq = 17, .RunID = "run", .Kind = "assistant", .Status = "streaming", .Text = first };
        try f.apply(&rows, true, &.{});
        try f.start();
        try f.t.advance(450);
        const state = &f.state.timeline;
        const list = &state.list;
        const start = list.scroll_y;
        const stop = try f.region(b.id("trace.stop"));
        const gap = f.state.compose.dock_rect.y - stop.y - stop.h / 2;
        try expect(start > 0 and gap >= 55);
        f.store.connected = true;
        reply.Text = first ++ more ++ more;
        try f.apply(&rows, true, &.{});
        var moving: usize = 0;
        var largest: f64 = 0;
        const key = b.chat.entryKey("t", reply.*);
        for (0..280) |_| {
            const before = list.scroll_y;
            try f.t.advance(8);
            try expect(list.following_bottom and list.scroll_y == list.maxScroll());
            try std.testing.expectApproxEqAbs(stop.y, (try f.region(b.id("trace.stop"))).y, 0.75);
            try std.testing.expectApproxEqAbs(@as(f32, 0), state.paint_offset, 0.2);
            const step = list.scroll_y - before;
            try expect(step >= -0.01);
            if (step > 0.01) moving += 1;
            largest = @max(largest, step);
            if (state.streams.get(key).?.shown == reply.Text.len and !state.reply_wrap.?.height.active) break;
        }
        try eq(reply.Text.len, state.streams.get(key).?.shown);
        std.debug.print("stream @{d} | gap {d} | rise {d:.2} | {d} steps | max {d:.2} DIP per 8 ms\n", .{ scale, gap, list.scroll_y - start, moving, largest });
        try expect(list.scroll_y > start + 16 and moving >= 6 and largest <= 5);
        try expect(!state.reply_wrap.?.height.active);

        // A Markdown paragraph also grows progressively. Reduced motion should
        // immediately settle an in-flight wrap, with no delayed second shift.
        reply.Text = first ++ more ++ more ++ "\n\n下一段。";
        try f.apply(&rows, true, &.{});
        for (0..40) |_| {
            try f.t.advance(8);
            if (state.reply_wrap.?.height.active) break;
        }
        try expect(state.reply_wrap.?.height.active);
        f.t.ctx.scheduler.reduce_motion = true;
        try f.t.advance(8);
        try expect(!state.reply_wrap.?.height.active);
        try std.testing.expectApproxEqAbs(stop.y, (try f.region(b.id("trace.stop"))).y, 0.75);
        f.t.ctx.scheduler.reduce_motion = false;

        const viewport = try f.region(b.id("chat.list"));
        try f.t.trackpad(viewport.x + 80, viewport.y + 80, -120);
        try f.t.endTrackpad(false);
        try f.t.advance(16);
        const detached = list.scroll_y;
        reply.Text = first ++ more ++ more ++ "\n\n下一段。\n\n继续回复。";
        try f.apply(&rows, true, &.{});
        for (0..20) |_| try f.t.advance(16);
        try expect(!list.following_bottom and state.reply_wrap == null);
        try std.testing.expectApproxEqAbs(detached, list.scroll_y, 0.01);
    }
}

test "RTX 5070 a screenful of streamed Markdown keeps the reply tail and interrupt visible on the update frame" {
    var f = try Fixture.init();
    defer f.deinit();
    var reply = b.p.Entry{ .Seq = 1, .RunID = "run", .Kind = "assistant", .Text = "Start", .Title = "agy" };
    try f.apply(&.{reply}, true, &.{});
    try f.start();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(a);
    try body.appendSlice(a, "Start\n\n");
    for (0..45) |_| try body.appendSlice(a, "A paragraph with **bold**, inline code and Chinese 中文.\n\n");
    try body.appendSlice(a, "Stream tail.");
    reply.Text = body.items;
    try f.apply(&.{reply}, true, &.{});
    try f.t.frame();
    const stop = try f.region(b.id("trace.stop"));
    const pane = f.state.content_rect;
    const visible = rect(pane.x, pane.y, pane.w, stop.y - pane.y);
    try expectLabel(&f, visible, "Stream tail.", 15, .regular);
    try expectLabel(&f, stop, "Interrupt", 11.5, .medium);
    try expect(f.state.timeline.list.following_bottom);
    try eq(f.state.timeline.list.maxScroll(), f.state.timeline.list.scroll_y);
}

test "an empty workbench opens a project before composing a session" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.store.select("", "");
    try f.store.applySnapshot(try b.p.parse(b.p.Snapshot, a, "{}"), "");
    f.store.connected = true;
    try f.start();
    const button = try f.region(b.id("empty.primary"));
    try eq(@as(f32, 34), button.h);
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("welcome.project")));
    try f.click(b.id("empty.primary"));
    try expect((try f.one()) == .open_project_picker);
    const term_btn = try f.region(b.id("empty.terminal"));
    try eq(@as(f32, 34), term_btn.h);
    _ = try f.region(b.id("workspace.toggle"));
    try f.click(b.id("empty.terminal"));
    try eq(b.Surface.cli, (try f.one()).set_surface);
    f.state.surface = .cli;
    f.state.cli_composing = true;
    try f.t.frame();
    _ = try f.region(b.id("cli.launchpad"));
    try f.click(b.id("cli.launch"));
    const spawn = (try f.one()).cli_spawn;
    try strings("", spawn.project_id);
}

test "RTX 5070 reasoning slot and three-subagent live row keep MyGo geometry" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    f.store.connected = true;
    const rows = [_]b.p.Entry{
        .{ .Seq = 1, .RunID = "run", .Kind = "reasoning", .Text = "检查布局", .Status = "streaming" },
        .{ .Seq = 2, .RunID = "run", .Kind = "subagent", .Title = "Track B", .Text = "{\"executor\":\"codex\"}", .Status = "running" },
        .{ .Seq = 3, .RunID = "run", .Kind = "subagent", .Title = "Track C", .Text = "{\"executor\":\"codex\"}", .Status = "running" },
        .{ .Seq = 4, .RunID = "run", .Kind = "subagent", .Title = "Track A", .Text = "{\"executor\":\"codex\",\"step_count\":2}", .Status = "running" },
        .{ .Seq = 5, .RunID = "run", .Kind = "tool", .Title = "wait_agent", .Status = "inProgress" },
        .{ .Seq = 6, .RunID = "run", .Kind = "assistant", .Text = "Continuing.", .Status = "completed" },
    };
    try f.apply(rows[0..1], true, &.{});
    try f.start();
    const brain_key = b.chat.entryKey("t", rows[0]);
    var head = try f.region(brain_key);
    var found = false;
    for (f.t.ctx.scene.items.items) |it| {
        if (std.meta.eql(it.i.rect, f.t.ctx.pixels(rect(head.x + 5.25, head.y + 5.25, 13.5, 13.5)))) found = true;
    }
    try expect(found);
    try f.apply(&rows, true, &.{});
    try f.t.frame();
    // In the flat part of the shimmer cycle the text has intact glyph quads.
    try f.t.advance(1800);
    try f.t.frame();
    head = try f.region(brain_key);
    found = false;
    for (f.t.ctx.scene.items.items) |it| {
        if (std.meta.eql(it.i.rect, f.t.ctx.pixels(rect(head.x + 5.5, head.y + 5.5, 13, 13))) and std.meta.eql(it.i.color, f.t.ctx.palette.icon_muted)) found = true;
    }
    try expect(found);
    const now = try f.region(b.keyId(b.id("trace.now"), "run"));
    try expectShapedLabel(&f, now, "等待 3 个子智能体", .{ .px = 12.5, .weight = .medium, .tnum = true });
    try expectLabel(&f, now, "·", 11.5, .regular);
    try expectLabel(&f, now, "Track A 第 2 步", 12, .regular);
    // The live segment and the standalone line each own a chip; check the latter's bounds.
    const chip_key = b.keyId(b.id("trace.subagents"), "run");
    var chip: b.R = .{};
    for (f.t.ctx.layout.regions.items) |hit| {
        if (hit.id == chip_key and hit.rect.y >= now.y) chip = hit.rect;
    }
    try eq(@as(f32, 22), chip.h);
    try expectShapedLabel(&f, chip, "3 个子智能体", .{ .px = 11, .weight = b.weight(570), .tnum = true });
    var rings: usize = 0;
    var cores: usize = 0;
    var avatars: usize = 0;
    var badges: usize = 0;
    var loader = false;
    var arc_angle: f32 = 0;
    const c = f.t.ctx;
    const loader_rect = c.pixels(rect(now.x + 7, now.y + (now.h - 14) / 2, 14, 14));
    for (c.scene.items.items) |it| {
        const q = it.i.rect;
        if (!now.contains(.{ .x = q[0] + q[2] / 2, .y = q[1] + q[3] / 2 })) continue;
        if (std.meta.eql(q, loader_rect) and std.meta.eql(it.i.color, c.palette.run_accent)) loader = true;
        if (q[2] == 14 and q[3] == 14 and it.i.radii[0] == 7) cores += 1;
        if (q[2] == 9.5 and q[3] == 9.5) avatars += 1;
        if (q[2] == 15 and q[3] == 15 and it.i.radii[0] == 7.5) badges += 1;
        if (it.i.params[2] == 6 and q[2] == 17.4 and it.i.uv[0] == 1.6) {
            rings += 1;
            arc_angle = it.i.grad[2];
        }
        try expect(!(q[0] == now.x and q[2] == 2 and std.meta.eql(it.i.color, c.palette.wait_accent)));
    }
    try expect(loader and rings == 3 and cores == 3 and avatars == 3 and badges == 1);
    try expect(f.t.frameRequested() and c.next_wake_at == 0);
    const before = try f.t.readbackBGRA(a);
    defer a.free(before);
    const slot = rect(now.x + 4, now.y + (now.h - 20) / 2, 20, 20);
    const signature_before = try signature(f.t, before, slot);
    try f.t.advance(140);
    const after = try f.t.readbackBGRA(a);
    defer a.free(after);
    try expect(signature_before != try signature(f.t, after, slot));
    for (c.scene.items.items) |it| {
        if (it.i.params[2] == 6 and it.i.rect[2] == 17.4) try expect(it.i.grad[2] != arc_angle);
    }
    const approval = b.p.Approval{ .ID = "allow", .ThreadID = "t", .RunID = "run", .Method = "shell", .State = "pending" };
    try f.apply(&rows, true, &.{approval});
    try f.t.frame();
    try f.t.advance(700);
    try f.t.frame();
    const waiting = try f.region(b.keyId(b.id("trace.now"), "run"));
    found = false;
    for (c.scene.items.items) |it| {
        if (std.meta.eql(it.i.rect, c.pixels(rect(waiting.x + 13, waiting.y + (waiting.h - 14) / 2, 14, 14))) and std.meta.eql(it.i.color, c.palette.wait_accent)) found = true;
    }
    try expect(found and !f.t.frameRequested() and c.next_wake_at == 0);
}

test "paced assistant footer becomes interactive after the last ink mark and history scrolls without replay" {
    var f = try Fixture.init();
    defer f.deinit();
    var rows: [82]b.p.Entry = undefined;
    for (rows[0..80], 0..) |*entry, i| entry.* = .{ .Seq = @intCast(i + 1), .Kind = "assistant", .Text = "Historical paragraph." };
    rows[80] = .{ .Seq = 81, .Kind = "assistant", .Text = "A new reply with **styled text** and a [file](file:///test/module.zig)." };
    rows[81] = .{ .Seq = 82, .Kind = "usage", .Text = "{\"output_tokens\":74}" };
    f.store.connected = true;
    try f.apply(rows[0..80], false, &.{});
    try f.start();
    const state = &f.state.timeline;
    const last_history = b.chat.entryKey("t", rows[79]);
    try eq(rows[79].Text.len, state.streams.get(last_history).?.shown);
    try eq(@as(usize, 0), state.streams.get(last_history).?.reveal.len);
    try f.apply(&rows, false, &.{});
    try f.t.frame();
    const reply = b.chat.entryKey("t", rows[80]);
    const copy = b.w.childId(reply, b.id("message.copy"));
    try std.testing.expectError(error.MissingVisibleControl, f.region(copy));
    try std.testing.expectError(error.MissingRenderedGlyph, expectLabel(&f, f.state.content_rect, "Output 74", 11, .medium));
    const initial = state.streams.get(reply).?.shown;
    try expect(initial < rows[80].Text.len);
    try f.t.advance(30);
    const committed = state.streams.get(reply).?.shown;
    try expect(committed > initial);
    state.list.setStickToBottom(false);
    state.list.scrollTo(0);
    try f.t.advance(16);
    try expect(state.list.visibleRange(state.list.viewport_h, 0).last < 79);
    try eq(committed, state.streams.get(reply).?.shown);
    state.list.setStickToBottom(true);
    try f.t.advance(16);
    try expect(state.streams.get(reply).?.shown >= committed);
    var frames: usize = 0;
    while (state.streams.get(reply).?.pacing and frames < 300) : (frames += 1) try f.t.advance(8);
    try eq(rows[80].Text.len, state.streams.get(reply).?.shown);
    try std.testing.expectError(error.MissingVisibleControl, f.region(copy));
    try f.t.advance(361);
    try f.t.frame();
    _ = try f.region(copy);
    try expectShapedLabel(&f, f.state.content_rect, "Output 74", .{ .px = 11, .weight = .medium, .tnum = true });
    try expect(!state.streams.get(reply).?.active(f.t.ctx.now));
    state.list.setStickToBottom(false);
    state.list.scrollTo(0);
    try f.t.frame();
    state.list.setStickToBottom(true);
    try f.t.frame();
    _ = try f.region(copy);
    try eq(@as(usize, 0), state.streams.get(reply).?.reveal.len);
}

test "sidebar splitter grabber pill persists in rail mode and restores via drag, click, or double-click" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.apply(&.{}, false, &.{});
    try f.start();

    const hasGrabberPill = struct {
        fn check(fx: *Fixture, gutter: b.R) bool {
            const c = fx.t.ctx;
            const pill = rect(gutter.x + (gutter.w - 3.0) / 2.0, gutter.y + (gutter.h - 44.0) / 2.0, 3.0, 44.0);
            const expected = c.pixels(pill);
            for (c.scene.items.items) |it| {
                if (std.meta.eql(it.i.rect, expected)) return true;
            }
            return false;
        }
    }.check;

    // 1. Expanded mode stays clean at rest and reveals centered 3x44 floating grabber pill on hover.
    const grip0 = try f.region(b.id("side.resize"));
    try eq(@as(f32, 274), grip0.x);
    try eq(@as(f32, 10), grip0.w);
    try expect(!hasGrabberPill(&f, grip0));
    try f.t.moveMouse(grip0.x + 5, 250);
    try f.t.frame();
    try expect(hasGrabberPill(&f, grip0));

    // 2. Drag left below 148px snaps into 48px icon rail; resize region and hover pill stay present.
    try f.t.mouseDown(grip0.x + 5, 250);
    try f.t.moveMouse(110, 250);
    try f.t.mouseUp(110, 250);
    try f.t.advance(1500);
    try expect(f.state.side.mode == .rail);
    try eq(@as(f32, 68), f.state.content_rect.x);
    const rail_grip = try f.region(b.id("side.resize"));
    try eq(@as(f32, 58), rail_grip.x);
    try eq(@as(f32, 10), rail_grip.w);
    try f.t.moveMouse(rail_grip.x + 5, 250);
    try f.t.frame();
    try expect(hasGrabberPill(&f, rail_grip));

    // 3. Drag right from rail past 108px magnetically restores expanded sidebar.
    try f.t.mouseDown(rail_grip.x + 5, 250);
    try f.t.moveMouse(160, 250);
    try f.t.mouseUp(160, 250);
    try f.t.advance(1500);
    try expect(f.state.side.mode == .expanded);
    try eq(@as(f32, 284), f.state.content_rect.x);

    // 4. Resize to custom width (340px), collapse to rail, then single-click pill (even with 1px jitter) to restore 340px.
    const grip1 = try f.region(b.id("side.resize"));
    try f.t.mouseDown(grip1.x + 5, 250);
    try f.t.moveMouse(350, 250);
    try f.t.mouseUp(350, 250);
    try f.t.frame();
    try eq(@as(f32, 360), f.state.content_rect.x);

    const grip2 = try f.region(b.id("side.resize"));
    try f.t.mouseDown(grip2.x + 5, 250);
    try f.t.moveMouse(100, 250);
    try f.t.mouseUp(100, 250);
    try f.t.advance(1500);
    try expect(f.state.side.mode == .rail);
    const rail_grip2 = try f.region(b.id("side.resize"));
    try f.t.mouseDown(rail_grip2.x + 5, 250);
    try f.t.moveMouse(rail_grip2.x + 6, 250);
    try f.t.mouseUp(rail_grip2.x + 6, 250);
    try f.t.advance(1500);
    try expect(f.state.side.mode == .expanded);
    try eq(@as(f32, 360), f.state.content_rect.x);

    // 5. Double-click grabber pill resets width to 264px and settles cleanly to 0.0 FPS idle.
    const grip3 = try f.region(b.id("side.resize"));
    try f.t.mouseDown(grip3.x + 5, 250);
    try f.t.mouseUp(grip3.x + 5, 250);
    try f.t.frame();
    try f.t.advance(100);
    try f.t.mouseDown(grip3.x + 5, 250);
    try f.t.mouseUp(grip3.x + 5, 250);
    try f.t.frame();
    try f.t.advance(1500);
    try expect(f.state.side.mode == .expanded);
    try eq(@as(f32, 264), f.state.side.width);
    try eq(@as(f32, 284), f.state.content_rect.x);
    try f.t.frame();
    try expect(!f.t.frameRequested() and f.t.ctx.next_wake_at == 0);
}

const FoldStage = enum { thinking, tool, reply };

/// One streamed turn, event by event: reasoning 1, then tool 1, then the reply text.
fn foldRows(stage: FoldStage, buf: *[3]b.p.Entry) []const b.p.Entry {
    buf[0] = .{ .Seq = 1, .ID = "fold.r1", .RunID = "run", .Kind = "reasoning", .Text = "Read the parser first.", .Status = "streaming", .StartedAt = "2026-12-01T01:00:00Z" };
    if (stage == .thinking) return buf[0..1];
    buf[0].Status = "completed";
    buf[0].EndedAt = "2026-12-01T01:00:02Z";
    buf[1] = .{ .Seq = 2, .ID = "fold.t1", .RunID = "run", .Kind = "tool", .Title = "read_file", .Text = "{\"path\":\"src/parser.zig\"}", .Status = "running", .StartedAt = "2026-12-01T01:00:02Z" };
    if (stage == .tool) return buf[0..2];
    buf[1].Status = "completed";
    buf[1].EndedAt = "2026-12-01T01:00:03Z";
    buf[2] = .{ .Seq = 3, .ID = "fold.a1", .RunID = "run", .Kind = "assistant", .Title = "agy", .Text = "Parser fixed.", .EndedAt = "" };
    return buf[0..3];
}

fn foldEvent(f: *Fixture, rows: []const b.p.Entry) !void {
    try f.apply(rows, true, &.{});
    try f.t.advance(600);
}

/// The reasoning body text is on screen at body size, not only as the folded title.
fn reasoningOpen(f: *Fixture) bool {
    expectLabel(f, rowRect(f, 1), "Read the parser first.", 13.5, .regular) catch return false;
    return true;
}

fn toolOpen(f: *Fixture) bool {
    _ = f.region(b.w.childId(b.chat.entryKey("t", .{ .ID = "fold.t1" }), b.id("trace.step"))) catch return false;
    return true;
}

fn replyVisible(f: *Fixture) bool {
    expectLabel(f, rowRect(f, 3), "Parser fixed.", 15, .regular) catch return false;
    return true;
}

fn timelineJson(f: *Fixture) ![]u8 {
    return std.json.Stringify.valueAlloc(a, f.store.timeline, .{});
}

test "auto fold folds each finished step when the next item starts and keeps the reply visible" {
    var f = try Fixture.init();
    defer f.deinit();
    f.t.ctx.scheduler.reduce_motion = true;
    var buf: [3]b.p.Entry = undefined;
    try f.apply(foldRows(.thinking, &buf), true, &.{});
    try f.start();
    try f.t.advance(600);
    try expect(reasoningOpen(&f));

    try foldEvent(&f, foldRows(.tool, &buf));
    try expect(!reasoningOpen(&f));
    try eq(@as(f32, 30), f.state.timeline.list.rowHeight(1));
    try expect(toolOpen(&f));

    try f.apply(foldRows(.reply, &buf), true, &.{});
    const before = try timelineJson(&f);
    defer a.free(before);
    try f.t.advance(600);
    try expect(!reasoningOpen(&f));
    try expect(!toolOpen(&f));
    try expect(replyVisible(&f));
    const after = try timelineJson(&f);
    defer a.free(after);
    try strings(before, after);
}

test "auto fold keeps a step open after the person opens it" {
    var f = try Fixture.init();
    defer f.deinit();
    f.t.ctx.scheduler.reduce_motion = true;
    var buf: [3]b.p.Entry = undefined;
    try f.apply(foldRows(.tool, &buf), true, &.{});
    try f.start();
    try f.t.advance(600);
    try expect(!reasoningOpen(&f));
    try f.click(b.chat.entryKey("t", buf[0]));
    try f.t.advance(600);
    try expect(reasoningOpen(&f));

    try foldEvent(&f, foldRows(.reply, &buf));
    try expect(reasoningOpen(&f));
    try expect(!toolOpen(&f));
    try expect(replyVisible(&f));
}

test "auto fold keeps a running step folded after the person folds it" {
    var f = try Fixture.init();
    defer f.deinit();
    f.t.ctx.scheduler.reduce_motion = true;
    var buf: [3]b.p.Entry = undefined;
    try f.apply(foldRows(.tool, &buf), true, &.{});
    try f.start();
    try f.t.advance(600);
    try expect(toolOpen(&f));
    try f.click(b.chat.entryKey("t", buf[1]));
    try f.t.advance(600);
    try expect(!toolOpen(&f));

    var rows = buf;
    rows[1].OutputHead = "pub fn parse";
    try foldEvent(&f, rows[0..2]);
    try expect(!toolOpen(&f));
    try foldEvent(&f, foldRows(.reply, &buf));
    try expect(!toolOpen(&f));
}

test "with auto fold off no step folds automatically" {
    var f = try Fixture.init();
    defer f.deinit();
    f.t.ctx.scheduler.reduce_motion = true;
    f.state.auto_fold = false;
    var buf: [3]b.p.Entry = undefined;
    try f.apply(foldRows(.thinking, &buf), true, &.{});
    try f.start();
    try f.t.advance(600);
    try expect(reasoningOpen(&f));
    try foldEvent(&f, foldRows(.tool, &buf));
    try expect(reasoningOpen(&f));
    try foldEvent(&f, foldRows(.reply, &buf));
    try expect(reasoningOpen(&f));
    try expect(replyVisible(&f));
}

test "auto fold above the viewport keeps the rows the person reads in place" {
    var f = try Fixture.init();
    defer f.deinit();
    f.t.ctx.scheduler.reduce_motion = true;
    var approvals: [12]b.p.Approval = undefined;
    var ids: [12][8]u8 = undefined;
    for (&approvals, &ids, 0..) |*ap, *slot, i| {
        ap.* = .{ .ThreadID = "t", .ID = try std.fmt.bufPrint(slot, "ask{d}", .{i}), .Digest = "d", .State = "pending", .Method = "shell", .Summary = "Allow this command?" };
    }
    var buf: [3]b.p.Entry = undefined;
    try f.apply(foldRows(.thinking, &buf), true, &approvals);
    try f.start();
    try f.t.advance(600);
    const list = &f.state.timeline.list;
    try f.t.trackpad(820, 320, -360);
    try f.t.endTrackpad(false);
    try f.t.advance(600);
    try expect(!list.following_bottom);
    try expect(list.rowOffset(2) <= list.scroll_y);
    const open_h = list.rowHeight(1);
    // The reader looks at the lowest approval that is on screen.
    var anchor: u64 = 0;
    for (approvals) |ap| {
        const key = b.keyId(b.keyId(b.keyId(b.id("ask"), ap.ID), "d"), "submit");
        if (f.region(key)) |_| anchor = key else |_| {}
    }
    try expect(anchor != 0);
    const y = (try f.region(anchor)).y;

    try f.apply(foldRows(.tool, &buf), true, &approvals);
    try f.t.frame();
    try f.t.frame();
    try eq(y, (try f.region(anchor)).y);
    try f.t.advance(600);
    try eq(y, (try f.region(anchor)).y);
    // Rows above the viewport keep their old height until they paint again.
    // Scroll back up: the reasoning step that folded off screen shows folded.
    try f.t.trackpad(820, 320, -5000);
    try f.t.endTrackpad(false);
    try f.t.advance(600);
    try expect(list.scroll_y == 0);
    try expect(!reasoningOpen(&f));
    try expect(list.rowHeight(1) < open_h);
}

test "auto fold keeps step state when the person opens the completed turn again" {
    var f = try Fixture.init();
    defer f.deinit();
    f.t.ctx.scheduler.reduce_motion = true;
    var buf: [3]b.p.Entry = undefined;
    try f.apply(foldRows(.thinking, &buf), true, &.{});
    try f.start();
    try f.t.advance(600);
    try foldEvent(&f, foldRows(.tool, &buf));
    try foldEvent(&f, foldRows(.reply, &buf));
    try expect(!reasoningOpen(&f));
    try expect(!toolOpen(&f));
    // The person opens tool 1 while the reply streams. Reasoning 1 stays auto-folded.
    try f.click(b.chat.entryKey("t", buf[1]));
    try f.t.advance(600);
    try expect(toolOpen(&f));

    // The turn completes. The turn fold of the completed turn hides its steps.
    var rows = buf;
    rows[2].EndedAt = "2026-12-01T01:00:04Z";
    try f.apply(&rows, false, &.{});
    try f.t.advance(600);
    const turn = b.keyId(b.keyId(b.id("chat.turn"), "t"), "run");
    try expect(!f.state.timeline.expanded.contains(turn));
    try expect(!toolOpen(&f));

    // The person opens the turn again. Each step keeps the state it had during the run.
    try f.click(turn);
    try f.t.advance(600);
    try expect(f.state.timeline.expanded.contains(turn));
    try expect(!reasoningOpen(&f));
    try expect(toolOpen(&f));
    try expect(replyVisible(&f));
}

test "surface names round trip and a terminal session never takes a project" {
    for (std.enums.values(b.Surface)) |s| try eq(s, b.Surface.parse(s.name()).?);
    try eq(@as(?b.Surface, null), b.Surface.parse("cli"));
    try eq(@as(?b.Surface, null), b.Surface.parse(""));
    for ([_][]const u8{ "", "p", "project-42" }) |project| {
        try strings("", b.Surface.terminal.spawnProject(project));
        try strings(project, b.Surface.cli.spawnProject(project));
        try strings(project, b.Surface.desktop.spawnProject(project));
    }
    try expect(!b.Surface.desktop.usesSessions() and b.Surface.cli.usesSessions() and b.Surface.terminal.usesSessions());
}

test "chrome table row for each surface" {
    try eq(b.Chrome{ .project_chip = true, .branch_chip = true, .drawer = true, .workspace_pane = true, .quota_pill = true, .studio_nav = true, .thread_list = true, .launchpad = false, .sidebar_slot = .shared, .plain_ctrl_to_pty = false }, b.Surface.desktop.chrome());
    try eq(b.Chrome{ .project_chip = true, .branch_chip = true, .drawer = false, .workspace_pane = true, .quota_pill = true, .studio_nav = true, .thread_list = false, .launchpad = true, .sidebar_slot = .shared, .plain_ctrl_to_pty = false }, b.Surface.cli.chrome());
    try eq(b.Chrome{ .project_chip = false, .branch_chip = false, .drawer = false, .workspace_pane = false, .quota_pill = false, .studio_nav = false, .thread_list = false, .launchpad = false, .sidebar_slot = .terminal, .plain_ctrl_to_pty = true }, b.Surface.terminal.chrome());
}

// Pure terminal mode chrome (design decisions b and c). Controls are found by region id, because
// shaped labels hit the known MissingRenderedGlyph helper problem in this module.
fn expectControl(f: *Fixture, id: u64, shown: bool) !void {
    if (shown) {
        _ = try f.region(id);
    } else try std.testing.expectError(error.MissingVisibleControl, f.region(id));
}

/// A named project chip is a plain label. An unnamed project paints the
/// interactive "Open project" chip, which has the `project.picker` region.
fn applyUnnamedProject(f: *Fixture) !void {
    var unnamed = projects[0];
    unnamed.Name = "";
    try f.applyData(.{ .Projects = &.{unnamed}, .Threads = &threads, .CutoffSeq = 4 });
    try f.t.frame();
}

test "painted chrome of each surface matches the Chrome table" {
    for (std.enums.values(b.Surface)) |surface| {
        var f = try Fixture.init();
        defer f.deinit();
        f.store.connected = true;
        f.state.surface = surface;
        f.state.side.terminal_open = true; // An open terminal sidebar must still hide studio nav and threads.
        f.state.quotas = &.{.{ .provider_id = "codex", .quota = .{ .buckets = &.{.{ .window_minutes = 300, .used_percent = 22 }} } }};
        try f.apply(&.{}, false, &.{});
        try f.start();
        try applyUnnamedProject(&f);
        try f.t.advance(300);
        const chrome = surface.chrome();
        _ = try f.region(b.w.childId(b.id("cli.switch"), 0));
        try expectControl(&f, b.id("project.picker"), chrome.project_chip);
        try expectControl(&f, b.id("branch.picker"), chrome.branch_chip);
        try expectControl(&f, b.id("drawer.toggle"), chrome.drawer);
        try expectControl(&f, b.id("workspace.toggle"), chrome.workspace_pane);
        try expectControl(&f, b.id("hud.open"), chrome.quota_pill);
        try expectControl(&f, b.id("side.board"), chrome.studio_nav);
        try expectControl(&f, b.id("side.dag"), chrome.studio_nav);
        try expectControl(&f, b.id("side.list"), chrome.thread_list);
        try expectControl(&f, b.id("cli.launchpad"), chrome.launchpad);
        try expectControl(&f, b.id("side.resize"), chrome.sidebar_slot == .shared);
    }
}

test "mode switch toggles between Desktop and Terminal with no third pure terminal option" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.apply(&.{}, false, &.{});
    try f.start();
    const sw = b.id("cli.switch");
    _ = try f.region(b.w.childId(sw, 0));
    _ = try f.region(b.w.childId(sw, 1));
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.w.childId(sw, 2)));
    try f.click(b.w.childId(sw, 1));
    try eq(b.Surface.cli, (try f.one()).set_surface);
    f.state.surface = .cli;
    try f.t.frame();
    try f.click(b.w.childId(sw, 0));
    try eq(b.Surface.desktop, (try f.one()).set_surface);
}

test "terminal surface has no project chip or launchpad and the + menu starts codex without a project" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    f.state.surface = .terminal;
    f.state.cli_tabs = &.{.{ .block_id = "vpty-1", .title = "zsh", .live = true }};
    f.state.active_cli_block = "vpty-1";
    const probe = [_]b.p.RuntimeInfo{.{ .ID = "codex", .Name = "OpenAI", .Available = true }};
    f.state.runtimes = &probe;
    try f.apply(&.{}, false, &.{});
    try f.start();
    try applyUnnamedProject(&f);
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("project.picker")));
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("cli.launchpad")));
    try expect(!f.state.cli_terminal_rect.isEmpty());
    try f.click(b.id("cli.new"));
    try f.t.advance(300);
    try f.click(b.keyId(b.id("cli.spawn.option"), "codex"));
    const spawn = (try f.one()).cli_spawn;
    try strings("codex", spawn.agent);
    try strings("", spawn.project_id);
    try strings("", spawn.prompt);
    try expect(!f.state.cli_composing);
}

test "terminal surface with no session shows the empty card and the card starts a shell" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    f.state.surface = .terminal;
    try f.apply(&.{}, false, &.{});
    try f.start();
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("cli.launchpad")));
    try expect(f.state.cli_terminal_rect.isEmpty());
    try f.click(b.id("cli.empty.open"));
    const spawn = (try f.one()).cli_spawn;
    try strings("shell", spawn.agent);
    try strings("", spawn.project_id);
}

test "terminal sidebar is absent until opened and keeps the Desktop sidebar state" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    f.state.surface = .terminal;
    f.state.side.mode = .rail; // Desktop state that the terminal sidebar must not change.
    try f.apply(&.{}, false, &.{});
    try f.start();
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("new.thread")));
    try f.click(b.id("sidebar.toggle"));
    try f.t.advance(300);
    try expect(f.state.side.terminal_open);
    _ = try f.region(b.id("new.thread"));
    _ = try f.region(b.id("cli.side.shell"));
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("side.resize")));
    try expect(f.state.side.mode == .rail);
    try eq(@as(f32, 264), f.state.side.width);
    try f.click(b.id("new.thread"));
    const spawn = (try f.one()).cli_spawn;
    try strings("shell", spawn.agent);
    try strings("", spawn.project_id);
    try f.click(b.id("side.collapse"));
    try f.t.advance(300);
    try expect(!f.state.side.terminal_open);
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("new.thread")));
    try expect(f.state.side.mode == .rail);
    f.state.surface = .desktop;
    try f.t.frame();
    try expect(f.state.side.mode == .rail and !f.state.side.terminal_open);
}

test "composer speed label follows the selected tier when ultrafast is unavailable" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    var saved = threads;
    saved[0].ServiceTier = "ultrafast";
    f.state.runtimes = &.{.{
        .ID = "codex",
        .Available = true,
        .Models = &.{.{
            .id = "core-model",
            .name = "Core",
            .service_tiers = &.{ .{ .tier = "standard" }, .{ .tier = "fast" } },
        }},
    }};
    try f.applyData(.{ .Projects = &projects, .Threads = &saved, .Runs = &runs });
    try f.start();
    const pill = b.id("composer.tier");
    try expectLabel(&f, try f.region(pill), "标准", 12, .medium);
    for ([_]usize{ 1, 0 }, [_][]const u8{ "快速", "标准" }) |index, label| {
        try f.click(pill);
        try f.click(b.w.childId(b.id("composer.tier.menu"), index));
        try f.t.advance(260);
        try expectLabel(&f, try f.region(pill), label, 12, .medium);
    }
}

test "model picker shows OpenCode only when the runtime probe reports it" {
    const models = @import("model_catalog.zig");
    for ([_]bool{ true, false }) |installed| {
        var f = try Fixture.init();
        defer f.deinit();
        // The two probe shapes the daemon sends: a found CLI with its model list, and a missing CLI.
        const oc: b.p.RuntimeInfo = if (installed)
            .{ .ID = "opencode", .Name = "OpenCode", .Available = true, .Version = "2.4.5", .Models = &.{.{ .id = "opencode/big-pickle", .name = "opencode/big-pickle" }} }
        else
            .{ .ID = "opencode", .Name = "OpenCode", .Available = false, .Diagnostic = "OpenCode CLI executable was not found in PATH (tried: opencode)." };
        const providers = [_]b.p.RuntimeInfo{
            .{ .ID = "codex", .Name = "OpenAI", .Available = true, .Models = &.{.{ .id = "core-model", .name = "Core" }} },
            oc,
        };
        f.state.runtimes = &providers;
        try f.applyData(.{ .Projects = &projects, .Threads = &threads });
        try f.start();
        try f.t.keyDown(@fromBackingInt('M'), .{ .ctrl = true });
        try f.t.frame();
        try f.t.advance(260);
        _ = try f.region(b.id("model.pop"));
        _ = try f.region(models.Catalog.groupKey("codex", false));
        const rail_key = models.Catalog.groupKey("opencode", false);
        if (installed) {
            try f.click(rail_key);
            _ = try f.region(modelId("opencode", "opencode/big-pickle", ""));
        } else {
            try std.testing.expectError(error.MissingVisibleControl, f.region(rail_key));
        }
    }
}

test "terminal empty card waits while a session start is in flight" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    f.state.surface = .terminal;
    f.state.cli_starting = true;
    try f.apply(&.{}, false, &.{});
    try f.start();
    try f.click(b.id("cli.empty.open"));
    try eq(@as(usize, 0), f.actions.len);
    f.state.cli_starting = false;
    try f.t.frame();
    try f.click(b.id("cli.empty.open"));
    try strings("shell", (try f.one()).cli_spawn.agent);
}

test "terminal + menu lists the runtimes that the probe reports, OpenCode included" {
    const option = b.id("cli.spawn.option");
    for ([_]bool{ true, false }) |installed| {
        var f = try Fixture.init();
        defer f.deinit();
        f.store.connected = true;
        f.state.surface = .terminal;
        f.state.cli_tabs = &.{.{ .block_id = "vpty-1", .title = "zsh", .live = true }};
        f.state.active_cli_block = "vpty-1";
        const probe = [_]b.p.RuntimeInfo{
            .{ .ID = "codex", .Name = "OpenAI", .Available = true },
            .{ .ID = "claude", .Name = "Claude Code", .Available = false },
            .{ .ID = "opencode", .Name = "OpenCode", .Available = installed },
        };
        f.state.runtimes = &probe;
        try f.apply(&.{}, false, &.{});
        try f.start();
        try f.click(b.id("cli.new"));
        try f.t.advance(300);
        try eq(@as(usize, 0), f.actions.len);
        _ = try f.region(b.keyId(option, "shell"));
        _ = try f.region(b.keyId(option, "codex"));
        try std.testing.expectError(error.MissingVisibleControl, f.region(b.keyId(option, "claude")));
        if (installed) {
            try expectLabel(&f, try f.region(b.keyId(option, "opencode")), "OpenCode", 12.5, .medium);
            try f.click(b.keyId(option, "opencode"));
            const spawn = (try f.one()).cli_spawn;
            try strings("opencode", spawn.agent);
            try strings("", spawn.project_id);
        } else {
            try std.testing.expectError(error.MissingVisibleControl, f.region(b.keyId(option, "opencode")));
        }
    }
}

test "terminal + menu asks for the runtime list when no probe reply exists" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    f.state.surface = .terminal;
    f.state.cli_tabs = &.{.{ .block_id = "vpty-1", .title = "zsh", .live = true }};
    f.state.active_cli_block = "vpty-1";
    try f.apply(&.{}, false, &.{});
    try f.start();
    try f.click(b.id("cli.new"));
    try strings("refresh_runtimes", (try f.one()).invoke_host_command.action);
    try f.t.advance(300);
    _ = try f.region(b.keyId(b.id("cli.spawn.option"), "shell"));
}

test "thread row menu keeps Delete in Desktop and is absent in terminal mode" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.applyData(.{ .Projects = &projects, .Threads = &threads });
    try f.start();
    const tile = try f.region(b.keyId(b.id("sidebar.row"), "t"));
    try f.t.ctx.feed(.{ .context = .{ .x = tile.x + 20, .y = tile.y + 8 } });
    try f.t.frame();
    try expect(f.state.side.menu);
    _ = try f.region(b.w.childId(b.id("thread.menu"), 2)); // Delete
    f.state.surface = .terminal;
    f.state.side.terminal_open = true;
    try f.t.advance(300);
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.keyId(b.id("sidebar.row"), "t")));
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.w.childId(b.id("thread.menu"), 2)));
    f.state.surface = .desktop;
    try f.t.advance(300);
    _ = try f.region(b.keyId(b.id("sidebar.row"), "t"));
}

test "history messages branch from here, and edit and resend sends the edit to a new branch" {
    var f = try Fixture.init();
    defer f.deinit();
    const rows = [_]b.p.Entry{
        .{ .ID = "e1", .Seq = 1, .Kind = "input", .Text = "Explain the OAuth bug" },
        .{ .ID = "e2", .Seq = 2, .RunID = "r1", .Kind = "assistant", .Text = "The auth_url is stale.", .Status = "completed" },
        .{ .ID = "e3", .Seq = 3, .Kind = "input", .Text = "Now fix it" },
    };
    f.store.connected = true;
    try f.apply(&rows, false, &.{});
    try f.start();
    const title = try std.mem.concat(a, u8, &.{ "Workbench rendering", f.state.tr(" (branch)", "（分支）") });
    defer a.free(title);

    // Branch from a user message keeps that message.
    const user1 = b.chat.entryKey("t", rows[0]);
    try f.click(b.w.childId(user1, b.id("user.branch")));
    const from_user = (try f.one()).branch_thread;
    try strings("t", from_user.thread_id);
    try strings("e1", from_user.entry_id);
    try strings(title, from_user.title);
    try expect(from_user.text == null);

    // Branch from an assistant reply.
    const reply = b.chat.entryKey("t", rows[1]);
    try f.click(b.w.childId(reply, b.id("message.branch")));
    const from_reply = (try f.one()).branch_thread;
    try strings("e2", from_reply.entry_id);
    try expect(from_reply.text == null);

    // Edit and resend opens the edit card on the sent message; the parent is not changed.
    const user3 = b.chat.entryKey("t", rows[2]);
    try f.click(b.w.childId(user3, b.id("user.edit")));
    const q = &f.state.timeline.queue_edit;
    try expect(q.history and q.isEditing("e3"));
    try f.t.frame();
    try eq(@as(?u64, b.id("queued.edit.editor")), f.t.ctx.layout.focused);
    try q.editor.setText("Fix it with a refresh token");
    try f.t.frame();
    const card = b.keyId(b.id("queued.run"), "e3");
    try f.click(b.keyId(card, "edit.save"));
    var sent: ?@FieldType(b.WorkbenchAction, "branch_thread") = null;
    for (f.actions) |act| switch (act) {
        .branch_thread => |v| sent = v,
        .edit_queued_run => return error.EditedTheParentRun,
        else => {},
    };
    const edit = sent orelse return error.MissingBranchThread;
    try strings("t", edit.thread_id);
    try strings("e3", edit.entry_id);
    try strings("Fix it with a refresh token", edit.text orelse return error.MissingText);
    try expect(!q.isActive() and !q.history);

    // Esc on a reopened edit card closes it and sends nothing.
    try f.t.frame();
    try f.t.frame();
    try f.click(b.w.childId(user3, b.id("user.edit")));
    try expect(q.isEditing("e3"));
    try f.t.frame();
    try f.escape();
    try expect(!q.isActive());
    for (f.actions) |act| try expect(act != .branch_thread);
}

test "CLI launchpad starts a terminal in the project that the sidebar scope selects" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    f.state.surface = .cli;
    f.state.language = .zh_CN;
    const two = [_]b.p.Project{
        .{ .ID = "p", .Name = "Kephal", .Path = "/code/Kephal", .Branch = "main" },
        .{ .ID = "r", .Name = "Ryn", .Path = "/code/Ryn", .Branch = "main" },
    };
    try f.applyData(.{ .Projects = &two, .Threads = &threads });
    try f.start();
    try f.t.advance(250);
    try expectLabel(&f, f.state.stage_rect, "在 Kephal 启动终端", 18.5, b.weight(650));
    // Pick Ryn in the sidebar scope. The active project of the Desktop surface stays "p".
    try f.click(b.id("side.scope.open"));
    try f.t.advance(250);
    try f.click(b.w.childId(b.id("side.scope.item"), 1));
    try f.t.advance(250);
    try strings("p", f.store.active_project);
    try expectLabel(&f, f.state.stage_rect, "在 Ryn 启动终端", 18.5, b.weight(650));
    try expectFontLabel(&f, f.state.stage_rect, "/code/Ryn", 11, .regular, true);
    try f.click(b.id("cli.launch"));
    var spawned: ?[]const u8 = null;
    for (f.actions) |action| if (action == .cli_spawn) {
        spawned = action.cli_spawn.project_id;
    };
    try strings("r", spawned orelse return error.TestExpectedSpawn);
    // A quick-launch card also starts in Ryn.
    try f.click(b.keyId(b.id("cli.agent"), "shell"));
    spawned = null;
    for (f.actions) |action| if (action == .cli_spawn) {
        spawned = action.cli_spawn.project_id;
    };
    try strings("r", spawned orelse return error.TestExpectedSpawn);
}

test "async_user_input renders divider and interactive card, submits without clobbering draft, skips, deduplicates, and retires on input" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    f.state.language = .zh_CN;
    const ev = b.p.Entry{
        .ID = "async-ask-1",
        .Seq = 1,
        .RunID = "run",
        .Kind = "event",
        .Title = "async_user_input",
        .Status = "completed",
        .Text = "{\"itemId\":\"item-async-1\",\"isBlocking\":false,\"questions\":[{\"id\":\"q1\",\"question\":\"要保留缓存吗？\",\"options\":[{\"label\":\"保留\"},{\"label\":\"清理\"}]}]}",
    };
    try f.apply(&.{ev}, true, &.{});
    try f.start();
    // Seed an active composer draft to confirm async-ask submission leaves it untouched.
    try f.state.compose.draft().editor.setText("草稿内容");
    try f.t.frame();
    try eq(@as(usize, 1), f.state.timeline.async_asks.items.len);
    // Raw JSON must NOT be parsed as a prose markdown document.
    try expect(f.state.timeline.docs.get(b.chat.entryKey("t", ev)) == null);

    // Select option and submit while the run is active -> emits answer_async_ask with active run_id.
    const id = b.ask_card.asyncDraftId(ev);
    const card = b.keyId(id, ev.Text);
    const qkey = b.keyId(card, "q1");
    try f.click(b.keyId(qkey, "保留"));
    try f.click(b.keyId(card, "submit"));
    const ans = (try f.one()).answer_async_ask;
    try strings("t", ans.thread_id);
    try strings("run", ans.run_id);
    try strings("要保留缓存吗？: 保留", ans.text);
    // Composer draft stayed untouched and the card was dismissed locally.
    try strings("草稿内容", f.state.compose.draft().editor.text());
    try f.t.frame();
    try eq(@as(usize, 0), f.state.timeline.async_asks.items.len);

    // A second async_user_input while idle submits with empty run_id, and Skip dismisses locally.
    const ev2 = b.p.Entry{
        .ID = "async-ask-2",
        .Seq = 2,
        .Kind = "event",
        .Title = "async_user_input",
        .Status = "completed",
        .Text = "{\"itemId\":\"item-async-2\",\"isBlocking\":false,\"questions\":[{\"id\":\"q2\",\"question\":\"下一步？\",\"options\":[\"测试\",\"跳过\"]}]}",
    };
    try f.apply(&.{ ev, ev2 }, false, &.{});
    try f.t.frame();
    try eq(@as(usize, 1), f.state.timeline.async_asks.items.len);
    const id2 = b.ask_card.asyncDraftId(ev2);
    const card2 = b.keyId(id2, ev2.Text);
    try f.click(b.keyId(card2, "decline"));
    try eq(@as(usize, 0), f.actions.len);
    try f.t.frame();
    try eq(@as(usize, 0), f.state.timeline.async_asks.items.len);

    // Deduplication: an event sharing itemId with a pending item/tool/requestUserInput approval does not duplicate the card.
    const ev3 = b.p.Entry{
        .ID = "async-ask-3",
        .Seq = 3,
        .Kind = "event",
        .Title = "async_user_input",
        .Text = "{\"itemId\":\"dup-1\",\"isBlocking\":false,\"questions\":[{\"id\":\"q3\",\"question\":\"合并？\",\"options\":[\"是\"]}]}",
    };
    const dup_ap = b.p.Approval{
        .ID = "ap-dup-1",
        .ThreadID = "t",
        .Digest = "d1",
        .Method = "item/tool/requestUserInput",
        .State = "pending",
        .Summary = "{\"itemId\":\"dup-1\",\"isBlocking\":false,\"questions\":[{\"id\":\"q3\",\"question\":\"合并？\",\"options\":[{\"label\":\"是\"}]}]}",
    };
    try f.apply(&.{ ev, ev2, ev3 }, true, &.{dup_ap});
    try f.t.frame();
    try eq(@as(usize, 1), f.state.timeline.approvals.items.len);
    try eq(@as(usize, 0), f.state.timeline.async_asks.items.len);

    // Once the approval resolves, ev3 shows as an async card until a subsequent user input retires it.
    try f.apply(&.{ ev, ev2, ev3 }, false, &.{});
    try f.t.frame();
    try eq(@as(usize, 0), f.state.timeline.approvals.items.len);
    try eq(@as(usize, 1), f.state.timeline.async_asks.items.len);
    const user_reply = b.p.Entry{ .ID = "u4", .Seq = 4, .Kind = "input", .Text = "好的" };
    try f.apply(&.{ ev, ev2, ev3, user_reply }, false, &.{});
    try f.t.frame();
    try eq(@as(usize, 0), f.state.timeline.async_asks.items.len);
}

test "switching back to a live streaming thread renders existing text immediately without replaying and still paces new deltas" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    f.state.language = .zh_CN;
    const initial_text = "发现新增的两个 mock 运行时测试里 Answerer 查询了不存在的列，正在重新运行验证全部新增测试通过。";
    const more_text = " 接着追加一段新的流式输出，确认后续增量仍然保持平滑打字机效果。";
    var live_entry = b.p.Entry{
        .ID = "live-switch",
        .Seq = 1,
        .RunID = "run",
        .Kind = "assistant",
        .Status = "streaming",
        .Text = initial_text,
    };
    const other_threads = [_]b.p.Thread{
        threads[0],
        .{ .ID = "other", .ProjectID = "p", .Title = "Other", .Runtime = "codex" },
    };
    // Mount "other" first, then switch to active streaming thread "t".
    try f.store.select("p", "other");
    {
        const snap = b.p.Snapshot{ .Projects = &projects, .Threads = &other_threads, .Timeline = &.{.{ .ID = "o1", .Seq = 1, .Kind = "assistant", .Text = "Other thread" }}, .CutoffSeq = 1 };
        const json = try std.json.Stringify.valueAlloc(a, snap, .{});
        defer a.free(json);
        try f.store.applySnapshot(try b.p.parse(b.p.Snapshot, a, json), "other");
    }
    try f.start();

    // Switch to "t" while "t" already has an in-progress streaming reply.
    try f.store.select("p", "t");
    try f.t.frame(); // pending frame before snapshot arrives
    try f.apply(&.{live_entry}, true, &.{});
    try f.t.frame();

    const key = b.chat.entryKey("t", live_entry);
    const pacer = f.state.timeline.streams.getPtr(key) orelse return error.MissingStreamPacer;
    try eq(initial_text.len, pacer.shown);
    try eq(@as(usize, 0), pacer.reveal.len);
    try expect(!pacer.pacing);
    try expect(pacer.live_seen);

    // Subsequent streaming delta on the same reply still paces smoothly instead of jumping all at once.
    live_entry.Text = initial_text ++ more_text;
    try f.apply(&.{live_entry}, true, &.{});
    try f.t.advance(16);
    const after = f.state.timeline.streams.getPtr(key).?;
    try expect(after.shown >= initial_text.len);
    try expect(after.shown < live_entry.Text.len);
    try expect(after.pacing or after.reveal.len > 0);
}

test "shared model pool includes opencode and quick config agent grid scales with scrolling for many agents" {
    const models = @import("model_catalog.zig");
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    f.store.settings = try b.p.parse(b.p.SettingsState, a,
        \\{"settings":{"model_providers":[{"id":"opencode-go","name":"OpenCode Go","api":"multi","enabled":true,"models":[{"id":"subq-savant-1.4-free","name":"SubQ Savant 1.4 Free","enabled":true,"efforts":["low","high","max"]}]}]}}
    );
    try f.apply(&.{}, false, &.{});
    try f.start();

    try f.click(b.id("model.open"));
    try f.click(models.Catalog.groupKey("opencode-go", true));
    const row = modelId("codex", "opencode-go/subq-savant-1.4-free", "opencode-go");
    const badge = b.w.childId(row, 1);
    const menu = b.w.childId(row, b.id("effort.menu"));
    try f.click(badge);

    const card = try f.region(b.keyId(menu, "popover"));
    try expectLabel(&f, card, "5 个可用", 10, .medium);
    // All 5 agents (codex, claude, dim, pi, opencode) are laid out in a uniform 2-column grid.
    const codex_r = try f.region(b.keyId(menu, "codex"));
    const claude_r = try f.region(b.keyId(menu, "claude"));
    const oc_r = try f.region(b.keyId(menu, "opencode"));
    try eq(codex_r.w, claude_r.w);
    try eq(codex_r.y, claude_r.y);
    try expect(oc_r.y > codex_r.y);
    try expect(oc_r.bottom() <= card.bottom());

    // Selecting opencode and applying routes the shared model to the opencode runtime.
    try f.click(b.keyId(menu, "opencode"));
    try f.click(b.keyId(menu, "apply"));
    try eq(@as(usize, 2), f.actions.len);
    try strings("opencode", f.actions[0].select_model.runtime);
    try strings("opencode-go/subq-savant-1.4-free", f.actions[0].select_model.model);
    try strings("opencode-go", f.actions[0].select_model.provider);

    // Future-proofing: 9 agents on one shared model stay bounded in a scrollable tray and scroll to reveal row 5.
    var f2 = try Fixture.init();
    defer f2.deinit();
    f2.state.language = .zh_CN;
    const levels = [_][]const u8{ "low", "high" };
    f2.state.runtimes = &.{
        .{ .ID = "codex", .Models = &.{.{ .id = "omni", .name = "Omni", .efforts = &levels }} },
        .{ .ID = "agy", .Models = &.{.{ .id = "omni", .name = "Omni", .efforts = &levels }} },
        .{ .ID = "claude", .Models = &.{.{ .id = "omni", .name = "Omni", .efforts = &levels }} },
        .{ .ID = "dim", .Models = &.{.{ .id = "omni", .name = "Omni", .efforts = &levels }} },
        .{ .ID = "pi", .Models = &.{.{ .id = "omni", .name = "Omni", .efforts = &levels }} },
        .{ .ID = "opencode", .Models = &.{.{ .id = "omni", .name = "Omni", .efforts = &levels }} },
        .{ .ID = "agent-seven", .Models = &.{.{ .id = "omni", .name = "Omni", .efforts = &levels }} },
        .{ .ID = "agent-eight", .Models = &.{.{ .id = "omni", .name = "Omni", .efforts = &levels }} },
        .{ .ID = "agent-nine", .Models = &.{.{ .id = "omni", .name = "Omni", .efforts = &levels }} },
    };
    try f2.apply(&.{}, false, &.{});
    try f2.start();
    try f2.click(b.id("model.open"));
    const omni = modelId("codex", "omni", "");
    const omni_menu = b.w.childId(omni, b.id("effort.menu"));
    try f2.click(b.w.childId(omni, 1));
    const card2 = try f2.region(b.keyId(omni_menu, "popover"));
    try expectLabel(&f2, card2, "9 个可用", 10, .medium);
    const tray = try f2.region(b.keyId(omni_menu, "agents.scroll"));
    try expect(tray.h <= 110);
    // Scroll down inside the agent tray to reveal and click the 9th agent.
    try f2.t.wheel(tray.x + tray.w / 2, tray.y + tray.h / 2, 160);
    try f2.t.frame();
    try f2.click(b.keyId(omni_menu, "agent-nine"));
    try f2.click(b.keyId(omni_menu, "apply"));
    try strings("agent-nine", f2.actions[0].select_model.runtime);
}
