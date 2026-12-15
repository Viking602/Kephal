//! PR and issue lists of the GitHub panel (github.pr.list, github.issue.list).
//! Pure transforms from gh / GitHub REST JSON to the PascalCase shapes the GUI
//! reads. Ported from the Go reference internal/app/github_panel.go
//! (githubPRList, githubIssueList, normalizePRStateFilter, normalizeIssueStateFilter).
const std = @import("std");
const panel = @import("panel.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// gh fields of "gh pr list --json". Go asks for the same set; "body" is extra
/// because the GUI search also matches the list body.
pub const pr_fields = "number,title,body,state,isDraft,author,headRefName,baseRefName,url,updatedAt,createdAt,additions,deletions,changedFiles,comments,reviewDecision,mergeable,mergeStateStatus,labels,statusCheckRollup";
/// gh fields of "gh issue list --json" (Go set plus "body", see pr_fields).
pub const issue_fields = "number,title,body,state,author,url,updatedAt,createdAt,labels,assignees,comments";

/// State filter of the PR list: closed, merged or all; anything else is open.
pub fn prState(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    for ([_][]const u8{ "closed", "merged", "all" }) |k| if (std.ascii.eqlIgnoreCase(t, k)) return k;
    return "open";
}

/// State filter of the issue list: closed or all; anything else is open.
pub fn issueState(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    for ([_][]const u8{ "closed", "all" }) |k| if (std.ascii.eqlIgnoreCase(t, k)) return k;
    return "open";
}

/// List size: 1..60, else 30 (Go).
pub fn limit(n: i64) i64 {
    return if (n <= 0 or n > 60) 30 else n;
}

/// Result fields that do not come from the list itself.
pub const Meta = struct {
    repo_slug: []const u8 = "",
    current_branch: []const u8 = "",
    viewer_login: []const u8 = "",
    gh_available: bool = false,
    gh_authenticated: bool = false,
    auth_error: []const u8 = "",
};

pub const PrSummary = struct {
    Number: i64 = 0,
    Title: []const u8 = "",
    Body: []const u8 = "",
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
};

pub const PrListResult = struct {
    RepoSlug: []const u8 = "",
    CurrentBranch: []const u8 = "",
    GHAvailable: bool = false,
    GHAuthenticated: bool = false,
    AuthError: []const u8 = "",
    PRs: []const PrSummary = &.{},
};

pub const LabelDetail = struct { Name: []const u8 = "", Color: []const u8 = "" };

pub const IssueSummary = struct {
    Number: i64 = 0,
    Title: []const u8 = "",
    Body: []const u8 = "",
    State: []const u8 = "",
    Author: []const u8 = "",
    URL: []const u8 = "",
    CreatedAt: []const u8 = "",
    UpdatedAt: []const u8 = "",
    Labels: []const []const u8 = &.{},
    LabelDetails: []const LabelDetail = &.{},
    Assignees: []const []const u8 = &.{},
    CommentsCount: i64 = 0,
};

pub const IssueListResult = struct {
    RepoSlug: []const u8 = "",
    ViewerLogin: []const u8 = "",
    GHAvailable: bool = false,
    GHAuthenticated: bool = false,
    AuthError: []const u8 = "",
    Issues: []const IssueSummary = &.{},
};

fn field(v: Value, key: []const u8) Value {
    if (v != .object) return .null;
    return v.object.get(key) orelse .null;
}

fn str(v: Value, key: []const u8) []const u8 {
    const f = field(v, key);
    return if (f == .string) f.string else "";
}

fn int(v: Value, key: []const u8) i64 {
    return switch (field(v, key)) {
        .integer => |n| n,
        .float => |f| if (std.math.isFinite(f)) @intFromFloat(f) else 0,
        else => 0,
    };
}

fn items(v: Value) []const Value {
    return if (v == .array) v.array.items else &.{};
}

fn lowerAlloc(a: Allocator, s: []const u8) ![]u8 {
    return std.ascii.allocLowerString(a, s);
}

/// Login strings of an array of {login} objects; empty logins are skipped.
fn logins(a: Allocator, v: Value) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (items(v)) |it| {
        const l = str(it, "login");
        if (l.len > 0) try out.append(a, l);
    }
    return out.items;
}

/// Builds the github.pr.list reply from "gh pr list --json" output (null: no list).
/// The PR of the current branch moves to the top; the others keep the GitHub order.
/// The arena `a` owns the result.
pub fn prListAlloc(a: Allocator, meta: Meta, gh_json: ?[]const u8) !PrListResult {
    var res: PrListResult = .{
        .RepoSlug = meta.repo_slug,
        .CurrentBranch = meta.current_branch,
        .GHAvailable = meta.gh_available,
        .GHAuthenticated = meta.gh_authenticated,
        .AuthError = meta.auth_error,
    };
    const raw = gh_json orelse return res;
    const root = std.json.parseFromSliceLeaky(Value, a, raw, .{}) catch return error.GhBadJson;
    if (root != .array) return error.GhBadJson;
    const branch = std.mem.trim(u8, meta.current_branch, " \t\r\n");
    var current: std.ArrayList(PrSummary) = .empty;
    var rest: std.ArrayList(PrSummary) = .empty;
    for (root.array.items) |it| {
        if (it != .object) continue;
        var labels: std.ArrayList([]const u8) = .empty;
        for (items(field(it, "labels"))) |l| {
            const n = str(l, "name");
            if (n.len > 0) try labels.append(a, n);
        }
        // A StatusContext (or a rollup entry with only "state") carries its result in "state".
        var checks: std.ArrayList(panel.Check) = .empty;
        for (items(field(it, "statusCheckRollup"))) |sc| {
            var st = str(sc, "status");
            var conc = str(sc, "conclusion");
            if (std.ascii.eqlIgnoreCase(str(sc, "__typename"), "StatusContext") or (st.len == 0 and str(sc, "state").len > 0)) {
                st = str(sc, "state");
                conc = st;
            }
            const name = str(sc, "name");
            try checks.append(a, .{ .Name = if (name.len > 0) name else str(sc, "context"), .Status = st, .Conclusion = conc });
        }
        const counts = panel.summarizeChecks(checks.items);
        const head = str(it, "headRefName");
        const is_current = branch.len > 0 and std.ascii.eqlIgnoreCase(std.mem.trim(u8, head, " \t\r\n"), branch);
        const author = field(it, "author");
        const pr: PrSummary = .{
            .Number = int(it, "number"),
            .Title = str(it, "title"),
            .Body = str(it, "body"),
            .State = try std.ascii.allocUpperString(a, str(it, "state")),
            .IsDraft = field(it, "isDraft") == .bool and field(it, "isDraft").bool,
            .Author = if (author == .string) author.string else str(author, "login"),
            .HeadRef = head,
            .BaseRef = str(it, "baseRefName"),
            .URL = str(it, "url"),
            .CreatedAt = str(it, "createdAt"),
            .UpdatedAt = str(it, "updatedAt"),
            .Additions = int(it, "additions"),
            .Deletions = int(it, "deletions"),
            .ChangedFiles = int(it, "changedFiles"),
            .CommentsCount = @intCast(items(field(it, "comments")).len),
            .ReviewDecision = str(it, "reviewDecision"),
            .Mergeable = str(it, "mergeable"),
            .MergeStateStatus = str(it, "mergeStateStatus"),
            .Labels = labels.items,
            .CheckSummary = counts.summary,
            .CheckPassCount = counts.pass,
            .CheckFailCount = counts.fail,
            .CheckPendingCount = counts.pending,
            .IsCurrentBranch = is_current,
        };
        try (if (is_current) &current else &rest).append(a, pr);
    }
    try current.appendSlice(a, rest.items);
    res.PRs = current.items;
    return res;
}

/// Builds the github.issue.list reply from "gh issue list --json" output
/// (rest = false) or from the public REST API (rest = true, pull requests are
/// skipped). null: no list. The arena `a` owns the result.
pub fn issueListAlloc(a: Allocator, meta: Meta, raw_json: ?[]const u8, rest: bool) !IssueListResult {
    var res: IssueListResult = .{
        .RepoSlug = meta.repo_slug,
        .ViewerLogin = meta.viewer_login,
        .GHAvailable = meta.gh_available,
        .GHAuthenticated = meta.gh_authenticated,
        .AuthError = meta.auth_error,
    };
    const raw = raw_json orelse return res;
    const root = std.json.parseFromSliceLeaky(Value, a, raw, .{}) catch return error.GhBadJson;
    if (root != .array) return error.GhBadJson;
    var out: std.ArrayList(IssueSummary) = .empty;
    for (root.array.items) |it| {
        if (it != .object) continue;
        if (rest and field(it, "pull_request") != .null) continue;
        var labels: std.ArrayList([]const u8) = .empty;
        var details: std.ArrayList(LabelDetail) = .empty;
        for (items(field(it, "labels"))) |l| {
            const n = str(l, "name");
            if (n.len == 0) continue;
            try labels.append(a, n);
            try details.append(a, .{ .Name = n, .Color = std.mem.trimStart(u8, std.mem.trim(u8, str(l, "color"), " \t\r\n"), "#") });
        }
        const author = field(it, if (rest) "user" else "author");
        try out.append(a, .{
            .Number = int(it, "number"),
            .Title = str(it, "title"),
            .Body = str(it, "body"),
            .State = try lowerAlloc(a, str(it, "state")),
            .Author = if (author == .string) author.string else str(author, "login"),
            .URL = str(it, if (rest) "html_url" else "url"),
            .CreatedAt = str(it, if (rest) "created_at" else "createdAt"),
            .UpdatedAt = str(it, if (rest) "updated_at" else "updatedAt"),
            .Labels = labels.items,
            .LabelDetails = details.items,
            .Assignees = try logins(a, field(it, "assignees")),
            .CommentsCount = if (rest) int(it, "comments") else @intCast(items(field(it, "comments")).len),
        });
    }
    res.Issues = out.items;
    return res;
}

/// JSON text of a list reply, owned by `a`.
pub fn jsonAlloc(a: Allocator, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}

test "PR list pins the current branch first, keeps GitHub order and summarizes checks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw =
        \\[{"number":3,"title":"Three","state":"open","headRefName":"other","author":{"login":"a"},"comments":[{},{}],
        \\  "labels":[{"name":"bug"},{"name":""}],"statusCheckRollup":[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]},
        \\ {"number":2,"title":"Two","state":"open","headRefName":" Feat/X ","isDraft":true,
        \\  "statusCheckRollup":[{"__typename":"StatusContext","context":"deploy","state":"PENDING"},{"name":"t","status":"COMPLETED","conclusion":"SUCCESS"}]},
        \\ {"number":1,"title":"One","state":"merged","headRefName":"x","author":null,"reviewDecision":null}]
    ;
    const res = try prListAlloc(a, .{ .repo_slug = "acme/k", .current_branch = "feat/x", .gh_available = true, .gh_authenticated = true }, raw);
    try std.testing.expectEqual(@as(usize, 3), res.PRs.len);
    try std.testing.expectEqual(@as(i64, 2), res.PRs[0].Number);
    try std.testing.expect(res.PRs[0].IsCurrentBranch and res.PRs[0].IsDraft);
    try std.testing.expectEqualStrings("pending", res.PRs[0].CheckSummary);
    try std.testing.expectEqual(@as(i64, 1), res.PRs[0].CheckPassCount);
    try std.testing.expectEqual(@as(i64, 1), res.PRs[0].CheckPendingCount);
    try std.testing.expectEqual(@as(i64, 3), res.PRs[1].Number);
    try std.testing.expectEqualStrings("fail", res.PRs[1].CheckSummary);
    try std.testing.expectEqualStrings("OPEN", res.PRs[1].State);
    try std.testing.expectEqual(@as(i64, 2), res.PRs[1].CommentsCount);
    try std.testing.expectEqual(@as(usize, 1), res.PRs[1].Labels.len);
    try std.testing.expectEqual(@as(i64, 1), res.PRs[2].Number);
    try std.testing.expectEqualStrings("none", res.PRs[2].CheckSummary);
    try std.testing.expectEqualStrings("MERGED", res.PRs[2].State);
    const text = try jsonAlloc(a, res);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"RepoSlug\":\"acme/k\",\"CurrentBranch\":\"feat/x\",\"GHAvailable\":true,\"GHAuthenticated\":true") != null);
    // Without a list (no gh, no repo) the reply still carries an empty PRs array.
    const empty = try jsonAlloc(a, try prListAlloc(a, .{ .auth_error = "no gh" }, null));
    try std.testing.expect(std.mem.indexOf(u8, empty, "\"AuthError\":\"no gh\",\"PRs\":[]") != null);
    try std.testing.expectError(error.GhBadJson, prListAlloc(a, .{}, "{}"));
}

test "issue list reads gh and REST shapes, skips REST pull requests and strips label colors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const gh_raw =
        \\[{"number":7,"title":"Bug","state":"OPEN","author":{"login":"u"},"url":"https://x/7","labels":[{"name":"p1","color":"#ff0000"}],
        \\  "assignees":[{"login":"me"},{"login":""}],"comments":[{}]}]
    ;
    const g = try issueListAlloc(a, .{ .viewer_login = "me", .gh_available = true, .gh_authenticated = true }, gh_raw, false);
    try std.testing.expectEqual(@as(usize, 1), g.Issues.len);
    try std.testing.expectEqualStrings("open", g.Issues[0].State);
    try std.testing.expectEqualStrings("ff0000", g.Issues[0].LabelDetails[0].Color);
    try std.testing.expectEqual(@as(usize, 1), g.Issues[0].Assignees.len);
    try std.testing.expectEqual(@as(i64, 1), g.Issues[0].CommentsCount);
    try std.testing.expectEqualStrings("me", g.ViewerLogin);
    const rest_raw =
        \\[{"number":9,"title":"PR","state":"open","pull_request":{"url":"u"}},
        \\ {"number":8,"title":"Issue","state":"closed","html_url":"https://x/8","user":{"login":"v"},"comments":4,"updated_at":"2026-01-01T00:00:00Z"}]
    ;
    const r = try issueListAlloc(a, .{}, rest_raw, true);
    try std.testing.expectEqual(@as(usize, 1), r.Issues.len);
    try std.testing.expectEqual(@as(i64, 8), r.Issues[0].Number);
    try std.testing.expectEqualStrings("v", r.Issues[0].Author);
    try std.testing.expectEqualStrings("https://x/8", r.Issues[0].URL);
    try std.testing.expectEqual(@as(i64, 4), r.Issues[0].CommentsCount);
    try std.testing.expectEqualStrings("2026-01-01T00:00:00Z", r.Issues[0].UpdatedAt);
}

test "list filters follow Go: state names and a 1..60 limit" {
    try std.testing.expectEqualStrings("open", prState(""));
    try std.testing.expectEqualStrings("merged", prState(" Merged "));
    try std.testing.expectEqualStrings("open", issueState("merged"));
    try std.testing.expectEqualStrings("all", issueState("ALL"));
    try std.testing.expectEqual(@as(i64, 30), limit(0));
    try std.testing.expectEqual(@as(i64, 30), limit(61));
    try std.testing.expectEqual(@as(i64, 60), limit(60));
}
