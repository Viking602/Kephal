package ui

import (
	"context"
	"encoding/json"
	"sync"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/terminal"
)

func wireTestRunCancelRPC(t *testing.T, s *desktop) (canceledIDs func() []string) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	sockDir := t.TempDir()
	ln, err := ipc.Listen(sockDir)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })

	var mu sync.Mutex
	var canceled []string
	go func() {
		_ = ipc.Serve(ctx, ln, func(_ context.Context, req ipc.Request) (any, error) {
			if req.Method == "run.cancel" {
				var rp app.RunParams
				_ = json.Unmarshal(req.Params, &rp)
				mu.Lock()
				canceled = append(canceled, rp.RunID)
				mu.Unlock()
			}
			return true, nil
		})
	}()

	s.ctx = ctx
	s.connected = true
	s.client = ipc.Client{DataDir: sockDir}
	s.writes = make(chan func(context.Context), 16)
	return func() []string {
		// Execute all queued write RPCs synchronously so assertions are deterministic.
		for {
			select {
			case fn := <-s.writes:
				fn(ctx)
			default:
				mu.Lock()
				cp := append([]string(nil), canceled...)
				mu.Unlock()
				return cp
			}
		}
	}
}

func newTestTerminalView(t *testing.T, panes ...terminal.PaneFrame) *nativeTerminalView {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	v := &nativeTerminalView{
		ctx:         ctx,
		cancel:      cancel,
		panes:       make(map[int]*terminalViewport),
		splitRatios: make(map[int]float64),
		queue:       make(chan terminalRequest, 128),
	}
	if len(panes) == 0 {
		panes = []terminal.PaneFrame{{
			ID:     1,
			Title:  "shark-cmdb",
			Cwd:    "/Users/viking/code/shark-cmdb",
			Size:   terminal.Size{Cols: 80, Rows: 24},
			Cursor: terminal.Cursor{Row: 0, Col: 2, Visible: true, Shape: 5},
		}}
	}
	var layout *terminal.Layout
	if len(panes) == 1 {
		layout = &terminal.Layout{Pane: panes[0].ID}
	} else {
		layout = &terminal.Layout{
			Split: 1, Ratio: 0.5,
			A: &terminal.Layout{Pane: panes[0].ID},
			B: &terminal.Layout{Pane: panes[1].ID},
		}
	}
	if err := v.apply(terminal.Frame{
		Sequence: 1,
		Active:   panes[0].ID,
		Layout:   layout,
		Panes:    panes,
	}); err != nil {
		t.Fatal(err)
	}
	return v
}

func drainTerminalQueue(v *nativeTerminalView) []terminalRequest {
	var out []terminalRequest
	for {
		select {
		case req := <-v.queue:
			out = append(out, req)
		default:
			return out
		}
	}
}

func hasTerminalInput(reqs []terminalRequest, kind, match string) bool {
	for _, r := range reqs {
		if r.action != "input" || r.params.Event.Kind != kind {
			continue
		}
		if kind == "key" && r.params.Event.Key == match {
			return true
		}
		if kind == "text" && r.params.Event.Text == match {
			return true
		}
	}
	return false
}

// TestCLITerminalRetainsFocusAcrossMetadataAndRefresh verifies that OSC title, SSH remote
// host transitions (e.g. ssh 26.73 -> exit), Cwd changes, and background tern.status bumps
// never tear down nativeTerminal or drop keyboard focus.
func TestCLITerminalRetainsFocusAcrossMetadataAndRefresh(t *testing.T) {
	s := demoDesktop()
	s.ctx = nil
	s.connected = true
	s.prefs.Language = "zh-CN"
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.ReduceMotion = true
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.workbench.mode = workbenchCLI
	s.workbench.cliMode = true
	s.workbench.composingCLI = false
	s.workbench.activeBlockID = "vpty-ssh-1"
	s.workbench.ternStatus = app.TernStatus{
		Tabs: []app.TernTab{{
			BlockID:    "vpty-ssh-1",
			Title:      "shark-cmdb",
			AgentKind:  "shell",
			HostKind:   domain.CLITermHostBuiltin,
			HostLabel:  "内置终端",
			ShellLabel: "zsh",
			Cwd:        "/Users/viking/code/shark-cmdb",
			Live:       true,
		}},
	}

	v := newTestTerminalView(t)
	v.onMetaChange = s.bumpCLITerm
	s.cliPTYView("vpty-ssh-1").term = v

	tt, post := newTesterWithPost(s.view, 1280, 760)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()

	if v.panes[1] == nil || !v.panes[1].focused {
		t.Fatal("expected built-in CLI terminal pane 1 to be focused on initial mount")
	}

	// Simulate SSH into remote host -> title/remote target changes -> bumpCLITerm + bumpCLI + bumpWorkbench.
	if err := v.apply(terminal.Frame{
		Sequence:     2,
		BaseSequence: 1,
		Active:       1,
		Panes: []terminal.PaneFrame{{
			ID:           1,
			Title:        "maintain@shark-26-73:~",
			Location:     "shark-26-73",
			RemoteTarget: "26.73",
			Size:         terminal.Size{Cols: 80, Rows: 24},
			Cursor:       terminal.Cursor{Row: 4, Col: 20, Visible: true, Shape: 5},
		}},
	}); err != nil {
		t.Fatal(err)
	}
	post(func() {
		v.bumpRev()
		s.bumpCLI()
		s.bumpWorkbench()
	})
	tt.Frame()
	if !v.panes[1].focused {
		t.Fatal("terminal lost focus after SSH remote metadata & workbench refresh")
	}

	// Simulate exiting SSH back to local shell -> title/cwd/remote target change again.
	if err := v.apply(terminal.Frame{
		Sequence:     3,
		BaseSequence: 2,
		Active:       1,
		Panes: []terminal.PaneFrame{{
			ID:       1,
			Title:    "zsh",
			Cwd:      "/Users/viking/code/shark-cmdb",
			Location: "shark-cmdb",
			Size:     terminal.Size{Cols: 80, Rows: 24},
			Cursor:   terminal.Cursor{Row: 8, Col: 2, Visible: true, Shape: 5},
		}},
	}); err != nil {
		t.Fatal(err)
	}
	post(func() {
		v.bumpRev()
		s.bumpCLITerm()
		s.bumpWorkbench()
	})
	tt.Frame()

	drainTerminalQueue(v)
	tt.Type("ls -la")
	reqs := drainTerminalQueue(v)
	if !v.panes[1].focused || !hasTerminalInput(reqs, "text", "ls -la") {
		t.Fatalf("expected terminal to stay focused and receive input after SSH exit, focused=%v reqs=%+v",
			v.panes[1].focused, reqs)
	}
}

// TestCLITerminalRestoresFocusOnTabSwitchOverlayCloseAndTopologyChange verifies that
// switching between CLI tabs, opening/closing an overlay (Palette/Settings), and splitting
// or closing a pane always leave focus back inside the active built-in terminal.
func TestCLITerminalRestoresFocusOnTabSwitchOverlayCloseAndTopologyChange(t *testing.T) {
	s := demoDesktop()
	s.ctx = nil
	s.connected = true
	s.prefs.Language = "en"
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.ReduceMotion = true
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.workbench.mode = workbenchCLI
	s.workbench.cliMode = true
	s.workbench.composingCLI = false
	s.workbench.activeBlockID = "vpty-a"
	s.workbench.ternStatus = app.TernStatus{
		Tabs: []app.TernTab{
			{BlockID: "vpty-a", Title: "tab-a", AgentKind: "shell", HostKind: domain.CLITermHostBuiltin, Live: true},
			{BlockID: "vpty-b", Title: "tab-b", AgentKind: "shell", HostKind: domain.CLITermHostBuiltin, Live: true},
		},
	}

	va := newTestTerminalView(t)
	vb := newTestTerminalView(t)
	s.cliPTYView("vpty-a").term = va
	s.cliPTYView("vpty-b").term = vb

	tt, post := newTesterWithPost(s.view, 1280, 760)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()

	if !va.panes[1].focused {
		t.Fatal("tab A did not auto-focus initially")
	}

	// Switch Tab A -> Tab B -> back to Tab A.
	post(func() { s.selectTernTab(s.workbench.ternStatus.Tabs[1]) })
	tt.Frame()
	tt.Frame()
	if !vb.panes[1].focused {
		t.Fatal("tab B did not focus after switching from tab A")
	}

	post(func() { s.selectTernTab(s.workbench.ternStatus.Tabs[0]) })
	tt.Frame()
	tt.Frame()
	if !va.panes[1].focused {
		t.Fatal("tab A did not regain focus when switching back from tab B")
	}

	// Clicking the terminal header bar (non-button chrome) must keep terminal focus intact.
	if hdr, ok := tt.Find("tab-a"); ok {
		tt.ClickAt(hdr.Center())
		tt.Frame()
		if !va.panes[1].focused {
			t.Fatal("clicking terminal header bar dropped focus from active terminal")
		}
	}

	// Regaining OS window focus after a titlebar drag/blur restores CLI terminal focus.
	post(func() {
		s.windowFocused = false
		s.rxInit().windowFocused.Set(false)
	})
	tt.Frame()
	tt.ClickAt(ui.Point{X: 10, Y: 10}) // simulate blur from window chrome
	tt.Frame()
	post(func() {
		s.windowFocused = true
		s.rxInit().windowFocused.Set(true)
	})
	tt.Frame()
	tt.Frame()
	if !va.panes[1].focused {
		t.Fatal("expected built-in CLI terminal to restore focus when window regains OS focus")
	}

	// Open Settings overlay -> keys/Esc must NOT leak to terminal; closing Settings restores terminal focus.
	post(func() { s.openTerminalAppearance() })
	tt.Frame()
	drainTerminalQueue(va)
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	tt.Frame()
	if reqs := drainTerminalQueue(va); hasTerminalInput(reqs, "key", "Escape") {
		t.Fatalf("Escape leaked into terminal while Settings overlay was open: %+v", reqs)
	}
	if s.settings {
		t.Fatal("expected Escape to close Settings overlay")
	}
	if !va.panes[1].focused {
		t.Fatal("expected built-in CLI terminal to regain focus after closing Settings overlay")
	}

	// Topology change (1 pane -> 2 panes -> back to 1 pane) must preserve focus.
	size := terminal.Size{Cols: 80, Rows: 24}
	if err := va.apply(terminal.Frame{
		Sequence: 2, BaseSequence: 1, Active: 1,
		Layout: &terminal.Layout{Split: 1, Ratio: 0.5, A: &terminal.Layout{Pane: 1}, B: &terminal.Layout{Pane: 2}},
		Panes: []terminal.PaneFrame{
			{ID: 1, Size: size, Cursor: terminal.Cursor{Visible: true}},
			{ID: 2, Size: size, Cursor: terminal.Cursor{Visible: true}},
		},
	}); err != nil {
		t.Fatal(err)
	}
	post(va.bumpRev)
	tt.Frame()
	tt.Frame()
	if !va.panes[1].focused {
		t.Fatal("terminal lost focus after splitting into 2 panes")
	}
	if err := va.apply(terminal.Frame{
		Sequence: 3, BaseSequence: 2, Active: 1,
		Layout: &terminal.Layout{Pane: 1},
		Panes:  []terminal.PaneFrame{{ID: 1, Size: size, Cursor: terminal.Cursor{Visible: true}}},
	}); err != nil {
		t.Fatal(err)
	}
	post(va.bumpRev)
	tt.Frame()
	tt.Frame()
	if !va.panes[1].focused {
		t.Fatal("terminal lost focus after closing split pane back to 1 pane")
	}
}

// TestFocusedWorkspaceTerminalReceivesEscapeAndKeysWhileChatAgentRuns verifies that:
//  1. A side Workspace Terminal does NOT passively steal focus while a Chat Agent is running,
//     so pressing Esc while focused in Chat still interrupts the running Agent (run.cancel).
//  2. Once the user clicks into the side Workspace Terminal, Esc (along with Tab, Shift+Tab,
//     Ctrl+C, and Shift+Enter) ALWAYS enters the focused terminal instead of being swallowed
//     by chat-level Escape shortcuts.
func TestFocusedWorkspaceTerminalReceivesEscapeAndKeysWhileChatAgentRuns(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.connected = true
	s.prefs.Language = "zh-CN"
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.ReduceMotion = true
	s.prefs.ShowWorkspace = true
	s.prefs.ShowChecks = false
	s.page = wsPageTerminal
	s.wsOpenTabs = []int{wsPageTerminal}
	s.workbench.mode = workbenchSessions
	s.workbench.cliMode = false

	th, ok := s.current()
	if !ok {
		t.Fatal("missing default demo thread")
	}
	const runID = "run-esc-chat"
	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  th.ID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-5 * time.Second),
		StartedAt: now.Add(-5 * time.Second),
	}}

	canceledIDs := wireTestRunCancelRPC(t, s)

	v := newTestTerminalView(t)
	s.panel(th.ID).terminal = v

	tt := ui.NewTester(s.view, 1280, 800)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()

	// 1. Side workspace terminal must NOT silently steal focus while an Agent is actively running.
	if v.panes[1] != nil && v.panes[1].focused {
		t.Fatal("side workspace terminal should not auto-focus and steal focus while a chat agent is running")
	}

	// 2. When focus is in Chat (terminal NOT focused), bare Esc interrupts the running chat Agent.
	drainTerminalQueue(v)
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if reqs := drainTerminalQueue(v); hasTerminalInput(reqs, "key", "Escape") {
		t.Fatalf("Esc leaked into unfocused side workspace terminal: %+v", reqs)
	}
	if canceled := canceledIDs(); len(canceled) != 1 || canceled[0] != runID {
		t.Fatalf("expected Esc while focused in chat to trigger run.cancel for %q, got %v", runID, canceled)
	}

	// 3. Once the user clicks into the side workspace terminal, Esc AND terminal shortcuts
	//    (Tab, Shift+Tab, Ctrl+C, Shift+Enter) MUST enter the terminal even while a Chat Agent runs!
	var grid ui.Rect
	for _, node := range tt.AccessAll() {
		if node.Name == s.tr("Terminal") && node.Bounds.H > grid.H {
			grid = node.Bounds
		}
	}
	if grid.H < 80 {
		t.Fatalf("missing side workspace terminal grid, got=%+v texts=%v", grid, tt.Texts())
	}
	tt.ClickAt(grid.Center())
	tt.Frame()
	if !v.panes[1].focused {
		t.Fatalf("expected clicking side workspace terminal (%+v) to focus it", grid)
	}

	drainTerminalQueue(v)
	tt.Type("pwd")
	if reqs := drainTerminalQueue(v); !hasTerminalInput(reqs, "text", "pwd") {
		t.Fatalf("expected normal typing to reach focused side terminal, reqs=%+v", reqs)
	}

	// Esc MUST reach the focused terminal (e.g. Vim / Claude Code / Codex running inside it)
	// and MUST NOT trigger another run.cancel on the chat agent.
	drainTerminalQueue(v)
	tt.Key(0, ui.KeyEscape)
	tt.Key(0, ui.KeyTab)
	tt.Key(ui.Shift, ui.KeyTab)
	tt.Key(ui.Ctrl, ui.KeyC)
	tt.Key(ui.Shift, ui.KeyEnter)
	tt.Frame()
	reqs := drainTerminalQueue(v)
	for _, wantKey := range []string{"Escape", "Tab", "c", "Enter"} {
		if !hasTerminalInput(reqs, "key", wantKey) {
			t.Fatalf("expected key %q to enter focused side terminal while chat agent runs, reqs=%+v", wantKey, reqs)
		}
	}
	if canceled := canceledIDs(); len(canceled) != 1 {
		t.Fatalf("Esc in focused side terminal must NOT cancel chat agent again, got %v", canceled)
	}
}

// TestCLITerminalEscapeAlwaysReachesPTYAndRecoversFocus verifies that inside the dedicated
// Built-in Terminal (workbenchCLI):
//  1. Pressing Esc reaches the terminal and never cancels a background running Chat Agent.
//  2. Even if focus momentarily slipped onto window chrome (e.g. header/titlebar), pressing
//     Esc STILL forwards Escape into the active terminal pane and restores keyboard focus.
//  3. Stale chat-only popover flags (modelPopOpen), wsExpanded, or stale IME preedit on blur
//     never block Esc from entering the CLI terminal.
func TestCLITerminalEscapeAlwaysReachesPTYAndRecoversFocus(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.ctx = nil
	s.connected = true
	s.prefs.Language = "zh-CN"
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.ReduceMotion = true
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.workbench.mode = workbenchCLI
	s.workbench.cliMode = true
	s.workbench.composingCLI = false
	s.workbench.activeBlockID = "vpty-cli-esc"
	s.workbench.ternStatus = app.TernStatus{
		Tabs: []app.TernTab{{
			BlockID:   "vpty-cli-esc",
			Title:     "shark-cmdb",
			AgentKind: "shell",
			HostKind:  domain.CLITermHostBuiltin,
			Live:      true,
		}},
	}

	th, ok := s.current()
	if !ok {
		t.Fatal("missing default thread")
	}
	s.snapshot.Runs = []domain.Run{{
		ID:        "bg-run-1",
		ThreadID:  th.ID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-10 * time.Second),
		StartedAt: now.Add(-10 * time.Second),
	}}

	canceledIDs := wireTestRunCancelRPC(t, s)

	v := newTestTerminalView(t)
	s.cliPTYView("vpty-cli-esc").term = v

	tt := ui.NewTester(s.view, 1280, 760)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Frame()

	// 1. Focused CLI terminal receives Esc and does NOT cancel the background chat agent.
	drainTerminalQueue(v)
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if reqs := drainTerminalQueue(v); !hasTerminalInput(reqs, "key", "Escape") {
		t.Fatalf("expected Esc in full-screen CLI terminal to reach PTY, reqs=%+v", reqs)
	}
	if canceled := canceledIDs(); len(canceled) != 0 {
		t.Fatalf("Esc in CLI terminal must NOT cancel background chat agent, got %v", canceled)
	}

	// 2. Simulate stale IME preedit + blur onto window chrome: blur clears preedit, and
	//    pressing Esc STILL forwards Escape into the terminal AND restores focus to the pane!
	v.panes[1].preedit = "nihao"
	tt.ClickAt(ui.Point{X: 20, Y: 20})
	tt.Frame()
	if v.panes[1].preedit != "" {
		t.Fatalf("expected blur to clear stale IME preedit, got %q", v.panes[1].preedit)
	}

	// Even if a stale chat-only popover or wsExpanded flag remained set from Chat mode,
	// CLI terminal Esc must NOT be swallowed!
	s.setModelPopOpen(true)
	s.setWsExpanded(true)
	tt.Frame()

	drainTerminalQueue(v)
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	tt.Frame()
	if reqs := drainTerminalQueue(v); !hasTerminalInput(reqs, "key", "Escape") {
		t.Fatalf("expected Esc after focus slipped onto chrome to still reach CLI terminal PTY, reqs=%+v", reqs)
	}
	if !v.panes[1].focused {
		t.Fatal("expected Esc fallback in CLI terminal mode to restore focus back to active pane")
	}
	if canceled := canceledIDs(); len(canceled) != 0 {
		t.Fatalf("Esc in CLI mode must NOT cancel background chat agent, got %v", canceled)
	}
}
