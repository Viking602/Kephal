//! Copy the timeline of one thread into a new branch thread (GitHub issue 17).
//! The copy reads every storage tier through `queryThreadTimelinePageAlloc`
//! (hot rows, warm chunks and the cold archive) and writes hot rows for the branch.
const std = @import("std");
const Store = @import("db.zig").Store;
const Allocator = std.mem.Allocator;

/// Where the branch ends relative to the selected entry.
pub const Cut = enum {
    /// Keep the selected entry and every entry before it ("Branch from here").
    through,
    /// Keep only the entries before the selected user message ("Edit and resend").
    before,
};

pub const Copied = struct {
    /// Number of entries written for the branch.
    entries: usize,
    /// Seq of the selected entry in the parent thread.
    fork_seq: i64,
};

const page_limit: i64 = 1000;

/// Copy the entries of `src` up to the entry `entry_id` into `dst`.
/// Each copy gets a new ID and RunID that start with `dst`, so no copy shares a row
/// or a run with the parent. A step that was still running in the parent is marked
/// "interrupted" in the branch. The parent rows are not changed.
/// error.NotFound: `entry_id` is not in `src`.
/// error.InvalidParams: `cut` is `.before` and the entry is not a user message.
pub fn copyTimeline(store: *Store, a: Allocator, src: []const u8, dst: []const u8, entry_id: []const u8, cut: Cut) !Copied {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var entries: std.ArrayList(std.json.Value) = .empty;
    var before: i64 = 0;
    while (true) {
        const page = try store.queryThreadTimelinePageAlloc(src, 0, before, page_limit);
        defer a.free(page.entries_json);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, page.entries_json, .{ .allocate = .alloc_always });
        if (parsed != .array or parsed.array.items.len == 0) break;
        const items = parsed.array.items;
        try entries.insertSlice(arena, 0, items);
        const oldest = seqOf(items[0]);
        if (!page.has_older or oldest <= 1 or (before != 0 and oldest >= before)) break;
        before = oldest;
    }

    var fork_seq: ?i64 = null;
    for (entries.items) |e| {
        if (!std.mem.eql(u8, str(e, "ID"), entry_id)) continue;
        if (cut == .before and !std.mem.eql(u8, str(e, "Kind"), "input")) return error.InvalidParams;
        fork_seq = seqOf(e);
        break;
    }
    const at = fork_seq orelse return error.NotFound;

    var n: usize = 0;
    for (entries.items) |e| {
        const seq = seqOf(e);
        if (seq > at or (cut == .before and seq == at)) continue;
        if (e != .object) continue;
        var obj = e.object;
        const new_id = try std.fmt.allocPrint(arena, "{s}.{s}", .{ dst, str(e, "ID") });
        const old_run = str(e, "RunID");
        const new_run = if (old_run.len > 0) try std.fmt.allocPrint(arena, "{s}.{s}", .{ dst, old_run }) else "";
        try obj.put(arena, "ID", .{ .string = new_id });
        try obj.put(arena, "ThreadID", .{ .string = dst });
        if (new_run.len > 0) try obj.put(arena, "RunID", .{ .string = new_run });
        const status = str(e, "Status");
        if (std.mem.eql(u8, status, "running") or std.mem.eql(u8, status, "pending")) {
            try obj.put(arena, "Status", .{ .string = "interrupted" });
        }
        const json = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = obj }, .{});
        defer a.free(json);
        try store.upsertTimelineEntry(new_id, dst, new_run, seq, json);
        n += 1;
    }
    return .{ .entries = n, .fork_seq = at };
}

fn str(v: std.json.Value, key: []const u8) []const u8 {
    if (v != .object) return "";
    const x = v.object.get(key) orelse return "";
    return if (x == .string) x.string else "";
}

fn seqOf(v: std.json.Value) i64 {
    if (v != .object) return 0;
    const x = v.object.get("Seq") orelse return 0;
    return switch (x) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}
