//! Pure transforms for the GitHub panel and board sync: gh and GitHub API JSON in,
//! the PascalCase shapes of gui/src/app/protocol.zig out. Ported from the Go
//! reference internal/app/github_panel.go and internal/app/board.go.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

// ── Output shapes ────────────────────────────────────────────────────────────

pub const Check = struct {
    Name: []const u8 = "",
    Workflow: []const u8 = "",
    Status: []const u8 = "",
    Conclusion: []const u8 = "",
    DetailsURL: []const u8 = "",
    RunID: []const u8 = "",
    Summary: []const u8 = "",
    StartedAt: []const u8 = "",
    CompletedAt: []const u8 = "",
};

pub const Label = struct { Name: []const u8 = "", Color: []const u8 = "" };
pub const Reaction = struct { Content: []const u8 = "", Count: i64 = 0 };

pub const Comment = struct {
    ID: []const u8 = "",
    Author: []const u8 = "",
    Body: []const u8 = "",
    CreatedAt: []const u8 = "",
    UpdatedAt: []const u8 = "",
    URL: []const u8 = "",
    AuthorAssociation: []const u8 = "",
    Reactions: []const Reaction = &.{},
};

pub const Review = struct {
    ID: []const u8 = "",
    Author: []const u8 = "",
    State: []const u8 = "",
    Body: []const u8 = "",
    SubmittedAt: []const u8 = "",
    URL: []const u8 = "",
};

pub const ReviewThread = struct {
    ID: []const u8 = "",
    Path: []const u8 = "",
    Line: i64 = 0,
    OriginalLine: i64 = 0,
    DiffHunk: []const u8 = "",
    IsResolved: bool = false,
    IsOutdated: bool = false,
    Comments: []const Comment = &.{},
};

pub const PRFile = struct {
    Path: []const u8 = "",
    Additions: i64 = 0,
    Deletions: i64 = 0,
    Status: []const u8 = "",
};

pub const PRDetail = struct {
    Number: i64 = 0,
    Title: []const u8 = "",
    State: []const u8 = "",
    IsDraft: bool = false,
    Author: []const u8 = "",
    HeadRef: []const u8 = "",
    BaseRef: []const u8 = "",
    URL: []const u8 = "",
    CreatedAt: []const u8 = "",
    UpdatedAt: []const u8 = "",
    Additions: i64 = 0,
    Deletions: i64 = 0,
    ChangedFiles: i64 = 0,
    CommentsCount: i64 = 0,
    ReviewDecision: []const u8 = "",
    Mergeable: []const u8 = "",
    MergeStateStatus: []const u8 = "",
    Labels: []const []const u8 = &.{},
    CheckSummary: []const u8 = "none",
    CheckPassCount: i64 = 0,
    CheckFailCount: i64 = 0,
    CheckPendingCount: i64 = 0,
    IsCurrentBranch: bool = false,
    RepoSlug: []const u8 = "",
    CurrentBranch: []const u8 = "",
    Body: []const u8 = "",
    Reviewers: []const []const u8 = &.{},
    Checks: []const Check = &.{},
    Files: []const PRFile = &.{},
    Comments: []const Comment = &.{},
    Reviews: []const Review = &.{},
    ReviewThreads: []const ReviewThread = &.{},
};

pub const IssueDetail = struct {
    Number: i64 = 0,
    Title: []const u8 = "",
    State: []const u8 = "",
    Author: []const u8 = "",
    URL: []const u8 = "",
    CreatedAt: []const u8 = "",
    UpdatedAt: []const u8 = "",
    Labels: []const []const u8 = &.{},
    LabelDetails: []const Label = &.{},
    Assignees: []const []const u8 = &.{},
    CommentsCount: i64 = 0,
    RepoSlug: []const u8 = "",
    Body: []const u8 = "",
    Milestone: []const u8 = "",
    StateReason: []const u8 = "",
    ClosedAt: []const u8 = "",
    Reactions: []const Reaction = &.{},
    ViewerLogin: []const u8 = "",
    Comments: []const Comment = &.{},
};

/// One cached issue of the board (board.json issue_cache, BoardState.issues).
pub const BoardIssue = struct {
    number: i64 = 0,
    title: []const u8 = "",
    body: []const u8 = "",
    state: []const u8 = "",
    url: []const u8 = "",
    labels: []const []const u8 = &.{},
    updated_at: []const u8 = "",
};

pub const ActionResult = struct { OK: bool = true, Message: []const u8 = "" };
pub const CreateResult = struct { Number: i64 = 0, URL: []const u8 = "" };
pub const CheckLogResult = struct {
    RunID: []const u8 = "",
    CheckName: []const u8 = "",
    Log: []const u8 = "",
    Truncated: bool = false,
};

// ── JSON access helpers (null and missing read as empty) ─────────────────────

fn field(v: ?Value, key: []const u8) ?Value {
    const o = v orelse return null;
    if (o != .object) return null;
    const f = o.object.get(key) orelse return null;
    return if (f == .null) null else f;
}

fn path(v: ?Value, keys: []const []const u8) ?Value {
    var cur = v;
    for (keys) |k| cur = field(cur, k);
    return cur;
}

fn str(v: ?Value, key: []const u8) []const u8 {
    const f = field(v, key) orelse return "";
    return if (f == .string) f.string else "";
}

fn int(v: ?Value, key: []const u8) i64 {
    const f = field(v, key) orelse return 0;
    return switch (f) {
        .integer => |i| i,
        .float => |x| @intFromFloat(x),
        else => 0,
    };
}

fn flag(v: ?Value, key: []const u8) bool {
    const f = field(v, key) orelse return false;
    return f == .bool and f.bool;
}

fn items(v: ?Value) []const Value {
    const a = v orelse return &.{};
    return if (a == .array) a.array.items else &.{};
}

/// The "nodes" array of a GraphQL connection.
fn nodes(v: ?Value, key: []const u8) []const Value {
    return items(path(v, &.{ key, "nodes" }));
}

fn login(v: ?Value) []const u8 {
    return firstNonEmpty(&.{ str(field(v, "author"), "login"), "ghost" });
}

fn firstNonEmpty(vals: []const []const u8) []const u8 {
    for (vals) |v| {
        const t = std.mem.trim(u8, v, " \t\r\n");
        if (t.len > 0) return t;
    }
    return "";
}

fn upper(ar: Allocator, s: []const u8) ![]const u8 {
    return std.ascii.allocUpperString(ar, std.mem.trim(u8, s, " \t\r\n"));
}

fn lower(ar: Allocator, s: []const u8) ![]const u8 {
    return std.ascii.allocLowerString(ar, std.mem.trim(u8, s, " \t\r\n"));
}

fn parseValue(ar: Allocator, raw: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, ar, raw, .{}) catch error.GhBadJson;
}

fn stringify(a: Allocator, v: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(a, v, .{});
}

// ── Checks ───────────────────────────────────────────────────────────────────

pub const Bucket = enum { pass, fail, pending };

pub fn classifyCheck(status: []const u8, conclusion: []const u8) Bucket {
    const st = std.mem.trim(u8, status, " \t\r\n");
    const conc = std.mem.trim(u8, conclusion, " \t\r\n");
    if (st.len > 0 and !std.ascii.eqlIgnoreCase(st, "COMPLETED")) {
        if (std.ascii.eqlIgnoreCase(st, "SUCCESS")) return .pass;
        if (std.ascii.eqlIgnoreCase(st, "FAILURE") or std.ascii.eqlIgnoreCase(st, "ERROR")) return .fail;
        return .pending;
    }
    for ([_][]const u8{ "SUCCESS", "NEUTRAL", "SKIPPED" }) |c| {
        if (std.ascii.eqlIgnoreCase(conc, c)) return .pass;
    }
    for ([_][]const u8{ "FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE", "STALE", "ERROR" }) |c| {
        if (std.ascii.eqlIgnoreCase(conc, c)) return .fail;
    }
    return .pending;
}

pub const CheckCounts = struct {
    summary: []const u8 = "none",
    pass: i64 = 0,
    fail: i64 = 0,
    pending: i64 = 0,
};

pub fn summarizeChecks(checks: []const Check) CheckCounts {
    var c: CheckCounts = .{};
    for (checks) |ch| switch (classifyCheck(ch.Status, ch.Conclusion)) {
        .pass => c.pass += 1,
        .fail => c.fail += 1,
        .pending => c.pending += 1,
    };
    c.summary = if (c.fail > 0) "fail" else if (c.pending > 0) "pending" else if (c.pass > 0) "pass" else "none";
    return c;
}

fn checkRank(c: Check) u8 {
    return switch (classifyCheck(c.Status, c.Conclusion)) {
        .fail => 0,
        .pending => 1,
        .pass => 2,
    };
}

fn checkLess(_: void, x: Check, y: Check) bool {
    return checkRank(x) < checkRank(y);
}

/// The numeric run id in a GitHub Actions URL (".../actions/runs/123/job/4"), else "".
pub fn extractRunId(url: []const u8) []const u8 {
    const marker = "/actions/runs/";
    const at = std.mem.indexOf(u8, url, marker) orelse return "";
    const rest = url[at + marker.len ..];
    var n: usize = 0;
    while (n < rest.len and std.ascii.isDigit(rest[n])) n += 1;
    return rest[0..n];
}

/// Keeps the "@@" header and the last max_lines lines of a review diff hunk.
pub fn trimDiffHunkTail(ar: Allocator, hunk: []const u8, max_lines: usize) ![]const u8 {
    const norm = try std.mem.replaceOwned(u8, ar, hunk, "\r\n", "\n");
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, norm, '\n');
    while (it.next()) |l| try lines.append(ar, l);
    if (lines.items.len <= max_lines) return hunk;
    var body = lines.items;
    var header: []const u8 = "";
    var keep = max_lines;
    if (std.mem.startsWith(u8, body[0], "@@")) {
        header = body[0];
        body = body[1..];
        keep = @max(keep - 1, 1);
    }
    if (body.len > keep) body = body[body.len - keep ..];
    const tail = try std.mem.join(ar, "\n", body);
    return if (header.len > 0) std.fmt.allocPrint(ar, "{s}\n{s}", .{ header, tail }) else tail;
}

// ── PR detail (gh api graphql) ───────────────────────────────────────────────

/// GraphQL query of the PR detail. Variables: owner, name, number.
pub const pr_detail_query =
    \\query($owner: String!, $name: String!, $number: Int!) {
    \\  repository(owner: $owner, name: $name) {
    \\    pullRequest(number: $number) {
    \\      number title body state isDraft url createdAt updatedAt
    \\      additions deletions changedFiles headRefName baseRefName
    \\      mergeable mergeStateStatus reviewDecision
    \\      author { login }
    \\      labels(first: 20) { nodes { name } }
    \\      reviewRequests(first: 20) {
    \\        nodes { requestedReviewer { __typename ... on User { login } ... on Team { name } } }
    \\      }
    \\      files(first: 100) { nodes { path additions deletions changeType } }
    \\      comments(first: 100) {
    \\        nodes { id author { login } body createdAt updatedAt url authorAssociation }
    \\      }
    \\      reviews(first: 50) {
    \\        nodes { id author { login } state body submittedAt url }
    \\      }
    \\      reviewThreads(first: 50) {
    \\        nodes {
    \\          id path line originalLine isResolved isOutdated
    \\          comments(first: 30) {
    \\            nodes { id author { login } body diffHunk createdAt updatedAt url authorAssociation }
    \\          }
    \\        }
    \\      }
    \\      commits(last: 1) {
    \\        nodes { commit { statusCheckRollup { contexts(first: 80) { nodes {
    \\          __typename
    \\          ... on CheckRun {
    \\            name status conclusion detailsUrl startedAt completedAt title summary
    \\            checkSuite { workflowRun { databaseId workflow { name } } }
    \\          }
    \\          ... on StatusContext { context state targetUrl description createdAt }
    \\        } } } } }
    \\      }
    \\    }
    \\  }
    \\}
;

fn commentOf(n: Value) Comment {
    return .{
        .ID = str(n, "id"),
        .Author = login(n),
        .Body = str(n, "body"),
        .CreatedAt = str(n, "createdAt"),
        .UpdatedAt = str(n, "updatedAt"),
        .URL = str(n, "url"),
        .AuthorAssociation = str(n, "authorAssociation"),
    };
}

fn labelNames(ar: Allocator, list: []const Value) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (list) |l| {
        const name = str(l, "name");
        if (name.len > 0) try out.append(ar, name);
    }
    return out.items;
}

/// Builds the GitHubPRDetail JSON from the stdout of "gh api graphql".
pub fn prDetailAlloc(a: Allocator, raw: []const u8, slug: []const u8, branch: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const root = try parseValue(ar, raw);
    const pr = path(root, &.{ "data", "repository", "pullRequest" }) orelse {
        if (items(field(root, "errors")).len > 0) return error.GitHubApiError;
        return error.NotFound;
    };

    var reviewers: std.ArrayList([]const u8) = .empty;
    for (nodes(pr, "reviewRequests")) |rr| {
        const who = field(rr, "requestedReviewer");
        const name = firstNonEmpty(&.{ str(who, "login"), str(who, "name") });
        if (name.len > 0) try reviewers.append(ar, name);
    }

    var files: std.ArrayList(PRFile) = .empty;
    for (nodes(pr, "files")) |f| try files.append(ar, .{
        .Path = str(f, "path"),
        .Additions = int(f, "additions"),
        .Deletions = int(f, "deletions"),
        .Status = try lower(ar, str(f, "changeType")),
    });

    var comments: std.ArrayList(Comment) = .empty;
    for (nodes(pr, "comments")) |cm| try comments.append(ar, commentOf(cm));

    var reviews: std.ArrayList(Review) = .empty;
    for (nodes(pr, "reviews")) |rv| {
        // An empty COMMENTED review only wraps inline thread comments.
        if (std.ascii.eqlIgnoreCase(str(rv, "state"), "COMMENTED") and std.mem.trim(u8, str(rv, "body"), " \t\r\n").len == 0) continue;
        try reviews.append(ar, .{
            .ID = str(rv, "id"),
            .Author = login(rv),
            .State = try upper(ar, str(rv, "state")),
            .Body = str(rv, "body"),
            .SubmittedAt = str(rv, "submittedAt"),
            .URL = str(rv, "url"),
        });
    }

    var threads: std.ArrayList(ReviewThread) = .empty;
    for (nodes(pr, "reviewThreads")) |th| {
        var tc: std.ArrayList(Comment) = .empty;
        var hunk: []const u8 = "";
        for (nodes(th, "comments")) |c| {
            if (hunk.len == 0 and str(c, "diffHunk").len > 0) hunk = try trimDiffHunkTail(ar, str(c, "diffHunk"), 8);
            try tc.append(ar, commentOf(c));
        }
        try threads.append(ar, .{
            .ID = str(th, "id"),
            .Path = str(th, "path"),
            .Line = int(th, "line"),
            .OriginalLine = int(th, "originalLine"),
            .DiffHunk = hunk,
            .IsResolved = flag(th, "isResolved"),
            .IsOutdated = flag(th, "isOutdated"),
            .Comments = tc.items,
        });
    }

    var checks: std.ArrayList(Check) = .empty;
    const commits = nodes(pr, "commits");
    if (commits.len > 0) {
        const contexts = items(path(commits[0], &.{ "commit", "statusCheckRollup", "contexts", "nodes" }));
        for (contexts) |n| try checks.append(ar, try checkOf(ar, n));
    }
    std.mem.sort(Check, checks.items, {}, checkLess);
    const counts = summarizeChecks(checks.items);

    const head = str(pr, "headRefName");
    const detail: PRDetail = .{
        .Number = int(pr, "number"),
        .Title = str(pr, "title"),
        .State = try upper(ar, str(pr, "state")),
        .IsDraft = flag(pr, "isDraft"),
        .Author = login(pr),
        .HeadRef = head,
        .BaseRef = str(pr, "baseRefName"),
        .URL = str(pr, "url"),
        .CreatedAt = str(pr, "createdAt"),
        .UpdatedAt = str(pr, "updatedAt"),
        .Additions = int(pr, "additions"),
        .Deletions = int(pr, "deletions"),
        .ChangedFiles = int(pr, "changedFiles"),
        .CommentsCount = @intCast(comments.items.len + threads.items.len),
        .ReviewDecision = str(pr, "reviewDecision"),
        .Mergeable = str(pr, "mergeable"),
        .MergeStateStatus = str(pr, "mergeStateStatus"),
        .Labels = try labelNames(ar, nodes(pr, "labels")),
        .CheckSummary = counts.summary,
        .CheckPassCount = counts.pass,
        .CheckFailCount = counts.fail,
        .CheckPendingCount = counts.pending,
        .IsCurrentBranch = branch.len > 0 and std.ascii.eqlIgnoreCase(std.mem.trim(u8, head, " \t\r\n"), std.mem.trim(u8, branch, " \t\r\n")),
        .RepoSlug = slug,
        .CurrentBranch = branch,
        .Body = str(pr, "body"),
        .Reviewers = reviewers.items,
        .Checks = checks.items,
        .Files = files.items,
        .Comments = comments.items,
        .Reviews = reviews.items,
        .ReviewThreads = threads.items,
    };
    return stringify(a, detail);
}

fn checkOf(ar: Allocator, n: Value) !Check {
    if (std.ascii.eqlIgnoreCase(str(n, "__typename"), "StatusContext")) {
        const state = try upper(ar, str(n, "state"));
        return .{
            .Name = str(n, "context"),
            .Status = state,
            .Conclusion = state,
            .DetailsURL = str(n, "targetUrl"),
            .RunID = extractRunId(str(n, "targetUrl")),
            .Summary = str(n, "description"),
            .StartedAt = str(n, "createdAt"),
        };
    }
    const run = path(n, &.{ "checkSuite", "workflowRun" });
    const db_id = int(run, "databaseId");
    const run_id = if (db_id > 0) try std.fmt.allocPrint(ar, "{d}", .{db_id}) else extractRunId(str(n, "detailsUrl"));
    const title = std.mem.trim(u8, str(n, "title"), " \t\r\n");
    const extra = std.mem.trim(u8, str(n, "summary"), " \t\r\n");
    const summary = if (extra.len == 0 or std.mem.eql(u8, extra, title))
        title
    else if (title.len == 0)
        extra
    else
        try std.fmt.allocPrint(ar, "{s}\n{s}", .{ title, extra });
    return .{
        .Name = str(n, "name"),
        .Workflow = str(path(run, &.{"workflow"}), "name"),
        .Status = try upper(ar, str(n, "status")),
        .Conclusion = try upper(ar, str(n, "conclusion")),
        .DetailsURL = str(n, "detailsUrl"),
        .RunID = run_id,
        .Summary = summary,
        .StartedAt = str(n, "startedAt"),
        .CompletedAt = str(n, "completedAt"),
    };
}

// ── Issue detail (gh issue view --json) ──────────────────────────────────────

pub const issue_view_fields = "number,title,body,state,stateReason,closedAt,author,url,createdAt,updatedAt,labels,assignees,milestone,comments,reactionGroups";

fn reactionsOf(ar: Allocator, groups: []const Value) ![]const Reaction {
    var out: std.ArrayList(Reaction) = .empty;
    for (groups) |g| {
        const count = int(field(g, "users"), "totalCount");
        if (str(g, "content").len > 0 and count > 0) try out.append(ar, .{ .Content = str(g, "content"), .Count = count });
    }
    return out.items;
}

/// Builds the GitHubIssueDetail JSON from the stdout of "gh issue view --json".
pub fn issueDetailAlloc(a: Allocator, raw: []const u8, slug: []const u8, viewer: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const it = try parseValue(ar, raw);
    if (it != .object) return error.GhBadJson;

    var details: std.ArrayList(Label) = .empty;
    for (items(field(it, "labels"))) |l| {
        if (str(l, "name").len == 0) continue;
        try details.append(ar, .{ .Name = str(l, "name"), .Color = std.mem.trimStart(u8, std.mem.trim(u8, str(l, "color"), " \t\r\n"), "#") });
    }
    var assignees: std.ArrayList([]const u8) = .empty;
    for (items(field(it, "assignees"))) |p| {
        if (str(p, "login").len > 0) try assignees.append(ar, str(p, "login"));
    }
    var comments: std.ArrayList(Comment) = .empty;
    for (items(field(it, "comments"))) |cm| {
        var c = commentOf(cm);
        c.Reactions = try reactionsOf(ar, items(field(cm, "reactionGroups")));
        try comments.append(ar, c);
    }
    const detail: IssueDetail = .{
        .Number = int(it, "number"),
        .Title = str(it, "title"),
        .State = try lower(ar, str(it, "state")),
        .Author = login(it),
        .URL = str(it, "url"),
        .CreatedAt = str(it, "createdAt"),
        .UpdatedAt = str(it, "updatedAt"),
        .Labels = try labelNames(ar, items(field(it, "labels"))),
        .LabelDetails = details.items,
        .Assignees = assignees.items,
        .CommentsCount = @intCast(comments.items.len),
        .RepoSlug = slug,
        .Body = str(it, "body"),
        .Milestone = str(field(it, "milestone"), "title"),
        .StateReason = try upper(ar, str(it, "stateReason")),
        .ClosedAt = str(it, "closedAt"),
        .Reactions = try reactionsOf(ar, items(field(it, "reactionGroups"))),
        .ViewerLogin = viewer,
        .Comments = comments.items,
    };
    return stringify(a, detail);
}

// ── Board issues ─────────────────────────────────────────────────────────────

pub const board_issue_fields = "number,title,body,state,url,labels,updatedAt";

/// Board issues from "gh issue list --json" (rest = false) or from the public REST
/// API (rest = true, which also lists pull requests: those are skipped).
pub fn boardIssuesAlloc(ar: Allocator, raw: []const u8, rest: bool) ![]const BoardIssue {
    const root = try parseValue(ar, raw);
    if (root != .array) return error.GhBadJson;
    var out: std.ArrayList(BoardIssue) = .empty;
    for (root.array.items) |it| {
        if (rest and field(it, "pull_request") != null) continue;
        try out.append(ar, .{
            .number = int(it, "number"),
            .title = str(it, "title"),
            .body = str(it, "body"),
            .state = try lower(ar, str(it, "state")),
            .url = str(it, if (rest) "html_url" else "url"),
            .labels = try labelNames(ar, items(field(it, "labels"))),
            .updated_at = str(it, if (rest) "updated_at" else "updatedAt"),
        });
    }
    return out.items;
}

// ── Small command outputs ────────────────────────────────────────────────────

/// The URL and number of a new PR in the stdout of "gh pr create".
pub fn parseCreatedPr(out: []const u8) CreateResult {
    var url = std.mem.trim(u8, out, " \t\r\n");
    var lines = std.mem.splitScalar(u8, url, '\n');
    while (lines.next()) |line| {
        const l = std.mem.trim(u8, line, " \t\r");
        if (std.mem.indexOf(u8, l, "/pull/") != null) {
            url = l;
            break;
        }
    }
    var number: i64 = 0;
    if (std.mem.indexOf(u8, url, "/pull/")) |at| {
        const rest = url[at + "/pull/".len ..];
        var n: usize = 0;
        while (n < rest.len and std.ascii.isDigit(rest[n])) n += 1;
        number = std.fmt.parseInt(i64, rest[0..n], 10) catch 0;
    }
    return .{ .Number = number, .URL = url };
}

pub const max_log_bytes = 10_000;

/// The tail of a failed-job log. Drops the first partial line after a cut.
pub fn tailLog(out: []const u8) struct { text: []const u8, truncated: bool } {
    var text = std.mem.trim(u8, out, " \t\r\n");
    if (text.len <= max_log_bytes) return .{ .text = text, .truncated = false };
    text = text[text.len - max_log_bytes ..];
    if (std.mem.indexOfScalar(u8, text, '\n')) |nl| {
        if (nl < 200) text = text[nl + 1 ..];
    }
    return .{ .text = text, .truncated = true };
}

// ── Tests ────────────────────────────────────────────────────────────────────

const pr_fixture =
    \\{"data":{"repository":{"pullRequest":{
    \\ "number":42,"title":"Add PR & Issue dock","body":"## Summary\n- Adds **Markdown** preview",
    \\ "state":"OPEN","isDraft":false,"url":"https://github.com/acme/kephal/pull/42",
    \\ "additions":210,"deletions":15,"changedFiles":3,"headRefName":"feat/pr-dock","baseRefName":"main",
    \\ "mergeable":"MERGEABLE","mergeStateStatus":"UNSTABLE","reviewDecision":"CHANGES_REQUESTED",
    \\ "author":{"login":"bob"},
    \\ "labels":{"nodes":[{"name":"ui"},{"name":"github"}]},
    \\ "reviewRequests":{"nodes":[{"requestedReviewer":{"login":"carol"}},{"requestedReviewer":null}]},
    \\ "files":{"nodes":[{"path":"internal/ui/workspace.go","additions":120,"deletions":15,"changeType":"MODIFIED"},
    \\   {"path":"README.md","additions":90,"deletions":0,"changeType":"ADDED"}]},
    \\ "comments":{"nodes":[{"id":"IC_1","author":{"login":"alice"},"body":"Looks promising!","authorAssociation":"MEMBER"}]},
    \\ "reviews":{"nodes":[{"id":"RV_EMPTY","author":{"login":"carol"},"state":"COMMENTED","body":""},
    \\   {"id":"RV_1","author":{"login":"carol"},"state":"CHANGES_REQUESTED","body":"Please fix nil check."}]},
    \\ "reviewThreads":{"nodes":[{"id":"PRRT_1","path":"internal/ui/workspace.go","line":88,"originalLine":88,
    \\   "isResolved":false,"isOutdated":false,"comments":{"nodes":[{"id":"RC_1","author":null,
    \\   "body":"Guard against empty repo slug.","diffHunk":"@@ -80,4 +80,6 @@\nif slug == \"\" {}"}]}},
    \\   {"id":"PRRT_2","path":"a.go","line":null,"originalLine":3,"isResolved":true,"isOutdated":true,"comments":{"nodes":[]}}]},
    \\ "commits":{"nodes":[{"commit":{"statusCheckRollup":{"contexts":{"nodes":[
    \\   {"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS",
    \\    "detailsUrl":"https://github.com/acme/kephal/actions/runs/99901/job/1"},
    \\   {"__typename":"CheckRun","name":"go-test","status":"COMPLETED","conclusion":"FAILURE",
    \\    "detailsUrl":"https://github.com/acme/kephal/actions/runs/99902/job/2","title":"TestWorkspace failed",
    \\    "summary":"expected true, got false","checkSuite":{"workflowRun":{"databaseId":99902,"workflow":{"name":"CI"}}}},
    \\   {"__typename":"StatusContext","context":"deploy/preview","state":"PENDING","targetUrl":"https://preview.example.com"}
    \\ ]}}}}]}
    \\}}}}
;

test "prDetailAlloc maps the GraphQL PR detail like the Go panel" {
    const a = std.testing.allocator;
    const out = try prDetailAlloc(a, pr_fixture, "acme/kephal", "feat/pr-dock");
    defer a.free(out);
    const parsed = try std.json.parseFromSlice(PRDetail, a, out, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const d = parsed.value;
    const t = std.testing;
    try t.expectEqual(@as(i64, 42), d.Number);
    try t.expectEqualStrings("bob", d.Author);
    try t.expect(std.mem.indexOf(u8, d.Body, "**Markdown**") != null);
    try t.expect(d.IsCurrentBranch);
    try t.expectEqualStrings("acme/kephal", d.RepoSlug);
    try t.expectEqual(@as(usize, 2), d.Files.len);
    try t.expectEqualStrings("modified", d.Files[0].Status);
    try t.expectEqual(@as(usize, 1), d.Reviewers.len);
    // The empty COMMENTED wrapper review is dropped.
    try t.expectEqual(@as(usize, 1), d.Reviews.len);
    try t.expectEqualStrings("CHANGES_REQUESTED", d.Reviews[0].State);
    try t.expectEqual(@as(usize, 2), d.ReviewThreads.len);
    try t.expectEqualStrings("PRRT_1", d.ReviewThreads[0].ID);
    try t.expectEqual(@as(i64, 88), d.ReviewThreads[0].Line);
    try t.expectEqualStrings("ghost", d.ReviewThreads[0].Comments[0].Author);
    try t.expectEqual(@as(i64, 0), d.ReviewThreads[1].Line);
    try t.expectEqual(@as(i64, 3), d.CommentsCount);
    // Failing checks first, then pending, then passing.
    try t.expectEqual(@as(usize, 3), d.Checks.len);
    try t.expectEqualStrings("go-test", d.Checks[0].Name);
    try t.expectEqualStrings("99902", d.Checks[0].RunID);
    try t.expectEqualStrings("CI", d.Checks[0].Workflow);
    try t.expectEqualStrings("TestWorkspace failed\nexpected true, got false", d.Checks[0].Summary);
    try t.expectEqualStrings("deploy/preview", d.Checks[1].Name);
    try t.expectEqualStrings("build", d.Checks[2].Name);
    try t.expectEqualStrings("99901", d.Checks[2].RunID);
    try t.expectEqualStrings("fail", d.CheckSummary);
    try t.expectEqual(@as(i64, 1), d.CheckFailCount);
    try t.expectEqual(@as(i64, 1), d.CheckPendingCount);
    try t.expectEqual(@as(i64, 1), d.CheckPassCount);
}

test "prDetailAlloc reports a missing PR and API errors" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.NotFound, prDetailAlloc(a, "{\"data\":{\"repository\":{\"pullRequest\":null}}}", "o/r", ""));
    try std.testing.expectError(error.GitHubApiError, prDetailAlloc(a, "{\"data\":null,\"errors\":[{\"message\":\"x\"}]}", "o/r", ""));
    try std.testing.expectError(error.GhBadJson, prDetailAlloc(a, "not json", "o/r", ""));
}

test "issueDetailAlloc maps gh issue view output" {
    const a = std.testing.allocator;
    const raw =
        \\{"number":7,"title":"Markdown preview support","body":"# Need preview","state":"OPEN",
        \\ "stateReason":"reopened","author":{"login":"alice"},"url":"https://github.com/acme/kephal/issues/7",
        \\ "labels":[{"name":"feature","color":"#a2eeef"}],"assignees":[{"login":"bob"}],"milestone":{"title":"v1"},
        \\ "reactionGroups":[{"content":"THUMBS_UP","users":{"totalCount":2}},{"content":"HEART","users":{"totalCount":0}}],
        \\ "comments":[{"id":"IC_9","author":{"login":"bob"},"body":"On it","reactionGroups":[{"content":"ROCKET","users":{"totalCount":1}}]}]}
    ;
    const out = try issueDetailAlloc(a, raw, "acme/kephal", "alice");
    defer a.free(out);
    const parsed = try std.json.parseFromSlice(IssueDetail, a, out, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const d = parsed.value;
    const t = std.testing;
    try t.expectEqual(@as(i64, 7), d.Number);
    try t.expectEqualStrings("open", d.State);
    try t.expectEqualStrings("REOPENED", d.StateReason);
    try t.expectEqualStrings("a2eeef", d.LabelDetails[0].Color);
    try t.expectEqualStrings("bob", d.Assignees[0]);
    try t.expectEqualStrings("v1", d.Milestone);
    try t.expectEqual(@as(usize, 1), d.Reactions.len);
    try t.expectEqualStrings("On it", d.Comments[0].Body);
    try t.expectEqualStrings("ROCKET", d.Comments[0].Reactions[0].Content);
    try t.expectEqual(@as(i64, 1), d.CommentsCount);
    try t.expectEqualStrings("alice", d.ViewerLogin);
}

test "boardIssuesAlloc reads gh and REST issue lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const t = std.testing;
    const gh = try boardIssuesAlloc(ar, "[{\"number\":3,\"title\":\"Bug\",\"state\":\"OPEN\",\"url\":\"u3\",\"labels\":[{\"name\":\"bug\"}],\"updatedAt\":\"2026-01-01T00:00:00Z\"}]", false);
    try t.expectEqual(@as(usize, 1), gh.len);
    try t.expectEqualStrings("open", gh[0].state);
    try t.expectEqualStrings("bug", gh[0].labels[0]);
    try t.expectEqualStrings("2026-01-01T00:00:00Z", gh[0].updated_at);
    const rest = try boardIssuesAlloc(ar, "[{\"number\":4,\"title\":\"PR\",\"pull_request\":{\"url\":\"x\"}},{\"number\":5,\"title\":\"Issue\",\"state\":\"open\",\"html_url\":\"h5\",\"body\":null,\"pull_request\":null}]", true);
    try t.expectEqual(@as(usize, 1), rest.len);
    try t.expectEqual(@as(i64, 5), rest[0].number);
    try t.expectEqualStrings("h5", rest[0].url);
    try t.expectError(error.GhBadJson, boardIssuesAlloc(ar, "{}", false));
}

test "small gh output helpers" {
    const t = std.testing;
    try t.expectEqualStrings("99902", extractRunId("https://github.com/o/r/actions/runs/99902/job/2"));
    try t.expectEqualStrings("", extractRunId("https://preview.example.com"));
    const c = parseCreatedPr("Creating pull request...\nhttps://github.com/acme/kephal/pull/77\n");
    try t.expectEqual(@as(i64, 77), c.Number);
    try t.expectEqualStrings("https://github.com/acme/kephal/pull/77", c.URL);
    try t.expectEqual(Bucket.pending, classifyCheck("IN_PROGRESS", ""));
    try t.expectEqual(Bucket.fail, classifyCheck("COMPLETED", "timed_out"));
    try t.expectEqual(Bucket.pass, classifyCheck("", "SKIPPED"));
    try t.expectEqualStrings("none", summarizeChecks(&.{}).summary);

    var big: [12_000]u8 = undefined;
    @memset(&big, 'x');
    big[2005] = '\n';
    const tail = tailLog(&big);
    try t.expect(tail.truncated);
    try t.expectEqual(@as(usize, max_log_bytes - 6), tail.text.len);
    try t.expect(!tailLog("short\n").truncated);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const hunk = try trimDiffHunkTail(arena.allocator(), "@@ -1,9 +1,9 @@\n1\n2\n3\n4\n5\n6\n7\n8\n9", 4);
    try t.expectEqualStrings("@@ -1,9 +1,9 @@\n7\n8\n9", hunk);
    try t.expectEqualStrings("a\nb", try trimDiffHunkTail(arena.allocator(), "a\nb", 8));
}
