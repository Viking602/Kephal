package ui

import (
	"fmt"
	"image/png"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/workspace"
)

func TestWorkspaceMarkdownPreviewRelativeLink(t *testing.T) {
	s := demoDesktop()
	s.prefs.ShowChecks, s.prefs.ShowWorkspace = false, false
	s.snapshot.Approvals, s.snapshot.Runs = nil, nil
	s.snapshot.Threads[0].Worktree = t.TempDir()
	dir := t.TempDir()
	md := filepath.Join(dir, "report.md")
	source := filepath.Join(dir, "asset_hw_device.go")
	if err := os.WriteFile(md, []byte("# Contract design\n\nSee [Source file](asset_hw_device.go)."), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(source, []byte("package inventory"), 0o600); err != nil {
		t.Fatal(err)
	}
	tt, ctx := newUITesterWithContext(s.view, 1440, 900)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	ctx.Post(func() {
		s.openWorkspacePage(wsPageFiles)
		s.openFileEditor(s.selected, md)
	})
	settleFrames(t, tt, 450*time.Millisecond)
	pv := s.panel(s.selected)
	if !s.prefs.ShowWorkspace || s.page != wsPageFiles || pv.file.Path != md || !pv.mdPreview || pv.edit == nil || !pv.edit.ReadOnly {
		t.Fatalf("expected the workspace to open a read-only Markdown preview, got page %d and file %q", s.page, pv.file.Path)
	}
	link, ok := tt.AccessByRole(ui.RoleLink, "Source file")
	if !ok {
		t.Fatal("missing relative source link in the preview")
	}
	tt.ClickAt(link.Bounds.Center())
	if pv.file.Path != source || pv.edit == nil || !pv.edit.ReadOnly || pv.edit.Buffer.String() != "package inventory" {
		t.Fatalf("relative link opened %q, want read-only source %q", pv.file.Path, source)
	}
}

func settleFrames(t *testing.T, tester *ui.Tester, maxDur time.Duration) {
	t.Helper()
	tester.Frame()
	for elapsed := time.Duration(0); tester.FrameRequested() && elapsed < maxDur; elapsed += 16 * time.Millisecond {
		tester.Advance(16 * time.Millisecond)
	}
	if tester.FrameRequested() {
		t.Fatalf("UI did not settle to 0 FPS within %v", maxDur)
	}
}

func mustClick(t *testing.T, tester *ui.Tester, label string) {
	t.Helper()
	if err := tester.Click(label); err != nil {
		t.Fatalf("Click(%q) failed: %v (visible texts: %v)", label, err, tester.Texts())
	}
}

func TestRightPanelFirstOpenCindyT3LauncherTabsAndExpand(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil

	tester, viewContext := newUITesterWithContext(s.view, 1360, 860)
	tester.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	settleFrames(t, tester, 900*time.Millisecond)

	// First open via toggleWorkspacePanel must open directly into the serene Cindy/T3
	// frosted-glass "添加面板" launcher with zero pre-crowded tabs.
	viewContext.Post(s.toggleWorkspacePanel)
	settleFrames(t, tester, 900*time.Millisecond)
	if !s.prefs.ShowWorkspace || s.page != wsPageLauncher {
		t.Fatalf("expected first-open launcher (show=%v page=%d)", s.prefs.ShowWorkspace, s.page)
	}
	if len(s.wsOpenTabs) != 0 {
		t.Fatalf("expected empty tab bar on first open, got %v", s.wsOpenTabs)
	}
	if !tester.HasText("添加面板") || !tester.HasText("Pull Requests") || !tester.HasText("Issues") {
		t.Fatalf("expected Cindy/T3 launcher texts to be visible")
	}

	// Open Browser panel from launcher -> adds ONLY Browser tab.
	mustClick(t, tester, "浏览器")
	settleFrames(t, tester, 600*time.Millisecond)
	if s.page != wsPageBrowser || len(s.wsOpenTabs) != 1 || s.wsOpenTabs[0] != wsPageBrowser {
		t.Fatalf("expected only Browser tab open, got page=%d tabs=%v", s.page, s.wsOpenTabs)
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

	// Closing the last open tab cleanly returns to the Cindy/T3 launcher canvas.
	mustClick(t, tester, "关闭标签页")
	settleFrames(t, tester, 600*time.Millisecond)
	if s.page != wsPageLauncher || len(s.wsOpenTabs) != 0 {
		t.Fatalf("expected closing last tab to return to launcher, got page=%d tabs=%v", s.page, s.wsOpenTabs)
	}

	// Verify ReduceMotion also settles cleanly to 0 FPS.
	tester.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	mustClick(t, tester, "文件浏览器")
	settleFrames(t, tester, 350*time.Millisecond)
	if s.page != wsPageFiles {
		t.Fatalf("expected wsPageFiles after clicking 文件浏览器, got %d", s.page)
	}

	// Open Terminal from right-panel launcher -> opens directly as a right-panel tab
	// instead of toggling the bottom drawer.
	mustClick(t, tester, "打开面板")
	settleFrames(t, tester, 350*time.Millisecond)
	mustClick(t, tester, s.tr("Open integrated session terminal in right panel"))
	settleFrames(t, tester, 350*time.Millisecond)
	if s.page != wsPageTerminal {
		t.Fatalf("expected wsPageTerminal in right panel after clicking 终端, got %d", s.page)
	}
	if len(s.wsOpenTabs) != 2 || s.wsOpenTabs[1] != wsPageTerminal {
		t.Fatalf("expected Terminal added as right-panel tab alongside Files, got %v", s.wsOpenTabs)
	}
	if s.prefs.ShowChecks {
		t.Fatalf("expected bottom drawer to stay closed when opening Terminal in right panel")
	}
	if !tester.HasText("打开终端") {
		t.Fatalf("expected right-panel terminal view rendered, visible: %v", tester.Texts())
	}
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
	mdContent := "# Kephal Architecture\n\nSupports **PR review**, `CI watch`, and live Markdown preview.\n\n- Item A\n- Item B\n"
	s.showFileInEditor(pv, workspace.File{Path: "README.md", Text: mdContent})

	tester := ui.NewTester(s.view, 1360, 860)
	tester.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	settleFrames(t, tester, 400*time.Millisecond)

	if !pv.mdPreview {
		t.Fatal("expected pv.mdPreview=true by default for README.md")
	}
	if !tester.HasText("预览") || !tester.HasText("源码") {
		t.Fatal("expected Preview / Source segmented toggle in Markdown file header")
	}
	if !tester.HasText("Kephal Architecture") {
		t.Fatal("expected rendered Markdown heading text in preview mode")
	}

	mustClick(t, tester, "源码")
	settleFrames(t, tester, 400*time.Millisecond)
	if pv.mdPreview {
		t.Fatal("expected pv.mdPreview=false after clicking Source")
	}

	mustClick(t, tester, "预览")
	settleFrames(t, tester, 400*time.Millisecond)
	if !pv.mdPreview {
		t.Fatal("expected pv.mdPreview=true after clicking Preview")
	}
}

func TestWorkspaceFileToolbarAndReadingSurface(t *testing.T) {
	const width, height = minWorkspacePaneWidth, 340
	for _, mode := range []struct {
		name string
		dark bool
	}{{"light", false}, {"dark", true}} {
		t.Run(mode.name, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Language = "en"
			s.prefs.Appearance = mode.name
			s.prefs.Wallpaper = wallpaperPresetRef("alpine-dusk")
			s.prefs.ShowWorkspace, s.page = true, wsPageFiles
			s.wsOpenTabs = []int{wsPageTerminal, wsPageFiles}
			thread := domain.Thread{ID: "file-toolbar-thread", ProjectID: s.project, Worktree: t.TempDir(), Branch: "main"}
			s.snapshot.Threads = []domain.Thread{thread}
			s.selected = thread.ID
			pv := s.panel(thread.ID)
			pv.dir = "workspace/directory-with-a-long-name/another-long-directory/source"
			pv.files = []workspace.FileNode{
				{Name: "cmd", Path: pv.dir + "/cmd", Directory: true},
				{Name: "go.mod", Path: pv.dir + "/go.mod"},
				{Name: "README.md", Path: pv.dir + "/README.md"},
			}
			pv.rxInit().files.Set(pv.files)
			p := resolvePalette("spring-missive", mode.dark, ui.Preferences{})
			p.Wallpaper = presetWallpaperBitmap("alpine-dusk", true)
			tt, viewContext := newUITesterWithContext(func() {
				c := ui.Current()
				c.SetTheme(themeConfigFor("spring-missive").Theme(mode.dark))
				ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill)).Draw(func(pt *ui.Painter, r ui.Rect) {
					drawThemeBackdropRounded(pt, r, p, 0)
				}).Children(func() { s.workspace(func() bool { return false }) })
			}, width, height)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()
			saveShotIfRequested(t, "right-files-list-"+mode.name, tt.Image())
			current, hasCurrent := tt.Find("source")
			open, hasOpen := tt.AccessByRole(ui.RoleButton, s.tr("Open folder"))
			if !hasCurrent || !hasOpen || current.W < 35 || current.X+current.W > open.Bounds.X {
				t.Fatalf("current folder is clipped or overlaps the file actions at %.0f DIP: %+v", width, current)
			}
			filter, ok := tt.AccessByRole(ui.RoleTextField, s.tr("Filter files…"))
			if !ok || !tt.HasText("go.mod") || !tt.HasText("README.md") {
				t.Fatalf("missing file filter or entries: %v", tt.Texts())
			}
			tt.ClickAt(ui.Point{X: filter.Bounds.X + 15, Y: filter.Bounds.Y + 8})
			tt.Type("go.mod")
			if pv.fileFilter != "go.mod" || !tt.HasText("go.mod") || tt.HasText("README.md") {
				t.Fatalf("file filter did not narrow the list: %v", tt.Texts())
			}

			viewContext.Post(func() {
				s.showFileInEditor(pv, workspace.File{Path: pv.dir + "/go.mod", Text: "module example.org/workbench\n\ngo 1.27.4\n\nrequire example.org/widget v1.2.0\n"})
			})
			tt.Resize(540, height)
			tt.Frame()
			img := tt.Image()
			bg := img.RGBAAt(img.Bounds().Dx()/2, img.Bounds().Dy()-20)
			if ratio := contrastRatio(pv.edit.Theme.Text, style.RGB(bg.R, bg.G, bg.B)); ratio < 4.5 {
				t.Fatalf("file text contrast is %.2f on the rendered reading surface", ratio)
			}
			saveShotIfRequested(t, "right-files-editor-"+mode.name, img)

			file := workspace.File{Path: pv.dir + "/long-file-browser-documentation-guide.md", Text: "# File browser\n\nEdit or preview Markdown."}
			viewContext.Post(func() { s.showFileInEditor(pv, file) })
			tt.Resize(width, height)
			tt.Frame()
			saveShotIfRequested(t, "right-files-markdown-"+mode.name, tt.Image())
			var lastEdge, lastY float32
			for _, label := range []string{"Back to files", "Reload", "Save", "Preview", "Source"} {
				button, ok := tt.AccessByRole(ui.RoleButton, s.tr(label))
				bounds := button.Bounds
				if !ok || bounds.W < 22 || (bounds.Y < lastY+4 && bounds.X < lastEdge) || bounds.X+bounds.W > width {
					t.Fatalf("file toolbar button %q is clipped or overlaps at %.0f DIP: %+v (previous edge %.1f)", label, width, bounds, lastEdge)
				}
				lastEdge, lastY = bounds.X+bounds.W, bounds.Y
			}
			save, _ := tt.AccessByRole(ui.RoleButton, s.tr("Save"))
			if !save.Disabled || !pv.mdPreview {
				t.Fatal("a freshly opened Markdown file should show Preview with Save disabled")
			}
			mustClick(t, tt, s.tr("Source"))
			if pv.mdPreview {
				t.Fatal("Source did not activate the editor")
			}
			pv.edit.Buffer.Set(file.Text + "\n\nUnsaved edits.")
			tt.Frame()
			save, _ = tt.AccessByRole(ui.RoleButton, s.tr("Save"))
			if save.Disabled {
				t.Fatal("Save stayed disabled after editing")
			}
			mustClick(t, tt, s.tr("Back to files"))
			if !s.needsConfirm || pv.file.Path != file.Path {
				t.Fatal("going back should confirm before discarding edits")
			}
		})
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
	pv.gh.repoSlug = "acme/kephal"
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
		URL:               "https://github.com/acme/kephal/pull/42",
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
		RepoSlug:        "acme/kephal",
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

	tester, viewContext := newUITesterWithContext(s.view, 1440, 920)
	tester.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	settleFrames(t, tester, 400*time.Millisecond)

	if !tester.HasText("Right dock PR, Issue & Markdown preview") {
		t.Fatal("expected PR title in PR list")
	}

	mustClick(t, tester, "Right dock PR, Issue & Markdown preview")
	settleFrames(t, tester, 400*time.Millisecond)
	if pv.gh.prSelected != 42 {
		t.Fatalf("expected prSelected=42, got %d", pv.gh.prSelected)
	}
	if !tester.HasText("internal/ui/workspace.go:88") {
		t.Fatal("expected inline review thread file & line to be rendered")
	}
	if tester.HasText("功能说明") {
		t.Fatal("PR body should render directly on canvas without a redundant '功能说明' header card")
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

	// Open Liquid Glass merge strategy popover and switch to Rebase + Delete branch.
	mustClick(t, tester, "合并方式")
	settleFrames(t, tester, 300*time.Millisecond)
	mustClick(t, tester, "Rebase 合并")
	settleFrames(t, tester, 300*time.Millisecond)
	if pv.gh.prMergeMethod != "rebase" {
		t.Fatalf("expected prMergeMethod='rebase', got %q", pv.gh.prMergeMethod)
	}

	// Trigger Merge PR -> must ask for confirmation first, then mark merged on confirm.
	mustClick(t, tester, "合并 PR")
	settleFrames(t, tester, 300*time.Millisecond)
	if !s.needsConfirm || s.confirm == nil {
		t.Fatal("expected merge button to open confirmation dialog")
	}
	viewContext.Post(func() {
		s.confirm()
		s.setNeedsConfirm(false)
	})
	settleFrames(t, tester, 300*time.Millisecond)
	if pv.gh.prDetail.State != "MERGED" {
		t.Fatalf("expected PR state MERGED after confirm, got %q", pv.gh.prDetail.State)
	}

	viewContext.Post(func() {
		pv.gh.stopWatch()
		pv.bumpGH()
	})
	tester.Frame()
}

func TestWorkspaceIssuePanelAndAgentDispatch(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace = true
	s.page = wsPageIssues

	pv := s.panel(s.selected)
	pv.gh.ensureDefaults()
	pv.gh.repoSlug = "acme/kephal"
	pv.gh.ghAvailable = true
	pv.gh.ghAuthed = true
	pv.gh.issueLoaded = true
	iss := app.GitHubIssueSummary{
		Number:        7,
		Title:         "Support Markdown preview in workspace",
		State:         "open",
		Author:        "alice",
		URL:           "https://github.com/acme/kephal/issues/7",
		CreatedAt:     now.Add(-3 * time.Hour),
		UpdatedAt:     now.Add(-15 * time.Minute),
		Labels:        []string{"enhancement"},
		CommentsCount: 1,
	}
	pv.gh.issueList = []app.GitHubIssueSummary{iss}
	pv.gh.issueDetail = &app.GitHubIssueDetail{
		GitHubIssueSummary: iss,
		RepoSlug:           "acme/kephal",
		Body:               "Please render `.md` files with headings and syntax-highlighted code blocks.",
		Milestone:          "v1.2",
		Comments: []app.GitHubComment{
			{ID: "IC_7", Author: "bob", Body: "Great idea, adding Preview/Source toggle.", CreatedAt: now.Add(-15 * time.Minute)},
		},
	}

	tester, viewContext := newUITesterWithContext(s.view, 1440, 920)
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

	viewContext.Post(func() {
		pv.gh.issueCommentDraft = "Implemented with Preview/Source toggle!"
		pv.bumpGH()
		s.submitIssueComment(s.selected, pv, 7)
	})
	tester.Frame()
	if len(pv.gh.issueDetail.Comments) != 2 {
		t.Fatalf("expected 2 issue comments after submit, got %d", len(pv.gh.issueDetail.Comments))
	}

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

func TestWorkspacePRAndIssueLoadingAndEmptyStates(t *testing.T) {
	s := demoDesktop()
	// Make background fixture runs idle so FrameRequested() strictly verifies workspace loading motion vs 0 FPS at rest.
	for i := range s.snapshot.Runs {
		s.snapshot.Runs[i].State = domain.Completed
	}
	s.snapshot.Approvals = nil
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace = true
	s.page = wsPagePR

	pv := s.panel(s.selected)
	pv.gh.ensureDefaults()
	pv.gh.repoSlug = "acme/kephal"
	pv.gh.ghAvailable = true
	pv.gh.ghAuthed = true
	pv.gh.prLoaded = false
	pv.gh.prLoading = true
	pv.gh.prList = nil

	tester, viewContext := newUITesterWithContext(s.view, 1440, 920)
	tester.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tester.Frame()

	// 1. PR list loading: must show animated loading skeleton, never blank.
	if !tester.HasText("正在加载 Pull Requests…") {
		t.Fatal("expected animated loading label when PR list is fetching")
	}
	if !tester.FrameRequested() {
		t.Fatal("expected PR list loading view to actively schedule animation frames")
	}

	// ReduceMotion must keep loading text visible while staying at 0 FPS.
	tester.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	settleFrames(t, tester, 250*time.Millisecond)
	if !tester.HasText("正在加载 Pull Requests…") {
		t.Fatal("expected loading label under ReduceMotion")
	}
	if tester.FrameRequested() {
		t.Fatal("expected 0 FPS under ReduceMotion while loading")
	}

	// 2. Empty PR list once finished -> clear empty state + 0 FPS at rest.
	tester.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	viewContext.Post(func() {
		pv.gh.prLoading = false
		pv.gh.prLoaded = true
		pv.bumpGH()
	})
	settleFrames(t, tester, 450*time.Millisecond)
	if !tester.HasText("当前筛选下暂无 Pull Request") {
		t.Fatal("expected clear empty state when PR list has zero items")
	}
	if tester.FrameRequested() {
		t.Fatal("expected PR empty state to settle strictly to 0 FPS at rest")
	}

	// 3. Entering PR detail while loading -> animated detail skeleton + active frames.
	viewContext.Post(func() {
		pv.gh.prSelected = 99
		pv.gh.prDetail = nil
		pv.gh.prDetailLoading = true
		pv.bumpGH()
	})
	tester.Frame()
	if !tester.HasText("正在加载 PR 详情…") {
		t.Fatal("expected PR detail loading indicator when opening a PR")
	}
	if !tester.FrameRequested() {
		t.Fatal("expected PR detail loader to actively animate instead of staying static")
	}

	// 4. PR detail finishes loading -> transitions smoothly and settles to 0 FPS at rest.
	viewContext.Post(func() {
		pv.gh.prDetailLoading = false
		pv.gh.prDetail = &app.GitHubPRDetail{
			GitHubPRSummary: app.GitHubPRSummary{
				Number:  99,
				Title:   "Animated PR detail entrance",
				State:   "OPEN",
				Author:  "viking",
				HeadRef: "feat/motion",
				BaseRef: "main",
			},
			Body: "Hello animated PR detail.",
		}
		pv.bumpGH()
	})
	settleFrames(t, tester, 500*time.Millisecond)
	if !tester.HasText("Animated PR detail entrance") {
		t.Fatal("expected PR detail title after load completes")
	}
	if tester.FrameRequested() {
		t.Fatal("expected loaded PR detail view to settle strictly to 0 FPS at rest")
	}

	// 5. Failed/empty PR detail fallback -> clear retry state, never blank.
	viewContext.Post(func() {
		pv.gh.prDetail = nil
		pv.gh.prDetailLoading = false
		pv.bumpGH()
	})
	settleFrames(t, tester, 450*time.Millisecond)
	if !tester.HasText("暂未加载到该 PR 详情") {
		t.Fatal("expected empty/retry fallback when PR detail could not load")
	}

	// 6. Issue list loading -> animated skeleton; then empty state; then Issue detail loading.
	viewContext.Post(func() {
		pv.gh.issueLoaded = false
		pv.gh.issueLoading = true
		pv.gh.issueList = nil
		pv.bumpGH()
		s.setPage(wsPageIssues)
	})
	tester.Frame()
	if !tester.HasText("正在加载 Issues…") {
		t.Fatal("expected animated loading label for Issues list")
	}
	if !tester.FrameRequested() {
		t.Fatal("expected Issues list loading view to animate")
	}
	viewContext.Post(func() {
		pv.gh.issueLoading = false
		pv.gh.issueLoaded = true
		pv.bumpGH()
	})
	settleFrames(t, tester, 450*time.Millisecond)
	if !tester.HasText("当前筛选下暂无 Issue") {
		t.Fatal("expected empty state when Issues list is empty")
	}
	viewContext.Post(func() {
		pv.gh.issueSelected = 12
		pv.gh.issueDetail = nil
		pv.gh.issueDetailLoading = true
		pv.bumpGH()
	})
	tester.Frame()
	if !tester.HasText("正在加载 Issue 详情…") {
		t.Fatal("expected animated loading view when opening an Issue")
	}
	if !tester.FrameRequested() {
		t.Fatal("expected Issue detail loading view to animate")
	}

	// 7. Files loading & empty states.
	viewContext.Post(func() {
		pv.files = nil
		pv.rxInit().files.Set(nil)
		s.setFileRequest(pv, true, "")
		s.setPage(wsPageFiles)
	})
	tester.Frame()
	if !tester.HasText("正在加载文件列表…") {
		t.Fatal("expected animated loading view for file list")
	}
	if !tester.FrameRequested() {
		t.Fatal("expected file list loading view to animate")
	}
	viewContext.Post(func() { s.setFileRequest(pv, false, "") })
	settleFrames(t, tester, 450*time.Millisecond)
	if !tester.HasText("此目录为空。") {
		t.Fatal("expected empty state when directory is empty")
	}

	// 8. Stale requestFile must be cleared after openFile so a later directory refresh shows file-list loader.
	viewContext.Post(func() { s.openFile(s.selected, "README.md") })
	tester.Frame()
	if pv.requestFile != "" {
		t.Fatalf("expected openFile to clear requestFile after finishing, got %q", pv.requestFile)
	}
	viewContext.Post(func() {
		pv.files = nil
		pv.rxInit().files.Set(nil)
		s.setFileRequest(pv, true, "")
	})
	tester.Frame()
	if !tester.HasText("正在加载文件列表…") || tester.HasText("正在加载文件…") {
		t.Fatalf("expected directory loader instead of stale file-open loader, texts=%v", tester.Texts())
	}

	// 9. Watch CI auto-fix guard: active queued/running session run prevents duplicate dispatch.
	beforeRuns := len(s.snapshot.Runs)
	viewContext.Post(func() {
		pv.gh.prFixingCI = false
		pv.gh.prWatchEnabled = true
		pv.gh.prWatchAutoFix = true
		pv.gh.prWatchPR = 99
		pv.gh.prCheckLogs["go-test"] = "FAIL"
		pv.bumpGH()
		s.triggerPRCheckFix(domain.Thread{ID: s.selected}, pv, app.GitHubPRDetail{
			GitHubPRSummary: app.GitHubPRSummary{Number: 99, Title: "Watch Guard"},
			Checks:          []app.GitHubCheck{{Name: "go-test", Status: "COMPLETED", Conclusion: "FAILURE"}},
		}, "")
	})
	tester.Frame()
	if len(s.snapshot.Runs) != beforeRuns+1 {
		t.Fatalf("expected initial CI fix dispatch to enqueue 1 run, got delta=%d", len(s.snapshot.Runs)-beforeRuns)
	}
	if !s.hasActiveRunForWorkspaceTarget(s.selected) {
		t.Fatal("expected hasActiveRunForWorkspaceTarget to report active queued CI fix run")
	}
	viewContext.Post(func() {
		pv.gh.stopWatch()
		pv.bumpGH()
	})
	tester.Frame()
}

func TestWorkspaceLauncherOpeningStartsGradually(t *testing.T) {
	for _, width := range []int{1560, 1050} {
		t.Run(fmt.Sprint(width), func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Appearance = "light"
			s.prefs.Sidebar = 240
			s.prefs.ShowWorkspace = false
			s.prefs.ShowChecks = false
			s.prefs.Wallpaper = wallpaperPresetRef("celestial-bloom")
			s.snapshot.Approvals = nil
			s.snapshot.Runs = nil
			tt := ui.NewTester(s.view, float32(width), 850)
			settleFrames(t, tt, 600*time.Millisecond)
			closed := tt.Image()
			closedInput, _ := tt.Find(s.tr("Message"))
			if err := tt.Click(s.tr("Toggle workspace panel")); err != nil {
				t.Fatal(err)
			}
			first := tt.Image()
			for range 6 {
				tt.Frame()
			}
			mid := tt.Image()
			midInput, _ := tt.Find(s.tr("Message"))
			settleFrames(t, tt, 600*time.Millisecond)
			opened := tt.Image()
			if !s.prefs.ShowWorkspace || s.page != wsPageLauncher || !tt.HasText(s.tr("Review & diff")) || tt.FrameRequested() {
				t.Fatal("workspace launcher did not settle after opening")
			}
			saveShotIfRequested(t, fmt.Sprintf("workspace-%d-closed", width), closed)
			saveShotIfRequested(t, fmt.Sprintf("workspace-%d-opening", width), first)
			saveShotIfRequested(t, fmt.Sprintf("workspace-%d-mid", width), mid)
			saveShotIfRequested(t, fmt.Sprintf("workspace-%d-open", width), opened)
			fullChange := avgRegionRGBDiff(closed, opened, width-248, 120, width-32, 650, 3)
			firstChange := avgRegionRGBDiff(closed, first, width-248, 120, width-32, 650, 3)
			midChange := avgRegionRGBDiff(closed, mid, width-248, 120, width-32, 650, 3)
			midToOpen := avgRegionRGBDiff(mid, opened, width-248, 120, width-32, 650, 3)
			if fullChange < 3 || firstChange > fullChange*0.35 || midChange < firstChange+1 || midToOpen < 2 {
				t.Fatalf("workspace should ease in from the first frame, RGB change first=%.2f middle=%.2f settled=%.2f", firstChange, midChange, fullChange)
			}
			if !s.workbench.wsOverlayOpen {
				openInput, _ := tt.Find(s.tr("Message"))
				if midInput.X <= openInput.X+1 || midInput.X >= closedInput.X-1 {
					t.Fatalf("conversation should yield space during opening: closed=%.1f middle=%.1f open=%.1f", closedInput.X, midInput.X, openInput.X)
				}
			}
		})
	}
}

func TestWorkspaceTogglePreservesMainIslandWithoutFlashOrRemount(t *testing.T) {
	setup := func(sidebarW float32) *desktop {
		s := demoDesktop()
		for i := range s.snapshot.Runs {
			s.snapshot.Runs[i].State = domain.Completed
		}
		s.snapshot.Approvals = nil
		s.prefs.ShowWorkspace = false
		s.prefs.Sidebar = sidebarW
		s.sessionSwitchGen = 5 // non-zero generation that would replay/flash if atelier-main-island remounted
		return s
	}

	// 1. Wide desktop (1440x920): clicking the topbar right-panel toggle smoothly opens and closes
	//    the docked workspace without remounting atelier-main-island, without changing header tint
	//    or scroll-to-end stability, and settles strictly to 0 FPS.
	s := setup(sidebarDefaultWidth)
	tester := ui.NewTester(s.view, 1440, 920)
	tester.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tester.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	settleFrames(t, tester, 600*time.Millisecond)

	sess := s.session(s.selected)
	wasAtEnd := sess.listPinnedEnd
	hdrSampleX, hdrSampleY := int(sidebarDefaultWidth+56), 64
	basePx := tester.Image().RGBAAt(hdrSampleX, hdrSampleY)

	if err := tester.Click(s.tr("Toggle workspace panel")); err != nil {
		t.Fatalf("click topbar workspace toggle to open: %v", err)
	}
	tester.Frame()
	if !s.prefs.ShowWorkspace {
		t.Fatal("expected workspace panel to open after clicking topbar toggle")
	}
	for frame := range 25 {
		tester.Advance(16 * time.Millisecond)
		if s.workbench.wsOverlayOpen {
			t.Fatalf("frame %d (wide open): unexpected overlay scrim during docked animation", frame)
		}
		if sess.listPinnedEnd != wasAtEnd {
			t.Fatalf("frame %d (wide open): timeline AtEnd flickered from %v to %v", frame, wasAtEnd, sess.listPinnedEnd)
		}
		px := tester.Image().RGBAAt(hdrSampleX, hdrSampleY)
		if absInt(int(px.R)-int(basePx.R)) > 10 || absInt(int(px.G)-int(basePx.G)) > 10 || absInt(int(px.B)-int(basePx.B)) > 10 {
			t.Fatalf("frame %d (wide open): main island header flashed from %+v to %+v", frame, basePx, px)
		}
	}
	settleFrames(t, tester, 600*time.Millisecond)
	if tester.FrameRequested() {
		t.Fatal("expected 0 FPS after workspace open settles")
	}
	openInput, _ := tester.Find(s.tr("Message"))

	if err := tester.Click(s.tr("Toggle workspace panel")); err != nil {
		t.Fatalf("click topbar workspace toggle to close: %v", err)
	}
	if s.prefs.ShowWorkspace {
		t.Fatal("expected workspace panel to close after second topbar toggle click")
	}
	firstClosedFrame := tester.Image()
	var midCloseInput ui.Rect
	for frame := range 25 {
		tester.Frame()
		if frame == 4 {
			midCloseInput, _ = tester.Find(s.tr("Message"))
		}
		if s.workbench.wsOverlayOpen {
			t.Fatalf("frame %d (wide close): unexpected overlay scrim during docked close", frame)
		}
		if sess.listPinnedEnd != wasAtEnd {
			t.Fatalf("frame %d (wide close): timeline AtEnd flickered from %v to %v", frame, wasAtEnd, sess.listPinnedEnd)
		}
	}
	settleFrames(t, tester, 600*time.Millisecond)
	if tester.FrameRequested() {
		t.Fatal("expected 0 FPS after workspace close settles")
	}
	settledClosedFrame := tester.Image()
	if diff := avgRegionRGBDiff(firstClosedFrame, settledClosedFrame, 1110, 110, 1400, 270, 3); diff < 2 {
		t.Fatalf("workspace vanished without playing its exit (RGB difference %.2f)", diff)
	}
	closedInput, _ := tester.Find(s.tr("Message"))
	if midCloseInput.X <= openInput.X+1 || midCloseInput.X >= closedInput.X-1 {
		t.Fatalf("conversation should regain space during dismissal: open=%.1f middle=%.1f closed=%.1f", openInput.X, midCloseInput.X, closedInput.X)
	}

	// 2. Medium desktop (1160x760 with 260px sidebar): opening and closing workspace yields the
	//    sidebar cleanly to 216px while staying docked from Frame 1 to Frame N (never flashing an
	//    overlay scrim mid-transition).
	sm := setup(260)
	tm := ui.NewTester(sm.view, 1160, 760)
	tm.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tm.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	settleFrames(t, tm, 600*time.Millisecond)

	if err := tm.Click(sm.tr("Toggle workspace panel")); err != nil {
		t.Fatalf("click topbar workspace toggle on 1160px window: %v", err)
	}
	tm.Frame()
	for frame := range 25 {
		tm.Advance(16 * time.Millisecond)
		if sm.workbench.wsOverlayOpen {
			t.Fatalf("frame %d (1160px open): unexpected overlay scrim flash while sidebar yields", frame)
		}
	}
	settleFrames(t, tm, 600*time.Millisecond)
	if tm.FrameRequested() {
		t.Fatal("expected 0 FPS after 1160px workspace open settles")
	}

	if err := tm.Click(sm.tr("Toggle workspace panel")); err != nil {
		t.Fatalf("click topbar workspace toggle to close on 1160px window: %v", err)
	}
	tm.Frame()
	for frame := range 25 {
		tm.Advance(16 * time.Millisecond)
		if sm.workbench.wsOverlayOpen {
			t.Fatalf("frame %d (1160px close): unexpected overlay scrim flash while sidebar re-expands", frame)
		}
	}
	settleFrames(t, tm, 600*time.Millisecond)
	if tm.FrameRequested() {
		t.Fatal("expected 0 FPS after 1160px workspace close settles")
	}
}

func TestWorkspaceOverlayDoesNotOverflowWhenCollapsingSidebar(t *testing.T) {
	// Medium window (1050x760) with expanded 240px sidebar:
	// - Expanded sidebar leaves stageW = 1050 - 240 - 30 = 780px (< 914px dock floor), so an open
	//   workspace MUST stay in overlay mode with its scrim.
	// - Collapsed 48px rail leaves stageW = 1050 - 48 - 30 = 972px (>= 914px), so once the rail
	//   animation frees enough live stage width the workspace transitions cleanly into a docked split.
	const (
		winW     = 1050
		winH     = 760
		dockNeed = minConversationPaneWidth + minWorkspacePaneWidth + atelierStageGapWidth
	)
	s := demoDesktop()
	for i := range s.snapshot.Runs {
		s.snapshot.Runs[i].State = domain.Completed
	}
	s.snapshot.Approvals = nil
	s.prefs.Sidebar = 240
	s.prefs.SidebarHidden = false
	s.prefs.ShowWorkspace = true

	tt, viewContext := newUITesterWithContext(s.view, winW, winH)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	settleFrames(t, tt, 600*time.Millisecond)

	if !s.workbench.wsOverlayOpen {
		t.Fatal("expected workspace to settle in overlay mode on 1050px window with expanded sidebar")
	}
	if _, hasSplit := tt.AccessByRole(ui.RoleSplitter, s.tr("Resize workspace")); hasSplit {
		t.Fatal("unexpected settled workspace splitter while sidebar is expanded on 1050px window")
	}

	assertFrameGeometry := func(phase string, frame int) (liveStageW float32, hasSplit bool) {
		sbDiv, okSB := tt.AccessByRole(ui.RoleSplitter, s.tr("Resize sidebar"))
		if !okSB {
			t.Fatalf("%s frame %d: missing sidebar splitter", phase, frame)
		}
		stageLeft := sbDiv.Bounds.X + sbDiv.Bounds.W
		stageRight := float32(winW) - 10
		liveStageW = stageRight - stageLeft
		wsDiv, okWS := tt.AccessByRole(ui.RoleSplitter, s.tr("Resize workspace"))
		if liveStageW < dockNeed-0.5 {
			if !s.workbench.wsOverlayOpen {
				t.Fatalf("%s frame %d: overlay scrim vanished prematurely at liveStageW=%.1f (< %.0f)", phase, frame, liveStageW, dockNeed)
			}
			if okWS {
				t.Fatalf("%s frame %d: settled docked splitter appeared prematurely at liveStageW=%.1f (< %.0f): bounds=%+v", phase, frame, liveStageW, dockNeed, wsDiv.Bounds)
			}
		}
		if okWS {
			convW := wsDiv.Bounds.X - stageLeft
			wsW := stageRight - (wsDiv.Bounds.X + wsDiv.Bounds.W)
			if convW < minConversationPaneWidth-1 || wsW < minWorkspacePaneWidth-1 {
				t.Fatalf("%s frame %d: docked split overflowed liveStageW=%.1f (convW=%.1f, wsW=%.1f, splitter=%+v)",
					phase, frame, liveStageW, convW, wsW, wsDiv.Bounds)
			}
		}
		return liveStageW, okWS
	}

	// 1. Collapse the sidebar while workspace is already fully open: overlay must persist until the
	//    live stage actually reaches dockNeed, never overflowing panes mid-animation.
	viewContext.Post(func() { s.setSidebarHidden(true) })
	tt.Frame()
	sawOverlayDuringCollapse := false
	for frame := range 25 {
		liveW, _ := assertFrameGeometry("collapse", frame)
		if liveW < dockNeed-0.5 && s.workbench.wsOverlayOpen {
			sawOverlayDuringCollapse = true
		}
		tt.Frame()
	}
	if !sawOverlayDuringCollapse {
		t.Fatal("expected collapse animation to keep overlay scrim while sidebar is still wide")
	}
	settleFrames(t, tt, 600*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("expected 0 FPS after sidebar collapse settles")
	}
	if s.workbench.wsOverlayOpen {
		t.Fatal("expected workspace to dock cleanly once sidebar settled at 48px rail")
	}
	if _, okWS := assertFrameGeometry("collapse-settled", 0); !okWS {
		t.Fatal("expected settled docked workspace splitter once sidebar collapsed to 48px rail")
	}

	// 2. Re-expand the sidebar: docked split must hand back to overlay before overflowing.
	viewContext.Post(func() { s.setSidebarHidden(false) })
	tt.Frame()
	for frame := range 25 {
		tt.Advance(16 * time.Millisecond)
		assertFrameGeometry("expand", frame)
	}
	settleFrames(t, tt, 600*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("expected 0 FPS after sidebar re-expansion settles")
	}
	if !s.workbench.wsOverlayOpen {
		t.Fatal("expected workspace to return to overlay mode once expanded sidebar settles")
	}

	if err := tt.Click(s.tr("Toggle workspace panel")); err != nil {
		t.Fatalf("close overlay workspace: %v", err)
	}
	firstClose := tt.Image()
	for range 5 {
		tt.Advance(16 * time.Millisecond)
	}
	midClose := tt.Image()
	if !s.workbench.wsOverlayOpen {
		t.Fatal("expected the overlay workspace to still be sliding out mid-dismissal")
	}
	settleFrames(t, tt, 600*time.Millisecond)
	if s.workbench.wsOverlayOpen || tt.FrameRequested() {
		t.Fatal("expected the overlay workspace to clear and stop drawing after dismissal")
	}
	if diff := avgRegionRGBDiff(firstClose, midClose, 650, 110, 980, 290, 3); diff < 2 {
		t.Fatalf("expected the overlay workspace to move while closing (RGB difference %.2f)", diff)
	}
	if diff := avgRegionRGBDiff(midClose, tt.Image(), winW-9, 110, winW, 290, 1); diff > 1.5 {
		t.Fatalf("overlay workspace painted outside the stage while closing (RGB difference %.2f)", diff)
	}
}

func TestWorkspaceCollapseFadesCohesivelyWithoutDetachedGap(t *testing.T) {
	s := demoDesktop()
	for i := range s.snapshot.Runs {
		s.snapshot.Runs[i].State = domain.Completed
	}
	s.snapshot.Approvals = nil
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.Sidebar = sidebarDefaultWidth

	tt := ui.NewTester(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	settleFrames(t, tt, 600*time.Millisecond)

	// Open right launcher panel and settle.
	if err := tt.Click(s.tr("Toggle workspace panel")); err != nil {
		t.Fatalf("open workspace panel: %v", err)
	}
	settleFrames(t, tt, 600*time.Millisecond)
	openImg := tt.Image()
	openClosedMsg, _ := tt.Find(s.tr("Message"))

	// Trigger collapse and capture mid-collapse frame (~32ms).
	if err := tt.Click(s.tr("Toggle workspace panel")); err != nil {
		t.Fatalf("close workspace panel: %v", err)
	}
	tt.Frame()
	midImg := tt.Image()
	midMsg, _ := tt.Find(s.tr("Message"))

	settleFrames(t, tt, 600*time.Millisecond)
	settledImg := tt.Image()
	if tt.FrameRequested() {
		t.Fatal("expected 0 FPS after workspace collapse settles")
	}

	// Main pane should be smoothly expanding mid-collapse.
	if midMsg.W <= openClosedMsg.W+1 {
		t.Fatalf("expected main composer to expand mid-collapse: openW=%.1f midW=%.1f", openClosedMsg.W, midMsg.W)
	}
	// Right island surface itself (not only its inner text) must fade cohesively
	// toward the background mid-collapse, rather than remaining a 100% opaque slab.
	openVsSettled := avgRegionRGBDiff(openImg, settledImg, 1260, 740, 1340, 820, 2)
	midVsOpen := avgRegionRGBDiff(openImg, midImg, 1260, 740, 1340, 820, 2)
	midVsSettled := avgRegionRGBDiff(midImg, settledImg, 1260, 740, 1340, 820, 2)
	if openVsSettled > 2 && (midVsOpen < 0.8 || midVsSettled < 0.8) {
		t.Fatalf("expected right island background to fade smoothly mid-collapse: openVsSettled=%.2f midVsOpen=%.2f midVsSettled=%.2f",
			openVsSettled, midVsOpen, midVsSettled)
	}
}

func TestWorkspaceIssueGitHubStyleLayoutAndInteractions(t *testing.T) {
	now := time.Now()
	makeFixture := func(appearance string) (*desktop, domain.Thread, *panelView) {
		s := demoDesktop()
		for i := range s.snapshot.Runs {
			s.snapshot.Runs[i].State = domain.Completed
		}
		s.snapshot.Approvals = nil
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = appearance
		s.prefs.Language = "zh-Hans"
		s.prefs.ShowWorkspace = true
		s.page = wsPageIssues

		th, _ := s.current()
		pv := s.panel(th.ID)
		pv.gh.ensureDefaults()
		pv.gh.repoSlug = "Viking602/Kephal"
		pv.gh.viewerLogin = "Viking602"
		pv.gh.ghAvailable = true
		pv.gh.ghAuthed = true
		pv.gh.issueLoaded = true
		iss := app.GitHubIssueSummary{
			Number: 7,
			Title:  "[功能请求] 为 Agent 任务状态添加桌面通知",
			State:  "open",
			Author: "Murkiness4095",
			URL:    "https://github.com/Viking602/Kephal/issues/7",
			CreatedAt: now.Add(-13 * time.Hour),
			UpdatedAt: now.Add(-2 * time.Hour),
			Labels: []string{"enhancement", "desktop"},
			LabelDetails: []app.GitHubLabel{
				{Name: "enhancement", Color: "a2eeef"},
				{Name: "desktop", Color: "0e8a16"},
			},
			Assignees:     []string{"Viking602"},
			CommentsCount: 1,
		}
		pv.gh.issueList = []app.GitHubIssueSummary{iss}
		pv.gh.issueSelected = 7
		pv.gh.issueDetail = &app.GitHubIssueDetail{
			GitHubIssueSummary: iss,
			RepoSlug:           "Viking602/Kephal",
			ViewerLogin:        "Viking602",
			Body: "## 功能需求\n\n为 Kephal 桌面端增加系统桌面通知，让用户切换到其他窗口或暂时离开时，也能及时知道 Agent 任务状态变化。\n\n## 建议行为\n\n- Agent 回合或任务完成时发送通知。\n- Agent 因需要用户确认、补充信息或授权而暂停时发送通知。\n- 点击通知后打开 Kephal，并定位到对应会话或任务。",
			Milestone:          "v0.9",
			Reactions: []app.GitHubReaction{
				{Content: "THUMBS_UP", Count: 3},
				{Content: "ROCKET", Count: 1},
			},
			Comments: []app.GitHubComment{
				{
					ID:                "IC_1",
					Author:            "Viking602",
					AuthorAssociation: "OWNER",
					Body:              "计划中，将在下个版本支持原生通知、按事件类型开关以及点击直达会话。",
					CreatedAt:         now.Add(-2 * time.Hour),
					Reactions:         []app.GitHubReaction{{Content: "HEART", Count: 1}},
				},
			},
		}
		return s, th, pv
	}

	assertInsideWidth := func(t *testing.T, tt *ui.Tester, maxW float32, labels ...string) {
		t.Helper()
		for _, lbl := range labels {
			r, ok := tt.Find(lbl)
			if !ok {
				t.Fatalf("expected element %q to be visible, texts=%v", lbl, tt.Texts())
			}
			if r.X < -0.5 || r.X+r.W > maxW+0.5 {
				t.Fatalf("element %q overflows horizontal bounds [0, %.1f]: rect=%+v", lbl, maxW, r)
			}
		}
	}

	for _, tc := range []struct {
		name       string
		appearance string
		w, h       float32
	}{
		{"desktop-light", "light", 720, 920},
		{"narrow-light", "light", 460, 720},
		{"desktop-dark", "dark", 720, 920},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s, th, pv := makeFixture(tc.appearance)
			tt, c := newTesterWithContext(func() {
				_, p := s.applyTheme()
				ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(p.PanelOpaque)).Children(func() {
					s.issuePanel(p, th, pv)
				})
			}, tc.w, tc.h)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			settleFrames(t, tt, 300*time.Millisecond)

			if shotDir := strings.TrimSpace(os.Getenv("KEPHAL_ISSUE_SHOT_DIR")); shotDir != "" {
				_ = os.MkdirAll(shotDir, 0o755)
				if f, err := os.Create(filepath.Join(shotDir, "issue-"+tc.name+".png")); err == nil {
					_ = png.Encode(f, tt.Image())
					_ = f.Close()
				}
			}

			// Verify zero right-edge clipping on header controls, status, timeline metadata, and docked composer.
			assertInsideWidth(t, tt, tc.w,
				"交给 Agent 处理",
				"在 GitHub 中打开",
				"刷新",
				"更多操作",
				"开放",
				"作者",
				"所有者",
				"编写",
				"预览",
				"关闭 Issue",
				"评论",
			)

			// Verify bottom composer is docked cleanly at the bottom (no huge dead void underneath).
			submitNode, ok := tt.AccessByRole(ui.RoleButton, "评论")
			if !ok {
				t.Fatal("missing Comment submit button")
			}
			submitRect := submitNode.Bounds
			if submitRect.Y+submitRect.H < tc.h-40 {
				t.Fatalf("expected composer docked near bottom of panel (h=%.1f), got submit bottom=%.1f", tc.h, submitRect.Y+submitRect.H)
			}

			// Verify Write <-> Preview tab switching in composer.
			mustClick(t, tt, "预览")
			tt.Frame()
			if !pv.gh.issueCommentPreview || !tt.HasText("暂无可预览内容") {
				t.Fatalf("expected empty preview placeholder after clicking Preview tab, preview=%v texts=%v", pv.gh.issueCommentPreview, tt.Texts())
			}
			c.Post(func() {
				pv.gh.issueCommentDraft = "**预览测试** 已就绪"
				pv.bumpGH()
			})
			tt.Frame()
			if !tt.HasText("预览测试") {
				t.Fatalf("expected rendered markdown preview text, texts=%v", tt.Texts())
			}
			mustClick(t, tt, "编写")
			tt.Frame()
			if pv.gh.issueCommentPreview {
				t.Fatal("expected Write tab to exit preview mode")
			}

			// Verify bottom Close Issue button prompts confirmation.
			mustClick(t, tt, "关闭 Issue")
			tt.Frame()
			if !s.needsConfirm {
				t.Fatal("expected Close Issue button in composer footer to request confirmation")
			}
		})
	}
}
