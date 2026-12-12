//! zwp_text_input_v3 v1. Editor focus and compositor focus arrive independently.
//! Only the last requested editor may be active on the entered surface.
const std = @import("std");
const ui = @import("mod.zig");

pub const State = struct {
    target: ?ui.ImeTarget = null,
    entered: bool = false,
    active: ?ui.ImeTarget = null,
    serial: u32 = 0,
    retired_serial: ?u32 = null,
    defer_updates: bool = false,
    composing: bool = false,
    preedit: std.ArrayList(u8) = .empty,
    commit: std.ArrayList(u8) = .empty,
    caret: usize = 0,
    hide_caret: bool = false,

    pub fn deinit(s: *State) void {
        s.preedit.deinit(std.heap.c_allocator);
        s.commit.deinit(std.heap.c_allocator);
        s.* = .{};
    }

    fn clearPending(s: *State) void {
        s.preedit.clearRetainingCapacity();
        s.commit.clearRetainingCapacity();
        s.caret = 0;
        s.hide_caret = false;
    }

    pub fn deactivate(s: *State) void {
        if (s.active != null) s.retired_serial = s.serial;
        s.clearPending();
        s.composing = false;
        s.defer_updates = false;
        s.active = null;
    }

    pub fn logicalTarget(s: *const State, scale: i32) ?ui.ImeTarget {
        var target = s.target orelse return null;
        if (!s.entered) return null;
        const r = &target.caret;
        r.x = @divFloor(r.x, scale);
        r.y = @divFloor(r.y, scale);
        r.w = @max(1, @divFloor(r.w + scale - 1, scale));
        r.h = @max(1, @divFloor(r.h + scale - 1, scale));
        return target;
    }

    pub fn sameEditor(a: ui.ImeTarget, b: ui.ImeTarget) bool {
        return a.id == b.id and a.password == b.password and a.multiline == b.multiline;
    }

    // libwayland owns the incoming strings only until the listener returns.
    fn replace(buf: *std.ArrayList(u8), text: ?[*:0]const u8) void {
        buf.clearRetainingCapacity();
        const value = std.mem.span(text orelse return);
        if (!std.unicode.utf8ValidateSlice(value)) return;
        buf.appendSlice(std.heap.c_allocator, value) catch return;
    }

    pub fn setPreedit(s: *State, text: ?[*:0]const u8, cursor_begin: i32, cursor_end: i32) void {
        if (s.active == null) return;
        replace(&s.preedit, text);
        s.hide_caret = cursor_begin == -1 and cursor_end == -1;
        const bytes = s.preedit.items;
        s.caret = if (cursor_begin < 0) bytes.len else @min(bytes.len, @as(usize, @intCast(cursor_begin)));
        while (s.caret > 0 and s.caret < bytes.len and bytes[s.caret] & 0xc0 == 0x80) s.caret -= 1;
    }

    pub fn setCommit(s: *State, text: ?[*:0]const u8) void {
        if (s.active != null) replace(&s.commit, text);
    }

    pub fn done(s: *State, serial: u32, ctx: *anyopaque, send: ui.Handler) void {
        if (s.active == null) return;
        defer s.clearPending();
        // A batch already in flight at a field switch belongs to the old
        // editor. Compare wrapping serials only across this focus boundary.
        if (s.retired_serial) |old| {
            if (@as(i32, @bitCast(serial -% old)) <= 0) return;
            s.retired_serial = null;
        }
        // A lagging compositor still delivers valid edits. Only hold off on
        // publishing new cursor state until it knows our latest commit.
        s.defer_updates = serial != s.serial;
        // EditorCore.imeCommit replaces the old composition (or selection)
        // atomically. A new preedit in the same batch starts after that text.
        if (s.commit.items.len != 0) {
            send(ctx, .{ .ime_commit = s.commit.items });
        } else if (s.composing and s.preedit.items.len == 0) {
            send(ctx, .ime_end);
        }
        s.composing = s.preedit.items.len != 0;
        if (s.composing) send(ctx, .{ .ime_composition = .{
            .text = s.preedit.items,
            .caret = s.caret,
            .hide_caret = s.hide_caret,
        } });
    }
};

test "Wayland buffers borrowed strings until done, replaces preedit and commits before the next preedit" {
    const Log = struct {
        events: std.ArrayList(u8) = .empty,
        fn record(ctx: *anyopaque, event: ui.Event) void {
            const log: *@This() = @ptrCast(@alignCast(ctx));
            const a = std.testing.allocator;
            switch (event) {
                .ime_composition => |p| log.events.print(a, "pre({s},{d})", .{ p.text, p.caret }) catch unreachable,
                .ime_commit => |s| log.events.print(a, "put({s})", .{s}) catch unreachable,
                .ime_end => log.events.appendSlice(a, "end") catch unreachable,
                else => unreachable,
            }
        }
    };
    var log: Log = .{};
    defer log.events.deinit(std.testing.allocator);
    var state: State = .{ .active = .{ .id = 42, .caret = .{ .x = 3, .y = 5, .w = 2, .h = 23 } }, .serial = 4 };
    defer state.deinit();

    var borrowed = "n好".*;
    state.setPreedit("n", 1, 1);
    state.setPreedit(&borrowed, 3, 3);
    borrowed[0] = 'x';
    try std.testing.expectEqual(0, log.events.items.len);
    state.done(3, &log, Log.record);
    try std.testing.expectEqualStrings("pre(n好,1)", log.events.items);
    try std.testing.expect(state.composing and state.defer_updates);
    state.setPreedit("世界", 6, 6);
    state.setCommit("你好");
    state.done(4, &log, Log.record);
    try std.testing.expectEqualStrings("pre(n好,1)put(你好)pre(世界,6)", log.events.items);
    try std.testing.expect(state.composing and !state.defer_updates);
    state.setPreedit(null, -1, -1);
    state.setCommit(null);
    state.done(4, &log, Log.record);
    state.done(4, &log, Log.record);
    try std.testing.expectEqualStrings("pre(n好,1)put(你好)pre(世界,6)end", log.events.items);
    try std.testing.expect(!state.composing);
    state.setPreedit("zhong", -1, -1);
    try std.testing.expect(state.hide_caret);
    state.done(4, &log, Log.record);
    try std.testing.expect(!state.hide_caret);
    state.setPreedit("", 0, 0);
    state.setCommit("中");
    state.done(4, &log, Log.record);
    try std.testing.expect(!state.composing);
    try std.testing.expect(std.mem.endsWith(u8, log.events.items, "endpre(zhong,5)put(中)"));
}
