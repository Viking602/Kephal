//! Conversation navigator arrival highlight tests.
const std = @import("std");
const b = @import("mod.zig");
const Tester = b.ui.tester.Tester;
const a = std.testing.allocator;
const expect = std.testing.expect;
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
    fn find(f: *Fixture, title: []const u8) ?Marker {
        for (f.markers()) |m| if (std.mem.eql(u8, m.title, title)) return m;
        return null;
    }
};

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
    return flashKey(f, m.segment_key, before);
}

/// Returns the segment key of the timeline row that starts with the entry of the given ID.
fn entryKey(f: *Fixture, id: []const u8) ?u64 {
    const entries = f.store.timeline;
    for (f.state.timeline.segments.items) |seg| {
        if (seg.start < entries.len and std.mem.eql(u8, entries[seg.start].ID, id)) return seg.key;
    }
    return null;
}

/// Flashes the row with the given segment key and returns the scene items the flash added.
fn flashKey(f: *Fixture, key: u64, before: []const Item) ![]Item {
    f.state.timeline.navigator.triggerFlash(key, f.t.ctx.workbench_time);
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
    // The navigator marks user messages only, so the failed result row has no marker.
    try expect(f.find("build failed: exit status 2") == null);
    // A subagent card jump can still flash the failed result row. That row is full width,
    // so it keeps the row-wide highlight.
    const err_key = entryKey(&f, "res-1") orelse return error.MissingResultRow;
    const err_extras = try flashKey(&f, err_key, settled);
    defer a.free(err_extras);
    try expect(err_extras.len > 0);
}

test "navigator hides the left rail when a paginated tail page has no user markers" {
    var f = try Fixture.init();
    defer f.deinit();
    const projs = [_]b.p.Project{.{ .ID = "p1", .Name = "Kephal" }};
    const ths = [_]b.p.Thread{.{ .ID = "t1", .ProjectID = "p1", .Title = "Long tail", .Runtime = "codex" }};
    var rows: [30]b.p.Entry = undefined;
    for (&rows, 0..) |*e, i| {
        e.* = .{
            .ID = "",
            .Seq = @intCast(i + 100),
            .RunID = "r1",
            .Kind = "assistant",
            .Title = "Codex",
            .Text = "A long paragraph of output in a paginated tail window that exceeds one viewport height so maxScroll is well above 120 DIP.",
        };
    }
    try f.applyData(.{ .Projects = &projs, .Threads = &ths, .Timeline = &rows, .HasOlder = true });
    try f.start();
    try f.t.frame();
    try expect(f.state.timeline.list.maxScroll() > 120);
    try expect(f.markers().len == 0);
    for (f.t.ctx.layout.regions.items) |rg| {
        try expect(rg.id != b.id("chat.nav.rail"));
    }
}
