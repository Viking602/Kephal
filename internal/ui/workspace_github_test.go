package ui

import (
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"

	"vortex/internal/app"
	"vortex/internal/workspace"
)

func settleFrames(t *testing.T, tester *ui.Tester, maxDur time.Duration) {
	t.Helper()
	tester.Frame()
	for elapsed := time.Duration(0); tester.FramePending() && elapsed < maxDur; elapsed += 16 * time.Millisecond {
		tester.Advance(16 * time.Millisecond)
	}
	if tester.FramePending() {
		t.Fatalf("UI did not settle to 0 FPS within %v", maxDur)
	}
}

func mustClick(t *testing.T, tester *ui.Tester, label string) {
	t.Helper()
	if err := tester.Click(label); err != nil {
		t.Fatalf("Click(%q) failed: %v (visible texts: %v)", label, err, tester.Texts())
	}
}

func TestRightPanelCindyT3LauncherTabsAndExpand(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace = true
	s.prefs.ShowChecks = false
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.page = wsPageFiles

	tester := ui.NewTester(s.view, 1360, 860)
	tester.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	settleFrames(t, tester, 900*time.Millisecond)

	// Default open tabs must include Files, Changes, PR, Issues.
	if len(s.wsOpenTabs) < 4 {
		t.Fatalf("expected at least 4 default open tabs, got %v", s.wsOpenTabs)
	}

	// Open Cindy/T3 panel launcher via '+' button.
	mustClick(t, tester, "打开面板")
	settleFrames(t, tester, 600*time.Millisecond)
	if s.page != wsPageLauncher {
		t.Fatalf("expected wsPageLauncher (%d), got %d", wsPageLauncher, s.page)
	}
	if !tester.HasText("打开面板") || !tester.HasText("Pull Requests") || !tester.HasText("Issues") {
		t.Fatalf("expected Cindy/T3 launcher texts to be visible")
	}

	// Open Browser panel from launcher.
	mustClick(t, tester, "浏览器")
	settleFrames(t, tester, 600*time.Millisecond)
	if s.page != wsPageBrowser {
		t.Fatalf("expected wsPageBrowser (%d) after launcher click, got %d", wsPageBrowser, s.page)
	}

	// Toggle expand/restore width button.
	mustClick(t, tester, "展开面板")
	settleFrames(t, tester, 600*time.Millisecond)
	if !s.wsExpanded {
		t.Fatal("expected s.wsExpanded=true after clicking expand")
	}
	mustClick(t, tester, "恢复分栏")
	settleFrames(t, tester, 600*time.Millisecond)
	if s.wsExpanded {
		t.Fatal("expected s.wsExpanded=false after restoring split")
	}

	// Close active Browser tab -> should switch away cleanly.
	mustClick(t, tester, "关闭标签页")
	settleFrames(t, tester, 600*time.Millisecond)
	if s.page == wsPageBrowser {
		t.Fatal("expected Browser tab to close and switch away")
	}

	// Verify ReduceMotion also settles cleanly to 0 FPS.
	tester.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	mustClick(t, tester, "打开面板")
	settleFrames(t, tester, 350*time.Millisecond)
}

func TestWorkspaceMarkdownPreviewAndSourceToggle(t *testing.T) {
	if !isMarkdownPath("README.md") || !isMarkdownPath("docs/guide.MARKDOWN") || !isMarkdownPath("notes.mdx") {
		t.Fatal("expected .md/.markdown/.mdx to be recognized as Markdown")
	}
	if isMarkdownPath("main.go") {
		t.Fatal("main.go must not be treated as Markdown")
	}

	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace = true
	s.page = wsPageFiles

	pv := s.panel(s.selected)
	mdContent := "# Vortex Architecture\n\nSupports **PR review**, `CI watch`, and live Markdown preview.\n\n- Item A\n- Item B\n"
	pv.file = workspace.File{Path: "README.md", Text: mdContent}
	buf := editor.NewBuffer(mdContent)
	pv.edit = &editor.State{Buffer: buf, Font: ui.Font{Family: s.codeFontFamily(), Size: 13}, SoftWrap: true}

	tester := ui.NewTester(s.view, 1360, 860)
	tester.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	settleFrames(t, tester, 400*time.Millisecond)

	// Opening a Markdown file must default to Preview mode.
	if !pv.mdPreview {
		t.Fatal("expected pv.mdPreview=true by default for README.md")
	}
	if !tester.HasText("预览") || !tester.HasText("源码") {
		t.Fatal("expected Preview / Source segmented toggle in Markdown file header")
	}
	if !tester.HasText("Vortex Architecture") {
		t.Fatal("expected rendered Markdown heading text in preview mode")
	}

	// Switch to Source mode.
	mustClick(t, tester, "源码")
	settleFrames(t, tester, 400*time.Millisecond)
	if pv.mdPreview {
		t.Fatal("expected pv.mdPreview=false after clicking Source")
	}

	// Switch back to Preview mode.
	mustClick(t, tester, "预览")
	settleFrames(t, tester, 400*time.Millisecond)
	if !pv.mdPreview {
		t.Fatal("expected pv.mdPreview=true after clicking Preview")
	}
}

func TestWorkspacePRPanelFullWorkflowAndMonitorFix(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace = true
	s.page = wsPagePR

	pv := s.panel(s.selected)
	pv.gh.ensureDefaults()
	pv.gh.repoSlug = "acme/vortex"
	pv.gh.branch = "feat/pr-dock"
	pv.gh.ghAvailable = true
	pv.gh.ghAuthed = true
	pv.gh.prLoaded = true

	summary := app.GitHubPRSummary{
		Number:            42,
		Title:             "Right dock PR, Issue & Markdown preview",
		State:             "OPEN",
		Author:            "bob",
		HeadRef:           "feat/pr-dock",
		BaseRef:           "main",
		URL:               "https://github.com/acme/vortex/pull/42",
		CreatedAt:         now.Add(-2 * time.Hour),
		UpdatedAt:         now.Add(-10 * time.Minute),
		Additions:         320,
		Deletions:         45,
		ChangedFiles:      2,
		CommentsCount:     2,
		ReviewDecision:    "CHANGES_REQUESTED",
		Mergeable:         "MERGEABLE",
		MergeStateStatus:  "UNSTABLE",
		Labels:            []string{"ui", "github"},
		CheckSummary:      "fail",
		CheckPassCount:    1,
		CheckFailCount:    1,
		CheckPendingCount: 0,
		IsCurrentBranch:   true,
	}
	pv.gh.prList = []app.GitHubPRSummary{summary}
	pv.gh.prDetail = &app.GitHubPRDetail{
		GitHubPRSummary: summary,
		RepoSlug:        "acme/vortex",
		CurrentBranch:   "feat/pr-dock",
		Body:            "## What changed\n- Added **Cindy/T3** right panel\n- Added PR merge & CI monitor",
		Reviewers:       []string{"carol"},
		Files: []app.GitHubPRFile{
			{Path: "internal/ui/workspace.go", Additions: 200, Deletions: 40, Status: "modified"},
			{Path: "README.md", Additions: 120, Deletions: 5, Status: "modified"},
		},
		Comments: []app.GitHubComment{
			{ID: "IC_1", Author: "alice", Body: "Nice layout!", CreatedAt: now.Add(-45 * time.Minute), AuthorAssociation: "MEMBER"},
		},
		Reviews: []app.GitHubReview{
			{ID: "RV_1", Author: "carol", State: "CHANGES_REQUESTED", Body: "Please handle empty slug.", SubmittedAt: now.Add(-30 * time.Minute)},
		},
		ReviewThreads: []app.GitHubReviewThread{
			{
				ID:         "PRRT_1",
				Path:       "internal/ui/workspace.go",
				Line:       88,
				DiffHunk:   "@@ -85,3 +85,5 @@\n+func prPanel() {}",
				IsResolved: false,
				Comments: []app.GitHubComment{
					{ID: "RC_1", Author: "carol", Body: "Guard empty slug here.", CreatedAt: now.Add(-30 * time.Minute)},
				},
			},
		},
		Checks: []app.GitHubCheck{
			{Name: "go-test", Workflow: "CI", Status: "COMPLETED", Conclusion: "FAILURE", RunID: "99902", Summary: "TestWorkspace failed"},
			{Name: "go-vet", Workflow: "CI", Status: "COMPLETED", Conclusion: "SUCCESS", RunID: "99901"},
		},
	}
	pv.gh.prCheckLogs["go-test"] = "--- FAIL: TestWorkspace\n    expected true, got false"

	tester := ui.NewTester(s.view, 1440, 920)
	tester.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	settleFrames(t, tester, 400*time.Millisecond)

	// PR List view renders current-branch PR.
	if !tester.HasText("Right dock PR, Issue & Markdown preview") {
		t.Fatal("expected PR title in PR list")
	}

	// Open PR #42 detail.
	mustClick(t, tester, "Right dock PR, Issue & Markdown preview")
	settleFrames(t, tester, 400*time.Millisecond)
	if pv.gh.prSelected != 42 {
		t.Fatalf("expected prSelected=42, got %d", pv.gh.prSelected)
	}
	if !tester.HasText("internal/ui/workspace.go:88") {
		t.Fatal("expected inline review thread file & line to be rendered")
	}

	// Dispatch review feedback repair prompt to Agent.
	beforeRuns := len(s.snapshot.Runs)
	mustClick(t, tester, "修复评审意见 (1)")
	settleFrames(t, tester, 300*time.Millisecond)
	if len(s.snapshot.Runs) != beforeRuns+1 {
		t.Fatalf("expected review fix dispatch to create a run, before=%d after=%d", beforeRuns, len(s.snapshot.Runs))
	}
	if !strings.Contains(s.snapshot.Runs[0].Input, "Guard empty slug here.") {
		t.Fatalf("dispatched review prompt missing review comment: %q", s.snapshot.Runs[0].Input)
	}

	// Switch to Checks & Fix sub-tab, toggle Watch + Auto-fix, open log, and dispatch CI repair.
	mustClick(t, tester, "检查与修复")
	settleFrames(t, tester, 300*time.Millisecond)
	mustClick(t, tester, "持续监测")
	mustClick(t, tester, "CI 失败时自动派发修复")
	mustClick(t, tester, "查看失败日志")
	settleFrames(t, tester, 300*time.Millisecond)
	if !pv.gh.prWatchEnabled || !pv.gh.prWatchAutoFix || !pv.gh.prCheckLogOpen["go-test"] {
		t.Fatalf("expected watch=%v autofix=%v logOpen=%v", pv.gh.prWatchEnabled, pv.gh.prWatchAutoFix, pv.gh.prCheckLogOpen["go-test"])
	}

	beforeRuns = len(s.snapshot.Runs)
	mustClick(t, tester, "监测修复 CI")
	settleFrames(t, tester, 300*time.Millisecond)
	if len(s.snapshot.Runs) != beforeRuns+1 {
		t.Fatalf("expected CI fix dispatch to create a run, before=%d after=%d", beforeRuns, len(s.snapshot.Runs))
	}
	if !strings.Contains(s.snapshot.Runs[0].Input, "TestWorkspace") {
		t.Fatalf("dispatched CI fix prompt missing failure log: %q", s.snapshot.Runs[0].Input)
	}

	// Switch to Changed files sub-tab.
	mustClick(t, tester, "变更文件")
	settleFrames(t, tester, 300*time.Millisecond)
	if !tester.HasText("README.md") {
		t.Fatal("expected changed file README.md in Files sub-tab")
	}

	// Trigger Merge PR -> must ask for confirmation first, then mark merged on confirm.
	mustClick(t, tester, "合并 PR")
	settleFrames(t, tester, 300*time.Millisecond)
	if !s.needsConfirm || s.confirm == nil {
		t.Fatal("expected merge button to open confirmation dialog")
	}
	s.confirm()
	s.needsConfirm = false
	settleFrames(t, tester, 300*time.Millisecond)
	if pv.gh.prDetail.State != "MERGED" {
		t.Fatalf("expected PR state MERGED after confirm, got %q", pv.gh.prDetail.State)
	}

	// Clean up watch state.
	pv.gh.stopWatch()
}

func TestWorkspaceIssuePanelAndAgentDispatch(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace = true
	s.page = wsPageIssues

	pv := s.panel(s.selected)
	pv.gh.ensureDefaults()
	pv.gh.repoSlug = "acme/vortex"
	pv.gh.ghAvailable = true
	pv.gh.ghAuthed = true
	pv.gh.issueLoaded = true
	iss := app.GitHubIssueSummary{
		Number:        7,
		Title:         "Support Markdown preview in workspace",
		State:         "open",
		Author:        "alice",
		URL:           "https://github.com/acme/vortex/issues/7",
		CreatedAt:     now.Add(-3 * time.Hour),
		UpdatedAt:     now.Add(-15 * time.Minute),
		Labels:        []string{"enhancement"},
		CommentsCount: 1,
	}
	pv.gh.issueList = []app.GitHubIssueSummary{iss}
	pv.gh.issueDetail = &app.GitHubIssueDetail{
		GitHubIssueSummary: iss,
		RepoSlug:           "acme/vortex",
		Body:               "Please render `.md` files with headings and syntax-highlighted code blocks.",
		Milestone:          "v1.2",
		Comments: []app.GitHubComment{
			{ID: "IC_7", Author: "bob", Body: "Great idea, adding Preview/Source toggle.", CreatedAt: now.Add(-15 * time.Minute)},
		},
	}

	tester := ui.NewTester(s.view, 1440, 920)
	tester.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	settleFrames(t, tester, 400*time.Millisecond)

	if !tester.HasText("Support Markdown preview in workspace") {
		t.Fatal("expected issue title in Issue list")
	}
	mustClick(t, tester, "Support Markdown preview in workspace")
	settleFrames(t, tester, 400*time.Millisecond)
	if pv.gh.issueSelected != 7 {
		t.Fatalf("expected issueSelected=7, got %d", pv.gh.issueSelected)
	}

	// Test inline comment submission in demo mode.
	pv.gh.issueCommentDraft = "Implemented with Preview/Source toggle!"
	s.submitIssueComment(s.selected, pv, 7)
	if len(pv.gh.issueDetail.Comments) != 2 {
		t.Fatalf("expected 2 issue comments after submit, got %d", len(pv.gh.issueDetail.Comments))
	}

	// Dispatch Issue to Agent.
	beforeRuns := len(s.snapshot.Runs)
	mustClick(t, tester, "交给 Agent 处理")
	settleFrames(t, tester, 300*time.Millisecond)
	if len(s.snapshot.Runs) != beforeRuns+1 {
		t.Fatalf("expected Work on Issue to dispatch run, before=%d after=%d", beforeRuns, len(s.snapshot.Runs))
	}
	if !strings.Contains(s.snapshot.Runs[0].Input, "Issue #7") {
		t.Fatalf("dispatched issue prompt missing Issue #7: %q", s.snapshot.Runs[0].Input)
	}
}
