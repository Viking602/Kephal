//! Exercise all panes through the published hit tree and the real offscreen renderer.
const std = @import("std");
const builtin = @import("builtin");
const ws = @import("mod.zig");
const ui = @import("ui");
const shm = @import("rich").browser_shm;
const w = ui.widgets;
const a = std.testing.allocator;
const expect = std.testing.expect;
const eq = std.testing.expectEqual;
const strings = std.testing.expectEqualStrings;
const Action = ws.WorkspaceAction;
const Tag = std.meta.Tag(Action);
const term = ws.terminal_view;
const browser = ws.browser_view;
const files = ws.files_diff;
const git = ws.git_github;
const Tester = ui.tester.Tester;

const Event = struct {
    tag: Tag,
    id: u64 = 0,
    number: i64 = 0,
    x: f32 = 0,
    y: f32 = 0,
    data: [2048]u8 = undefined,
    len: usize = 0,
    fn copy(e: *Event, s: []const u8) void {
        std.debug.assert(s.len <= e.data.len);
        e.len = s.len;
        @memcpy(e.data[0..s.len], s);
    }
    fn text(e: *const Event) []const u8 {
        return e.data[0..e.len];
    }
};
const Fixture = struct {
    t: *Tester,
    state: ws.WorkspaceState,
    events: std.ArrayList(Event) = .empty,
    reopened: ?i64 = null,
    remembered: ?ws.BrowserPermissionReply = null,
    fn reopenIssue(ptr: ?*anyopaque, number: i64) void {
        const f: *Fixture = @ptrCast(@alignCast(ptr.?));
        f.reopened = number;
    }
    fn rememberMedia(ptr: ?*anyopaque, grant: ws.BrowserPermissionReply) void {
        const f: *Fixture = @ptrCast(@alignCast(ptr.?));
        f.remembered = grant;
    }

    fn init(initial_tab: ws.WorkspaceTab) !*Fixture {
        const f = try a.create(Fixture);
        errdefer a.destroy(f);
        const t = try Tester.init(a, 960, 560, true);
        errdefer t.deinit();
        f.* = .{ .t = t, .state = try ws.WorkspaceState.init(a) };
        f.state.tab = initial_tab;
        f.state.sink = .{ .context = f, .dispatch = record };
        t.setView(ws.view, &f.state);
        return f;
    }
    fn deinit(f: *Fixture) void {
        f.state.deinit();
        f.t.deinit();
        f.events.deinit(a);
        a.destroy(f);
    }
    fn record(ptr: ?*anyopaque, action: Action) void {
        const f: *Fixture = @ptrCast(@alignCast(ptr.?));
        var e = Event{ .tag = std.meta.activeTag(action) };
        switch (action) {
            .open_file, .open_dir, .reveal_file, .open_external_file, .terminal_input, .task_accept, .task_cancel, .run_check => |bytes| e.copy(bytes),
            .open_file_line => |v| {
                e.copy(v.path);
                e.number = v.line;
            },
            .git_checkout => |b| e.copy(b.name),
            .git_sync => |s| e.copy(@tagName(s)),
            .git_action => |cmd| switch (cmd) {
                .inspect_commit => |hash| e.copy(hash),
            },
            .git_log_query => |q| {
                e.number = q.skip;
                e.copy(q.query);
            },
            .git_op => |op| {
                e.id = @backingInt(op.op);
                e.copy(if (op.name.len > 0) op.name else op.target);
            },
            .save_file => |save| {
                e.copy(save.text);
                e.id = std.hash.Wyhash.hash(0, save.digest);
            },
            .github_comment => |v| {
                e.number = v.item.number;
                e.id = @backingInt(v.item.kind);
                e.copy(v.text);
            },
            .github_merge_pr, .github_approve_pr => |v| e.number = v,
            .github_detail => |v| e.number = v.number,
            .github_close => |v| e.number = v.number,
            .github_create_pr => |v| e.copy(v.title),
            .github_review_pr => |v| {
                e.number = v.number;
                e.id = @backingInt(v.event);
            },
            .github_merge_pr_opts => |v| {
                e.number = v.number;
                e.id = @intFromBool(v.delete_branch);
                e.copy(@tagName(v.method));
            },
            .github_resolve_thread => |v| {
                e.number = v.number;
                e.id = @intFromBool(v.resolved);
                e.copy(v.thread_id);
            },
            .github_check_log => |v| {
                e.number = v.pr_number;
                e.copy(v.name);
            },
            .github_agent_fix => |v| {
                e.number = v.pr_number;
                e.copy(v.check_name);
            },
            .github_watch_pr => |v| {
                e.number = v.number;
                e.id = @intFromBool(v.watch);
            },
            .browser_engine_action => |act| e.copy(@tagName(act)),
            .browser_clear_data => |v| {
                e.id = v.tab_id;
                e.number = @as(i64, @intFromBool(v.cache)) * 2 + @intFromBool(v.cookies);
            },
            .browser_dialog_reply => |v| {
                e.id = v.dialog_id;
                e.number = @intFromBool(v.accept);
                e.copy(v.text);
            },
            .browser_permission_reply => |v| {
                e.id = v.request_id;
                e.number = @intFromBool(v.allow);
            },
            .browser_context_menu => |v| {
                e.id = v.menu_id;
                e.number = @intCast(v.tab_id);
                e.copy(v.action);
            },
            .browser_file_picker => |v| {
                e.id = v.picker_id;
                e.number = @intFromBool(v.choose);
            },
            .browser_site_data => |v| {
                e.id = v.tab_id;
                e.number = @intFromBool(v.reset_permissions);
            },
            .browser_command => |v| {
                e.id = v.tab_id;
                e.copy(@tagName(v.command));
            },
            .terminal_resize => |v| {
                e.x = @floatFromInt(v.cols);
                e.y = @floatFromInt(v.rows);
                e.number = v.pane;
            },
            .terminal_focus_pane, .terminal_close_pane => |pane| e.copy(pane),
            .terminal_split_ratio => |v| {
                e.number = v.split;
                e.x = v.ratio;
            },
            .browser_select_tab, .browser_close_tab => |v| e.id = v,
            .browser_navigate => |v| {
                e.id = v.tab_id;
                e.copy(v.url);
            },
            .browser_find => |v| {
                e.id = v.tab_id;
                e.copy(v.query);
            },
            .browser_frame_read => |v| {
                e.id = v.frame_id;
            },
            .browser_pointer => |p| {
                e.copy(@tagName(p.kind));
                e.id = p.tab_id;
                e.x = p.x;
                e.y = p.y;
            },
            .browser_wheel => |v| {
                e.id = v.tab_id;
                e.y = v.dy;
            },
            .browser_key => |k| {
                e.id = k.tab_id;
                e.copy(if (k.text.len != 0) k.text else @tagName(k.kind));
            },
            else => {},
        }
        f.events.append(a, e) catch @panic("test event allocation failed");
    }
    fn last(f: *Fixture, tag: Tag) !Event {
        var i = f.events.items.len;
        while (i != 0) {
            i -= 1;
            if (f.events.items[i].tag == tag) return f.events.items[i];
        }
        std.debug.print("Missing {s} action\n", .{@tagName(tag)});
        return error.MissingAction;
    }
    fn region(f: *Fixture, id: u64) !w.Rect {
        for (f.t.ctx.layout.regions.items) |hit| if (hit.id == id) return hit.rect.intersect(hit.clip);
        return error.MissingRegion;
    }
    fn click(f: *Fixture, id: u64) !void {
        const r = try f.region(id);
        const x = r.x + r.w / 2;
        const y = r.y + r.h / 2;
        try eq(@as(?u64, id), f.t.hitIdAt(x, y));
        try f.t.click(x, y);
        try f.t.advance(16);
    }
    fn tab(f: *Fixture, next: ws.WorkspaceTab) !void {
        const key = w.childId(ws.tabs_id, @backingInt(next));
        if (f.region(key)) |row| {
            if (!row.isEmpty()) {
                try f.click(key);
                try f.t.advance(212);
                return;
            }
        } else |_| {}
        try f.click(ws.launcher_id);
        const index: usize = switch (next) {
            .files => 0,
            .changes => 1,
            .github => 2,
            .browser => 4,
            .runs => 5,
            .handoffs => 6,
            .terminal => 7,
            .git_log => 8,
        };
        try f.t.wheel(100, 300, if (index >= 5) 580 else -580);
        try f.t.frame();
        try f.click(w.childId(ws.launcher_menu_id, index));
        try f.t.frame();
        try f.t.advance(212);
        try eq(next, f.state.tab);
    }
    fn checkAdapter(f: *Fixture) !void {
        const stats = f.t.lastStats();
        const name = std.mem.sliceTo(&stats.adapter_name, 0);
        try expect(name.len > 0);
        try expect(stats.draw_calls > 0);
    }
    fn settle(f: *Fixture) !void {
        for (0..180) |_| {
            if (!f.t.frameRequested()) break;
            try f.t.advance(16);
        }
        try expect(!f.t.frameRequested());
        // Force one identical frame and verify that no GPU work is submitted.
        try f.t.frame();
        try eq(ui.scene.Mode.unchanged, f.t.mode);
        try eq(@as(u32, 0), f.t.lastStats().draw_calls);
        try expect(!f.t.frameRequested());
    }
};

fn pixel(f: *Fixture, bytes: []const u8, x: f32, y: f32) [4]u8 {
    const ix: usize = @intFromFloat(x);
    const iy: usize = @intFromFloat(y);
    return bytes[(iy * f.t.width + ix) * 4 ..][0..4].*;
}
fn coverage(f: *Fixture, bytes: []const u8, r: w.Rect, rgb: w.Color, tolerance: f32) usize {
    var count: usize = 0;
    const clip = r.intersect(f.t.ctx.viewport);
    for (@as(usize, @intFromFloat(clip.y))..@as(usize, @intFromFloat(clip.bottom()))) |y| {
        for (@as(usize, @intFromFloat(clip.x))..@as(usize, @intFromFloat(clip.right()))) |x| {
            const p = bytes[(y * f.t.width + x) * 4 ..][0..4];
            for (0..3) |i| {
                if (@abs(ui.scene.number(p[2 - i]) - rgb[i] * 255) > tolerance) break;
            } else count += 1;
        }
    }
    return count;
}
fn sampledColor(f: *Fixture, bytes: []const u8, x: f32, y: f32) w.Color {
    const bgra = pixel(f, bytes, x, y);
    return ui.theme.rgb(bgra[2], bgra[1], bgra[0]);
}

fn over(base: w.Color, tint: w.Color) w.Color {
    return ui.theme.withAlpha(ui.theme.mix(base, tint, tint[3]), 1);
}

fn verifyDiff(f: *Fixture, bytes: []const u8, area: w.Rect, split: bool) !void {
    // The unchanged row exposes the actual composited code surface, including
    // any wallpaper visible through the palette's code_bg.
    const p = f.t.ctx.palette;
    const half = @floor(area.w / 2);
    inline for (.{ false, true }) |added| {
        const x = area.x + (if (split and added) half + 1 else 0);
        const width = if (split) half - 1 else area.w;
        const y = area.y + 21 * @as(f32, if (added and !split) 3 else 2);
        const gutter: f32 = if (split) 39 else 76;
        const body = w.rect(x + gutter, y, width - gutter, 21);
        const unchanged = sampledColor(f, bytes, x + width - 15, area.y + 31);
        const color = if (added) p.diff_add else p.diff_del;
        const wash = over(unchanged, ui.theme.withAlpha(color, if (p.dark) 0.14 else 0.11));
        const word = over(wash, ui.theme.withAlpha(color, if (p.dark) 0.30 else 0.24));
        try expect(coverage(f, bytes, body, wash, 3) > 2000);
        try expect(coverage(f, bytes, body, color, 1) < 50);
        try expect(coverage(f, bytes, body, p.info, 12) > 3); // return
        try expect(coverage(f, bytes, body, p.warning, 12) > 0); // 10 or 20
        const prefix = (try f.t.ctx.text.measure("return ", .{ .px = 13, .mono = true }, 0)).width;
        const unchanged_prefix = w.rect(body.x, y, prefix - 1, 21);
        const changed_word = w.rect(body.x + prefix, y, 36, 21);
        try expect(coverage(f, bytes, changed_word, word, 3) > 35);
        try expect(coverage(f, bytes, unchanged_prefix, word, 3) < 5);
        const context = w.rect(body.x, area.y + 21, body.w, 21);
        try expect(coverage(f, bytes, context, p.info, 12) > 3); // package
    }
}

const patch_text = "--- a/src/math.go\n+++ b/src/math.go\n@@ -1,3 +1,3 @@\n package math\n-return alpha + 10\n+return omega + 20\n // end\n";
fn repeat(comptime line: []const u8, comptime count: usize) [line.len * count]u8 {
    var result: [line.len * count]u8 = undefined;
    for (0..count) |i| @memcpy(result[i * line.len ..][0..line.len], line);
    return result;
}
fn treeId(path: []const u8) u64 {
    return std.hash.Wyhash.hash(files.ids.tree, path);
}

test "Files, syntax highlighting & Unified/Split Diff" {
    const f = try Fixture.init(.files);
    defer f.deinit();
    const t = f.t;
    const state = &f.state.files;
    state.nodes = &.{
        .{ .Path = "src", .Directory = true }, .{ .Path = "src/demo.zig" }, .{ .Path = "src/math.go" },
    };
    try state.loadDocument(.{ .Path = "src/demo.zig", .Text = "pub const answer = \"hello\";\nconst n = 42;", .Digest = "base" });
    try t.frame();
    try f.checkAdapter();
    const p = t.ctx.palette;
    var r = try f.region(files.ids.editor);
    r.x += 46;
    r.w -= 46;
    const zig_pixels = try t.readbackBGRA(a);
    defer a.free(zig_pixels);
    try expect(coverage(f, zig_pixels, r, p.info, 10) > 8);
    try expect(coverage(f, zig_pixels, r, p.success, 10) > 8);
    try expect(coverage(f, zig_pixels, r, p.warning, 10) > 1);
    try f.click(files.ids.files_back);
    try f.t.frame();
    try f.click(treeId("src"));
    try t.frame();
    try std.testing.expectError(error.MissingRegion, f.region(treeId("src/math.go")));
    try f.click(treeId("src"));
    try t.frame();
    try f.click(files.ids.filter);
    try t.textInput("math");
    try t.frame();
    try f.click(treeId("src/math.go"));
    try strings("src/math.go", (try f.last(.open_file)).text());
    const go_code = "package math\n/*\n" ++ repeat("const hidden = 42\n", 45) ++ "*/\nfunc Name() string { return \"demo\" }\n";
    try state.loadDocument(.{ .Path = "src/math.go", .Text = go_code, .Digest = "go-base" });
    try t.frame();
    try t.wheel(r.x + 9, r.y + 18, 21 * 21);
    try t.frame();
    try t.advance(281);
    const go_pixels = try t.readbackBGRA(a);
    defer a.free(go_pixels);
    const mid = w.rect(r.x, r.y + 20, r.w, 40);
    try expect(coverage(f, go_pixels, mid, p.text_subtle, 10) > 12);
    try eq(@as(usize, 0), coverage(f, go_pixels, mid, p.info, 10));
    try f.click(files.ids.editor);
    try t.keyDown(.end, .{ .ctrl = true });
    try t.textInput("// edited");
    try t.frame();
    try expect(state.dirty());
    try f.click(files.ids.save);
    const saved = try f.last(.save_file);
    try expect(std.mem.endsWith(u8, saved.text(), "// edited"));
    try eq(std.hash.Wyhash.hash(0, "go-base"), saved.id);
    try state.markSaved();
    try expect(!state.dirty());
    try state.diff.setPatch(patch_text);
    try f.tab(.changes);
    const area = try f.region(files.ids.diff);
    const unified = try t.readbackBGRA(a);
    defer a.free(unified);
    try verifyDiff(f, unified, area, false);
    try f.click(w.childId(files.ids.layout, 1));
    try expect(state.split);
    _ = try f.last(.toggle_diff_split);
    const split = try t.readbackBGRA(a);
    defer a.free(split);
    try verifyDiff(f, split, area, true);
}

test "RTX 5070 light workspace diff washes and word highlights in both layouts" {
    const f = try Fixture.init(.changes);
    defer f.deinit();
    f.t.ctx.palette = ui.theme.palette(.graphite, false);
    f.state.language = .zh_CN;
    try f.state.files.diff.setPatch(patch_text);
    try f.t.frame();
    try f.checkAdapter();
    try eq(.zh_CN, f.state.files.ui_language);
    const area = try f.region(files.ids.diff);
    const unified = try f.t.readbackBGRA(a);
    defer a.free(unified);
    try verifyDiff(f, unified, area, false);
    try f.click(w.childId(files.ids.layout, 1));
    const split = try f.t.readbackBGRA(a);
    defer a.free(split);
    try verifyDiff(f, split, area, true);
}

fn dragLogSplit(f: *Fixture, key: u64, dx: f32, dy: f32) !void {
    const grip = try f.region(key);
    const x = grip.x + grip.w / 2;
    const y = grip.y + grip.h / 2;
    try eq(@as(?u64, key), f.t.hitIdAt(x, y));
    try f.t.mouseDown(x, y);
    try f.t.advance(16);
    try f.t.moveMouse(x + dx, y + dy);
    try f.t.advance(16);
    const live = try f.region(key);
    try f.t.mouseUp(x + dx, y + dy);
    try f.t.advance(16);
    try eq(live, try f.region(key));
}

test "Git splitters drag live, preserve the commit scrollbar and restore auto sizing" {
    const f = try Fixture.init(.git_log);
    defer f.deinit();
    const s = &f.state.git;
    var commits: [22]@import("app").protocol.GitCommitInfo = undefined;
    var hashes: [22][7]u8 = undefined;
    for (&commits, &hashes, 0..) |*entry, *hash, i| {
        entry.* = .{ .hash = try std.fmt.bufPrint(hash, "abc{x:0>4}", .{i}), .subject = "Restore only the changed regions in the foreground render pass" };
    }
    s.log = .{
        .current_branch = "feat/zui-gui",
        .branches = &.{ .{ .name = "feat/zui-gui", .current = true }, .{ .name = "main" } },
        .commits = &commits,
    };
    s.selected_commit = git.commitId("abc0000");
    try f.t.frame();
    const initial = try f.region(git.ids.log);
    try dragLogSplit(f, git.ids.branches_split, 32, 0);
    try eq(initial.x + 32, (try f.region(git.ids.log)).x);
    try dragLogSplit(f, git.ids.details_split, -42, 0);
    const list = try f.region(git.ids.log);
    try std.testing.expectApproxEqAbs(initial.w - 74, list.w, 0.01);
    try eq(@as(?u64, w.childId(git.ids.log, std.math.maxInt(usize))), f.t.hitIdAt(list.right() - 2, list.y + 20));
    try f.t.keyDown(.right, .{});
    try f.t.advance(16);
    try std.testing.expectApproxEqAbs(list.w + 8, (try f.region(git.ids.log)).w, 0.01);
    try f.click(git.ids.details_toggle);
    try std.testing.expectError(error.MissingRegion, f.region(git.ids.details_split));
    try f.click(git.ids.details_toggle);
    try std.testing.expectApproxEqAbs(list.w + 8, (try f.region(git.ids.log)).w, 0.01);
    try dragLogSplit(f, git.ids.branches_split, 1300, 0);
    try expect((try f.region(git.ids.log)).w >= 259.99);
    try f.click(git.ids.branches_split);
    try f.click(git.ids.branches_split);
    try eq(initial.x, (try f.region(git.ids.log)).x);
    try expect(s.layout.Branches == null);
    try eq(git.commitId("abc0000"), s.selected_commit.?);
    try eq(0, f.events.items.len);
}

test "Git details resize below narrow lists without overwriting the wide layout" {
    const f = try Fixture.init(.git_log);
    defer f.deinit();
    const s = &f.state.git;
    s.log = .{ .has_more = true, .commits = &.{.{ .hash = "7f0ae24", .subject = "Size the panels" }} };
    s.selected_commit = git.commitId("7f0ae24");
    s.layout = .{ .Branches = 205, .Details = 398 };
    const t = f.t;
    try t.frame();
    const wide = try f.region(git.ids.log);
    t.width = 540;
    try t.ctx.renderer.?.resize(t.width, t.height, t.scale);
    try t.frame();
    try std.testing.expectError(error.MissingRegion, f.region(git.ids.details_split));
    const list = try f.region(git.ids.log);
    try dragLogSplit(f, git.ids.bottom_split, 0, -48);
    try eq(list.h - 48, (try f.region(git.ids.log)).h);
    try dragLogSplit(f, git.ids.bottom_split, 0, -600);
    try expect((try f.region(git.ids.log)).h >= 32);
    try expect((try f.region(git.ids.load_more)).bottom() <= (try f.region(git.ids.bottom_split)).y);
    try f.t.keyDown(.home, .{});
    try f.t.advance(16);
    try eq(list, try f.region(git.ids.log));
    t.width = 960;
    try t.ctx.renderer.?.resize(t.width, t.height, t.scale);
    try t.frame();
    try eq(wide, try f.region(git.ids.log));
    try eq(@as(f32, 398), s.layout.Details.?);
    try eq(@as(f32, 205), s.layout.Branches.?);
}

test "Git diff follows its divider at fractional DPI and keeps its size when constrained" {
    const f = try Fixture.init(.git_log);
    defer f.deinit();
    const t = f.t;
    const s = &f.state.git;
    s.log = .{ .commits = &.{.{ .hash = "abcd123", .subject = "Inspect a patch" }} };
    s.selected_commit = git.commitId("abcd123");
    try expect(try s.setCommitPatch("abcd123", patch_text));
    s.diff_open = true;
    t.scale = 1.5;
    t.width = 1920;
    t.height = 960;
    try t.ctx.renderer.?.resize(t.width, t.height, t.scale);
    try t.frame();
    const before = try f.region(git.ids.preview);
    try dragLogSplit(f, git.ids.details_split, -108, 0);
    const after = try f.region(git.ids.preview);
    try eq(before.x - 108, after.x);
    try eq(before.w + 108, after.w);
    t.width = 1080;
    try t.ctx.renderer.?.resize(t.width, t.height, t.scale);
    try t.frame();
    try expect((try f.region(git.ids.preview)).w < after.w);
    try expect((try f.region(git.ids.log)).w >= 260);
    t.width = 1920;
    try t.ctx.renderer.?.resize(t.width, t.height, t.scale);
    try t.frame();
    try eq(after, try f.region(git.ids.preview));
}

test "Git Log & GitHub PR views" {
    const f = try Fixture.init(.files);
    defer f.deinit();
    const s = &f.state.git;
    const t = f.t;
    s.log = .{ .is_git = true, .current_branch = "main", .branches = &.{ .{ .name = "main", .current = true }, .{ .name = "feature" } }, .commits = &.{.{ .hash = "abc123456", .short_hash = "abc1234", .subject = "Update arithmetic", .author_name = "Jordan", .author_unix = 1700000000, .refs = &.{ .{ .name = "main", .current = true }, .{ .name = "v2", .kind = "tag" } } }} };
    s.pull_requests = &.{.{ .number = 73, .title = "Use checked arithmetic", .author = "Jordan", .status = .open, .body = "Adjust the calculation and refresh its tests." }};
    s.issues = &.{.{ .number = 73, .title = "Track overflow", .status = .open }};
    s.checks = &.{.{ .number = 906, .title = "Test Windows", .status = .passed }};
    try t.frame();
    try f.checkAdapter();
    try f.tab(.git_log);
    inline for (.{ git.ids.push, git.ids.pull, git.ids.fetch }, .{ "push", "pull", "fetch" }) |button, command| {
        try f.click(button);
        try strings(command, (try f.last(.git_sync)).text());
    }
    try f.click(git.ids.branch);
    try f.click(w.childId(git.ids.branch, 1));
    try strings("feature", (try f.last(.git_checkout)).text());
    try f.click(git.commitId("abc123456"));
    try strings("abc123456", (try f.last(.git_action)).text());
    try expect(!try s.setCommitPatch("older", patch_text));
    try expect(try s.setCommitPatch("abc123456", patch_text));
    try t.frame();
    const preview_bytes = try t.readbackBGRA(a);
    defer a.free(preview_bytes);
    try verifyDiff(f, preview_bytes, try f.region(git.ids.preview), false);
    try f.tab(.github);
    try f.click(git.itemId(.{ .kind = .pull_requests, .number = 73 }));
    try t.frame();
    try f.click(git.ids.comment);
    try t.textInput("Reviewed the overflow case.");
    try t.frame();
    try f.click(git.ids.submit);
    const e = try f.last(.github_comment);
    try eq(@as(i64, 73), e.number);
    try strings("Reviewed the overflow case.", e.text());
    try f.click(git.ids.approve);
    try eq(@as(i64, 73), (try f.last(.github_approve_pr)).number);
    try f.click(git.ids.merge);
    try eq(@as(i64, 73), (try f.last(.github_merge_pr)).number);
    try f.click(git.ids.detail_back);
    try t.frame();
    try f.click(ws.launcher_id);
    try t.frame();
    try f.click(w.childId(ws.launcher_menu_id, 3));
    try t.frame();
    try f.click(git.itemId(.{ .kind = .issues, .number = 73 }));
    try t.frame();
    try f.click(git.ids.issue_more);
    try f.click(w.childId(git.ids.issue_menu, 0));
    try eq(@as(i64, 73), (try f.last(.github_close)).number);
    s.issues = &.{.{ .number = 73, .title = "Closed issue", .status = .closed }};
    s.hub_state = .closed;
    s.reopen_issue = Fixture.reopenIssue;
    try t.frame();
    try f.click(git.ids.issue_more);
    try f.click(w.childId(git.ids.issue_menu, 0));
    try eq(@as(i64, 73), f.reopened.?);
    try f.click(git.ids.detail_back);
    try t.frame();
    try f.click(w.childId(ws.tabs_id, @backingInt(ws.WorkspaceTab.github)));
    try t.frame();
    try f.click(w.childId(git.ids.hub_tabs, 2));
    try f.click(git.itemId(.{ .kind = .checks, .number = 906 }));
    try f.settle();
}

fn testGhosttyLib() []const u8 {
    if (builtin.os.tag == .windows) return "../bin/ghostty-vt.dll";
    if (std.c.getenv("KEPHAL_GHOSTTY_VT_LIB")) |env| {
        const s = std.mem.span(env);
        if (s.len > 0) return s;
    }
    return if (builtin.os.tag == .macos) "../bin/libghostty-vt.dylib" else "../bin/libghostty-vt.so";
}

test "LIVE ghostty-vt.dll -> Vulkan RTX 5070 Terminal" {
    const f = try Fixture.init(.terminal);
    defer f.deinit();
    const s = &f.state.terminal;
    const t = f.t;
    s.open(testGhosttyLib()) catch |err| if (builtin.os.tag != .windows and err == error.LibraryNotFound) return error.SkipZigTest else return err;
    try t.frame();
    try f.checkAdapter();
    const size = try f.last(.terminal_resize);
    try eq(@floor(s.viewport.w / s.cell_width), size.x);
    try eq(@floor(s.viewport.h / s.cell_height), size.y);
    try s.feed("\x1b[H\x1b[48;2;255;0;0m  \x1b[48;2;0;255;0m  \x1b[48;2;0;0;255m  \x1b[0m" ++
        "\x1b[2;1H\x1b[1;4;9;38;2;15;189;249m中文\x1b[0m\x1b[3;2H\x1b[7;38;5;196m  \x1b[0m" ++
        "\x1b[4;5H\x1b[6 q");
    try t.frame();
    const grid = &s.grid.?;
    try eq(@as(u32, '中'), grid.at(0, 1).?.codepoint);
    try eq(@as(u32, '文'), grid.at(2, 1).?.codepoint);
    try expect(grid.at(0, 1).?.attrs.bold and grid.at(0, 1).?.attrs.underline and grid.at(0, 1).?.attrs.strikethrough);
    try eq(@as(u16, 4), grid.cursor.x);
    try eq(@as(u16, 3), grid.cursor.y);
    try eq(.BAR, grid.cursor.shape);
    const pixels = try t.readbackBGRA(a);
    defer a.free(pixels);
    for ([_][4]u8{ .{ 0, 0, 255, 255 }, .{ 0, 255, 0, 255 }, .{ 255, 0, 0, 255 } }, 0..) |bgra, i| {
        const cell = term.cellRect(s, 2 * i, 0, 1);
        try eq(bgra, pixel(f, pixels, cell.x + cell.w / 2, cell.y + cell.h / 2));
    }
    const chinese = term.cellRect(s, 0, 1, 4);
    try expect(coverage(f, pixels, chinese, ui.theme.rgb(15, 189, 249), 0.1) > 12);
    const above_strike = w.rect(chinese.x, chinese.y, chinese.w, @floor(chinese.h / 2));
    try expect(coverage(f, pixels, above_strike, ui.theme.rgb(15, 189, 249), 6) > 2);
    const inverted = term.cellRect(s, 1, 2, 1);
    try eq([4]u8{ 0, 0, 255, 255 }, pixel(f, pixels, inverted.x + 2, inverted.y + 2));
    try t.click(chinese.x + 2, chinese.y + 2);
    try t.frame();
    f.events.clearRetainingCapacity();
    try t.keyDown(.left, .{});
    try t.keyDown(.c, .{ .ctrl = true });
    try t.keyDown(.enter, .{});
    try t.keyDown(.tab, .{});
    try t.textInput("好");
    try t.clipboard.appendSlice(a, "paste");
    try t.keyDown(.v, .{ .ctrl = true, .shift = true });
    try t.frame();
    var buf: [128]u8 = undefined;
    var stream = std.Io.Writer.fixed(&buf);
    for (f.events.items) |*e| if (e.tag == .terminal_input) try stream.writeAll(e.text());
    try strings("\x1b[D\x03\r\t好paste", stream.buffered());
    s.appearance.bg_color = ui.theme.rgb(23, 29, 41);
    try s.feed("\x1b[0m\r\n" ++ repeat("history\r\n", 64));
    try t.frame();
    const at_bottom = s.grid.?.scrollback_offset;
    const canvas = try f.region(term.viewport_id);
    const thumb_tip = w.rect(canvas.right() - 5, canvas.bottom() - 9, 1, 3);
    const thumb = over(s.appearance.bg_color.?, ui.theme.withAlpha(t.ctx.palette.terminal_fg, 0.38));
    const bottom_frame = try t.readbackBGRA(a);
    defer a.free(bottom_frame);
    try eq(@as(usize, 3), coverage(f, bottom_frame, thumb_tip, thumb, 2));
    try t.wheel(chinese.x + 2, chinese.y + 2, -s.cell_height * 3);
    try t.frame();
    try eq(at_bottom - 3, s.grid.?.scrollback_offset);
    const scrolled = try t.readbackBGRA(a);
    defer a.free(scrolled);
    try eq(@as(usize, 3), coverage(f, scrolled, thumb_tip, s.appearance.bg_color.?, 1));
    std.debug.print("Live terminal {d} x {d} on {s}, exact RGB backgrounds and styled UTF-8 foreground verified\n", .{ s.cols, s.rows, std.mem.sliceTo(&t.lastStats().adapter_name, 0) });
}

test "RTX 5070 session terminal launch controls, localization and bare viewport" {
    const f = try Fixture.init(.terminal);
    defer f.deinit();
    const t = f.t;
    const s = &f.state.terminal;
    try t.frame();
    try f.checkAdapter();
    const open = try f.region(term.open_id);
    const settings = try f.region(term.empty_settings_id);
    const initial = try t.readbackBGRA(a);
    defer a.free(initial);
    try expect(coverage(f, initial, open, t.ctx.palette.primary_fg, 18) > 12);
    try expect(coverage(f, initial, settings, t.ctx.palette.text, 18) > 12);
    try f.click(term.open_id);
    _ = try f.last(.terminal_restart);
    try f.click(term.empty_settings_id);
    _ = try f.last(.terminal_open_settings);
    const with_header = s.viewport;
    f.state.language = .zh_CN;
    s.hide_header = true;
    s.connecting = true;
    s.cwd_hint = "D:/code/Akivili";
    try t.frame();
    try eq(.zh_CN, s.language);
    try eq(with_header.y - 36, s.viewport.y);
    try eq(with_header.h + 36, s.viewport.h);
    try std.testing.expectError(error.MissingRegion, f.region(term.settings_id));
    try f.click(term.open_id);
    try eq(Tag.terminal_open_settings, f.events.items[f.events.items.len - 1].tag);
    s.connecting = false;
    s.exited = true;
    try t.frame();
    try f.click(term.open_id);
    try eq(Tag.terminal_restart, f.events.items[f.events.items.len - 1].tag);
}

test "live Ghostty and RTX 5070 transparent terminal, cursor override and UTF-8 drag copy" {
    const f = try Fixture.init(.terminal);
    defer f.deinit();
    const t = f.t;
    const s = &f.state.terminal;
    const bg = ui.theme.rgb(115, 45, 90);
    const fg = ui.theme.rgb(190, 242, 103);
    const cursor = ui.theme.rgb(30, 220, 230);
    s.appearance = .{ .bg_color = bg, .fg_color = fg, .bg_transparency = 100, .cursor_color = cursor, .cursor_shape = .underline, .cursor_opacity = 50 };
    s.hide_header = true;
    s.open(testGhosttyLib()) catch |err| if (builtin.os.tag != .windows and err == error.LibraryNotFound) return error.SkipZigTest else return err;
    try t.frame();
    try f.checkAdapter();
    try s.feed("\x1b[H\x1b[3m界e\u{301}Z\x1b[0m\r\nNext\x1b[3;3H\x1b[6 q");
    try t.frame();
    const blank = term.cellRect(s, 12, 5, 1);
    _ = t.ctx.layout.setFocus(term.viewport_id);
    try t.frame();
    const original = try t.readbackBGRA(a);
    defer a.free(original);
    const under = sampledColor(f, original, blank.x + 3, blank.y + 3);
    s.appearance.bg_transparency = 60;
    try t.frame();
    const pixels = try t.readbackBGRA(a);
    defer a.free(pixels);
    const wash = over(under, ui.theme.withAlpha(bg, 0.4));
    try expect(coverage(f, pixels, blank, wash, 2) > 50);
    try eq(@as(usize, 0), coverage(f, pixels, blank, bg, 2));
    const row = term.cellRect(s, 0, 0, 4);
    try expect(s.grid.?.at(0, 0).?.attrs.italic);
    try expect(coverage(f, pixels, row, fg, 14) > 2);
    const cur = term.cellRect(s, 2, 2, 1);
    const cursor_wash = over(sampledColor(f, pixels, cur.x + 3, cur.y + 2), ui.theme.withAlpha(cursor, 0.5));
    try expect(coverage(f, pixels, w.rect(cur.x, cur.bottom() - 2, cur.w, 2), cursor_wash, 3) > 4);
    // Drag backwards, ending on the trailing half of 界. Copy the full
    // grapheme, its combining neighbour and the hard line break exactly once.
    const start = term.cellRect(s, 3, 1, 1);
    const end = term.cellRect(s, 1, 0, 1);
    try t.mouseDown(start.x + 1, start.y + 1);
    try t.moveMouse(end.x + 1, end.y + 1);
    try t.frame();
    try expect(s.sel_active);
    const selected = try t.readbackBGRA(a);
    defer a.free(selected);
    const selected_bg = over(sampledColor(f, pixels, row.x + 1, row.y + 1), ui.theme.withAlpha(t.ctx.palette.accent, 0.24));
    try expect(coverage(f, selected, row, selected_bg, 2) > 20);
    try t.mouseUp(end.x + 1, end.y + 1);
    try t.keyDown(.c, .{ .ctrl = true, .shift = true });
    try t.frame();
    try expect(!s.sel_active);
    try strings("界e\u{301}Z\nNext", t.clipboard.items);
    t.clipboard.clearRetainingCapacity();
    try t.keyDown(.c, .{ .ctrl = true });
    try t.frame();
    try strings("界e\u{301}Z\nNext", t.clipboard.items);
    for (f.events.items) |e| try expect(e.tag != .terminal_input);

    var buf: [64]u8 = undefined;
    try s.feed(try std.fmt.bufPrint(&buf, "\x1b[2J\x1b[1;{d}HAB界Z", .{s.cols - 1}));
    try t.frame();
    const before_wrap = term.cellRect(s, s.cols - 2, 0, 1);
    const after_wrap = term.cellRect(s, 2, 1, 1);
    try t.mouseDown(before_wrap.x + 1, before_wrap.y + 1);
    try t.moveMouse(after_wrap.x + 1, after_wrap.y + 1);
    try t.mouseUp(after_wrap.x + 1, after_wrap.y + 1);
    try t.keyDown(.c, .{ .ctrl = true, .shift = true });
    try t.frame();
    try strings("AB界Z", t.clipboard.items);
    s.hide_header = false;
    try t.frame();
    try f.click(term.clear_id);
    _ = try f.last(.terminal_clear);
    try f.click(term.settings_id);
    _ = try f.last(.terminal_open_settings);
    try f.click(term.restart_id);
    _ = try f.last(.terminal_restart);
}

fn fillSlot(writer: *shm.Writer, index: u32, colors: [4][4]u8) !void {
    const slot = try writer.slot(index);
    // The section carries padding after each row.
    for (0..12) |y| for (0..16) |x| {
        const at = y * 72 + x * 4;
        slot[at..][0..4].* = colors[@as(usize, @intFromBool(y >= 6)) * 2 + @intFromBool(x >= 8)];
    };
}
fn expectFrame(f: *Fixture, colors: [4][4]u8) !void {
    const bytes = try f.t.readbackBGRA(a);
    defer a.free(bytes);
    const viewport = f.state.browser.viewport;
    for (colors, 0..) |color, i| {
        const x = viewport.x + viewport.w * (if (i % 2 == 0) @as(f32, 0.25) else 0.75);
        const y = viewport.y + viewport.h * (if (i / 2 == 0) @as(f32, 0.25) else 0.75);
        try eq([4]u8{ color[2], color[1], color[0], color[3] }, pixel(f, bytes, x, y));
    }
}

test "LIVE Windows SHM -> Vulkan RTX 5070 Browser" {
    const f = try Fixture.init(.browser);
    defer f.deinit();
    const t = f.t;
    const s = &f.state.browser;
    s.tabs = &.{ .{ .snapshot = .{ .tab_id = 41, .url = "https://example.org/", .title = "Project", .can_go_back = true }, .pinned = true }, .{ .snapshot = .{ .tab_id = 52, .url = "about:blank", .title = "Notes" } } };
    s.active_tab = 41;
    var random: [12]u8 = undefined;
    std.testing.io.random(&random);
    const name = if (builtin.os.tag == .windows)
        try std.fmt.allocPrint(a, "Local\\workspace-view-{x}", .{&random})
    else
        try std.fmt.allocPrint(a, "/ws-{x}", .{random[0..8]});
    defer a.free(name);
    const pool = shm.EngineMsg{ .type = "shm_pool", .shm_name = name, .pool = 3, .tab_id = 41, .width = 16, .height = 12, .stride = 72, .slots = 2, .slot_bytes = 864, .pixel_fmt = "rgba" };
    var writer = try shm.Writer.createNamed(a, pool);
    defer writer.close();
    var reader = try shm.Reader.openNamed(a, pool);
    defer reader.close();
    s.reader = &reader;
    const first = [4][4]u8{ .{ 23, 46, 89, 255 }, .{ 206, 129, 37, 255 }, .{ 42, 185, 119, 255 }, .{ 141, 75, 199, 255 } };
    const second = [4][4]u8{ first[3], first[2], first[1], first[0] };
    try fillSlot(&writer, 0, first);
    var event = shm.EngineMsg{ .type = "shm_frame", .tab_id = 41, .pool = 3, .frame_id = 12, .slot = 0 };
    try reader.selectFrame(event);
    try t.frame();
    try f.checkAdapter();
    try expectFrame(f, first);
    const handle = s.texture;
    try expect(handle != 0);
    const resources = &t.ctx.renderer.?.resources;
    const first_revision = resources.textures.get(handle).?.revision;
    try eq(@as(u64, 12), (try f.last(.browser_frame_read)).id);
    try fillSlot(&writer, 1, second);
    event.slot = 1;
    event.frame_id = 13;
    try s.publish(t.ctx, &reader, event, f.state.sink);
    try t.frame();
    try eq(handle, s.texture);
    try eq(first_revision + 1, resources.textures.get(handle).?.revision);
    try eq(@as(?u64, 13), s.uploaded_seq);
    try expectFrame(f, second);
    try fillSlot(&writer, 1, first);
    try reader.selectFrame(event);
    try t.frame();
    try eq(ui.scene.Mode.unchanged, t.mode);
    try eq(first_revision + 1, resources.textures.get(handle).?.revision);
    try eq(@as(u32, 0), t.lastStats().draw_calls);
    try expectFrame(f, second);
    try fillSlot(&writer, 1, second);
    event.frame_id = 14;
    try s.publish(t.ctx, &reader, event, f.state.sink);
    try expect(!t.frameRequested());
    try eq(@as(u64, 14), (try f.last(.browser_frame_read)).id);
    try t.frame();
    try eq(first_revision + 1, resources.textures.get(handle).?.revision);
    try eq(ui.scene.Mode.unchanged, t.mode);
    const v = s.viewport;
    try t.click(v.x + 17, v.y + 26);
    try t.wheel(v.x + 17, v.y + 26, 40);
    try t.textInput("界");
    try t.frame();
    const pointer = try f.last(.browser_pointer);
    try eq(@as(u64, 41), pointer.id);
    try eq(@as(f32, 17), pointer.x);
    try eq(@as(f32, 26), pointer.y);
    try expect((try f.last(.browser_wheel)).y != 0);
    try strings("界", (try f.last(.browser_key)).text());
    const key = ui.platform.Key{ .code = 'A', .scan = 30, .extended = false, .repeated = false, .shift = false, .ctrl = false, .alt = false };
    try expect(f.state.forwardNative(t.ctx, .{ .key_down = key }));
    try strings("down", (try f.last(.browser_key)).text());
    try expect(f.state.forwardNative(t.ctx, .{ .key_up = key }));
    try strings("up", (try f.last(.browser_key)).text());
    try f.click(browser.address_id);
    try t.keyDown(.a, .{ .ctrl = true });
    try t.textInput("https://example.net/search");
    try t.keyDown(.enter, .{});
    try t.frame();
    try strings("https://example.net/search", (try f.last(.browser_navigate)).text());
    try f.click(browser.find_button_id);
    try t.frame();
    try f.click(browser.find_id);
    try t.textInput("diff");
    try t.keyDown(.enter, .{});
    try t.frame();
    try strings("diff", (try f.last(.browser_find)).text());
    try f.click(browser.tabId(52));
    try eq(@as(u64, 52), (try f.last(.browser_select_tab)).id);
    try f.click(ws.launcher_id);
    try t.wheel(100, 300, 500);
    try t.frame();
    try f.click(w.childId(ws.launcher_menu_id, 4));
    try t.frame();
    _ = try f.last(.browser_new_tab);
    try f.click(browser.closeId(52));
    try eq(@as(u64, 52), (try f.last(.browser_close_tab)).id);
    std.debug.print("Live Windows SHM on {s}, four exact color samples on each of two publications, texture {d} reused\n", .{ std.mem.sliceTo(&t.lastStats().adapter_name, 0), handle });
}

test "Files breadcrumb, Markdown preview toggle, image preview, unsaved guard & Workspace Launcher" {
    const f = try Fixture.init(.files);
    defer f.deinit();
    const t = f.t;
    const s = &f.state.files;
    s.nodes = &.{
        .{ .Path = "docs", .Directory = true },
        .{ .Path = "docs/README.md" },
        .{ .Path = "docs/notes.txt" },
        .{ .Path = "docs/logo.png" },
    };
    try s.loadDocument(.{ .Path = "docs/README.md", .Text = "# Hello\n\n- [x] **Done**\n\n```zig\nconst x = 1;\n```\n", .Digest = "md1" });
    try expect(s.markdown_preview);
    try t.frame();
    // Click breadcrumb folder segment "docs" returns to tree and opens dir
    try f.click(w.childId(files.ids.breadcrumb, 0));
    try strings("docs", (try f.last(.open_dir)).text());
    try expect(s.file_list_visible);
    try t.frame();
    // Re-enter the already-selected file detail to test reveal & open externally
    try f.click(treeId("docs/README.md"));
    try t.frame();
    try expect(!s.file_list_visible);
    try f.click(files.ids.reveal);
    try strings("docs/README.md", (try f.last(.reveal_file)).text());
    try f.click(files.ids.open_external);
    try strings("docs/README.md", (try f.last(.open_external_file)).text());
    // Toggle Markdown Preview -> Source editor
    try f.click(files.ids.md_toggle);
    try expect(!s.markdown_preview);
    try t.frame();
    // Edit source to make dirty, then try switching files
    try f.click(files.ids.editor);
    try t.textInput("edited ");
    try t.frame();
    try expect(s.dirty());
    f.events.clearRetainingCapacity();
    try f.click(files.ids.files_back);
    try f.t.frame();
    try f.click(treeId("docs/notes.txt"));
    try t.frame();
    try expect(s.pending_open_path != null);
    try strings("docs/notes.txt", s.pending_open_path.?);
    for (f.events.items) |event| try expect(event.tag != .open_file);
    // Cancel unsaved prompt
    try f.click(files.ids.unsaved_cancel);
    try t.frame();
    try expect(s.pending_open_path == null);
    // Trigger again and choose Save & Switch
    try f.click(files.ids.files_back);
    try f.t.frame();
    try f.click(treeId("docs/notes.txt"));
    try t.frame();
    try f.click(files.ids.unsaved_save);
    _ = try f.last(.save_file);
    try strings("docs/notes.txt", (try f.last(.open_file)).text());

    // Image preview fallback card & Open Externally
    try s.loadDocument(.{ .Path = "docs/logo.png", .Binary = true, .Digest = "img1" });
    try t.frame();
    try f.click(files.ids.image_open_ext);
    try strings("docs/logo.png", (try f.last(.open_external_file)).text());

    // Workspace + Launcher -> Handoffs sub-panel
    f.state.tasks = &.{.{
        .ID = "task-1",
        .Title = "Verify parser edge cases",
        .State = "ready",
        .Attempt = 2,
        .Contract = "Cover UTF-8 boundaries",
        .Check = "zig build test",
        .ReviewID = "rev-1",
    }};
    f.state.reviews = &.{.{
        .ID = "rev-1",
        .TaskID = "task-1",
        .Verdict = .{
            .decision = "approve",
            .findings = &.{.{ .file = "src/parser.zig", .line = 42, .issue = "Check empty slice" }},
        },
    }};
    try f.click(ws.launcher_id);
    try expect(f.state.launcher_open);
    try t.wheel(100, 300, 580);
    try t.frame();
    try f.click(w.childId(ws.launcher_menu_id, 6));
    try eq(ws.WorkspaceTab.handoffs, f.state.tab);
    try t.frame();
    try f.click(w.childId(std.hash.Wyhash.hash(0, "ws.task.accept"), 0));
    try strings("task-1", (try f.last(.task_accept)).text());
    try f.click(w.childId(std.hash.Wyhash.hash(0, "ws.finding"), 0));
    const jump = try f.last(.open_file_line);
    try strings("src/parser.zig", jump.text());
    try eq(@as(i64, 42), jump.number);
}

test "Git multi-lane topology graph, search, pagination & 14 git.action ops" {
    const commits = [_]@import("app").protocol.GitCommitInfo{
        .{ .hash = "c5", .short_hash = "c5", .parents = &.{ "c4", "c3" }, .subject = "Merge feat/graph into main", .author_name = "Alice", .is_head = true, .refs = &.{.{ .name = "main", .current = true }} },
        .{ .hash = "c3", .short_hash = "c3", .parents = &.{"c2"}, .subject = "Add multi-lane layout", .author_name = "Bob", .refs = &.{.{ .name = "feat/graph" }} },
        .{ .hash = "c4", .short_hash = "c4", .parents = &.{"c2"}, .subject = "Polish toolbar", .author_name = "Alice" },
        .{ .hash = "c2", .short_hash = "c2", .parents = &.{"c1"}, .subject = "Base commit", .author_name = "Alice" },
        .{ .hash = "c1", .short_hash = "c1", .parents = &.{}, .subject = "Initial commit", .author_name = "Alice" },
    };
    var graph = git.GitGraph{};
    defer graph.deinit(a);
    try git.buildGitGraph(a, &commits, &graph);
    try eq(@as(usize, 5), graph.rows.items.len);
    try expect(graph.global_max_cols >= 2);
    try expect(graph.rows.items[0].is_head and graph.rows.items[0].is_merge);
    try eq(@as(usize, 2), graph.outEdges(graph.rows.items[0]).len); // forks into 2 lanes
    try eq(@as(u16, 1), graph.rows.items[1].lane); // feature branch on lane 1
    try eq(@as(usize, 1), graph.passCols(graph.rows.items[1]).len); // main passes straight through lane 0
    // c4 converges back into lane 1 (which already expects c2)
    const c4_out = graph.outEdges(graph.rows.items[2]);
    try eq(@as(usize, 1), c4_out.len);
    try eq(@as(u16, 0), c4_out[0].from_col);
    try eq(@as(u16, 1), c4_out[0].to_col);
    try eq(@as(u16, 1), graph.rows.items[3].lane); // c2 continues on lane 1

    const f = try Fixture.init(.git_log);
    defer f.deinit();
    const s = &f.state.git;
    s.log = .{
        .is_git = true,
        .current_branch = "main",
        .has_more = true,
        .ahead = 2,
        .behind = 1,
        .branches = &.{ .{ .name = "main", .current = true }, .{ .name = "feat/graph" } },
        .commits = &commits,
    };
    try f.t.frame();
    try f.checkAdapter();
    // Pagination button emits git_log_query with skip = 5
    try f.click(git.ids.load_more);
    try eq(@as(i64, 5), (try f.last(.git_log_query)).number);
    // Search commits
    try f.click(git.ids.log_search);
    try f.t.textInput("toolbar");
    try f.t.keyDown(.enter, .{});
    try f.t.frame();
    try strings("toolbar", (try f.last(.git_log_query)).text());
    // Destructive git op (reset_hard) requires confirmation
    try s.beginGitOp(.reset_hard, "c4", "", f.state.sink);
    try f.t.frame();
    try expect(s.pending_op != null);
    try f.click(git.ids.op_confirm);
    const reset_ev = try f.last(.git_op);
    try eq(@as(u64, @backingInt(ws.GitOpKind.reset_hard)), reset_ev.id);
    try strings("c4", reset_ev.text());
    // Input git op (create_branch)
    try s.beginGitOp(.create_branch, "c5", "", f.state.sink);
    try f.t.frame();
    try f.click(git.ids.op_input);
    try f.t.textInput("release/v1");
    try f.t.frame();
    try f.click(git.ids.op_confirm);
    const br_ev = try f.last(.git_op);
    try eq(@as(u64, @backingInt(ws.GitOpKind.create_branch)), br_ev.id);
    try strings("release/v1", br_ev.text());
}

test "PR and Issue clicks, loading feedback, retry and back use the same selected item" {
    const f = try Fixture.init(.github);
    defer f.deinit();
    const s = &f.state.git;
    s.pull_requests = &.{.{ .number = 18, .title = "PR", .list_body = "Preview", .status = .open }};
    s.issues = &.{.{ .number = 17, .title = "Issue", .list_body = "First line", .status = .open }};
    for ([_]git.ItemKey{ .{ .kind = .pull_requests, .number = 18 }, .{ .kind = .issues, .number = 17 } }) |key| {
        s.hub_tab = key.kind;
        try f.t.frame();
        try f.click(git.itemId(key));
        try eq(key.number, (try f.last(.github_detail)).number);
        s.detail_load.status = .loading;
        try f.t.frame();
        _ = try f.region(git.ids.hub_loading);
        s.detail_load.status = .failed;
        try f.t.frame();
        try f.click(git.ids.hub_retry);
        try eq(key.number, (try f.last(.github_detail)).number);
        try f.click(git.ids.detail_back);
        try expect(s.selected_item == null and s.detail_load.status == .idle);
    }
}

fn expectDetailPixels(f: *Fixture, first: []const u8, next: []const u8) !void {
    const region = try f.region(git.ids.detail_scroll);
    const left: usize = @intFromFloat(region.x);
    const right: usize = @intFromFloat(region.right());
    const y0: usize = @intFromFloat(region.y);
    const y1: usize = @intFromFloat(region.bottom());
    try expect(right > left and y1 > y0);
    for (y0..y1) |y| {
        const start = (y * f.t.width + left) * 4;
        const end = (y * f.t.width + right) * 4;
        try std.testing.expectEqualSlices(u8, first[start..end], next[start..end]);
    }
}

test "GitHub Markdown stays in place through detail completion and both scroll limits" {
    const f = try Fixture.init(.github);
    defer f.deinit();
    const s = &f.state.git;
    const t = f.t;
    const text = try std.mem.concat(a, u8, &@as([30][]const u8, @splat("## Heading\n\n- **Example** 测试滚动时的文字和行内代码 `test`\n- Second line\n\n")));
    defer a.free(text);
    s.pull_requests = &.{.{ .number = 10, .title = "A stable preview", .status = .open, .list_body = text }};
    s.selected_item = .{ .kind = .pull_requests, .number = 10 };
    s.detail_load.status = .loading;
    try t.frame();
    try t.advance(320);
    const area = try f.region(git.ids.detail_scroll);
    for (0..6) |_| {
        try t.trackpad(area.x + 52, area.y + 30, 19.25);
        try t.advance(16);
    }
    const before = try t.readbackBGRA(a);
    defer a.free(before);
    const offset = s.detail_offset;
    try expect(offset > 100);
    s.pr_detail = .{ .Number = 10, .Title = "A stable preview", .State = "OPEN", .Body = text, .Labels = &.{"bug"}, .Comments = &.{.{ .Author = "test", .Body = "Extra comment" }} };
    s.detail_load.status = .ready;
    try t.advance(16);
    try eq(area, try f.region(git.ids.detail_scroll));
    try eq(offset, s.detail_offset);
    const after = try t.readbackBGRA(a);
    defer a.free(after);
    try expectDetailPixels(f, before, after);
    for ([_]f32{ 90000, -90000 }) |delta| {
        try t.wheel(area.x + 52, area.y + 30, delta);
        try t.advance(16);
        const edge = try t.readbackBGRA(a);
        defer a.free(edge);
        try eq(if (delta > 0) s.detail_height - area.h else @as(f32, 0), s.detail_offset);
        try t.wheel(area.x + 52, area.y + 30, delta);
        try t.advance(16);
        const again = try t.readbackBGRA(a);
        defer a.free(again);
        try expectDetailPixels(f, edge, again);
    }
}

test "linked merged PR opens without a PR list and back restores the issue and its scroll" {
    const f = try Fixture.init(.github);
    defer f.deinit();
    const s = &f.state.git;
    const t = f.t;
    s.hub_tab = .issues;
    const body = try std.mem.concat(a, u8, &@as([28][]const u8, @splat("Paragraph\n\n")));
    defer a.free(body);
    s.issues = &.{.{ .number = 6, .title = "Issue", .status = .closed, .body = body, .loaded_at = 0, .related = &.{.{
        .Number = 10,
        .Title = "Merged work",
        .State = "MERGED",
        .URL = "https://github.com/a/b/pull/10",
        .Local = true,
        .Body = "First paint",
    }} }};
    try t.frame();
    try f.click(git.itemId(.{ .kind = .issues, .number = 6 }));
    try t.frame();
    try eq(@as(usize, 0), f.events.items.len);
    try f.click(git.ids.jump_related);
    try t.frame();
    const offset = s.detail_offset;
    try expect(offset > 0);
    try f.click(w.childId(git.ids.related, 0));
    try eq(@as(i64, 10), (try f.last(.github_detail)).number);
    try t.frame();
    try eq(git.HubTab.pull_requests, s.selected_item.?.kind);
    try f.click(git.ids.detail_back);
    try t.frame();
    try eq(@as(i64, 6), s.selected_item.?.number);
    try eq(offset, s.detail_offset);
    try expect(s.detail_load.status == .ready);
    try f.click(git.ids.hub_refresh);
    try eq(@as(i64, 6), (try f.last(.github_detail)).number);
}

test "GitHub full PR detail tabs, ReviewThreads, CI Fix with Agent, Watch & Create PR" {
    const f = try Fixture.init(.github);
    defer f.deinit();
    const s = &f.state.git;
    s.pull_requests = &.{.{ .number = 88, .title = "Native GPU graph", .author = "octocat", .status = .open }};
    s.pr_detail = .{
        .Number = 88,
        .Title = "Native GPU graph",
        .State = "OPEN",
        .Author = "octocat",
        .HeadRef = "feat/gpu",
        .BaseRef = "main",
        .Additions = 120,
        .Deletions = 14,
        .Mergeable = "MERGEABLE",
        .Body = "## Summary\nAdds multi-lane graph.",
        .Labels = &.{"enhancement"},
        .Reviewers = &.{"reviewer1"},
        .ReviewThreads = &.{.{
            .ID = "TH_1",
            .Path = "src/graph.zig",
            .Line = 24,
            .DiffHunk = "@@ -20,4 +20,6 @@\n+const lane = 1;",
            .IsResolved = false,
            .Comments = &.{.{ .Author = "reviewer1", .Body = "Nice cutout radius!" }},
        }},
        .Checks = &.{
            .{ .Name = "zig-test", .Workflow = "CI", .Status = "completed", .Conclusion = "FAILURE", .RunID = "991" },
            .{ .Name = "lint", .Workflow = "CI", .Status = "completed", .Conclusion = "SUCCESS", .RunID = "992" },
        },
        .Files = &.{.{ .Path = "src/graph.zig", .Additions = 120, .Deletions = 14, .Status = "M" }},
    };
    try f.t.frame();
    try f.click(git.itemId(.{ .kind = .pull_requests, .number = 88 }));
    try f.t.frame();
    // Watch PR toggle
    try f.click(git.ids.watch_pr);
    try eq(@as(i64, 88), (try f.last(.github_watch_pr)).number);
    try eq(@as(u64, 1), (try f.last(.github_watch_pr)).id);
    // Review approve & merge with delete branch
    try f.click(git.ids.approve);
    try eq(@as(u64, @backingInt(ws.GitHubReviewEvent.approve)), (try f.last(.github_review_pr)).id);
    try f.click(git.ids.delete_branch);
    try f.click(git.ids.merge);
    const merge_ev = try f.last(.github_merge_pr_opts);
    try eq(@as(i64, 88), merge_ev.number);
    try eq(@as(u64, 1), merge_ev.id);
    // Switch to Checks tab -> expand failed check & click Fix with Agent
    try f.click(w.childId(git.ids.pr_detail_tabs, 1));
    try f.click(git.ids.agent_fix_all);
    try eq(@as(i64, 88), (try f.last(.github_agent_fix)).number);
    // Switch to Files tab -> click file row
    try f.click(w.childId(git.ids.pr_detail_tabs, 2));
    try f.click(w.childId(std.hash.Wyhash.hash(0, "workspace.git.pr.file"), 0));
    try strings("src/graph.zig", (try f.last(.open_file)).text());
    // Return from the full-width detail before opening the list action.
    try f.click(git.ids.detail_back);
    try f.t.frame();
    // Create PR form
    try f.click(git.ids.new_pr);
    try f.click(git.ids.pr_title);
    try f.t.textInput("Ship parity");
    try f.t.frame();
    try f.click(git.ids.pr_create_submit);
    try strings("Ship parity", (try f.last(.github_create_pr)).text());
}

test "split terminal draws every pane, routes focus and resize per pane and drags a divider to a ratio" {
    const tf = try Fixture.init(.terminal);
    defer tf.deinit();
    const ts = &tf.state.terminal;
    ts.open(testGhosttyLib()) catch |err| {
        if (builtin.os.tag == .windows or err != error.LibraryNotFound) return err;
        return error.SkipZigTest;
    };
    try ts.feed("one");
    ts.root_pane = 1;
    const layout_json =
        \\{"layout":{"split":1,"ratio":0.5,"a":{"pane":1},"b":{"pane":2}},"active":2,"layout_rev":4,
        \\"panes":[{"id":1,"title":"zsh","cwd":"/repo","location":"","ended":false,"exit_code":0},
        \\{"id":2,"title":"","cwd":"/repo","location":"","ended":true,"exit_code":3}]}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, a, layout_json, .{});
    defer parsed.deinit();
    try eq(term.LayoutResult.applied, try ts.setLayout(parsed.value));
    try eq(@as(usize, 2), ts.paneCount());
    try eq(@as(i32, 2), ts.active_pane);
    const second = try ts.ensurePaneView(2);
    try second.feed("two");
    // An older layout state is ignored.
    try eq(term.LayoutResult.stale, try ts.setLayout(parsed.value.object.get("panes").?));

    try tf.t.frame();
    try tf.t.frame();
    try expect(!ts.viewport.isEmpty() and !second.viewport.isEmpty());
    try expect(ts.viewport.right() <= second.viewport.x);
    try expect(second.grid != null and second.grid.?.at(0, 0).?.codepoint == 't');
    try expect(ts.grid != null and ts.grid.?.at(0, 0).?.codepoint == 'o');
    // Each pane reports its own cell size.
    var resized = [_]bool{ false, false };
    for (tf.events.items) |e| if (e.tag == .terminal_resize and e.number >= 1 and e.number <= 2) {
        resized[@intCast(e.number - 1)] = true;
    };
    try expect(resized[0] and resized[1]);
    // The ended pane stays with an exit mark; "Close pane" is available with 2 panes.
    const label = try term.paneLabel(a, ts, 2);
    defer a.free(label);
    try expect(std.mem.indexOf(u8, label, "(3)") != null);
    tf.events.clearRetainingCapacity();
    try tf.click(term.close_pane_id);
    try strings("2", (try tf.last(.terminal_close_pane)).text());

    // A click in the left pane makes it active.
    tf.events.clearRetainingCapacity();
    try tf.t.click(ts.viewport.x + 12, ts.viewport.y + 12);
    try tf.t.frame();
    try strings("1", (try tf.last(.terminal_focus_pane)).text());
    try eq(@as(i32, 1), ts.active_pane);
    try expect(ts.activeView() == ts);
    // Only the active pane sends wheel input to its app.
    try ts.feed("\x1b[?1049h");
    try second.feed("\x1b[?1049h");
    tf.events.clearRetainingCapacity();
    try tf.t.wheel(second.viewport.x + 12, second.viewport.y + 12, -second.cell_height);
    try tf.t.wheel(ts.viewport.x + 12, ts.viewport.y + 12, -ts.cell_height);
    try tf.t.frame();
    var input_buf: [64]u8 = undefined;
    try strings("\x1b[A", try terminalInput(tf, &input_buf));
    try ts.feed("\x1b[?1049l");
    try second.feed("\x1b[?1049l");

    // Dragging the divider moves the split and sends the ratio, clamped to 0.15..0.85.
    tf.events.clearRetainingCapacity();
    const div = try tf.region(term.dividerId(1));
    const cx = div.x + div.w / 2;
    const cy = div.y + div.h / 2;
    try tf.t.mouseDown(cx, cy);
    try tf.t.moveMouse(cx + 60, cy);
    try tf.t.frame();
    const moved = try tf.last(.terminal_split_ratio);
    try eq(@as(i64, 1), moved.number);
    try expect(moved.x > 0.5);
    try tf.t.advance(100);
    try tf.t.moveMouse(cx + 5000, cy);
    try tf.t.mouseUp(cx + 5000, cy);
    try tf.t.frame();
    const released = try tf.last(.terminal_split_ratio);
    try expect(@abs(released.x - 0.85) < 0.0001);
    try expect(@abs(ts.layout.items[0].ratio - 0.85) < 0.0001);
    try tf.t.frame();
    try expect(ts.viewport.w > second.viewport.w);

    // A layout with one pane drops the split tree and the other pane view.
    const single = try std.json.parseFromSlice(std.json.Value, a, "{\"layout\":{\"pane\":1},\"active\":1,\"layout_rev\":5,\"panes\":[{\"id\":1}]}", .{});
    defer single.deinit();
    try eq(term.LayoutResult.applied, try ts.setLayout(single.value));
    try expect(!ts.hasLayout() and ts.paneView(2) == null);
    try tf.t.frame();
}

test "split terminal maximizes one pane and restores every pane (GUI-only zoom)" {
    const tf = try Fixture.init(.terminal);
    defer tf.deinit();
    const ts = &tf.state.terminal;
    ts.open(testGhosttyLib()) catch |err| {
        if (builtin.os.tag == .windows or err != error.LibraryNotFound) return err;
        return error.SkipZigTest;
    };
    try ts.feed("one");
    ts.root_pane = 1;
    const layout_json =
        \\{"layout":{"split":1,"ratio":0.5,"a":{"pane":1},"b":{"pane":2}},"active":2,"layout_rev":4,
        \\"panes":[{"id":1,"title":"zsh","cwd":"/repo","location":"","ended":false,"exit_code":0},
        \\{"id":2,"title":"","cwd":"/repo","location":"","ended":false,"exit_code":0}]}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, a, layout_json, .{});
    defer parsed.deinit();
    try eq(term.LayoutResult.applied, try ts.setLayout(parsed.value));
    const second = try ts.ensurePaneView(2);
    try second.feed("two");
    try tf.t.frame();
    try tf.t.frame();
    const split_w = second.viewport.w;
    try expect(split_w > 0 and !ts.viewport.isEmpty());
    try eq(@as(i32, 0), term.zoom.zoomed(ts));
    {
        const badge = try term.zoom.badgeLabel(a, ts);
        defer a.free(badge);
        try strings("2 panes", badge);
    }
    _ = try tf.region(term.dividerId(1));

    // The header toggle zooms the active pane. The pane fills the terminal area,
    // the divider is gone, and the daemon layout does not change (no pane RPC).
    tf.events.clearRetainingCapacity();
    try tf.click(term.pane_zoom_id);
    try eq(@as(i32, 2), term.zoom.zoomed(ts));
    try tf.t.frame();
    try tf.t.frame();
    try expect(second.viewport.w > split_w * 1.5);
    try std.testing.expectError(error.MissingRegion, tf.region(term.dividerId(1)));
    for (tf.events.items) |e| try expect(e.tag != .terminal_close_pane and e.tag != .terminal_focus_pane and
        e.tag != .terminal_split_h and e.tag != .terminal_split_v and e.tag != .terminal_split_ratio);
    {
        const badge = try term.zoom.badgeLabel(a, ts);
        defer a.free(badge);
        try strings("Zoomed · 2", badge);
    }
    try strings("Restore panes", term.zoom.tooltip(ts, 2));

    // The header toggle restores every pane.
    try tf.click(term.pane_zoom_id);
    try eq(@as(i32, 0), term.zoom.zoomed(ts));
    try tf.t.frame();
    try tf.t.frame();
    _ = try tf.region(term.dividerId(1));

    // The strip toggle of the other pane makes that pane active and zooms it.
    tf.events.clearRetainingCapacity();
    try tf.click(term.zoom.paneButtonId(1));
    try strings("1", (try tf.last(.terminal_focus_pane)).text());
    try eq(@as(i32, 1), ts.active_pane);
    try eq(@as(i32, 1), term.zoom.zoomed(ts));
    try tf.t.frame();
    try tf.t.frame();
    try expect(ts.viewport.w > split_w * 1.5);
    // The strip toggle of the zoomed pane restores every pane.
    try tf.click(term.zoom.paneButtonId(1));
    try eq(@as(i32, 0), term.zoom.zoomed(ts));

    // A split restores every pane before the daemon adds the new pane (Go setZoom(0)).
    try tf.t.frame();
    try tf.click(term.pane_zoom_id);
    try eq(@as(i32, 1), term.zoom.zoomed(ts));
    try tf.t.frame();
    tf.events.clearRetainingCapacity();
    try tf.click(term.split_h_id);
    _ = try tf.last(.terminal_split_h);
    try eq(@as(i32, 0), term.zoom.zoomed(ts));

    // The zoom clears when one pane remains in the layout.
    term.zoom.set(ts, 1);
    const single = try std.json.parseFromSlice(std.json.Value, a, "{\"layout\":{\"pane\":1},\"active\":1,\"layout_rev\":5,\"panes\":[{\"id\":1}]}", .{});
    defer single.deinit();
    _ = try ts.setLayout(single.value);
    try eq(@as(i32, 0), ts.zoom_pane);
    try eq(@as(i32, 0), term.zoom.zoomed(ts));
}

test "Terminal split/zoom/bracketed-paste & Browser engine banner, New Tab, dialog & permissions" {
    // 1. Terminal enhancements
    const tf = try Fixture.init(.terminal);
    defer tf.deinit();
    const ts = &tf.state.terminal;
    ts.cwd_hint = "/repo/kephal";
    ts.panes = &.{ .{ .id = "p1", .title = "zsh", .active = true }, .{ .id = "p2", .title = "zig" } };
    ts.pane_id = "p1";
    try tf.t.frame();
    try tf.click(term.split_h_id);
    _ = try tf.last(.terminal_split_h);
    try tf.click(term.split_v_id);
    _ = try tf.last(.terminal_split_v);
    const before_sz = ts.font_size;
    try tf.click(term.zoom_in_id);
    try eq(before_sz + 1, ts.font_size);
    try tf.click(term.zoom_out_id);
    try eq(before_sz, ts.font_size);
    if (ts.open(testGhosttyLib())) |_| {
        try tf.t.frame();
        try tf.t.click(ts.viewport.x + 12, ts.viewport.y + 12);
        try tf.t.frame();
        tf.events.clearRetainingCapacity();
        try tf.t.clipboard.appendSlice(a, "echo one\necho two");
        try tf.t.keyDown(.v, .{ .ctrl = true, .shift = true });
        try tf.t.frame();
        const pasted = (try tf.last(.terminal_input)).text();
        try expect(std.mem.startsWith(u8, pasted, "\x1b[200~"));
        try expect(std.mem.endsWith(u8, pasted, "\x1b[201~"));
    } else |err| if (builtin.os.tag == .windows or err != error.LibraryNotFound) return err;

    // 2. Browser chrome: engine banner, rich New Tab, site info clear data, JS dialog & permissions
    const bf = try Fixture.init(.browser);
    defer bf.deinit();
    const bs = &bf.state.browser;
    bs.engine.status = "not_installed";
    bs.bookmarks = &.{.{ .title = "Docs", .url = "https://ziglang.org" }};
    bs.tabs = &.{.{
        .snapshot = .{ .tab_id = 7, .url = "about:blank", .title = "New Tab", .agent_driven = true },
        .pending_dialog = .{ .id = 101, .kind = "prompt", .origin = "https://app.local", .message = "Token?", .default_text = "abc" },
        .pending_permission = .{ .id = 202, .is_media = true, .origin = "https://app.local", .kinds = &.{"camera"} },
    }};
    bs.active_tab = 7;
    try bf.t.frame();
    try bf.click(browser.engine_action_id);
    try strings("install", (try bf.last(.browser_engine_action)).text());
    try bf.click(w.childId(browser.dialog_ok_id, 0));
    try bf.click(w.childId(browser.perm_allow_id, 0));
    try bf.click(browser.dialog_input_id);
    try bf.t.keyDown(.enter, .{});
    try bf.t.frame();
    for (bf.events.items) |ev| try expect(ev.tag != .browser_dialog_reply and ev.tag != .browser_permission_reply);
    try bf.t.advance(435); // 499 ms since both prompts appeared
    _ = try bf.region(w.childId(browser.dialog_ok_id, 0));
    try bf.t.advance(1);
    try bf.click(browser.dialog_ok_id);
    const dlg = try bf.last(.browser_dialog_reply);
    try eq(@as(u64, 101), dlg.id);
    try eq(@as(i64, 1), dlg.number);
    try strings("abc", dlg.text());
    try bf.click(browser.perm_allow_id);
    const perm = try bf.last(.browser_permission_reply);
    try eq(@as(u64, 202), perm.id);
    try eq(@as(i64, 1), perm.number);
    bs.remember_media = Fixture.rememberMedia;
    var media_tab = bs.tabs[0];
    media_tab.pending_permission.?.top_origin = "https://app.local";
    bs.tabs = (&media_tab)[0..1];
    try bf.t.frame();
    try std.testing.expectError(error.MissingRegion, bf.region(browser.perm_remember_id));
    media_tab.snapshot.agent_driven = false;
    media_tab.snapshot.context.kind = "private";
    try bf.t.frame();
    try std.testing.expectError(error.MissingRegion, bf.region(browser.perm_remember_id));
    media_tab.snapshot.context.kind = "normal";
    media_tab.pending_permission.?.top_origin = "https://another.local";
    try bf.t.frame();
    try std.testing.expectError(error.MissingRegion, bf.region(browser.perm_remember_id));
    media_tab.pending_permission.?.top_origin = "https://app.local";
    media_tab.pending_permission.?.id = 203;
    try bf.t.frame();
    try bf.click(w.childId(browser.perm_remember_id, 0));
    try expect(bf.remembered == null);
    try bf.t.advance(500);
    try bf.click(browser.perm_remember_id);
    try eq(@as(u64, 203), bf.remembered.?.request_id);
    try eq(@as(u64, 7), bf.remembered.?.tab_id);
    try expect(bf.remembered.?.allow);
    try expect(bf.remembered.?.persist);
    // Site info popover -> Clear Cache & Cookies
    try bf.click(browser.site_info_id);
    try bf.click(browser.clear_all_data_id);
    const clr = try bf.last(.browser_clear_data);
    try eq(@as(i64, 3), clr.number);
}

test "Files and changes navigate full-width at narrow and wide sizes" {
    const f = try Fixture.init(.files);
    defer f.deinit();
    const t = f.t;
    const Panel = struct {
        width: f32 = 719,
        state: *ws.WorkspaceState,
        fn paint(c: *w.UiContext, bounds: w.Rect) !void {
            const panel: *@This() = @ptrCast(@alignCast(c.user_data.?));
            try ws.paint(c, w.rect(bounds.x, bounds.y, panel.width, bounds.h), panel.state);
        }
    };
    var panel = Panel{ .state = &f.state };
    t.setView(Panel.paint, &panel);
    const s = &f.state.files;
    s.nodes = &.{.{ .Path = "docs/note.md" }};
    try s.loadDocument(.{ .Path = "docs/note.md", .Text = "A **bold** *italic* [link](https://example.com) and `code`." });
    try t.frame();
    const preview = try f.region(files.ids.md_scroll);
    try eq(@as(f32, 719), preview.w);
    try std.testing.expectError(error.MissingRegion, f.region(files.ids.tree));
    try f.click(files.ids.md_toggle);
    try t.frame();
    try f.click(files.ids.editor);
    try t.textInput("edited ");
    try t.frame();
    try expect(s.dirty());
    try f.click(files.ids.files_back);
    try t.frame();
    try eq(@as(f32, 719), (try f.region(files.ids.tree)).w);
    try t.advance(4);
    try expect(t.frameRequested());
    try f.click(treeId("docs/note.md"));
    try t.frame();
    try expect(s.dirty());
    try eq(@as(f32, 719), (try f.region(files.ids.editor)).w);
    try s.diff.setPatch(patch_text);
    f.state.tab = .changes;
    try t.frame();
    try eq(@as(f32, 719), (try f.region(files.ids.diff)).w);
    try f.click(files.ids.changes_back);
    try t.frame();
    try eq(@as(f32, 719), (try f.region(files.ids.changes)).w);
    try t.moveMouse(0, 0);
    try t.advance(350);
    s.refreshing = true;
    try t.frame();
    try expect(t.frameRequested() and t.ctx.next_wake_at == 0);
    t.ctx.scheduler.window_focused = false;
    try t.advance(4);
    try expect(t.frameRequested() and t.ctx.next_wake_at == 0);
    t.ctx.scheduler.window_visible = false;
    try t.advance(4);
    try expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
    t.ctx.scheduler.window_visible = true;
    t.ctx.scheduler.window_focused = true;
    t.ctx.scheduler.reduce_motion = true;
    try t.advance(4);
    try expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
    t.ctx.scheduler.reduce_motion = false;
    s.refreshing = false;
    try t.advance(4);
    try expect(!t.frameRequested() and t.ctx.next_wake_at == 0);
    try f.click(std.hash.Wyhash.hash(files.ids.changes, "src/math.go"));
    try t.frame();
    try f.click(w.childId(files.ids.layout, 1));
    try expect(s.split);
    panel.width = 720;
    try t.frame();
    try eq(@as(f32, 720), (try f.region(files.ids.diff)).w);
    _ = try f.region(files.ids.changes_back);
    try std.testing.expectError(error.MissingRegion, f.region(files.ids.changes));
}

test "Markdown preview shapes styled glyphs and wraps at body leading" {
    const preview = @import("markdown_preview.zig");
    const t = try Tester.init(a, 480, 120, false);
    defer t.deinit();
    const c = t.ctx;
    try c.beginFrame(480, 120, 1, 0);
    const raw = "**Bold** *italic* `x` [link](https://example.com)";
    const area = w.rect(0, 0, 480, 120);
    const h = try preview.paintSnippet(c, area, 0, raw, .en);
    try std.testing.expectApproxEqAbs(@as(f32, 13.5 * 1.68 + 8), h, 0.001);
    const actual_count = c.scene.items.items.len;
    try eq(c.palette.inline_code_bg, c.scene.items.items[0].i.color);
    var expected = try c.text.shapeInline(&.{
        .{ .text = "Bold", .spec = .{ .px = 13.5, .weight = .bold } },
        .{ .text = " ", .spec = .{ .px = 13.5 } },
        .{ .text = "italic", .spec = .{ .px = 13.5, .italic = true } },
        .{ .text = " ", .spec = .{ .px = 13.5 } },
        .{ .text = "x", .spec = .{ .px = 13.5 * 0.875, .mono = true }, .color = c.palette.inline_code_fg },
        .{ .text = " ", .spec = .{ .px = 13.5 } },
        .{ .text = "link", .spec = .{ .px = 13.5 }, .color = c.palette.accent },
    });
    defer expected.deinit();
    try expected.emit(c.scene, 0, 15, c.palette.text);
    const items = c.scene.items.items;
    try eq(actual_count - 1, items.len - actual_count);
    for (items[1..actual_count], items[actual_count..]) |actual, glyph| {
        try eq(glyph.i.uv, actual.i.uv);
        try eq(glyph.i.color, actual.i.color);
    }
    const narrow_h = try preview.paintSnippet(c, w.rect(0, 0, 60, 120), 0, raw, .en);
    try expect(narrow_h > h);
    const lines = (narrow_h - 8) / (13.5 * 1.68);
    try std.testing.expectApproxEqAbs(@round(lines), lines, 0.001);
}

test "terminal cursor sleeps between blink phases and visually identical daemon ticks" {
    const f = try Fixture.init(.terminal);
    defer f.deinit();
    const t = f.t;
    const s = &f.state.terminal;
    s.open(testGhosttyLib()) catch |err| if (builtin.os.tag != .windows and err == error.LibraryNotFound) return error.SkipZigTest else return err;
    try t.frame();
    try expect(try s.feedChanged("\x1b[Hhello"));
    try expect(!try s.feedChanged("\x1b[Hhello"));
    try expect(!try s.feedChanged(""));
    try t.frame();
    try eq(@as(f64, 0), t.ctx.next_wake_at);
    try expect(t.ctx.layout.setFocus(term.viewport_id));
    try t.frame();
    try std.testing.expectApproxEqAbs(@as(f64, 0.530), t.ctx.next_wake_at - t.ctx.now, 0.00001);
    try eq(@as(u32, 0), t.ctx.animationRate());
    try expect(!t.ctx.requested);
    try t.advance(530);
    try std.testing.expectApproxEqAbs(@as(f64, 0.530), t.ctx.next_wake_at - t.ctx.now, 0.00001);
    try s.preedit.appendSlice(s.allocator, "測");
    try t.frame();
    try eq(@as(f64, 0), t.ctx.next_wake_at);
    const caret = term.cellRect(s, 5, 0, 1);
    const pixels = try t.readbackBGRA(a);
    defer a.free(pixels);
    try expect(coverage(f, pixels, w.rect(caret.x, caret.bottom() - 2, caret.w, 1), t.ctx.palette.terminal_fg, 10) > 1);
    s.preedit.clearRetainingCapacity();
    t.ctx.scheduler.reduce_motion = true;
    try t.frame();
    try eq(@as(f64, 0), t.ctx.next_wake_at);
    t.ctx.scheduler.reduce_motion = false;
    s.exited = true;
    try t.frame();
    try eq(@as(f64, 0), t.ctx.next_wake_at);
}

test "terminal keeps the input method on while TUIs hide the cursor or history is scrolled" {
    const f = try Fixture.init(.terminal);
    defer f.deinit();
    const t = f.t;
    const s = &f.state.terminal;
    s.open(testGhosttyLib()) catch |err| if (builtin.os.tag != .windows and err == error.LibraryNotFound) return error.SkipZigTest else return err;
    try t.frame();
    try expect(t.ctx.ime_target == null);
    try expect(t.ctx.layout.setFocus(term.viewport_id));
    // Agent TUIs hide the VT cursor (DECTCEM off) and draw their own caret.
    try s.feed("\x1b[?25l\x1b[2;4Hprompt");
    try t.frame();
    try expect(!s.grid.?.cursor.visible);
    const target = t.ctx.ime_target orelse return error.TestExpectedImeTarget;
    try eq(term.viewport_id, target.id);
    const caret = t.ctx.pixels(term.cellRect(s, 9, 1, 1));
    try eq(@as(i32, @intFromFloat(caret[0])), target.caret.x);
    try eq(@as(i32, @intFromFloat(caret[1])), target.caret.y);
    // Composition still shows at the hidden cursor.
    try s.preedit.appendSlice(s.allocator, "中");
    try t.frame();
    const pixels = try t.readbackBGRA(a);
    defer a.free(pixels);
    const pre = term.cellRect(s, 9, 1, 1);
    try expect(coverage(f, pixels, w.rect(pre.x, pre.bottom() - 2, pre.w, 1), t.ctx.palette.terminal_fg, 10) > 1);
    s.preedit.clearRetainingCapacity();
    // Scrollback moves the cursor out of view. Text input stays enabled.
    try s.feed("\x1b[?25h\r\n" ++ repeat("history\r\n", 64));
    try t.frame();
    try t.wheel(pre.x + 2, pre.y + 2, -s.cell_height * 3);
    try t.frame();
    try expect(s.grid.?.scrollback_offset < s.grid.?.total_rows -| s.grid.?.rows);
    try eq(term.viewport_id, (t.ctx.ime_target orelse return error.TestExpectedImeTarget).id);
    // An exited shell and a blurred terminal take no text.
    s.exited = true;
    try t.frame();
    try expect(t.ctx.ime_target == null);
}

fn terminalInput(f: *Fixture, buf: []u8) ![]const u8 {
    var stream = std.Io.Writer.fixed(buf);
    for (f.events.items) |*e| if (e.tag == .terminal_input) try stream.writeAll(e.text());
    return stream.buffered();
}

test "terminal wheel reaches a mouse-tracking TUI as wheel buttons at the pointer cell" {
    const f = try Fixture.init(.terminal);
    defer f.deinit();
    const t = f.t;
    const s = &f.state.terminal;
    s.open(testGhosttyLib()) catch |err| if (builtin.os.tag != .windows and err == error.LibraryNotFound) return error.SkipZigTest else return err;
    try t.frame();
    try expect(t.ctx.layout.setFocus(term.viewport_id));
    try s.feed(repeat("history\r\n", 64) ++ "\x1b[?1000h\x1b[?1006h");
    try t.frame();
    const at_bottom = s.grid.?.scrollback_offset;
    f.events.clearRetainingCapacity();
    const cell = term.cellRect(s, 4, 2, 1);
    try t.wheel(cell.x + 2, cell.y + 2, -s.cell_height * 2);
    try t.wheel(cell.x + 2, cell.y + 2, s.cell_height);
    try t.frame();
    var buf: [128]u8 = undefined;
    try strings("\x1b[<64;5;3M\x1b[<64;5;3M\x1b[<65;5;3M", try terminalInput(f, &buf));
    try eq(at_bottom, s.grid.?.scrollback_offset);
}

test "terminal wheel sends cursor keys on the alternate screen until the app turns alternate scroll off" {
    const f = try Fixture.init(.terminal);
    defer f.deinit();
    const t = f.t;
    const s = &f.state.terminal;
    s.open(testGhosttyLib()) catch |err| if (builtin.os.tag != .windows and err == error.LibraryNotFound) return error.SkipZigTest else return err;
    try t.frame();
    try expect(t.ctx.layout.setFocus(term.viewport_id));
    try s.feed(repeat("history\r\n", 64) ++ "\x1b[?1049h");
    try t.frame();
    f.events.clearRetainingCapacity();
    const cell = term.cellRect(s, 4, 2, 1);
    try t.wheel(cell.x + 2, cell.y + 2, -s.cell_height * 2);
    try t.wheel(cell.x + 2, cell.y + 2, s.cell_height);
    try t.frame();
    var buf: [128]u8 = undefined;
    try strings("\x1b[A\x1b[A\x1b[B", try terminalInput(f, &buf));
    // Application cursor keys (DECCKM) change the arrow encoding.
    try s.feed("\x1b[?1h");
    f.events.clearRetainingCapacity();
    try t.wheel(cell.x + 2, cell.y + 2, -s.cell_height);
    try t.frame();
    try strings("\x1bOA", try terminalInput(f, &buf));
    // DECRST 1007 gives the wheel back to the viewport, which has no history here.
    try s.feed("\x1b[?1007l");
    f.events.clearRetainingCapacity();
    try t.wheel(cell.x + 2, cell.y + 2, -s.cell_height);
    try t.frame();
    try strings("", try terminalInput(f, &buf));
}

test "terminal wheel scrolls history again after a TUI leaves the alternate screen and mouse mode" {
    const f = try Fixture.init(.terminal);
    defer f.deinit();
    const t = f.t;
    const s = &f.state.terminal;
    s.open(testGhosttyLib()) catch |err| if (builtin.os.tag != .windows and err == error.LibraryNotFound) return error.SkipZigTest else return err;
    try t.frame();
    try expect(t.ctx.layout.setFocus(term.viewport_id));
    try s.feed(repeat("history\r\n", 64) ++ "\x1b[?1049h\x1b[?1000h\x1b[?1006h\x1b[?1000l\x1b[?1049l");
    try t.frame();
    const at_bottom = s.grid.?.scrollback_offset;
    f.events.clearRetainingCapacity();
    const cell = term.cellRect(s, 4, 2, 1);
    try t.wheel(cell.x + 2, cell.y + 2, -s.cell_height * 3);
    try t.frame();
    try eq(at_bottom - 3, s.grid.?.scrollback_offset);
    var buf: [128]u8 = undefined;
    try strings("", try terminalInput(f, &buf));
}

test "Mermaid preview switches source, copies the fenced text and opens a zoomed diagram" {
    const f = try Fixture.init(.files);
    defer f.deinit();
    const t = f.t;
    const raw = "\x60\x60\x60mermaid\nflowchart LR\nA[Files] --> B[Preview]\n\x60\x60\x60\n";
    try f.state.files.loadDocument(.{ .Path = "diagram.md", .Text = raw });
    try t.frame();
    const doc = try f.state.files.md_cache.ensure(raw);
    const block = doc.blocks[0];
    try expect(block.is_mermaid);
    const code = doc.text(block.raw_code);
    const key = std.hash.Wyhash.hash(block.raw_code.range.start, code);
    try f.click(w.childId(key, 2));
    try strings(code, t.clipboard.items);
    try f.click(w.childId(key, 1));
    try t.frame();
    try expect((try t.ctx.memory(key)).flag);
    try std.testing.expectError(error.MissingRegion, f.region(w.childId(key, 3)));
    try f.click(w.childId(key, 0));
    try t.frame();
    try f.click(w.childId(key, 3));
    try t.frame();
    try expect(t.ctx.layout.focus_trap != null);
    try t.keyDown(.escape, .{});
    try t.advance(250);
    try t.advance(250);
    try expect(!(try t.ctx.memory(w.childId(key, 4))).flag);
}

test "GitHub photo fills a circular cover crop and settles without a wake" {
    const f = try Fixture.init(.github);
    defer f.deinit();
    const renderer = f.t.ctx.renderer.?;
    try renderer.begin();
    var rgba: [32 * 16][4]u8 = undefined;
    for (&rgba, 0..) |*px, i| px.* = if (i % 32 >= 8 and i % 32 < 24) .{ 36, 215, 71, 255 } else .{ 231, 24, 16, 255 };
    const texture = try renderer.uploadImage(0, 32, 16, 2, .{ .x = 0, .y = 0, .w = 32, .h = 16 }, std.mem.asBytes(&rgba), 32 * 4);
    defer renderer.resources.drop(texture) catch {};
    const git_state = &f.state.git;
    git_state.avatars = &.{.{ .login = "Ada", .texture = texture, .width = 32, .height = 16 }};
    git_state.pull_requests = &.{.{ .number = 81, .author = "@ada", .title = "Preview an avatar", .status = .open }};
    try f.t.frame();
    const row = try f.region(git.itemId(.{ .kind = .pull_requests, .number = 81 }));
    const avatar = w.rect(row.x + 68, row.y + 32, 18, 18);
    const pixels = try f.t.readbackBGRA(a);
    defer a.free(pixels);
    try expect(coverage(f, pixels, avatar, ui.theme.rgb(36, 215, 71), 2) > 140);
    try eq(@as(usize, 0), coverage(f, pixels, avatar, ui.theme.rgb(231, 24, 16), 2));
    try expect(!std.meta.eql(pixel(f, pixels, avatar.x, avatar.y), pixel(f, pixels, avatar.x + 9, avatar.y + 9)));
    try f.settle();
    try eq(@as(f64, 0), f.t.ctx.next_wake_at);
}

test "workspace dock accepts native horizontal wheel input and counts only open panels" {
    const f = try Fixture.init(.files);
    defer f.deinit();
    const t = f.t;
    t.width = 354;
    try t.ctx.renderer.?.resize(t.width, t.height, t.scale);
    try t.frame();
    try eq(@as(usize, 1), f.state.panels.items.len);
    for ([_]ws.WorkspaceTab{ .changes, .runs, .terminal }) |tab| {
        f.state.tab = tab;
        try t.frame();
    }
    try eq(@as(usize, 4), f.state.panels.items.len);
    try eq(@as(f32, 32), f.state.dock_bounds.h);
    const at = ui.platform.Point{ .x = @intFromFloat(f.state.dock_bounds.x + 2), .y = @intFromFloat(f.state.dock_bounds.y + 4) };
    try expect(f.state.dock_scroll > 0);
    try expect(f.state.forwardNative(t.ctx, .{ .scroll = .{ .at = at, .dx = -12, .dy = 0 } }));
    try eq(@as(f32, 0), f.state.dock_scroll);
    try t.frame();
    try eq(@as(f32, 28), (try f.region(w.childId(ws.tabs_id, @backingInt(ws.WorkspaceTab.files)))).h);
    try f.settle();
}

test "Runs panel check bar sends run.check for the active session (Go checkBar)" {
    const f = try Fixture.init(.runs);
    defer f.deinit();
    try f.t.frame();
    // Without a session the button stays disabled.
    try f.click(ws.run_check_input_id);
    try f.t.textInput("zig build test");
    try f.t.frame();
    try f.click(ws.run_check_button_id);
    try std.testing.expect(f.events.items.len == 0 or f.events.items[f.events.items.len - 1].tag != .run_check);
    f.state.check_session = true;
    try f.t.frame();
    try f.click(ws.run_check_button_id);
    try strings("zig build test", (try f.last(.run_check)).text());
    try f.t.frame();
    try strings("", f.state.check_input.text());
    // A task worker session shows a note instead of the command field.
    f.state.check_task_session = true;
    try f.t.frame();
    try std.testing.expectError(error.MissingRegion, f.region(ws.run_check_input_id));
}

fn countTag(f: *Fixture, tag: Tag) usize {
    var n: usize = 0;
    for (f.events.items) |e| {
        if (e.tag == tag) n += 1;
    }
    return n;
}

test "browser page menu answers the engine once with the chosen command or dismiss (Go finishBrowserContextMenu)" {
    const bf = try Fixture.init(.browser);
    defer bf.deinit();
    const bs = &bf.state.browser;
    bs.engine.status = "ready";
    var tab: shm.BrowserTabRecord = .{
        .snapshot = .{ .tab_id = 7, .url = "https://a.example/", .title = "A", .can_go_back = true },
        .context_menu = .{ .id = 5, .x = 10, .y = 20, .link = "https://b.example/x" },
    };
    bs.tabs = (&tab)[0..1];
    bs.active_tab = 7;
    try bf.t.frame();
    try bf.t.advance(200);
    // A link menu: open link, copy link, save link, inspect.
    try bf.click(w.childId(browser.ctx_menu_id, 0));
    const open = try bf.last(.browser_context_menu);
    try strings("open_link", open.text());
    try eq(@as(u64, 5), open.id);
    try eq(@as(i64, 7), open.number);
    // The daemon keeps the menu until it handles the reply: no second answer.
    try bf.t.frame();
    try bf.t.advance(200);
    try eq(@as(usize, 1), countTag(bf, .browser_context_menu));

    // An edit field menu closed with Escape is dismissed once.
    tab.context_menu = .{ .id = 6, .x = 4, .y = 4, .edit = true, .edit_flags = 1 << 4 };
    try bf.t.frame();
    try bf.t.advance(200);
    try std.testing.expect(!(try bf.region(w.childId(browser.ctx_menu_id, 4))).isEmpty());
    try bf.t.keyDown(.escape, .{});
    try bf.t.frame();
    try bf.t.advance(200);
    const dismissed = try bf.last(.browser_context_menu);
    try strings("dismiss", dismissed.text());
    try eq(@as(u64, 6), dismissed.id);
    try eq(@as(usize, 2), countTag(bf, .browser_context_menu));

    // A page menu without link, image or text shows the page group. Back
    // dismisses the menu, then goes back.
    tab.context_menu = .{ .id = 7, .x = 30, .y = 30 };
    try bf.t.frame();
    try bf.t.advance(200);
    bf.events.clearRetainingCapacity();
    try bf.click(w.childId(browser.ctx_menu_id, 0));
    try eq(@as(usize, 2), bf.events.items.len);
    try eq(Tag.browser_context_menu, bf.events.items[0].tag);
    try strings("dismiss", bf.events.items[0].text());
    try eq(@as(u64, 7), bf.events.items[0].id);
    try eq(Tag.browser_back, bf.events.items[1].tag);

    // The engine closed the menu (no state): the GUI closes it without a reply.
    tab.context_menu = .{ .id = 8, .x = 30, .y = 30 };
    try bf.t.frame();
    try bf.t.advance(200);
    bf.events.clearRetainingCapacity();
    tab.context_menu = null;
    try bf.t.frame();
    try bf.t.advance(200);
    try eq(@as(usize, 0), countTag(bf, .browser_context_menu));
}

test "page menu rows follow the Go groups and edit flags" {
    var buf: [16]browser.MenuRow = undefined;
    const link = browser.pageMenuRows(&buf, .en, .{ .id = 1, .link = "https://x.example/a", .image = "data:image/png;base64,AA" }, .{}, true);
    try eq(@as(usize, 4), link.len);
    try strings("Open link in new tab", link[0].label);
    try strings("Inspect element", link[3].label);
    try expect(link[3].separator_before);
    const edit = browser.pageMenuRows(&buf, .en, .{ .id = 2, .edit = true, .text = "sel", .edit_flags = (1 << 3) | (1 << 2) }, .{}, true);
    try eq(@as(usize, 7), edit.len);
    try expect(!edit[0].enabled and edit[2].enabled and edit[3].enabled and !edit[4].enabled);
    const page = browser.pageMenuRows(&buf, .en, .{ .id = 3 }, .{ .can_go_forward = true }, false);
    try eq(@as(usize, 6), page.len);
    try expect(!page[0].enabled and page[1].enabled and !page[3].enabled);
    try expect(browser.isWebDestination("HTTPS://ok.example"));
    try expect(!browser.isWebDestination("https://user@host.example/"));
    try expect(!browser.isWebDestination("javascript:alert(1)"));
}

test "browser file chooser bar answers once: Choose asks the host, Cancel cancels" {
    const bf = try Fixture.init(.browser);
    defer bf.deinit();
    const bs = &bf.state.browser;
    bs.engine.status = "ready";
    var tab: shm.BrowserTabRecord = .{
        .snapshot = .{ .tab_id = 4, .url = "https://up.example/", .title = "Upload" },
        .file_picker = .{ .id = 9, .mode = "multiple", .name = "" },
    };
    bs.tabs = (&tab)[0..1];
    bs.active_tab = 4;
    try bf.t.frame();
    try bf.click(browser.file_pick_choose_id);
    const chosen = try bf.last(.browser_file_picker);
    try eq(@as(u64, 9), chosen.id);
    try eq(@as(i64, 1), chosen.number);
    // The answered chooser hides until the daemon clears it.
    try bf.t.frame();
    try std.testing.expectError(error.MissingRegion, bf.region(browser.file_pick_choose_id));
    // A new chooser shows again; Cancel sends no choice.
    tab.file_picker = .{ .id = 10, .mode = "folder" };
    try bf.t.frame();
    try bf.click(browser.file_pick_cancel_id);
    const cancelled = try bf.last(.browser_file_picker);
    try eq(@as(u64, 10), cancelled.id);
    try eq(@as(i64, 0), cancelled.number);
}

test "browser site popover loads site data, shows saved permissions and resets them" {
    const bf = try Fixture.init(.browser);
    defer bf.deinit();
    const bs = &bf.state.browser;
    bs.engine.status = "ready";
    bs.engine.cef = true;
    var tab: shm.BrowserTabRecord = .{ .snapshot = .{ .tab_id = 3, .url = "https://site.example/", .title = "Site" } };
    bs.tabs = (&tab)[0..1];
    bs.active_tab = 3;
    try bf.t.frame();
    try bf.click(browser.site_info_id);
    const load = try bf.last(.browser_site_data);
    try eq(@as(u64, 3), load.id);
    try eq(@as(i64, 0), load.number);
    try expect(bs.site_data_loading);
    // The reply arrives: one saved permission choice enables Reset.
    var perms: std.json.ArrayHashMap(bool) = .{};
    defer perms.map.deinit(a);
    try perms.map.put(a, "camera", false);
    bs.site_data = .{ .cookie_count = 2, .permissions = perms };
    bs.site_data_tab = 3;
    bs.site_data_loading = false;
    try bf.t.frame();
    try bf.t.advance(300);
    try bf.click(browser.reset_site_permissions_id);
    const reset = try bf.last(.browser_site_data);
    try eq(@as(i64, 1), reset.number);
    const note = try browser.sitePermissionNote(a, .en, bs.site_data);
    defer a.free(note);
    try strings("Site permission: camera · Permission blocked", note);
    try strings("No saved permission choices for this site.", try browser.sitePermissionNote(a, .en, .{ .cookie_count = 0 }));
}

test "Ctrl+Shift+T and the More menu reopen the last closed tab (Go reopenBrowserTab)" {
    const bf = try Fixture.init(.browser);
    defer bf.deinit();
    const bs = &bf.state.browser;
    bs.engine.status = "ready";
    var tab: shm.BrowserTabRecord = .{ .snapshot = .{ .tab_id = 5, .url = "https://a.example/", .title = "A" } };
    bs.tabs = (&tab)[0..1];
    bs.active_tab = 5;
    try bf.t.frame();
    try bf.click(browser.address_id);
    try bf.t.keyDown(@enumFromInt('T'), .{ .ctrl = true, .shift = true });
    try bf.t.frame();
    const key = try bf.last(.browser_command);
    try strings("reopen_tab", key.text());
    bf.events.clearRetainingCapacity();
    try bf.t.keyDown(@enumFromInt('T'), .{ .ctrl = true });
    try bf.t.frame();
    _ = try bf.last(.browser_new_tab);
    try bf.click(browser.more_menu_id);
    try bf.t.advance(300);
    try bf.click(w.childId(browser.more_popover_id, 8));
    try strings("reopen_tab", (try bf.last(.browser_command)).text());
}

test "markdown preview clamped at bottom never overscrolls or flickers on extra downward scroll" {
    const f = try Fixture.init(.files);
    defer f.deinit();
    const s = &f.state.files;
    var doc_buf: std.ArrayList(u8) = .empty;
    defer doc_buf.deinit(a);
    for (0..40) |i| {
        try doc_buf.print(a, "## Section {d}\n\nParagraph {d} with enough body text to exceed the viewport height.\n\n", .{ i, i });
    }
    try s.loadDocument(.{ .Path = "design.md", .Digest = "d1", .Text = doc_buf.items });
    try expect(s.markdown_preview);
    try f.t.frame();
    try expect(s.md_content_h > 600);

    // Scroll far past the bottom and settle at exact max_scroll.
    try f.t.ctx.feed(.{ .scroll = .{ .at = .{ .x = 260, .y = 260 }, .dy = 100_000, .source = .trackpad } });
    try f.t.frame();
    try f.t.frame();
    const max_at_bottom = s.md_scroll;
    try expect(max_at_bottom > 0);
    const settled_bgra = try f.t.readbackBGRA(a);
    defer a.free(settled_bgra);

    // Continue scrolling further down past the bottom: scroll stays locked and frame pixels stay bit-identical (zero flicker).
    try f.t.ctx.feed(.{ .scroll = .{ .at = .{ .x = 260, .y = 260 }, .dy = 120, .source = .trackpad } });
    try f.t.frame();
    try eq(max_at_bottom, s.md_scroll);
    const after_bgra = try f.t.readbackBGRA(a);
    defer a.free(after_bgra);
    try expect(std.mem.eql(u8, settled_bgra, after_bgra));
}

test "workspace file editor sanitizes invalid UTF-8 files and clipboard pastes without crashing" {
    const f = try Fixture.init(.files);
    defer f.deinit();
    const s = &f.state.files;
    try s.loadDocument(.{
        .Path = "legacy.txt",
        .Digest = "d2",
        .Text = "line1\xff\xfe中文\r\nline2\xf0\x9f!",
    });
    try expect(!s.markdown_preview);
    try expect(std.unicode.utf8ValidateSlice(s.editor.text()));
    try expect(std.mem.indexOf(u8, s.editor.text(), "line1\u{FFFD}\u{FFFD}中文\nline2\u{FFFD}\u{FFFD}!") != null);
    try f.t.frame();

    // Focus editor and paste invalid UTF-8 from clipboard: must succeed cleanly and keep cursor/editing usable.
    try f.t.clipboard.appendSlice(a, "clip\xc0\xaf\x80ok");
    _ = f.t.ctx.layout.setFocus(ws.files_diff.ids.editor);
    s.editor.moveDocEnd(false);
    try f.t.keyDown(.v, .{ .ctrl = true });
    try f.t.frame();
    try expect(std.unicode.utf8ValidateSlice(s.editor.text()));
    try expect(std.mem.endsWith(u8, s.editor.text(), "clip\u{FFFD}\u{FFFD}\u{FFFD}ok"));
    try f.t.keyDown(.backspace, .{});
    try f.t.frame();
    try expect(std.mem.endsWith(u8, s.editor.text(), "clip\u{FFFD}\u{FFFD}\u{FFFD}o"));
}

test "Issue #21: focused browser page reports IME target, forwards CJK preedit/commit, and suppresses raw keys while composing" {
    const f = try Fixture.init(.browser);
    defer f.deinit();
    const s = &f.state.browser;
    const t = f.t;
    const tabs = [_]@import("rich").browser_shm.BrowserTabRecord{
        .{ .snapshot = .{ .tab_id = 77, .title = "Search", .url = "https://example.com" } },
    };
    s.tabs = &tabs;
    s.active_tab = 77;
    try t.frame();

    // Clicking inside the browser page focuses page_id and exposes an IME target anchored at the click point.
    const v = s.viewport;
    try t.click(v.x + 42, v.y + 38);
    try t.frame();
    try eq(browser.page_id, t.ctx.layout.focused.?);
    const ime = t.ctx.ime_target orelse return error.MissingImeTarget;
    try eq(browser.page_id, ime.id);
    try expect(ime.multiline);
    try expect(ime.caret.x >= @as(i32, @intFromFloat(v.x + 40)) and ime.caret.y >= @as(i32, @intFromFloat(v.y + 36)));

    // IME preedit marks browser as composing and forwards preedit text; raw keydowns are suppressed during composition.
    try t.ctx.platformEvent(.{ .ime_composition = .{ .text = "nihao", .caret = 5 } });
    try t.frame();
    try expect(s.composing);
    try strings("nihao", (try f.last(.browser_key)).text());
    const raw_key = ui.platform.Key{ .code = 13, .scan = 28, .extended = false, .repeated = false, .shift = false, .ctrl = false, .alt = false };
    try expect(!f.state.forwardNative(t.ctx, .{ .key_down = raw_key }));

    // IME commit delivers Chinese text cleanly and exits composing so normal keys resume.
    try t.ctx.platformEvent(.{ .ime_commit = "你好世界" });
    try t.frame();
    try expect(!s.composing);
    try strings("你好世界", (try f.last(.browser_key)).text());
    try expect(f.state.forwardNative(t.ctx, .{ .key_down = raw_key }));
}

test "terminal keeps the input method on after a split collapses to the root pane" {
    const tf = try Fixture.init(.terminal);
    defer tf.deinit();
    const ts = &tf.state.terminal;
    ts.open(testGhosttyLib()) catch |err| {
        if (builtin.os.tag == .windows or err != error.LibraryNotFound) return err;
        return error.SkipZigTest;
    };
    try ts.feed("one");
    ts.root_pane = 1;
    // Pane 2 is active, so paintSplit marks the root pane as not focused.
    const split = try std.json.parseFromSlice(std.json.Value, a, "{\"layout\":{\"split\":1,\"ratio\":0.5,\"a\":{\"pane\":1},\"b\":{\"pane\":2}},\"active\":2,\"layout_rev\":1,\"panes\":[{\"id\":1},{\"id\":2}]}", .{});
    defer split.deinit();
    try eq(term.LayoutResult.applied, try ts.setLayout(split.value));
    _ = try ts.ensurePaneView(2);
    try tf.t.frame();
    try expect(!ts.pane_focused);
    // Pane 2 closes. One pane is left and it is the focused pane.
    const single = try std.json.parseFromSlice(std.json.Value, a, "{\"layout\":{\"pane\":1},\"active\":1,\"layout_rev\":2,\"panes\":[{\"id\":1}]}", .{});
    defer single.deinit();
    try eq(term.LayoutResult.applied, try ts.setLayout(single.value));
    try expect(tf.t.ctx.layout.setFocus(term.viewport_id));
    try tf.t.frame();
    try expect(ts.pane_focused);
    try eq(term.viewport_id, (tf.t.ctx.ime_target orelse return error.TestExpectedImeTarget).id);
}
