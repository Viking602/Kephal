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
    for ([_]b.ui.theme.Preset{ .spring_missive, .nebula, .graphite, .spring_missive, .nebula, .graphite }, 0..) |preset, i| {
        const dark = i < 3;
        f.t.ctx.palette = b.ui.theme.palette(preset, dark);
        try f.t.advance(32);
        const stats = f.t.lastStats();
        const gpu = std.mem.sliceTo(&stats.adapter_name, 0);
        try expect(b.contains(gpu, "RTX 5070"));
        try expect(stats.draw_calls > 0 and stats.blur_passes > 0);
        const px = try f.t.readbackBGRA(a);
        defer a.free(px);
        const scene = f.t.ctx.scene;
        const viewport = f.t.ctx.pixels(f.t.ctx.viewport);
        var ambient_washes: usize = 0;
        var dock_blur = false;
        for (scene.items.items) |item| {
            if (std.meta.eql(item.i.rect, viewport) and item.i.params[2] == 8 and item.stops_len >= 2) ambient_washes += 1;
            if (item.effect == 2 and std.meta.eql(item.i.rect, f.t.ctx.pixels(f.state.compose.dock_rect))) dock_blur = true;
        }
        try expect(ambient_washes >= 2 and dock_blur);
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
    try expect(f.state.timeline.expanded.contains(trace));
    try expect(list.rowHeight(1) > old_height + 20);
    try f.click(trace);
    try expect(!f.state.timeline.expanded.contains(trace));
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
    const x: usize = @intFromFloat(tile.right() - 26);
    const y: usize = @intFromFloat(tile.y + (tile.h - 16) / 2);
    const c = f.t.ctx;
    var reference = b.ui.scene.Scene.init(c.temp(), f.t.width, f.t.height, c.palette.canvas);
    try c.icons.drawIcon(&reference, null, .check, rect(b.num(x), b.num(y), 16, 16), c.palette.accent, c.scale);
    const check = reference.items.items[0].i;
    for (c.scene.items.items) |item| {
        if (std.meta.eql(item.i.rect, check.rect) and std.meta.eql(item.i.uv, check.uv) and std.meta.eql(item.i.color, check.color)) break;
    } else return 0;
    const px = try f.t.readbackBGRA(a);
    defer a.free(px);
    const base = px[(y * f.t.width + x) * 4 ..][0..4];
    var count: usize = 0;
    for (y..y + 16) |iy| for (x..x + 16) |ix| {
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
    try f.start();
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
    try f.click(b.id("model.open"));
    try expect(try checkPixels(&f, gem) >= 3);
    try f.click(b.w.childId(gem, 0));
    try expect(f.state.compose.favorites.contains(gem));
    try expect((try f.one()).set_favorite_model.favorite);
    try f.click(b.w.childId(gem, 1));
    try f.click(b.w.childId(b.w.childId(gem, b.id("effort.menu")), 2));
    try strings("high", (try f.one()).select_effort);
    try f.t.keyDown(.escape, .{});
    try f.t.frame();
    try expect(f.state.compose.picker_open and f.state.compose.picker.row_effort == null);
    try f.escape();
    try f.click(b.id("composer.effort"));
    for ([_][]const u8{ "Default", "Low", "Medium", "High", "Extra high", "Max", "Ultra" }, 0..) |name, i| {
        try expectLabel(&f, try f.region(b.w.childId(b.id("effort.menu"), i)), name, 11, .medium);
    }
    try f.click(b.w.childId(b.id("effort.menu"), 6));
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
    try f.apply(&view_rows, true, &.{});
    try f.start();
    try expect(f.t.frameRequested() and f.t.ctx.scheduler.frameRequested());
    const orb = rowRect(&f, 3);
    const area = rect(orb.x + 9, orb.y + 5, 24, 24);
    const before = try f.t.readbackBGRA(a);
    defer a.free(before);
    try f.t.advance(160);
    const after = try f.t.readbackBGRA(a);
    defer a.free(after);
    try expect(try signature(f.t, before, area) != try signature(f.t, after, area));
    f.modal = true;
    try f.t.frame();
    try f.t.advance(32);
    const before_idle = f.t.ctx.cache.submissions;
    try f.t.advance(1000);
    try eq(before_idle, f.t.ctx.cache.submissions);
    try expect(f.t.ctx.scheduler.modal_occludes_workbench);
    try expect(!f.t.frameRequested() and !f.t.ctx.scheduler.frameRequested());
    try eq(@as(u32, 0), f.t.lastStats().draw_calls);
    f.modal = false;
    try f.t.frame();
    try expect(f.t.frameRequested() and f.t.ctx.scheduler.frameRequested());
    try f.t.advance(50);
    try expect(f.t.lastStats().draw_calls > 0);
    try f.apply(&view_rows, false, &.{});
    try f.t.frame();
    try f.t.advance(1000);
    try expect(!f.t.frameRequested());
    std.debug.print("Orb scheduler | occluded for 1 s: 0.0 FPS, 0 draws | resumed on dismissal\n", .{});
}

test "RTX 5070 quota pill prioritizes critical buckets and opens a scrollable 392 DIP cockpit snapshot" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    f.state.now_unix = 1700000000;
    try f.apply(&.{}, false, &.{});
    try f.start();
    const pill_id = b.id("hud.open");
    try f.click(pill_id);
    try expect((try f.one()) == .refresh_quotas);
    try expectLabel(&f, try f.region(b.id("quota.pop")), "暂无已同步的配额数据，点击右上角刷新", 12, .regular);
    try f.escape();
    f.state.runtimes = &.{.{ .ID = "codex", .Account = .{ .plan = "Pro" }, .Quota = .{ .buckets = &.{
        .{ .window_minutes = 300, .used_percent = 22, .resets_at = 1700008040 },
        .{ .window_minutes = 10080, .used_percent = 31, .resets_at = 1700086400000 },
    } } }};
    var other = [_]b.p.QuotaBucket{.{ .label = "Daily tokens", .used_percent = 72 }};
    f.state.quotas = &.{.{ .provider_id = "custom", .provider_name = "Custom Cloud", .quota = .{ .buckets = &other } }};
    try f.t.frame();
    const pill = try f.region(pill_id);
    try eq(@as(f32, 28), pill.h);
    try expectLabel(&f, pill, "配额速览", 11.5, .medium);
    const figures = b.ui.text.FontSpec{ .px = 11.5, .weight = .semibold, .tnum = true };
    try expectShapedLabel(&f, pill, "69%", figures);
    other[0].used_percent = 80;
    try f.t.frame();
    try expectShapedLabel(&f, pill, "20%", figures);
    const pixels = try f.t.readbackBGRA(a);
    defer a.free(pixels);
    const fuel_x = pill.x + 33 + try b.textWidth(f.t.ctx, "配额速览", 11.5, .medium);
    const bar = rect(fuel_x, pill.y + 11.75, 36, 4.5);
    try expect(pixelCount(f.t, pixels, bar, f.t.ctx.palette.warning, 4) >= 10);
    try expect(pixelCount(f.t, pixels, rect(fuel_x + 9, bar.y, 27, bar.h), f.t.ctx.palette.warning, 4) == 0);
    try f.click(pill_id);
    try eq(@as(usize, 0), f.actions.len);
    const pop = try f.region(b.id("quota.pop"));
    try eq(@as(f32, 392), pop.w);
    try expectLabel(&f, pop, "刷新配额", 11.5, .medium);
    const list = try f.region(b.id("quota.list"));
    try expectLabel(&f, list, "Codex", 12.5, .semibold);
    try expectLabel(&f, list, "Pro", 10.5, .regular);
    try expectLabel(&f, list, "正常", 10, .semibold);
    try expectLabel(&f, list, "5 小时窗口", 11.5, .medium);
    try expectLabel(&f, list, "7 天窗口", 11.5, .medium);
    try expectLabel(&f, list, "2 小时 14 分钟后重置", 10, .regular);
    try expectLabel(&f, list, "明天", 10, .regular);
    try expectShapedLabel(&f, list, "78%", figures);
    try expectLabel(&f, list, "Custom Cloud", 12.5, .semibold);
    const open = try f.t.readbackBGRA(a);
    defer a.free(open);
    const gauge = rect(list.right() - 34, list.y + 8, 26, 26);
    try expect(pixelCount(f.t, open, gauge, f.t.ctx.palette.success, 6) > 20);
    try expect(try signature(f.t, open, pop) != try signature(f.t, pixels, pop));
    try f.click(b.id("quota.refresh"));
    try expect((try f.one()) == .refresh_quotas);
    f.state.quotas_loading = true;
    try f.t.frame();
    const loading = try f.t.readbackBGRA(a);
    defer a.free(loading);
    try f.t.advance(170);
    const tick = try f.t.readbackBGRA(a);
    defer a.free(tick);
    const refresh = try f.region(b.id("quota.refresh"));
    const loader = rect(refresh.x + 8, refresh.y + 6, 14, 14);
    try expect(try signature(f.t, loading, loader) != try signature(f.t, tick, loader));
    f.state.quotas_loading = false;
    const many: [20]b.p.QuotaBucket = @splat(other[0]);
    f.state.quotas = &.{.{ .provider_id = "custom", .quota = .{ .buckets = &many } }};
    try f.t.frame();
    try f.t.wheel(list.x + 40, list.y + 25, 360);
    try f.t.advance(120);
    try expect(f.state.quota_list.scroll_y > 0);
    try f.click(b.id("quota.cockpit"));
    try eq(b.StudioMode.hud, (try f.one()).switch_studio_mode);
    try expect(!f.state.quota_open);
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
        try expect(b.contains(std.mem.sliceTo(&stats.adapter_name, 0), "RTX 5070"));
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
            try expectLabel(&f, tip, "极致", 11, .semibold);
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

    // Snap to a fresh stationary Ultra selection and sample on both sides
    // of the 1/24 s boundary at a part of the cosine with visible slope.
    probe.state = .{};
    try f.t.frame();
    try f.t.advance(400);
    try expect(f.t.frameRequested());
    try f.t.advance(5);
    try eq(@as(u32, 0), f.t.lastStats().draw_calls);
    try f.t.advance(20);
    try expect(f.t.lastStats().draw_calls > 0);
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
    try expectLabel(&f, r, "默认深度", 12, .semibold);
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
    try expectLabel(&f, card, "OpenAI (Codex)", 10.5, .semibold);
    try expectLabel(&f, card, "深度推理，适合架构设计与跨文件复杂重构。", 11, .regular);
    // The anchored card can overlap its parent on a narrow display.
    f.t.scale = 2;
    try f.t.frame();
    const narrow = try f.region(b.keyId(menu, "popover"));
    try expect(narrow.x >= 4 and narrow.right() <= f.t.ctx.viewport.right() - 4);
    try expect(narrow.y >= 4 and narrow.bottom() <= f.t.ctx.viewport.bottom() - 4);
    try eq(@as(f32, 304), narrow.w);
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
    try eq(@as(f32, 28), pill.h);
    try expectLabel(&f, pill, "中", 11.5, .semibold);
    try f.click(b.id("model.open"));
    try f.click(b.id("composer.effort"));
    try expect(f.state.compose.effort_open and !f.state.compose.picker_open);
    try f.click(b.id("model.open"));
    try expect(f.state.compose.picker_open and !f.state.compose.effort_open);
    try f.click(b.id("composer.effort"));
    const id = b.id("effort.menu");
    const popup = try f.region(b.keyId(id, "popover"));
    try eq(@as(f32, 296), popup.w);
    try expectLabel(&f, popup, "思考深度", 12.5, .semibold);
    try expectLabel(&f, popup, "兼顾响应速度与推理质量，适合日常开发任务。", 11, .regular);
    try expect(popup.bottom() <= pill.y);
    try std.testing.expectApproxEqAbs(pill.x + pill.w / 2, popup.x + popup.w / 2, 0.01);
    try expect(hasGlass(&f, popup));
    try f.click(b.id("composer.effort"));
    try expect(!f.state.compose.effort_open);
    try f.click(b.id("composer.effort"));
    try f.click(b.w.childId(id, 0));
    try strings("", (try f.one()).select_effort);
    try expectLabel(&f, popup, "使用 CLI 或模型内置的默认思考深度。 (高)", 11, .regular);
    const rail = try f.region(id);
    const min_x = rail.x + 11;
    const span = rail.w - 22;
    var prev_right = rail.x;
    for (0..5) |i| {
        const tick = try f.region(b.w.childId(id, i));
        const tx = min_x + span * b.num(i) / 4;
        const center = std.math.clamp(tx, rail.x + tick.w / 2, rail.right() - tick.w / 2);
        try std.testing.expectApproxEqAbs(center, tick.x + tick.w / 2, 0.01);
        try expect(tick.x >= prev_right and tick.right() <= rail.right());
        prev_right = tick.right();
    }
    const y = rail.y + rail.h / 2;
    try f.t.mouseDown(min_x + span / 4, y);
    try f.t.frame();
    try strings("low", (try f.one()).select_effort);
    try f.t.moveMouse(popup.right() + 8, popup.y - 3);
    try f.t.frame();
    try strings("ultra", (try f.one()).select_effort);
    try f.t.mouseUp(popup.right() + 8, popup.y - 3);
    try f.t.frame();
    try eq(@as(usize, 0), f.actions.len);
    try expect(f.state.compose.effort_open);
    try expectLabel(&f, pill, "Ultra", 11.5, .semibold);
    try f.click(b.w.childId(id, 2));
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

test "titlebar actions, DIP exclusions, theme origin and idle-only backend update in Chinese" {
    var f = try Fixture.init();
    defer f.deinit();
    f.store.connected = true;
    f.store.outdated_version = true;
    f.store.daemon = try b.p.parse(b.p.ConnectInfo, a, "{\"Backend\":\"kephal\",\"BuildID\":\"daemon:1:2\"}");
    f.state.language = .zh_CN;
    try f.apply(&view_rows, false, &.{});
    try f.start();
    f.t.scale = 1.5;
    try f.t.frame();
    for ([_][]const u8{ "GUI", "CLI" }, 0..) |label, i| {
        const r = try f.region(b.w.childId(b.id("cli.switch"), i));
        try expectLabel(&f, r, label, 13, .medium);
        try expect(r.h == 23);
    }
    try f.click(b.w.childId(b.id("cli.switch"), 1));
    try expect((try f.one()).set_cli_mode);
    try f.click(b.id("hud.open"));
    try expect((try f.one()) == .refresh_quotas);
    try f.click(b.id("quota.cockpit"));
    try eq(b.StudioMode.hud, (try f.one()).switch_studio_mode);
    try f.click(b.id("drawer.toggle"));
    try expect((try f.one()) == .toggle_drawer);
    try f.click(b.id("workspace.toggle"));
    try expect((try f.one()) == .toggle_workspace_pane);
    f.t.scale = 1;
    try f.t.frame();
    try eq(rect(1396, 16, 28, 28), try f.region(b.id("close")));
    const bar = rect(10, 10, 1420, 40);
    try expectLabel(&f, bar, "Kephal", 14, .bold);
    try expectLabel(&f, bar, "main", 12.5, .medium);
    var branchless = projects[0];
    branchless.Branch = "";
    try f.applyData(.{ .Projects = &.{branchless}, .Threads = &threads, .CutoffSeq = 4 });
    f.state.changes = .{ .files = 3, .added = 12, .removed = 7 };
    try f.t.frame();
    try std.testing.expectError(error.MissingRenderedGlyph, expectLabel(&f, bar, "main", 12.5, .medium));
    const diff = try f.region(b.id("header.changes"));
    try expectLabel(&f, diff, "3 个文件", 12, .medium);
    try expectLabel(&f, diff, "+12", 12, .medium);
    try expectLabel(&f, diff, "-7", 12, .medium);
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
    try eq(b.Point{ .x = tr.x + 15, .y = tr.y + 15 }, (try f.one()).toggle_theme_dark);
    try f.t.ctx.feed(.{ .context = pt });
    try f.t.frame();
    try f.click(b.w.childId(b.id("presets"), 1));
    try eq(b.ui.theme.Preset.nebula, (try f.one()).switch_theme_preset);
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
    try eq(@as(f32, 780), f.state.compose.dock_rect.w);
    try eq(@as(f32, 16), f.state.stage_rect.bottom() - f.state.compose.dock_rect.bottom());
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("side.search")));
    const footer = try f.region(b.id("side.settings"));
    for (0..4) |i| {
        const item = try f.region(b.w.childId(b.id("side.utility"), i));
        try eq(footer.y + footer.h / 2, item.y + item.h / 2);
        try eq(@as(f32, 30), item.w);
    }
    try f.click(b.id("side.settings"));
    try expect((try f.one()) == .open_settings);
    try f.click(b.w.childId(b.id("side.utility"), 0));
    try expect((try f.one()) == .open_command_palette);
    try f.click(b.w.childId(b.id("side.utility"), 1));
    try expect((try f.one()) == .toggle_workspace_pane);
    try f.click(b.w.childId(b.id("side.utility"), 2));
    try eq(b.StudioMode.models, (try f.one()).switch_studio_mode);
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
            else => try strings("t", (try f.one()).delete_thread.ThreadID),
        }
    }
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.id("side.archives")));
    try f.applyData(.{ .Projects = &projects, .Threads = &.{ threads[0], .{ .ID = "arch", .ProjectID = "p", .Archived = true, .Title = "Archived thread" } } });
    try f.t.frame();
    try f.click(b.id("side.archives"));
    try f.t.frame();
    try expect(f.state.side.archived);
    _ = try f.region(thread);
    _ = try f.region(b.keyId(b.id("sidebar.row"), "arch"));
}
test "ask_user submits every selected option with the original approval digest, steer and stop use the current run" {
    var f = try Fixture.init();
    defer f.deinit();
    const approval = b.p.Approval{ .ID = "ask", .ThreadID = "t", .Digest = "v1", .Method = "item/tool/requestUserInput", .State = "pending", .Summary = "{\"questions\":[{\"id\":\"targets\",\"question\":\"Which modules?\",\"multiSelect\":true,\"options\":[{\"label\":\"Core\"},{\"label\":\"UI\"}]},{\"question\":\"When?\",\"options\":[{\"label\":\"Now\"},{\"label\":\"Later\"}]}]}" };
    try f.apply(&.{}, true, &.{approval});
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
    const ids = [_][]const u8{ "codex", "agy", "claude", "dim", "pi" };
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
    try expectLabel(&f, dock, "Gemini 4 Neon", 13.5, .semibold);
    try f.t.keyDown(@fromBackingInt('M'), .{ .ctrl = true });
    try f.t.frame();
    const pop = try f.region(b.id("model.pop"));
    try expect(try checkPixels(&f, modelId("agy", "gemini-4-neon", "")) >= 3);
    for (ids) |id| {
        const rail_key = models.Catalog.groupKey(id, false);
        const icon = try f.region(rail_key);
        try expect(icon.x >= pop.x and icon.right() <= pop.x + 48);
        try f.click(rail_key);
        if (b.same(id, "claude")) try eq(@as(usize, 1), f.state.compose.model_list.itemCount());
    }
    const gem = modelId("agy", "gemini-4-neon", "");
    const dim = modelId("dim", "dim-chat", "");
    try f.click(models.Catalog.groupKey("agy", false));
    _ = try f.region(gem);
    try std.testing.expectError(error.MissingVisibleControl, f.region(dim));
    try expect(try checkPixels(&f, gem) >= 3);
    const effort = try f.region(b.w.childId(gem, 1));
    try expect(effort.w >= 24 + try b.textWidth(f.t.ctx, "极高", 11.5, .medium));
    try f.click(b.w.childId(gem, 1));
    const menu = b.w.childId(gem, b.id("effort.menu"));
    const card = try f.region(b.keyId(menu, "popover"));
    try eq(@as(f32, 304), card.w);
    try expect(card.x >= pop.right() and card.right() <= f.t.ctx.viewport.right() and card.bottom() <= f.t.ctx.viewport.bottom());
    try expect(hasGlass(&f, card));
    try expectLabel(&f, card, "Gemini 4 Neon", 13, .semibold);
    try expectLabel(&f, card, "AGY · 1M", 10.5, .regular);
    try expectLabel(&f, card, "当前生效", 10.5, .medium);
    try expectLabel(&f, card, "完成", 11, .semibold);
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
    try expectLabel(&f, try f.region(apply_button), "使用此配置", 11, .semibold);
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
    try f.t.frame();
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
    try expectShapedLabel(&f, strip, "调用了 8 个工具", .{ .px = 12.5, .weight = .medium, .tnum = true });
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
    try expectLabel(&f, try f.region(b.id("chat.history")), "加载更早消息", 14, .medium);
    try f.click(b.id("chat.history"));
    try expect(!f.state.timeline.list.following_bottom and f.state.timeline.list.scroll_y < 1);
    f.store.loading_older = true;
    try f.t.frame();
    try expectLabel(&f, try f.region(b.id("chat.history")), "正在加载…", 14, .medium);
    const copy = b.w.childId(b.chat.entryKey("t", rows[states.len]), b.id("message.copy"));
    const button = try f.region(copy);
    try f.t.moveMouse(button.x + 3, button.y + 4);
    try f.t.frame();
    try expectLabel(&f, f.state.content_rect, "emphasis", 15, .semibold);
    try f.click(copy);
    try strings(rows[states.len].Text, (try f.one()).copy_text);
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
    try expectLabel(&f, strip, "Waiting for subagent", 12.5, .medium);
    try expectShapedLabel(&f, strip, "2 tool calls", .{ .px = 11.5, .weight = .medium, .tnum = true });
    try expectLabel(&f, try f.region(b.id("trace.stop")), "Interrupt", 11.5, .medium);
    try eq(@as(usize, 2), f.state.timeline.segments.items[2].calls);
    try f.click(b.id("trace.stop"));
    try strings("run", (try f.one()).cancel_run.RunID);
    try f.apply(&rows, false, &.{});
    try f.t.frame();
    const last = try f.region(b.chat.entryKey("t", rows[6]));
    try expectShapedLabel(&f, last, "1 tool call", .{ .px = 12.5, .weight = .medium, .tnum = true });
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
    try f.t.frame();
    try std.testing.expectError(error.MissingVisibleControl, f.region(thread));
    try strings("t", f.store.active_thread);
    try f.click(header);
    try f.t.frame();
    _ = try f.region(thread);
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
    try expectLabel(&f, first_header, "Execution plan", 12.5, .semibold);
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
    try eq(closed.y + 30, list_rect.y);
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
    try expectLabel(&f, rowRect(&f, 2), "Verify", 12.5, .regular);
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
    try expect(b.contains(std.mem.sliceTo(&f.t.stats.adapter_name, 0), "RTX 5070"));
    const key = b.keyId(b.id("plan.shade"), "t");
    const pane = f.state.content_rect;
    const tab = try f.region(key);
    const inline_card = try f.region(b.chat.entryKey("t", entry));
    const badge_font = b.ui.text.FontSpec{ .px = 11, .weight = .medium, .tnum = true };
    try expectLabel(&f, inline_card, "执行计划", 12.5, .semibold);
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
    try expect(hasFill(&f, rect(row_x + 18.25, failed_y, 1.5, 12), b.ui.theme.withAlpha(p.fail_accent, 0.42)));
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
    try eq(pane.y + 16, (try f.region(b.id("chat.list"))).y);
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
    try f.t.frame();
    try f.t.frame();
    const c = f.t.ctx;
    const pixels = try f.t.readbackBGRA(a);
    defer a.free(pixels);
    try expect(b.contains(std.mem.sliceTo(&f.t.stats.adapter_name, 0), "RTX 5070"));
    const user = try selectable(c, b.keyId(b.chat.entryKey("t", rows[0]), "bubble.text"));
    try strings(rows[0].Text, user.text);
    const bubble = rect(user.rect.x - 14, user.rect.y - 9, user.rect.w + 28, user.rect.h + 18);
    try expect(pixelCount(f.t, pixels, bubble, c.palette.message_surface, 1) > 600);
    try eq(5, f.state.timeline.segments.items.len);
    for ([_]usize{ 1, 11 }, [_][]const u8{ "调用了 6 个工具", "调用了 1 个工具" }) |i, summary| {
        const bar = try f.region(b.chat.entryKey("t", rows[i]));
        try eq(@as(f32, 26), bar.h);
        try expectShapedLabel(&f, bar, summary, .{ .px = 12.5, .weight = .medium, .tnum = true });
    }
    var codes: usize = 0;
    var files: usize = 0;
    var bullets: [2]usize = .{ 0, 0 };
    for ([_]usize{ 10, 13 }, [_]usize{ 2, 4 }) |entry, row_index| {
        const r = rowRect(&f, row_index);
        const header = rect(r.x, r.y, r.w, 20);
        try expectLabel(&f, header, "AGY", 12, .medium);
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
            if (std.meta.eql(item.i.color, c.palette.highlight_bg) and std.meta.eql(item.i.rect, c.pixels(r))) break;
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

test "RTX 5070 live reasoning merges full notes and stays expanded between independent tool disclosures" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    f.t.ctx.palette = b.ui.theme.palette(.spring_missive, false);
    f.t.ctx.scheduler.reduce_motion = true;
    try f.apply(interleaved[0..4], true, &.{});
    try f.start();
    try expect(b.contains(std.mem.sliceTo(&f.t.stats.adapter_name, 0), "RTX 5070"));
    const receipt = b.keyId(b.keyId(b.id("chat.turn"), "t"), "run");
    const now = b.keyId(b.id("trace.now"), "run");
    const turn = try expectTurnDivider(&f, receipt);
    try expectLabel(&f, turn, "已工作 0 秒", 12, .medium);
    const notes = b.chat.entryKey("t", interleaved[0]);
    const first_tool = b.chat.entryKey("t", interleaved[2]);
    const live_notes = b.chat.entryKey("t", interleaved[3]);
    const second_tool = b.chat.entryKey("t", interleaved[4]);
    const head = try f.region(notes);
    const tail = try f.region(live_notes);
    try eq(@as(f32, 24), head.h);
    try expectLabel(&f, head, "思考了 3 秒 · 2 段", 12, .medium);
    try expectLabel(&f, tail, "思考中", 12, .medium);
    try strings("Inspect the parser.  \n\nKeep the buffered bytes.", f.state.timeline.docs.get(notes).?.doc.source);
    try expectLabel(&f, rowRect(&f, 1), "Inspect the parser.", 13.5, .regular);
    try expectLabel(&f, rowRect(&f, 1), "Keep the buffered bytes.", 13.5, .regular);
    try expectLabel(&f, rowRect(&f, 3), "Check the caller.", 13.5, .regular);
    const stepbar = try f.region(first_tool);
    try expect(turn.bottom() < head.y and head.bottom() < stepbar.y and stepbar.bottom() < tail.y);
    try expectShapedLabel(&f, stepbar, "调用了 1 个工具", .{ .px = 12.5, .weight = .medium, .tnum = true });
    try eq(tail.y, (try f.region(b.id("trace.stop"))).y);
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
    try expect(f.state.timeline.reason_collapsed.contains(notes));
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
    try expectLabel(&f, try f.region(now), "正在回复", 12.5, .regular);
    try f.escape();
    try strings("run", (try f.one()).cancel_run.RunID);
}

test "RTX 5070 settled receipt reveals default-open reasoning and separate tool segments above a single final reply" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.language = .zh_CN;
    f.t.ctx.scheduler.reduce_motion = true;
    try f.apply(&interleaved, false, &.{});
    try f.start();
    try expect(b.contains(std.mem.sliceTo(&f.t.stats.adapter_name, 0), "RTX 5070"));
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
    try expectShapedLabel(&f, reply, "↑ 1.2k · ↓ 480", meta_spec);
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
    try expectLabel(&f, tile, "已读取", 12.5, .regular);
    try std.testing.expectError(error.MissingVisibleControl, f.region(b.w.childId(first, b.id("trace.step"))));
    const notes = b.chat.entryKey("t", interleaved[0]);
    try f.click(notes);
    try expect(f.state.timeline.reason_collapsed.contains(notes));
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

test "RTX 5070 only genuinely overlapping consecutive tool steps receive a cyan rail" {
    var f = try Fixture.init();
    defer f.deinit();
    var rows = [_]b.p.Entry{
        .{ .Seq = 1, .Kind = "tool", .Title = "ls", .StartedAt = "2026-12-01T01:00:00Z", .EndedAt = "2026-12-01T01:00:01Z" },
        .{ .Seq = 2, .Kind = "tool", .Title = "read_file", .StartedAt = "2026-12-01T01:00:01Z", .EndedAt = "2026-12-01T01:00:02Z" },
    };
    try f.apply(&rows, false, &.{});
    try f.start();
    try expect(b.contains(std.mem.sliceTo(&f.t.stats.adapter_name, 0), "RTX 5070"));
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
    try expect(b.contains(std.mem.sliceTo(&f.t.stats.adapter_name, 0), "RTX 5070"));
    const key = b.chat.entryKey("t", e);
    try expectLabel(&f, try f.region(key), "3 个已更改的文件", 13, .semibold);
    try f.click(key);
    const folder = b.keyId(b.keyId(key, "folder"), "internal/zui/ui");
    const dir = try f.region(folder);
    try expectLabel(&f, dir, "internal/zui/ui", 12.5, .regular);
    const file = b.keyId(key, "internal/zui/ui/glass.zig");
    const tile = try f.region(file);
    try eq(dir.y + 60, tile.y);
    try expect(tile.x > dir.x);
    try expectLabel(&f, tile, "glass.zig", 12.5, .regular);
    try expectLabel(&f, tile, "M", 11, .medium);
    try f.click(file);
    const pad = rect(tile.x + 13, tile.bottom() + 4, tile.w - 20, 19);
    const number = b.ui.text.FontSpec{ .px = 12, .mono = true, .tnum = true, .liga = false };
    const old = rect(pad.x, pad.y + 2 * 19, 38, 19);
    const new = rect(pad.x, pad.y + 3 * 19, 38, 19);
    try expectShapedLabel(&f, old, "42", number);
    try expectShapedLabel(&f, new, "74", number);
    try expectFontLabel(&f, rect(old.right(), old.y, 17, 19), "−", 12, .regular, true);
    try expectFontLabel(&f, rect(new.right(), new.y, 17, 19), "+", 12, .regular, true);
    try expectLabel(&f, pad, "···", 12, .regular);
    var line = try f.t.ctx.text.shapeSingleLine("const answer = 42;", number);
    defer line.deinit();
    const start = line.xForByteOffset("const answer = 4".len);
    const end = line.xForByteOffset("const answer = 42".len);
    var marked: usize = 0;
    var keywords: usize = 0;
    for (f.t.ctx.scene.items.items) |item| {
        const q = item.i.rect;
        if (q[1] < old.y or q[1] >= new.bottom() or q[0] < pad.x or q[0] >= pad.right()) continue;
        try expect(!(q[2] == 9 and q[3] == 2));
        if (item.i.color[3] == b.ui.theme.withAlpha(f.t.ctx.palette.diff_add, 0.24)[3] and q[3] == 17) {
            try std.testing.expectApproxEqAbs(pad.x + 60 + start, q[0], 0.1);
            try std.testing.expectApproxEqAbs(end - start, q[2], 0.1);
            marked += 1;
        }
        if (std.meta.eql(item.i.color, f.t.ctx.palette.accent2) and q[0] >= pad.x + 60 and q[0] < pad.x + 105) keywords += 1;
    }
    try eq(@as(usize, 2), marked);
    try expect(keywords >= 8);
    const pixels = try f.t.readbackBGRA(a);
    defer a.free(pixels);
    _ = try signature(f.t, pixels, rect(new.x, new.y, 210, new.h));
    try f.click(folder);
    try std.testing.expectError(error.MissingVisibleControl, f.region(file));
    try f.click(folder);
    try expect(f.state.timeline.diff_files_expanded.contains(file));
    try expectShapedLabel(&f, new, "74", number);
}

test "RTX 5070 CLI launchpad, tab sidebar, terminal workbench viewport and host actions" {
    var f = try Fixture.init();
    defer f.deinit();
    f.state.cli_mode = true;
    f.state.language = .zh_CN;
    f.state.cli_host_label = "Tern";
    f.state.cli_shell_label = "Nushell (nu)";
    try f.apply(&.{}, false, &.{});
    try f.start();
    try expect(b.contains(std.mem.sliceTo(&f.t.stats.adapter_name, 0), "RTX 5070"));
    try expect(f.state.cli_terminal_rect.isEmpty());
    try expectLabel(&f, f.t.ctx.viewport, "暂无运行中的终端", 12, .regular);
    try expectLabel(&f, f.state.stage_rect, "新建 CLI 终端会话", 27, .semibold);
    var cards: [6]b.R = undefined;
    for ([_][]const u8{ "shell", "claude", "codex", "agy", "dim", "pi" }, 0..) |kind, i| {
        cards[i] = try f.region(b.keyId(b.id("cli.agent"), kind));
        try expectLabel(&f, cards[i], b.cli_stage.displayName(&f.state, kind), 13, .semibold);
    }
    try eq(cards[0].y, cards[2].y);
    try eq(cards[0].x, cards[3].x);
    try expect(cards[3].y > cards[0].bottom());
    try f.click(b.keyId(b.id("cli.agent"), "codex"));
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
        .{ .block_id = "alpha", .title = "Parser review", .cwd = "D:/code/Akivili", .live = true, .agent_kind = "codex", .host_kind = "tern" },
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
    try expectLabel(&f, head, "Parser review", 13, .semibold);
    try expectLabel(&f, head, "D:/code/Akivili", 11.5, .medium);
    try expectLabel(&f, head, "Tern", 11.5, .medium);
    const tab = b.keyId(b.id("cli.tab"), "beta");
    const tab_area = try f.region(tab);
    try expectLabel(&f, tab_area, "Shell logs", 13, .medium);
    try expectLabel(&f, tab_area, "D:/logs", 11, .regular);
    try f.click(tab);
    try strings("beta", (try f.one()).cli_select_tab);
    try f.click(b.keyId(tab, "close"));
    try strings("beta", (try f.one()).cli_close_tab);
    try f.click(b.id("cli.reopen"));
    try strings("alpha", (try f.one()).cli_reopen_tab);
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
    f.state.cli_mode = false;
    try f.t.frame();
    try expect(f.state.cli_terminal_rect.isEmpty());
    try std.testing.expectError(error.MissingVisibleControl, f.region(tab));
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
