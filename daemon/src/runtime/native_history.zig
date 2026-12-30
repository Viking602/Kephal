//! Native child history uses the parent bound to a Kephal run. Runtime
//! adapters prove ownership in their own format before consulting a revision.
const std = @import("std");
const wire = @import("shared").protocol;
const Parent = @import("../store/db.zig").Store.NativeParent;
const A = std.mem.Allocator;
const Str = []const u8;

pub const Context = struct {
    io: std.Io,
    data_dir: Str,
    settings_json: Str = "",
};

pub fn read(a: A, ctx: Context, parent: Parent, params: wire.HistoryParams) !wire.History {
    const id = parent.provider_id;
    if (!validPair(id, params.ThreadID)) return .{};
    if (std.mem.eql(u8, parent.runtime, "codex"))
        return @import("codex_history.zig").history(a, ctx.io, ctx.data_dir, id, params);
    if (params.NativeParentRunID == null) return .{};
    if (std.mem.eql(u8, parent.runtime, "agy"))
        return @import("agy_history.zig").history(a, ctx.io, ctx.data_dir, id, params);
    if (std.mem.eql(u8, parent.runtime, "claude"))
        return @import("claude_history.zig").history(a, ctx.io, ctx.settings_json, id, parent.cwd, params);
    if (std.mem.eql(u8, parent.runtime, "opencode"))
        return @import("opencode_history.zig").history(a, ctx.io, ctx.data_dir, id, params);
    return .{};
}

pub fn validPair(parent: Str, child: Str) bool {
    if (std.mem.eql(u8, parent, child)) return false;
    for ([_]Str{ parent, child }) |id| {
        if (id.len == 0 or id.len > 128) return false;
        for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    }
    return true;
}

pub const bounded = @import("child_steps.zig").bounded;
pub const max_bytes = 8 * 1024 * 1024;
const max_rows = 240;

/// Internal adapter interface. Keep the verified handle or SQLite read
/// transaction alive through projection. A revision describes the latest
/// page only, so it must never suppress an explicit request for older rows.
pub const Verified = struct {
    params: wire.HistoryParams,
    revision: u64,

    pub fn cached(self: Verified) ?wire.History {
        const known = self.params.NativeKnownBytes orelse self.params.CodexKnownBytes orelse return null;
        if (self.params.Before > 0 or known != self.revision) return null;
        return .{ .NativeBytes = known, .CodexBytes = known };
    }

    pub fn limit(self: Verified) usize {
        return if (self.params.Limit > 0) @intCast(@min(max_rows, self.params.Limit)) else max_rows;
    }

    pub fn page(self: Verified, a: A, rows: []wire.Entry, truncated: bool) !wire.History {
        var end = rows.len;
        if (self.params.Before > 0) {
            while (end > 0 and rows[end - 1].Seq >= self.params.Before) end -= 1;
        }
        const start = end -| self.limit();
        // Synthetic IDs must survive a shifted read window. Only allocate
        // them for visible rows and preserve provider-supplied call IDs.
        for (rows[start..end]) |*row| {
            if (row.ID.len == 0) row.ID = try std.fmt.allocPrint(a, "{s}-{d}", .{ row.Runtime, row.Seq });
        }
        return .{
            .Entries = rows[start..end],
            .HasOlder = start > 0 or (truncated and end > 0),
            .NativeBytes = self.revision,
            .CodexBytes = self.revision,
        };
    }

    /// Include the byte preceding the window to distinguish a partial
    /// first record from a complete one starting exactly at the cutoff.
    pub fn jsonl(self: Verified, a: A, io: std.Io, file: std.Io.File, from: u64, agent_path: Str, comptime project: anytype) !wire.History {
        if (self.cached()) |hit| return hit;
        const size = self.revision;
        if (from >= size or size > std.math.maxInt(i64)) return .{};
        var start = @max(from, size -| max_bytes);
        if (self.params.Before > 0) {
            // Keep room for earlier records and later tool results around the cursor.
            const cursor: u64 = @intCast(self.params.Before - 1);
            start = @max(from, @min(start, cursor -| (max_bytes / 2)));
        }
        const begin = if (start > from) start - 1 else start;
        const end = @min(size, start + max_bytes);
        const bytes = try a.alloc(u8, @intCast(end - begin));
        if (try file.readPositionalAll(io, bytes, begin) != bytes.len) return .{};
        const skip = if (begin == start) 0 else if (std.mem.indexOfScalar(u8, bytes, '\n')) |nl| nl + 1 else bytes.len;
        const stop = if (end == size) bytes.len else if (std.mem.lastIndexOfScalar(u8, bytes, '\n')) |nl| nl + 1 else 0;
        const window = Window{ .body = bytes[@min(skip, stop)..stop], .offset = begin + skip, .agent_path = agent_path };
        const rows = try project(a, window, self.params.ThreadID);
        var result = try self.page(a, rows, start > from);
        if (result.Entries.?.len == 0 and start > from) {
            // A window of checkpoints, ignored events or a very long record
            // has no row cursor. Continue from the first complete line when
            // possible, always advancing by at least a quarter window.
            const next = if (skip <= max_bytes / 4) window.offset else start;
            result.Before = @intCast(next + 1);
            result.HasOlder = true;
        }
        return result;
    }
};

pub const Window = struct {
    body: Str,
    offset: u64,
    agent_path: Str,

    /// A record's byte position stays fixed when the tail window moves.
    /// A JSONL record always occupies more bytes than the rows it produces.
    pub fn number(self: Window, line: Str, entries: []wire.Entry) void {
        const start = self.offset + (@intFromPtr(line.ptr) - @intFromPtr(self.body.ptr));
        for (entries, 1..) |*e, index| e.Seq = @intCast(start + index);
    }
};
