package ui

import (
	"image/png"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"

	"kephal/internal/domain"
	"kephal/internal/workspace"
)

func TestBuildGitGraphTopology(t *testing.T) {
	// Diamond merge topology:
	//   c4 (HEAD, merge: parents c3, c2)
	//   c3 (main: parent c1)
	//   c2 (feat: parent c1)
	//   c1 (root: no parents)
	commits := []workspace.GitCommitInfo{
		{Hash: "c4", ShortHash: "c400001", Parents: []string{"c3", "c2"}, IsHead: true},
		{Hash: "c3", ShortHash: "c300001", Parents: []string{"c1"}},
		{Hash: "c2", ShortHash: "c200001", Parents: []string{"c1"}},
		{Hash: "c1", ShortHash: "c100001", Parents: nil},
	}

	rows := buildGitGraph(commits)
	if len(rows) != 4 {
		t.Fatalf("expected 4 graph rows, got %d", len(rows))
	}

	// Merge commit c4 sits on lane 0 and spawns 2 outgoing edges (straight to lane 0, fork to lane 1).
	if !rows[0].IsHead || !rows[0].IsMerge || rows[0].Lane != 0 || len(rows[0].OutEdges) != 2 {
		t.Fatalf("unexpected merge row[0]: %+v", rows[0])
	}
	if rows[0].OutEdges[0].ToCol != 0 || rows[0].OutEdges[1].ToCol != 1 {
		t.Fatalf("expected merge outgoing edges to lanes 0 and 1, got %+v", rows[0].OutEdges)
	}

	// c3 sits on lane 0 while lane 1 passes straight through expecting c2.
	if rows[1].Lane != 0 || len(rows[1].PassCols) != 1 || rows[1].PassCols[0].Col != 1 {
		t.Fatalf("expected c3 on lane 0 with pass-through lane 1, got %+v", rows[1])
	}

	// c2 sits on lane 1 and curves back into lane 0 (which already expects c1).
	if rows[2].Lane != 1 || len(rows[2].OutEdges) != 1 || rows[2].OutEdges[0].FromCol != 1 || rows[2].OutEdges[0].ToCol != 0 {
		t.Fatalf("expected c2 on lane 1 curving back to lane 0, got %+v", rows[2])
	}

	// Root commit c1 sits on lane 0 with no outgoing edges.
	if rows[3].Lane != 0 || len(rows[3].OutEdges) != 0 {
		t.Fatalf("expected root commit c1 on lane 0 with 0 outgoing edges, got %+v", rows[3])
	}
}

func seedDemoGitLog(pv *panelView, th domain.Thread) {
	now := time.Now().Unix()
	gl := &pv.gitLog
	gl.ensureDefaults()
	gl.targetKey = "thread:" + th.ID + ":" + strings.TrimSpace(th.Worktree)
	gl.loaded = true
	gl.isGit = true
	gl.currentBranch = "main"
	gl.headHash = "9f3b21a7d4c081a2e5f192b84c3d11e0a9123401"
	gl.upstream = "origin/main"
	gl.ahead = 2
	gl.behind = 1
	gl.branchesLoaded = true
	gl.branches = []workspace.GitBranchInfo{
		{Name: "main", Current: true, Upstream: "origin/main", Commit: "9f3b21a"},
		{Name: "feat/git4idea-log", Commit: "7c12e4b"},
		{Name: "fix/bezier-lanes", Commit: "4a88f10"},
		{Name: "origin/release-0.9", Remote: true, Commit: "2d09c33"},
	}
	gl.commits = []workspace.GitCommitInfo{
		{
			Hash:        "9f3b21a7d4c081a2e5f192b84c3d11e0a9123401",
			ShortHash:   "9f3b21a",
			Parents:     []string{"5e2a90c7d4c081a2e5f192b84c3d11e0a9123402", "7c12e4b7d4c081a2e5f192b84c3d11e0a9123403"},
			AuthorName:  "Alice Lin",
			AuthorEmail: "alice@kephal.dev",
			AuthorUnix:  now - 420,
			Subject:     "Merge branch 'feat/git4idea-log' into main",
			IsHead:      true,
			Refs: []workspace.GitRefInfo{
				{Name: "main", Kind: workspace.GitRefHead, Current: true},
				{Name: "origin/main", Kind: workspace.GitRefRemote},
			},
		},
		{
			Hash:        "7c12e4b7d4c081a2e5f192b84c3d11e0a9123403",
			ShortHash:   "7c12e4b",
			Parents:     []string{"4a88f107d4c081a2e5f192b84c3d11e0a9123404"},
			AuthorName:  "Marcus Chen",
			AuthorEmail: "marcus@kephal.dev",
			AuthorUnix:  now - 3800,
			Subject:     "feat(ui): render IntelliJ-style commit graph & ref pills",
			Refs: []workspace.GitRefInfo{
				{Name: "feat/git4idea-log", Kind: workspace.GitRefLocal},
			},
		},
		{
			Hash:        "5e2a90c7d4c081a2e5f192b84c3d11e0a9123402",
			ShortHash:   "5e2a90c",
			Parents:     []string{"2d09c337d4c081a2e5f192b84c3d11e0a9123405"},
			AuthorName:  "Alice Lin",
			AuthorEmail: "alice@kephal.dev",
			AuthorUnix:  now - 9400,
			Subject:     "perf(gpu): remove Scale over clipped model list",
		},
		{
			Hash:        "4a88f107d4c081a2e5f192b84c3d11e0a9123404",
			ShortHash:   "4a88f10",
			Parents:     []string{"2d09c337d4c081a2e5f192b84c3d11e0a9123405"},
			AuthorName:  "Marcus Chen",
			AuthorEmail: "marcus@kephal.dev",
			AuthorUnix:  now - 18000,
			Subject:     "fix(graph): smooth Bezier lane convergence curves",
			Refs: []workspace.GitRefInfo{
				{Name: "fix/bezier-lanes", Kind: workspace.GitRefLocal},
			},
		},
		{
			Hash:        "2d09c337d4c081a2e5f192b84c3d11e0a9123405",
			ShortHash:   "2d09c33",
			Parents:     []string{"10aa77e7d4c081a2e5f192b84c3d11e0a9123406"},
			AuthorName:  "Yuki Sato",
			AuthorEmail: "yuki@kephal.dev",
			AuthorUnix:  now - 86400*2,
			Subject:     "release: v0.9.0 liquid glass workbench baseline",
			Refs: []workspace.GitRefInfo{
				{Name: "origin/release-0.9", Kind: workspace.GitRefRemote},
				{Name: "v0.9.0", Kind: workspace.GitRefTag},
			},
		},
		{
			Hash:        "10aa77e7d4c081a2e5f192b84c3d11e0a9123406",
			ShortHash:   "10aa77e",
			Parents:     nil,
			AuthorName:  "Alice Lin",
			AuthorEmail: "alice@kephal.dev",
			AuthorUnix:  now - 86400*5,
			Subject:     "chore: initialize Akivili repository",
		},
	}
	gl.rebuildGraph()
	gl.selectedHash = gl.commits[0].Hash
	gl.detail = &workspace.GitCommitDetail{
		Hash:         gl.commits[0].Hash,
		ShortHash:    gl.commits[0].ShortHash,
		Parents:      gl.commits[0].Parents,
		AuthorName:   gl.commits[0].AuthorName,
		AuthorEmail:  gl.commits[0].AuthorEmail,
		AuthorUnix:   gl.commits[0].AuthorUnix,
		Subject:      gl.commits[0].Subject,
		Body:         "Replaces the bottom Verification/Terminal drawer with an IntelliJ git4idea-inspired branch & commit graph log.",
		Refs:         gl.commits[0].Refs,
		TotalAdded:   248,
		TotalRemoved: 41,
		Files: []workspace.GitCommitFile{
			{Path: "internal/ui/git_log_graph.go", Status: "A", Added: 142, Removed: 0},
			{Path: "internal/ui/git_log_panel.go", Status: "M", Added: 84, Removed: 18},
			{Path: "internal/workspace/git_log.go", Status: "R", OldPath: "internal/workspace/log.go", Added: 22, Removed: 4},
			{Path: "internal/ui/old_checks.go", Status: "D", Added: 0, Removed: 19},
		},
	}
}

func TestEnsureGitLogLoadedDoesNotSelfCancelWhileInFlight(t *testing.T) {
	s := demoDesktop()
	th, ok := s.current()
	if !ok {
		t.Fatal("missing active thread")
	}
	pv := s.panel(th.ID)
	gl := &pv.gitLog
	gl.ensureDefaults()
	gl.targetKey = "thread:" + th.ID + ":" + strings.TrimSpace(th.Worktree)
	gl.loaded = false
	gl.loading = true
	gl.gen = 7

	// Simulate 10 consecutive spinner/drawer animation frames while initial git.log RPC is in flight.
	for i := 0; i < 10; i++ {
		s.ensureGitLogLoaded(th, false)
	}
	if gl.gen != 7 || !gl.loading {
		t.Fatalf("in-flight git.log was cancelled/restarted during animation frames: gen=%d loading=%v", gl.gen, gl.loading)
	}
}

func TestGitLogBottomDrawerIntelliJUXAndVisuals(t *testing.T) {
	shotDir := os.Getenv("KEPHAL_GITLOG_SHOT_DIR")
	for _, tc := range []struct {
		name       string
		theme      string
		appearance string
		wallpaper  string
		lang       string
	}{
		{name: "firefly-light-wallpaper-zh", theme: "spring-missive", appearance: "light", wallpaper: "alpine-dusk", lang: "zh-Hans"},
		{name: "nebula-dark-zh", theme: "nebula-glass", appearance: "dark", wallpaper: "", lang: "zh-Hans"},
		{name: "graphite-light-zh", theme: "graphite", appearance: "light", wallpaper: "", lang: "zh-Hans"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := demoDesktop()
			s.ctx = nil
			s.connected = true
			s.writes = nil
			s.snapshot.Runs = nil
			s.snapshot.Approvals = nil
			s.prefs.Theme = tc.theme
			s.prefs.Appearance = tc.appearance
			s.prefs.Wallpaper = tc.wallpaper
			s.prefs.Language = tc.lang
			s.prefs.ReduceMotion = true
			s.prefs.ShowWorkspace = false
			s.prefs.ShowChecks = true
			s.prefs.TerminalSplit = 48
			s.workbench.mode = workbenchSessions

			th, ok := s.current()
			if !ok {
				t.Fatal("missing active thread")
			}
			pv := s.panel(th.ID)
			seedDemoGitLog(pv, th)

			tt, viewContext := newUITesterWithContext(s.view, 1420, 880)
			tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()
			settleTesterFrames(tt, 400*time.Millisecond)

			// 1. Old Verification/Terminal bottom drawer chrome must be completely gone.
			for _, forbidden := range []string{"验证", "会话终端运行在当前项目目录内。", "打开终端"} {
				if tt.HasText(forbidden) {
					t.Fatalf("unexpected legacy bottom drawer text %q still visible", forbidden)
				}
			}

			// 2. IntelliJ 3-pane Git Log elements + Sync ahead/behind + HEAD Amend action are rendered.
			for _, want := range []string{
				"全部分支",
				"HEAD → main",
				"origin/main",
				"feat/git4idea-log",
				"Merge branch 'feat/git4idea-log' into main",
				"9f3b21a",
				"git_log_graph.go",
				"新建分支",
				"修改说明",
				"↓1",
				"↑2",
			} {
				if !tt.HasText(want) {
					t.Fatalf("expected Git Log UI text %q, visible=%v", want, tt.Texts())
				}
			}

			// 3. Strictly 0 FPS at rest.
			if tt.FrameRequested() {
				t.Fatal("expected Git Log bottom drawer settled strictly at 0 FPS")
			}

			if shotDir != "" {
				if err := os.MkdirAll(shotDir, 0o755); err != nil {
					t.Fatal(err)
				}
				f, err := os.Create(filepath.Join(shotDir, "gitlog-v2-"+tc.name+".png"))
				if err != nil {
					t.Fatal(err)
				}
				if err := png.Encode(f, tt.Image()); err != nil {
					f.Close()
					t.Fatal(err)
				}
				f.Close()
			}

			// 4. Open Commit More Actions menu -> select Reset -> verify Soft/Mixed/Hard selector card.
			if err := tt.Click(s.tr("More commit actions")); err != nil {
				t.Fatalf("click More commit actions: %v", err)
			}
			tt.Frame()
			if !tt.HasText(s.tr("Reset current branch to here…")) || !tt.HasText(s.tr("Undo commit (keep changes)")) {
				t.Fatalf("expected JetBrains commit action menu items, visible=%v", tt.Texts())
			}
			if err := tt.Click(s.tr("Reset current branch to here…")); err != nil {
				t.Fatalf("click Reset option: %v", err)
			}
			tt.Frame()
			if !tt.HasText("Soft") || !tt.HasText("Mixed") || !tt.HasText("Hard") || !tt.HasText(s.tr("Apply reset")) {
				t.Fatalf("expected Soft/Mixed/Hard reset selector card, visible=%v", tt.Texts())
			}
			viewContext.Post(func() {
				pv.gitLog.closeInlineForms()
				pv.bumpGitLog()
			})
			tt.Frame()

			// 5. Clicking a local branch in the Branches sidebar filters the log and shows the active branch chip.
			if err := tt.Click("feat/git4idea-log"); err != nil {
				t.Fatalf("click branch in Branches tree: %v", err)
			}
			tt.Frame()
			if pv.gitLog.branchFilter != "feat/git4idea-log" {
				t.Fatalf("expected branchFilter=feat/git4idea-log, got %q", pv.gitLog.branchFilter)
			}
			if _, ok := tt.AccessByRole(ui.RoleButton, s.tr("Show all branches")); !ok {
				t.Fatal("expected dismissible active branch chip clear button")
			}

			// Clear branch filter chip back to All branches.
			if err := tt.Click(s.tr("Show all branches")); err != nil {
				t.Fatalf("click clear branch chip: %v", err)
			}
			tt.Frame()
			if pv.gitLog.branchFilter != "" {
				t.Fatalf("expected cleared branchFilter, got %q", pv.gitLog.branchFilter)
			}

			// 6. Clicking a parent chip jumps selection to that non-HEAD parent commit and reveals Cherry-Pick action!
			if err := tt.Click(s.tr("Jump to parent commit") + ": 5e2a90c"); err != nil {
				t.Fatalf("click parent jump chip: %v", err)
			}
			tt.Frame()
			if pv.gitLog.selectedHash != "5e2a90c7d4c081a2e5f192b84c3d11e0a9123402" {
				t.Fatalf("expected selectedHash jumped to parent 5e2a90c..., got %q", pv.gitLog.selectedHash)
			}
			if !tt.HasText(s.tr("Cherry-Pick")) {
				t.Fatalf("expected Cherry-Pick action button on non-HEAD commit, visible=%v", tt.Texts())
			}

			// 7. Commit file diff mode renders editor.DiffView cleanly and Back returns to changed files.
			oldBuf := editor.NewBuffer("package ui\n\nfunc oldGraph() {}\n")
			newBuf := editor.NewBuffer("package ui\n\nfunc paintGitGraphCell() {}\n")
			oldBuf.SetLanguage(editor.LanguageFor("internal/ui/git_log_graph.go"))
			newBuf.SetLanguage(editor.LanguageFor("internal/ui/git_log_graph.go"))
			viewContext.Post(func() {
				pv.gitLog.selectedHash = pv.gitLog.commits[0].Hash
				pv.gitLog.diffFilePath = "internal/ui/git_log_graph.go"
				pv.gitLog.diffState = &editor.DiffState{Old: oldBuf, New: newBuf, Font: editor.Font{Size: 12.5}, Wrap: true}
				pv.bumpGitLog()
			})
			tt.Frame()
			if _, ok := tt.AccessByRole(ui.RoleButton, s.tr("Back to commit files")); !ok {
				t.Fatal("expected Back to commit files button in commit file diff mode")
			}
			if err := tt.Click(s.tr("Back to commit files")); err != nil {
				t.Fatalf("click Back to commit files: %v", err)
			}
			tt.Frame()
			settleTesterFrames(tt, 400*time.Millisecond)
			if pv.gitLog.diffFilePath != "" {
				t.Fatalf("expected diffFilePath cleared after clicking Back, got %q", pv.gitLog.diffFilePath)
			}
			if tt.FrameRequested() {
				t.Fatal("expected 0 FPS after interactive Git Log transitions")
			}
		})
	}
}
