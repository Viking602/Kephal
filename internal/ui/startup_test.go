package ui

import (
	"bytes"
	"slices"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"kephal/internal/domain"
)

func coldStartDesktop() (*desktop, domain.Snapshot) {
	s := demoDesktop()
	s.prefs.ShowWorkspace, s.prefs.ShowChecks = false, false
	s.prefs.Thread = ""
	snap := s.snapshot
	snap.Runs, snap.Approvals = nil, nil
	s.snapshot = domain.Snapshot{}
	s.sessions = make(map[string]*sessionView)
	s.selected, s.project = "", ""
	s.target.Store("")
	s.starting, s.connected = true, false
	s.startup = &startupTransition{}
	return s, snap
}

func TestColdStartRevealsReadyWorkbenchOnce(t *testing.T) {
	s, snap := coldStartDesktop()
	s.prefs.Appearance = "light"
	tt, c := newTesterWithContext(s.view, 1120, 760)
	tt.Frame()
	loading := s.tr("Loading…")
	settings := s.tr("Settings")
	if !tt.HasText(loading) || tt.HasText(settings) {
		t.Fatal("the first frame should show the startup view")
	}
	first := slices.Clone(tt.Image().Pix)
	tt.Advance(90 * time.Millisecond)
	if bytes.Equal(first, tt.Image().Pix) {
		t.Fatal("the startup mark should animate into place")
	}
	tt.Advance(startupMarkDuration)
	saveShotIfRequested(t, "startup-loading", tt.Image())

	c.Post(func() {
		s.setConnected(true)
		s.useSnapshot("", snap)
	})
	tt.Frame()
	if !s.starting || s.selected == "" || !tt.HasText(loading) || tt.HasText(settings) {
		t.Fatal("the startup view should stay up until the selected conversation is ready")
	}

	c.Post(func() { s.useSnapshot(s.selected, snap) })
	tt.Frame()
	if s.starting || s.startup == nil || s.startup.fadingAt.IsZero() || !tt.HasText(settings) {
		t.Fatal("the ready workbench should mount immediately under the startup fade")
	}
	tt.Advance(100 * time.Millisecond)
	saveShotIfRequested(t, "startup-transition", tt.Image())
	if err := tt.Click(settings); err != nil {
		t.Fatal(err)
	}
	if !s.settings || s.startup == nil {
		t.Fatal("the workbench should accept clicks while the startup view fades")
	}
	c.Post(func() { s.setSettingsOpen(false) })
	tt.Frame()
	tt.Advance(startupFadeDuration)
	if s.startup != nil || tt.HasText(loading) || !tt.HasText(settings) {
		t.Fatal("the startup layer should be removed after the transition")
	}
	saveShotIfRequested(t, "startup-ready", tt.Image())

	tt.SetWindowHidden(true)
	tt.SetWindowHidden(false)
	c.Post(func() { s.useSnapshot(s.selected, snap) })
	tt.Frame()
	if s.startup != nil || tt.HasText(loading) {
		t.Fatal("startup animation must not replay after restoring the window or refreshing data")
	}
}

func TestColdStartWithReducedMotion(t *testing.T) {
	s, _ := coldStartDesktop()
	tt, c := newTesterWithContext(s.view, 920, 660)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	first := slices.Clone(tt.Image().Pix)
	tt.Advance(startupMarkDuration)
	if !bytes.Equal(first, tt.Image().Pix) {
		t.Fatal("the startup mark should stay still with reduced motion")
	}

	// A connection failure ends startup and reveals the offline workbench.
	c.Post(func() { s.setStarting(false) })
	tt.Frame()
	tt.Advance(startupReducedFadeDuration / 2)
	if s.startup == nil {
		t.Fatal("reduced motion should retain the short fade")
	}
	tt.Advance(startupReducedFadeDuration)
	if s.startup != nil || tt.HasText(s.tr("Loading…")) || !tt.HasText(s.tr("Backend disconnected · Reconnecting…")) {
		t.Fatal("the short fade should hand off to the offline workbench")
	}
}

func TestColdStartWithEmptySnapshot(t *testing.T) {
	s, _ := coldStartDesktop()
	s.connected = true
	s.useSnapshot("", domain.Snapshot{})
	tt := ui.NewTester(s.view, 1120, 760)
	tt.Frame()
	if s.starting || s.startup == nil || s.startup.fadingAt.IsZero() {
		t.Fatal("an empty first snapshot should start the transition on the first frame")
	}
	tt.Advance(startupFadeDuration + time.Millisecond)
	if s.startup != nil || !tt.HasText(s.tr("Add project")) {
		t.Fatal("first launch should finish on the workbench with the add-project action")
	}
}
