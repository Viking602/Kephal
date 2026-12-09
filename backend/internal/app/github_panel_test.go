package app

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"sync/atomic"
	"testing"

	"kephal/internal/ipc"
)

func mustRPCReq(t *testing.T, method string, payload any) ipc.Request {
	t.Helper()
	var raw json.RawMessage
	if payload != nil {
		b, err := json.Marshal(payload)
		if err != nil {
			t.Fatalf("marshal params: %v", err)
		}
		raw = b
	}
	return ipc.Request{Method: method, Params: raw}
}

func withFakeGH(t *testing.T, slug, branch string, run func(ctx context.Context, ghBin, cwd string, args ...string) ([]byte, string, error)) {
	t.Helper()
	origBin, origRun, origRunStdin, origGit := ghResolveBinFn, ghRunCmdFn, ghRunCmdWithStdinFn, gitDetectFn
	t.Cleanup(func() {
		ghResolveBinFn = origBin
		ghRunCmdFn = origRun
		ghRunCmdWithStdinFn = origRunStdin
		gitDetectFn = origGit
	})
	ghResolveBinFn = func() string { return "/opt/homebrew/bin/gh" }
	gitDetectFn = func(dir string) (string, string) { return slug, branch }
	ghRunCmdFn = run
	ghRunCmdWithStdinFn = func(ctx context.Context, ghBin, cwd string, _ []byte, args ...string) ([]byte, string, error) {
		return run(ctx, ghBin, cwd, args...)
	}
}

func TestGitHubPRListAndCurrentBranchPinning(t *testing.T) {
	a := &App{}
	withFakeGH(t, "acme/kephal", "feat/pr-dock", func(ctx context.Context, ghBin, cwd string, args ...string) ([]byte, string, error) {
		if len(args) < 2 || args[0] != "pr" || args[1] != "list" {
			t.Fatalf("unexpected gh args: %v", args)
		}
		return []byte(`[
			{
				"number": 10,
				"title": "Other PR",
				"state": "OPEN",
				"isDraft": false,
				"author": {"login": "alice"},
				"headRefName": "fix/other",
				"baseRefName": "main",
				"url": "https://github.com/acme/kephal/pull/10",
				"additions": 12,
				"deletions": 3,
				"changedFiles": 1,
				"comments": [{"id": "c1"}],
				"reviewDecision": "APPROVED",
				"mergeable": "MERGEABLE",
				"mergeStateStatus": "CLEAN",
				"labels": [{"name": "bug"}],
				"statusCheckRollup": [
					{"__typename": "CheckRun", "name": "test", "status": "COMPLETED", "conclusion": "SUCCESS"}
				]
			},
			{
				"number": 42,
				"title": "Right panel PR & Markdown preview",
				"state": "OPEN",
				"isDraft": false,
				"author": {"login": "bob"},
				"headRefName": "feat/pr-dock",
				"baseRefName": "main",
				"url": "https://github.com/acme/kephal/pull/42",
				"additions": 320,
				"deletions": 40,
				"changedFiles": 6,
				"comments": [{"id": "c1"}, {"id": "c2"}],
				"reviewDecision": "CHANGES_REQUESTED",
				"mergeable": "MERGEABLE",
				"mergeStateStatus": "UNSTABLE",
				"labels": [{"name": "enhancement"}],
				"statusCheckRollup": [
					{"__typename": "CheckRun", "name": "unit-tests", "status": "COMPLETED", "conclusion": "FAILURE"},
					{"__typename": "CheckRun", "name": "lint", "status": "COMPLETED", "conclusion": "SUCCESS"}
				]
			}
		]`), "", nil
	})

	raw, err := a.Handle(context.Background(), mustRPCReq(t, "github.pr.list", GitHubListParams{
		Repo:  "acme/kephal",
		State: "open",
	}))
	if err != nil {
		t.Fatalf("github.pr.list failed: %v", err)
	}
	res := raw.(GitHubPRListResult)
	if !res.GHAvailable || !res.GHAuthenticated || res.RepoSlug != "acme/kephal" {
		t.Fatalf("unexpected header state: %+v", res)
	}
	if len(res.PRs) != 2 {
		t.Fatalf("expected 2 PRs, got %d", len(res.PRs))
	}
	// Current-branch PR (#42) must be pinned first.
	if res.PRs[0].Number != 42 || !res.PRs[0].IsCurrentBranch {
		t.Fatalf("expected PR #42 pinned first as current branch, got %+v", res.PRs[0])
	}
	if res.PRs[0].CheckSummary != "fail" || res.PRs[0].CheckFailCount != 1 || res.PRs[0].CheckPassCount != 1 {
		t.Fatalf("unexpected check summary on #42: %+v", res.PRs[0])
	}
	if res.PRs[1].Number != 10 || res.PRs[1].CheckSummary != "pass" {
		t.Fatalf("unexpected second PR: %+v", res.PRs[1])
	}
}

func TestGitHubPRDetailGraphQLParsing(t *testing.T) {
	a := &App{}
	withFakeGH(t, "acme/kephal", "feat/pr-dock", func(ctx context.Context, ghBin, cwd string, args ...string) ([]byte, string, error) {
		if len(args) < 2 || args[0] != "api" || args[1] != "graphql" {
			t.Fatalf("expected graphql call, got %v", args)
		}
		return []byte(`{
			"data": {
				"repository": {
					"pullRequest": {
						"number": 42,
						"title": "Add PR & Issue dock",
						"body": "## Summary\n- Adds PR panel\n- Adds **Markdown** preview",
						"state": "OPEN",
						"isDraft": false,
						"url": "https://github.com/acme/kephal/pull/42",
						"additions": 210,
						"deletions": 15,
						"changedFiles": 3,
						"headRefName": "feat/pr-dock",
						"baseRefName": "main",
						"mergeable": "MERGEABLE",
						"mergeStateStatus": "UNSTABLE",
						"reviewDecision": "CHANGES_REQUESTED",
						"author": {"login": "bob"},
						"labels": {"nodes": [{"name": "ui"}, {"name": "github"}]},
						"reviewRequests": {"nodes": [{"requestedReviewer": {"login": "carol"}}]},
						"files": {"nodes": [
							{"path": "internal/ui/workspace.go", "additions": 120, "deletions": 15, "changeType": "MODIFIED"},
							{"path": "README.md", "additions": 90, "deletions": 0, "changeType": "ADDED"}
						]},
						"comments": {"nodes": [
							{"id": "IC_1", "author": {"login": "alice"}, "body": "Looks promising!", "authorAssociation": "MEMBER"}
						]},
						"reviews": {"nodes": [
							{"id": "RV_EMPTY", "author": {"login": "carol"}, "state": "COMMENTED", "body": ""},
							{"id": "RV_1", "author": {"login": "carol"}, "state": "CHANGES_REQUESTED", "body": "Please fix nil check."}
						]},
						"reviewThreads": {"nodes": [
							{
								"id": "PRRT_1",
								"path": "internal/ui/workspace.go",
								"line": 88,
								"originalLine": 88,
								"isResolved": false,
								"isOutdated": false,
								"comments": {"nodes": [
									{"id": "RC_1", "author": {"login": "carol"}, "body": "Guard against empty repo slug.", "diffHunk": "@@ -80,4 +80,6 @@\n+if slug == \"\" {}"}
								]}
							}
						]},
						"commits": {"nodes": [{
							"commit": {
								"statusCheckRollup": {
									"contexts": {"nodes": [
										{
											"__typename": "CheckRun",
											"name": "build",
											"status": "COMPLETED",
											"conclusion": "SUCCESS",
											"detailsUrl": "https://github.com/acme/kephal/actions/runs/99901/job/1"
										},
										{
											"__typename": "CheckRun",
											"name": "go-test",
											"status": "COMPLETED",
											"conclusion": "FAILURE",
											"detailsUrl": "https://github.com/acme/kephal/actions/runs/99902/job/2",
											"title": "TestWorkspace failed",
											"summary": "expected true, got false",
											"checkSuite": {"workflowRun": {"databaseId": 99902, "workflow": {"name": "CI"}}}
										},
										{
											"__typename": "StatusContext",
											"context": "deploy/preview",
											"state": "PENDING",
											"targetUrl": "https://preview.example.com"
										}
									]}
								}
							}
						}]}
					}
				}
			}
		}`), "", nil
	})

	raw, err := a.Handle(context.Background(), mustRPCReq(t, "github.pr.detail", GitHubDetailParams{
		Repo:   "acme/kephal",
		Number: 42,
	}))
	if err != nil {
		t.Fatalf("github.pr.detail failed: %v", err)
	}
	d := raw.(GitHubPRDetail)
	if d.Number != 42 || d.Author != "bob" || !strings.Contains(d.Body, "**Markdown**") {
		t.Fatalf("unexpected PR metadata: %+v", d)
	}
	if len(d.Files) != 2 || d.Files[0].Path != "internal/ui/workspace.go" {
		t.Fatalf("unexpected files: %+v", d.Files)
	}
	// Empty COMMENTED wrapper review should be filtered out.
	if len(d.Reviews) != 1 || d.Reviews[0].State != "CHANGES_REQUESTED" {
		t.Fatalf("unexpected reviews: %+v", d.Reviews)
	}
	if len(d.ReviewThreads) != 1 || d.ReviewThreads[0].ID != "PRRT_1" || d.ReviewThreads[0].Line != 88 || len(d.ReviewThreads[0].Comments) != 1 {
		t.Fatalf("unexpected review threads: %+v", d.ReviewThreads)
	}
	// Checks should be sorted: FAIL first, PENDING second, PASS third.
	if len(d.Checks) != 3 || d.Checks[0].Name != "go-test" || d.Checks[0].RunID != "99902" || d.Checks[0].Workflow != "CI" {
		t.Fatalf("expected failing go-test check sorted first with RunID 99902, got %+v", d.Checks)
	}
	if d.Checks[1].Name != "deploy/preview" || d.Checks[2].Name != "build" {
		t.Fatalf("unexpected check ordering: %+v", d.Checks)
	}
	if d.CheckSummary != "fail" || d.CheckFailCount != 1 || d.CheckPendingCount != 1 || d.CheckPassCount != 1 {
		t.Fatalf("unexpected check summary counts: %+v", d.GitHubPRSummary)
	}
}

func TestGitHubPRMutationsAndCheckLog(t *testing.T) {
	a := &App{}
	var seenCalls [][]string
	withFakeGH(t, "acme/kephal", "feat/pr-dock", func(ctx context.Context, ghBin, cwd string, args ...string) ([]byte, string, error) {
		seenCalls = append(seenCalls, append([]string(nil), args...))
		switch {
		case len(args) >= 2 && args[0] == "pr" && args[1] == "create":
			return []byte("https://github.com/acme/kephal/pull/77\n"), "", nil
		case len(args) >= 2 && args[0] == "run" && args[1] == "view":
			return []byte(strings.Repeat("FAIL: TestFoo\n", 1200)), "", nil
		default:
			return []byte(`{"ok":true}`), "", nil
		}
	})

	// 1. General comment
	if _, err := a.Handle(context.Background(), mustRPCReq(t, "github.pr.comment", GitHubCommentParams{
		Repo: "acme/kephal", Number: 42, Body: "Fixed!",
	})); err != nil {
		t.Fatalf("pr comment failed: %v", err)
	}
	// 2. Inline review thread reply
	if _, err := a.Handle(context.Background(), mustRPCReq(t, "github.pr.comment", GitHubCommentParams{
		Repo: "acme/kephal", Number: 42, Body: "Done in latest commit", ReplyThreadID: "PRRT_1",
	})); err != nil {
		t.Fatalf("pr thread reply failed: %v", err)
	}
	// 3. Resolve thread
	if _, err := a.Handle(context.Background(), mustRPCReq(t, "github.pr.resolve_thread", GitHubResolveThreadParams{
		Repo: "acme/kephal", ReviewThreadID: "PRRT_1", Resolve: true,
	})); err != nil {
		t.Fatalf("resolve thread failed: %v", err)
	}
	// 4. Approve review
	if _, err := a.Handle(context.Background(), mustRPCReq(t, "github.pr.review", GitHubReviewParams{
		Repo: "acme/kephal", Number: 42, Event: "APPROVE", Body: "LGTM",
	})); err != nil {
		t.Fatalf("review approve failed: %v", err)
	}
	// 5. Squash merge + delete branch
	if _, err := a.Handle(context.Background(), mustRPCReq(t, "github.pr.merge", GitHubMergeParams{
		Repo: "acme/kephal", Number: 42, Method: "squash", DeleteBranch: true,
	})); err != nil {
		t.Fatalf("pr merge failed: %v", err)
	}
	// 6. Create PR
	createdRaw, err := a.Handle(context.Background(), mustRPCReq(t, "github.pr.create", GitHubPRCreateParams{
		Repo: "acme/kephal", Title: "New feature", Body: "Details", Base: "main", Draft: true,
	}))
	if err != nil {
		t.Fatalf("pr create failed: %v", err)
	}
	created := createdRaw.(GitHubPRCreateResult)
	if created.Number != 77 || !strings.HasSuffix(created.URL, "/pull/77") {
		t.Fatalf("unexpected created PR: %+v", created)
	}
	// 7. Check log with truncation
	logRaw, err := a.Handle(context.Background(), mustRPCReq(t, "github.pr.check_log", GitHubCheckLogParams{
		Repo: "acme/kephal", DetailsURL: "https://github.com/acme/kephal/actions/runs/99902/job/2", CheckName: "go-test",
	}))
	if err != nil {
		t.Fatalf("pr check log failed: %v", err)
	}
	logRes := logRaw.(GitHubCheckLogResult)
	if logRes.RunID != "99902" || !logRes.Truncated || len(logRes.Log) > 10000 {
		t.Fatalf("expected truncated log with RunID 99902, got runID=%q truncated=%v len=%d", logRes.RunID, logRes.Truncated, len(logRes.Log))
	}

	// Verify merge flags passed to gh.
	mergeCall := strings.Join(seenCalls[4], " ")
	if !strings.Contains(mergeCall, "--squash") || !strings.Contains(mergeCall, "--delete-branch") {
		t.Fatalf("expected --squash --delete-branch in merge call, got %q", mergeCall)
	}
}

func TestGitHubIssuesListDetailCommentAndState(t *testing.T) {
	a := &App{}
	withFakeGH(t, "acme/kephal", "main", func(ctx context.Context, ghBin, cwd string, args ...string) ([]byte, string, error) {
		switch {
		case len(args) >= 2 && args[0] == "issue" && args[1] == "list":
			return []byte(`[
				{"number": 7, "title": "Markdown preview support", "state": "OPEN", "author": {"login": "alice"}, "url": "https://github.com/acme/kephal/issues/7", "labels": [{"name": "feature", "color": "a2eeef"}], "assignees": [{"login": "bob"}], "comments": [{"id": "1"}]}
			]`), "", nil
		case len(args) >= 2 && args[0] == "issue" && args[1] == "view":
			return []byte(`{
				"number": 7, "title": "Markdown preview support", "body": "# Need preview\nRender tables and code.", "state": "OPEN", "stateReason": "REOPENED",
				"author": {"login": "alice"}, "url": "https://github.com/acme/kephal/issues/7",
				"labels": [{"name": "feature", "color": "a2eeef"}], "assignees": [{"login": "bob"}], "milestone": {"title": "v1.2"},
				"reactionGroups": [{"content": "THUMBS_UP", "users": {"totalCount": 2}}],
				"comments": [{"id": "IC_7", "author": {"login": "bob"}, "authorAssociation": "OWNER", "body": "Working on it!", "reactionGroups": [{"content": "HEART", "users": {"totalCount": 1}}]}]
			}`), "", nil
		case len(args) >= 2 && args[0] == "issue" && (args[1] == "comment" || args[1] == "close" || args[1] == "reopen"):
			return []byte("ok"), "", nil
		default:
			return nil, "unexpected command", errors.New("unexpected")
		}
	})

	listRaw, err := a.Handle(context.Background(), mustRPCReq(t, "github.issue.list", GitHubListParams{Repo: "acme/kephal"}))
	if err != nil {
		t.Fatalf("issue list failed: %v", err)
	}
	list := listRaw.(GitHubIssueListResult)
	if len(list.Issues) != 1 || list.Issues[0].Number != 7 || list.Issues[0].CommentsCount != 1 {
		t.Fatalf("unexpected issue list: %+v", list)
	}

	detRaw, err := a.Handle(context.Background(), mustRPCReq(t, "github.issue.detail", GitHubDetailParams{Repo: "acme/kephal", Number: 7}))
	if err != nil {
		t.Fatalf("issue detail failed: %v", err)
	}
	det := detRaw.(GitHubIssueDetail)
	if det.Milestone != "v1.2" || len(det.Comments) != 1 || !strings.Contains(det.Body, "# Need preview") {
		t.Fatalf("unexpected issue detail: %+v", det)
	}
	if len(det.LabelDetails) != 1 || det.LabelDetails[0].Name != "feature" || det.LabelDetails[0].Color != "a2eeef" {
		t.Fatalf("expected colored label details, got %+v", det.LabelDetails)
	}
	if det.StateReason != "REOPENED" || len(det.Reactions) != 1 || det.Reactions[0].Content != "THUMBS_UP" || det.Reactions[0].Count != 2 {
		t.Fatalf("unexpected stateReason/reactions: reason=%q reactions=%+v", det.StateReason, det.Reactions)
	}
	if det.Comments[0].AuthorAssociation != "OWNER" || len(det.Comments[0].Reactions) != 1 || det.Comments[0].Reactions[0].Content != "HEART" {
		t.Fatalf("unexpected comment association/reactions: %+v", det.Comments[0])
	}

	if _, err := a.Handle(context.Background(), mustRPCReq(t, "github.issue.comment", GitHubCommentParams{Repo: "acme/kephal", Number: 7, Body: "Shipped!"})); err != nil {
		t.Fatalf("issue comment failed: %v", err)
	}
	if _, err := a.Handle(context.Background(), mustRPCReq(t, "github.issue.state", GitHubIssueStateParams{Repo: "acme/kephal", Number: 7, Action: "close"})); err != nil {
		t.Fatalf("issue close failed: %v", err)
	}
}

func TestGitHubPRListMissingGHGraceful(t *testing.T) {
	a := &App{}
	origBin, origGit := ghResolveBinFn, gitDetectFn
	t.Cleanup(func() {
		ghResolveBinFn = origBin
		gitDetectFn = origGit
	})
	ghResolveBinFn = func() string { return "" }
	gitDetectFn = func(dir string) (string, string) { return "acme/kephal", "main" }

	raw, err := a.Handle(context.Background(), mustRPCReq(t, "github.pr.list", GitHubListParams{Repo: "acme/kephal"}))
	if err != nil {
		t.Fatalf("missing gh should return structured result, not hard error: %v", err)
	}
	res := raw.(GitHubPRListResult)
	if res.GHAvailable || res.AuthError == "" {
		t.Fatalf("expected GHAvailable=false with helpful message, got %+v", res)
	}
}

func TestGitHubIssueListReturnsRealGHErrorOnPrivateRepoFailure(t *testing.T) {
	a := &App{}
	withFakeGH(t, "acme/private-repo", "main", func(ctx context.Context, ghBin, cwd string, args ...string) ([]byte, string, error) {
		return nil, "GraphQL: Could not resolve to a Repository", errors.New("exit status 1")
	})

	_, err := a.Handle(context.Background(), mustRPCReq(t, "github.issue.list", GitHubListParams{Repo: "acme/private-repo"}))
	if err == nil {
		t.Fatal("expected real gh CLI error to surface instead of falling through to public REST 404")
	}
	if !strings.Contains(err.Error(), "Could not resolve to a Repository") {
		t.Fatalf("unexpected error message: %v", err)
	}
}

func TestGitHubPRReviewReplyUsesStdinJSONForAtMention(t *testing.T) {
	a := &App{}
	origBin, origRunStdin, origGit := ghResolveBinFn, ghRunCmdWithStdinFn, gitDetectFn
	t.Cleanup(func() {
		ghResolveBinFn = origBin
		ghRunCmdWithStdinFn = origRunStdin
		gitDetectFn = origGit
	})
	ghResolveBinFn = func() string { return "/opt/homebrew/bin/gh" }
	gitDetectFn = func(dir string) (string, string) { return "acme/kephal", "main" }

	var gotArgs []string
	var gotStdin []byte
	ghRunCmdWithStdinFn = func(ctx context.Context, ghBin, cwd string, stdin []byte, args ...string) ([]byte, string, error) {
		gotArgs = append([]string(nil), args...)
		gotStdin = append([]byte(nil), stdin...)
		return []byte(`{"data":{"addPullRequestReviewThreadReply":{"comment":{"id":"C1"}}}}`), "", nil
	}

	replyBody := "@/etc/passwd and @alice please review"
	if _, err := a.Handle(context.Background(), mustRPCReq(t, "github.pr.comment", GitHubCommentParams{
		Repo:          "acme/kephal",
		Number:        2,
		Body:          replyBody,
		ReplyThreadID: "PRRT_99",
	})); err != nil {
		t.Fatalf("pr thread reply failed: %v", err)
	}

	joinedArgs := strings.Join(gotArgs, " ")
	if joinedArgs != "api graphql --input -" {
		t.Fatalf("expected 'api graphql --input -', got %q", joinedArgs)
	}
	var payload struct {
		Query     string            `json:"query"`
		Variables map[string]string `json:"variables"`
	}
	if err := json.Unmarshal(gotStdin, &payload); err != nil {
		t.Fatalf("unmarshal graphql stdin payload: %v (raw=%q)", err, string(gotStdin))
	}
	if payload.Variables["threadId"] != "PRRT_99" || payload.Variables["body"] != replyBody {
		t.Fatalf("unexpected graphql variables: %+v", payload.Variables)
	}
}

func TestBuildSilentGHAndGitCommandsConfigureNonInteractiveEnv(t *testing.T) {
	t.Setenv("GH_PROMPT_DISABLED", "0")
	t.Setenv("GH_PAGER", "less -R")
	t.Setenv("PAGER", "more")
	t.Setenv("GCM_INTERACTIVE", "always")
	t.Setenv("GIT_TERMINAL_PROMPT", "1")
	t.Setenv("GIT_ASKPASS", "/usr/bin/askpass")
	t.Setenv("SSH_ASKPASS", "/usr/bin/ssh-askpass")
	t.Setenv("SSH_ASKPASS_REQUIRE", "force")
	t.Setenv("GIT_DIR", "/tmp/bogus-git-dir")

	cmd := buildSilentGHCommand(context.Background(), "/opt/homebrew/bin/gh", "", nil, "pr", "list")
	if cmd.Stdin != nil {
		t.Fatalf("expected nil Stdin (os.DevNull) when no stdin payload is provided, got %T", cmd.Stdin)
	}
	if cmd.WaitDelay <= 0 {
		t.Fatalf("expected positive WaitDelay on gh command, got %v", cmd.WaitDelay)
	}
	envMap := make(map[string]string, len(cmd.Env))
	for _, kv := range cmd.Env {
		k, v, ok := strings.Cut(kv, "=")
		if ok {
			envMap[strings.ToUpper(k)] = v
		}
	}
	wantGH := map[string]string{
		"GH_PROMPT_DISABLED":    "1",
		"GH_NO_UPDATE_NOTIFIER": "1",
		"GH_SPINNER_DISABLED":   "1",
		"GH_PAGER":              "",
		"PAGER":                 "",
		"NO_COLOR":              "1",
		"CLICOLOR":              "0",
		"TERM":                  "dumb",
		"GIT_TERMINAL_PROMPT":   "0",
		"GIT_OPTIONAL_LOCKS":    "0",
		"GCM_INTERACTIVE":       "never",
		"GIT_ASKPASS":           "",
		"SSH_ASKPASS":           "",
		"SSH_ASKPASS_REQUIRE":   "never",
	}
	for k, want := range wantGH {
		got, ok := envMap[k]
		if !ok || got != want {
			t.Fatalf("gh env %s = %q (present=%v), want %q", k, got, ok, want)
		}
	}

	cmdWithStdin := buildSilentGHCommand(context.Background(), "/opt/homebrew/bin/gh", "", []byte(`{"query":"{}"}`), "api", "graphql", "--input", "-")
	if cmdWithStdin.Stdin == nil {
		t.Fatal("expected non-nil Stdin when payload is provided")
	}

	gitCmd := buildSilentGitCommand(context.Background(), t.TempDir(), "remote", "get-url", "origin")
	if gitCmd.WaitDelay <= 0 {
		t.Fatalf("expected positive WaitDelay on git command, got %v", gitCmd.WaitDelay)
	}
	gitEnv := make(map[string]string, len(gitCmd.Env))
	for _, kv := range gitCmd.Env {
		k, v, ok := strings.Cut(kv, "=")
		if ok {
			gitEnv[strings.ToUpper(k)] = v
		}
	}
	if _, leaked := gitEnv["GIT_DIR"]; leaked {
		t.Fatalf("expected GIT_DIR to be stripped from silent git env, got %q", gitEnv["GIT_DIR"])
	}
	for k, want := range map[string]string{
		"GIT_OPTIONAL_LOCKS":  "0",
		"GIT_TERMINAL_PROMPT": "0",
		"GCM_INTERACTIVE":     "never",
		"GIT_ASKPASS":         "",
		"SSH_ASKPASS":         "",
		"SSH_ASKPASS_REQUIRE": "never",
	} {
		if got, ok := gitEnv[k]; !ok || got != want {
			t.Fatalf("git env %s = %q (present=%v), want %q", k, got, ok, want)
		}
	}
}

func TestGitHubViewerLoginPopulatedOnFirstLoadAndCached(t *testing.T) {
	a := &App{}
	var viewerCalls atomic.Int32
	withFakeGH(t, "acme/kephal", "main", func(ctx context.Context, ghBin, cwd string, args ...string) ([]byte, string, error) {
		switch {
		case len(args) >= 2 && args[0] == "api" && args[1] == "user":
			viewerCalls.Add(1)
			return []byte("octocat\n"), "", nil
		case len(args) >= 2 && args[0] == "issue" && args[1] == "list":
			return []byte(`[{"number": 1, "title": "First", "state": "OPEN", "author": {"login": "octocat"}, "url": "https://github.com/acme/kephal/issues/1"}]`), "", nil
		case len(args) >= 2 && args[0] == "issue" && args[1] == "view":
			return []byte(`{"number": 1, "title": "First", "body": "Body", "state": "OPEN", "author": {"login": "octocat"}, "url": "https://github.com/acme/kephal/issues/1"}`), "", nil
		default:
			return nil, "unexpected command", errors.New("unexpected")
		}
	})

	listRaw, err := a.Handle(context.Background(), mustRPCReq(t, "github.issue.list", GitHubListParams{Repo: "acme/kephal"}))
	if err != nil {
		t.Fatalf("first issue list failed: %v", err)
	}
	list := listRaw.(GitHubIssueListResult)
	if list.ViewerLogin != "octocat" {
		t.Fatalf("expected ViewerLogin=octocat on very first load, got %q", list.ViewerLogin)
	}
	if got := viewerCalls.Load(); got != 1 {
		t.Fatalf("expected 1 gh api user call, got %d", got)
	}

	// Second list + detail must hit cache without spawning gh api user again.
	list2Raw, err := a.Handle(context.Background(), mustRPCReq(t, "github.issue.list", GitHubListParams{Repo: "acme/kephal"}))
	if err != nil {
		t.Fatalf("second issue list failed: %v", err)
	}
	if list2Raw.(GitHubIssueListResult).ViewerLogin != "octocat" {
		t.Fatalf("expected cached ViewerLogin=octocat on second list, got %q", list2Raw.(GitHubIssueListResult).ViewerLogin)
	}
	detRaw, err := a.Handle(context.Background(), mustRPCReq(t, "github.issue.detail", GitHubDetailParams{Repo: "acme/kephal", Number: 1}))
	if err != nil {
		t.Fatalf("issue detail failed: %v", err)
	}
	if detRaw.(GitHubIssueDetail).ViewerLogin != "octocat" {
		t.Fatalf("expected cached ViewerLogin=octocat on issue detail, got %q", detRaw.(GitHubIssueDetail).ViewerLogin)
	}
	if got := viewerCalls.Load(); got != 1 {
		t.Fatalf("expected viewer lookup to remain cached (1 call), got %d", got)
	}
	// REST fallback (ghBin == "") should still return any cached viewer login.
	if got := a.cachedGitHubViewerLogin(context.Background(), "", ""); got != "octocat" {
		t.Fatalf("expected cached viewer login when ghBin is empty, got %q", got)
	}
}

func TestGitHubViewerLoginNegativeCachesFailure(t *testing.T) {
	a := &App{}
	var viewerCalls atomic.Int32
	withFakeGH(t, "acme/kephal", "main", func(ctx context.Context, ghBin, cwd string, args ...string) ([]byte, string, error) {
		switch {
		case len(args) >= 2 && args[0] == "api" && args[1] == "user":
			viewerCalls.Add(1)
			return nil, "not logged in", errors.New("exit status 1")
		case len(args) >= 2 && args[0] == "issue" && args[1] == "list":
			return []byte(`[{"number": 1, "title": "First", "state": "OPEN", "author": {"login": "alice"}, "url": "https://github.com/acme/kephal/issues/1"}]`), "", nil
		case len(args) >= 2 && args[0] == "issue" && args[1] == "view":
			return []byte(`{"number": 1, "title": "First", "body": "Body", "state": "OPEN", "author": {"login": "alice"}, "url": "https://github.com/acme/kephal/issues/1"}`), "", nil
		default:
			return nil, "unexpected command", errors.New("unexpected")
		}
	})

	for i := 0; i < 2; i++ {
		raw, err := a.Handle(context.Background(), mustRPCReq(t, "github.issue.list", GitHubListParams{Repo: "acme/kephal"}))
		if err != nil {
			t.Fatalf("issue list #%d failed: %v", i+1, err)
		}
		if raw.(GitHubIssueListResult).ViewerLogin != "" {
			t.Fatalf("expected empty ViewerLogin on failed lookup, got %q", raw.(GitHubIssueListResult).ViewerLogin)
		}
	}
	detRaw, err := a.Handle(context.Background(), mustRPCReq(t, "github.issue.detail", GitHubDetailParams{Repo: "acme/kephal", Number: 1}))
	if err != nil {
		t.Fatalf("issue detail failed: %v", err)
	}
	if detRaw.(GitHubIssueDetail).ViewerLogin != "" {
		t.Fatalf("expected empty ViewerLogin on issue detail after failure, got %q", detRaw.(GitHubIssueDetail).ViewerLogin)
	}
	if got := viewerCalls.Load(); got != 1 {
		t.Fatalf("expected failed viewer lookup to be negative-cached (1 call), got %d", got)
	}
}
