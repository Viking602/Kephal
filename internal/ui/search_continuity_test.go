package ui

import (
	"testing"
	"time"

	"kephal/internal/browser"
	"kephal/internal/domain"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func observeSearchFilter(t *testing.T, targetKey string) *searchFilterSnapshot {
	t.Helper()
	var latest searchFilterSnapshot
	prev := testSearchFilterObserver
	testSearchFilterObserver = func(key string, snap searchFilterSnapshot) {
		if prev != nil {
			prev(key, snap)
		}
		if key == targetKey {
			latest = snap
		}
	}
	t.Cleanup(func() { testSearchFilterObserver = prev })
	return &latest
}

func observeSearchHighlight(t *testing.T, targetKey string) (*menuHighlightSnapshot, *[]menuHighlightSnapshot) {
	t.Helper()
	var latest menuHighlightSnapshot
	var history []menuHighlightSnapshot
	prev := testMenuHighlightObserver
	testMenuHighlightObserver = func(key string, snap menuHighlightSnapshot) {
		if prev != nil {
			prev(key, snap)
		}
		if key == targetKey {
			latest = snap
			history = append(history, snap)
		}
	}
	t.Cleanup(func() { testMenuHighlightObserver = prev })
	return &latest, &history
}

func newSearchTestDesktop(t *testing.T, preset string, dark bool) *desktop {
	t.Helper()
	s := demoDesktop()
	s.ctx = nil
	s.connected = true
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.prefs.Language = "en"
	s.prefs.Theme = preset
	if dark {
		s.prefs.Appearance = "dark"
	} else {
		s.prefs.Appearance = "light"
	}
	s.prefs.ReduceMotion = false
	return s
}

func TestSearchContinuityCommandPaletteFilterGlideAndFocus(t *testing.T) {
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
			s := newSearchTestDesktop(t, tc.preset, tc.dark)
			s.paletteOpen = true
			s.paletteFocus = true
			s.paletteQuery = ""
			s.paletteIndex = 0
			openedByKbd := true

			snap := observeSearchFilter(t, "cmd-palette")
			hlLatest, hlHist := observeSearchHighlight(t, "cmd-palette-hl")

			tt, c := newTesterWithContext(func() {
				ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill),
					style.Background(s.palColor(func(p palette) style.Color { return p.Canvas }))).Children(func() {
					s.commandPaletteWithTrigger(openedByKbd)
				})
			}, 900, 640)
			tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})

			tt.Frame()
			if !tt.Focused("Command palette") {
				t.Fatalf("expected Command palette input focused on open")
			}
			if !snap.RowPosition || snap.RowDuration != searchRowSlideDur || snap.RowExitDuration != searchRowExitDur {
				t.Fatalf("expected Position slide (%v) + fast exit (%v), got %+v", searchRowSlideDur, searchRowExitDur, *snap)
			}
			if snap.ModalOpenDur != searchModalKeyOpenDur {
				t.Fatalf("expected keyboard-triggered modal open dur %v, got %v", searchModalKeyOpenDur, snap.ModalOpenDur)
			}
			initialCount := snap.ResultCount
			if initialCount < 4 {
				t.Fatalf("expected multiple command palette entries, got %d", initialCount)
			}
			settleTesterFrames(tt, 500*time.Millisecond)
			if tt.FrameRequested() {
				t.Fatalf("expected palette to settle cleanly at 0 FPS")
			}

			// Arrow down glides the single shared highlight capsule smoothly.
			startY := hlLatest.Rect.Y
			*hlHist = nil
			tt.Key(0, ui.KeyDown)
			tt.Frame()
			tt.Advance(32 * time.Millisecond)
			sawMidFlight := false
			for _, h := range *hlHist {
				if h.InFlight {
					sawMidFlight = true
					break
				}
			}
			if !sawMidFlight {
				t.Fatalf("expected sliding highlight to glide smoothly on KeyDown")
			}
			settleTesterFrames(tt, 400*time.Millisecond)
			if hlLatest.Rect.Y <= startY+5 || tt.FrameRequested() {
				t.Fatalf("expected highlight settled on next row (startY=%.1f endY=%.1f pending=%v)", startY, hlLatest.Rect.Y, tt.FrameRequested())
			}

			// Narrow query -> matches slide up, non-matching fade out; then zero matches -> empty state.
			c.Post(func() { s.setPaletteQuery("settings") })
			tt.Frame()
			if snap.ResultCount == 0 || snap.ResultCount >= initialCount {
				t.Fatalf("expected narrowed matches for 'settings', got %d (initial %d)", snap.ResultCount, initialCount)
			}
			tt.Advance(48 * time.Millisecond) // rapid mid-flight query change
			c.Post(func() { s.setPaletteQuery("zzz_no_such_command_xyz") })
			tt.Frame()
			if snap.ResultCount != 0 || !tt.HasText("No matching sessions.") {
				t.Fatalf("expected empty search state, got count=%d", snap.ResultCount)
			}
			settleTesterFrames(tt, 500*time.Millisecond)
			if tt.FrameRequested() {
				t.Fatalf("expected empty state settled at 0 FPS")
			}

			// Clear query -> full results slide back cleanly.
			c.Post(func() { s.setPaletteQuery("") })
			tt.Frame()
			if snap.ResultCount != initialCount {
				t.Fatalf("expected restored result count %d, got %d", initialCount, snap.ResultCount)
			}
			settleTesterFrames(tt, 500*time.Millisecond)
			if tt.FrameRequested() {
				t.Fatalf("expected restored palette settled at 0 FPS")
			}

			// Escape closes cleanly.
			tt.Key(0, ui.KeyEscape)
			tt.Frame()
			if s.paletteOpen {
				t.Fatalf("expected Escape to close command palette")
			}
			settleTesterFrames(tt, 400*time.Millisecond)
		})
	}

	// Verify pointer trigger uses standard 220ms open dur & keyboard trigger restores focus on Esc.
	t.Run("keyboard-trigger-focus-restore", func(t *testing.T) {
		s := newSearchTestDesktop(t, "nebula-glass", false)
		snap := observeSearchFilter(t, "cmd-palette")

		tt := ui.NewTester(func() {
			rx := s.rxInit()
			ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(20),
				style.Background(s.palColor(func(p palette) style.Color { return p.Canvas }))).Children(func() {
				trigger := ui.ButtonBase().Key("test-rail-search").Label("Command palette trigger").
					Style(style.Width(140), style.Height(32), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
					ui.Text("Search").Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
				})
				focus := syncModalTriggerFocus(trigger, rx.paletteOpen.Get, func() bool {
					return rx.settings.Peek() || rx.pickerOpen.Peek()
				})
				trigger.OnClick(func() {
					focus.Arm(trigger.FocusVisible())
					s.syncOpenPalette(false)
				})
				s.commandPaletteWithTrigger(false)
			})
		}, 900, 640)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()

		// Keyboard Tab + Enter opens palette -> input focused; pointer dur is 220ms.
		tt.Key(0, ui.KeyTab)
		if !tt.Focused("Command palette trigger") {
			t.Fatalf("could not focus trigger via Tab")
		}
		tt.Key(0, ui.KeyEnter)
		tt.Frame()
		if !s.paletteOpen || !tt.Focused("Command palette") {
			t.Fatalf("expected palette opened and search input focused")
		}
		if snap.ModalOpenDur != searchModalOpenDur {
			t.Fatalf("expected standard 220ms modal dur, got %v", snap.ModalOpenDur)
		}
		settleTesterFrames(tt, 400*time.Millisecond)

		// Escape closes palette -> focus returns cleanly to trigger button!
		tt.Key(0, ui.KeyEscape)
		tt.Frame()
		if s.paletteOpen {
			t.Fatalf("expected palette closed on Escape")
		}
		if !tt.Focused("Command palette trigger") {
			t.Fatalf("expected focus restored to Command palette trigger after Escape")
		}
	})
}

func TestSearchContinuitySidebarInlineSearchRevealAndClear(t *testing.T) {
	s := newSearchTestDesktop(t, "nebula-glass", false)
	tt, c := newTesterWithContext(func() {
		ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill),
			style.Background(s.palColor(func(p palette) style.Color { return p.Canvas }))).Children(func() {
			ui.Column().Style(style.Width(260), style.Height(style.Fill)).Children(func() {
				s.atelierExpandedSidebar(func() bool { return true })
			})
		})
	}, 420, 720)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	settleTesterFrames(tt, 500*time.Millisecond)
	if tt.HasText("Search sessions…") {
		t.Fatalf("expected inline search hidden initially when query is empty")
	}

	// Activate inline search -> smooth disclosure animation into active state.
	c.Post(func() { s.setSearch("demo") })
	tt.Frame()
	if !tt.FrameRequested() {
		t.Fatalf("expected animated disclosure frame pending when opening inline search")
	}
	settleTesterFrames(tt, 500*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatalf("expected inline search disclosure to settle at 0 FPS")
	}

	// Click clear-search -> smoothly collapses back to rest at 0 FPS.
	if err := tt.Click("Clear search"); err != nil {
		t.Fatalf("failed to click Clear search: %v", err)
	}
	tt.Frame()
	if s.search != "" {
		t.Fatalf("expected search cleared")
	}
	settleTesterFrames(tt, 500*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatalf("expected collapsed inline search to settle at 0 FPS")
	}
}

func TestSearchContinuityProjectPickerSourcesAndLocalDirs(t *testing.T) {
	s := newSearchTestDesktop(t, "nebula-glass", true)
	s.picker.open = true
	s.picker.mode = pickerModeSources
	s.picker.needFocus = true
	s.picker.sourceQuery = ""
	s.picker.sourceIndex = 0

	srcSnap := observeSearchFilter(t, "picker-sources")
	srcHL, srcHLHist := observeSearchHighlight(t, "picker-sources-hl")
	dirSnap := observeSearchFilter(t, "picker-local")
	dirHL, dirHLHist := observeSearchHighlight(t, "picker-dir-hl")

	tt, c := newTesterWithContext(s.projectPickerModal, 900, 680)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})

	tt.Frame()
	if srcSnap.ResultCount != 4 || !srcSnap.RowPosition || srcSnap.RowExitDuration != searchRowExitDur {
		t.Fatalf("expected 4 sources with Position+fast-exit transition, got %+v", *srcSnap)
	}
	settleTesterFrames(tt, 500*time.Millisecond)

	// Glide highlight across sources via KeyDown.
	startY := srcHL.Rect.Y
	*srcHLHist = nil
	tt.Key(0, ui.KeyDown)
	tt.Frame()
	tt.Advance(32 * time.Millisecond)
	settleTesterFrames(tt, 400*time.Millisecond)
	if srcHL.Rect.Y <= startY+10 {
		t.Fatalf("expected sources highlight to slide down (start=%.1f end=%.1f)", startY, srcHL.Rect.Y)
	}

	// Filter sources -> narrow & empty & restore.
	c.Post(func() {
		s.picker.sourceQuery = "github"
		s.notifyPickerChanged()
	})
	tt.Frame()
	if srcSnap.ResultCount != 1 {
		t.Fatalf("expected 1 matching source for 'github', got %d", srcSnap.ResultCount)
	}
	c.Post(func() {
		s.picker.sourceQuery = "no-such-source"
		s.notifyPickerChanged()
	})
	tt.Frame()
	if srcSnap.ResultCount != 0 || !tt.HasText("No matching sources") {
		t.Fatalf("expected empty sources message")
	}
	settleTesterFrames(tt, 400*time.Millisecond)

	// Switch to Local folder mode with synthetic visibleDirs and test filtering + highlight glide.
	c.Post(func() {
		s.picker.mode = pickerModeLocal
		s.picker.pathInput = "/tmp/"
		s.picker.dirIndex = 0
		s.picker.visibleDirs = []dirRowItem{
			{name: "..", fullPath: "/", isUp: true},
			{name: "alpha", fullPath: "/tmp/alpha", hint: "Git"},
			{name: "beta-project", fullPath: "/tmp/beta-project", hint: "Git"},
			{name: "gamma-very-long-workspace-folder-name", fullPath: "/tmp/gamma-very-long-workspace-folder-name"},
		}
		s.notifyPickerChanged()
	})
	tt.Frame()
	settleTesterFrames(tt, 500*time.Millisecond)
	if dirSnap.ResultCount != 4 || !dirSnap.RowPosition {
		t.Fatalf("expected 4 local dirs with Position transition, got %+v", *dirSnap)
	}
	dirStartY := dirHL.Rect.Y
	*dirHLHist = nil
	c.Post(func() {
		s.picker.dirIndex = 2
		s.notifyPickerChanged()
	})
	tt.Frame()
	tt.Advance(32 * time.Millisecond)
	settleTesterFrames(tt, 400*time.Millisecond)
	if dirHL.Rect.Y <= dirStartY+20 || tt.FrameRequested() {
		t.Fatalf("expected dir highlight settled on index 2 (start=%.1f end=%.1f pending=%v)", dirStartY, dirHL.Rect.Y, tt.FrameRequested())
	}

	// Filter down to 1 matching dir -> slide up & settle cleanly at 0 FPS.
	c.Post(func() {
		s.picker.visibleDirs = []dirRowItem{
			{name: "gamma-very-long-workspace-folder-name", fullPath: "/tmp/gamma-very-long-workspace-folder-name"},
		}
		s.picker.dirIndex = 0
		s.notifyPickerChanged()
	})
	tt.Frame()
	settleTesterFrames(tt, 500*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatalf("expected filtered local dir list settled at 0 FPS")
	}
}

func TestSearchContinuityBrowserLibraryBookmarksHistoryDownloadsTabs(t *testing.T) {
	s := newSearchTestDesktop(t, "nebula-glass", false)
	th, _ := s.current()
	bv := &browserView{}
	bv.library.page = "bookmarks"
	bv.library.bookmarks = []browser.Bookmark{
		{Title: "Go Docs", URL: "https://pkg.go.dev"},
		{Title: "Very Long Documentation Title Covering Continuity Animations in Desktop UI", URL: "https://example.com/long-continuity-guide"},
		{Title: "GitHub", URL: "https://github.com"},
	}
	bv.library.downloads = []browser.DownloadFile{
		{TabID: 1, ID: "d1", Name: "report.pdf", SourceURL: "https://example.com/report.pdf", Path: "/tmp/report.pdf", State: browser.DownloadCompleted, Bytes: 2048},
		{TabID: 1, ID: "d2", Name: "archive.zip", SourceURL: "https://example.com/archive.zip", Path: "/tmp/archive.zip", State: browser.DownloadCompleted, Bytes: 4096},
	}

	snap := observeSearchFilter(t, "browser-library")

	tt, c := newTesterWithContext(func() {
		ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill),
			style.Background(s.palColor(func(p palette) style.Color { return p.Canvas }))).Children(func() {
			s.browserLibrary(s.palPeek(), th, bv, false)
		})
	}, 780, 560)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})

	tt.Frame()
	if snap.ResultCount != 3 || !snap.RowPosition || snap.RowDuration != searchRowSlideDur || snap.RowExitDuration != searchRowExitDur {
		t.Fatalf("expected 3 bookmarks with search row transition, got %+v", *snap)
	}
	settleTesterFrames(tt, 500*time.Millisecond)

	// Narrow query -> 1 match slides up, 2 fade out.
	c.Post(func() { bv.setLibraryQuery("github") })
	tt.Frame()
	if snap.ResultCount != 1 {
		t.Fatalf("expected 1 bookmark matching 'github', got %d", snap.ResultCount)
	}
	settleTesterFrames(tt, 500*time.Millisecond)

	// No match -> empty state with Clear search button recovers cleanly.
	c.Post(func() { bv.setLibraryQuery("not-found-keyword") })
	tt.Frame()
	if snap.ResultCount != 0 || !tt.HasText("No matching results") {
		t.Fatalf("expected No matching results empty state")
	}
	settleTesterFrames(tt, 400*time.Millisecond)
	if err := tt.Click("Clear search"); err != nil {
		t.Fatalf("failed to click Clear search: %v", err)
	}
	tt.Frame()
	if snap.ResultCount != 3 {
		t.Fatalf("expected 3 bookmarks after Clear search, got %d", snap.ResultCount)
	}
	settleTesterFrames(tt, 500*time.Millisecond)

	// Downloads page search filtering also transitions cleanly to 0 FPS.
	c.Post(func() {
		bv.setLibraryPage("downloads")
		s.bumpBrowserView(th.ID, bv)
	})
	tt.Frame()
	if snap.ResultCount != 2 {
		t.Fatalf("expected 2 downloads, got %d", snap.ResultCount)
	}
	c.Post(func() { bv.setLibraryQuery("archive") })
	tt.Frame()
	if snap.ResultCount != 1 {
		t.Fatalf("expected 1 filtered download, got %d", snap.ResultCount)
	}
	settleTesterFrames(tt, 500*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatalf("expected browser library settled at 0 FPS")
	}
}

func TestSearchContinuityReduceMotionOSAndAppPref(t *testing.T) {
	for _, tc := range []struct {
		name    string
		osRM    bool
		appPref bool
	}{
		{name: "os-reduce-motion", osRM: true, appPref: false},
		{name: "app-pref-reduce-motion", osRM: false, appPref: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := newSearchTestDesktop(t, "nebula-glass", false)
			s.prefs.ReduceMotion = tc.appPref
			s.paletteOpen = true
			s.paletteFocus = true
			s.paletteQuery = ""
			s.snapshot.Threads = append(s.snapshot.Threads, domain.Thread{ID: "t-rm", Title: "Alpha thread"})

			snap := observeSearchFilter(t, "cmd-palette")
			hlLatest := observeMenuHighlight(t, "cmd-palette-hl")

			tt := ui.NewTesterWith(func() {
				s.rxInit().bindViewContext(ui.Current())
				ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill),
					style.Background(s.palColor(func(p palette) style.Color { return p.Canvas }))).Children(func() {
					s.commandPaletteWithTrigger(true)
				})
			}, 900, 640, ui.TesterOptions{ReduceMotion: tc.osRM, Preferences: ui.Preferences{TextScale: 1}})

			tt.Frame()
			if !snap.ReduceMotion {
				t.Fatalf("expected ReduceMotion detected")
			}
			if snap.RowPosition || snap.RowHasDisplacement {
				t.Fatalf("expected zero displacement and scale under ReduceMotion, got %+v", *snap)
			}
			if snap.RowDuration != reduceMotionFadeDur || snap.RowExitDuration != reduceMotionFadeDur {
				t.Fatalf("expected 150ms pure fade under ReduceMotion, got dur=%v exit=%v", snap.RowDuration, snap.RowExitDuration)
			}
			if snap.ModalOpenDur != reduceMotionFadeDur {
				t.Fatalf("expected 150ms modal fade under ReduceMotion, got %v", snap.ModalOpenDur)
			}

			// Highlight snaps position immediately under ReduceMotion and fades over 150ms.
			settleTesterFrames(tt, 400*time.Millisecond)
			prevY := hlLatest.Rect.Y
			tt.Key(0, ui.KeyDown)
			tt.Frame()
			if hlLatest.Rect.Y <= prevY+5 {
				t.Fatalf("expected highlight Y snapped immediately to next row under ReduceMotion (prev=%.1f cur=%.1f)", prevY, hlLatest.Rect.Y)
			}
			settleTesterFrames(tt, 300*time.Millisecond)
			if tt.FrameRequested() {
				t.Fatalf("expected ReduceMotion palette settled at 0 FPS")
			}
		})
	}
}
