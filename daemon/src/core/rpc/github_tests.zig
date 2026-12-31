//! Tests of the github.* methods and board.sync_github through the real dispatch
//! path. A fake gh shell script records its arguments and prints canned JSON. A
//! loopback HTTP server stands in for the GitHub REST API. No test uses the network.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const actor = @import("../actor.zig");
const Daemon = actor.Daemon;
const Subsystems = @import("../router.zig").Subsystems;
const http = @import("../../net/http.zig");
const workspace = @import("../../workspace/workspace.zig");
const gh = @import("../../github/gh.zig");
const github_rpc = @import("github.zig");
const err_detail = @import("err_detail.zig");
const Allocator = std.mem.Allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const pr_json =
    \\{"data":{"repository":{"pullRequest":{"number":42,"title":"Add dock","body":"Body text","state":"OPEN",
    \\"headRefName":"feat/pr-dock","baseRefName":"main","author":{"login":"bob"},
    \\"reviewThreads":{"nodes":[{"id":"PRRT_1","path":"a.go","line":3,"comments":{"nodes":[{"id":"RC_1","body":"Fix"}]}}]},
    \\"commits":{"nodes":[{"commit":{"statusCheckRollup":{"contexts":{"nodes":[
    \\{"__typename":"CheckRun","name":"go-test","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://github.com/acme/kephal/actions/runs/99902/job/2"}]}}}}]}}}}}
;

const issue_json =
    \\{"number":7,"title":"Markdown preview","body":"Need preview","state":"OPEN","author":{"login":"alice"},
    \\"comments":[{"id":"IC_1","author":{"login":"bob"},"body":"On it"}]}
;

const issues_json =
    \\[{"number":3,"title":"Crash on start","body":"Stack trace","state":"OPEN","url":"https://github.com/acme/kephal/issues/3","labels":[{"name":"bug"}],"updatedAt":"2026-01-02T00:00:00Z"}]
;

/// "gh pr list" output: the PR of the current branch (feat/pr-dock) is second.
const prs_json =
    \\[{"number":12,"title":"Other","state":"OPEN","headRefName":"other","author":{"login":"a"},"labels":[],"statusCheckRollup":[]},
    \\ {"number":42,"title":"Add dock","state":"OPEN","headRefName":"feat/pr-dock","author":{"login":"bob"},"comments":[{}],
    \\  "statusCheckRollup":[{"__typename":"CheckRun","name":"go-test","status":"COMPLETED","conclusion":"FAILURE"}]}]
;

/// gh stand-in. It logs "$*" and answers by subcommand. A file named "fail-issue-list"
/// makes "gh issue list" fail; a body with "denied" fails like a missing login.
const fake_gh =
    \\#!/bin/sh
    \\dir=$(dirname "$0")
    \\printf '%s\n' "$*" >> "$dir/gh.log"
    \\case "$*" in *denied*) echo "HTTP 401: Bad credentials" >&2; exit 1;; esac
    \\case "$1 $2" in
    \\  "api graphql") case "$*" in
    \\    *pullRequest\(number*) cat "$dir/pr.json" ;;
    \\    *issue\(number*number=3*) echo '{"data":{"repository":{"nameWithOwner":"acme/kephal","issue":{"number":3,"body":"Full issue","comments":{"nodes":[{"body":"Reply"}]},"closedByPullRequestsReferences":{"nodes":[{"number":42,"url":"https://github.com/acme/kephal/pull/42"}]}}}}}' ;;
    \\    *) echo '{"data":{}}' ;;
    \\  esac ;;
    \\  "api user") echo octocat ;;
    \\  "pr create") echo "https://github.com/acme/kephal/pull/77" ;;
    \\  "run view") i=0; while [ $i -lt 1200 ]; do echo "FAIL: TestFoo"; i=$((i+1)); done ;;
    \\  "issue view") cat "$dir/issue.json" ;;
    \\  "pr view") echo '{"number":42,"title":"Add dock","headRefName":"feat/pr-dock"}' ;;
    \\  "pr list") [ -e "$dir/unauth-pr-list" ] && { echo "To get started with GitHub CLI, please run:  gh auth login" >&2; exit 4; }; cat "$dir/prs.json" ;;
    \\  "issue list") [ -e "$dir/fail-issue-list" ] && { echo "boom" >&2; exit 1; }; cat "$dir/issues.json" ;;
    \\esac
    \\exit 0
;

const Env = struct {
    a: Allocator,
    root: []u8,
    data: []u8,
    repo: []u8,
    d: *Daemon,
    subs: *Subsystems,
    project_id: []u8,

    fn create(a: Allocator) !*Env {
        var raw: [8]u8 = undefined;
        io().randomSecure(&raw) catch @memset(&raw, 0x5a);
        const root = try std.fmt.allocPrint(a, "/tmp/kephal-github-test-{s}", .{std.fmt.bytesToHex(raw, .lower)});
        errdefer a.free(root);
        const cwd = std.Io.Dir.cwd();
        const data = try std.fs.path.join(a, &.{ root, "data" });
        errdefer a.free(data);
        const repo = try std.fs.path.join(a, &.{ root, "repo" });
        errdefer a.free(repo);
        try cwd.createDirPath(io(), data);
        try cwd.createDirPath(io(), repo);
        try git(a, repo, &.{ "git", "init", "-q" });
        try git(a, repo, &.{ "git", "symbolic-ref", "HEAD", "refs/heads/feat/pr-dock" });
        try git(a, repo, &.{ "git", "remote", "add", "origin", "git@github.com:acme/kephal.git" });

        const bin = try std.fs.path.join(a, &.{ root, "gh" });
        defer a.free(bin);
        try cwd.writeFile(io(), .{ .sub_path = bin, .data = fake_gh });
        try git(a, root, &.{ "chmod", "755", bin });
        for ([_][2][]const u8{ .{ "pr.json", pr_json }, .{ "issue.json", issue_json }, .{ "issues.json", issues_json }, .{ "prs.json", prs_json } }) |f| {
            const p = try std.fs.path.join(a, &.{ root, f[0] });
            defer a.free(p);
            try cwd.writeFile(io(), .{ .sub_path = p, .data = f[1] });
        }
        gh.bin_override = try a.dupe(u8, bin);

        const d = try Daemon.init(a, data, "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
        errdefer d.deinit();
        const subs = try Subsystems.init(a, "0.2.0-zig", data, "", &d.store);
        errdefer subs.deinit();
        subs.attach(d);

        const env = try a.create(Env);
        env.* = .{ .a = a, .root = root, .data = data, .repo = repo, .d = d, .subs = subs, .project_id = &.{} };
        env.project_id = try env.openProject(repo, "Kephal");
        return env;
    }

    fn destroy(env: *Env) void {
        const a = env.a;
        a.free(gh.bin_override.?);
        gh.bin_override = null;
        env.subs.deinit();
        env.d.deinit();
        std.Io.Dir.cwd().deleteTree(io(), env.root) catch {};
        a.free(env.project_id);
        a.free(env.root);
        a.free(env.data);
        a.free(env.repo);
        a.destroy(env);
    }

    fn openProject(env: *Env, path: []const u8, name: []const u8) ![]u8 {
        const params = try std.json.Stringify.valueAlloc(env.a, .{ .Path = path, .Name = name }, .{});
        defer env.a.free(params);
        const res = try env.d.dispatchRpc("project.open", "", params, false);
        defer res.deinit(env.a);
        const p = try shared.protocol.parse(shared.protocol.Project, env.a, res.body);
        defer p.deinit();
        return env.a.dupe(u8, p.value.ID);
    }

    /// One RPC with the project id added. The caller frees the reply.
    fn call(env: *Env, method: []const u8, comptime fmt: []const u8, args: anytype) ![]u8 {
        const extra = try std.fmt.allocPrint(env.a, fmt, args);
        defer env.a.free(extra);
        const params = try std.fmt.allocPrint(env.a, "{{\"ProjectID\":\"{s}\"{s}{s}}}", .{ env.project_id, if (extra.len > 0) "," else "", extra });
        defer env.a.free(params);
        const res = try env.d.dispatchRpc(method, "", params, false);
        defer res.deinit(env.a);
        return env.a.dupe(u8, res.body);
    }

    fn expectReply(env: *Env, method: []const u8, comptime fmt: []const u8, args: anytype, needles: []const []const u8) !void {
        const body = try env.call(method, fmt, args);
        defer env.a.free(body);
        for (needles) |n| if (std.mem.indexOf(u8, body, n) == null) {
            std.debug.print("{s} reply has no {s}: {s}\n", .{ method, n, body });
            return error.TestUnexpectedReply;
        };
    }

    /// The gh argument log since the last call. Clears the log.
    fn takeLog(env: *Env) ![]u8 {
        const p = try std.fs.path.join(env.a, &.{ env.root, "gh.log" });
        defer env.a.free(p);
        const raw = std.Io.Dir.cwd().readFileAlloc(io(), p, env.a, .limited(1 << 20)) catch |e| switch (e) {
            error.FileNotFound => return env.a.dupe(u8, ""),
            else => return e,
        };
        std.Io.Dir.cwd().deleteFile(io(), p) catch {};
        return raw;
    }

    fn expectLog(env: *Env, needles: []const []const u8) !void {
        const log = try env.takeLog();
        defer env.a.free(log);
        for (needles) |n| if (std.mem.indexOf(u8, log, n) == null) {
            std.debug.print("gh log has no {s}: {s}\n", .{ n, log });
            return error.TestUnexpectedGhCall;
        };
    }
};

fn git(a: Allocator, dir: []const u8, argv: []const []const u8) !void {
    const out = try workspace.runCommand(a, dir, argv);
    defer out.deinit(a);
    if (out.exit_code != 0) {
        std.debug.print("{s} failed: {s}\n", .{ argv[0], out.stderr });
        return error.TestSetupFailed;
    }
}

test "github PR methods call gh with the repo of the project" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const env = try Env.create(std.testing.allocator);
    defer env.destroy();

    try env.expectReply("github.pr.comment", "\"Number\":42,\"Body\":\" Fixed! \"", .{}, &.{"\"OK\":true"});
    try env.expectLog(&.{"pr comment 42 -R acme/kephal --body=Fixed!"});
    try env.expectReply("github.pr.comment", "\"Number\":42,\"Body\":\"Done\",\"ReplyThreadID\":\"PRRT_1\"", .{}, &.{"\"OK\":true"});
    try env.expectLog(&.{ "addPullRequestReviewThreadReply", "threadId=PRRT_1", "body=Done" });
    try env.expectReply("github.pr.resolve_thread", "\"ReviewThreadID\":\"PRRT_1\",\"Resolve\":true", .{}, &.{"\"OK\":true"});
    try env.expectLog(&.{ "resolveReviewThread", "threadId=PRRT_1" });

    try env.expectReply("github.pr.review", "\"Number\":42,\"Event\":\"APPROVE\"", .{}, &.{"\"OK\":true"});
    try env.expectLog(&.{"pr review 42 -R acme/kephal --approve"});
    try env.expectReply("github.pr.review", "\"Number\":42,\"Event\":\"REQUEST_CHANGES\",\"Body\":\"Add a test\"", .{}, &.{"\"OK\":true"});
    try env.expectLog(&.{"pr review 42 -R acme/kephal --request-changes --body=Add a test"});

    try env.expectReply("github.pr.merge", "\"Number\":42,\"Method\":\"squash\",\"DeleteBranch\":true", .{}, &.{"\"OK\":true"});
    try env.expectLog(&.{"pr merge 42 -R acme/kephal --squash --delete-branch"});
    try env.expectReply("github.pr.action", "\"Number\":42,\"Action\":\"draft\"", .{}, &.{"\"OK\":true"});
    try env.expectLog(&.{"pr ready --undo 42 -R acme/kephal"});
    try env.expectReply("github.pr.action", "\"Number\":42,\"Action\":\"close\"", .{}, &.{"\"OK\":true"});
    try env.expectLog(&.{"pr close 42 -R acme/kephal"});

    try env.expectReply("github.pr.create", "\"Title\":\"New feature\",\"Body\":\"Details\",\"Base\":\"main\",\"Draft\":true", .{}, &.{ "\"Number\":77", "/pull/77" });
    try env.expectLog(&.{"pr create -R acme/kephal --title=New feature --body=Details --base=main --draft"});

    try env.expectReply("github.pr.check_log", "\"Number\":42,\"CheckName\":\"go-test\",\"RunID\":\"99902\"", .{}, &.{ "\"RunID\":\"99902\"", "\"CheckName\":\"go-test\"", "\"Truncated\":true", "FAIL: TestFoo" });
    try env.expectLog(&.{"run view 99902 --log-failed -R acme/kephal"});
    // A check without an Actions run gets a hint and no gh call.
    try env.expectReply("github.pr.check_log", "\"CheckName\":\"deploy/preview\"", .{}, &.{ "\"CheckName\":\"deploy/preview\"", "external CI check" });
    try env.expectLog(&.{});

    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidParams, env.call("github.pr.review", "\"Number\":42,\"Event\":\"COMMENT\"", .{}));
    try std.testing.expectError(error.InvalidParams, env.call("github.pr.action", "\"Number\":42,\"Action\":\"explode\"", .{}));
    try std.testing.expectError(error.InvalidParams, env.call("github.pr.create", "\"Title\":\" \"", .{}));
    try std.testing.expectError(error.GhNotAuthenticated, env.call("github.pr.comment", "\"Number\":42,\"Body\":\"denied\"", .{}));
    // The first gh stderr line is the error detail of the reply (Go showed it).
    try std.testing.expectEqualStrings("HTTP 401: Bad credentials", err_detail.take());
    // The next request starts without the old detail.
    try env.expectReply("github.pr.comment", "\"Number\":42,\"Body\":\"ok\"", .{}, &.{"\"OK\":true"});
    try std.testing.expectEqualStrings("", err_detail.take());
    const log = try env.takeLog();
    a.free(log);
}

test "github issue methods call gh and a project without a GitHub remote fails clearly" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const env = try Env.create(std.testing.allocator);
    defer env.destroy();
    const a = std.testing.allocator;

    try env.expectReply("github.issue.comment", "\"Number\":7,\"Body\":\"Shipped!\"", .{}, &.{"\"OK\":true"});
    try env.expectLog(&.{"issue comment 7 -R acme/kephal --body=Shipped!"});
    try env.expectReply("github.issue.state", "\"Number\":7,\"Action\":\"close\"", .{}, &.{"\"OK\":true"});
    try env.expectLog(&.{"issue close 7 -R acme/kephal"});
    try env.expectReply("github.issue.state", "\"Number\":7,\"Action\":\"reopen\"", .{}, &.{"\"OK\":true"});
    try env.expectLog(&.{"issue reopen 7 -R acme/kephal"});
    try std.testing.expectError(error.InvalidParams, env.call("github.issue.comment", "\"Number\":7,\"Body\":\"\"", .{}));

    // An explicit Repo wins over the git remote.
    try env.expectReply("github.issue.state", "\"Number\":8,\"Repo\":\"https://github.com/acme/fork\"", .{}, &.{"\"OK\":true"});
    try env.expectLog(&.{"issue close 8 -R acme/fork"});

    // A folder without a GitHub remote.
    const plain = try std.fs.path.join(a, &.{ env.root, "plain" });
    defer a.free(plain);
    try std.Io.Dir.cwd().createDirPath(io(), plain);
    const other = try env.openProject(plain, "Plain");
    a.free(env.project_id);
    env.project_id = other;
}

test "github details use the same resolved gh as the list even outside PATH" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const env = try Env.create(std.testing.allocator);
    defer env.destroy();

    // Only gh.resolveBinAlloc knows about the fake executable in env.root.
    try env.expectReply("github.issue.list", "", .{}, &.{"\"Number\":3"});
    try env.expectReply("github.issue.detail", "\"Number\":3", .{}, &.{ "\"Body\":\"Full issue\"", "\"Body\":\"Reply\"", "\"RelatedPRs\":[{\"Number\":42" });
    try env.expectLog(&.{ "issue list", "api graphql", "number=3" });

    // No GraphQL issue for #7. The plain view fallback must use that binary too.
    try env.expectReply("github.issue.detail", "\"Number\":7", .{}, &.{ "\"RelatedPRs\":null", "\"Body\":\"On it\"" });
    try env.expectLog(&.{ "api graphql", "number=7", "issue view 7 --json" });
    try env.expectReply("github.pr.detail", "\"Number\":42", .{}, &.{"\"HeadRef\":\"feat/pr-dock\""});
    try env.expectLog(&.{"pr view 42 --json"});
}

test "github list methods put the current-branch PR first and report gh auth state" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const env = try Env.create(std.testing.allocator);
    defer env.destroy();
    const a = std.testing.allocator;

    // PR list: filters go to gh, the current-branch PR is first.
    {
        const body = try env.call("github.pr.list", "\"State\":\"Merged\",\"Limit\":5", .{});
        defer a.free(body);
        const P = struct { RepoSlug: []const u8, CurrentBranch: []const u8, GHAvailable: bool, GHAuthenticated: bool, AuthError: []const u8, PRs: []const struct { Number: i64, IsCurrentBranch: bool, CheckSummary: []const u8 } };
        const p = try std.json.parseFromSlice(P, a, body, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        try std.testing.expectEqualStrings("acme/kephal", p.value.RepoSlug);
        try std.testing.expectEqualStrings("feat/pr-dock", p.value.CurrentBranch);
        try std.testing.expect(p.value.GHAvailable and p.value.GHAuthenticated);
        try std.testing.expectEqual(@as(usize, 2), p.value.PRs.len);
        try std.testing.expectEqual(@as(i64, 42), p.value.PRs[0].Number);
        try std.testing.expect(p.value.PRs[0].IsCurrentBranch and !p.value.PRs[1].IsCurrentBranch);
        try std.testing.expectEqualStrings("fail", p.value.PRs[0].CheckSummary);
        try env.expectLog(&.{"pr list -R acme/kephal --state merged --limit 5 --json number,title"});
    }
    // The old method name is the same handler; a limit out of 1..60 becomes 30.
    {
        const body = try env.call("github.prs", "\"Limit\":500", .{});
        a.free(body);
        try env.expectLog(&.{"pr list -R acme/kephal --state open --limit 30 --json"});
    }
    // A gh auth failure is not an error: the reply says it (Go AuthError).
    {
        const marker = try std.fs.path.join(a, &.{ env.root, "unauth-pr-list" });
        defer a.free(marker);
        try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = marker, .data = "" });
        defer std.Io.Dir.cwd().deleteFile(io(), marker) catch {};
        const body = try env.call("github.pr.list", "", .{});
        defer a.free(body);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"GHAuthenticated\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "please run:  gh auth login\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"PRs\":[]") != null);
        a.free(try env.takeLog());
    }
    // Issue list: gh list plus the viewer login.
    {
        const body = try env.call("github.issue.list", "\"State\":\"merged\"", .{});
        defer a.free(body);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"ViewerLogin\":\"octocat\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"Number\":3,\"Title\":\"Crash on start\"") != null);
        try env.expectLog(&.{"issue list -R acme/kephal --state open --limit 30 --json"});
    }
    // Other gh failures are errors with the stderr line as the detail.
    {
        const marker = try std.fs.path.join(a, &.{ env.root, "fail-issue-list" });
        defer a.free(marker);
        try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = marker, .data = "" });
        defer std.Io.Dir.cwd().deleteFile(io(), marker) catch {};
        try std.testing.expectError(error.GhCommandFailed, env.call("github.issue.list", "", .{}));
        try std.testing.expectEqualStrings("boom", err_detail.take());
        a.free(try env.takeLog());
    }
}

test "board.sync_github caches issues from gh, then from the REST API when gh fails" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const env = try Env.create(std.testing.allocator);
    defer env.destroy();
    const a = std.testing.allocator;

    const pid = env.project_id;
    const sync = try std.fmt.allocPrint(a, "{{\"project_id\":\"{s}\"}}", .{pid});
    defer a.free(sync);
    {
        const res = try env.d.dispatchRpc("board.sync_github", "", sync, false);
        defer res.deinit(a);
    }
    try env.expectLog(&.{"issue list -R acme/kephal --state open --limit 30 --json number,title,body,state,url,labels,updatedAt"});
    {
        const res = try env.d.dispatchRpc("board.list", "", sync, false);
        defer res.deinit(a);
        for ([_][]const u8{ "\"repo_slug\":\"acme/kephal\"", "\"gh_available\":true", "\"title\":\"Crash on start\"", "\"labels\":[\"bug\"]", "\"updated_at\":\"2026-01-02T00:00:00Z\"" }) |n| {
            if (std.mem.indexOf(u8, res.body, n) == null) {
                std.debug.print("board.list has no {s}: {s}\n", .{ n, res.body });
                return error.TestUnexpectedReply;
            }
        }
    }

    // gh fails: the public REST API answers. It also lists PRs, which the board skips.
    const Fake = struct {
        hits: usize = 0,
        target: [256]u8 = undefined,
        target_len: usize = 0,
        fn handle(ctx: *anyopaque, req: http.HttpRequest, cfd: std.Io.net.Socket.Handle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.hits += 1;
            self.target_len = @min(req.target.len, self.target.len);
            @memcpy(self.target[0..self.target_len], req.target[0..self.target_len]);
            http.LoopbackServer.writeResponse(std.heap.page_allocator, cfd, 200, "application/json",
                \\[{"number":9,"title":"A PR","pull_request":{"url":"x"}},
                \\ {"number":5,"title":"REST issue","state":"open","html_url":"https://github.com/acme/other/issues/5","labels":[],"updated_at":"2026-02-03T00:00:00Z"}]
            );
        }
    };
    var fake: Fake = .{};
    const srv = try http.LoopbackServer.start(a, &fake, Fake.handle);
    defer srv.stop();
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{srv.port});
    defer a.free(base);
    github_rpc.api_base = base;
    defer github_rpc.api_base = "https://api.github.com";
    const marker = try std.fs.path.join(a, &.{ env.root, "fail-issue-list" });
    defer a.free(marker);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = marker, .data = "" });

    const sync2 = try std.fmt.allocPrint(a, "{{\"project_id\":\"{s}\",\"repo_override\":\"acme/other\"}}", .{pid});
    defer a.free(sync2);
    const res = try env.d.dispatchRpc("board.sync_github", "", sync2, false);
    defer res.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), fake.hits);
    try std.testing.expectEqualStrings("/repos/acme/other/issues?state=open&per_page=30", fake.target[0..fake.target_len]);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"repo_slug\":\"acme/other\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"title\":\"REST issue\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "A PR") == null);
    try env.expectLog(&.{"issue list -R acme/other"});
}
