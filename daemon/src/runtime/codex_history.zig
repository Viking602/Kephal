//! Read the selected native child's public messages and tool calls from the
//! isolated Codex profile. Never import the fork's inherited parent transcript.
const std = @import("std");
const shared = @import("shared");
const profile = @import("codex_profile.zig");
const wire = shared.protocol;
const A = std.mem.Allocator;
const Str = []const u8;
const field = shared.fields.string;
const max_bytes = 8 * 1024 * 1024;
const max_rows = 240;

fn same(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}

fn validId(id: Str) bool {
    if (id.len != 36) return false;
    for (id, 0..) |ch, i| switch (i) {
        8, 13, 18, 23 => if (ch != '-') return false,
        else => if (!std.ascii.isHex(ch)) return false,
    };
    return true;
}

fn openRollout(a: A, io: std.Io, data_dir: Str, id: Str) !?std.Io.File {
    var home = try profile.openProfileDir(io, data_dir, .home, false);
    defer home.close(io);
    var sessions = try home.openDir(io, "sessions", .{ .iterate = true, .follow_symlinks = false });
    defer sessions.close(io);
    var walker = try sessions.walk(a);
    defer walker.deinit();
    var buf: [43]u8 = undefined;
    const suffix = try std.fmt.bufPrint(&buf, "-{s}.jsonl", .{id});
    while (try walker.next(io)) |e| {
        if (e.kind != .file or !std.mem.startsWith(u8, e.basename, "rollout-") or !std.mem.endsWith(u8, e.basename, suffix)) continue;
        return try e.dir.openFile(io, e.basename, .{ .follow_symlinks = false, .allow_directory = false });
    }
    return null;
}

const Header = struct {
    type: Str,
    payload: struct {
        id: Str,
        parent_thread_id: ?Str = null,
        forked_from_id: ?Str = null,
        subagent_history_start_ordinal: ?usize = null,
        source: struct {
            subagent: struct {
                thread_spawn: struct { parent_thread_id: Str, agent_path: Str = "" },
            },
        },
    },
};

fn visibleText(a: A, v: std.json.Value) !Str {
    if (v == .string) return v.string;
    if (v != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    for (v.array.items) |part| {
        if (part != .object) continue;
        const kind = field(part.object, "type");
        if (!same(kind, "text") and !same(kind, "input_text") and !same(kind, "output_text")) continue;
        const text = field(part.object, "text");
        if (text.len == 0) continue;
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, text);
    }
    return out.items;
}

fn bounded(raw: Str, limit: usize) Str {
    if (raw.len <= limit) return raw;
    var end = limit;
    while (end > 0 and raw[end] & 0xc0 == 0x80) end -= 1;
    return raw[0..end];
}

// Borrow the tail buffer and the request arena. Only parse response items,
// since event_msg repeats the same text and calls in another format.
fn project(a: A, body: Str, agent_path: Str, id: Str, limit: usize, truncated: bool) !wire.History {
    var entries: std.ArrayList(wire.Entry) = .empty;
    var tools: std.StringHashMapUnmanaged(usize) = .empty;
    var lines = std.mem.tokenizeScalar(u8, body, '\n');
    const Record = struct { timestamp: Str = "", type: Str, payload: std.json.Value };
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"response_item\"") == null) continue;
        const row = std.json.parseFromSliceLeaky(Record, a, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue, // In-progress final record.
        };
        if (!same(row.type, "response_item")) continue;
        if (row.payload != .object) continue;
        const p = row.payload.object;
        const kind = field(p, "type");
        const call = field(p, "call_id");
        if (same(kind, "function_call_output") or same(kind, "custom_tool_call_output")) {
            const index = tools.get(call) orelse continue;
            const tool = &entries.items[index];
            const value = try visibleText(a, p.get("output") orelse .null);
            tool.OutputHead = bounded(value, 8192);
            tool.EndedAt = row.timestamp;
            tool.Status = "completed";
            continue;
        }
        var e = wire.Entry{
            .ThreadID = id,
            .Runtime = "codex",
            .ID = field(p, "id"),
            .Seq = @intCast(entries.items.len + 1),
            .StartedAt = row.timestamp,
            .Status = "completed",
        };
        if (same(kind, "message") or same(kind, "agent_message")) {
            const role = field(p, "role");
            if (same(kind, "agent_message")) {
                // Only include messages addressed to this child or authored by it.
                if (agent_path.len == 0) continue;
                if (same(field(p, "recipient"), agent_path)) {
                    e.Kind = "input";
                } else if (same(field(p, "author"), agent_path)) {
                    e.Kind = "assistant";
                } else continue;
            } else if (same(role, "assistant")) {
                e.Kind = "assistant";
                const phase = field(p, "phase");
                if (same(phase, "commentary")) e.Phase = .commentary;
                if (same(phase, "final_answer")) e.Phase = .final_answer;
            } else if (same(role, "user")) {
                e.Kind = "input";
            } else continue;
            e.Text = try visibleText(a, p.get("content") orelse .null);
            if (e.Text.len == 0) continue;
        } else if (same(kind, "function_call") or same(kind, "custom_tool_call")) {
            e.Kind = "tool";
            e.Title = field(p, "name");
            if (e.Title.len == 0) continue;
            if (e.ID.len == 0) e.ID = call;
            e.Text = bounded(field(p, if (same(kind, "function_call")) "arguments" else "input"), 16384);
            if (call.len > 0) try tools.put(a, call, entries.items.len);
        } else continue;
        try entries.append(a, e);
    }
    const start = entries.items.len -| limit;
    return .{ .Entries = entries.items[start..], .HasOlder = truncated or start > 0 };
}

fn read(a: A, io: std.Io, file: std.Io.File, parent: Str, params: wire.HistoryParams) !wire.History {
    const size = try file.length(io);
    var reader = file.reader(io, try a.alloc(u8, 64 * 1024));
    const r = &reader.interface;
    // Base instructions can make session_meta much larger than the I/O buffer.
    // Bound its allocation separately and stream past inherited records below.
    var first = std.Io.Writer.Allocating.init(a);
    defer first.deinit();
    _ = try r.streamDelimiterLimit(&first.writer, '\n', .limited(max_bytes));
    if (r.bufferedLen() == 0) return .{};
    r.toss(1);
    const header = std.json.parseFromSliceLeaky(Header, a, first.written(), shared.protocol.parse_options) catch return .{};
    const meta = header.payload;
    const spawn = meta.source.subagent.thread_spawn;
    if (!same(header.type, "session_meta") or !same(meta.id, params.ThreadID) or
        !same(spawn.parent_thread_id, parent) or !same(meta.parent_thread_id orelse parent, parent)) return .{};
    if (params.CodexKnownBytes == size) return .{ .CodexBytes = size };
    // This ordinal counts JSONL records *after* the outer session_meta.
    // Never guess where a copied parent conversation ends.
    const inherited = meta.subagent_history_start_ordinal orelse if (meta.forked_from_id != null) return .{} else 0;
    for (0..inherited) |_| _ = try r.discardDelimiterInclusive('\n');
    const from = reader.logicalPos();
    const start = @max(from, size -| max_bytes);
    if (start >= size) return .{};
    const bytes = try a.alloc(u8, @intCast(size - start));
    const n = try file.readPositionalAll(io, bytes, start);
    const body = if (start > from) bytes[(std.mem.indexOfScalar(u8, bytes[0..n], '\n') orelse return .{}) + 1 .. n] else bytes[0..n];
    const limit: usize = if (params.Limit > 0) @intCast(@min(max_rows, params.Limit)) else max_rows;
    var page = try project(a, body, spawn.agent_path, meta.id, limit, start > from);
    page.CodexBytes = start + n;
    return page;
}

pub fn history(a: A, io: std.Io, data_dir: Str, parent: Str, params: wire.HistoryParams) !wire.History {
    if (!validId(params.ThreadID) or parent.len == 0 or same(params.ThreadID, parent)) return .{};
    const file = openRollout(a, io, data_dir, params.ThreadID) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return .{},
        else => return err,
    } orelse return .{};
    defer file.close(io);
    return read(a, io, file, parent, params) catch |err| switch (err) {
        error.EndOfStream, error.StreamTooLong => return .{},
        else => return err,
    };
}

test "native Codex child history reads a large header and skips long inherited records" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const padding = try a.alloc(u8, 1024 * 1024 + 1);
    @memset(padding, 'a');
    const id = "01a2a610-1234-7000-8000-000000000001";
    const header = try std.json.Stringify.valueAlloc(a, .{
        .type = "session_meta",
        .payload = .{
            .id = id,
            .base_instructions = @as(Str, padding),
            .forked_from_id = "parent",
            .subagent_history_start_ordinal = 1,
            .source = .{ .subagent = .{ .thread_spawn = .{ .parent_thread_id = "parent" } } },
        },
    }, .{});
    var file = try tmp.dir.createFile(t.io, "child.jsonl", .{ .read = true });
    defer file.close(t.io);
    try file.writeStreamingAll(t.io, header);
    try file.writeStreamingAll(t.io, "\n{\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"user\",\"content\":\"");
    try file.writeStreamingAll(t.io, padding);
    try file.writeStreamingAll(t.io, "\"}}\n");
    try file.writeStreamingAll(t.io,
        \\{"type":"response_item","payload":{"type":"message","role":"assistant","content":"child reply"}}
    );
    const page = try read(a, t.io, file, "parent", .{ .ThreadID = id });
    const entries = page.Entries orelse return error.MissingChildHistory;
    try t.expectEqual(1, entries.len);
    try t.expectEqualStrings("child reply", entries[0].Text);
    try t.expectEqualStrings(id, entries[0].ThreadID);
    try t.expectEqual(try file.length(t.io), page.CodexBytes.?);
}
