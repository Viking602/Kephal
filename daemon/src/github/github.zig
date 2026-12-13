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
    const parsed = try std.json.parseFromSlice(std.json.Value, a, trimmed, .{});
    defer parsed.deinit();
    if (parsed.value != .array) return error.InvalidGitHubList;

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginObject(a);
    var rf = true;
    try rb.fieldKey(a, &rf, wrapper_key);
    try rb.beginArray(a);
    var af = true;
    for (parsed.value.array.items) |item| {
        if (item != .object) return error.InvalidGitHubList;
        const o = item.object;
        if (intField(o, "number") <= 0) return error.InvalidGitHubList;
        if (!af) try rb.appendByte(a, ',') else af = false;
        var f = true;
        try rb.beginObject(a);
        try rb.fieldInt(a, &f, "Number", intField(o, "number"));
        try rb.fieldString(a, &f, "Title", strField(o, "title"));
        try rb.fieldString(a, &f, "Body", strField(o, "body"));
        try rb.fieldString(a, &f, "State", strField(o, "state"));
        try rb.fieldString(a, &f, "Author", authorLogin(o));
        try rb.fieldString(a, &f, "UpdatedAt", strField(o, "updatedAt"));
        try rb.fieldBool(a, &f, "IsDraft", boolField(o, "isDraft"));
        try rb.fieldString(a, &f, "HeadRef", strField(o, "headRefName"));
        try rb.fieldString(a, &f, "BaseRef", strField(o, "baseRefName"));
        try rb.fieldInt(a, &f, "Additions", intField(o, "additions"));
        try rb.fieldInt(a, &f, "Deletions", intField(o, "deletions"));
        try rb.fieldInt(a, &f, "ChangedFiles", intField(o, "changedFiles"));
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
    const fields = "number,title,body,state,author,headRefName,baseRefName,url,updatedAt,isDraft,additions,deletions,changedFiles";
    const out = try workspace.runCommand(a, cwd, &.{ "gh", "pr", "list", "--state", st, "--limit", lim, "--json", fields });
    defer out.deinit(a);
    if (out.exit_code != 0) return error.GhFailed;
    return formatListWrapperAlloc(a, out.stdout, "PRs");
}

pub fn listIssuesJsonAlloc(a: Allocator, cwd: []const u8, state: []const u8, limit: usize) ![]u8 {
    if (cwd.len == 0) return a.dupe(u8, "{\"Issues\":[]}");
    var lim_buf: [16]u8 = undefined;
    const lim = std.fmt.bufPrint(&lim_buf, "{d}", .{@max(1, @min(if (limit == 0) @as(usize, 30) else limit, 100))}) catch "30";
    const st = if (state.len > 0) state else "open";
    const fields = "number,title,body,state,author,url,updatedAt,labels";
    const out = try workspace.runCommand(a, cwd, &.{ "gh", "issue", "list", "--state", st, "--limit", lim, "--json", fields });
    defer out.deinit(a);
    if (out.exit_code != 0) return error.GhFailed;
    return formatListWrapperAlloc(a, out.stdout, "Issues");
}

pub const Kind = enum { issue, pr };

test "GitHub lists carry descriptions and distinguish empty lists from bad replies" {
    const t = std.testing;
    for ([_][]const u8{ "PRs", "Issues" }) |key| {
        const json = try formatListWrapperAlloc(t.allocator,
            \\[{"number":18,"title":"title","body":"## Description\n正文"}]
        , key);
        defer t.allocator.free(json);
        try t.expect(std.mem.indexOf(u8, json, "\"Body\":\"## Description\\n正文\"") != null);
        try t.expectError(error.InvalidGitHubList, formatListWrapperAlloc(t.allocator, "{}", key));
    }
    const empty = try formatListWrapperAlloc(t.allocator, "[]", "Issues");
    defer t.allocator.free(empty);
    try t.expectEqualStrings("{\"Issues\":[]}", empty);
}

pub fn detailJsonAlloc(a: Allocator, cwd: []const u8, kind: Kind, number: u32) ![]u8 {
    if (kind == .issue) {
        // Older GitHub Enterprise schemas may lack these connections. Keep the
        // normal issue view usable and report unavailable links separately.
        if (issueWithLinks(a, cwd, number)) |json| return json else |err| switch (err) {
            error.OutOfMemory => return err,
            else => {},
        }
    }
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
    if (v == .object) return rows(v.object, "nodes");
    return if (v == .array) v.array.items else &.{};
}

fn child(o: std.json.ObjectMap, name: []const u8) std.json.ObjectMap {
    const v = o.get(name) orelse return .empty;
    return if (v == .object) v.object else .empty;
}

// One request in the common case. Both connections have independent cursors.
const issueQuery =
    \\query($owner:String!,$name:String!,$number:Int!,$links:String,$events:String,$getLinks:Boolean!,$getEvents:Boolean!,$initial:Boolean!){
    \\ repository(owner:$owner,name:$name){nameWithOwner issue(number:$number){
    \\   number
    \\   ... @include(if:$initial) {
    \\     title body url state createdAt updatedAt author{login} labels(first:100){nodes{name}}
    \\     comments(first:100){nodes{id body url createdAt updatedAt authorAssociation author{login}}}
    \\   }
    \\   closedByPullRequestsReferences(first:100,after:$links,includeClosedPrs:true) @include(if:$getLinks){
    \\     nodes{...PR} pageInfo{hasNextPage endCursor}
    \\   }
    \\   timelineItems(first:100,after:$events,itemTypes:[CONNECTED_EVENT,DISCONNECTED_EVENT,CROSS_REFERENCED_EVENT]) @include(if:$getEvents){
    \\     nodes{__typename ...on CrossReferencedEvent{source{...PR}}
    \\       ...on ConnectedEvent{source{...PR} subject{...PR}} ...on DisconnectedEvent{source{...PR} subject{...PR}}}
    \\     pageInfo{hasNextPage endCursor}
    \\   }
    \\ }}
    \\}
    \\fragment PR on PullRequest{number title url state isDraft repository{nameWithOwner} author{login} headRefName baseRefName additions deletions changedFiles body}
;

const LinkedPR = struct {
    Number: i64,
    Title: []const u8,
    Author: []const u8,
    Body: []const u8,
    HeadRef: []const u8,
    BaseRef: []const u8,
    Additions: i64,
    Deletions: i64,
    ChangedFiles: i64,
    URL: []const u8,
    State: []const u8,
    IsDraft: bool,
    Repository: []const u8,
    Local: bool,
};

const Links = struct {
    items: std.ArrayList(LinkedPR) = .empty,
    referenced: std.StringHashMapUnmanaged(void) = .empty,

    fn add(self: *Links, a: Allocator, repo: []const u8, pr: std.json.ObjectMap, event: []const u8) !void {
        const url = strField(pr, "url");
        const number = intField(pr, "number");
        if (url.len == 0 or number <= 0) return; // an Issue, or a deleted/private source
        const unlink = std.mem.eql(u8, event, "DisconnectedEvent");
        if (event.len == 0 or std.mem.eql(u8, event, "CrossReferencedEvent")) try self.referenced.put(a, url, {});
        for (self.items.items, 0..) |it, i| {
            if (!std.mem.eql(u8, it.URL, url)) continue;
            if (unlink and !self.referenced.contains(url)) _ = self.items.orderedRemove(i);
            return;
        }
        if (unlink) return;
        const origin = strField(child(pr, "repository"), "nameWithOwner");
        try self.items.append(a, .{
            .Number = number,
            .URL = url,
            .Title = strField(pr, "title"),
            .Author = authorLogin(pr),
            .Body = strField(pr, "body"),
            .HeadRef = strField(pr, "headRefName"),
            .BaseRef = strField(pr, "baseRefName"),
            .Additions = intField(pr, "additions"),
            .Deletions = intField(pr, "deletions"),
            .ChangedFiles = intField(pr, "changedFiles"),
            .State = strField(pr, "state"),
            .IsDraft = boolField(pr, "isDraft"),
            .Repository = origin,
            .Local = origin.len != 0 and std.ascii.eqlIgnoreCase(origin, repo),
        });
    }

    fn collect(self: *Links, a: Allocator, repo: []const u8, issue: std.json.ObjectMap) !void {
        for (rows(issue, "closedByPullRequestsReferences")) |pr| {
            if (pr == .object) try self.add(a, repo, pr.object, "");
        }
        for (rows(issue, "timelineItems")) |ev| {
            if (ev != .object) continue;
            const kind = strField(ev.object, "__typename");
            try self.add(a, repo, child(ev.object, "source"), kind);
            try self.add(a, repo, child(ev.object, "subject"), kind);
        }
    }
};

fn nextCursor(o: std.json.ObjectMap, key: []const u8, previous: []const u8) ![]const u8 {
    const page = child(child(o, key), "pageInfo");
    if (!boolField(page, "hasNextPage")) return "";
    const cursor = strField(page, "endCursor");
    if (cursor.len == 0 or std.mem.eql(u8, cursor, previous)) return error.InvalidGitHubDetail;
    return cursor;
}

fn issueWithLinks(a: Allocator, cwd: []const u8, number: u32) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const arg = try std.fmt.allocPrint(temp, "number={d}", .{number});
    var result: ?std.json.ObjectMap = null;
    var links: Links = .{};
    var refs: []const u8 = "";
    var events: []const u8 = "";
    while (true) {
        const initial = result == null;
        const out = try workspace.runCommand(a, cwd, &.{
            "gh",                                                                                          "api",                                                                  "graphql",                                        "-f",                                                                                    "query=" ++ issueQuery,
            "-F",                                                                                          "owner={owner}",                                                        "-F",                                             "name={repo}",                                                                           "-F",
            arg,                                                                                           "-F",                                                                   if (initial) "initial=true" else "initial=false", "-F",                                                                                    if (initial or refs.len > 0) "getLinks=true" else "getLinks=false",
            "-F",                                                                                          if (initial or events.len > 0) "getEvents=true" else "getEvents=false", "-F",                                             if (refs.len == 0) "links=null" else try std.mem.concat(temp, u8, &.{ "links=", refs }), "-F",
            if (events.len == 0) "events=null" else try std.mem.concat(temp, u8, &.{ "events=", events }),
        });
        defer out.deinit(a);
        if (out.exit_code != 0) return error.GhFailed;
        const v = try std.json.parseFromSliceLeaky(std.json.Value, temp, out.stdout, .{ .allocate = .alloc_always });
        if (v != .object or v.object.contains("errors")) return error.InvalidGitHubDetail;
        const repo = child(child(v.object, "data"), "repository");
        const issue = child(repo, "issue");
        if (intField(issue, "number") != number) return error.InvalidGitHubDetail;
        if (initial) result = issue;
        try links.collect(temp, strField(repo, "nameWithOwner"), issue);
        refs = try nextCursor(issue, "closedByPullRequestsReferences", refs);
        events = try nextCursor(issue, "timelineItems", events);
        if (refs.len == 0 and events.len == 0) break;
    }
    return writeDetail(a, .issue, number, result.?, links.items.items);
}

fn field(js: *std.json.Stringify, name: []const u8, value: anytype) !void {
    try js.objectField(name);
    try js.write(value);
}

fn formatDetailAlloc(a: Allocator, kind: Kind, number: u32, raw: []const u8) ![]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    if (parsed.value != .object or intField(parsed.value.object, "number") != number) return error.InvalidGitHubDetail;
    return writeDetail(a, kind, number, parsed.value.object, null);
}

fn writeDetail(a: Allocator, kind: Kind, number: u32, o: std.json.ObjectMap, linked: ?[]const LinkedPR) ![]u8 {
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
    if (kind == .issue) try field(&js, "RelatedPRs", linked);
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

test "issue links deduplicate by repository, include merged and referenced PRs and respect disconnects" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"number":6,"closedByPullRequestsReferences":{"nodes":[{"number":10,"state":"MERGED","url":"https://github.com/a/b/pull/10","repository":{"nameWithOwner":"a/b"}}]},
        \\ "timelineItems":{"nodes":[
        \\ {"__typename":"CrossReferencedEvent","source":{"number":10,"url":"https://github.com/a/b/pull/10"}},
        \\ {"__typename":"CrossReferencedEvent","source":{"number":10,"url":"https://github.com/c/d/pull/10","repository":{"nameWithOwner":"c/d"}}},
        \\ {"__typename":"ConnectedEvent","subject":{"number":11,"url":"https://github.com/a/b/pull/11"}},
        \\ {"__typename":"DisconnectedEvent","subject":{"number":11,"url":"https://github.com/a/b/pull/11"}}
        \\ ],"pageInfo":{"hasNextPage":true,"endCursor":"next"}},"comments":{"nodes":[{"body":"Reply"}]}}
    , .{});
    var links: Links = .{};
    try links.collect(a, "A/B", v.object);
    try t.expectEqualStrings("next", try nextCursor(v.object, "timelineItems", ""));
    try t.expectError(error.InvalidGitHubDetail, nextCursor(v.object, "timelineItems", "next"));
    const wire = try writeDetail(a, .issue, 6, v.object, links.items.items);
    const body = try std.json.parseFromSliceLeaky(struct { RelatedPRs: []const LinkedPR, CommentsCount: i64 }, a, wire, .{ .ignore_unknown_fields = true });
    try t.expectEqual(1, body.CommentsCount);
    try t.expectEqual(2, body.RelatedPRs.len);
    try t.expect(body.RelatedPRs[0].Local and !body.RelatedPRs[1].Local);
    try t.expectEqualStrings("MERGED", body.RelatedPRs[0].State);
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
