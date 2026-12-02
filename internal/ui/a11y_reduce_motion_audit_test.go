package ui

import (
	"testing"
	"time"

	"kephal/internal/domain"

	"github.com/egoist/mygo/ui"
)

func observeModalA11y(t *testing.T) *map[string]modalA11ySnapshot {
	t.Helper()
	latest := make(map[string]modalA11ySnapshot)
	prev := testModalA11yObserver
	testModalA11yObserver = func(key string, snap modalA11ySnapshot) {
		if prev != nil {
			prev(key, snap)
		}
		latest[key] = snap
	}
	t.Cleanup(func() { testModalA11yObserver = prev })
	return &latest
}

func newA11yAuditDesktop(dark bool) *desktop {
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
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	s.prefs.SidebarHidden = false
	s.settings = false
	s.settingsTab = 0
	s.needsConfirm = false
	s.handoff.open = false
	s.reviewOpen = false
	s.workbench.mode = workbenchSessions
	return s
}

func TestA11yModalReduceMotionPureFadeOSAndAppPref(t *testing.T) {
	cases := []struct {
		name  string
		osRM  bool
		appRM bool
		dark  bool
	}{
		{name: "os-rm-light", osRM: true, appRM: false, dark: false},
		{name: "os-rm-dark", osRM: true, appRM: false, dark: true},
		{name: "app-rm-light", osRM: false, appRM: true, dark: false},
		{name: "app-rm-dark", osRM: false, appRM: true, dark: true},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			s := newA11yAuditDesktop(tc.dark)
			s.prefs.ReduceMotion = tc.appRM
			snaps := observeModalA11y(t)

			tt := ui.NewTester(s.view, 1200, 760)
			tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
			tt.SetPreferences(ui.Preferences{ReduceMotion: tc.osRM, TextScale: 1})
			tt.Frame()

			// 1. Settings modal under ReduceMotion: 150ms pure opacity fade, ZERO Y/Position displacement.
			s.openSettings(0, "")
			tt.Frame()
			for _, key := range []string{"settings-dim", "settings-workspace"} {
				snap, ok := (*snaps)[key]
				if !ok {
					t.Fatalf("missing modal a11y snapshot for %q", key)
				}
				if !snap.ReduceMotion || snap.Duration != reduceMotionFadeDur || snap.HasDisplacement {
					t.Fatalf("%s under ReduceMotion must be 150ms pure fade (no displacement), got %+v", key, snap)
				}
			}
			s.settings = false
			tt.Frame()

			// 2. Confirm modal under ReduceMotion: 150ms pure opacity fade, ZERO displacement.
			s.needsConfirm = true
			s.confirmTitle = "Delete item"
			s.confirmLabel = "Confirm removal"
			tt.Frame()
			for _, key := range []string{"confirm-modal-scrim", "confirm-modal-card"} {
				snap, ok := (*snaps)[key]
				if !ok {
					t.Fatalf("missing modal a11y snapshot for %q", key)
				}
				if !snap.ReduceMotion || snap.Duration != reduceMotionFadeDur || snap.HasDisplacement {
					t.Fatalf("%s under ReduceMotion must be 150ms pure fade (no displacement), got %+v", key, snap)
				}
			}
			s.needsConfirm = false
			tt.Frame()

			// 3. Liquid modal dialogs (handoffDialog & reviewDialog) under ReduceMotion: 150ms pure opacity fade.
			s.handoff.open = true
			s.handoff.source = s.selected
			tt.Frame()
			for _, key := range []string{"handoff-modal-backdrop", "handoff-modal-panel"} {
				snap, ok := (*snaps)[key]
				if !ok {
					t.Fatalf("missing modal a11y snapshot for %q", key)
				}
				if !snap.ReduceMotion || snap.Duration != reduceMotionFadeDur || snap.HasDisplacement {
					t.Fatalf("%s under ReduceMotion must be 150ms pure fade (no displacement), got %+v", key, snap)
				}
			}
			s.handoff.open = false
			tt.Frame()

			s.reviewOpen = true
			s.review = domain.Review{
				SnapshotID: "snap-1234567890ab",
				Verdict:    domain.Verdict{Decision: "accepted"},
			}
			tt.Frame()
			for _, key := range []string{"review-modal-backdrop", "review-modal-panel"} {
				snap, ok := (*snaps)[key]
				if !ok {
					t.Fatalf("missing modal a11y snapshot for %q", key)
				}
				if !snap.ReduceMotion || snap.Duration != reduceMotionFadeDur || snap.HasDisplacement {
					t.Fatalf("%s under ReduceMotion must be 150ms pure fade (no displacement), got %+v", key, snap)
				}
			}
			s.reviewOpen = false
			tt.Frame()
			settleTesterFrames(tt, 350*time.Millisecond)
			if tt.FramePending() {
				t.Fatalf("expected settled 0 FPS after dismissing ReduceMotion modals")
			}
		})
	}

	// Verify normal motion (ReduceMotion off) retains animated displacement on Settings modal.
	t.Run("normal-motion-retains-displacement", func(t *testing.T) {
		s := newA11yAuditDesktop(false)
		snaps := observeModalA11y(t)
		tt := ui.NewTester(s.view, 1200, 760)
		tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		s.openSettings(0, "")
		tt.Frame()
		snap := (*snaps)["settings-workspace"]
		if snap.ReduceMotion || !snap.HasDisplacement || snap.Duration <= 0 {
			t.Fatalf("normal Settings modal should keep animated displacement, got %+v", snap)
		}
	})
}

func TestA11yModalFocusInAndFocusRestoreRoundTrip(t *testing.T) {
	t.Run("settings-desktop-keyboard-roundtrip", func(t *testing.T) {
		s := newA11yAuditDesktop(false)
		tt := ui.NewTester(s.view, 1200, 760)
		tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		settleTesterFrames(tt, 400*time.Millisecond)

		// Tab to the sidebar footer Settings button, activate via Enter.
		for i := 0; i < 60 && !tt.Focused("Settings"); i++ {
			tt.Key(0, ui.KeyTab)
		}
		if !tt.Focused("Settings") {
			t.Fatalf("could not Tab to Settings button")
		}
		tt.Key(0, ui.KeyEnter)
		tt.Frame()
		if !s.settings {
			t.Fatalf("Enter on Settings button did not open Settings modal")
		}
		if !tt.Focused("General & Appearance") {
			t.Fatalf("expected Settings modal to move initial focus to active nav item 'General & Appearance'")
		}

		// Close via Escape -> restores focus back to Settings trigger button.
		tt.Key(0, ui.KeyEscape)
		tt.Frame()
		if s.settings {
			t.Fatalf("Escape did not close Settings modal")
		}
		settleTesterFrames(tt, 350*time.Millisecond)
		if !tt.Focused("Settings") {
			t.Fatalf("expected closing Settings modal to restore focus to 'Settings' trigger button")
		}
	})

	t.Run("settings-narrow-keyboard-roundtrip", func(t *testing.T) {
		s := newA11yAuditDesktop(true)
		s.narrowPage = 1
		tt := ui.NewTester(s.view, 620, 680)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		settleTesterFrames(tt, 400*time.Millisecond)

		for i := 0; i < 40 && !tt.Focused("Settings"); i++ {
			tt.Key(0, ui.KeyTab)
		}
		if !tt.Focused("Settings") {
			t.Fatalf("could not Tab to narrow header Settings button")
		}
		tt.Key(0, ui.KeyEnter)
		tt.Frame()
		if !s.settings || (!tt.Focused("Back to workbench") && !tt.Focused("Appearance")) {
			t.Fatalf("expected narrow Settings modal open with focus on first control inside modal (open=%v)", s.settings)
		}
		tt.Key(0, ui.KeyEscape)
		tt.Frame()
		settleTesterFrames(tt, 350*time.Millisecond)
		if s.settings || !tt.Focused("Settings") {
			t.Fatalf("expected narrow Settings close to restore focus to 'Settings' trigger (open=%v)", s.settings)
		}
	})

	t.Run("confirm-and-liquid-dialogs-safe-initial-focus", func(t *testing.T) {
		s := newA11yAuditDesktop(false)
		tt := ui.NewTester(s.view, 1200, 760)
		tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()

		// Confirm modal focuses safe Cancel button by default, Esc dismisses cleanly.
		s.needsConfirm = true
		s.confirmTitle = "Delete project"
		s.confirmLabel = "Remove workspace reference?"
		tt.Frame()
		if !tt.Focused("Cancel") {
			t.Fatalf("expected confirm modal initial focus on safe 'Cancel' button")
		}
		tt.Key(0, ui.KeyEscape)
		tt.Frame()
		if s.needsConfirm {
			t.Fatalf("Escape did not dismiss confirm modal")
		}

		// Liquid modal dialog (reviewDialog) moves initial focus to Close button, Esc dismisses.
		s.reviewOpen = true
		s.review = domain.Review{
			SnapshotID: "snap-abcdef012345",
			Verdict:    domain.Verdict{Decision: "accepted"},
		}
		tt.Frame()
		if !tt.Focused("Close") {
			t.Fatalf("expected reviewDialog initial focus on 'Close' control")
		}
		tt.Key(0, ui.KeyEscape)
		tt.Frame()
		if s.reviewOpen {
			t.Fatalf("Escape did not dismiss reviewDialog")
		}
	})
}

func TestA11yAppPrefReduceMotionHonoredAcrossWidgets(t *testing.T) {
	s := newA11yAuditDesktop(true)
	s.prefs.ReduceMotion = true // app preference ON while OS preference stays OFF!
	checked := false
	tt := ui.NewTester(func(c *ui.Context) {
		p := resolvePalette("nebula-glass", true, c.Preferences())
		p.ReduceMotion = s.reduceMotion(c)
		ui.Column(c.Key("a11y-widget-root")).Fill().Padding(16).Gap(12).Background(p.Canvas).Children(func() {
			nebulaToggleSwitch(c, p, "audit-toggle", "Audit toggle", checked, false, func(v bool) {
				checked = v
			})
			lobeBtn(c, p, "audit-btn", "Audit Action", btnOpts{})
			orbitalStatusNode(c, "audit-orb", 16, true, false, p)
			settingsGlassButton(c, p, "audit-glass", "Refresh", nil, false, false, false, func() {})
		})
	}, 480, 320)
	// OS ReduceMotion explicitly FALSE: verifies p.ReduceMotion / s.prefs.ReduceMotion alone suppresses motion.
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	if tt.FramePending() {
		t.Fatalf("expected 0 FPS on active orbitalStatusNode & widgets when app ReduceMotion=true (OS=false)")
	}

	// Toggle nebulaToggleSwitch under app ReduceMotion=true: jumps directly to new state at 0 FPS (no spring frames).
	if err := tt.Click("Audit toggle"); err != nil {
		t.Fatalf("click Audit toggle: %v", err)
	}
	tt.Frame()
	if !checked {
		t.Fatalf("expected Audit toggle checked=true")
	}
	settleTesterFrames(tt, 250*time.Millisecond)
	if tt.FramePending() {
		t.Fatalf("expected nebulaToggleSwitch settled at 0 FPS under app ReduceMotion=true")
	}
}
