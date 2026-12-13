//! GitHub PR and Issue lists and details backed by the gh CLI.
//! Emits exact PascalCase shapes matching `gui/src/desktop/data.zig` & `gui/src/app/protocol.zig`.
const std = @import("std");
const shared = @import("shared");
const workspace = @import("../workspace/workspace.zig");
const Allocator = std.mem.Allocator;

fn strField(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn intField(obj: std.json.ObjectMap, key: []const u8) i64 {
    const v = obj.get(key) orelse return 0;
    return if (v == .integer) v.integer else 0;
}

fn boolField(obj: std.json.ObjectMap, key: []const u8) bool {
    const v = obj.get(key) orelse return false;
    return if (v == .bool) v.bool else false;
}

fn authorLogin(obj: std.json.ObjectMap) []const u8 {
    const v = obj.get("author") orelse return "";
    return switch (v) {
        .string => |s| s,
        .object => |o| strField(o, "login"),
        else => "",
    };
}

fn formatListWrapperAlloc(a: Allocator, raw_stdout: []const u8, wrapper_key: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw_stdout, " \t\r\n");
    if (trimmed.len == 0) return std.fmt.allocPrint(a, "{{\"{s}\":[]}}", .{wrapper_key});
    const parsed = std.json.parseFromSlice(std.json.Value, a, trimmed, .{}) catch {
        return std.fmt.allocPrint(a, "{{\"{s}\":[]}}", .{wrapper_key});
    };
    defer parsed.deinit();
    if (parsed.value != .array) return std.fmt.allocPrint(a, "{{\"{s}\":[]}}", .{wrapper_key});

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginObject(a);
    var rf = true;
    try rb.fieldKey(a, &rf, wrapper_key);
    try rb.beginArray(a);
    var af = true;
    for (parsed.value.array.items) |item| {
        if (item != .object) continue;
        const o = item.object;
        if (!af) try rb.appendByte(a, ',') else af = false;
        var f = true;
        try rb.beginObject(a);
        try rb.fieldInt(a, &f, "Number", intField(o, "number"));
        try rb.fieldString(a, &f, "Title", strField(o, "title"));
        try rb.fieldString(a, &f, "State", strField(o, "state"));
        try rb.fieldString(a, &f, "Author", authorLogin(o));
        try rb.fieldString(a, &f, "UpdatedAt", strField(o, "updatedAt"));
        try rb.fieldBool(a, &f, "IsDraft", boolField(o, "isDraft"));
        try rb.fieldString(a, &f, "HeadRef", strField(o, "headRefName"));
        try rb.fieldString(a, &f, "BaseRef", strField(o, "baseRefName"));
        try rb.fieldString(a, &f, "URL", strField(o, "url"));
        try rb.endObject(a);
    }
    try rb.endArray(a);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

pub fn listPullRequestsJsonAlloc(a: Allocator, cwd: []const u8, state: []const u8, limit: usize) ![]u8 {
    if (cwd.len == 0) return a.dupe(u8, "{\"PRs\":[]}");
    var lim_buf: [16]u8 = undefined;
    const lim = std.fmt.bufPrint(&lim_buf, "{d}", .{@max(1, @min(if (limit == 0) @as(usize, 30) else limit, 100))}) catch "30";
    const st = if (state.len > 0) state else "open";
    const fields = "number,title,state,author,headRefName,baseRefName,url,updatedAt,isDraft";
    const out = workspace.runCommand(a, cwd, &.{ "gh", "pr", "list", "--state", st, "--limit", lim, "--json", fields }) catch return a.dupe(u8, "{\"PRs\":[]}");
    defer out.deinit(a);
    if (out.exit_code != 0) return a.dupe(u8, "{\"PRs\":[]}");
    return formatListWrapperAlloc(a, out.stdout, "PRs");
}

pub fn listIssuesJsonAlloc(a: Allocator, cwd: []const u8, state: []const u8, limit: usize) ![]u8 {
    if (cwd.len == 0) return a.dupe(u8, "{\"Issues\":[]}");
    var lim_buf: [16]u8 = undefined;
    const lim = std.fmt.bufPrint(&lim_buf, "{d}", .{@max(1, @min(if (limit == 0) @as(usize, 30) else limit, 100))}) catch "30";
    const st = if (state.len > 0) state else "open";
    const fields = "number,title,state,author,url,updatedAt,labels";
    const out = workspace.runCommand(a, cwd, &.{ "gh", "issue", "list", "--state", st, "--limit", lim, "--json", fields }) catch return a.dupe(u8, "{\"Issues\":[]}");
    defer out.deinit(a);
    if (out.exit_code != 0) return a.dupe(u8, "{\"Issues\":[]}");
    return formatListWrapperAlloc(a, out.stdout, "Issues");
}

pub const Kind = enum { issue, pr };

pub fn detailJsonAlloc(a: Allocator, cwd: []const u8, kind: Kind, number: u32) ![]u8 {
    const common = "number,title,body,state,author,comments,url,createdAt,updatedAt,labels";
    const fields = switch (kind) {
        .issue => common,
        .pr => common ++ ",headRefName,baseRefName,isDraft,additions,deletions,changedFiles," ++
            "mergeable,mergeStateStatus,reviewDecision,reviewRequests,reviews,files,statusCheckRollup",
    };
    var nb: [16]u8 = undefined;
    const ns = try std.fmt.bufPrint(&nb, "{d}", .{number});
    const out = try workspace.runCommand(a, cwd, &.{ "gh", @tagName(kind), "view", ns, "--json", fields });
    defer out.deinit(a);
    if (out.exit_code != 0) return error.GhFailed;
    return formatDetailAlloc(a, kind, number, out.stdout);
}

fn rows(obj: std.json.ObjectMap, key: []const u8) []const std.json.Value {
    const v = obj.get(key) orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

fn field(js: *std.json.Stringify, name: []const u8, value: anytype) !void {
    try js.objectField(name);
    try js.write(value);
}

fn formatDetailAlloc(a: Allocator, kind: Kind, number: u32, raw: []const u8) ![]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    if (parsed.value != .object or intField(parsed.value.object, "number") != number) return error.InvalidGitHubDetail;
    const o = parsed.value.object;
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer };
    try js.beginObject();
    try field(&js, "Number", number);
    try field(&js, "Title", strField(o, "title"));
    try field(&js, "Body", strField(o, "body"));
    try field(&js, "State", strField(o, "state"));
    try field(&js, "Author", authorLogin(o));
    try field(&js, "URL", strField(o, "url"));
    try field(&js, "CreatedAt", strField(o, "createdAt"));
    try field(&js, "UpdatedAt", strField(o, "updatedAt"));
    try js.objectField("Labels");
    try js.beginArray();
    for (rows(o, "labels")) |v| {
        if (v == .object) try js.write(strField(v.object, "name"));
    }
    try js.endArray();
    const comments = rows(o, "comments");
    try field(&js, "CommentsCount", comments.len);
    try js.objectField("Comments");
    try js.beginArray();
    for (comments) |v| {
        if (v != .object) continue;
        const c = v.object;
        try js.write(.{
            .ID = strField(c, "id"),
            .Author = authorLogin(c),
            .Body = strField(c, "body"),
            .CreatedAt = strField(c, "createdAt"),
            .UpdatedAt = strField(c, "updatedAt"),
            .URL = strField(c, "url"),
            .AuthorAssociation = strField(c, "authorAssociation"),
        });
    }
    try js.endArray();
    if (kind == .pr) try writePRDetail(&js, o);
    try js.endObject();
    return out.toOwnedSlice();
}

fn writePRDetail(js: *std.json.Stringify, o: std.json.ObjectMap) !void {
    try field(js, "IsDraft", boolField(o, "isDraft"));
    try field(js, "HeadRef", strField(o, "headRefName"));
    try field(js, "BaseRef", strField(o, "baseRefName"));
    try field(js, "Additions", intField(o, "additions"));
    try field(js, "Deletions", intField(o, "deletions"));
    try field(js, "ChangedFiles", intField(o, "changedFiles"));
    try field(js, "Mergeable", strField(o, "mergeable"));
    try field(js, "MergeStateStatus", strField(o, "mergeStateStatus"));
    try field(js, "ReviewDecision", strField(o, "reviewDecision"));
    try js.objectField("Reviewers");
    try js.beginArray();
    for (rows(o, "reviewRequests")) |v| {
        if (v != .object) continue;
        const login = strField(v.object, "login");
        const name = if (login.len > 0) login else strField(v.object, "name");
        if (name.len > 0) try js.write(name);
    }
    try js.endArray();
    try js.objectField("Reviews");
    try js.beginArray();
    for (rows(o, "reviews")) |v| {
        if (v != .object) continue;
        const r = v.object;
        try js.write(.{
            .ID = strField(r, "id"),
            .Author = authorLogin(r),
            .Body = strField(r, "body"),
            .State = strField(r, "state"),
            .SubmittedAt = strField(r, "submittedAt"),
            .URL = strField(r, "url"),
        });
    }
    try js.endArray();
    try js.objectField("Files");
    try js.beginArray();
    for (rows(o, "files")) |v| {
        if (v != .object) continue;
        const f = v.object;
        try js.write(.{
            .Path = strField(f, "path"),
            .Additions = intField(f, "additions"),
            .Deletions = intField(f, "deletions"),
            .Status = strField(f, "changeType"),
        });
    }
    try js.endArray();
    try js.objectField("Checks");
    try js.beginArray();
    for (rows(o, "statusCheckRollup")) |v| {
        if (v == .object) try writeCheck(js, v.object);
    }
    try js.endArray();
}

// gh returns both CheckRun and legacy StatusContext entries in statusCheckRollup.
fn writeCheck(js: *std.json.Stringify, c: std.json.ObjectMap) !void {
    const legacy = c.contains("context");
    const state = strField(c, "state");
    const pending = std.mem.eql(u8, state, "PENDING") or std.mem.eql(u8, state, "EXPECTED");
    const url = strField(c, if (legacy) "targetUrl" else "detailsUrl");
    const marker = "/actions/runs/";
    const run_id = if (std.mem.find(u8, url, marker)) |pos| blk: {
        const tail = url[pos + marker.len ..];
        break :blk tail[0 .. std.mem.findNone(u8, tail, "0123456789") orelse tail.len];
    } else "";
    try js.write(.{
        .Name = strField(c, if (legacy) "context" else "name"),
        .Workflow = strField(c, "workflowName"),
        .Status = if (!legacy) strField(c, "status") else if (pending) "PENDING" else "COMPLETED",
        .Conclusion = if (!legacy) strField(c, "conclusion") else if (pending) "" else state,
        .DetailsURL = url,
        .RunID = run_id,
        .Summary = strField(c, "description"),
        .StartedAt = strField(c, "startedAt"),
        .CompletedAt = strField(c, "completedAt"),
    });
}

test "issue detail uses desktop field names and preserves Markdown and deleted authors" {
    const t = std.testing;
    const body = try formatDetailAlloc(t.allocator, .issue, 17,
        \\{"number":17,"author":{"login":"writer"},"body":"## 议题\n\"quoted\"",
        \\ "comments":[{"author":null,"body":"first"},{"author":{"login":"reader"},"body":"next"}]}
    );
    defer t.allocator.free(body);
    const parsed = try shared.protocol.parse(struct {
        Number: i64,
        Body: []const u8,
        Author: []const u8,
        Comments: []const struct { Author: []const u8, Body: []const u8 },
    }, t.allocator, body);
    defer parsed.deinit();
    const v = parsed.value;
    try t.expectEqual(17, v.Number);
    try t.expectEqualStrings("## 议题\n\"quoted\"", v.Body);
    try t.expectEqualStrings("writer", v.Author);
    try t.expectEqual(2, v.Comments.len);
    try t.expectEqualStrings("", v.Comments[0].Author);
    try t.expectEqualStrings("first", v.Comments[0].Body);
    try t.expectEqualStrings("reader", v.Comments[1].Author);
    try t.expectError(error.InvalidGitHubDetail, formatDetailAlloc(t.allocator, .issue, 17, "{\"number\":16}"));
}

test "PR detail projects branch metadata, reviews, files and both gh check types" {
    const t = std.testing;
    const body = try formatDetailAlloc(t.allocator, .pr, 18,
        \\{"number":18,"body":"description","headRefName":"feat","baseRefName":"main","isDraft":true,
        \\ "labels":[{"name":"ui"}],"reviewRequests":[{"login":"alice"}],"comments":[],
        \\ "reviews":[{"author":{"login":"bob"},"state":"APPROVED","body":"OK"}],
        \\ "changedFiles":2,"files":[{"path":"src/ui.zig","changeType":"ADDED","additions":4}],
        \\ "statusCheckRollup":[
        \\   {"name":"CI","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"https://github.com/o/r/actions/runs/123/job/456"},
        \\   {"context":"test","state":"FAILURE","targetUrl":"https://example.org"},
        \\   {"context":"deploy","state":"PENDING"}]}
    );
    defer t.allocator.free(body);
    const parsed = try shared.protocol.parse(struct {
        Number: i64,
        HeadRef: []const u8,
        BaseRef: []const u8,
        IsDraft: bool,
        Labels: []const []const u8,
        Reviewers: []const []const u8,
        Reviews: []const struct { Author: []const u8, State: []const u8 },
        Files: []const struct { Path: []const u8, Status: []const u8 },
        Checks: []const struct { Name: []const u8, Status: []const u8, Conclusion: []const u8, RunID: []const u8 },
    }, t.allocator, body);
    defer parsed.deinit();
    const v = parsed.value;
    try t.expectEqual(18, v.Number);
    try t.expectEqualStrings("feat", v.HeadRef);
    try t.expectEqualStrings("main", v.BaseRef);
    try t.expect(v.IsDraft);
    try t.expectEqualStrings("ui", v.Labels[0]);
    try t.expectEqualStrings("alice", v.Reviewers[0]);
    try t.expectEqualStrings("bob", v.Reviews[0].Author);
    try t.expectEqualStrings("APPROVED", v.Reviews[0].State);
    try t.expectEqualStrings("src/ui.zig", v.Files[0].Path);
    try t.expectEqualStrings("ADDED", v.Files[0].Status);
    try t.expectEqual(3, v.Checks.len);
    try t.expectEqualStrings("123", v.Checks[0].RunID);
    try t.expectEqualStrings("test", v.Checks[1].Name);
    try t.expectEqualStrings("FAILURE", v.Checks[1].Conclusion);
    try t.expectEqualStrings("COMPLETED", v.Checks[1].Status);
    try t.expectEqualStrings("PENDING", v.Checks[2].Status);
    try t.expectEqualStrings("", v.Checks[2].Conclusion);
}
