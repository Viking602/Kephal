package ui

import (
	"fmt"
	"image"
	"image/png"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
)

func observeDrawerReveal(t *testing.T, targetKey string) (*drawerRevealSnapshot, *[]drawerRevealSnapshot) {
	t.Helper()
	var latest drawerRevealSnapshot
	var history []drawerRevealSnapshot
	prev := testDrawerRevealObserver
	testDrawerRevealObserver = func(key string, snap drawerRevealSnapshot) {
		if prev != nil {
			prev(key, snap)
		}
		if key == targetKey {
			latest = snap
			history = append(history, snap)
		}
	}
	t.Cleanup(func() { testDrawerRevealObserver = prev })
	return &latest, &history
}

func observeDrawerElasticPill(t *testing.T, targetKey string) *[]elasticPillSnapshot {
	t.Helper()
	var history []elasticPillSnapshot
	prev := testElasticPillObserver
	testElasticPillObserver = func(key string, snap elasticPillSnapshot) {
		if prev != nil {
			prev(key, snap)
		}
		if key == targetKey {
			history = append(history, snap)
		}
	}
	t.Cleanup(func() { testElasticPillObserver = prev })
	return &history
}

func newDrawerContinuityDesktop(theme string, dark bool) *desktop {
	s := demoDesktop()
	s.ctx = nil
	s.connected = true
	s.writes = nil
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.prefs.Language = "en"
	s.prefs.Theme = theme
	if dark {
		s.prefs.Appearance = "dark"
	} else {
		s.prefs.Appearance = "light"
	}
	s.prefs.ReduceMotion = false
	s.prefs.ShowChecks = false
	s.prefs.BottomTab = 0
	s.prefs.ShowWorkspace = false
	s.prefs.SidebarHidden = false
	s.narrowSidebarDrawerOpen = false
	s.subagentPanelOpen = false
	s.wsExpanded = false
	s.workbench.mode = workbenchSessions
	return s
}

func TestDrawerContinuityBottomTerminalNebulaAndClassic(t *testing.T) {
	for _, tc := range []struct {
		name      string
		theme     string
		dark      bool
		classic   bool
		drawerKey string
	}{
		{name: "nebula-light", theme: "nebula-glass", dark: false, classic: false, drawerKey: "atelier-checks-drawer"},
		{name: "nebula-dark", theme: "nebula-glass", dark: true, classic: false, drawerKey: "atelier-checks-drawer"},
		{name: "classic-light", theme: "classic", dark: false, classic: true, drawerKey: "classic-checks-drawer"},
		{name: "classic-dark", theme: "classic", dark: true, classic: true, drawerKey: "classic-checks-drawer"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := newDrawerContinuityDesktop(tc.theme, tc.dark)
			th, ok := s.current()
			if !ok {
				t.Fatalf("missing active thread")
			}

			latest, history := observeDrawerReveal(t, tc.drawerKey)
			pillHist := observeDrawerElasticPill(t, "gitlog-scope-"+th.ID)

			viewFn := s.view
			if tc.classic {
				viewFn = func(c *ui.Context) {
					p := resolvePalette(tc.theme, tc.dark, c.Preferences())
					s.mainArea(c, p, th, true, true, false)
				}
			}
			tt := ui.NewTester(viewFn, 1200, 760)
			if !tc.classic {
				tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
			}
			tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})

			tt.Frame()
			settleTesterFrames(tt, 400*time.Millisecond)
			if latest.Mounted || tt.FramePending() {
				t.Fatalf("expected closed bottom drawer settled at 0 FPS, got %+v pending=%v", *latest, tt.FramePending())
			}

			// 1. Click header toggle -> GPU-composited opaque slide up (zero height reflow).
			*history = nil
			if err := tt.Click("Toggle Git log"); err != nil {
				t.Fatalf("click Toggle Git log: %v", err)
			}
			tt.Frame()
			if !s.prefs.ShowChecks || !latest.InFlight || !latest.Mounted || latest.SettledOpen {
				t.Fatalf("expected bottom drawer sliding open, got open=%v snap=%+v", s.prefs.ShowChecks, *latest)
			}
			if latest.Duration != drawerOpenDur || latest.KeyboardRun {
				t.Fatalf("expected pointer open dur=%v (kbd=false), got dur=%v kbd=%v", drawerOpenDur, latest.Duration, latest.KeyboardRun)
			}

			for i := 0; i < 18; i++ {
				tt.Advance(16 * time.Millisecond)
			}
			settleTesterFrames(tt, 400*time.Millisecond)
			var sawSlideFrame bool
			for idx, f := range *history {
				if f.InFlight {
					sawSlideFrame = true
					if f.Opacity != 1 {
						t.Fatalf("frame %d: normal slide drawer must stay fully opaque (Opacity=1), got %.2f", idx, f.Opacity)
					}
					if f.TranslateX != 0 || f.TranslateY < -0.05 {
						t.Fatalf("frame %d: expected vertical-only slide (tx=0, ty>=0), got (%.2f, %.2f)", idx, f.TranslateX, f.TranslateY)
					}
				}
			}
			if !sawSlideFrame {
				t.Fatalf("expected active in-flight slide frames while opening bottom drawer")
			}
			if !latest.SettledOpen || latest.InFlight || latest.TranslateY != 0 || latest.Opacity != 1 || tt.FramePending() {
				t.Fatalf("expected bottom drawer handed off to settled split at 0 FPS, got %+v pending=%v", *latest, tt.FramePending())
			}

			// 2. Switch All branches <-> Current branch scope: shared elastic pill runs & settles at 0 FPS.
			*pillHist = nil
			if err := tt.Click("Current branch"); err != nil {
				t.Fatalf("click Current branch scope: %v", err)
			}
			tt.Frame()
			for i := 0; i < 20; i++ {
				tt.Advance(16 * time.Millisecond)
			}
			settleTesterFrames(tt, 400*time.Millisecond)
			var sawActivePill bool
			for _, ps := range *pillHist {
				if ps.Active {
					sawActivePill = true
				}
			}
			if s.panel(th.ID).gitLog.branchFilter != "HEAD" || !sawActivePill {
				t.Fatalf("expected git log scope switched to HEAD with active elastic pill (filter=%q frames=%d active=%v)",
					s.panel(th.ID).gitLog.branchFilter, len(*pillHist), sawActivePill)
			}
			if err := tt.Click("All branches"); err != nil {
				t.Fatalf("click All branches scope: %v", err)
			}
			tt.Frame()
			settleTesterFrames(tt, 400*time.Millisecond)
			if s.panel(th.ID).gitLog.branchFilter != "" || tt.FramePending() {
				t.Fatalf("expected All branches scope settled at 0 FPS (filter=%q pending=%v)", s.panel(th.ID).gitLog.branchFilter, tt.FramePending())
			}

			// 3. Mid-flight interruption: start closing, reverse back open at 32ms from live progress.
			if err := tt.Click("Toggle Git log"); err != nil {
				t.Fatalf("click close git log drawer: %v", err)
			}
			tt.Frame()
			tt.Advance(32 * time.Millisecond)
			if !latest.InFlight || latest.Open || latest.Progress <= 0.1 || latest.Progress >= 0.95 {
				t.Fatalf("expected mid-flight closing progress in (0.1, 0.95), got %+v", *latest)
			}
			midProg := latest.Progress
			if err := tt.Click("Toggle Git log"); err != nil {
				t.Fatalf("click mid-flight reopen git log drawer: %v", err)
			}
			tt.Frame()
			if !latest.Open || !latest.InFlight || latest.Progress <= 0.05 || latest.Duration >= drawerOpenDur {
				t.Fatalf("expected seamless mid-flight reversal from %.2f without reset to 0 (dur < %v), got %+v",
					midProg, drawerOpenDur, *latest)
			}
			settleTesterFrames(tt, 400*time.Millisecond)
			if !latest.SettledOpen || tt.FramePending() {
				t.Fatalf("expected reopened drawer settled cleanly at 0 FPS, got %+v", *latest)
			}

			// 4. Static exemption: window resize mid-flight snaps cleanly without continuing slide.
			if err := tt.Click("Toggle Git log"); err != nil {
				t.Fatalf("click close before resize: %v", err)
			}
			tt.Frame()
			tt.Advance(48 * time.Millisecond)
			if !latest.InFlight {
				t.Fatalf("expected drawer closing in flight before resize")
			}
			*history = nil
			tt.SetSize(1060, 700)
			tt.Frame()
			var sawExempt bool
			for _, f := range *history {
				if f.StaticExempt {
					sawExempt = true
				}
			}
			if !sawExempt || latest.InFlight || latest.Mounted {
				t.Fatalf("expected static exemption snap on window resize, sawExempt=%v latest=%+v", sawExempt, *latest)
			}
		})
	}
}

func TestDrawerContinuityNarrowOverlayWorkspaceAndSidebar(t *testing.T) {
	s := newDrawerContinuityDesktop("nebula-glass", true)
	sbLatest, sbHist := observeDrawerReveal(t, "atelier-sb-overlay-drawer")
	wsLatest, wsHist := observeDrawerReveal(t, "atelier-ws-overlay-drawer")

	// Narrow desktop width (760px < atelierExpandedMinWindow): sidebar is 48px rail, workspace overlays.
	tt := ui.NewTester(s.view, 760, 680)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})

	tt.Frame()
	settleTesterFrames(tt, 400*time.Millisecond)
	if sbLatest.Mounted || wsLatest.Mounted || tt.FramePending() {
		t.Fatalf("expected narrow overlays closed at 0 FPS")
	}

	// 1. Open narrow sidebar overlay drawer -> opaque horizontal slide from left (-drawerW -> 0).
	*sbHist = nil
	if err := tt.Click("Show sidebar"); err != nil {
		t.Fatalf("click Show sidebar in rail: %v", err)
	}
	tt.Frame()
	if !s.narrowSidebarDrawerOpen || !sbLatest.InFlight || sbLatest.TranslateX >= 0 {
		t.Fatalf("expected sidebar overlay sliding in from left (tx<0), got open=%v snap=%+v", s.narrowSidebarDrawerOpen, *sbLatest)
	}
	for i := 0; i < 18; i++ {
		tt.Advance(16 * time.Millisecond)
	}
	for idx, f := range *sbHist {
		if f.InFlight && (f.Opacity != 1 || f.TranslateY != 0) {
			t.Fatalf("sidebar overlay frame %d must be opaque horizontal slide, got %+v", idx, f)
		}
	}
	if !sbLatest.SettledOpen || sbLatest.TranslateX != 0 || tt.FramePending() {
		t.Fatalf("expected sidebar overlay settled at 0 FPS, got %+v pending=%v", *sbLatest, tt.FramePending())
	}

	// Dismiss narrow sidebar drawer via Escape -> smooth slide-out & unmount.
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if s.narrowSidebarDrawerOpen || !sbLatest.InFlight || !sbLatest.Mounted {
		t.Fatalf("expected sidebar overlay sliding out on Escape, got open=%v snap=%+v", s.narrowSidebarDrawerOpen, *sbLatest)
	}
	settleTesterFrames(tt, 400*time.Millisecond)
	if sbLatest.Mounted || tt.FramePending() {
		t.Fatalf("expected sidebar overlay unmounted at 0 FPS, got %+v", *sbLatest)
	}

	// 2. Open narrow workspace overlay sheet -> opaque horizontal slide from right (+drawerW -> 0).
	*wsHist = nil
	if err := tt.Click("Toggle workspace panel"); err != nil {
		t.Fatalf("click Toggle workspace panel: %v", err)
	}
	tt.Frame()
	if !s.prefs.ShowWorkspace || !wsLatest.InFlight || wsLatest.TranslateX <= 0 {
		t.Fatalf("expected workspace overlay sliding in from right (tx>0), got open=%v snap=%+v", s.prefs.ShowWorkspace, *wsLatest)
	}
	for i := 0; i < 18; i++ {
		tt.Advance(16 * time.Millisecond)
	}
	for idx, f := range *wsHist {
		if f.InFlight && (f.Opacity != 1 || f.TranslateY != 0) {
			t.Fatalf("workspace overlay frame %d must be opaque horizontal slide, got %+v", idx, f)
		}
	}
	if !wsLatest.SettledOpen || wsLatest.TranslateX != 0 || tt.FramePending() {
		t.Fatalf("expected workspace overlay settled at 0 FPS, got %+v pending=%v", *wsLatest, tt.FramePending())
	}

	// 3. Responsive breakpoint static exemption: widening 760px -> 1280px switches overlay -> docked with ZERO overlay slide.
	*wsHist = nil
	tt.SetSize(1280, 760)
	tt.Frame()
	var sawBreakpointExempt bool
	for _, f := range *wsHist {
		if f.InFlight {
			t.Fatalf("responsive breakpoint resize must not play overlay slide animation: %+v", f)
		}
		if f.StaticExempt {
			sawBreakpointExempt = true
		}
	}
	if !sawBreakpointExempt {
		t.Fatalf("expected static exemption recorded on narrow->wide breakpoint resize")
	}
}

func TestDrawerContinuityKeyboardShorterDurationAndFocusRoundTrip(t *testing.T) {
	s := newDrawerContinuityDesktop("nebula-glass", false)
	latest, _ := observeDrawerReveal(t, "atelier-checks-drawer")

	tt := ui.NewTester(s.view, 1200, 760)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	settleTesterFrames(tt, 400*time.Millisecond)

	// 1. Trigger via Cmd+J shortcut -> shorter keyboard duration (175ms < 220ms) + focus moves inside drawer.
	tt.Key(ui.Cmd, ui.KeyJ)
	tt.Frame()
	if !s.prefs.ShowChecks || !latest.InFlight || !latest.KeyboardRun || latest.Duration != drawerKeyOpenDur {
		t.Fatalf("expected keyboard Cmd+J shorter duration=%v (kbd=true), got open=%v snap=%+v",
			drawerKeyOpenDur, s.prefs.ShowChecks, *latest)
	}
	if drawerKeyOpenDur >= drawerOpenDur {
		t.Fatalf("keyboard drawer duration (%v) must be shorter than pointer duration (%v)", drawerKeyOpenDur, drawerOpenDur)
	}
	settleTesterFrames(tt, 400*time.Millisecond)
	if !tt.Focused("All branches") {
		t.Fatalf("expected focus moved to active scope ('All branches') inside Cmd+J opened Git log drawer")
	}

	// 2. Close via keyboard Enter on Hide button -> restores focus cleanly to Toggle Git log trigger.
	closeLbl := "Hide"
	for i := 0; i < 16 && !tt.Focused(closeLbl); i++ {
		tt.Key(0, ui.KeyTab)
	}
	if !tt.Focused(closeLbl) {
		t.Fatalf("could not Tab to %q button inside bottom drawer", closeLbl)
	}
	tt.Key(0, ui.KeyEnter)
	tt.Frame()
	if s.prefs.ShowChecks {
		t.Fatalf("expected Enter on %q to close bottom drawer", closeLbl)
	}
	settleTesterFrames(tt, 400*time.Millisecond)
	if !tt.Focused("Toggle Git log") {
		t.Fatalf("expected keyboard close to restore focus to 'Toggle Git log' trigger")
	}
}

func TestDrawerContinuityReduceMotionOSAndAppPref(t *testing.T) {
	for _, tc := range []struct {
		name    string
		osRM    bool
		appPref bool
	}{
		{name: "os_reduce_motion", osRM: true, appPref: false},
		{name: "app_pref_reduce_motion", osRM: false, appPref: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := newDrawerContinuityDesktop("nebula-glass", false)
			s.prefs.ReduceMotion = tc.appPref

			chkLatest, chkHist := observeDrawerReveal(t, "atelier-checks-drawer")
			sbLatest, sbHist := observeDrawerReveal(t, "atelier-sb-overlay-drawer")

			// Use narrow desktop width (760px) so both bottom drawer and narrow sidebar overlay are testable together.
			tt := ui.NewTester(s.view, 760, 680)
			tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
			tt.SetPreferences(ui.Preferences{ReduceMotion: tc.osRM, TextScale: 1})
			tt.Frame()
			settleTesterFrames(tt, 300*time.Millisecond)

			// 1. Bottom terminal drawer under ReduceMotion: 150ms pure opacity fade, ZERO displacement.
			*chkHist = nil
			tt.Key(ui.Cmd, ui.KeyJ)
			tt.Frame()
			for i := 0; i < 12; i++ {
				tt.Advance(16 * time.Millisecond)
			}
			settleTesterFrames(tt, 400*time.Millisecond)
			var sawChkFade bool
			for idx, f := range *chkHist {
				if f.TranslateX != 0 || f.TranslateY != 0 {
					t.Fatalf("ReduceMotion bottom drawer frame %d had displacement: %+v", idx, f)
				}
				if f.InFlight {
					sawChkFade = true
					if !f.ReduceMotion || f.Duration != reduceMotionFadeDur {
						t.Fatalf("expected 150ms ReduceMotion fade for bottom drawer, got %+v", f)
					}
				}
			}
			if !sawChkFade || !chkLatest.SettledOpen || chkLatest.Opacity != 1 || tt.FramePending() {
				t.Fatalf("expected 150ms fade and 0 FPS settle for bottom drawer, sawFade=%v latest=%+v pending=%v",
					sawChkFade, *chkLatest, tt.FramePending())
			}

			// 2. Narrow sidebar overlay drawer under ReduceMotion: 150ms pure opacity fade, ZERO displacement.
			*sbHist = nil
			tt.Key(ui.Cmd, ui.KeyB)
			tt.Frame()
			for i := 0; i < 12; i++ {
				tt.Advance(16 * time.Millisecond)
			}
			settleTesterFrames(tt, 400*time.Millisecond)
			var sawSBFade bool
			for idx, f := range *sbHist {
				if f.TranslateX != 0 || f.TranslateY != 0 {
					t.Fatalf("ReduceMotion sidebar overlay frame %d had displacement: %+v", idx, f)
				}
				if f.InFlight {
					sawSBFade = true
					if !f.ReduceMotion || f.Duration != reduceMotionFadeDur {
						t.Fatalf("expected 150ms ReduceMotion fade for sidebar overlay, got %+v", f)
					}
				}
			}
			if !sawSBFade || !sbLatest.SettledOpen || sbLatest.Opacity != 1 || tt.FramePending() {
				t.Fatalf("expected 150ms fade and 0 FPS settle for sidebar overlay, sawFade=%v latest=%+v pending=%v",
					sawSBFade, *sbLatest, tt.FramePending())
			}
		})
	}
}

func TestBottomDrawerLockstepComposerLiftContinuity(t *testing.T) {
	s := newDrawerContinuityDesktop("spring-missive", false)
	s.prefs.Wallpaper = wallpaperPresetRef("alpine-dusk")
	s.prefs.TerminalSplit = 62
	th, ok := s.current()
	if !ok {
		t.Fatal("missing active thread")
	}
	seedDemoGitLog(s.panel(th.ID), th)
	latest, _ := observeDrawerReveal(t, "atelier-checks-drawer")

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetTitleBar(ui.TitleBar{Height: 60, Left: 78})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	settleTesterFrames(tt, 400*time.Millisecond)

	filmstripDir := os.Getenv("KEPHAL_DRAWER_FILMSTRIP_DIR")
	saveFrame := func(name string, img *image.RGBA) {
		if filmstripDir == "" || img == nil {
			return
		}
		if err := os.MkdirAll(filmstripDir, 0o755); err != nil {
			t.Fatalf("mkdir filmstrip: %v", err)
		}
		f, err := os.Create(filepath.Join(filmstripDir, name))
		if err != nil {
			t.Fatalf("create %s: %v", name, err)
		}
		defer f.Close()
		if err := png.Encode(f, img); err != nil {
			t.Fatalf("encode %s: %v", name, err)
		}
	}

	composerY := func() float32 {
		t.Helper()
		acc, ok := tt.AccessByRole(ui.RoleButton, "Send")
		if !ok {
			t.Fatalf("missing composer Send button")
		}
		return acc.Bounds.Y
	}
	assertNoJumpPillStrobe := func(phase string) {
		t.Helper()
		if _, foundJump := tt.AccessByRole(ui.RoleButton, "Scroll to bottom"); foundJump {
			t.Fatalf("%s: Scroll to bottom pill strobed visible while bottom-pinned timeline lifted", phase)
		}
	}

	closedY := composerY()
	saveFrame("00-closed.png", tt.Image())

	// 1. Open bottom Git Log drawer: Composer must lift smoothly mid-flight with ZERO flicker/strobe!
	if err := tt.Click("Toggle Git log"); err != nil {
		t.Fatalf("click Toggle Git log: %v", err)
	}
	tt.Frame()
	assertNoJumpPillStrobe("open-frame0")
	var midYs []float32
	var lastInFlightImg *image.RGBA
	var firstToolbarW float32
	for i := 1; i <= 14; i++ {
		tt.Advance(16 * time.Millisecond)
		assertNoJumpPillStrobe(fmt.Sprintf("open-step-%d", i))
		if latest.InFlight {
			midYs = append(midYs, composerY())
			img := tt.Image()
			lastInFlightImg = img
			if i == 2 || i == 5 || i == 9 || i == 13 {
				saveFrame(fmt.Sprintf("open-%02d-%dms.png", i, i*16), img)
			}
			if scopeBtn, okScope := tt.AccessByRole(ui.RoleButton, "All branches"); okScope && scopeBtn.Bounds.W > 1 {
				if firstToolbarW == 0 {
					firstToolbarW = scopeBtn.Bounds.W
				} else if absF32(scopeBtn.Bounds.W-firstToolbarW) > 1.5 {
					t.Fatalf("Git Log toolbar scope width jumped mid-flight: first=%.1f step%d=%.1f", firstToolbarW, i, scopeBtn.Bounds.W)
				}
			}
		}
	}
	if len(midYs) < 4 {
		t.Fatalf("expected multiple in-flight lift samples, got %d", len(midYs))
	}
	// Verify smooth monotonic upward lift during opening flight.
	if !(midYs[len(midYs)-1] < midYs[0]-40) {
		t.Fatalf("expected Composer to smoothly lift upward during open flight, samples=%v", midYs)
	}
	for i := 1; i < len(midYs); i++ {
		if midYs[i] > midYs[i-1]+0.5 {
			t.Fatalf("Composer jumped downward mid-open lift at sample %d: %v", i, midYs)
		}
	}

	// Settle into docked state and verify:
	// (a) 0-pixel handoff seam (< 4px from last 16ms ease-out tick to exact settled Y),
	// (b) ZERO brightness/material flash inside the Git Log drawer across the in-flight -> settled handoff.
	settleTesterFrames(tt, 400*time.Millisecond)
	openY := composerY()
	settledImg := tt.Image()
	saveFrame("open-settled.png", settledImg)
	if !latest.SettledOpen || tt.FramePending() {
		t.Fatalf("expected bottom drawer settled open at 0 FPS, latest=%+v pending=%v", *latest, tt.FramePending())
	}
	if !(openY < closedY-150) {
		t.Fatalf("expected Composer significantly lifted when open: closedY=%.1f openY=%.1f", closedY, openY)
	}
	if seam := absF32(midYs[len(midYs)-1] - openY); seam > 4 {
		t.Fatalf("Composer jumped across dock handoff: lastInFlightY=%.1f settledOpenY=%.1f (seam=%.1f)", midYs[len(midYs)-1], openY, seam)
	}
	if lastInFlightImg != nil {
		// Compare the Git Log interior (below its top toolbar) between last in-flight frame and settled frame.
		// Previously swapping from a 90%-opaque overlay sheet to transparent docked glass jumped RGB by 20-50+.
		diff := avgRegionRGBDiff(lastInFlightImg, settledImg, 420, 650, 1180, 790, 4)
		if diff > 4.0 {
			t.Fatalf("Git Log drawer flashed/changed material across in-flight->settled handoff: avgRGBDiff=%.2f", diff)
		}
	}

	// 2. Interactive vertical resize handle (atelier-bottom-splitter): drag up -> higher Git Log, double-click -> 70% reset.
	splitter, okSplit := tt.AccessByRole(ui.RoleSplitter, "Resize Git log")
	if !okSplit {
		t.Fatalf("missing docked bottom resize handle ('Resize Git log')")
	}
	prevSplit := s.prefs.TerminalSplit
	sx := splitter.Bounds.X + splitter.Bounds.W/2
	sy := splitter.Bounds.Y + splitter.Bounds.H/2
	tt.Press(sx, sy)
	tt.Move(sx, sy-64)
	tt.Release(sx, sy-64)
	tt.Frame()
	if !(s.prefs.TerminalSplit < prevSplit-4) {
		t.Fatalf("expected dragging Resize Git log upward to decrease TerminalSplit: before=%.1f after=%.1f", prevSplit, s.prefs.TerminalSplit)
	}
	resizedY := composerY()
	if !(resizedY < openY-40) {
		t.Fatalf("expected Composer to lift further after dragging splitter up: openY=%.1f resizedY=%.1f", openY, resizedY)
	}
	// Restore original split before verifying close flight from openY.
	s.prefs.TerminalSplit = 62
	tt.Frame()
	settleTesterFrames(tt, 100*time.Millisecond)
	openY = composerY()

	// 3. Close bottom Git Log drawer: frame 0 must hold Composer at openY (no instant drop!), then glide smoothly down.
	if err := tt.Click("Toggle Git log"); err != nil {
		t.Fatalf("click close Toggle Git log: %v", err)
	}
	tt.Frame()
	closeStartY := composerY()
	if drop := absF32(closeStartY - openY); drop > 4 {
		t.Fatalf("Composer teleported downward on close frame 0: openY=%.1f closeStartY=%.1f", openY, closeStartY)
	}
	var closeYs []float32
	for i := 1; i <= 12; i++ {
		tt.Advance(16 * time.Millisecond)
		assertNoJumpPillStrobe(fmt.Sprintf("close-step-%d", i))
		if latest.InFlight {
			closeYs = append(closeYs, composerY())
			if i == 3 || i == 7 {
				saveFrame(fmt.Sprintf("close-%02d-%dms.png", i, i*16), tt.Image())
			}
		}
	}
	if len(closeYs) < 3 || !(closeYs[len(closeYs)-1] > closeYs[0]+40) {
		t.Fatalf("expected Composer to smoothly glide downward during close flight, samples=%v", closeYs)
	}
	settleTesterFrames(tt, 400*time.Millisecond)
	finalY := composerY()
	if absF32(finalY-closedY) > 1.5 || tt.FramePending() {
		t.Fatalf("expected Composer returned cleanly to closedY=%.1f at 0 FPS, got %.1f pending=%v", closedY, finalY, tt.FramePending())
	}
}
