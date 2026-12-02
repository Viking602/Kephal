package ui

import (
	"fmt"
	"testing"
	"time"

	"kephal/internal/domain"
	"kephal/internal/workspace"

	"github.com/egoist/mygo/ui"
)

func observeCardExpand(t *testing.T, targetKey string) (*cardExpandSnapshot, *[]cardExpandSnapshot) {
	t.Helper()
	var latest cardExpandSnapshot
	var history []cardExpandSnapshot
	prev := testCardExpandObserver
	testCardExpandObserver = func(key string, snap cardExpandSnapshot) {
		if prev != nil {
			prev(key, snap)
		}
		if key == targetKey {
			latest = snap
			history = append(history, snap)
		}
	}
	t.Cleanup(func() { testCardExpandObserver = prev })
	return &latest, &history
}

func seedSubagentCardExpandDesktop(t *testing.T, dark bool) (*desktop, domain.Thread, *sessionView, []domain.Entry) {
	t.Helper()
	s := demoDesktop()
	s.ctx = nil
	s.connected = true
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
	s.subagentPanelOpen = false
	s.selectedSubagentID = ""

	th, ok := s.current()
	if !ok {
		t.Fatalf("demoDesktop missing active thread")
	}
	now := time.Now()
	runID := "ce-sub-run"
	s.snapshot.Runs = []domain.Run{{
		ID:         runID,
		ThreadID:   th.ID,
		Kind:       "agent",
		State:      domain.Completed,
		CreatedAt:  now.Add(-60 * time.Second),
		StartedAt:  now.Add(-59 * time.Second),
		FinishedAt: now.Add(-5 * time.Second),
	}}
	e1 := domain.Entry{
		Seq:       2,
		ID:        "ce-sub-1",
		RunID:     runID,
		Kind:      "tool",
		Title:     "Agent",
		Status:    "completed",
		StartedAt: now.Add(-45 * time.Second),
		EndedAt:   now.Add(-30 * time.Second),
		Text:      `{"nickname":"Explore","agentPath":"/root/explore","executorAgent":"claude","model":"claude-sonnet-4","effort":"high","prompt":"Inspect workspace layout"}` + "\nAll checks passed.",
	}
	e2 := domain.Entry{
		Seq:       3,
		ID:        "ce-sub-2",
		RunID:     runID,
		Kind:      "tool",
		Title:     "Agent",
		Status:    "completed",
		StartedAt: now.Add(-28 * time.Second),
		EndedAt:   now.Add(-12 * time.Second),
		Text:      `{"nickname":"Long Subagent Continuity Verification Worker","agentPath":"/root/long","executorAgent":"codex","model":"gpt-5","prompt":"Verify long title card expansion"}` + "\nLong summary report ready.",
	}
	v := s.session(th.ID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "ce-in", RunID: runID, Kind: "input", Title: "User", Text: "Run workers"},
		e1,
		e2,
	}
	return s, th, v, []domain.Entry{e1, e2}
}

func TestCardExpandSubagentRowToHeroAndBodyGate(t *testing.T) {
	for _, tc := range []struct {
		name string
		dark bool
	}{
		{name: "light", dark: false},
		{name: "dark", dark: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s, th, v, _ := seedSubagentCardExpandDesktop(t, tc.dark)
			heroSnap, _ := observeCardExpand(t, "subagent-hero")

			tt := ui.NewTester(func(c *ui.Context) {
				p := resolvePalette("nebula-glass", tc.dark, c.Preferences())
				now := c.Now()
				ui.Row(c).Fill().Padding(16).Gap(12).Background(p.Canvas).Children(func() {
					ui.Column(c).Grow(1).FillHeight().Gap(6).Children(func() {
						items, _ := s.threadSubagents(th)
						for _, it := range items {
							s.subagentCompactRow(c, p, th, it.Entry, it.Info, now, false)
						}
					})
					if s.subagentPanelOpen {
						ui.Box(c).Width(420).FillHeight().Children(func() {
							s.subagentPanel(c, p, th, v, false)
						})
					}
				})
			}, 1100, 660)
			tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})

			tt.Frame()
			settleTesterFrames(tt, 400*time.Millisecond)
			if tt.FramePending() {
				t.Fatalf("expected resting subagent rows at 0 FPS")
			}

			// Click first chat row -> expands into right Hero card along 260ms SoftEase!
			if err := tt.Click("Explore"); err != nil {
				t.Fatalf("failed to click Explore row: %v", err)
			}
			tt.Frame()
			if !s.subagentPanelOpen || !heroSnap.InFlight || heroSnap.Duration != cardExpandDur || heroSnap.ItemID != "ce-sub-1" {
				t.Fatalf("expected 260ms subagent Hero expansion, got open=%v snap=%+v", s.subagentPanelOpen, *heroSnap)
			}

			// Early frame (<45% displacement): destination-only badges & body stay gated at 0 alpha.
			tt.Advance(24 * time.Millisecond)
			if heroSnap.Progress < 0.45 && heroSnap.BodyAlpha > 0.01 {
				t.Fatalf("expected Hero body alpha == 0 before 45%% progress (k=%.2f), got %.2f", heroSnap.Progress, heroSnap.BodyAlpha)
			}
			if heroSnap.TranslateX == 0 && heroSnap.ScaleX == 1 {
				t.Fatalf("expected active GPU transform on Hero card during expansion, got %+v", *heroSnap)
			}

			// Late frame (>45%): body fades in smoothly.
			tt.Advance(140 * time.Millisecond)
			if heroSnap.BodyAlpha <= 0.35 {
				t.Fatalf("expected Hero body fading in after 45%% progress, got k=%.2f bodyAlpha=%.2f", heroSnap.Progress, heroSnap.BodyAlpha)
			}

			// Settle cleanly at 0 FPS with exact resting scale=1, translate=0.
			settleTesterFrames(tt, 600*time.Millisecond)
			if heroSnap.InFlight || heroSnap.ScaleX != 1 || heroSnap.ScaleY != 1 || heroSnap.BodyAlpha != 1 || tt.FramePending() {
				t.Fatalf("expected Hero card settled cleanly at 0 FPS, got %+v pending=%v", *heroSnap, tt.FramePending())
			}

			// Switch directly by clicking second (long-title) chat row -> mid-flight close interrupt!
			if err := tt.Click("Long Subagent Continuity Verification Worker"); err != nil {
				t.Fatalf("failed to click long subagent row: %v", err)
			}
			tt.Frame()
			if !heroSnap.InFlight || heroSnap.ItemID != "ce-sub-2" {
				t.Fatalf("expected Hero expand for ce-sub-2, got %+v", *heroSnap)
			}
			tt.Advance(48 * time.Millisecond)
			if err := tt.Click("Close"); err != nil {
				t.Fatalf("expected Close button clickable mid-flight without input lock: %v", err)
			}
			tt.Frame()
			if s.subagentPanelOpen {
				t.Fatalf("expected subagent panel closed immediately")
			}
			settleTesterFrames(tt, 400*time.Millisecond)
			if tt.FramePending() {
				t.Fatalf("expected closed subagent panel settled at 0 FPS")
			}
		})
	}
}

func TestCardExpandSubagentKeyboardFocusRoundTripAndShorterDuration(t *testing.T) {
	s, th, v, _ := seedSubagentCardExpandDesktop(t, false)
	heroSnap, _ := observeCardExpand(t, "subagent-hero")

	tt := ui.NewTester(func(c *ui.Context) {
		p := resolvePalette("nebula-glass", false, c.Preferences())
		if s.subagentPanelOpen && c.Shortcut(0, ui.KeyEscape) {
			s.subagentPanelOpen = false
		}
		now := c.Now()
		ui.Row(c).Fill().Padding(16).Gap(12).Background(p.Canvas).Children(func() {
			ui.Column(c).Grow(1).FillHeight().Gap(6).Children(func() {
				items, _ := s.threadSubagents(th)
				for _, it := range items {
					s.subagentCompactRow(c, p, th, it.Entry, it.Info, now, false)
				}
			})
			if s.subagentPanelOpen {
				ui.Box(c).Width(420).FillHeight().Children(func() {
					s.subagentPanel(c, p, th, v, false)
				})
			}
		})
	}, 1100, 660)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()

	// Tab to Explore row and open via Enter -> shorter 190ms duration + focus into Close button!
	for i := 0; i < 8 && !tt.Focused("Explore"); i++ {
		tt.Key(0, ui.KeyTab)
	}
	if !tt.Focused("Explore") {
		t.Fatalf("could not focus Explore row via Tab")
	}
	tt.Key(0, ui.KeyEnter)
	tt.Frame()
	if !s.subagentPanelOpen || !heroSnap.InFlight || !heroSnap.KeyboardRun || heroSnap.Duration != cardExpandKeyDur {
		t.Fatalf("expected shorter 190ms keyboard Hero expand, got open=%v snap=%+v", s.subagentPanelOpen, *heroSnap)
	}
	if !tt.Focused("Close") {
		t.Fatalf("expected keyboard focus moved into Close button on open")
	}
	settleTesterFrames(tt, 400*time.Millisecond)

	// Press Escape -> closes on first keypress (not eaten by Tooltip!) & restores focus to Explore!
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if s.subagentPanelOpen {
		t.Fatalf("expected Escape to close subagent panel on first press")
	}
	if !tt.Focused("Explore") {
		t.Fatalf("expected keyboard focus restored to Explore row after Escape")
	}
	settleTesterFrames(tt, 400*time.Millisecond)
}

func TestCardExpandWorkspaceBidirectionalExpandAndRestore(t *testing.T) {
	s := demoDesktop()
	s.ctx = nil
	s.connected = true
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.prefs.Language = "en"
	s.prefs.Theme = "nebula-glass"
	s.prefs.Appearance = "light"
	s.prefs.ReduceMotion = false
	s.prefs.ShowWorkspace = true
	s.wsExpanded = false
	s.page = wsPageFiles
	s.wsOpenTabs = []int{wsPageFiles}

	th, ok := s.current()
	if !ok {
		t.Fatalf("missing active thread")
	}
	pv := s.panel(th.ID)
	pv.dir = "."
	pv.loaded = true
	pv.files = []workspace.FileNode{{Name: "main.go", Path: "main.go"}}

	wsSnap, _ := observeCardExpand(t, "ws-expand")

	tt := ui.NewTester(func(c *ui.Context) {
		p := resolvePalette("nebula-glass", false, c.Preferences())
		s.atelierShell(c, p, th, true, false)
	}, 1280, 760)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})

	tt.Frame()
	settleTesterFrames(tt, 700*time.Millisecond)
	if tt.FramePending() {
		t.Fatalf("expected initial docked workspace settled at 0 FPS")
	}

	// Click Expand panel -> full-width workspace expansion!
	if err := tt.Click("Expand panel"); err != nil {
		t.Fatalf("failed to click Expand panel: %v", err)
	}
	tt.Frame()
	if !s.wsExpanded || !wsSnap.InFlight || wsSnap.Mode != "ws-expand" || wsSnap.Duration != workspaceOpenDuration {
		t.Fatalf("expected ws-expand in flight, got expanded=%v snap=%+v", s.wsExpanded, *wsSnap)
	}
	settleTesterFrames(tt, 700*time.Millisecond)
	if wsSnap.InFlight || tt.FramePending() {
		t.Fatalf("expected expanded workspace settled at 0 FPS, snap=%+v pending=%v", *wsSnap, tt.FramePending())
	}

	// Click Restore split -> smooth bidirectional restore back to docked split!
	if err := tt.Click("Restore split"); err != nil {
		t.Fatalf("failed to click Restore split: %v", err)
	}
	tt.Frame()
	if s.wsExpanded || !wsSnap.InFlight || wsSnap.Mode != "ws-restore" || wsSnap.Duration != workspaceOpenDuration {
		t.Fatalf("expected ws-restore in flight, got expanded=%v snap=%+v", s.wsExpanded, *wsSnap)
	}
	tt.Advance(24 * time.Millisecond)
	if wsSnap.Progress < 0.35 && wsSnap.BodyAlpha > 0.01 {
		t.Fatalf("expected left chat column gated while workspace begins restoring, got k=%.2f bodyAlpha=%.2f", wsSnap.Progress, wsSnap.BodyAlpha)
	}
	settleTesterFrames(tt, 700*time.Millisecond)
	if wsSnap.InFlight || wsSnap.BodyAlpha != 1 || tt.FramePending() {
		t.Fatalf("expected restored split settled at 0 FPS, snap=%+v pending=%v", *wsSnap, tt.FramePending())
	}

	// Static exemption: window resize mid-flight snaps immediately.
	if err := tt.Click("Expand panel"); err != nil {
		t.Fatalf("failed to click Expand panel before resize: %v", err)
	}
	tt.Frame()
	tt.Advance(48 * time.Millisecond)
	if !wsSnap.InFlight {
		t.Fatalf("expected ws-expand in flight before resize")
	}
	tt.SetSize(1420, 860)
	tt.Frame()
	if wsSnap.InFlight {
		t.Fatalf("expected static exemption snap on window resize, got %+v", *wsSnap)
	}
	settleTesterFrames(tt, 400*time.Millisecond)
}

func TestCardExpandReduceMotionOSAndAppPref(t *testing.T) {
	for _, tc := range []struct {
		name    string
		osRM    bool
		appPref bool
	}{
		{name: "os-reduce-motion", osRM: true, appPref: false},
		{name: "app-pref-reduce-motion", osRM: false, appPref: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s, th, v, _ := seedSubagentCardExpandDesktop(t, false)
			s.prefs.ReduceMotion = tc.appPref
			heroSnap, _ := observeCardExpand(t, "subagent-hero")

			tt := ui.NewTester(func(c *ui.Context) {
				p := resolvePalette("nebula-glass", false, c.Preferences())
				now := c.Now()
				ui.Row(c).Fill().Padding(16).Gap(12).Background(p.Canvas).Children(func() {
					ui.Column(c).Grow(1).FillHeight().Gap(6).Children(func() {
						items, _ := s.threadSubagents(th)
						for _, it := range items {
							s.subagentCompactRow(c, p, th, it.Entry, it.Info, now, false)
						}
					})
					if s.subagentPanelOpen {
						ui.Box(c).Width(420).FillHeight().Children(func() {
							s.subagentPanel(c, p, th, v, false)
						})
					}
				})
			}, 1100, 660)
			tt.SetPreferences(ui.Preferences{ReduceMotion: tc.osRM, TextScale: 1})
			tt.Frame()

			if err := tt.Click("Explore"); err != nil {
				t.Fatalf("failed to click Explore: %v", err)
			}
			tt.Frame()
			if !heroSnap.InFlight || !heroSnap.ReduceMotion || heroSnap.Duration != reduceMotionFadeDur {
				t.Fatalf("expected 150ms ReduceMotion fade on Hero expand, got %+v", *heroSnap)
			}
			tt.Advance(64 * time.Millisecond)
			if heroSnap.TranslateX != 0 || heroSnap.TranslateY != 0 || heroSnap.ScaleX != 1 || heroSnap.ScaleY != 1 {
				t.Fatalf("expected zero displacement/scale under ReduceMotion, got %+v", *heroSnap)
			}
			if heroSnap.StageAlpha <= 0 || heroSnap.StageAlpha >= 1 {
				t.Fatalf("expected mid-fade StageAlpha in (0,1), got %.2f", heroSnap.StageAlpha)
			}
			settleTesterFrames(tt, 400*time.Millisecond)
			if heroSnap.InFlight || heroSnap.StageAlpha != 1 || tt.FramePending() {
				t.Fatalf("expected ReduceMotion Hero expand settled at 0 FPS, snap=%+v pending=%v", *heroSnap, tt.FramePending())
			}

			// Verify workspace expand/restore under ReduceMotion also uses 150ms pure fade.
			wsSnap, _ := observeCardExpand(t, "ws-expand")
			s.prefs.ShowWorkspace = true
			s.wsExpanded = false
			s.page = wsPageFiles
			s.wsOpenTabs = []int{wsPageFiles}
			pv := s.panel(th.ID)
			pv.dir = "."
			pv.loaded = true
			pv.files = []workspace.FileNode{{Name: "a.go", Path: "a.go"}}

			ttWS := ui.NewTester(func(c *ui.Context) {
				p := resolvePalette("nebula-glass", false, c.Preferences())
				s.atelierShell(c, p, th, true, false)
			}, 1280, 760)
			ttWS.SetPreferences(ui.Preferences{ReduceMotion: tc.osRM, TextScale: 1})
			ttWS.Frame()
			settleTesterFrames(ttWS, 400*time.Millisecond)

			if err := ttWS.Click("Expand panel"); err != nil {
				t.Fatalf("failed to click Expand panel (%s): %v", fmt.Sprint(tc.name), err)
			}
			ttWS.Frame()
			if !wsSnap.InFlight || !wsSnap.ReduceMotion || wsSnap.Duration != reduceMotionFadeDur {
				t.Fatalf("expected 150ms ReduceMotion fade on ws-expand, got %+v", *wsSnap)
			}
			settleTesterFrames(ttWS, 400*time.Millisecond)
			if wsSnap.InFlight || ttWS.FramePending() {
				t.Fatalf("expected ReduceMotion ws-expand settled at 0 FPS")
			}
		})
	}
}
