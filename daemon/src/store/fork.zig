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
    /// Snapshot the thread as it is now, even if it has no messages yet.
    latest,
    /// Keep only the entries before the selected user message ("Edit and resend").
    before,
};

pub const Copied = struct {
    /// Number of entries written for the branch.
    entries: usize,
    /// Seq of the selected entry in the parent thread.
    fork_seq: i64,
    entry_id: []const u8,
};

const page_limit: i64 = 1000;

/// Copy entries of `src` up to the selected entry or the latest row into
/// `dst`. The returned entry ID belongs to `result_arena`.
/// Each copy gets a new ID and RunID that start with `dst`, so no copy shares a row
/// or a run with the parent. A step that was still running in the parent is marked
/// "interrupted" in the branch. The parent rows are not changed.
/// error.NotFound: `entry_id` is not in `src`.
/// error.InvalidParams: `cut` is `.before` and the entry is not a user message.
pub fn copyTimeline(store: *Store, result_arena: Allocator, src: []const u8, dst: []const u8, entry_id: []const u8, cut: Cut) !Copied {
    const a = store.allocator;
    var copied: Copied = .{ .entries = 0, .fork_seq = 0, .entry_id = "" };
    var before: i64 = 0;
    // Pages arrive newest first, with ascending sequence numbers inside each page.
    // Copy directly into the transaction so memory stays bounded by a single page.
    while (true) {
        const page = try store.queryThreadTimelinePageAlloc(src, 0, before, page_limit);
        defer a.free(page.entries_json);
        var page_arena = std.heap.ArenaAllocator.init(a);
        defer page_arena.deinit();
        const arena = page_arena.allocator();
        const items = try std.json.parseFromSliceLeaky([]std.json.Value, arena, page.entries_json, .{});
        if (items.len == 0) break;
        const oldest = seqOf(items[0]);
        if (copied.entry_id.len == 0) {
            const selected = if (cut == .latest) items[items.len - 1] else for (items) |e| {
                if (std.mem.eql(u8, str(e, "ID"), entry_id)) break e;
            } else null;
            if (selected) |e| {
                if (cut == .before and !std.mem.eql(u8, str(e, "Kind"), "input")) return error.InvalidParams;
                copied.fork_seq = seqOf(e);
                copied.entry_id = try result_arena.dupe(u8, str(e, "ID"));
                if (copied.entry_id.len == 0) return error.InvalidState;
            }
        }
        if (copied.entry_id.len > 0) {
            for (items) |e| {
                const seq = seqOf(e);
                if (seq > copied.fork_seq or (cut == .before and seq == copied.fork_seq)) continue;
                try copyEntry(store, arena, dst, e, seq);
                copied.entries += 1;
            }
        }
        if (!page.has_older or oldest <= 1 or (before != 0 and oldest >= before)) break;
        before = oldest;
    }
    if (copied.entry_id.len == 0 and cut != .latest) return error.NotFound;
    return copied;
}

fn copyEntry(store: *Store, arena: Allocator, dst: []const u8, e: std.json.Value, seq: i64) !void {
    const a = store.allocator;
    if (e != .object) return error.InvalidState;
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
