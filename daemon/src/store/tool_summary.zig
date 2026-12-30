//! Display projections are opt-in. Keep the original bytes in the timeline.
//! Only a settled Shell command with an equivalent workbench label can
//! defer its full script. Plans, interactions and edit payloads stay intact.
const std = @import("std");
const shared = @import("shared");
const sqlite = @import("../c_libs.zig").sqlite;
const Allocator = std.mem.Allocator;
pub const threshold = 1 << 10;
const output_threshold = 4 << 10;
const shell = shared.shell_preview.title_prefix;
pub const oversized = shared.karc.window_bytes;

const Field = enum { ID, Seq, Kind, Status, Title, Text, OutputHead, OutputTail, DetailDeferred };
const Range = struct { start: usize, end: usize, field: Field };

fn string(raw: []const u8) []const u8 {
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return "";
    return raw[1 .. raw.len - 1];
}

fn oneOf(value: []const u8, names: []const []const u8) bool {
    for (names) |name| if (std.ascii.eqlIgnoreCase(value, name)) return true;
    return false;
}

// The GUI needs the returned ThreadID before any tool row is expanded.
fn isSubagentResult(title: []const u8) bool {
    const tool = for ([_][]const u8{ "kephal / ", "mcp__kephal__", "mcp_kephal_", "kephal." }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(title, prefix)) break title[prefix.len..];
    } else title;
    return oneOf(tool, &.{ "delegate_task", "subagent_start", "subagent_wait", "subagent_status", "subagent_close", "subagent_cancel", "subagent_followup" });
}

fn isOutput(title: []const u8) bool {
    const end = std.mem.indexOfAny(u8, title, " \t") orelse title.len;
    const name = title[0..end];
    return oneOf(name, &.{
        "shell", "bash",         "powershell",  "terminal",       "command",  "commandExecution",
        "exec",  "exec_command", "run_command", "write_stdin",    "grep",     "glob",
        "read",  "read_file",    "readfile",    "list_directory", "list_dir", "ls",
        "find",  "search",
    }) or (std.ascii.startsWithIgnoreCase(title, "File ") and !std.ascii.eqlIgnoreCase(title, "File changes"));
}

/// Some runtimes put a compact JSON argument object before a newline and
/// then stdout. Preserve the entire header, including its original escaping.
fn header(raw: []const u8) []const u8 {
    const bounded = raw[0..@min(raw.len, 2048)];
    var i: usize = 0;
    while (i + 1 < bounded.len) : (i += 1) {
        if (raw[i] != '\\') continue;
        if (raw[i + 1] == 'n') {
            const first = std.mem.trim(u8, raw[0..i], " \t");
            if (first.len > 1 and ((first[0] == '{' and first[first.len - 1] == '}') or
                (first[0] == '[' and first[first.len - 1] == ']'))) return first;
            break;
        }
        i += 1;
    }
    return "";
}

// A long script can dwarf stdout. Preserve the shell wrapper and its
// complete display command. Check the resulting label with the same parser
// the GUI uses, including quoted pipelines and setup commands.
fn commandLabel(a: Allocator, encoded: []const u8) !?[]const u8 {
    if (encoded.len > oversized) return null;
    const title = try shared.timeline_json.parseLeaky([]const u8, a, encoded, .{});
    if (title.len < threshold) return null;
    const short = try shared.shell_preview.compactTitle(a, title, 512) orelse return null;
    return try std.json.Stringify.valueAlloc(a, short, .{});
}

/// Returning null passes the original record through. Scan complete tokens,
/// not substrings in user-controlled JSON. Nested keys and output containing
/// an escaped "Status" cannot turn a running tool into a finished one.
fn project(a: Allocator, raw: []const u8) !?[]u8 {
    if (raw.len < threshold or std.mem.indexOf(u8, raw, "\"tool\"") == null) return null;
    var src = shared.timeline_json.Source.init(a, raw);
    defer src.deinit();
    if (try src.next() != .object_begin) return null;
    var seen: std.enums.EnumSet(Field) = .empty;
    var title: []const u8 = "";
    var command: ?[]const u8 = null;
    var running = false;
    var large: [4]Range = undefined;
    var count: usize = 0;
    while (true) {
        const key = try src.next();
        if (key == .object_end) break;
        if (key != .string) return null;
        const ty = try src.peekNextTokenType();
        const start = src.scanner.cursor;
        try src.skipValue();
        const end = src.scanner.cursor;
        const field = std.meta.stringToEnum(Field, key.string) orelse continue;
        if (seen.contains(field)) return null;
        seen.insert(field);
        const value = raw[start..end];
        switch (field) {
            .Kind => if (!std.mem.eql(u8, value, "\"tool\"")) return null,
            .Status => {
                const status = string(value);
                running = oneOf(status, &.{ "running", "inProgress" });
                if (!running and !oneOf(status, &.{ "completed", "complete", "failed", "error", "cancelled", "canceled", "interrupted", "done", "success", "succeeded" })) return null;
            },
            .ID => if (string(value).len == 0) return null,
            .Seq => if (ty != .number or (std.fmt.parseInt(i64, value, 10) catch return null) <= 0) return null,
            .Title => {
                title = string(value);
                if (title.len >= threshold and std.mem.startsWith(u8, title, shell)) {
                    command = value;
                    large[count] = .{ .start = start, .end = end, .field = field };
                    count += 1;
                }
            },
            .DetailDeferred => return null,
            .Text, .OutputHead, .OutputTail => {
                if (ty != .string or value.len <= 2) continue;
                large[count] = .{ .start = start + 1, .end = end - 1, .field = field };
                count += 1;
            },
        }
    }
    const close = src.scanner.cursor - 1;
    if (count == 0 or try src.next() != .end_of_document or isSubagentResult(title)) return null;
    for ([_]Field{ .Kind, .Status, .Seq, .ID }) |field| if (!seen.contains(field)) return null;
    // Older releases could leave a giant command marked inProgress after
    // a crash. Preserve its status and fetch the original only on expansion.
    if (running and (raw.len <= oversized or !isOutput(title))) return null;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const label = if (!running and command != null) try commandLabel(scratch.allocator(), command.?) else null;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var pos: usize = 0;
    for (large[0..count]) |r| {
        if (r.field == .Title) {
            const short = label orelse continue;
            try buf.appendSlice(a, raw[pos..r.start]);
            try buf.appendSlice(a, short);
            pos = r.end;
            continue;
        }
        // Once a script is deferred, its result is fetched in the same read.
        if (label == null and r.end - r.start < output_threshold) continue;
        const args = if (r.field == .Text) header(raw[r.start..r.end]) else "";
        if (r.field == .Text and !isOutput(title) and !(args.len != 0 and std.mem.indexOf(u8, title, " / ") != null)) continue;
        try buf.appendSlice(a, raw[pos..r.start]);
        try buf.appendSlice(a, args);
        pos = r.end;
    }
    if (pos == 0) return null;
    try buf.appendSlice(a, raw[pos..close]);
    try buf.appendSlice(a, ",\"DetailDeferred\":true}");
    return try buf.toOwnedSlice(a);
}

pub fn summary(a: Allocator, raw: []const u8) Allocator.Error!?[]u8 {
    return project(a, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// SQLite materializes a selected BLOB before sqlite3_step returns. Read
/// oversized tools from a separate summary table to avoid overflow pages.
pub fn indexSummary(db: *sqlite.Db, a: Allocator, id: []const u8, raw: []const u8) !void {
    if (raw.len < threshold) return;
    const small = try summary(a, raw) orelse return;
    defer a.free(small);
    if (small.len > oversized or (raw.len <= oversized and small.len + 512 > raw.len)) return;
    const sql = "INSERT OR REPLACE INTO timeline_tool_summaries(entry_id,summary) VALUES(?,?)";
    var stmt: ?*sqlite.Stmt = null;
    if (sqlite.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != sqlite.OK) return error.SqlitePrepareFailed;
    defer _ = sqlite.sqlite3_finalize(stmt.?);
    try sqlite.bindText(stmt.?, 1, id);
    try sqlite.bindBlob(stmt.?, 2, small);
    if (sqlite.sqlite3_step(stmt.?) != sqlite.DONE) return error.SqliteStepFailed;
}

test "summary keeps arguments and nested fields, and only folds completed large tools" {
    const t = std.testing;
    const a = t.allocator;
    const filler: [5200]u8 = @splat('x');
    const huge = "中\\文\n" ++ filler;
    const titles = [_][]const u8{ "Shell · pwd", "Bash", "File src/main.zig", "bash", "read", "exec_command" };
    for ([_][]const u8{ "codex", "claude", "agy", "opencode", "pi", "dimagent" }, titles) |runtime, title| {
        const raw = try std.json.Stringify.valueAlloc(a, .{
            .ID = "ex",
            .Runtime = runtime,
            .Seq = 11,
            .Kind = "tool",
            .Status = "completed",
            .Title = title,
            .Text = "{\"cmd\":\"pwd\"}\n" ++ huge,
            .OutputHead = huge,
            .OutputTail = huge,
            .More = .{ .Text = "keep", .Seq = 10 },
        }, .{});
        defer a.free(raw);
        const small = (try summary(a, raw)) orelse return error.ExpectedSummary;
        defer a.free(small);
        try t.expect(small.len < 320);
        const parsed = try shared.protocol.parse(shared.protocol.Entry, a, small);
        defer parsed.deinit();
        try t.expect(parsed.value.DetailDeferred == true);
        try t.expectEqualStrings("{\"cmd\":\"pwd\"}", parsed.value.Text);
        try t.expectEqualStrings(runtime, parsed.value.Runtime);
        try t.expectEqualStrings(title, parsed.value.Title);
        try t.expect(std.mem.indexOf(u8, small, "\"Text\":\"keep\"") != null);
    }
    for ([_][]const u8{ "Shell", "subAgentActivity", "update_plan", "File changes", "ask_user" }, 0..) |title, i| {
        const raw = try std.json.Stringify.valueAlloc(a, .{
            .ID = "safe",
            .Seq = 10,
            .Kind = "tool",
            .Title = title,
            .Text = huge,
            .Status = @as([]const u8, if (i == 0) "running" else "completed"),
            .Nested = .{ .Status = "completed", .Title = "Shell" },
        }, .{});
        defer a.free(raw);
        try t.expect(try summary(a, raw) == null);
    }
}

test "large Kephal delegation results keep child IDs and reports in timeline summaries" {
    const a = std.testing.allocator;
    const filler: [threshold]u8 = @splat('x');
    const result = "{\"Subagents\":[{\"ThreadID\":\"child\",\"Output\":\"" ++ filler ++ "\"}]}";
    for ([_][]const u8{ "kephal / delegate_task", "kephal / subagent_wait", "mcp__kephal__subagent_status" }) |title| {
        const raw = try std.json.Stringify.valueAlloc(a, .{
            .ID = "call",
            .Seq = 2,
            .Kind = "tool",
            .Status = "completed",
            .Title = title,
            .Text = "{\"agent\":\"codex\"}\n" ++ result,
            .OutputHead = result,
        }, .{});
        defer a.free(raw);
        const projected = try summary(a, raw);
        defer if (projected) |bytes| a.free(bytes);
        try std.testing.expect(projected == null);
    }
}

test "only equivalent settled shell labels can defer a long script" {
    const t = std.testing;
    const a = t.allocator;
    const filler: [1800]u8 = @splat('x');
    const body = "bash -lc 'umask 077; export LONG=" ++ filler ++ "; cd /src && rg name'";
    for ([_][]const u8{ shell ++ body, "File " ++ body, shell ++ filler, shell ++ body }, 0..) |title, i| {
        const status: []const u8 = if (i == 3) "inProgress" else "completed";
        const raw = try std.json.Stringify.valueAlloc(a, .{ .ID = "id", .Seq = 3, .Kind = "tool", .Title = title, .Status = status, .Text = "small" }, .{});
        defer a.free(raw);
        const compact = try summary(a, raw);
        defer if (compact) |bytes| a.free(bytes);
        if (i == 0) {
            const row = try shared.protocol.parse(shared.protocol.Entry, a, compact.?);
            defer row.deinit();
            try t.expectEqualStrings(shell ++ "bash -lc rg name", row.value.Title);
            try t.expect(row.value.DetailDeferred == true);
            try t.expect(try summary(a, compact.?) == null);
        } else try t.expect(compact == null);
    }
}
