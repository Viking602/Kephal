package ui

import (
	"fmt"
	"path/filepath"
	"testing"
	"time"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/workspace"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
)

func observePaneNav(t *testing.T, targetKey string) (*paneNavSnapshot, *[]paneNavSnapshot) {
	t.Helper()
	var latest paneNavSnapshot
	var history []paneNavSnapshot
	prev := testPaneNavObserver
	testPaneNavObserver = func(key string, snap paneNavSnapshot) {
		if key == targetKey {
			latest = snap
			history = append(history, snap)
		}
	}
	t.Cleanup(func() { testPaneNavObserver = prev })
	return &latest, &history
}

func newWorkspaceNavTestDesktop(t *testing.T, page int, dark bool) (*desktop, domain.Thread, *panelView) {
	t.Helper()
	s := demoDesktop()
	s.ctx = nil
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.prefs.Language = "en"
	s.prefs.Theme = "nebula-glass"
	if dark {
		s.prefs.Appearance = "dark"
	} else {
		s.prefs.Appearance = "light"
	}
	s.prefs.ReduceMotion = false
	s.page = page

	th, ok := s.current()
	if !ok {
		t.Fatalf("demoDesktop missing active thread")
	}
	if th.BaseCommit == "" {
		th.BaseCommit = "abc1234"
		for i := range s.snapshot.Threads {
			if s.snapshot.Threads[i].ID == th.ID {
				s.snapshot.Threads[i].BaseCommit = th.BaseCommit
			}
		}
	}
	pv := &panelView{dir: "."}
	s.panels[th.ID] = pv
	pv.gh.ensureDefaults()
	return s, th, pv
}

func newTestDiffState(path string) *editor.DiffState {
	oldBuf := editor.NewBuffer("package ui\n\nfunc oldFn() {}\n")
	newBuf := editor.NewBuffer("package ui\n\nfunc newFn() {}\n")
	lang := editor.LanguageFor(path)
	oldBuf.SetLanguage(lang)
	newBuf.SetLanguage(lang)
	return &editor.DiffState{Old: oldBuf, New: newBuf, Font: editor.Font{Size: 13}, Wrap: true}
}

func TestWorkspaceNavChangesListToDiffAndBack(t *testing.T) {
	for _, tc := range []struct {
		name string
		dark bool
	}{
		{name: "light", dark: false},
		{name: "dark", dark: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s, th, pv := newWorkspaceNavTestDesktop(t, wsPageChanges, tc.dark)
			pv.changes = []workspace.Change{
				{Path: "a.go", Status: "M", Added: 4, Removed: 1},
				{Path: "internal/ui/very_long_nested_directory_name/workspace_navigation_continuity_handler.go", Status: "A", Added: 120, Removed: 0},
				{Path: "assets/logo.png", Status: "M", Binary: true},
			}
			for i := 0; i < 16; i++ {
				pv.changes = append(pv.changes, workspace.Change{
					Path:    fmt.Sprintf("pkg/mod%02d/file_%02d.go", i, i),
					Status:  "M",
					Added:   i + 1,
					Removed: i,
				})
			}

			navKey := "ws-diff-nav-" + th.ID
			latest, _ := observePaneNav(t, navKey)

			tt, c := newTesterWithContext(func() {
				p := ui.Untrack(s.pal)
				ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(p.PanelOpaque)).Children(func() {
					s.diffPanel(p, th, pv)
				})
			}, 460, 620)
			tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})

			// Rest frame on list: 0 FPS, settled.
			tt.Frame()
			if latest.InFlight || tt.FrameRequested() {
				t.Fatalf("initial changes list frame should settle immediately, got inFlight=%v pending=%v", latest.InFlight, tt.FrameRequested())
			}

			// Click first row -> open diff detail.
			if err := tt.Click("a.go"); err != nil {
				t.Fatalf("failed to click first change row a.go: %v", err)
			}
			c.Post(func() { pv.finishDiff(pv.diffRequest, newTestDiffState("a.go"), false, nil) })
			tt.Frame()

			if !latest.InFlight || latest.Direction != 1 || latest.Duration != paneNavDur {
				t.Fatalf("expected forward 280ms nav on drill-in, got %+v", *latest)
			}
			// Early frame (<45% displacement): back button slides in, body stays gated at 0 alpha.
			tt.Advance(24 * time.Millisecond)
			if latest.BackOffsetX >= -1 {
				t.Fatalf("expected back button sliding in from left (BackOffsetX < -1), got %.2f", latest.BackOffsetX)
			}
			if latest.Progress < 0.45 && latest.BodyAlpha > 0.01 {
				t.Fatalf("expected destination-only body alpha == 0 before 45%% displacement (k=%.2f), got %.2f", latest.Progress, latest.BodyAlpha)
			}
			// Late frame (>45% displacement): destination body fades in smoothly.
			tt.Advance(140 * time.Millisecond)
			if latest.BodyAlpha <= 0.3 {
				t.Fatalf("expected destination body fading in after 45%% displacement, got k=%.2f bodyAlpha=%.2f", latest.Progress, latest.BodyAlpha)
			}
			// Settle to 0 FPS.
			settleTesterFrames(tt, 600*time.Millisecond)
			if latest.InFlight || latest.BodyAlpha != 1 || latest.BackOffsetX != 0 || tt.FrameRequested() {
				t.Fatalf("expected diff detail to settle at 0 FPS, got %+v pending=%v", *latest, tt.FrameRequested())
			}

			// Click Back -> return to changes list (stationary rows, zero Body/Back offset).
			if err := tt.Click("Back to changes"); err != nil {
				t.Fatalf("failed to click Back to changes: %v", err)
			}
			tt.Frame()
			if !latest.InFlight || latest.Direction != -1 {
				t.Fatalf("expected backward nav on return, got %+v", *latest)
			}
			tt.Advance(48 * time.Millisecond)
			if latest.BackOffsetX != 0 || latest.BodyOffsetX != 0 {
				t.Fatalf("expected stationary rows on return (0 offset), got back=%.2f body=%.2f", latest.BackOffsetX, latest.BodyOffsetX)
			}
			if latest.ListAlpha <= 0.2 || latest.ListAlpha >= 1 {
				t.Fatalf("expected smooth ListAlpha fade-in on return, got %.2f", latest.ListAlpha)
			}
			settleTesterFrames(tt, 600*time.Millisecond)
			if latest.InFlight || tt.FrameRequested() {
				t.Fatalf("expected changes list return to settle at 0 FPS, got %+v pending=%v", *latest, tt.FrameRequested())
			}

			// Long filename + binary file + scrolled list navigation.
			if err := tt.Click("assets/logo.png"); err != nil {
				t.Fatalf("failed to click binary change row: %v", err)
			}
			c.Post(func() { pv.finishDiff(pv.diffRequest, nil, true, nil) })
			tt.Frame()
			settleTesterFrames(tt, 600*time.Millisecond)
			if !tt.HasText("Binary file changed.") {
				t.Fatalf("expected binary diff empty state")
			}
			if err := tt.Click("Back to changes"); err != nil {
				t.Fatalf("failed to return from binary diff: %v", err)
			}
			settleTesterFrames(tt, 600*time.Millisecond)

			// Scroll down in changes list and open last item cleanly.
			tt.Scroll(ui.Point{X: 200, Y: 300}, 0, 1200)
			tt.Frame()
			if err := tt.Click("pkg/mod15/file_15.go"); err != nil {
				t.Fatalf("failed to click scrolled last row pkg/mod15/file_15.go: %v", err)
			}
			c.Post(func() { pv.finishDiff(pv.diffRequest, newTestDiffState("pkg/mod15/file_15.go"), false, nil) })
			tt.Frame()
			if !latest.InFlight || latest.Direction != 1 {
				t.Fatalf("expected forward nav from scrolled last row, got %+v", *latest)
			}
			settleTesterFrames(tt, 600*time.Millisecond)
			if err := tt.Click("Back to changes"); err != nil {
				t.Fatalf("failed to click back from scrolled last row: %v", err)
			}
			settleTesterFrames(tt, 600*time.Millisecond)

			// Empty changes list renders cleanly at 0 FPS.
			c.Post(func() {
				pv.changes = nil
				pv.rxInit().changes.Set(pv.changes)
			})
			tt.Frame()
			settleTesterFrames(tt, 300*time.Millisecond)
			if !tt.HasText("Working tree clean") || tt.FrameRequested() {
				t.Fatalf("expected clean empty changes state settled at 0 FPS")
			}
		})
	}
}

func TestWorkspaceNavFilesListToEditorSubfolderAndMidFlightInterrupt(t *testing.T) {
	s, th, pv := newWorkspaceNavTestDesktop(t, wsPageFiles, false)
	pv.dir = "."
	pv.loaded = true
	rootFiles := []workspace.FileNode{
		{Name: "internal", Path: "internal", Directory: true},
		{Name: "README.md", Path: "README.md"},
		{Name: "super_long_workspace_continuity_filename_example_2026.go", Path: "super_long_workspace_continuity_filename_example_2026.go"},
	}
	subFiles := []workspace.FileNode{
		{Name: "main.go", Path: "internal/main.go"},
	}
	pv.files = rootFiles

	navKey := "ws-file-nav-" + th.ID
	latest, _ := observePaneNav(t, navKey)

	tt, c := newTesterWithContext(func() {
		p := ui.Untrack(s.pal)
		ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(p.PanelOpaque)).Children(func() {
			s.filePanel(p, th, pv)
		})
	}, 460, 620)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	if latest.InFlight || tt.FrameRequested() {
		t.Fatalf("expected initial file list at rest (0 FPS)")
	}

	// Simulate async open (isOpening -> isEditor): header mounts immediately on frame N+1
	// and finishing load into isEditor must NOT re-trigger a second page navigation!
	c.Post(func() { s.setFileRequest(pv, true, "README.md") })
	tt.Frame()
	if !latest.InFlight || latest.Direction != 1 || latest.ViewKey != "edit:README.md" {
		t.Fatalf("expected forward nav on async opening README.md, got %+v", *latest)
	}
	if !tt.HasText("README.md") {
		t.Fatalf("expected editor header identity pill visible immediately during isOpening for shared match")
	}
	settleTesterFrames(tt, 600*time.Millisecond)
	if latest.InFlight {
		t.Fatalf("expected opening nav to settle before RPC completion")
	}

	// Complete RPC load: viewKey stays "edit:README.md" -> zero re-trigger!
	c.Post(func() {
		s.showFileInEditor(pv, workspace.File{Path: "README.md", Text: "# Hello\n\nBody text"})
		s.setFileRequest(pv, false, "")
	})
	tt.Frame()
	if latest.InFlight {
		t.Fatalf("completing load into editor must not replay nav transition, got %+v", *latest)
	}
	if !tt.HasText("Hello") {
		t.Fatalf("expected markdown preview rendered")
	}

	// Close editor -> back to list, then interrupt mid-flight by opening long-filename Go file!
	if err := tt.Click("Back to files"); err != nil {
		t.Fatalf("failed to click Back to files: %v", err)
	}
	tt.Frame()
	if !latest.InFlight || latest.Direction != -1 {
		t.Fatalf("expected reverse nav back to file list, got %+v", *latest)
	}
	tt.Advance(64 * time.Millisecond)
	if !latest.InFlight {
		t.Fatalf("expected still in-flight at 64ms")
	}

	// Mid-flight interruption: open long Go file directly while returning to list!
	longPath := "super_long_workspace_continuity_filename_example_2026.go"
	c.Post(func() { s.showFileInEditor(pv, workspace.File{Path: longPath, Text: "package ui\n"}) })
	tt.Frame()
	if !latest.InFlight || latest.Direction != 1 || latest.ViewKey != "edit:"+longPath {
		t.Fatalf("expected immediate mid-flight forward takeover, got %+v", *latest)
	}
	// Interrupt again mid-flight by clicking Back to files at 48ms!
	tt.Advance(48 * time.Millisecond)
	if err := tt.Click("Back to files"); err != nil {
		t.Fatalf("expected Back to files clickable mid-flight without input lock: %v", err)
	}
	tt.Frame()
	if !latest.InFlight || latest.Direction != -1 {
		t.Fatalf("expected mid-flight back cancellation to reverse immediately, got %+v", *latest)
	}
	settleTesterFrames(tt, 600*time.Millisecond)
	if latest.InFlight || tt.FrameRequested() {
		t.Fatalf("expected mid-flight interrupted nav to settle cleanly at 0 FPS")
	}

	// Subfolder drill-in ("internal") & Parent folder ("file-up") return.
	if err := tt.Click("internal"); err != nil {
		t.Fatalf("failed to click subfolder internal: %v", err)
	}
	c.Post(func() {
		pv.files = subFiles
		pv.rxInit().files.Set(pv.files)
	})
	tt.Frame()
	if !latest.InFlight || latest.Direction != 1 || latest.Depth != 1 {
		t.Fatalf("expected forward subfolder nav (depth 0->1), got %+v", *latest)
	}
	settleTesterFrames(tt, 600*time.Millisecond)
	if err := tt.Click("Parent folder"); err != nil {
		t.Fatalf("failed to click Parent folder: %v", err)
	}
	c.Post(func() {
		pv.files = rootFiles
		pv.rxInit().files.Set(pv.files)
	})
	tt.Frame()
	if !latest.InFlight || latest.Direction != -1 || latest.Depth != 0 {
		t.Fatalf("expected backward parent folder nav (depth 1->0), got %+v", *latest)
	}
	settleTesterFrames(tt, 600*time.Millisecond)
	if latest.InFlight || tt.FrameRequested() {
		t.Fatalf("expected parent folder return to settle cleanly at 0 FPS")
	}

	// Empty folder renders cleanly.
	c.Post(func() {
		pv.files = nil
		pv.rxInit().files.Set(pv.files)
	})
	tt.Frame()
	settleTesterFrames(tt, 300*time.Millisecond)
	if !tt.HasText("This folder is empty.") || tt.FrameRequested() {
		t.Fatalf("expected empty folder settled cleanly")
	}
}

func TestWorkspaceNavPRAndIssueListToDetailScrollAndInterrupt(t *testing.T) {
	t.Run("PR", func(t *testing.T) {
		s, th, pv := newWorkspaceNavTestDesktop(t, wsPagePR, true)
		pv.gh.prLoaded = true
		pv.gh.ghAuthed = true
		pv.gh.repoSlug = "acme/kephal"
		for i := 1; i <= 16; i++ {
			title := fmt.Sprintf("PR #%d: Improve continuity motion", i)
			if i == 1 {
				title = "Fix"
			} else if i == 14 {
				title = "Implement a very long multi-line pull request title covering shared element text morphing across header and list card"
			}
			pv.gh.prList = append(pv.gh.prList, app.GitHubPRSummary{
				Number:    i,
				Title:     title,
				State:     "OPEN",
				Author:    "alice",
				HeadRef:   fmt.Sprintf("feat/pr-%d", i),
				BaseRef:   "main",
				Additions: 18,
				Deletions: 4,
			})
		}

		navKey := "ws-pr-nav-" + th.ID
		latest, _ := observePaneNav(t, navKey)

		tt, c := newTesterWithContext(func() {
			p := ui.Untrack(s.pal)
			ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(p.PanelOpaque)).Children(func() {
				s.prPanel(p, th, pv)
			})
		}, 460, 560)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		if latest.InFlight || tt.FrameRequested() {
			t.Fatalf("expected PR list settled at 0 FPS")
		}

		// Scroll down to PR #14 and click it (with prDetail still nil to test summary fallback title!).
		tt.Scroll(ui.Point{X: 200, Y: 320}, 0, 1100)
		tt.Frame()
		longTitle := pv.gh.prList[13].Title
		if err := tt.Click(longTitle); err != nil {
			t.Fatalf("failed to click scrolled PR #14: %v", err)
		}
		c.Post(func() {
			pv.gh.prDetailLoading = true
			pv.bumpGH()
		})
		tt.Frame()
		if !latest.InFlight || latest.Direction != 1 || latest.ViewKey != "pr-detail-14" {
			t.Fatalf("expected forward PR nav, got %+v", *latest)
		}
		if !tt.HasText(longTitle) || !tt.HasText("#14") {
			t.Fatalf("expected fallback summary title & #14 rendered immediately while detail is loading")
		}

		// Populate full detail while settling.
		c.Post(func() {
			pv.gh.prDetailLoading = false
			pv.gh.prDetail = &app.GitHubPRDetail{
				GitHubPRSummary: pv.gh.prList[13],
				Body:            "Detailed PR description",
			}
			pv.bumpGH()
		})
		settleTesterFrames(tt, 600*time.Millisecond)
		if latest.InFlight || tt.FrameRequested() {
			t.Fatalf("expected PR detail settled at 0 FPS")
		}

		// Return to PR list -> verify reverse nav & settled 0 FPS.
		if err := tt.Click("Back to PR list"); err != nil {
			t.Fatalf("failed to click Back to PR list: %v", err)
		}
		tt.Frame()
		if !latest.InFlight || latest.Direction != -1 {
			t.Fatalf("expected reverse PR nav, got %+v", *latest)
		}
		settleTesterFrames(tt, 600*time.Millisecond)
		if latest.InFlight || tt.FrameRequested() {
			t.Fatalf("expected PR list return settled at 0 FPS")
		}
		// Scrolled item #14 should still be clickable immediately because TrackScroll preserved scroll position!
		if _, ok := tt.Find(longTitle); !ok {
			t.Fatalf("expected scrolled PR #14 still present after TrackScroll restore")
		}

		// Rapid mid-flight interrupt: open PR #14 -> 56ms -> back.
		if err := tt.Click(longTitle); err != nil {
			t.Fatalf("failed to re-open PR #14: %v", err)
		}
		tt.Frame()
		tt.Advance(56 * time.Millisecond)
		if err := tt.Click("Back to PR list"); err != nil {
			t.Fatalf("failed to interrupt PR detail mid-flight: %v", err)
		}
		tt.Frame()
		if !latest.InFlight || latest.Direction != -1 {
			t.Fatalf("expected immediate mid-flight reverse on PR back, got %+v", *latest)
		}
		settleTesterFrames(tt, 600*time.Millisecond)
		if latest.InFlight || tt.FrameRequested() {
			t.Fatalf("expected interrupted PR nav settled at 0 FPS")
		}
	})

	t.Run("Issue", func(t *testing.T) {
		s, th, pv := newWorkspaceNavTestDesktop(t, wsPageIssues, false)
		pv.gh.issueLoaded = true
		pv.gh.ghAuthed = true
		pv.gh.repoSlug = "acme/kephal"
		pv.gh.issueList = []app.GitHubIssueSummary{
			{Number: 7, Title: "Bug", State: "open", Author: "bob"},
			{Number: 8, Title: "Long issue title verifying continuous shared element text scaling and body staging", State: "closed", Author: "carol", Labels: []string{"ui", "motion"}},
		}

		navKey := "ws-issue-nav-" + th.ID
		latest, _ := observePaneNav(t, navKey)

		tt, c := newTesterWithContext(func() {
			p := ui.Untrack(s.pal)
			ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(p.PanelOpaque)).Children(func() {
				s.issuePanel(p, th, pv)
			})
		}, 460, 560)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()

		if err := tt.Click("Bug"); err != nil {
			t.Fatalf("failed to click issue #7: %v", err)
		}
		c.Post(func() {
			pv.gh.issueDetail = &app.GitHubIssueDetail{
				GitHubIssueSummary: pv.gh.issueList[0],
				Body:               "Repro steps",
			}
			pv.bumpGH()
		})
		tt.Frame()
		if !latest.InFlight || latest.Direction != 1 || latest.ViewKey != "issue-detail-7" {
			t.Fatalf("expected forward issue nav, got %+v", *latest)
		}
		tt.Advance(24 * time.Millisecond)
		if latest.Progress < 0.45 && latest.BodyAlpha > 0.01 {
			t.Fatalf("expected issue detail body gated until 45%% displacement, got k=%.2f bodyAlpha=%.2f", latest.Progress, latest.BodyAlpha)
		}
		settleTesterFrames(tt, 600*time.Millisecond)
		if latest.InFlight || tt.FrameRequested() {
			t.Fatalf("expected issue detail settled at 0 FPS")
		}

		if err := tt.Click("Back to Issue list"); err != nil {
			t.Fatalf("failed to click Back to Issue list: %v", err)
		}
		tt.Frame()
		if !latest.InFlight || latest.Direction != -1 {
			t.Fatalf("expected backward issue nav, got %+v", *latest)
		}
		settleTesterFrames(tt, 600*time.Millisecond)
		if latest.InFlight || tt.FrameRequested() {
			t.Fatalf("expected issue return settled at 0 FPS")
		}

		// Empty issue list renders cleanly.
		c.Post(func() {
			pv.gh.issueList = nil
			pv.bumpGH()
		})
		tt.Frame()
		settleTesterFrames(tt, 300*time.Millisecond)
		if !tt.HasText("No issues found") || tt.FrameRequested() {
			t.Fatalf("expected empty issue list settled at 0 FPS")
		}
	})
}

func TestWorkspaceNavStaticExemptionOnWindowResize(t *testing.T) {
	s, th, pv := newWorkspaceNavTestDesktop(t, wsPageChanges, false)
	pv.changes = []workspace.Change{{Path: "main.go", Status: "M", Added: 2, Removed: 1}}

	navKey := "ws-diff-nav-" + th.ID
	latest, _ := observePaneNav(t, navKey)

	tt, c := newTesterWithContext(func() {
		p := ui.Untrack(s.pal)
		ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(p.PanelOpaque)).Children(func() {
			s.diffPanel(p, th, pv)
		})
	}, 460, 620)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()

	if err := tt.Click("main.go"); err != nil {
		t.Fatalf("failed to click main.go: %v", err)
	}
	c.Post(func() { pv.finishDiff(pv.diffRequest, newTestDiffState("main.go"), false, nil) })
	tt.Frame()
	tt.Advance(48 * time.Millisecond)
	if !latest.InFlight {
		t.Fatalf("expected nav in flight before resize")
	}

	// Window / pane resize triggers static exemption: snap immediately, zero resize animation.
	tt.Resize(640, 720)
	tt.Frame()
	if latest.InFlight || latest.BackOffsetX != 0 || latest.BodyOffsetX != 0 || latest.BodyAlpha != 1 {
		t.Fatalf("expected static exemption snap on resize, got %+v", *latest)
	}
}

func TestWorkspaceNavReduceMotionOSAndAppPref(t *testing.T) {
	for _, tc := range []struct {
		name    string
		osRM    bool
		appPref bool
	}{
		{name: "os-reduce-motion", osRM: true, appPref: false},
		{name: "app-pref-reduce-motion", osRM: false, appPref: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s, th, pv := newWorkspaceNavTestDesktop(t, wsPagePR, false)
			s.prefs.ReduceMotion = tc.appPref
			pv.gh.prLoaded = true
			pv.gh.ghAuthed = true
			pv.gh.repoSlug = "acme/kephal"
			pv.gh.prList = []app.GitHubPRSummary{
				{Number: 10, Title: "ReduceMotion continuity check", State: "OPEN", Author: "dev"},
			}

			navKey := "ws-pr-nav-" + th.ID
			latest, _ := observePaneNav(t, navKey)

			tt, c := newTesterWithContext(func() {
				p := ui.Untrack(s.pal)
				ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(p.PanelOpaque)).Children(func() {
					s.prPanel(p, th, pv)
				})
			}, 460, 560, ui.TesterOptions{ReduceMotion: tc.osRM, Preferences: ui.Preferences{TextScale: 1}})
			tt.Frame()

			if err := tt.Click("ReduceMotion continuity check"); err != nil {
				t.Fatalf("failed to click PR row: %v", err)
			}
			c.Post(func() {
				pv.gh.prDetail = &app.GitHubPRDetail{
					GitHubPRSummary: pv.gh.prList[0],
					Body:            "Body",
				}
				pv.bumpGH()
			})
			tt.Frame()

			if !latest.InFlight || !latest.ReduceMotion || latest.Duration != reduceMotionFadeDur {
				t.Fatalf("expected 150ms ReduceMotion fade, got %+v", *latest)
			}
			tt.Advance(64 * time.Millisecond)
			if latest.BackOffsetX != 0 || latest.BodyOffsetX != 0 {
				t.Fatalf("expected zero displacement under ReduceMotion, got back=%.2f body=%.2f", latest.BackOffsetX, latest.BodyOffsetX)
			}
			if latest.StageAlpha <= 0 || latest.StageAlpha >= 1 {
				t.Fatalf("expected mid-fade StageAlpha in (0,1) at 64ms, got %.2f", latest.StageAlpha)
			}
			settleTesterFrames(tt, 300*time.Millisecond)
			if latest.InFlight || latest.StageAlpha != 1 || tt.FrameRequested() {
				t.Fatalf("expected ReduceMotion fade to settle cleanly at 0 FPS, got %+v pending=%v", *latest, tt.FrameRequested())
			}
		})
	}
}

func TestWorkspaceNavKeyboardFocusAndShorterDuration(t *testing.T) {
	t.Run("Changes", func(t *testing.T) {
		s, th, pv := newWorkspaceNavTestDesktop(t, wsPageChanges, false)
		pv.changes = []workspace.Change{
			{Path: "alpha.go", Status: "M", Added: 3, Removed: 1},
			{Path: "beta.go", Status: "M", Added: 1, Removed: 0},
		}
		navKey := "ws-diff-nav-" + th.ID
		latest, _ := observePaneNav(t, navKey)

		tt, c := newTesterWithContext(func() {
			p := ui.Untrack(s.pal)
			ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(p.PanelOpaque)).Children(func() {
				s.diffPanel(p, th, pv)
			})
		}, 460, 560)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()

		// Tab until alpha.go is focused, then activate via Enter.
		for i := 0; i < 8 && !tt.Focused("alpha.go"); i++ {
			tt.Key(0, ui.KeyTab)
		}
		if !tt.Focused("alpha.go") {
			t.Fatalf("could not move keyboard focus to alpha.go")
		}
		tt.Key(0, ui.KeyEnter)
		c.Post(func() { pv.finishDiff(pv.diffRequest, newTestDiffState("alpha.go"), false, nil) })
		tt.Frame()

		if !latest.InFlight || !latest.KeyboardRun || latest.Duration != paneNavKeyDur {
			t.Fatalf("expected shorter 200ms keyboard nav on Enter, got %+v", *latest)
		}
		if !tt.Focused("Back to changes") {
			t.Fatalf("expected keyboard focus moved into Back to changes button on open")
		}
		settleTesterFrames(tt, 400*time.Millisecond)

		// Press Enter on Back to changes -> focus returns to triggering row alpha.go!
		tt.Key(0, ui.KeyEnter)
		tt.Frame()
		if !latest.InFlight || latest.Direction != -1 || latest.Duration != paneNavKeyDur {
			t.Fatalf("expected shorter 200ms keyboard reverse nav on Back, got %+v", *latest)
		}
		if !tt.Focused("alpha.go") {
			t.Fatalf("expected keyboard focus restored to alpha.go after returning from diff")
		}
		settleTesterFrames(tt, 400*time.Millisecond)
	})

	t.Run("PR", func(t *testing.T) {
		s, th, pv := newWorkspaceNavTestDesktop(t, wsPagePR, false)
		pv.gh.prLoaded = true
		pv.gh.ghAuthed = true
		pv.gh.repoSlug = "acme/kephal"
		pv.gh.prList = []app.GitHubPRSummary{
			{Number: 21, Title: "Keyboard nav PR", State: "OPEN", Author: "alice"},
		}
		navKey := "ws-pr-nav-" + th.ID
		latest, _ := observePaneNav(t, navKey)

		tt, c := newTesterWithContext(func() {
			p := ui.Untrack(s.pal)
			ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(p.PanelOpaque)).Children(func() {
				s.prPanel(p, th, pv)
			})
		}, 460, 560)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()

		for i := 0; i < 16 && !tt.Focused("Keyboard nav PR"); i++ {
			tt.Key(0, ui.KeyTab)
		}
		if !tt.Focused("Keyboard nav PR") {
			t.Fatalf("could not focus PR card via Tab")
		}
		tt.Key(0, ui.KeyEnter)
		c.Post(func() {
			pv.gh.prDetail = &app.GitHubPRDetail{
				GitHubPRSummary: pv.gh.prList[0],
				Body:            "Body",
			}
			pv.bumpGH()
		})
		tt.Frame()
		if !latest.InFlight || !latest.KeyboardRun || latest.Duration != paneNavKeyDur {
			t.Fatalf("expected shorter 200ms keyboard PR nav, got %+v", *latest)
		}
		if !tt.Focused("Back to PR list") {
			t.Fatalf("expected focus moved to Back to PR list")
		}
		settleTesterFrames(tt, 400*time.Millisecond)

		tt.Key(0, ui.KeyEnter)
		tt.Frame()
		if !tt.Focused("Keyboard nav PR") {
			t.Fatalf("expected focus restored to PR card on keyboard back")
		}
		settleTesterFrames(tt, 400*time.Millisecond)
	})

	t.Run("Files", func(t *testing.T) {
		s, th, pv := newWorkspaceNavTestDesktop(t, wsPageFiles, false)
		pv.dir = "."
		pv.loaded = true
		pv.files = []workspace.FileNode{
			{Name: "notes.md", Path: "notes.md"},
		}
		navKey := "ws-file-nav-" + th.ID
		latest, _ := observePaneNav(t, navKey)

		tt, c := newTesterWithContext(func() {
			p := ui.Untrack(s.pal)
			ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(p.PanelOpaque)).Children(func() {
				s.filePanel(p, th, pv)
			})
		}, 460, 560)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()

		for i := 0; i < 16 && !tt.Focused("notes.md"); i++ {
			tt.Key(0, ui.KeyTab)
		}
		if !tt.Focused("notes.md") {
			t.Fatalf("could not focus file row notes.md via Tab")
		}
		tt.Key(0, ui.KeyEnter)
		c.Post(func() { s.showFileInEditor(pv, workspace.File{Path: filepath.Clean("notes.md"), Text: "# Notes"}) })
		tt.Frame()
		if !latest.InFlight || !latest.KeyboardRun || latest.Duration != paneNavKeyDur {
			t.Fatalf("expected shorter 200ms keyboard file nav, got %+v", *latest)
		}
		if !tt.Focused("Back to files") {
			t.Fatalf("expected focus moved to Back to files button")
		}
		settleTesterFrames(tt, 400*time.Millisecond)

		tt.Key(0, ui.KeyEnter)
		tt.Frame()
		if !tt.Focused("notes.md") {
			t.Fatalf("expected focus restored to notes.md on keyboard back")
		}
		settleTesterFrames(tt, 400*time.Millisecond)
	})

	t.Run("Issue", func(t *testing.T) {
		s, th, pv := newWorkspaceNavTestDesktop(t, wsPageIssues, false)
		pv.gh.issueLoaded = true
		pv.gh.ghAuthed = true
		pv.gh.repoSlug = "acme/kephal"
		pv.gh.issueList = []app.GitHubIssueSummary{
			{Number: 33, Title: "Keyboard nav Issue", State: "open", Author: "carol"},
		}
		navKey := "ws-issue-nav-" + th.ID
		latest, _ := observePaneNav(t, navKey)

		tt, c := newTesterWithContext(func() {
			p := ui.Untrack(s.pal)
			ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(p.PanelOpaque)).Children(func() {
				s.issuePanel(p, th, pv)
			})
		}, 460, 560)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()

		for i := 0; i < 16 && !tt.Focused("Keyboard nav Issue"); i++ {
			tt.Key(0, ui.KeyTab)
		}
		if !tt.Focused("Keyboard nav Issue") {
			t.Fatalf("could not focus Issue card via Tab")
		}
		tt.Key(0, ui.KeyEnter)
		c.Post(func() {
			pv.gh.issueDetail = &app.GitHubIssueDetail{
				GitHubIssueSummary: pv.gh.issueList[0],
				Body:               "Issue body",
			}
			pv.bumpGH()
		})
		tt.Frame()
		if !latest.InFlight || !latest.KeyboardRun || latest.Duration != paneNavKeyDur {
			t.Fatalf("expected shorter 200ms keyboard Issue nav, got %+v", *latest)
		}
		if !tt.Focused("Back to Issue list") {
			t.Fatalf("expected focus moved to Back to Issue list")
		}
		settleTesterFrames(tt, 400*time.Millisecond)

		tt.Key(0, ui.KeyEnter)
		tt.Frame()
		if !tt.Focused("Keyboard nav Issue") {
			t.Fatalf("expected focus restored to Issue card on keyboard back")
		}
		settleTesterFrames(tt, 400*time.Millisecond)
	})
}
