//! Conversation navigator marker sources (Go chat_navigator_test.go parity).
const std = @import("std");
const b = @import("mod.zig");
const Tester = b.ui.tester.Tester;
const a = std.testing.allocator;
const expect = std.testing.expect;
const eq = std.testing.expectEqual;
const strings = std.testing.expectEqualStrings;
const Marker = b.chat_navigator.Marker;

/// Marker titles live in frame memory, so the fixture copies each marker while the frame paints.
const Fixture = struct {
    state: b.WorkbenchState,
    store: b.Store,
    t: *Tester,
    seen: std.heap.ArenaAllocator,
    copied: std.ArrayList(Marker) = .empty,

    fn init() !Fixture {
        const t = try Tester.init(a, 1440, 900, true);
        errdefer t.deinit();
        var store = try b.Store.init(a, "gui:navigator");
        errdefer store.deinit();
        try store.select("p1", "t1");
        return .{ .state = try b.WorkbenchState.init(a), .store = store, .t = t, .seen = .init(a) };
    }
    fn deinit(f: *Fixture) void {
        if (f.t.ctx.renderer) |r| f.state.deinitImages(r);
        f.state.deinit();
        f.store.deinit();
        f.t.deinit();
        f.seen.deinit();
    }
    fn applyData(f: *Fixture, snap: b.p.Snapshot) !void {
        const json = try std.json.Stringify.valueAlloc(a, snap, .{});
        defer a.free(json);
        try f.store.applySnapshot(try b.p.parse(b.p.Snapshot, a, json), "t1");
    }
    fn draw(c: *b.C, r: b.R) !void {
        const f: *Fixture = @ptrCast(@alignCast(c.user_data.?));
        _ = b.paint(c, &f.state, &f.store, r);
        if (f.state.last_error) |err| return err;
        _ = f.seen.reset(.retain_capacity);
        f.copied = .empty;
        const arena = f.seen.allocator();
        for (f.state.timeline.navigator.markers.items) |m| {
            var copy = m;
            copy.title = try arena.dupe(u8, m.title);
            copy.preview = try arena.dupe(u8, m.preview);
            try f.copied.append(arena, copy);
        }
    }
    fn start(f: *Fixture) !void {
        f.t.setView(draw, f);
        try f.t.frame();
        try f.t.frame();
    }
    fn markers(f: *Fixture) []const Marker {
        return f.copied.items;
    }
    fn count(f: *Fixture, kind: b.chat_navigator.MarkerKind) usize {
        var n: usize = 0;
        for (f.markers()) |m| n += @intFromBool(m.kind == kind);
        return n;
    }
    fn find(f: *Fixture, title: []const u8) ?Marker {
        for (f.markers()) |m| if (std.mem.eql(u8, m.title, title)) return m;
        return null;
    }
};

const ask_json =
    \\{"questions":[{"header":"Deploy","question":"Ship to prod now?","options":[{"label":"Yes"},{"label":"Later"},{"label":"Never"},{"label":"Ask again"}]}]}
;
const approval_json =
    \\{"questions":[{"question":"Which region?"},{"question":"Which tier?"},{"question":"Which zone?"},{"question":"Which rack?"}]}
;

// Go: TestExtractChatNavMarkersCoversKeyMessageTypes. Async questions, failed hooks, interrupts,
// exhausted rate limits and live approvals each get a rail marker, also when the event is folded
// inside a collapsed turn receipt.
test "navigator marks agent questions, failed hooks, interrupts and rate limits inside collapsed turns" {
    var f = try Fixture.init();
    defer f.deinit();
    const projs = [_]b.p.Project{.{ .ID = "p1", .Name = "Kephal" }};
    const ths = [_]b.p.Thread{.{ .ID = "t1", .ProjectID = "p1", .Title = "Chat", .Runtime = "codex" }};
    const timeline = [_]b.p.Entry{
        .{ .ID = "in-1", .Seq = 1, .RunID = "r1", .Kind = "input", .Text = "Fix the build" },
        .{ .ID = "hook-1", .Seq = 2, .RunID = "r1", .Kind = "hook", .Title = "PreToolUse", .Status = "blocked", .ExitCode = 2, .OutputTail = "policy denied rm -rf" },
        .{ .ID = "rl-1", .Seq = 3, .RunID = "r1", .Kind = "event", .Title = "ratelimit", .Text = "{\"usedPercent\":100,\"message\":\"5h limit reached\"}" },
        .{ .ID = "rl-2", .Seq = 4, .RunID = "r1", .Kind = "event", .Title = "ratelimit", .Text = "{\"usedPercent\":40,\"message\":\"Plenty left\"}" },
        .{ .ID = "hook-2", .Seq = 5, .RunID = "r1", .Kind = "hook", .Title = "PostToolUse", .Status = "passed", .ExitCode = 0 },
        .{ .ID = "as-1", .Seq = 6, .RunID = "r1", .Kind = "assistant", .Title = "Codex", .Text = "Build fixed." },
        .{ .ID = "res-1", .Seq = 7, .RunID = "r1", .Kind = "result", .Status = "completed", .Text = "done" },
        .{ .ID = "in-2", .Seq = 8, .RunID = "r2", .Kind = "input", .Text = "Deploy it" },
        .{ .ID = "int-2", .Seq = 9, .RunID = "r2", .Kind = "event", .Title = "interrupt", .Text = "{\"message\":\"Stopped by user\"}" },
        .{ .ID = "ask-1", .Seq = 10, .RunID = "r2", .Kind = "event", .Title = "async_user_input", .Status = "completed", .Text = ask_json },
        .{ .ID = "ask-1", .Seq = 11, .RunID = "r2", .Kind = "event", .Title = "async_user_input", .Status = "completed", .Text = ask_json },
        .{ .ID = "as-2", .Seq = 12, .RunID = "r2", .Kind = "assistant", .Title = "Codex", .Text = "Waiting for your answer." },
    };
    const approvals = [_]b.p.Approval{.{ .ID = "ap-1", .ThreadID = "t1", .Method = "item/tool/requestUserInput", .Summary = approval_json, .State = "pending" }};
    try f.applyData(.{ .Projects = &projs, .Threads = &ths, .Timeline = &timeline, .Approvals = &approvals });
    try f.start();

    try eq(@as(usize, 2), f.count(.user));
    try eq(@as(usize, 2), f.count(.error_item));
    try eq(@as(usize, 1), f.count(.interrupted));
    try eq(@as(usize, 2), f.count(.approval));

    const user1 = f.find("Fix the build") orelse return error.MissingUserMarker;
    const hook = f.find("PreToolUse") orelse return error.MissingHookMarker;
    try eq(b.chat_navigator.MarkerKind.error_item, hook.kind);
    try strings("policy denied rm -rf", hook.preview);
    const limit = f.find("5h limit reached") orelse return error.MissingRateLimitMarker;
    try eq(b.chat_navigator.MarkerKind.error_item, limit.kind);
    try expect(f.find("Plenty left") == null);
    try expect(f.find("PostToolUse") == null);
    // Both events are folded into the collapsed receipt row of turn 1, which follows its prompt.
    try eq(user1.list_index + 1, hook.list_index);
    try eq(hook.list_index, limit.list_index);

    const stop = f.find("Stopped by user") orelse return error.MissingInterruptMarker;
    try eq(b.chat_navigator.MarkerKind.interrupted, stop.kind);
    const ask = f.find("Ship to prod now?") orelse return error.MissingAskMarker;
    try eq(b.chat_navigator.MarkerKind.approval, ask.kind);
    try strings("Yes · Later · Never", ask.preview);
    try expect(ask.pending);
    try eq(stop.list_index, ask.list_index);

    const live = f.markers()[f.markers().len - 1];
    try strings("Which region?", live.title);
    try strings("Which tier?\nWhich zone?", live.preview);
    try expect(live.pending);

    // Markers stay chronological so the rail ticks follow the conversation order.
    for (f.markers()[1..], 1..) |m, i| try expect(m.list_index >= f.markers()[i - 1].list_index);
}

// An answered question is no longer pending: a later user prompt settles it.
test "navigator question marker stops pending after the next user prompt" {
    var f = try Fixture.init();
    defer f.deinit();
    const projs = [_]b.p.Project{.{ .ID = "p1", .Name = "Kephal" }};
    const ths = [_]b.p.Thread{.{ .ID = "t1", .ProjectID = "p1", .Title = "Chat", .Runtime = "codex" }};
    const timeline = [_]b.p.Entry{
        .{ .ID = "in-1", .Seq = 1, .RunID = "r1", .Kind = "input", .Text = "Deploy it" },
        .{ .ID = "ask-1", .Seq = 2, .RunID = "r1", .Kind = "event", .Title = "async_user_input", .Text = ask_json },
        .{ .ID = "as-1", .Seq = 3, .RunID = "r1", .Kind = "assistant", .Title = "Codex", .Text = "Asked." },
        .{ .ID = "in-2", .Seq = 4, .RunID = "r2", .Kind = "input", .Text = "Yes, ship it" },
        .{ .ID = "err-2", .Seq = 5, .RunID = "r2", .Kind = "diagnostic", .Title = "error", .Text = "{\"message\":\"sandbox crashed\"}" },
    };
    try f.applyData(.{ .Projects = &projs, .Threads = &ths, .Timeline = &timeline });
    try f.start();

    const ask = f.find("Ship to prod now?") orelse return error.MissingAskMarker;
    try expect(!ask.pending);
    const err = f.find("sandbox crashed") orelse return error.MissingRuntimeErrorMarker;
    try eq(b.chat_navigator.MarkerKind.error_item, err.kind);
}

const Item = struct { rect: [4]f32, color: [4]f32, glyph: bool };

fn sceneItems(f: *Fixture) ![]Item {
    const items = f.t.ctx.scene.items.items;
    const out = try a.alloc(Item, items.len);
    for (items, out) |it, *o| o.* = .{ .rect = it.i.rect, .color = it.i.color, .glyph = !std.meta.eql(it.i.uv, @as(@TypeOf(it.i.uv), @splat(0))) };
    return out;
}

fn has(list: []const Item, x: Item) bool {
    for (list) |y| if (std.meta.eql(x.rect, y.rect) and std.meta.eql(x.color, y.color)) return true;
    return false;
}

fn inside(inner: [4]f32, outer: [4]f32) bool {
    return inner[0] >= outer[0] - 0.5 and inner[1] >= outer[1] - 0.5 and
        inner[0] + inner[2] <= outer[0] + outer[2] + 0.5 and inner[1] + inner[3] <= outer[1] + outer[3] + 0.5;
}

/// Flashes the marker with the given title and returns the scene items the flash added.
fn flashExtras(f: *Fixture, title: []const u8, before: []const Item) ![]Item {
    const m = f.find(title) orelse return error.MissingMarker;
    f.state.timeline.navigator.triggerFlash(m.segment_key, f.t.ctx.workbench_time);
    try f.t.frame();
    const after = try sceneItems(f);
    defer a.free(after);
    var extras: std.ArrayList(Item) = .empty;
    for (after) |x| if (!has(before, x)) try extras.append(a, x);
    // Text glyphs keep their exact position: the highlight causes zero layout shift.
    for (before) |x| if (x.glyph) try expect(has(after, x));
    return extras.toOwnedSlice(a);
}

// Go: TestChatNavigatorArrivalHighlightZeroLayoutShift.
test "navigator arrival highlight stays inside the user bubble and moves no text" {
    var f = try Fixture.init();
    defer f.deinit();
    const projs = [_]b.p.Project{.{ .ID = "p1", .Name = "Kephal" }};
    const ths = [_]b.p.Thread{.{ .ID = "t1", .ProjectID = "p1", .Title = "Chat", .Runtime = "codex" }};
    const timeline = [_]b.p.Entry{
        .{ .ID = "in-1", .Seq = 1, .RunID = "r1", .Kind = "input", .Text = "Key question about the build" },
        .{ .ID = "as-1", .Seq = 2, .RunID = "r1", .Kind = "assistant", .Title = "Codex", .Text = "Answer." },
        .{ .ID = "res-1", .Seq = 3, .RunID = "r1", .Kind = "result", .Status = "failed", .Text = "build failed: exit status 2" },
    };
    try f.applyData(.{ .Projects = &projs, .Threads = &ths, .Timeline = &timeline });
    try f.start();
    try f.t.frame();
    const before = try sceneItems(&f);
    defer a.free(before);

    const extras = try flashExtras(&f, "Key question about the build", before);
    defer a.free(extras);
    try expect(extras.len >= 2);
    // One painted item of the frame without the flash is the bubble. Every highlight item
    // lies inside it, and the bubble is narrower than the chat column.
    var bubble: ?[4]f32 = null;
    for (before) |x| {
        if (x.glyph or x.rect[2] >= @as(f32, @floatFromInt(f.t.width)) * 0.6) continue;
        var all = true;
        for (extras) |e| all = all and inside(e.rect, x.rect);
        if (all and (bubble == null or x.rect[2] * x.rect[3] < bubble.?[2] * bubble.?[3])) bubble = x.rect;
    }
    const br = bubble orelse return error.HighlightEscapedBubble;
    var touches_bubble_edge = false;
    for (extras) |e| touches_bubble_edge = touches_bubble_edge or std.meta.eql(e.rect, br);
    try expect(touches_bubble_edge);

    f.state.timeline.navigator.flash_key = null;
    try f.t.frame();
    const settled = try sceneItems(&f);
    defer a.free(settled);
    const err_extras = try flashExtras(&f, "build failed: exit status 2", settled);
    defer a.free(err_extras);
    // The failed result row is full width, so it keeps the row-wide highlight.
    try expect(err_extras.len > 0);
}
