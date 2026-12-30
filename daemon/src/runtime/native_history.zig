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

    pub fn jsonl(self: Verified, a: A, io: std.Io, file: std.Io.File, from: u64, agent_path: Str, comptime project: anytype) !wire.History {
        const size = self.revision;
        if (from >= size or size > Cursor.max_offset) return .{};
        if (self.cached()) |hit| return hit;
        const end = Cursor.end(self.params.Before, from, size);
        const window = try Window.load(a, io, file, from, size, end, agent_path) orelse return .{};
        const rows = try project(a, window, self.params.ThreadID);
        var result = try self.page(a, rows, window.offset > from);
        if (result.Entries.?.len == 0 and window.offset > from) {
            // A range of ignored or oversized records has no visible cursor.
            // Keep the partial first line for the next read when possible.
            const next = if (window.offset < end) window.offset else @max(from, end -| max_bytes);
            result.Before = Cursor.row(next, 0, 1);
            result.HasOlder = true;
        }
        return result;
    }
};

/// A record may emit several rows. Before its first row we can stop reading
/// at the start of the record. Before any other row we need its entire tail.
/// Pack the byte boundary and the row ordinal so neither lookup needs a scan.
const Cursor = struct {
    // Each projected row takes more than one byte of JSON. Reserve 23 bits
    // for its position inside the record and 40 for the file offset.
    const stride = 1 << 23;
    const max_offset = std.math.maxInt(i64) / stride;

    fn row(start: u64, len: usize, index: usize) i64 {
        const boundary = if (index == 1) start else start + len;
        return @intCast(boundary * stride + index);
    }

    fn end(before: i64, from: u64, size: u64) u64 {
        if (before <= 0) return size;
        const value: u64 = @intCast(before);
        const boundary = value / stride;
        // Include the terminating newline for an intra-record cursor.
        const stop = if (value % stride > 1) boundary + 1 else boundary;
        return std.math.clamp(stop, from, size);
    }
};

pub const Window = struct {
    body: Str,
    offset: u64,
    agent_path: Str,

    /// Read one page plus a delimiter byte. On older pages, reserve space
    /// after the cursor for later tool results.
    fn load(a: A, io: std.Io, file: std.Io.File, from: u64, size: u64, end: u64, agent_path: Str) !?Window {
        var start = @max(from, @min(size -| max_bytes, end -| (max_bytes / 2)));
        var begin = if (start > from) start - 1 else start;
        var bytes = try a.alloc(u8, @intCast(@min(size, start + max_bytes) - begin));
        if (start == from or end == size) {
            if (try file.readPositionalAll(io, bytes, begin) != bytes.len) return null;
        } else {
            var prefix: usize = @intCast(end - begin);
            if (try file.readPositionalAll(io, bytes[0..prefix], begin) != prefix) return null;
            if (std.mem.indexOfScalar(u8, bytes[0 .. prefix - 1], '\n') == null) {
                // The cursor record is longer than the usual look-back.
                // Extend it in blocks, keeping the rest of the budget for results.
                std.mem.copyBackwards(u8, bytes[bytes.len - prefix ..], bytes[0..prefix]);
                while (prefix < bytes.len and begin > from) {
                    const n: usize = @intCast(@min(64 * 1024, bytes.len - prefix, begin - from));
                    const block = bytes[bytes.len - prefix - n ..][0..n];
                    begin -= n;
                    if (try file.readPositionalAll(io, block, begin) != n) return null;
                    prefix += n;
                    if (std.mem.indexOfScalar(u8, block, '\n') != null) break;
                }
                std.mem.copyForwards(u8, bytes[0..prefix], bytes[bytes.len - prefix ..]);
                start = if (begin == from and prefix <= max_bytes) from else begin + 1;
                if (start == from) bytes = bytes[0..max_bytes];
            }
            if (try file.readPositionalAll(io, bytes[prefix..], end) != bytes.len - prefix) return null;
        }
        const skip = if (begin == start) 0 else if (std.mem.indexOfScalar(u8, bytes, '\n')) |nl| nl + 1 else bytes.len;
        const stop = if (begin + bytes.len == size) bytes.len else if (std.mem.lastIndexOfScalar(u8, bytes, '\n')) |nl| nl + 1 else 0;
        return .{ .body = bytes[@min(skip, stop)..stop], .offset = begin + skip, .agent_path = agent_path };
    }

    /// A record's byte position stays fixed when the tail window moves.
    pub fn number(self: Window, line: Str, entries: []wire.Entry) void {
        const start = self.offset + (@intFromPtr(line.ptr) - @intFromPtr(self.body.ptr));
        for (entries, 1..) |*e, index| e.Seq = Cursor.row(start, line.len, index);
    }
};
