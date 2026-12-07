package ui

import (
	"fmt"
	"testing"
	"time"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/workspace"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
)

func observeElasticPill(t *testing.T, targetKey string) (*elasticPillSnapshot, *[]elasticPillSnapshot) {
	t.Helper()
	var latest elasticPillSnapshot
	var history []elasticPillSnapshot
	prev := testElasticPillObserver
	testElasticPillObserver = func(key string, snap elasticPillSnapshot) {
		if key == targetKey {
			latest = snap
			history = append(history, snap)
		}
	}
	t.Cleanup(func() { testElasticPillObserver = prev })
	return &latest, &history
}

// Keep the window context so tests can post fixture changes to the mounted graph.
func newTesterWithContext(view func(), width, height float32, options ...ui.TesterOptions) (*ui.Tester, *ui.Context) {
	var c *ui.Context
	mount := func() {
		c = ui.Current()
		view()
	}
	if len(options) != 0 {
		tt := ui.NewTesterWith(mount, width, height, options[0])
		return tt, c
	}
	tt := ui.NewTester(mount, width, height)
	return tt, c
}

func settleTesterFrames(tt *ui.Tester, maxWait time.Duration) time.Duration {
	elapsed := time.Duration(0)
	for tt.FrameRequested() && elapsed < maxWait {
		tt.Frame()
		elapsed += 16 * time.Millisecond
	}
	return elapsed
}

func TestElasticPillHorizontalStretchSqueezeAndExactRest(t *testing.T) {
	for _, tc := range []struct {
		name   string
		preset string
		dark   bool
	}{
		{name: "nebula-light", preset: "nebula-glass", dark: false},
		{name: "nebula-dark", preset: "nebula-glass", dark: true},
		{name: "classic-dark", preset: "graphite-obsidian", dark: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			labels := []string{"A", "Medium", "Very Long Tab Title 非常长的标签", "End"}
			active := ui.NewSignal(0)
			latest, history := observeElasticPill(t, "test-seg")

			var trackBounds ui.Rect
			btnBounds := make([]ui.Rect, len(labels))

			tt := ui.NewTester(func() {
				c := ui.Current()
				p := resolvePalette(tc.preset, tc.dark, c.Preferences())
				ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(20), style.Align(style.Start)).Children(func() {
					settingsGlassSegmented(func() palette { return p }, "test-seg", labels, active.Get, active.Set)
				})
			}, 720, 120)
			tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})

			// Frame 0: initial resting state settles immediately at 0 FPS.
			tt.Frame()
			if tt.FrameRequested() {
				t.Fatalf("expected 0 FPS on initial mount frame")
			}
			for i, lbl := range labels {
				r, ok := tt.Find(lbl)
				if !ok {
					t.Fatalf("missing button %q", lbl)
				}
				btnBounds[i] = r
			}
			// Derive track origin from frame 1 (steady rest on tab 0).
			tt.Frame()
			if !latest.Active || latest.InFlight {
				t.Fatalf("expected active settled pill at rest, got %+v", *latest)
			}
			trackBounds.X = btnBounds[0].X - latest.Rect.X
			trackBounds.Y = btnBounds[0].Y - latest.Rect.Y
			if absF32(latest.Rect.W-btnBounds[0].W) > 0.1 || absF32(latest.Rect.H-btnBounds[0].H) > 0.1 {
				t.Fatalf("frame-1 resting pill mismatch: pill=%+v btn0=%+v", latest.Rect, btnBounds[0])
			}

			// Forward switch: first item (0) -> long item (2).
			*history = nil
			if err := tt.Click(labels[2]); err != nil {
				t.Fatalf("click tab 2: %v", err)
			}
			if !tt.FrameRequested() {
				t.Fatal("expected elastic pill animation frames after switching tab 0 -> 2")
			}

			var peakStretch float32
			var peakSqueeze float32
			var minHeight float32 = 999
			sawMidFlight := false
			for elapsed := time.Duration(0); tt.FrameRequested() && elapsed < 600*time.Millisecond; elapsed += 16 * time.Millisecond {
				tt.Advance(16 * time.Millisecond)
				if latest.InFlight {
					sawMidFlight = true
					stretch := latest.Rect.W - latest.RestLength
					if stretch > peakStretch {
						peakStretch = stretch
					}
					if latest.SqueezeRatio > peakSqueeze {
						peakSqueeze = latest.SqueezeRatio
					}
					if latest.Rect.H < minHeight {
						minHeight = latest.Rect.H
					}
					// Hitboxes must stay completely stationary during flight.
					for i, lbl := range labels {
						curR, ok := tt.Find(lbl)
						if !ok {
							t.Fatalf("button %q disappeared mid-flight", lbl)
						}
						if absF32(curR.X-btnBounds[i].X) > 0.05 || absF32(curR.W-btnBounds[i].W) > 0.05 {
							t.Fatalf("button %q hitbox shifted mid-flight: got %+v want %+v", lbl, curR, btnBounds[i])
						}
					}
				}
			}

			if !sawMidFlight {
				t.Fatal("expected mid-flight samples during tab switch")
			}
			if peakStretch < 8.0 {
				t.Fatalf("expected leading edge ahead of trailing edge (stretch >= 8px), got %.2fpx", peakStretch)
			}
			if peakSqueeze < 0.09 || peakSqueeze > 0.155 {
				t.Fatalf("expected peak cross-axis compression near 15%% ([0.09, 0.155]), got %.3f", peakSqueeze)
			}
			if minHeight >= btnBounds[2].H*0.92 {
				t.Fatalf("expected pill height to visibly compress mid-flight, minH=%.2f restH=%.2f", minHeight, btnBounds[2].H)
			}
			if tt.FrameRequested() {
				t.Fatal("pill animation did not settle strictly to 0 FPS within 600ms")
			}

			// Final frame must match target button rect with zero pixel jump and restored height.
			wantX := btnBounds[2].X - trackBounds.X
			wantY := btnBounds[2].Y - trackBounds.Y
			if absF32(latest.Rect.X-wantX) > 0.1 || absF32(latest.Rect.Y-wantY) > 0.1 ||
				absF32(latest.Rect.W-btnBounds[2].W) > 0.1 || absF32(latest.Rect.H-btnBounds[2].H) > 0.1 {
				t.Fatalf("final frame misalignment: got=%+v want=(%.2f,%.2f %.2fx%.2f)",
					latest.Rect, wantX, wantY, btnBounds[2].W, btnBounds[2].H)
			}
			if latest.SqueezeRatio != 0 || latest.Alpha != 1 {
				t.Fatalf("expected settled squeeze=0 alpha=1, got squeeze=%.3f alpha=%.3f", latest.SqueezeRatio, latest.Alpha)
			}

			// Reverse switch: last item (3) -> first item (0).
			if err := tt.Click(labels[3]); err != nil {
				t.Fatalf("click tab 3: %v", err)
			}
			settleTesterFrames(tt, 600*time.Millisecond)
			if err := tt.Click(labels[0]); err != nil {
				t.Fatalf("click tab 0: %v", err)
			}
			var revPeakSqueeze float32
			for elapsed := time.Duration(0); tt.FrameRequested() && elapsed < 600*time.Millisecond; elapsed += 16 * time.Millisecond {
				tt.Advance(16 * time.Millisecond)
				if latest.SqueezeRatio > revPeakSqueeze {
					revPeakSqueeze = latest.SqueezeRatio
				}
			}
			if revPeakSqueeze < 0.09 {
				t.Fatalf("expected reverse flight compression >= 0.09, got %.3f", revPeakSqueeze)
			}
			if tt.FrameRequested() {
				t.Fatal("reverse flight did not settle to 0 FPS")
			}
			wantX0 := btnBounds[0].X - trackBounds.X
			if absF32(latest.Rect.X-wantX0) > 0.1 || absF32(latest.Rect.W-btnBounds[0].W) > 0.1 {
				t.Fatalf("reverse final frame misalignment: got=%+v wantX=%.2f wantW=%.2f", latest.Rect, wantX0, btnBounds[0].W)
			}
		})
	}
}

func TestElasticPillRapidMidFlightInterrupt(t *testing.T) {
	labels := []string{"First", "Second", "Third", "Fourth"}
	active := ui.NewSignal(0)
	latest, _ := observeElasticPill(t, "rapid-seg")

	tt := ui.NewTester(func() {
		c := ui.Current()
		p := resolvePalette("nebula-glass", false, c.Preferences())
		ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(16), style.Align(style.Start)).Children(func() {
			settingsGlassSegmented(func() palette { return p }, "rapid-seg", labels, active.Get, active.Set)
		})
	}, 600, 100)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Frame()

	// Rapid sequence: 0 -> 3, wait 48ms (mid-flight), interrupt to 1, wait 32ms, interrupt to 2.
	if err := tt.Click("Fourth"); err != nil {
		t.Fatalf("click Fourth: %v", err)
	}
	tt.Advance(48 * time.Millisecond)
	if !latest.InFlight {
		t.Fatal("expected pill in flight at 48ms")
	}
	midPosBeforeInterrupt := latest.Rect.X

	if err := tt.Click("Second"); err != nil {
		t.Fatalf("rapid click Second: %v", err)
	}
	if active.Peek() != 1 {
		t.Fatalf("input must never lock during flight; want active=1, got %d", active.Peek())
	}
	// Takeover must start from live position rather than snapping back to tab 0.
	if absF32(latest.Rect.X-midPosBeforeInterrupt) > 40 {
		t.Fatalf("unexpected discontinuity on mid-flight interrupt: before=%.2f after=%.2f", midPosBeforeInterrupt, latest.Rect.X)
	}

	tt.Advance(32 * time.Millisecond)
	if err := tt.Click("Third"); err != nil {
		t.Fatalf("rapid click Third: %v", err)
	}
	if active.Peek() != 2 {
		t.Fatalf("want active=2, got %d", active.Peek())
	}

	settleTesterFrames(tt, 600*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("rapidly interrupted pill did not settle cleanly to 0 FPS")
	}
	thirdR, ok := tt.Find("Third")
	if !ok {
		t.Fatal("missing Third button")
	}
	firstR, _ := tt.Find("First")
	trackX := firstR.X - 3.5 // account for track padding+border when checking width & alignment directly
	_ = trackX
	if absF32(latest.Rect.W-thirdR.W) > 0.1 || latest.SqueezeRatio != 0 || latest.Alpha != 1 {
		t.Fatalf("settled pill mismatch after rapid clicks: snap=%+v btn=%+v", *latest, thirdR)
	}
}

func TestElasticPillReduceMotion150msFadeAndNoDisplacement(t *testing.T) {
	for _, mode := range []string{"os-pref", "app-pref"} {
		t.Run(mode, func(t *testing.T) {
			labels := []string{"Alpha", "Beta", "Gamma"}
			active := ui.NewSignal(0)
			latest, _ := observeElasticPill(t, "rm-seg")

			tt := ui.NewTesterWith(func() {
				c := ui.Current()
				p := resolvePalette("nebula-glass", true, c.Preferences())
				if mode == "app-pref" {
					p.ReduceMotion = true
				}
				ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(16), style.Align(style.Start)).Children(func() {
					settingsGlassSegmented(func() palette { return p }, "rm-seg", labels, active.Get, active.Set)
				})
			}, 500, 100, ui.TesterOptions{ReduceMotion: mode == "os-pref", Preferences: ui.Preferences{TextScale: 1}})
			tt.Frame()
			tt.Frame()

			alphaR, _ := tt.Find("Alpha")
			gammaR, _ := tt.Find("Gamma")
			trackX := alphaR.X - latest.Rect.X
			wantGammaX := gammaR.X - trackX

			if err := tt.Click("Gamma"); err != nil {
				t.Fatalf("click Gamma: %v", err)
			}
			// Position MUST snap immediately on frame 0 with zero displacement & zero squeeze.
			if absF32(latest.Rect.X-wantGammaX) > 0.1 || absF32(latest.Rect.W-gammaR.W) > 0.1 {
				t.Fatalf("ReduceMotion must snap position immediately: got=%+v wantX=%.2f wantW=%.2f",
					latest.Rect, wantGammaX, gammaR.W)
			}
			if latest.SqueezeRatio != 0 {
				t.Fatalf("ReduceMotion must never compress/scale pill, got squeeze=%.3f", latest.SqueezeRatio)
			}
			// Fade-in (~150ms) must run smoothly without displacement.
			tt.Advance(64 * time.Millisecond)
			if latest.Alpha <= 0.10 || latest.Alpha >= 0.98 {
				t.Fatalf("expected mid-fade alpha in (0.10, 0.98) at 64ms, got %.3f", latest.Alpha)
			}
			if absF32(latest.Rect.X-wantGammaX) > 0.1 || latest.SqueezeRatio != 0 {
				t.Fatalf("pill displaced or scaled during ReduceMotion fade: %+v", *latest)
			}

			elapsed := settleTesterFrames(tt, 300*time.Millisecond)
			if tt.FrameRequested() {
				t.Fatalf("ReduceMotion 150ms fade did not settle within 300ms (alpha=%.3f)", latest.Alpha)
			}
			if elapsed > 200*time.Millisecond {
				t.Fatalf("ReduceMotion fade took too long after 64ms: +%v", elapsed)
			}
			if latest.Alpha != 1 {
				t.Fatalf("expected settled alpha=1, got %.3f", latest.Alpha)
			}
		})
	}
}

func TestElasticPillStaticExemptionOnWindowResize(t *testing.T) {
	labels := []string{"One", "Two", "Three"}
	active := ui.NewSignal(1)
	latest, _ := observeElasticPill(t, "resize-seg")

	tt := ui.NewTester(func() {
		c := ui.Current()
		p := resolvePalette("nebula-glass", false, c.Preferences())
		track := ui.Row().Key("resize-seg-track").Style(style.Width(style.Fill), style.Padding(3), style.Gap(4), style.Radius(999), style.Background(settingsGlassTrackBg(p)), style.BorderWidth(1), style.BorderColor(p.BorderSubtle))
		var items []elasticPillItem
		track.Children(func() {
			for i, lbl := range labels {
				idx := i
				btn := ui.ButtonBase().Key(fmt.Sprintf("rs-%d", idx)).Label(lbl).
					Style(style.Grow(1), style.Height(26), style.Radius(999), style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer))
				items = append(items, elasticPillItem{Key: fmt.Sprintf("%d", idx), El: btn})
				btn.Children(func() {
					ui.Text(lbl).Style(style.FontSize(12), style.TextColor(p.Text), style.SingleLine(true))
				}).OnClick(func() { active.Set(idx) })
			}
		})
		opts := elasticPillOpts{
			Axis:            elasticPillHorizontal,
			MaxCrossSqueeze: 0.15,
			ReduceMotion:    p.ReduceMotion,
		}
		attachElasticPillReactive(track, "resize-seg", func() string { return fmt.Sprint(active.Get()) },
			items, func() elasticPillOpts { return opts }, nil, nil)
	}, 420, 80)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Frame()
	wBefore := latest.Rect.W

	// Resize window significantly: pill MUST snap immediately with 0 animation frames (static exemption).
	tt.Resize(780, 80)
	tt.Frame()
	if tt.FrameRequested() || latest.InFlight || latest.SqueezeRatio != 0 {
		t.Fatalf("window resize must not animate pill (static exemption): pending=%v snap=%+v", tt.FrameRequested(), *latest)
	}
	if latest.Rect.W <= wBefore+50 {
		t.Fatalf("expected pill width to grow on resize: before=%.1f after=%.1f", wBefore, latest.Rect.W)
	}
}

func TestElasticPillKeyboardAcceleration(t *testing.T) {
	measureDuration := func(keyboard bool) time.Duration {
		labels := []string{"Tab A", "Tab B", "Tab C"}
		active := ui.NewSignal(0)
		key := fmt.Sprintf("kbd-seg-%v", keyboard)
		latest, _ := observeElasticPill(t, key)

		tt := ui.NewTester(func() {
			c := ui.Current()
			p := resolvePalette("nebula-glass", false, c.Preferences())
			track := ui.Row().Key(key+"-track").Style(style.Padding(3), style.Gap(4), style.Radius(999))
			var items []elasticPillItem
			track.Children(func() {
				for i, lbl := range labels {
					idx := i
					btn := ui.ButtonBase().Key(fmt.Sprintf("%s-%d", key, idx)).Label(lbl).
						Style(style.Height(24), style.Padding(0, 12), style.Radius(999), style.Align(style.Center), style.Justify(style.Center))
					items = append(items, elasticPillItem{Key: fmt.Sprintf("%d", idx), El: btn})
					btn.Children(func() {
						ui.Text(lbl).Style(style.FontSize(11), style.TextColor(p.Text), style.SingleLine(true))
					}).OnClick(func() { active.Set(idx) })
				}
			})
			opts := elasticPillOpts{
				Axis:              elasticPillHorizontal,
				MaxCrossSqueeze:   0.15,
				KeyboardTriggered: keyboard,
			}
			attachElasticPillReactive(track, key, func() string { return fmt.Sprint(active.Get()) },
				items, func() elasticPillOpts { return opts }, nil, nil)
		}, 420, 80)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		tt.Frame()

		if err := tt.Click("Tab C"); err != nil {
			t.Fatalf("click Tab C: %v", err)
		}
		dur := settleTesterFrames(tt, 600*time.Millisecond)
		if tt.FrameRequested() || latest.InFlight {
			t.Fatalf("keyboard=%v pill did not settle within 600ms", keyboard)
		}
		return dur
	}

	pointerDur := measureDuration(false)
	keyboardDur := measureDuration(true)
	if keyboardDur >= pointerDur {
		t.Fatalf("expected keyboard-triggered duration (%v) strictly shorter than pointer duration (%v)", keyboardDur, pointerDur)
	}
	if pointerDur < 240*time.Millisecond || pointerDur > 360*time.Millisecond {
		t.Fatalf("expected desktop pointer pill duration in [240ms, 360ms], got %v", pointerDur)
	}
	if keyboardDur > 240*time.Millisecond {
		t.Fatalf("expected keyboard pill duration <= 240ms, got %v", keyboardDur)
	}
}

func TestElasticPillSettingsNavRailAndNarrowTabs(t *testing.T) {
	s := demoDesktop()
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.prefs.Theme = "nebula-glass"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-CN"
	s.prefs.ReduceMotion = false
	s.settings = true
	s.settingsTab = 0

	navLatest, _ := observeElasticPill(t, "settings-nav")
	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	settleTesterFrames(tt, 600*time.Millisecond)

	if !navLatest.Active {
		t.Fatalf("expected settings-nav elastic pill active in desktop layout, got %+v", *navLatest)
	}
	yBefore := navLatest.Rect.Y

	// Cross-group jump: App group (常规与外观) -> Agents group (扩展能力).
	if err := tt.Click("扩展能力"); err != nil {
		t.Fatalf("click 扩展能力: %v", err)
	}
	tt.Advance(48 * time.Millisecond)
	if !navLatest.InFlight {
		t.Fatalf("expected settings-nav vertical pill in flight at 48ms, got %+v", *navLatest)
	}
	settleTesterFrames(tt, 700*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("settings-nav pill did not settle to 0 FPS")
	}
	if navLatest.Rect.Y <= yBefore+100 {
		t.Fatalf("expected settings-nav pill to move downward across groups: before=%.1f after=%.1f", yBefore, navLatest.Rect.Y)
	}

	// Switch to narrow layout (<860px): verify narrow top tab underline glides cleanly.
	narrowLatest, _ := observeElasticPill(t, "settings-narrow-tab")
	tt.Resize(700, 760)
	tt.Frame()
	settleTesterFrames(tt, 500*time.Millisecond)
	if !narrowLatest.Active || narrowLatest.Rect.H != 2 {
		t.Fatalf("expected 2px narrow tab underline active, got %+v", *narrowLatest)
	}
	narrowXBefore := narrowLatest.Rect.X
	if err := tt.Click(s.tr("Appearance")); err != nil {
		t.Fatalf("click Appearance narrow tab: %v", err)
	}
	tt.Advance(48 * time.Millisecond)
	if !narrowLatest.InFlight {
		t.Fatalf("expected settings-narrow-tab underline in flight at 48ms, got %+v", *narrowLatest)
	}
	settleTesterFrames(tt, 600*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("settings-narrow-tab underline did not settle to 0 FPS")
	}
	if absF32(narrowLatest.Rect.X-narrowXBefore) < 20 {
		t.Fatalf("expected narrow tab underline to glide left: before=%.1f after=%.1f", narrowXBefore, narrowLatest.Rect.X)
	}
}

func TestElasticPillScrollableSubagentTabsAndEmptyState(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Theme = "nebula-glass"
	s.prefs.Appearance = "dark"
	s.prefs.Language = "en"
	s.prefs.ReduceMotion = false
	s.prefs.ShowWorkspace = false
	s.subagentPanelOpen = true

	thID := s.selected
	v := s.session(thID)

	// 1. Empty subagent list must render cleanly without panicking or animating.
	v.history = nil
	tt, c := newTesterWithContext(s.view, 1360, 840, ui.TesterOptions{Now: now})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	settleTesterFrames(tt, 500*time.Millisecond)
	if !tt.HasText(s.tr("No active subagents")) {
		t.Fatalf("expected empty subagents message, texts=%v", tt.Texts())
	}

	// 2. Seed 7 completed subagents across multiple executors to exercise BOTH filter strip & scrollable tab strip.
	runID := "ep-sub-run"
	c.Post(func() {
		s.snapshot.Runs = []domain.Run{{
			ID:         runID,
			ThreadID:   thID,
			Kind:       "agent",
			State:      domain.Completed,
			CreatedAt:  now.Add(-60 * time.Second),
			StartedAt:  now.Add(-59 * time.Second),
			FinishedAt: now.Add(-5 * time.Second),
		}}
		s.runsChanged()
		s.syncRunsSignals()
		executors := []string{"claude", "codex", "agy", "claude", "codex", "agy", "claude"}
		v.history = []domain.Entry{
			{Seq: 1, ID: "ep-in", RunID: runID, Kind: "input", Title: "User", Text: "Audit all modules"},
		}
		for i, ex := range executors {
			v.history = append(v.history, domain.Entry{
				Seq:       int64(i + 2),
				ID:        fmt.Sprintf("ep-sub-%d", i),
				RunID:     runID,
				Kind:      "tool",
				Title:     "Agent",
				Status:    "completed",
				StartedAt: now.Add(-time.Duration(55-i*5) * time.Second),
				EndedAt:   now.Add(-time.Duration(45-i*5) * time.Second),
				Text: fmt.Sprintf(`{"nickname":"Worker%d","agentPath":"/root/w%d","executorAgent":%q,"prompt":"Task %d"}`+"\nDone report %d",
					i, i, ex, i, i),
			})
		}
		v.historyRevision++
		v.syncTimelineSignals("")
		s.setSelectedSubagentID("ep-sub-0")
	})

	tabKey := "sub-tabs-" + thID
	filterKey := "sub-filter-" + thID
	var tabLatest, filterLatest elasticPillSnapshot
	prevObs := testElasticPillObserver
	testElasticPillObserver = func(key string, snap elasticPillSnapshot) {
		switch key {
		case tabKey:
			tabLatest = snap
		case filterKey:
			filterLatest = snap
		}
	}
	t.Cleanup(func() { testElasticPillObserver = prevObs })

	tt.Frame()
	settleTesterFrames(tt, 600*time.Millisecond)
	if !tabLatest.Active || !filterLatest.Active {
		t.Fatalf("expected both sub-tabs and sub-filter pills active: tab=%+v filter=%+v", tabLatest, filterLatest)
	}

	// Scroll horizontal tab bar and click a tab after scrolling.
	if r, ok := tt.Find("Worker0"); ok {
		tt.Scroll(ui.Point{X: r.X + 10, Y: r.Y + 10}, -80, 0)
		tt.Frame()
	}
	if err := tt.Click("Worker2"); err != nil {
		t.Fatalf("click Worker2: %v", err)
	}
	tt.Advance(48 * time.Millisecond)
	if !tabLatest.InFlight {
		t.Fatalf("expected sub-tabs pill in flight after clicking Worker2, got %+v", tabLatest)
	}
	settleTesterFrames(tt, 600*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("sub-tabs pill did not settle to 0 FPS")
	}

	// Keyboard shortcut cycle (⌘]) must animate cleanly and settle faster.
	var th domain.Thread
	for _, cand := range s.snapshot.Threads {
		if cand.ID == thID {
			th = cand
			break
		}
	}
	c.Post(func() { s.cycleSubagentPanelTab(th, 1) })
	tt.Frame()
	kbdDur := settleTesterFrames(tt, 600*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("keyboard-cycled sub-tabs did not settle to 0 FPS")
	}
	if kbdDur > 260*time.Millisecond {
		t.Fatalf("expected keyboard-cycled sub-tabs to settle promptly (<=260ms), got %v", kbdDur)
	}

	// Filter strip click must glide the filter pill cleanly.
	if err := tt.Click("Codex"); err != nil {
		t.Fatalf("click Codex filter chip: %v", err)
	}
	tt.Advance(48 * time.Millisecond)
	if !filterLatest.InFlight {
		t.Fatalf("expected sub-filter pill in flight after clicking Codex, got %+v", filterLatest)
	}
	settleTesterFrames(tt, 600*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("sub-filter pill did not settle to 0 FPS")
	}
}

func TestElasticPillWorkspaceGitHubAndSlashTabs(t *testing.T) {
	// 1. Workspace Markdown Preview / Source + Diff Unified / Side-by-side.
	t.Run("workspace-md-and-diff", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Runs = nil
		s.snapshot.Approvals = nil
		s.prefs.Theme = "nebula-glass"
		s.prefs.Appearance = "light"
		s.prefs.Language = "en"
		s.prefs.ReduceMotion = false
		s.prefs.ShowWorkspace = true
		s.page = wsPageFiles
		s.wsOpenTabs = []int{wsPageFiles, wsPageChanges}

		thID := s.selected
		pv := s.panel(thID)
		s.showFileInEditor(pv, workspace.File{Path: "README.md", Text: "# Hello\n\nBody text"})
		pv.setMarkdownPreview(true, "README.md")

		mdLatest, _ := observeElasticPill(t, "ws-md-mode")
		tt, c := newTesterWithContext(s.view, 1360, 840)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		settleTesterFrames(tt, 600*time.Millisecond)
		if !mdLatest.Active {
			t.Fatalf("expected ws-md-mode elastic pill active, got %+v", *mdLatest)
		}
		if err := tt.Click(s.tr("Source")); err != nil {
			t.Fatalf("click Source: %v", err)
		}
		tt.Advance(48 * time.Millisecond)
		if !mdLatest.InFlight {
			t.Fatalf("expected ws-md-mode pill in flight, got %+v", *mdLatest)
		}
		settleTesterFrames(tt, 600*time.Millisecond)
		if tt.FrameRequested() {
			t.Fatal("ws-md-mode did not settle to 0 FPS")
		}

		// Diff Unified / Side by side segmented pill.
		c.Post(func() {
			s.setPage(wsPageChanges)
			pv.diffPath = "main.go"
			pv.diff = &editor.DiffState{
				Old: editor.NewBuffer("package main\nfunc a() {}\n"),
				New: editor.NewBuffer("package main\nfunc b() {}\n"),
			}
			pv.bumpDiff()
		})
		diffLatest, _ := observeElasticPill(t, "diff-mode-"+thID)
		tt.Frame()
		settleTesterFrames(tt, 600*time.Millisecond)
		if !diffLatest.Active {
			t.Fatalf("expected diff-mode elastic pill active, got %+v", *diffLatest)
		}
		if err := tt.Click(s.tr("Split diff")); err != nil {
			t.Fatalf("click Split diff: %v", err)
		}
		tt.Advance(48 * time.Millisecond)
		if !diffLatest.InFlight {
			t.Fatalf("expected diff-mode pill in flight, got %+v", *diffLatest)
		}
		settleTesterFrames(tt, 600*time.Millisecond)
		if tt.FrameRequested() {
			t.Fatal("diff-mode did not settle to 0 FPS")
		}
	})

	// 2. GitHub PR subtabs underline + PR filter + Issue filter.
	t.Run("github-pr-and-issue", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Runs = nil
		s.snapshot.Approvals = nil
		s.prefs.Theme = "nebula-glass"
		s.prefs.Appearance = "dark"
		s.prefs.Language = "en"
		s.prefs.ReduceMotion = false
		s.prefs.ShowWorkspace = true
		s.page = wsPagePR
		s.wsOpenTabs = []int{wsPagePR, wsPageIssues}

		thID := s.selected
		pv := s.panel(thID)
		pv.gh.ensureDefaults()
		pv.gh.ghAvailable = true
		pv.gh.ghAuthed = true
		pv.gh.repoSlug = "org/repo"
		pv.gh.branch = "feat/pill"
		pv.gh.prLoaded = true
		pv.gh.issueLoaded = true
		pv.gh.prFilter = "open"
		pv.gh.issueFilter = "open"
		summary := app.GitHubPRSummary{Number: 42, Title: "Test PR", State: "OPEN"}
		pv.gh.prList = []app.GitHubPRSummary{summary}
		pv.gh.issueList = []app.GitHubIssueSummary{{Number: 7, Title: "Test Issue", State: "OPEN"}}

		prFilterLatest, _ := observeElasticPill(t, "pr-filter-"+thID)
		tt, c := newTesterWithContext(s.view, 1360, 840)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		settleTesterFrames(tt, 600*time.Millisecond)
		if !prFilterLatest.Active {
			t.Fatalf("expected pr-filter pill active, got %+v", *prFilterLatest)
		}
		if err := tt.Click(s.tr("Merged")); err != nil {
			t.Fatalf("click Merged: %v", err)
		}
		tt.Advance(48 * time.Millisecond)
		if !prFilterLatest.InFlight {
			t.Fatalf("expected pr-filter pill in flight, got %+v", *prFilterLatest)
		}
		settleTesterFrames(tt, 600*time.Millisecond)

		// PR detail sub-tabs underline.
		c.Post(func() {
			pv.gh.prSelected = 42
			pv.gh.prSubTab = 0
			pv.gh.prDetail = &app.GitHubPRDetail{
				GitHubPRSummary: summary,
				RepoSlug:        "org/repo",
				CurrentBranch:   "feat/pill",
			}
			pv.bumpGH()
		})
		subLatest, _ := observeElasticPill(t, "pr-subtabs")
		tt.Frame()
		settleTesterFrames(tt, 600*time.Millisecond)
		if !subLatest.Active || subLatest.Rect.H != 2 {
			t.Fatalf("expected 2px pr-subtabs underline active, got %+v", *subLatest)
		}
		if err := tt.Click(s.tr("Changed files")); err != nil {
			t.Fatalf("click Changed files: %v", err)
		}
		tt.Advance(48 * time.Millisecond)
		if !subLatest.InFlight {
			t.Fatalf("expected pr-subtabs underline in flight, got %+v", *subLatest)
		}
		settleTesterFrames(tt, 600*time.Millisecond)
		if tt.FrameRequested() {
			t.Fatal("pr-subtabs did not settle to 0 FPS")
		}

		// Issue filter segmented pill.
		c.Post(func() { s.setPage(wsPageIssues) })
		issueFilterLatest, _ := observeElasticPill(t, "issue-filter-"+thID)
		tt.Frame()
		settleTesterFrames(tt, 600*time.Millisecond)
		if !issueFilterLatest.Active {
			t.Fatalf("expected issue-filter pill active, got %+v", *issueFilterLatest)
		}
		if err := tt.Click(s.tr("Closed")); err != nil {
			t.Fatalf("click Closed issue filter: %v", err)
		}
		tt.Advance(48 * time.Millisecond)
		if !issueFilterLatest.InFlight {
			t.Fatalf("expected issue-filter pill in flight, got %+v", *issueFilterLatest)
		}
		settleTesterFrames(tt, 600*time.Millisecond)
	})

	// 3. Slash menu All / Skills / Commands segmented pill.
	t.Run("slash-menu-tabs", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Runs = nil
		s.snapshot.Approvals = nil
		s.prefs.Theme = "nebula-glass"
		s.prefs.Appearance = "light"
		s.prefs.Language = "en"
		s.prefs.ReduceMotion = false
		s.prefs.ShowWorkspace = false
		s.composingNew = false

		thID := s.selected
		v := s.session(thID)
		v.slashMenu.manualOpen = true
		v.slashMenu.manualTab = "all"

		slashLatest, _ := observeElasticPill(t, "sess-"+thID+"-slash-tab")
		tt := ui.NewTester(s.view, 1280, 820)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		settleTesterFrames(tt, 600*time.Millisecond)
		if !slashLatest.Active {
			t.Fatalf("expected slash-tab pill active, got %+v", *slashLatest)
		}
		if err := tt.Click(s.tr("Skills")); err != nil {
			t.Fatalf("click Skills slash tab: %v", err)
		}
		tt.Advance(48 * time.Millisecond)
		if !slashLatest.InFlight {
			t.Fatalf("expected slash-tab pill in flight, got %+v", *slashLatest)
		}
		settleTesterFrames(tt, 600*time.Millisecond)
		if tt.FrameRequested() {
			t.Fatal("slash-tab did not settle to 0 FPS")
		}
	})
}
