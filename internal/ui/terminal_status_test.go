package ui

import (
	"context"
	"testing"

	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/terminal"
)

func TestOSC7501PaneDeltaPreservationAndWorkspaceHeader(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "en"
	s.prefs.ShowWorkspace, s.page = true, wsPageTerminal
	thread := domain.Thread{ID: "thr-osc7501", ProjectID: "proj-1"}
	pv := s.panel(thread.ID)
	v := &nativeTerminalView{
		ctx:         context.Background(),
		panes:       make(map[int]*terminalViewport),
		splitRatios: make(map[int]float64),
		queue:       make(chan terminalRequest, 32),
	}
	pv.terminal = v
	size := terminal.Size{Cols: 40, Rows: 8}
	pct := 65

	if err := v.apply(terminal.Frame{
		Sequence: 1, Active: 1, Layout: &terminal.Layout{Pane: 1},
		Panes: []terminal.PaneFrame{{
			ID:                   1,
			Size:                 size,
			ProgramStatusChanged: true,
			ProgramStatuses: []terminal.ProgramStatus{{
				State:    terminal.ProgramStateWorking,
				Progress: &pct,
				App:      "cargo",
				Title:    "Compiling crates",
			}},
		}},
	}); err != nil {
		t.Fatal(err)
	}

	// Text-only delta frame (ProgramStatusChanged == false) must preserve previous ProgramStatuses.
	if err := v.apply(terminal.Frame{
		Sequence: 2, BaseSequence: 1, Active: 1,
		Panes: []terminal.PaneFrame{{
			ID:   1,
			Size: size,
			Rows: []terminal.Row{{ID: 1, Index: 0, Runs: []terminal.Run{{Text: "compiling...", Width: 12}}}},
		}},
	}); err != nil {
		t.Fatal(err)
	}
	if cur := v.liveProgramStatus(); cur == nil || cur.State != terminal.ProgramStateWorking || cur.Progress == nil || *cur.Progress != 65 {
		t.Fatalf("status lost across text-only delta: %+v", cur)
	}

	tt, post := newTesterWithPost(func() {
		c := ui.Current()
		p := resolvePalette("system", false, c.Preferences())
		s.terminalPanel(p, thread, pv)
	}, 620, 300)
	tt.Frame()
	if !tt.HasText("Working") || !tt.HasText("65%") || !tt.HasText("Compiling crates") {
		t.Fatalf("workspace terminal header missing working OSC 7501 status: %v", tt.Texts())
	}
	if grid, ok := tt.Find("Terminal"); !ok || grid.Y != 36 {
		t.Fatalf("OSC 7501 status must stay inside toolbar without pushing grid down: %+v", grid)
	}

	// Update to blocked permission in Chinese.
	if err := v.apply(terminal.Frame{
		Sequence: 3, BaseSequence: 2, Active: 1,
		Panes: []terminal.PaneFrame{{
			ID:                   1,
			Size:                 size,
			ProgramStatusChanged: true,
			ProgramStatuses: []terminal.ProgramStatus{{
				State:   terminal.ProgramStateBlocked,
				Kind:    terminal.ProgramBlockPermission,
				App:     "terraform",
				Message: "Apply 3 to add?",
			}},
		}},
	}); err != nil {
		t.Fatal(err)
	}
	post(func() {
		s.setLanguagePref("zh-Hans")
		v.bumpRev()
	})
	tt.Frame()
	if !tt.HasText("待审批") || !tt.HasText("Apply 3 to add?") {
		t.Fatalf("workspace terminal header missing zh blocked OSC 7501 status: %v", tt.Texts())
	}

	// Clear status reverts cleanly back to Attached.
	if err := v.apply(terminal.Frame{
		Sequence: 4, BaseSequence: 3, Active: 1,
		Panes: []terminal.PaneFrame{{
			ID:                   1,
			Size:                 size,
			ProgramStatusChanged: true,
			ProgramStatuses:      nil,
		}},
	}); err != nil {
		t.Fatal(err)
	}
	post(func() {
		s.setLanguagePref("en")
		v.bumpRev()
	})
	tt.Frame()
	if !tt.HasText("Attached") || tt.HasText("Permission") {
		t.Fatalf("workspace terminal header did not revert to Attached after clear: %v", tt.Texts())
	}
}

func TestOSC7501CLISidebarAndHeaderDisplay(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "en"
	s.workbench.mode = workbenchCLI
	s.workbench.ternLoaded = true
	s.workbench.activeBlockID = "vpty-1"

	pct := 42
	s.workbench.ternStatus = app.TernStatus{
		Available: true,
		Tabs: []app.TernTab{
			{
				BlockID:   "vpty-1",
				Title:     "Claude #1",
				AgentKind: "claude",
				HostKind:  domain.CLITermHostBuiltin,
				Cwd:       "/repo/kephal",
				Live:      true,
				ProgramStatus: &terminal.ProgramStatus{
					State:   terminal.ProgramStateBlocked,
					Kind:    terminal.ProgramBlockQuestion,
					App:     "claude",
					Message: "Choose deployment target",
				},
			},
			{
				BlockID:   "vpty-2",
				Title:     "Shell #2",
				AgentKind: "shell",
				HostKind:  domain.CLITermHostBuiltin,
				Cwd:       "/repo/kephal",
				Live:      true,
				ProgramStatus: &terminal.ProgramStatus{
					State:    terminal.ProgramStateWorking,
					Progress: &pct,
					Title:    "Running tests",
				},
			},
		},
	}

	tt, post := newTesterWithPost(s.sidebarCLIWorkspaceBody, 280, 420)
	tt.Frame()
	if !tt.HasText("Question · Choose deployment target") || !tt.HasText("Working 42% · Running tests") {
		t.Fatalf("CLI sidebar tabs missing OSC 7501 headlines: %v", tt.Texts())
	}

	// Attached live nativeTerminalView status overrides daemon snapshot immediately.
	v := &nativeTerminalView{
		ctx:         context.Background(),
		panes:       make(map[int]*terminalViewport),
		splitRatios: make(map[int]float64),
		queue:       make(chan terminalRequest, 32),
	}
	if err := v.apply(terminal.Frame{
		Sequence: 1, Active: 1, Layout: &terminal.Layout{Pane: 1},
		Panes: []terminal.PaneFrame{{
			ID:                   1,
			Size:                 terminal.Size{Cols: 80, Rows: 24},
			ProgramStatusChanged: true,
			ProgramStatuses: []terminal.ProgramStatus{{
				State: terminal.ProgramStateDone,
				App:   "claude",
				Title: "Refactor complete",
			}},
		}},
	}); err != nil {
		t.Fatal(err)
	}
	post(func() {
		s.cliPTYView("vpty-1").term = v
		s.bumpCLITerm()
	})
	tt.Frame()
	if !tt.HasText("Done · Refactor complete") {
		t.Fatalf("live PTY OSC 7501 status did not override tab snapshot: %v", tt.Texts())
	}
}
