//! github.pr.list and github.issue.list (and the old names github.prs and
//! github.issues) of the GitHub panel. Ported from the Go reference
//! internal/app/github_panel.go (githubPRList, githubIssueList).
//!
//! Behavior (Go):
//! - The repository comes from the Repo override, the board slug or the git
//!   remote of the thread/project checkout. Without a repository the reply has
//!   an empty list.
//! - Without gh, the PR list replies GHAvailable=false and an AuthError text;
//!   the issue list falls back to the public GitHub REST API.
//! - A gh auth failure is not an error: the reply has GHAuthenticated=false and
//!   AuthError=<gh stderr>. Other gh failures are GhCommandFailed with the first
//!   stderr line as the error detail.
//! - The PR of the current branch is first (IsCurrentBranch).
const std = @import("std");
const rpc = @import("registry.zig");
const gh = @import("../../github/gh.zig");
const lists = @import("../../github/lists.zig");
const http = @import("../../net/http.zig");
const github_rpc = @import("github.zig");
const err_detail = @import("err_detail.zig");
const Allocator = std.mem.Allocator;

pub const methods = [_]rpc.Method{
    .{ .method = "github.pr.list", .handle = prList, .blocking = true },
    .{ .method = "github.prs", .handle = prList, .blocking = true },
    .{ .method = "github.issue.list", .handle = issueList, .blocking = true },
    .{ .method = "github.issues", .handle = issueList, .blocking = true },
};

/// gh list calls time out after 15 s (Go).
const gh_timeout_ms: i64 = 15_000;

const Params = struct {
    ProjectID: []const u8 = "",
    ThreadID: []const u8 = "",
    Repo: []const u8 = "",
    /// Checkout directory when the request has no project or thread (older callers).
    Path: []const u8 = "",
    State: []const u8 = "",
    Limit: i64 = 0,
};

/// Repository context of a list request; gh may be missing (bin == "").
fn context(ctx: *const rpc.Ctx, ar: Allocator, p: Params) !github_rpc.Repo {
    var r = try github_rpc.resolve(ctx, ar, p.ProjectID, p.ThreadID, p.Repo, .{ .slug = false, .bin = false });
    if (r.dir.len == 0 and p.Path.len > 0) {
        r.dir = p.Path;
        const found = try gh.detectAlloc(ar, r.dir);
        r.branch = found.branch;
        if (r.slug.len == 0) r.slug = found.slug;
    }
    return r;
}

fn limitArg(ar: Allocator, n: i64) ![]const u8 {
    return std.fmt.allocPrint(ar, "{d}", .{lists.limit(n)});
}

/// Runs one gh list command. Returns stdout, or null with `meta` marked
/// unauthenticated on a gh auth failure. Other failures set the error detail.
fn ghList(ar: Allocator, r: github_rpc.Repo, args: []const []const u8, meta: *lists.Meta) !?[]const u8 {
    const out = gh.run(ar, r.bin, r.dir, args, gh_timeout_ms) catch |err| {
        if (err == error.GhTimeout) err_detail.setFmt("gh {s} {s} timed out after 15 s", .{ args[0], args[1] });
        return err;
    };
    if (out.ok) return out.stdout;
    if (gh.isAuthError(out.stderr)) {
        meta.gh_authenticated = false;
        meta.auth_error = out.errText();
        return null;
    }
    std.log.warn("github: gh {s} {s} failed: {s}", .{ args[0], args[1], out.errText() });
    github_rpc.setGhDetail(args, out.stderr);
    return error.GhCommandFailed;
}

fn prList(ctx: *const rpc.Ctx) anyerror![]u8 {
    const p = try ctx.parse(Params);
    defer p.deinit();
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();

    const r = try context(ctx, ar, p.value);
    var meta: lists.Meta = .{
        .repo_slug = r.slug,
        .current_branch = r.branch,
        .gh_available = r.bin.len > 0,
        .gh_authenticated = r.bin.len > 0,
    };
    if (r.bin.len == 0) {
        meta.auth_error = github_rpc.not_installed_detail;
        return ctx.a.dupe(u8, try lists.jsonAlloc(ar, try lists.prListAlloc(ar, meta, null)));
    }
    if (r.slug.len == 0) return ctx.a.dupe(u8, try lists.jsonAlloc(ar, try lists.prListAlloc(ar, meta, null)));

    const args = [_][]const u8{ "pr", "list", "-R", r.slug, "--state", lists.prState(p.value.State), "--limit", try limitArg(ar, p.value.Limit), "--json", lists.pr_fields };
    const raw = try ghList(ar, r, &args, &meta);
    const res = lists.prListAlloc(ar, meta, raw) catch |err| {
        if (err == error.GhBadJson) err_detail.set("gh pr list returned JSON that is not a list.");
        return err;
    };
    return ctx.a.dupe(u8, try lists.jsonAlloc(ar, res));
}

fn issueList(ctx: *const rpc.Ctx) anyerror![]u8 {
    const p = try ctx.parse(Params);
    defer p.deinit();
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();

    const r = try context(ctx, ar, p.value);
    var meta: lists.Meta = .{
        .repo_slug = r.slug,
        .gh_available = r.bin.len > 0,
        .gh_authenticated = r.bin.len > 0,
    };
    if (r.slug.len == 0) return ctx.a.dupe(u8, try lists.jsonAlloc(ar, try lists.issueListAlloc(ar, meta, null, false)));
    const state = lists.issueState(p.value.State);
    const lim = try limitArg(ar, p.value.Limit);

    if (r.bin.len > 0) {
        const args = [_][]const u8{ "issue", "list", "-R", r.slug, "--state", state, "--limit", lim, "--json", lists.issue_fields };
        const raw = try ghList(ar, r, &args, &meta);
        if (raw != null) meta.viewer_login = github_rpc.viewerLogin(ar, r);
        const res = lists.issueListAlloc(ar, meta, raw, false) catch |err| {
            if (err == error.GhBadJson) err_detail.set("gh issue list returned JSON that is not a list.");
            return err;
        };
        return ctx.a.dupe(u8, try lists.jsonAlloc(ar, res));
    }

    // No gh: the public REST API (public repositories only).
    const url = try std.fmt.allocPrint(ar, "{s}/repos/{s}/issues?state={s}&per_page={s}", .{ github_rpc.api_base, r.slug, state, lim });
    const resp = http.fetch(ar, .{
        .url = url,
        .headers = &.{
            .{ .name = "Accept", .value = "application/vnd.github+json" },
            .{ .name = "User-Agent", .value = "Kephal-Workbench" },
        },
        .timeout_ms = 10_000,
    }) catch |err| {
        err_detail.setFmt("GitHub REST API request failed: {s}", .{@errorName(err)});
        return error.GitHubIssuesFetchFailed;
    };
    if (resp.status != 200) {
        // 404 also covers a private repository: it needs gh and gh auth login.
        err_detail.setFmt("GitHub REST API returned HTTP {d} for {s}. A private repository needs gh auth login.", .{ resp.status, r.slug });
        return error.GitHubIssuesFetchFailed;
    }
    const res = lists.issueListAlloc(ar, meta, resp.body, true) catch |err| {
        if (err == error.GhBadJson) {
            err_detail.set("GitHub REST API returned an issue list that is not valid.");
            return error.GitHubIssuesFetchFailed;
        }
        return err;
    };
    return ctx.a.dupe(u8, try lists.jsonAlloc(ar, res));
}

test {
    _ = lists;
}
