//! github.* RPC methods of the PR & Issue panel, and board.sync_github.
//! Ported from the Go reference internal/app/github_panel.go and board.go.
//! Auth: gh uses the user's own "gh auth login"; the daemon stores no token.
//! board.sync_github falls back to the public GitHub REST API without a token
//! when gh is missing or fails, so public repositories sync without a login.
//! All methods are blocking (registry.zig): gh calls the network and can take
//! seconds, so a handler holds actor_mu only for short store and board.json access.
//! A failure returns an error whose name says the cause (the GUI shows it):
//! GhNotInstalled, GhNotAuthenticated, GhCommandFailed, GhTimeout,
//! GitHubRepoNotDetected, GitHubIssuesFetchFailed, InvalidParams.
const std = @import("std");
const rpc = @import("registry.zig");
const board = @import("board.zig");
const gh = @import("../../github/gh.zig");
const panel = @import("../../github/panel.zig");
const err_detail = @import("err_detail.zig");
const http = @import("../../net/http.zig");
const github = @import("../../github/github.zig");
const Allocator = std.mem.Allocator;

pub const methods = [_]rpc.Method{
    .{ .method = "github.pr.detail", .handle = prDetail, .blocking = true },
    .{ .method = "github.pr.comment", .handle = prComment, .blocking = true },
    .{ .method = "github.pr.resolve_thread", .handle = prResolveThread, .blocking = true },
    .{ .method = "github.pr.review", .handle = prReview, .blocking = true },
    .{ .method = "github.pr.merge", .handle = prMerge, .blocking = true },
    .{ .method = "github.pr.action", .handle = prAction, .blocking = true },
    .{ .method = "github.pr.create", .handle = prCreate, .blocking = true },
    .{ .method = "github.pr.check_log", .handle = prCheckLog, .blocking = true },
    .{ .method = "github.issue.detail", .handle = issueDetail, .blocking = true },
    .{ .method = "github.issue.comment", .handle = issueComment, .blocking = true },
    .{ .method = "github.issue.state", .handle = issueState, .blocking = true },
    .{ .method = "board.sync_github", .handle = boardSync, .blocking = true },
};

/// GitHub REST API base of the board sync fallback. Tests point it at a local server.
pub var api_base: []const u8 = "https://api.github.com";

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

// ── Repository context ───────────────────────────────────────────────────────

/// Repository of one request: checkout dir, owner/repo slug, current branch and gh path.
pub const Repo = struct {
    dir: []const u8 = "",
    slug: []const u8 = "",
    branch: []const u8 = "",
    bin: []const u8 = "",
};

/// slug: fail without a repository slug. bin: fail without gh (false: bin is "").
pub const Need = struct { slug: bool = true, bin: bool = true };

/// Finds the checkout of the thread or project and its slug: the Repo override first
/// (saved as the project slug of the board), then the board slug, then the git remotes.
pub fn resolve(ctx: *const rpc.Ctx, ar: Allocator, project_id: []const u8, thread_id: []const u8, repo_override: []const u8, need: Need) !Repo {
    var r: Repo = .{};
    const override = gh.parseSlug(repo_override);
    var stored: []const u8 = "";
    {
        const d = ctx.daemon;
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        const store = ctx.subs.store;
        if (try store.resolveWorkspaceDirAlloc(project_id, thread_id)) |dir| {
            defer store.allocator.free(dir);
            r.dir = try ar.dupe(u8, dir);
        }
        if (project_id.len > 0) stored = try saveSlugLocked(ar, d.data_dir, project_id, override);
    }
    const found = try gh.detectAlloc(ar, r.dir);
    r.branch = found.branch;
    r.slug = if (override.len > 0) override else if (stored.len > 0) stored else found.slug;
    if (need.slug and r.slug.len == 0) {
        err_detail.set("No GitHub repository (owner/repo) found for this project.");
        return error.GitHubRepoNotDetected;
    }
    r.bin = try resolveGhAlloc(ar, need.bin);
    return r;
}

fn resolveGhAlloc(a: Allocator, required: bool) ![]const u8 {
    if (try gh.resolveBinAlloc(a)) |bin| return bin;
    if (!required) return "";
    err_detail.set(not_installed_detail);
    return error.GhNotInstalled;
}

/// Returns the board slug of the project. Saves override as the new slug when it differs.
/// The caller holds actor_mu.
fn saveSlugLocked(ar: Allocator, data_dir: []const u8, project_id: []const u8, override: []const u8) ![]const u8 {
    var data = try board.load(ar, data_dir);
    const stored = slugOf(data, project_id);
    if (override.len == 0 or std.mem.eql(u8, override, stored)) return stored;
    try putProjectValue(ar, &data.repo_slugs, project_id, .{ .string = override });
    board.save(ar, data_dir, data) catch |e| switch (e) {
        error.NotOnDisk => {},
        else => return e,
    };
    return override;
}

fn slugOf(data: board.Persisted, project_id: []const u8) []const u8 {
    const m = data.repo_slugs orelse return "";
    if (m != .object) return "";
    const v = m.object.get(project_id) orelse return "";
    return if (v == .string) v.string else "";
}

fn putProjectValue(ar: Allocator, map: *?std.json.Value, project_id: []const u8, v: std.json.Value) !void {
    var obj: std.json.ObjectMap = if (map.*) |m| (if (m == .object) m.object else .empty) else .empty;
    try obj.put(ar, project_id, v);
    map.* = .{ .object = obj };
}

/// Detail of error.GhNotInstalled (Go: "GitHub CLI (gh) not found").
pub const not_installed_detail = "GitHub CLI (gh) not found. Install gh and run gh auth login.";

/// Runs gh and returns its stdout. Maps a failure to a named error, logs stderr and
/// keeps the first stderr line as the error detail for the user (Go showed stderr).
fn ghRun(ar: Allocator, r: Repo, args: []const []const u8, timeout_ms: i64) ![]const u8 {
    const sub = if (args.len > 1) args[1] else "";
    const out = gh.run(ar, r.bin, r.dir, args, timeout_ms) catch |err| {
        if (err == error.GhTimeout) err_detail.setFmt("gh {s} {s} timed out after {d} s", .{ args[0], sub, @divTrunc(timeout_ms, 1000) });
        return err;
    };
    if (out.ok) return out.stdout;
    std.log.warn("github: gh {s} {s} failed: {s}", .{ args[0], sub, out.errText() });
    setGhDetail(args, out.stderr);
    return if (gh.isAuthError(out.stderr)) error.GhNotAuthenticated else error.GhCommandFailed;
}

/// The first stderr line of a failed gh command, or "gh <cmd> <sub> failed" when gh
/// wrote nothing to stderr (Go used the exit error then).
pub fn setGhDetail(args: []const []const u8, stderr: []const u8) void {
    if (err_detail.firstLine(stderr).len > 0) return err_detail.set(stderr);
    err_detail.setFmt("gh {s} {s} failed", .{ if (args.len > 0) args[0] else "", if (args.len > 1) args[1] else "" });
}

fn num(ar: Allocator, n: i64) ![]const u8 {
    return std.fmt.allocPrint(ar, "{d}", .{n});
}

fn opt(ar: Allocator, name: []const u8, value: []const u8) ![]const u8 {
    return std.fmt.allocPrint(ar, "{s}={s}", .{ name, value });
}

fn ok(ctx: *const rpc.Ctx, message: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(ctx.a, panel.ActionResult{ .OK = true, .Message = message }, .{});
}

// ── Pull requests ────────────────────────────────────────────────────────────

const reply_mutation =
    \\mutation($threadId: ID!, $body: String!) {
    \\  addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $threadId, body: $body}) { comment { id } }
    \\}
;
const resolve_mutation = "mutation($threadId: ID!) { resolveReviewThread(input: {threadId: $threadId}) { thread { isResolved } } }";
const unresolve_mutation = "mutation($threadId: ID!) { unresolveReviewThread(input: {threadId: $threadId}) { thread { isResolved } } }";

fn prComment(ctx: *const rpc.Ctx) anyerror![]u8 {
    const P = struct { ThreadID: []const u8 = "", ProjectID: []const u8 = "", Repo: []const u8 = "", Number: i64 = 0, Body: []const u8 = "", ReplyThreadID: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    const body = trim(p.value.Body);
    if (body.len == 0) return error.InvalidParams;
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const thread = trim(p.value.ReplyThreadID);
    if (thread.len > 0) {
        const r = try resolve(ctx, ar, p.value.ProjectID, p.value.ThreadID, p.value.Repo, .{ .slug = false });
        _ = try ghRun(ar, r, &.{ "api", "graphql", "-f", try opt(ar, "query", reply_mutation), "-f", try opt(ar, "threadId", thread), "-f", try opt(ar, "body", body) }, 15_000);
        return ok(ctx, "Reply posted.");
    }
    if (p.value.Number <= 0) return error.InvalidParams;
    const r = try resolve(ctx, ar, p.value.ProjectID, p.value.ThreadID, p.value.Repo, .{});
    _ = try ghRun(ar, r, &.{ "pr", "comment", try num(ar, p.value.Number), "-R", r.slug, try opt(ar, "--body", body) }, 15_000);
    return ok(ctx, "Comment posted.");
}

fn prResolveThread(ctx: *const rpc.Ctx) anyerror![]u8 {
    const P = struct { ThreadID: []const u8 = "", ProjectID: []const u8 = "", Repo: []const u8 = "", ReviewThreadID: []const u8 = "", Resolve: bool = false };
    const p = try ctx.parse(P);
    defer p.deinit();
    const thread = trim(p.value.ReviewThreadID);
    if (thread.len == 0) return error.InvalidParams;
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const r = try resolve(ctx, ar, p.value.ProjectID, p.value.ThreadID, p.value.Repo, .{ .slug = false });
    const query = if (p.value.Resolve) resolve_mutation else unresolve_mutation;
    _ = try ghRun(ar, r, &.{ "api", "graphql", "-f", try opt(ar, "query", query), "-f", try opt(ar, "threadId", thread) }, 15_000);
    return ok(ctx, if (p.value.Resolve) "Thread resolved." else "Thread reopened.");
}

fn prReview(ctx: *const rpc.Ctx) anyerror![]u8 {
    const P = struct { ThreadID: []const u8 = "", ProjectID: []const u8 = "", Repo: []const u8 = "", Number: i64 = 0, Event: []const u8 = "", Body: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    if (p.value.Number <= 0) return error.InvalidParams;
    const event = trim(p.value.Event);
    const body = trim(p.value.Body);
    const flag = if (std.ascii.eqlIgnoreCase(event, "APPROVE"))
        "--approve"
    else if (std.ascii.eqlIgnoreCase(event, "REQUEST_CHANGES"))
        "--request-changes"
    else
        "--comment";
    // gh needs a body to request changes or to comment.
    if (!std.mem.eql(u8, flag, "--approve") and body.len == 0) return error.InvalidParams;
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const r = try resolve(ctx, ar, p.value.ProjectID, p.value.ThreadID, p.value.Repo, .{});
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(ar, &.{ "pr", "review", try num(ar, p.value.Number), "-R", r.slug, flag });
    if (body.len > 0) try args.append(ar, try opt(ar, "--body", body));
    _ = try ghRun(ar, r, args.items, 15_000);
    return ok(ctx, "Review submitted.");
}

fn prMerge(ctx: *const rpc.Ctx) anyerror![]u8 {
    const P = struct { ThreadID: []const u8 = "", ProjectID: []const u8 = "", Repo: []const u8 = "", Number: i64 = 0, Method: []const u8 = "", DeleteBranch: bool = false, Auto: bool = false };
    const p = try ctx.parse(P);
    defer p.deinit();
    if (p.value.Number <= 0) return error.InvalidParams;
    const method = trim(p.value.Method);
    const flag = if (std.ascii.eqlIgnoreCase(method, "squash"))
        "--squash"
    else if (std.ascii.eqlIgnoreCase(method, "rebase"))
        "--rebase"
    else
        "--merge";
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const r = try resolve(ctx, ar, p.value.ProjectID, p.value.ThreadID, p.value.Repo, .{});
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(ar, &.{ "pr", "merge", try num(ar, p.value.Number), "-R", r.slug, flag });
    if (p.value.DeleteBranch) try args.append(ar, "--delete-branch");
    if (p.value.Auto) try args.append(ar, "--auto");
    _ = try ghRun(ar, r, args.items, 25_000);
    return ok(ctx, if (p.value.Auto) "Auto-merge enabled." else "Pull request merged.");
}

fn prAction(ctx: *const rpc.Ctx) anyerror![]u8 {
    const P = struct { ThreadID: []const u8 = "", ProjectID: []const u8 = "", Repo: []const u8 = "", Number: i64 = 0, Action: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    if (p.value.Number <= 0) return error.InvalidParams;
    const Action = struct { name: []const u8, args: []const []const u8, message: []const u8 };
    const actions = [_]Action{
        .{ .name = "ready", .args = &.{ "pr", "ready" }, .message = "Pull request is ready for review." },
        .{ .name = "draft", .args = &.{ "pr", "ready", "--undo" }, .message = "Pull request is a draft." },
        .{ .name = "close", .args = &.{ "pr", "close" }, .message = "Pull request closed." },
        .{ .name = "reopen", .args = &.{ "pr", "reopen" }, .message = "Pull request reopened." },
        .{ .name = "update_branch", .args = &.{ "pr", "update-branch" }, .message = "Branch updated." },
        .{ .name = "checkout", .args = &.{ "pr", "checkout" }, .message = "Branch checked out." },
    };
    const wanted = trim(p.value.Action);
    const action = for (actions) |act| {
        if (std.ascii.eqlIgnoreCase(wanted, act.name)) break act;
    } else return error.InvalidParams;
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const r = try resolve(ctx, ar, p.value.ProjectID, p.value.ThreadID, p.value.Repo, .{});
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(ar, action.args);
    try args.appendSlice(ar, &.{ try num(ar, p.value.Number), "-R", r.slug });
    _ = try ghRun(ar, r, args.items, 20_000);
    return ok(ctx, action.message);
}

fn prCreate(ctx: *const rpc.Ctx) anyerror![]u8 {
    const P = struct { ThreadID: []const u8 = "", ProjectID: []const u8 = "", Repo: []const u8 = "", Title: []const u8 = "", Body: []const u8 = "", Base: []const u8 = "", Head: []const u8 = "", Draft: bool = false };
    const p = try ctx.parse(P);
    defer p.deinit();
    const title = trim(p.value.Title);
    if (title.len == 0) return error.InvalidParams;
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const r = try resolve(ctx, ar, p.value.ProjectID, p.value.ThreadID, p.value.Repo, .{});
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(ar, &.{ "pr", "create", "-R", r.slug, try opt(ar, "--title", title), try opt(ar, "--body", p.value.Body) });
    if (trim(p.value.Base).len > 0) try args.append(ar, try opt(ar, "--base", trim(p.value.Base)));
    if (trim(p.value.Head).len > 0) try args.append(ar, try opt(ar, "--head", trim(p.value.Head)));
    if (p.value.Draft) try args.append(ar, "--draft");
    const out = try ghRun(ar, r, args.items, 25_000);
    return std.json.Stringify.valueAlloc(ctx.a, panel.parseCreatedPr(out), .{});
}

fn prCheckLog(ctx: *const rpc.Ctx) anyerror![]u8 {
    const P = struct { ThreadID: []const u8 = "", ProjectID: []const u8 = "", Repo: []const u8 = "", RunID: []const u8 = "", DetailsURL: []const u8 = "", CheckName: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const name = p.value.CheckName;
    var run_id = trim(p.value.RunID);
    if (run_id.len == 0) run_id = panel.extractRunId(p.value.DetailsURL);
    if (run_id.len == 0) {
        // Only GitHub Actions checks have a run log. Point to the external details page.
        var msg = try std.fmt.allocPrint(ar, "Check \"{s}\" is an external CI check. GitHub Actions has no raw log for it.", .{name});
        if (trim(p.value.DetailsURL).len > 0) msg = try std.fmt.allocPrint(ar, "{s}\nDetails: {s}", .{ msg, trim(p.value.DetailsURL) });
        return std.json.Stringify.valueAlloc(ctx.a, panel.CheckLogResult{ .CheckName = name, .Log = msg }, .{});
    }
    const r = try resolve(ctx, ar, p.value.ProjectID, p.value.ThreadID, p.value.Repo, .{ .slug = false });
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(ar, &.{ "run", "view", run_id, "--log-failed" });
    if (r.slug.len > 0) try args.appendSlice(ar, &.{ "-R", r.slug });
    const out = try ghRun(ar, r, args.items, 20_000);
    const tail = panel.tailLog(out);
    return std.json.Stringify.valueAlloc(ctx.a, panel.CheckLogResult{ .RunID = run_id, .CheckName = name, .Log = tail.text, .Truncated = tail.truncated }, .{});
}

// ── Issues ───────────────────────────────────────────────────────────────────

fn issueComment(ctx: *const rpc.Ctx) anyerror![]u8 {
    const P = struct { ThreadID: []const u8 = "", ProjectID: []const u8 = "", Repo: []const u8 = "", Number: i64 = 0, Body: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    const body = trim(p.value.Body);
    if (p.value.Number <= 0 or body.len == 0) return error.InvalidParams;
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const r = try resolve(ctx, ar, p.value.ProjectID, p.value.ThreadID, p.value.Repo, .{});
    _ = try ghRun(ar, r, &.{ "issue", "comment", try num(ar, p.value.Number), "-R", r.slug, try opt(ar, "--body", body) }, 15_000);
    return ok(ctx, "Comment posted.");
}

fn issueState(ctx: *const rpc.Ctx) anyerror![]u8 {
    const P = struct { ThreadID: []const u8 = "", ProjectID: []const u8 = "", Repo: []const u8 = "", Number: i64 = 0, Action: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    if (p.value.Number <= 0) return error.InvalidParams;
    const reopen = std.ascii.eqlIgnoreCase(trim(p.value.Action), "reopen");
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const r = try resolve(ctx, ar, p.value.ProjectID, p.value.ThreadID, p.value.Repo, .{});
    _ = try ghRun(ar, r, &.{ "issue", if (reopen) "reopen" else "close", try num(ar, p.value.Number), "-R", r.slug }, 15_000);
    return ok(ctx, if (reopen) "Issue reopened." else "Issue closed.");
}

/// Login of the gh user, cached for 10 minutes (1 minute after a failure).
/// Returns "" when gh cannot tell.
var viewer_mu: std.Io.Mutex = .init;
var viewer_buf: [64]u8 = undefined;
var viewer_len: usize = 0;
var viewer_at_ms: ?i64 = null;

pub fn viewerLogin(ar: Allocator, r: Repo) []const u8 {
    const now = std.Io.Clock.awake.now(io()).toMilliseconds();
    {
        viewer_mu.lockUncancelable(io());
        defer viewer_mu.unlock(io());
        if (viewer_at_ms) |at| {
            const ttl: i64 = if (viewer_len > 0) 10 * 60_000 else 60_000;
            if (now - at < ttl) return ar.dupe(u8, viewer_buf[0..viewer_len]) catch "";
        }
    }
    const fetched = blk: {
        const out = gh.run(ar, r.bin, r.dir, &.{ "api", "user", "--jq", ".login" }, 5_000) catch break :blk "";
        const t = trim(out.stdout);
        if (!out.ok or t.len > viewer_buf.len or std.mem.indexOfAny(u8, t, " \t\r\n") != null) break :blk "";
        break :blk t;
    };
    viewer_mu.lockUncancelable(io());
    defer viewer_mu.unlock(io());
    @memcpy(viewer_buf[0..fetched.len], fetched);
    viewer_len = fetched.len;
    viewer_at_ms = now;
    return fetched;
}

// ── Board sync ───────────────────────────────────────────────────────────────

/// Fetches the open issues of the project repo into the board issue cache and
/// saves the slug. Replies with the BoardState of the project.
fn boardSync(ctx: *const rpc.Ctx) anyerror![]u8 {
    const P = struct { project_id: []const u8 = "", repo_override: []const u8 = "" };
    const p = try ctx.parse(P);
    defer p.deinit();
    const project_id = trim(p.value.project_id);
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const d = ctx.daemon;

    var dir: []const u8 = "";
    var stored: []const u8 = "";
    {
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        const store = ctx.subs.store;
        if (project_id.len > 0) {
            if (try store.resolveWorkspaceDirAlloc(project_id, "")) |path| {
                defer store.allocator.free(path);
                dir = try ar.dupe(u8, path);
            }
        }
        stored = slugOf(try board.load(ar, d.data_dir), project_id);
    }
    var slug = gh.parseSlug(p.value.repo_override);
    if (slug.len == 0) slug = stored;
    if (slug.len == 0) slug = (try gh.detectAlloc(ar, dir)).slug;
    if (slug.len == 0) return error.GitHubRepoNotDetected;

    const issues = try fetchIssues(ar, slug, dir);
    // Store the list as a JSON value: board.json keeps issue_cache as raw JSON.
    const cache = try std.json.parseFromSliceLeaky(std.json.Value, ar, try std.json.Stringify.valueAlloc(ar, issues, .{}), .{});

    d.actor_mu.lockUncancelable(io());
    defer d.actor_mu.unlock(io());
    var data = try board.load(ar, d.data_dir);
    try putProjectValue(ar, &data.repo_slugs, project_id, .{ .string = slug });
    try putProjectValue(ar, &data.issue_cache, project_id, cache);
    board.save(ar, d.data_dir, data) catch |e| switch (e) {
        error.NotOnDisk => {},
        else => return e,
    };
    return board.stateAlloc(ctx.a, ar, data, project_id);
}

/// Open issues through gh, else through the public REST API (no token).
fn fetchIssues(ar: Allocator, slug: []const u8, dir: []const u8) ![]const panel.BoardIssue {
    if (try gh.resolveBinAlloc(ar)) |bin| {
        if (gh.run(ar, bin, dir, &.{ "issue", "list", "-R", slug, "--state", "open", "--limit", "30", "--json", panel.board_issue_fields }, 10_000)) |out| {
            if (out.ok) {
                if (panel.boardIssuesAlloc(ar, out.stdout, false)) |list| return list else |_| {}
            } else std.log.warn("github: gh issue list failed, trying the REST API: {s}", .{out.errText()});
        } else |err| std.log.warn("github: gh issue list failed, trying the REST API: {s}", .{@errorName(err)});
    }
    const url = try std.fmt.allocPrint(ar, "{s}/repos/{s}/issues?state=open&per_page=30", .{ api_base, slug });
    const resp = http.fetch(ar, .{
        .url = url,
        .headers = &.{
            .{ .name = "Accept", .value = "application/vnd.github+json" },
            .{ .name = "User-Agent", .value = "Kephal-Workbench" },
        },
        .timeout_ms = 8_000,
    }) catch |err| {
        err_detail.setFmt("GitHub REST API request failed: {s}", .{@errorName(err)});
        return error.GitHubIssuesFetchFailed;
    };
    // 404 also covers a private repo without a gh login.
    if (resp.status != 200) {
        err_detail.setFmt("GitHub REST API returned HTTP {d} for {s}", .{ resp.status, slug });
        return error.GitHubIssuesFetchFailed;
    }
    return panel.boardIssuesAlloc(ar, resp.body, true) catch {
        err_detail.set("GitHub REST API returned an issue list that is not valid.");
        return error.GitHubIssuesFetchFailed;
    };
}

test {
    _ = gh;
    _ = panel;
    _ = err_detail;
    _ = @import("github_tests.zig");
}

// ── Detail views (upstream 8d15d90) ─────────────────────────────────────────

fn issueDetail(ctx: *const rpc.Ctx) ![]u8 {
    return detail(ctx, .issue);
}

fn prDetail(ctx: *const rpc.Ctx) ![]u8 {
    return detail(ctx, .pr);
}

/// gh view data mapped to the desktop protocol by github/github.zig. Runs gh
/// outside actor_mu; holds the lock only to resolve the workspace directory.
fn detail(ctx: *const rpc.Ctx, kind: github.Kind) ![]u8 {
    const p = try ctx.parse(struct {
        ProjectID: []const u8 = "",
        ThreadID: []const u8 = "",
        Path: []const u8 = "",
        Number: u32 = 0,
    });
    defer p.deinit();
    if (p.value.Number == 0) return error.InvalidNumber;

    const d = ctx.daemon;
    const resolved = blk: {
        const lio = std.Io.Threaded.global_single_threaded.io();
        d.actor_mu.lockUncancelable(lio);
        defer d.actor_mu.unlock(lio);
        break :blk try d.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID);
    };
    defer if (resolved) |dir| ctx.a.free(dir);
    const cwd = resolved orelse p.value.Path;
    if (cwd.len == 0) return error.WorkspaceNotFound;
    // Desktop launchers may omit gh's install directory from PATH.
    const bin = try resolveGhAlloc(ctx.a, true);
    defer ctx.a.free(bin);
    return github.detailJsonAlloc(ctx.a, bin, cwd, kind, p.value.Number);
}
