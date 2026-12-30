//! Read a native Claude Code subagent's JSONL transcript (`agent-<id>.jsonl`)
//! from `<CLAUDE_CONFIG_DIR>/projects/.../<parent>/subagents/`. Verifies parent
//! session ownership before returning any records.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const discover = @import("discover.zig");
const auth = @import("auth.zig");
const wire = shared.protocol;
const native = @import("native_history.zig");
const bounded = native.bounded;
const A = std.mem.Allocator;
const Str = []const u8;
const field = shared.fields.string;

fn same(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}

fn slugFromCwdAlloc(a: A, cwd: Str) ![]u8 {
    var out = try a.alloc(u8, cwd.len);
    for (cwd, 0..) |ch, i| {
        out[i] = if (std.ascii.isAlphanumeric(ch) or ch == '-') ch else '-';
    }
    return out;
}

fn openSubagentFile(a: A, io: std.Io, config_dir: Str, parent: Str, cwd: Str, child_id: Str) !?struct { file: std.Io.File, parent_verified: bool } {
    const fname = if (std.mem.startsWith(u8, child_id, "agent-"))
        try std.fmt.allocPrint(a, "{s}.jsonl", .{child_id})
    else
        try std.fmt.allocPrint(a, "agent-{s}.jsonl", .{child_id});

    const projects_path = try std.fs.path.join(a, &.{ config_dir, "projects" });
    var projects_dir = std.Io.Dir.cwd().openDir(io, projects_path, .{ .iterate = true, .follow_symlinks = false }) catch return null;
    defer projects_dir.close(io);

    // 1. Fast path: exact project slug from cwd -> <slug>/<parent>/subagents/agent-<id>.jsonl.
    if (cwd.len > 0) {
        const slug = try slugFromCwdAlloc(a, cwd);
        const direct = try std.fs.path.join(a, &.{ slug, parent, "subagents", fname });
        if (projects_dir.openFile(io, direct, .{ .follow_symlinks = false, .allow_directory = false })) |f| {
            return .{ .file = f, .parent_verified = true };
        } else |_| {}
    }

    // 2. Scan project directories for <proj>/<parent>/subagents/agent-<id>.jsonl,
    //    then legacy <proj>/agent-<id>.jsonl (which requires sessionId verification).
    var it = projects_dir.iterate();
    while (try it.next(io)) |ent| {
        if (ent.kind != .directory) continue;
        const nested = try std.fs.path.join(a, &.{ ent.name, parent, "subagents", fname });
        if (projects_dir.openFile(io, nested, .{ .follow_symlinks = false, .allow_directory = false })) |f| {
            return .{ .file = f, .parent_verified = true };
        } else |_| {}
    }

    var it2 = projects_dir.iterate();
    while (try it2.next(io)) |ent| {
        if (ent.kind != .directory) continue;
        const legacy = try std.fs.path.join(a, &.{ ent.name, fname });
        if (projects_dir.openFile(io, legacy, .{ .follow_symlinks = false, .allow_directory = false })) |f| {
            return .{ .file = f, .parent_verified = false };
        } else |_| {}
    }
    return null;
}

fn contentTextAlloc(a: A, v: std.json.Value) !Str {
    switch (v) {
        .string => |s| return s,
        .array => |arr| {
            var out: std.ArrayList(u8) = .empty;
            for (arr.items) |it| {
                const txt: Str = switch (it) {
                    .string => |s| s,
                    .object => |o| blk: {
                        const t = field(o, "type");
                        if (t.len > 0 and !same(t, "text") and !same(t, "input_text") and !same(t, "output_text")) break :blk "";
                        break :blk field(o, "text");
                    },
                    else => "",
                };
                if (txt.len == 0) continue;
                if (out.items.len > 0) try out.append(a, '\n');
                try out.appendSlice(a, txt);
            }
            return out.items;
        },
        else => return "",
    }
}

fn verifyLegacyParent(head: Str, parent: Str) bool {
    var lines = std.mem.tokenizeScalar(u8, head, '\n');
    const Probe = struct { sessionId: Str = "" };
    var checked: usize = 0;
    while (lines.next()) |raw| {
        if (checked >= 16) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] != '{') continue;
        checked += 1;
        var buf: [4096]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        const rec = std.json.parseFromSliceLeaky(Probe, fba.allocator(), line, .{ .ignore_unknown_fields = true }) catch continue;
        if (rec.sessionId.len > 0) return same(rec.sessionId, parent);
    }
    return false;
}

fn project(a: A, window: native.Window, id: Str) ![]wire.Entry {
    var entries: std.ArrayList(wire.Entry) = .empty;
    var tools: std.StringHashMapUnmanaged(usize) = .empty;
    var lines = std.mem.tokenizeScalar(u8, window.body, '\n');

    while (lines.next()) |raw| {
        const first = entries.items.len;
        defer window.number(raw, entries.items[first..]);
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] != '{') continue;
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        if (parsed != .object) continue;
        const obj = parsed.object;
        const kind = field(obj, "type");
        if (!same(kind, "user") and !same(kind, "assistant")) continue;
        const ts = field(obj, "timestamp");
        const msg_val = obj.get("message") orelse continue;
        if (msg_val != .object) continue;
        const content = msg_val.object.get("content") orelse continue;

        if (same(kind, "user")) {
            switch (content) {
                .string => |s| {
                    const txt = std.mem.trim(u8, s, " \t\r\n");
                    if (txt.len > 0) {
                        try entries.append(a, .{
                            .ThreadID = id,
                            .Runtime = "claude",

                            .Kind = "input",
                            .Text = bounded(txt, 16384),
                            .StartedAt = ts,
                            .Status = "completed",
                        });
                    }
                },
                .array => |arr| {
                    var user_text: std.ArrayList(u8) = .empty;
                    for (arr.items) |it| {
                        if (it != .object) continue;
                        const bt = field(it.object, "type");
                        if (same(bt, "tool_result")) {
                            const tid = field(it.object, "tool_use_id");
                            if (tools.get(tid)) |idx| {
                                const tool = &entries.items[idx];
                                const out = try contentTextAlloc(a, it.object.get("content") orelse .null);
                                if (out.len > 0) tool.OutputHead = bounded(out, 8192);
                                tool.EndedAt = ts;
                                const is_err = if (it.object.get("is_error")) |v| (v == .bool and v.bool) else false;
                                tool.Status = if (is_err) "failed" else "completed";
                                if (is_err) tool.ExitCode = 1;
                            }
                        } else if (same(bt, "text")) {
                            const txt = field(it.object, "text");
                            if (txt.len > 0) {
                                if (user_text.items.len > 0) try user_text.append(a, '\n');
                                try user_text.appendSlice(a, txt);
                            }
                        }
                    }
                    const trimmed = std.mem.trim(u8, user_text.items, " \t\r\n");
                    if (trimmed.len > 0) {
                        try entries.append(a, .{
                            .ThreadID = id,
                            .Runtime = "claude",

                            .Kind = "input",
                            .Text = bounded(trimmed, 16384),
                            .StartedAt = ts,
                            .Status = "completed",
                        });
                    }
                },
                else => {},
            }
        } else {
            if (content != .array) continue;
            for (content.array.items) |it| {
                if (it != .object) continue;
                const bt = field(it.object, "type");
                if (same(bt, "thinking")) {
                    const txt = std.mem.trim(u8, field(it.object, "thinking"), " \t\r\n");
                    if (txt.len == 0) continue;
                    try entries.append(a, .{
                        .ThreadID = id,
                        .Runtime = "claude",

                        .Kind = "reasoning",
                        .Title = "Thinking",
                        .Text = bounded(txt, 16384),
                        .StartedAt = ts,
                        .Status = "completed",
                    });
                } else if (same(bt, "text")) {
                    const txt = std.mem.trim(u8, field(it.object, "text"), " \t\r\n");
                    if (txt.len == 0) continue;
                    try entries.append(a, .{
                        .ThreadID = id,
                        .Runtime = "claude",

                        .Kind = "assistant",
                        .Text = bounded(txt, 32768),
                        .StartedAt = ts,
                        .Status = "completed",
                    });
                } else if (same(bt, "tool_use")) {
                    const name = field(it.object, "name");
                    if (name.len == 0) continue;
                    const tid = field(it.object, "id");
                    const input_val = it.object.get("input") orelse .null;
                    const input_json = if (input_val != .null) try std.json.Stringify.valueAlloc(a, input_val, .{}) else "";
                    const idx = entries.items.len;
                    try entries.append(a, .{
                        .ThreadID = id,
                        .Runtime = "claude",
                        .ID = tid,
                        .Kind = "tool",
                        .Title = name,
                        .Text = bounded(input_json, 16384),
                        .StartedAt = ts,
                        .Status = "inProgress",
                    });
                    if (tid.len > 0) try tools.put(a, tid, idx);
                }
            }
        }
    }

    return entries.items;
}

fn historyInConfigDir(a: A, io: std.Io, config_dir: Str, parent: Str, cwd: Str, params: wire.HistoryParams) !wire.History {
    if (config_dir.len == 0 or !native.validPair(parent, params.ThreadID)) return .{};
    const found = (try openSubagentFile(a, io, config_dir, parent, cwd, params.ThreadID)) orelse return .{};
    var file = found.file;
    defer file.close(io);

    const size = try file.length(io);
    if (size == 0) return .{};

    if (!found.parent_verified) {
        const head_len: usize = @intCast(@min(size, @as(u64, 32 * 1024)));
        const head_buf = try a.alloc(u8, head_len);
        const head_got = try file.readPositionalAll(io, head_buf, 0);
        if (!verifyLegacyParent(head_buf[0..head_got], parent)) return .{};
    }

    const verified = native.Verified{ .params = params, .revision = size };
    return verified.jsonl(a, io, file, 0, "", project);
}

pub fn history(a: A, io: std.Io, settings_json: Str, parent: Str, cwd: Str, params: wire.HistoryParams) !wire.History {
    if (!native.validPair(parent, params.ThreadID)) return .{};
    var env = discover.Env.initProcess(a) catch discover.Env.initEmpty(a);
    defer env.deinit();
    if (settings_json.len > 0) {
        try auth.applyProfileSetting(a, &env.map, settings_json, "claude", "CLAUDE_CONFIG_DIR");
    }
    if (env.get("CLAUDE_CONFIG_DIR")) |dir| {
        if (dir.len > 0) {
            return historyInConfigDir(a, io, dir, parent, cwd, params);
        }
    }
    const home = if (builtin.os.tag == .windows)
        (env.get("USERPROFILE") orelse env.get("HOME"))
    else
        (env.get("HOME") orelse env.get("USERPROFILE"));
    if (home) |h| {
        if (h.len > 0) {
            const default_dir = try std.fs.path.join(a, &.{ h, ".claude" });
            return historyInConfigDir(a, io, default_dir, parent, cwd, params);
        }
    }
    return .{};
}

test "Claude subagent history reads nested subagents/agent-<id>.jsonl and pairs tool_use with tool_result" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cfg = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const parent = "sess-parent-1";
    const child = "a9f21b";
    const sub_dir = "projects/D--code-demo/sess-parent-1/subagents";
    try tmp.dir.createDirPath(t.io, sub_dir);

    const data =
        \\{"type":"user","timestamp":"2026-12-29T10:00:00Z","sessionId":"sess-parent-1","message":{"role":"user","content":"Inspect auth.zig"}}
        \\{"type":"assistant","timestamp":"2026-12-29T10:00:01Z","sessionId":"sess-parent-1","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Check login"},{"type":"tool_use","id":"tu_1","name":"Read","input":{"file_path":"src/auth.zig"}}]}}
        \\{"type":"user","timestamp":"2026-12-29T10:00:02Z","sessionId":"sess-parent-1","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_1","content":[{"type":"text","text":"pub fn login() {}"}]}]}}
        \\{"type":"assistant","timestamp":"2026-12-29T10:00:03Z","sessionId":"sess-parent-1","message":{"role":"assistant","content":[{"type":"text","text":"Auth looks clean."}]}}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = sub_dir ++ "/agent-a9f21b.jsonl", .data = data });

    // Wrong parent is rejected.
    const denied = try historyInConfigDir(a, t.io, cfg, "other-sess", "D:\\code\\demo", .{ .ThreadID = child });
    try t.expect(denied.Entries == null and denied.NativeBytes == null);

    // Matching parent reads all 4 projected entries.
    const page = try historyInConfigDir(a, t.io, cfg, parent, "D:\\code\\demo", .{ .ThreadID = child });
    const rows = page.Entries orelse return error.MissingClaudeHistory;
    try t.expectEqual(@as(usize, 4), rows.len);
    try t.expectEqualStrings("input", rows[0].Kind);
    try t.expectEqualStrings("Inspect auth.zig", rows[0].Text);
    try t.expectEqualStrings("reasoning", rows[1].Kind);
    try t.expectEqualStrings("tool", rows[2].Kind);
    try t.expectEqualStrings("Read", rows[2].Title);
    try t.expectEqualStrings("pub fn login() {}", rows[2].OutputHead);
    try t.expectEqualStrings("completed", rows[2].Status);
    try t.expectEqualStrings("assistant", rows[3].Kind);
    try t.expectEqualStrings("Auth looks clean.", rows[3].Text);
    try t.expectEqual(@as(u64, data.len), page.NativeBytes.?);

    const same_size = try historyInConfigDir(a, t.io, cfg, parent, "D:\\code\\demo", .{ .ThreadID = child, .NativeKnownBytes = data.len });
    try t.expect(same_size.Entries == null and same_size.NativeBytes == data.len);
    const earlier = try historyInConfigDir(a, t.io, cfg, parent, "", .{ .ThreadID = child, .Before = rows[2].Seq, .Limit = 1, .NativeKnownBytes = data.len });
    try t.expectEqualDeep(rows[1..2], earlier.Entries.?);
    try t.expect(earlier.HasOlder);

    try tmp.dir.writeFile(t.io, .{ .sub_path = "projects/D--code-demo/agent-legacy.jsonl", .data =
        \\{"sessionId":"another","type":"user","message":{"content":"unrelated"}}
        \\{"sessionId":"sess-parent-1","type":"assistant","message":{"content":"later"}}
    });
    const mixed = try historyInConfigDir(a, t.io, cfg, parent, "", .{ .ThreadID = "legacy" });
    try t.expect(mixed.NativeBytes == null);
}

test "Claude child pagination crosses empty projected windows and terminates" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const sub = "projects/demo/parent/subagents";
    try tmp.dir.createDirPath(t.io, sub);
    const file = try tmp.dir.createFile(t.io, sub ++ "/agent-child.jsonl", .{});
    defer file.close(t.io);
    try file.writeStreamingAll(t.io, "{\"type\":\"user\",\"message\":{\"content\":\"early\"}}\n");
    const gap = try t.allocator.alloc(u8, native.max_bytes + native.max_bytes / 2);
    defer t.allocator.free(gap);
    @memset(gap, ' ');
    const ignored = "{\"type\":\"event_msg\"}";
    var offset: usize = 0;
    while (offset < gap.len) : (offset += 4096) {
        @memcpy(gap[offset..][0..ignored.len], ignored);
        gap[offset + 4095] = '\n';
    }
    try file.writeStreamingAll(t.io, gap);
    try file.writeStreamingAll(t.io, "{\"type\":\"user\",\"message\":{\"content\":\"late\"}}\n");
    var params = wire.HistoryParams{ .ThreadID = "child" };
    const tail = try historyInConfigDir(a, t.io, cfg, "parent", "", params);
    try t.expect(tail.HasOlder);
    try t.expectEqualStrings("late", tail.Entries.?[0].Text);
    params.NativeKnownBytes = tail.NativeBytes;
    params.Before = tail.Entries.?[0].Seq;
    var gaps: usize = 0;
    while (true) {
        var page_arena = std.heap.ArenaAllocator.init(t.allocator);
        defer page_arena.deinit();
        const page = try historyInConfigDir(page_arena.allocator(), t.io, cfg, "parent", "", params);
        if (page.Entries.?.len > 0) {
            try t.expectEqualStrings("early", page.Entries.?[0].Text);
            try t.expect(!page.HasOlder and gaps > 0);
            break;
        }
        try t.expect(page.HasOlder and page.Before != null and page.Before.? > 0 and page.Before.? < params.Before);
        params.Before = page.Before.?;
        gaps += 1;
        try t.expect(gaps < 6);
    }
}

test "Claude child pagination keeps every block of a record larger than half a window" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(cfg);
    const sub = "projects/demo/parent/subagents";
    try tmp.dir.createDirPath(t.io, sub);
    const file = try tmp.dir.createFile(t.io, sub ++ "/agent-child.jsonl", .{});
    defer file.close(t.io);
    const pad = try t.allocator.alloc(u8, native.max_bytes / 4);
    defer t.allocator.free(pad);
    @memset(pad, ' ');
    try file.writeStreamingAll(t.io, "{\"type\":\"user\",\"message\":{\"content\":\"early\"}}");
    for (0..2) |_| try file.writeStreamingAll(t.io, pad);
    try file.writeStreamingAll(t.io, "\n" ++
        \\{"type":"assistant","message":{"content":[{"type":"text","text":"one"},{"type":"tool_use","name":"Read","id":"long-tool"},{"type":"text","text":"three"}]}}
    );
    for (0..3) |_| try file.writeStreamingAll(t.io, pad);
    try file.writeStreamingAll(t.io, "\n" ++
        \\{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"long-tool","content":"two"}]}}
    );

    var params = wire.HistoryParams{ .ThreadID = "child", .Limit = 1 };
    for ([_]Str{ "three", "two", "one", "early" }, 0..) |expected, i| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const page = try historyInConfigDir(arena.allocator(), t.io, cfg, "parent", "", params);
        try t.expectEqual(1, page.Entries.?.len);
        const row = page.Entries.?[0];
        if (i == 1) {
            try t.expectEqualStrings("Read", row.Title);
            try t.expectEqualStrings("completed", row.Status);
            try t.expectEqualStrings(expected, row.OutputHead);
        } else {
            try t.expectEqualStrings(expected, row.Text);
        }
        try t.expectEqual(i < 3, page.HasOlder);
        // Shift the tail past the beginning of the record before paging
        // through it. The tool result must stay attached to the older row.
        if (i == 0) {
            try file.writeStreamingAll(t.io, "\n");
            for (0..2) |_| try file.writeStreamingAll(t.io, pad);
        }
        if (i != 0) try t.expect(row.Seq < params.Before);
        params.Before = row.Seq;
        params.NativeKnownBytes = page.NativeBytes;
    }
}

test "Claude child pagination skips an oversized line and keeps later tool results" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(cfg);
    const sub = "projects/demo/parent/subagents";
    try tmp.dir.createDirPath(t.io, sub);
    const file = try tmp.dir.createFile(t.io, sub ++ "/agent-child.jsonl", .{});
    defer file.close(t.io);
    try file.writeStreamingAll(t.io, "{\"type\":\"user\",\"message\":{\"content\":\"first\"}}\n");
    const block: [65536]u8 = @splat(' ');
    for (0..(2 * native.max_bytes / block.len + 1)) |_| try file.writeStreamingAll(t.io, &block);
    try file.writeStreamingAll(t.io, "\n" ++
        \\{"type":"assistant","message":{"content":[{"type":"tool_use","id":"id1","name":"Read"}]}}
        \\{"type":"assistant","message":{"content":[{"type":"text","text":"last"}]}}
        \\{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"id1","content":"done"}]}}
    );

    var params = wire.HistoryParams{ .ThreadID = "child", .Limit = 1 };
    var visible: usize = 0;
    for (0..7) |_| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const page = try historyInConfigDir(arena.allocator(), t.io, cfg, "parent", "", params);
        const entries = page.Entries orelse return error.MissingClaudeHistory;
        const before = if (entries.len > 0) entries[0].Seq else page.Before orelse return error.MissingCursor;
        if (params.Before != 0) try t.expect(before > 0 and before < params.Before);
        params.Before = before;
        params.NativeKnownBytes = page.NativeBytes;
        if (entries.len == 0) {
            try t.expect(page.HasOlder);
            continue;
        }
        switch (visible) {
            0 => try t.expectEqualStrings("last", entries[0].Text),
            1 => {
                try t.expectEqualStrings("Read", entries[0].Title);
                try t.expectEqualStrings("done", entries[0].OutputHead);
                try t.expectEqualStrings("completed", entries[0].Status);
            },
            2 => {
                try t.expectEqualStrings("first", entries[0].Text);
                try t.expect(!page.HasOlder);
                return;
            },
            else => unreachable,
        }
        visible += 1;
        try t.expect(page.HasOlder);
    }
    return error.PaginationDidNotFinish;
}

test "Claude child pagination preserves IDs across a moving eight MiB window" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const sub_dir = "projects/demo/parent/subagents";
    try tmp.dir.createDirPath(t.io, sub_dir);
    const file = try tmp.dir.createFile(t.io, sub_dir ++ "/agent-child.jsonl", .{});
    defer file.close(t.io);
    const first = "{\"type\":\"user\",\"message\":{\"content\":\"before\"}}\n";
    const overlap = "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"one\"},{\"type\":\"text\",\"text\":\"two\"}]}}\n";
    const last = "{\"type\":\"user\",\"message\":{\"content\":\"after\"}}\n";
    try file.writeStreamingAll(t.io, first ++ overlap ++ last);
    const pad = try t.allocator.alloc(u8, native.max_bytes - overlap.len - last.len);
    defer t.allocator.free(pad);
    @memset(pad, '\n');
    try file.writeStreamingAll(t.io, pad);

    const tail = try historyInConfigDir(a, t.io, cfg, "parent", "", .{ .ThreadID = "child" });
    const rows = tail.Entries orelse return error.MissingClaudeHistory;
    try t.expect(tail.HasOlder);
    try t.expectEqual(3, rows.len);
    try t.expectEqualStrings("one", rows[0].Text);
    try t.expectEqualStrings("two", rows[1].Text);
    try t.expect(rows[0].Seq < rows[1].Seq);
    const prev = try historyInConfigDir(a, t.io, cfg, "parent", "", .{
        .ThreadID = "child",
        .Before = rows[2].Seq,
        .NativeKnownBytes = tail.NativeBytes,
    });
    try t.expect(!prev.HasOlder);
    try t.expectEqualStrings("before", prev.Entries.?[0].Text);
    try t.expectEqualDeep(rows[0..2], prev.Entries.?[1..]);

    try file.writeStreamingAll(t.io, "\n");
    const shifted = try historyInConfigDir(a, t.io, cfg, "parent", "", .{ .ThreadID = "child" });
    try t.expectEqualDeep(rows[2..3], shifted.Entries.?);
}
