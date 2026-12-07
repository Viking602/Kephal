package ui

import (
	"testing"
	"time"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func observeHUDContinuity(t *testing.T, targetKey string) (*hudContinuitySnapshot, *[]hudContinuitySnapshot) {
	t.Helper()
	var latest hudContinuitySnapshot
	var history []hudContinuitySnapshot
	prev := testHUDContinuityObserver
	testHUDContinuityObserver = func(key string, snap hudContinuitySnapshot) {
		if prev != nil {
			prev(key, snap)
		}
		if key == targetKey {
			latest = snap
			history = append(history, snap)
		}
	}
	t.Cleanup(func() { testHUDContinuityObserver = prev })
	return &latest, &history
}

func newHUDContinuityTestDesktop(t *testing.T, dark bool) (*desktop, domain.Thread) {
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
	th, ok := s.current()
	if !ok {
		t.Fatalf("demoDesktop missing active thread")
	}
	return s, th
}

func setHUDTestUsage(v *sessionView, usage domain.UsageMetrics) {
	v.history = []domain.Entry{{Seq: 1, ID: "hud-usage", RunID: "hud-turn", Kind: "usage", Text: domain.MarshalUsage(usage)}}
	v.historyRevision++
	v.syncTimelineSignals("")
}

func TestHUDContinuityContextAndTelemetryPopovers(t *testing.T) {
	for _, tc := range []struct {
		name string
		dark bool
	}{
		{name: "light", dark: false},
		{name: "dark", dark: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s, th := newHUDContinuityTestDesktop(t, tc.dark)
			v := s.session(th.ID)
			usage := domain.UsageMetrics{
				InputTokens:      32000,
				OutputTokens:     14000,
				CacheReadTokens:  84000,
				CacheWriteTokens: 6000,
				TotalTokens:      136000,
				CacheKnown:       true,
				TokensPerSec:     48.5,
				DurationMs:       12000,
				ContextWindow:    200000,
				ContextTokens:    84000,
			}
			setHUDTestUsage(v, usage)

			ctxSnap, _ := observeHUDContinuity(t, "composer-ctx-pop-"+th.ID)
			statsSnap, _ := observeHUDContinuity(t, "composer-stats-pop-"+th.ID)

			tt, c := newTesterWithContext(func() {
				ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(24), style.Justify(style.SpaceBetween),
					style.Background(s.palColor(func(p palette) style.Color { return p.Canvas }))).Children(func() {
					ui.Row().Style(style.Width(style.Fill), style.Justify(style.End), style.Gap(10)).Children(func() {
						s.sessionTelemetryPill(true)
					})
					ui.Row().Style(style.Width(style.Fill), style.Justify(style.End), style.Gap(10)).Children(func() {
						s.composerContextPill(th)
					})
				})
			}, 760, 560)
			tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})

			tt.Frame()
			settleTesterFrames(tt, 600*time.Millisecond)
			if tt.FrameRequested() {
				t.Fatalf("expected resting HUD pills to settle at 0 FPS")
			}

			// Open context popover via keyboard -> verify 240ms corner open + Esc focus restore.
			for i := 0; i < 8 && !tt.Focused("Context window"); i++ {
				tt.Key(0, ui.KeyTab)
			}
			if !tt.Focused("Context window") {
				t.Fatalf("could not focus Context window pill via Tab")
			}
			tt.Key(0, ui.KeyEnter)
			tt.Frame()
			if !s.contextPopOpen {
				t.Fatalf("expected context popover open after Enter")
			}
			if ctxSnap.PopoverDur != menuPanelOpenDur {
				t.Fatalf("expected context popover open dur %v, got %v", menuPanelOpenDur, ctxSnap.PopoverDur)
			}
			// Live context percent update animates smoothly then settles at 0 FPS.
			settleTesterFrames(tt, 600*time.Millisecond)
			usage.ContextTokens = 172000
			c.Post(func() { setHUDTestUsage(v, usage) })
			tt.Frame()
			tt.Advance(64 * time.Millisecond)
			if !ctxSnap.InFlight {
				t.Fatalf("expected live context bar interpolation in flight at 64ms")
			}
			settleTesterFrames(tt, 600*time.Millisecond)
			if ctxSnap.InFlight || tt.FrameRequested() {
				t.Fatalf("expected context popover settled at 0 FPS")
			}
			// Escape closes popover and restores keyboard focus to trigger capsule.
			tt.Key(0, ui.KeyEscape)
			tt.Frame()
			if s.contextPopOpen {
				t.Fatalf("expected Escape to close context popover")
			}
			if !tt.Focused("Context window") {
				t.Fatalf("expected keyboard focus restored to Context window capsule")
			}
			settleTesterFrames(tt, 400*time.Millisecond)

			// Open Turn telemetry popover -> verify chevron rotation, KPI stagger & mid-flight toggle.
			if err := tt.Click("Turn telemetry"); err != nil {
				t.Fatalf("failed to click Turn telemetry: %v", err)
			}
			tt.Frame()
			if !s.statsPopOpen || statsSnap.PopoverDur != menuPanelOpenDur {
				t.Fatalf("expected Turn telemetry popover open with %v dur, got open=%v snap=%+v", menuPanelOpenDur, s.statsPopOpen, *statsSnap)
			}
			tt.Advance(64 * time.Millisecond)
			if !statsSnap.InFlight {
				t.Fatalf("expected Turn telemetry chevron/stagger active at 64ms")
			}
			settleTesterFrames(tt, 600*time.Millisecond)
			if statsSnap.InFlight || tt.FrameRequested() {
				t.Fatalf("expected Turn telemetry popover settled at 0 FPS")
			}
			// Rapid close settles cleanly.
			if err := tt.Click("Turn telemetry"); err != nil {
				t.Fatalf("failed to close Turn telemetry: %v", err)
			}
			tt.Frame()
			settleTesterFrames(tt, 500*time.Millisecond)
			if s.statsPopOpen || tt.FrameRequested() {
				t.Fatalf("expected Turn telemetry closed & settled at 0 FPS")
			}
		})
	}
}

func TestHUDContinuityHeaderQuotaPillAndMultiGroupCard(t *testing.T) {
	s, _ := newHUDContinuityTestDesktop(t, false)
	now := time.Now()
	s.probes = map[string]agent.Info{
		"codex": {
			Name:      "Codex",
			Available: true,
			Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Plan: "Pro"},
			Quota: &agent.QuotaInfo{
				Buckets: []agent.QuotaBucket{
					{ID: "codex:g1-5h", Group: "Primary", Label: "5h window", WindowMinutes: 300, UsedPercent: 15, ResetsAt: now.Add(2 * time.Hour).Unix()},
					{ID: "codex:g1-wk", Group: "Primary", Label: "Weekly", WindowMinutes: 7 * 24 * 60, UsedPercent: 40, ResetsAt: now.Add(72 * time.Hour).Unix()},
					{ID: "codex:g2-5h", Group: "Spark", Label: "5h window", WindowMinutes: 300, UsedPercent: 80, ResetsAt: now.Add(3 * time.Hour).Unix()},
					{ID: "codex:g2-wk", Group: "Spark", Label: "Weekly", WindowMinutes: 7 * 24 * 60, UsedPercent: 65, ResetsAt: now.Add(96 * time.Hour).Unix()},
				},
			},
		},
	}

	popSnap, _ := observeHUDContinuity(t, "header-quota-pop")
	dotsSnap, _ := observeHUDContinuity(t, "quota-group-dots-codex")
	dialSnap, _ := observeHUDContinuity(t, "neb-dial-codex-0")

	tt := ui.NewTester(func() {
		ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(20), style.Gap(16),
			style.Background(s.palColor(func(p palette) style.Color { return p.Canvas }))).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Justify(style.End)).Children(func() {
				s.headerQuotaPill()
			})
			s.settingsQuotaDashboard(nil)
		})
	}, 920, 680)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})

	// Initial render & settle entrance sweep.
	tt.Frame()
	settleTesterFrames(tt, 1200*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatalf("expected quota dashboard to settle at 0 FPS after mount sweep")
	}
	if len(dotsSnap.Values) != 2 || dotsSnap.Values[0] < 11.5 || dotsSnap.Values[1] > 4.5 {
		t.Fatalf("expected initial resting dots [12, 4], got %v", dotsSnap.Values)
	}
	if dialSnap.Value < 84 || dialSnap.Value > 86 {
		t.Fatalf("expected initial Group 0 dial remaining ~85%%, got %.2f", dialSnap.Value)
	}

	// Open header quota popover via keyboard and verify Esc returns focus.
	if !tt.Focused("Provider quota") {
		tt.Key(0, ui.KeyTab)
	}
	if tt.Focused("Provider quota") {
		tt.Key(0, ui.KeyEnter)
		tt.Frame()
		if !s.quotaPopOpen || popSnap.PopoverDur != menuPanelOpenDur {
			t.Fatalf("expected header quota popover open with %v dur, got open=%v snap=%+v", menuPanelOpenDur, s.quotaPopOpen, *popSnap)
		}
		settleTesterFrames(tt, 600*time.Millisecond)
		tt.Key(0, ui.KeyEscape)
		tt.Frame()
		if s.quotaPopOpen || !tt.Focused("Provider quota") {
			t.Fatalf("expected Esc to close header quota popover and restore focus to Provider quota")
		}
		settleTesterFrames(tt, 500*time.Millisecond)
	}

	// Click multi-group quota card -> dots smoothly interpolate 12<->4 and dial sweeps 85->20!
	if err := tt.Click("Switch quota group Codex"); err != nil {
		t.Fatalf("failed to click multi-group quota card: %v", err)
	}
	tt.Frame()
	tt.Advance(64 * time.Millisecond)
	if !dotsSnap.InFlight || dotsSnap.Values[0] >= 11.8 || dotsSnap.Values[0] <= 4.2 {
		t.Fatalf("expected smooth mid-flight dot width interpolation at 64ms, got %+v", *dotsSnap)
	}
	if !dialSnap.InFlight || dialSnap.Value >= 84 || dialSnap.Value <= 21 {
		t.Fatalf("expected smooth mid-flight arc sweep from 85->20 at 64ms, got %+v", *dialSnap)
	}

	// Mid-flight rapid click back to Group 0 takes over smoothly and settles at 0 FPS.
	if err := tt.Click("Switch quota group Codex"); err != nil {
		t.Fatalf("failed mid-flight click back on quota card: %v", err)
	}
	tt.Frame()
	settleTesterFrames(tt, 900*time.Millisecond)
	if dotsSnap.InFlight || dialSnap.InFlight || tt.FrameRequested() {
		t.Fatalf("expected multi-group card settled at 0 FPS after rapid toggle, dots=%+v dial=%+v pending=%v", *dotsSnap, *dialSnap, tt.FrameRequested())
	}
	if dialSnap.Value < 84 || dotsSnap.Values[0] < 11.5 {
		t.Fatalf("expected Group 0 fully restored (dial=%.1f dots=%v)", dialSnap.Value, dotsSnap.Values)
	}
}

func TestHUDContinuityAgentStackedBarMetricSwitch(t *testing.T) {
	s, _ := newHUDContinuityTestDesktop(t, true)
	s.usageStatsLoaded = true
	s.usageAgentMetric = 0 // Tokens
	s.usageStats = domain.UsageStats{
		Projects:    2,
		Threads:     10,
		TotalTokens: 1000000,
		ByRuntime: []domain.RuntimeUsageStat{
			{Runtime: "codex", Threads: 8, Turns: 30, TotalTokens: 200000}, // 20% tokens -> 80% threads
			{Runtime: "claude", Threads: 1, Turns: 5, TotalTokens: 700000}, // 70% tokens -> 10% threads
			{Runtime: "agy", Threads: 1, Turns: 5, TotalTokens: 100000},    // 10% tokens -> 10% threads
		},
	}

	barSnap, _ := observeHUDContinuity(t, "usage-agent-stacked-bar")

	tt, c := newTesterWithContext(func() {
		ui.ScrollView().Style(style.Width(style.Fill), style.Height(style.Fill),
			style.Background(s.palColor(func(p palette) style.Color { return p.Canvas }))).Children(func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(20)).Children(func() {
				s.settingsUsageTelemetryDeck(nil)
			})
		})
	}, 920, 960)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})

	tt.Frame()
	settleTesterFrames(tt, 800*time.Millisecond)
	if len(barSnap.Values) != 3 || barSnap.Values[0] < 19 || barSnap.Values[0] > 21 || barSnap.Values[1] < 69 {
		t.Fatalf("expected initial Tokens split [20, 70, 10], got %v", barSnap.Values)
	}

	// Toggle Tokens (0) -> Conversation/Threads (1): stacked bar smoothly interpolates 20->80 and 70->10!
	c.Post(func() {
		s.usageAgentMetric = 1
		s.bumpUsage()
	})
	tt.Frame()
	tt.Advance(64 * time.Millisecond)
	if !barSnap.InFlight {
		t.Fatalf("expected stacked bar in flight at 64ms after metric switch")
	}
	if barSnap.Values[0] <= 21 || barSnap.Values[0] >= 79 || barSnap.Values[1] >= 69 || barSnap.Values[1] <= 11 {
		t.Fatalf("expected intermediate stacked bar values between [20,70] and [80,10], got %v", barSnap.Values)
	}

	// Settle cleanly to [80, 10, 10] at 0 FPS.
	settleTesterFrames(tt, 600*time.Millisecond)
	if barSnap.InFlight || tt.FrameRequested() {
		t.Fatalf("expected stacked bar settled at 0 FPS, snap=%+v pending=%v", *barSnap, tt.FrameRequested())
	}
	if barSnap.Values[0] < 79 || barSnap.Values[0] > 81 || barSnap.Values[1] < 9 || barSnap.Values[1] > 11 {
		t.Fatalf("expected final Threads split [80, 10, 10], got %v", barSnap.Values)
	}

	// Zero/empty runtime stats stay safe and settled.
	c.Post(func() {
		s.usageStats.ByRuntime = nil
		s.usageStats.Threads = 0
		s.usageStats.TotalTokens = 0
		s.bumpUsage()
	})
	tt.Frame()
	settleTesterFrames(tt, 400*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatalf("expected empty usage deck settled at 0 FPS")
	}
}

func TestHUDContinuityReduceMotionOSAndAppPref(t *testing.T) {
	for _, tc := range []struct {
		name    string
		osRM    bool
		appPref bool
	}{
		{name: "os-reduce-motion", osRM: true, appPref: false},
		{name: "app-pref-reduce-motion", osRM: false, appPref: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s, th := newHUDContinuityTestDesktop(t, false)
			s.prefs.ReduceMotion = tc.appPref
			now := time.Now()
			s.probes = map[string]agent.Info{
				"codex": {
					Name:      "Codex",
					Available: true,
					Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Plan: "Pro"},
					Quota: &agent.QuotaInfo{
						Buckets: []agent.QuotaBucket{
							{ID: "codex:g1", Group: "A", Label: "5h", WindowMinutes: 300, UsedPercent: 20, ResetsAt: now.Add(time.Hour).Unix()},
							{ID: "codex:g2", Group: "B", Label: "5h", WindowMinutes: 300, UsedPercent: 75, ResetsAt: now.Add(2 * time.Hour).Unix()},
						},
					},
				},
			}
			s.usageStatsLoaded = true
			s.usageAgentMetric = 0
			s.usageStats = domain.UsageStats{
				Threads:     10,
				TotalTokens: 1000,
				ByRuntime: []domain.RuntimeUsageStat{
					{Runtime: "codex", Threads: 9, TotalTokens: 100},
					{Runtime: "claude", Threads: 1, TotalTokens: 900},
				},
			}
			setHUDTestUsage(s.session(th.ID), domain.UsageMetrics{
				ContextWindow: 200000,
				ContextTokens: 100000,
			})
			s.contextPopOpen = true

			ctxSnap, _ := observeHUDContinuity(t, "composer-ctx-pop-"+th.ID)
			dotsSnap, _ := observeHUDContinuity(t, "quota-group-dots-codex")
			dialSnap, _ := observeHUDContinuity(t, "neb-dial-codex-0")
			barSnap, _ := observeHUDContinuity(t, "usage-agent-stacked-bar")

			tt, c := newTesterWithContext(func() {
				ui.ScrollView().Style(style.Width(style.Fill), style.Height(style.Fill),
					style.Background(s.palColor(func(p palette) style.Color { return p.Canvas }))).Children(func() {
					ui.Column().Style(style.Width(style.Fill), style.Padding(20), style.Gap(12)).Children(func() {
						s.composerContextPill(th)
						s.settingsQuotaDashboard(nil)
						s.settingsUsageTelemetryDeck(nil)
					})
				})
			}, 920, 960, ui.TesterOptions{ReduceMotion: tc.osRM, Preferences: ui.Preferences{TextScale: 1}})

			tt.Frame()
			if !ctxSnap.ReduceMotion || ctxSnap.PopoverDur != reduceMotionFadeDur {
				t.Fatalf("expected 150ms ReduceMotion fade on context popover, got %+v", *ctxSnap)
			}

			// Switching group & stacked bar metric snaps immediately with zero displacement.
			c.Post(func() {
				s.quotaCardGroupIdx = map[string]int{"codex": 1}
				s.usageAgentMetric = 1
				s.bumpUsage()
			})
			tt.Frame()
			if dotsSnap.InFlight || !dotsSnap.ReduceMotion || dotsSnap.Values[1] < 11.9 {
				t.Fatalf("expected dots snapped immediately under ReduceMotion, got %+v", *dotsSnap)
			}
			if dialSnap.InFlight || !dialSnap.ReduceMotion || dialSnap.Value < 24 || dialSnap.Value > 26 {
				t.Fatalf("expected dial snapped immediately to 25%% under ReduceMotion, got %+v", *dialSnap)
			}
			if barSnap.InFlight || !barSnap.ReduceMotion || barSnap.Values[0] < 89 || barSnap.Values[1] > 11 {
				t.Fatalf("expected stacked bar snapped immediately to [90, 10] under ReduceMotion, got %+v", *barSnap)
			}
			settleTesterFrames(tt, 300*time.Millisecond)
			if tt.FrameRequested() {
				t.Fatalf("expected ReduceMotion HUD surfaces settled cleanly at 0 FPS")
			}
		})
	}
}
