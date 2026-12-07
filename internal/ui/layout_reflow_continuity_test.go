package ui

import (
	"fmt"
	"math"
	"testing"
	"time"

	"kephal/internal/app"
	"kephal/internal/domain"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func observeKanbanReflow(t *testing.T, s *desktop) *map[string]kanbanCardReflowSnapshot {
	t.Helper()
	latest := make(map[string]kanbanCardReflowSnapshot)
	prev := testKanbanCardObserver
	testKanbanCardObserver = func(itemID string, snap kanbanCardReflowSnapshot) {
		if prev != nil {
			prev(itemID, snap)
		}
		// Both columns can emit a snapshot while the old card is exiting.
		for _, item := range s.workbench.boardState.Items {
			if item.ID == itemID && item.Column == snap.Column {
				latest[itemID] = snap
				break
			}
		}
	}
	t.Cleanup(func() { testKanbanCardObserver = prev })
	return &latest
}

func observeGridReflow(t *testing.T, targetGrid string) (*map[string]gridReflowSnapshot, *map[string][]gridReflowSnapshot) {
	t.Helper()
	latest := make(map[string]gridReflowSnapshot)
	history := make(map[string][]gridReflowSnapshot)
	prev := testGridReflowObserver
	testGridReflowObserver = func(gridKey string, snap gridReflowSnapshot) {
		if prev != nil {
			prev(gridKey, snap)
		}
		if gridKey == targetGrid {
			latest[snap.ItemID] = snap
			history[snap.ItemID] = append(history[snap.ItemID], snap)
		}
	}
	t.Cleanup(func() { testGridReflowObserver = prev })
	return &latest, &history
}

func newLayoutReflowDesktop(dark bool) *desktop {
	s := demoDesktop()
	s.ctx = nil
	s.connected = true
	s.writes = nil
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
	s.settingsRuntimeQuery = ""
	s.mp.agentFilter = ""
	s.mp.providerSearch = ""
	return s
}

func assertNoDiagonalGridTraversal(t *testing.T, label string, frames []gridReflowSnapshot) {
	t.Helper()
	for idx, f := range frames {
		if !f.InFlight {
			continue
		}
		switch f.Phase {
		case gridReflowCrossExit:
			if math.Abs(float64(f.TranslateY-f.OldRowDeltaY)) > 0.05 {
				t.Fatalf("%s frame %d (CrossExit): TranslateY=%.2f deviated from OldRowDeltaY=%.2f (diagonal traversal!)",
					label, idx, f.TranslateY, f.OldRowDeltaY)
			}
		case gridReflowCrossEnter:
			if math.Abs(float64(f.TranslateY)) > 0.05 {
				t.Fatalf("%s frame %d (CrossEnter): TranslateY=%.2f != 0 (diagonal traversal!)",
					label, idx, f.TranslateY)
			}
		case gridReflowSameRow:
			if math.Abs(float64(f.TranslateY)) > 0.05 {
				t.Fatalf("%s frame %d (SameRow): TranslateY=%.2f != 0", label, idx, f.TranslateY)
			}
		}
	}
}

func TestLayoutReflowKanbanCrossColumnAndSiblings(t *testing.T) {
	for _, tc := range []struct {
		name string
		dark bool
	}{
		{name: "light", dark: false},
		{name: "dark", dark: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := newLayoutReflowDesktop(tc.dark)
			s.prefs.Language = "zh"
			s.workbench.boardState = app.BoardState{
				Items: []app.BoardItem{
					{ID: "t-1", Title: "Short first task", Column: "backlog", AssignedAgent: "claude"},
					{ID: "t-2", Title: "Middle backlog task", Column: "backlog", AssignedAgent: "codex"},
					{ID: "t-3", Title: "Long backlog task title verifying multi-line wrap without layout jump across kanban columns", Description: "Detailed description verifying card height and text preservation during cross-column flight.", Column: "backlog", Source: "github", IssueNumber: 42},
					{ID: "t-4", Title: "Active CLI task", Column: "in_progress", AssignedAgent: "claude"},
					{ID: "t-5", Title: "Review task", Column: "review", AssignedAgent: "gemini"},
					{ID: "t-6", Title: "Completed last task", Column: "done", AssignedAgent: "codex"},
				},
			}
			snaps := observeKanbanReflow(t, s)

			tt, testCtx := newTesterWithContext(func() {
				c := ui.Current()
				p := resolvePalette("nebula-glass", tc.dark, c.Preferences())

				ui.Column().Key("board-test-root").Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(p.Canvas)).Children(func() {
					s.renderKanbanColumns(p, s.workbench.boardState.Items)
				})
			}, 1280, 720)
			tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})

			tt.Frame()
			settleTesterFrames(tt, 400*time.Millisecond)
			if tt.FrameRequested() {
				t.Fatalf("expected resting kanban board at 0 FPS")
			}

			initSnap := (*snaps)["t-1"]
			if initSnap.Column != "backlog" || !initSnap.MatchActive || !initSnap.PositionActive || initSnap.Duration != kanbanCardMoveDur || initSnap.StaticExempt {
				t.Fatalf("unexpected initial kanban transition for t-1: %+v", initSnap)
			}
			if initSnap.ColumnCount != 3 {
				t.Fatalf("expected backlog count 3, got %d", initSnap.ColumnCount)
			}

			// Click Advance on t-1 (backlog -> in_progress).
			if err := tt.Click("移入进行中"); err != nil {
				t.Fatalf("click backlog advance: %v", err)
			}
			tt.Frame()
			tt.Advance(40 * time.Millisecond)

			movedSnap := (*snaps)["t-1"]
			if movedSnap.Column != "in_progress" || movedSnap.ColumnCount != 2 || !movedSnap.MatchActive || !movedSnap.PositionActive {
				t.Fatalf("expected cross-column Match+Position active for t-1, got %+v", movedSnap)
			}
			sibSnap := (*snaps)["t-2"]
			if sibSnap.Column != "backlog" || sibSnap.ColumnCount != 2 || !sibSnap.PositionActive {
				t.Fatalf("expected sibling t-2 Position reflow in backlog (count=2), got %+v", sibSnap)
			}

			// Rapid mid-flight advances (in_progress -> review -> done) without waiting for 240ms settle.
			if err := tt.Click("提交人工确认"); err != nil {
				t.Fatalf("rapid second advance t-1: %v", err)
			}
			tt.Frame()
			tt.Advance(110 * time.Millisecond) // still mid-flight (< 240ms kanbanCardMoveDur)
			if err := tt.Click("确认完成"); err != nil {
				t.Fatalf("rapid third advance t-1: %v", err)
			}
			tt.Frame()
			// Also verify clicking a stationary sibling card (t-2) immediately mid-flight (16ms) is never blocked.
			tt.Advance(16 * time.Millisecond)
			if err := tt.Click("移入进行中"); err != nil {
				t.Fatalf("mid-flight sibling advance t-2: %v", err)
			}
			tt.Frame()
			settleTesterFrames(tt, 500*time.Millisecond)

			doneSnap := (*snaps)["t-1"]
			if doneSnap.Column != "done" || doneSnap.ColumnCount != 2 {
				t.Fatalf("expected t-1 settled in done column (count=2), got %+v", doneSnap)
			}
			if (*snaps)["t-2"].Column != "in_progress" {
				t.Fatalf("expected sibling t-2 advanced to in_progress mid-flight, got %+v", (*snaps)["t-2"])
			}
			if tt.FrameRequested() {
				t.Fatalf("expected kanban board settled at 0 FPS after rapid advances")
			}

			// Window resize static exemption: cards must snap without reflow animation.
			// Track the layout frames triggered by Resize.
			var sawKanbanResizeExempt bool
			prevObs := testKanbanCardObserver
			testKanbanCardObserver = func(itemID string, snap kanbanCardReflowSnapshot) {
				if prevObs != nil {
					prevObs(itemID, snap)
				}
				if itemID == "t-1" && snap.StaticExempt && snap.Duration == -1 {
					sawKanbanResizeExempt = true
				}
			}
			tt.Resize(960, 720)
			tt.Frame()
			testKanbanCardObserver = prevObs
			if !sawKanbanResizeExempt {
				t.Fatalf("expected static exemption (Duration=-1) during kanban window resize")
			}

			// Subsequent frame at steady size restores normal transitions.
			tt.Frame()
			afterResize := (*snaps)["t-1"]
			if afterResize.StaticExempt || afterResize.Duration != kanbanCardMoveDur {
				t.Fatalf("expected normal transition restored after resize, got %+v", afterResize)
			}

			// Empty board state renders cleanly at 0 FPS without panicking.
			testCtx.Post(func() {
				s.workbench.boardState.Items = nil
				s.bumpBoard()
			})
			tt.Frame()
			settleTesterFrames(tt, 400*time.Millisecond)
			if !tt.HasText("已完成") || tt.FrameRequested() {
				t.Fatalf("expected empty kanban board settled cleanly at 0 FPS")
			}
		})
	}
}

func TestLayoutReflowSettingsRuntimesGridNonDiagonalAndInterruption(t *testing.T) {
	regRTs := domain.RegisteredRuntimes()
	if len(regRTs) < 3 {
		t.Skipf("requires >=3 registered runtimes for multi-row narrow grid, got %d", len(regRTs))
	}
	// In narrow layout, cols = 2, so index 2 is at (row=1, col=0) and index 4 (if present) is at (row=2, col=0).
	crossItem := regRTs[2]

	s := newLayoutReflowDesktop(false)
	s.settingsRuntime = regRTs[0].ID
	query := s.rxInit().settingsRuntimeQuery

	latest, history := observeGridReflow(t, "settings-runtimes-grid")

	tt, testCtx := newTesterWithContext(func() {
		c := ui.Current()
		p := resolvePalette("nebula-glass", false, c.Preferences())

		ui.Column().Key("rt-grid-test-root").Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(16, 20), style.Background(p.Canvas)).Children(func() {
			s.settingsRuntimesPage(func() bool { return true })
		})
	}, 640, 720)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})

	// Initial layout establishes steady 2-row grid coordinates.
	tt.Frame()
	tt.Frame()
	if (*latest)[crossItem.ID].InFlight {
		t.Fatalf("initial steady grid should not animate: %+v", (*latest)[crossItem.ID])
	}

	// Filter to crossItem so it moves UP from (row=1, col=0) -> (row=0, col=0).
	clear(*history)
	testCtx.Post(func() { query.Set(crossItem.ID) })
	tt.Frame()
	for i := 0; i < 20; i++ {
		tt.Advance(16 * time.Millisecond)
	}

	upFrames := (*history)[crossItem.ID]
	assertNoDiagonalGridTraversal(t, "runtimes-cross-up", upFrames)

	var sawUpExit, sawUpEnter, sawElevatedZ bool
	for _, f := range upFrames {
		if f.Phase == gridReflowCrossExit {
			sawUpExit = true
			if f.OldRowDeltaY <= 0 {
				t.Fatalf("cross-row UP exit should have positive OldRowDeltaY (staying on row 1), got %.2f", f.OldRowDeltaY)
			}
			if f.ZIndex == 2 {
				sawElevatedZ = true
			}
		}
		if f.Phase == gridReflowCrossEnter {
			sawUpEnter = true
			if f.ZIndex == 2 {
				sawElevatedZ = true
			}
		}
	}
	if !sawUpExit || !sawUpEnter || !sawElevatedZ {
		t.Fatalf("expected both CrossExit and CrossEnter with ZIndex=2 on row 1->0 move (exit=%v enter=%v z=%v)",
			sawUpExit, sawUpEnter, sawElevatedZ)
	}
	endUp := (*latest)[crossItem.ID]
	if endUp.InFlight || endUp.TranslateX != 0 || endUp.TranslateY != 0 || endUp.Opacity != 1 || endUp.ZIndex != 0 {
		t.Fatalf("expected clean resting state after cross-up settle, got %+v", endUp)
	}

	// Clear filter so crossItem moves DOWN from (row=0, col=0) -> (row=1, col=0):
	// must exit trailing edge of row 0 and enter leading edge of row 1 without diagonal travel.
	clear(*history)
	testCtx.Post(func() { query.Set("") })
	tt.Frame()
	for i := 0; i < 20; i++ {
		tt.Advance(16 * time.Millisecond)
	}

	downFrames := (*history)[crossItem.ID]
	assertNoDiagonalGridTraversal(t, "runtimes-cross-down", downFrames)

	var sawDownExit, sawDownEnter bool
	for _, f := range downFrames {
		if f.Phase == gridReflowCrossExit {
			sawDownExit = true
			if f.OldRowDeltaY >= 0 {
				t.Fatalf("cross-row DOWN exit should have negative OldRowDeltaY (staying on row 0), got %.2f", f.OldRowDeltaY)
			}
		}
		if f.Phase == gridReflowCrossEnter {
			sawDownEnter = true
			if f.TranslateX > 0.05 {
				t.Fatalf("cross-row DOWN entry should enter from leading edge (TranslateX <= 0), got %.2f", f.TranslateX)
			}
		}
	}
	if !sawDownExit || !sawDownEnter {
		t.Fatalf("expected both CrossExit and CrossEnter on row 0->1 move (exit=%v enter=%v)", sawDownExit, sawDownEnter)
	}

	// Mid-flight interruption: start filtering, reverse back after 60ms before Phase 2 finishes.
	clear(*history)
	testCtx.Post(func() { query.Set(crossItem.ID) })
	tt.Frame()
	tt.Advance(60 * time.Millisecond)
	testCtx.Post(func() { query.Set("") })
	tt.Frame()
	for i := 0; i < 20; i++ {
		tt.Advance(16 * time.Millisecond)
	}
	assertNoDiagonalGridTraversal(t, "runtimes-interrupt", (*history)[crossItem.ID])
	afterInterrupt := (*latest)[crossItem.ID]
	if afterInterrupt.InFlight || afterInterrupt.TranslateX != 0 || afterInterrupt.TranslateY != 0 || afterInterrupt.ZIndex != 0 {
		t.Fatalf("expected clean settle after mid-flight filter reversal, got %+v", afterInterrupt)
	}

	// Empty filter state and recovery.
	testCtx.Post(func() { query.Set("___no_matching_agent_xyz___") })
	tt.Frame()
	if !tt.HasText("No matching agents") {
		t.Fatalf("expected 'No matching agents' empty state on zero-match query")
	}
	testCtx.Post(func() { query.Set("") })
	tt.Frame()
	settleTesterFrames(tt, 400*time.Millisecond)
	if !tt.HasText(runtimeName(crossItem.ID)) || tt.FrameRequested() {
		t.Fatalf("expected grid cards recovered and settled at 0 FPS after clearing empty query")
	}
}

func TestLayoutReflowModelProvidersGridSameRowCrossRowAndStaticExemption(t *testing.T) {
	s := newLayoutReflowDesktop(true)
	providers := []domain.CustomModelProvider{
		{ID: "prov-alpha", Name: "Alpha Claude", API: domain.ProviderAPIAnthropic, Enabled: true, Agents: []string{"claude"}},
		{ID: "prov-beta", Name: "Beta OpenAI", API: domain.ProviderAPIOpenAICompletions, Enabled: true, Agents: []string{"codex"}},
		{ID: "prov-gamma", Name: "Gamma Shared", API: domain.ProviderAPIMagpie, Enabled: true, Agents: []string{"claude", "codex"}},
		{ID: "prov-delta", Name: "Delta Shared", API: domain.ProviderAPIMagpie, Enabled: true, Agents: []string{"claude", "codex"}},
		{ID: "prov-epsilon", Name: "Epsilon Shared", API: domain.ProviderAPIMagpie, Enabled: true, Agents: []string{"claude", "codex"}},
		{ID: "prov-zeta", Name: "Zeta Shared", API: domain.ProviderAPIMagpie, Enabled: true, Agents: []string{"claude", "codex"}},
	}
	s.mp.selectedID = modelCatalogID
	latest, history := observeGridReflow(t, "mp-provider-grid")

	tt, testCtx := newTesterWithContext(func() {
		c := ui.Current()
		p := resolvePalette("nebula-glass", true, c.Preferences())
		windowSize := c.Size()

		ui.Column().Key("mp-grid-test-root").Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(16, 20), style.Background(p.Canvas)).Children(func() {
			ui.DynamicOn(func() bool { return windowSize.Get().Width < 700 }, func(narrow bool) {
				s.settingsProviderStrip(p, providers, 0, narrow)
			})
		})
	}, 1100, 720)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})

	// Steady 2+ row 4-col grid.
	tt.Frame()
	tt.Frame()

	// Filter to "claude" agent: hides builtin-codex (unless bridge) and prov-beta.
	// Row-0 items shift horizontally (SameRow), while row-1 providers move up to row 0 (CrossRow)!
	clear(*history)
	testCtx.Post(func() {
		s.mp.agentFilter = "claude"
		s.bumpMP()
	})
	tt.Frame()
	for i := 0; i < 20; i++ {
		tt.Advance(16 * time.Millisecond)
	}

	var sawSameRow, sawCrossExit, sawCrossEnter bool
	for id, frames := range *history {
		assertNoDiagonalGridTraversal(t, fmt.Sprintf("mp-filter-%s", id), frames)
		for _, f := range frames {
			switch f.Phase {
			case gridReflowSameRow:
				if f.InFlight && math.Abs(float64(f.TranslateX)) > 0.5 {
					sawSameRow = true
				}
			case gridReflowCrossExit:
				sawCrossExit = true
			case gridReflowCrossEnter:
				sawCrossEnter = true
			}
		}
	}
	if !sawSameRow {
		t.Fatalf("expected at least one same-row horizontal glide when filtering model providers")
	}
	if !sawCrossExit || !sawCrossEnter {
		t.Fatalf("expected non-diagonal cross-row exit+enter when row-1 providers move up to row 0 (exit=%v enter=%v)",
			sawCrossExit, sawCrossEnter)
	}

	// Static exemption 1: window resize within wide breakpoint snaps immediately.
	testCtx.Post(func() {
		s.mp.agentFilter = ""
		s.bumpMP()
	})
	tt.Frame()
	settleTesterFrames(tt, 400*time.Millisecond)

	clear(*history)
	tt.Resize(920, 720)
	tt.Frame()
	var sawResizeExempt bool
	for _, f := range (*history)["prov-alpha"] {
		if f.InFlight || f.TranslateX != 0 || f.TranslateY != 0 {
			t.Fatalf("window resize must not animate grid cards, got %+v", f)
		}
		if f.StaticExempt {
			sawResizeExempt = true
		}
	}
	if !sawResizeExempt {
		t.Fatalf("expected static exemption recorded on window resize, latest=%+v", (*latest)["prov-alpha"])
	}

	// The responsive breakpoint mounts the narrow grid directly at its new positions.
	wideRow := (*latest)["prov-gamma"].NewRow
	clear(*history)
	tt.Resize(620, 720)
	tt.Frame()
	breakpointFrames := (*history)["prov-gamma"]
	for _, f := range breakpointFrames {
		if f.InFlight || f.TranslateX != 0 || f.TranslateY != 0 {
			t.Fatalf("responsive breakpoint switch must not animate grid cards, got %+v", f)
		}
	}
	if len(breakpointFrames) == 0 || (*latest)["prov-gamma"].NewRow <= wideRow {
		t.Fatalf("expected provider to mount directly in its narrow-grid row, wide row=%d latest=%+v", wideRow, (*latest)["prov-gamma"])
	}

	// Filtering INSIDE steady narrow 2-col layout DOES animate non-diagonally.
	tt.Frame() // establish steady narrow host width
	clear(*history)
	testCtx.Post(func() {
		s.mp.providerSearch = "shared"
		s.bumpMP()
	})
	tt.Frame()
	for i := 0; i < 20; i++ {
		tt.Advance(16 * time.Millisecond)
	}
	var sawNarrowCrossExit, sawNarrowCrossEnter bool
	for id, frames := range *history {
		assertNoDiagonalGridTraversal(t, fmt.Sprintf("mp-narrow-%s", id), frames)
		for _, f := range frames {
			if f.Phase == gridReflowCrossExit {
				sawNarrowCrossExit = true
			}
			if f.Phase == gridReflowCrossEnter {
				sawNarrowCrossEnter = true
			}
		}
	}
	if !sawNarrowCrossExit || !sawNarrowCrossEnter {
		t.Fatalf("expected non-diagonal cross-row reflow inside steady narrow layout (exit=%v enter=%v)",
			sawNarrowCrossExit, sawNarrowCrossEnter)
	}

	// Empty provider search state renders cleanly.
	testCtx.Post(func() {
		s.mp.providerSearch = "___no_matching_provider___"
		s.bumpMP()
	})
	tt.Frame()
	if !tt.HasText("No matching providers") {
		t.Fatalf("expected 'No matching providers' empty state on zero-match search")
	}
}

func TestLayoutReflowReduceMotionOSAndAppPref(t *testing.T) {
	for _, tc := range []struct {
		name  string
		osRM  bool
		appRM bool
	}{
		{name: "os_reduce_motion", osRM: true, appRM: false},
		{name: "app_pref_reduce_motion", osRM: false, appRM: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := newLayoutReflowDesktop(false)
			s.prefs.ReduceMotion = tc.appRM
			s.workbench.boardState = app.BoardState{
				Items: []app.BoardItem{
					{ID: "rm-1", Title: "ReduceMotion card", Column: "backlog", AssignedAgent: "claude"},
				},
			}
			providers := []domain.CustomModelProvider{
				{ID: "p1", Name: "One", API: domain.ProviderAPIAnthropic, Enabled: true, Agents: []string{"claude"}},
				{ID: "p2", Name: "Two", API: domain.ProviderAPIOpenAICompletions, Enabled: true, Agents: []string{"codex"}},
				{ID: "p3", Name: "Three", API: domain.ProviderAPIMagpie, Enabled: true, Agents: []string{"claude", "codex"}},
				{ID: "p4", Name: "Four", API: domain.ProviderAPIMagpie, Enabled: true, Agents: []string{"claude", "codex"}},
				{ID: "p5", Name: "Five", API: domain.ProviderAPIMagpie, Enabled: true, Agents: []string{"claude", "codex"}},
			}

			kanbanSnaps := observeKanbanReflow(t, s)
			gridLatest, gridHistory := observeGridReflow(t, "mp-provider-grid")

			tt, testCtx := newTesterWithContext(func() {
				c := ui.Current()
				s.rxInit().bindViewContext(c)
				p := resolvePalette("nebula-glass", false, c.Preferences())

				ui.Column().Key("rm-reflow-root").Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(12, 16), style.Gap(12), style.Background(p.Canvas)).Children(func() {
					s.settingsProviderStrip(p, providers, 0, false)
					s.renderKanbanColumns(p, s.workbench.boardState.Items)
				})
			}, 1100, 760, ui.TesterOptions{ReduceMotion: tc.osRM, Preferences: ui.Preferences{TextScale: 1}})

			tt.Frame()
			tt.Frame()

			// 1. Kanban under ReduceMotion: no Match/Position displacement, 150ms pure opacity fade.
			ks := (*kanbanSnaps)["rm-1"]
			if !ks.ReduceMotion || ks.MatchActive || ks.PositionActive || ks.Duration != reduceMotionFadeDur {
				t.Fatalf("expected Kanban ReduceMotion 150ms pure fade (no Match/Position), got %+v", ks)
			}

			// 2. Grid reflow under ReduceMotion: zero displacement, 150ms pure fade.
			clear(*gridHistory)
			testCtx.Post(func() {
				s.mp.agentFilter = "claude"
				s.bumpMP()
			})
			tt.Frame()
			for i := 0; i < 14; i++ {
				tt.Advance(16 * time.Millisecond)
			}

			var sawFadeFrame bool
			for id, frames := range *gridHistory {
				for idx, f := range frames {
					if f.TranslateX != 0 || f.TranslateY != 0 || f.ZIndex != 0 {
						t.Fatalf("ReduceMotion grid %s frame %d had displacement/z lift: %+v", id, idx, f)
					}
					if f.InFlight {
						sawFadeFrame = true
						if f.Phase != gridReflowReduceFade || f.Duration != reduceMotionFadeDur || !f.ReduceMotion {
							t.Fatalf("expected gridReflowReduceFade 150ms for %s, got %+v", id, f)
						}
					}
				}
			}
			if !sawFadeFrame {
				t.Fatalf("expected active 150ms ReduceMotion fade frames during provider filter change")
			}
			if end := (*gridLatest)["p5"]; end.InFlight || end.Opacity != 1 {
				t.Fatalf("expected ReduceMotion grid settled at Opacity=1 after 224ms, got %+v", end)
			}
		})
	}
}
