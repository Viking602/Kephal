package ui

import (
	"math"
	"testing"
	"time"

	"kephal/internal/browser"

	"github.com/egoist/mygo/ui"
)

func TestBrowserTabTitleChangeTransitionsWidthCloseAndPlusInLockstep(t *testing.T) {
	s := demoDesktop()
	s.prefs.ShowWorkspace = true
	s.prefs.ShowChecks = false
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.page = wsPageBrowser
	s.wsOpenTabs = []int{wsPageBrowser}
	pv := s.panel(s.selected)
	v := &pv.browser
	v.loaded, v.lastThreadID, v.activeTabID = true, s.selected, 10
	v.engine.Status = browser.EngineReady
	v.tabs = []browser.TabRecord{{
		Snapshot: browser.TabSnapshot{
			TabID: 10,
			URL:   "https://doodles.google/",
			Title: "Google Doodles - Google",
		},
	}}

	tt, post := newTesterWithPost(s.view, 1440, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	settleFrames(t, tt, 600*time.Millisecond)

	measure := func(tabTitle string) (tabW, closeX, addX float32) {
		t.Helper()
		tab, ok := tt.AccessByRole(ui.RoleTab, tabTitle)
		if !ok {
			t.Fatalf("tab %q missing", tabTitle)
		}
		closeBtn, ok := tt.AccessByRole(ui.RoleButton, s.tr("Close tab"))
		if !ok {
			t.Fatal("close tab button missing")
		}
		addBtn, ok := tt.AccessByRole(ui.RoleButton, s.tr("Open panel"))
		if !ok {
			t.Fatal("open panel (+) button missing")
		}
		return tab.Bounds.W, closeBtn.Bounds.X, addBtn.Bounds.X
	}

	wideW, wideCloseX, wideAddX := measure("Google Doodles - Google")
	baseGap := wideAddX - wideCloseX

	// Navigate to a shorter title ("Google"), matching the user's screenshot transition.
	post(func() {
		v.tabs[0].Snapshot.URL = "https://www.google.com/"
		v.tabs[0].Snapshot.Title = "Google"
		pv.bumpBrowser()
	})
	tt.Frame()
	tt.Advance(65 * time.Millisecond)

	midW, midCloseX, midAddX := measure("Google")

	settleFrames(t, tt, 700*time.Millisecond)
	narrowW, narrowCloseX, narrowAddX := measure("Google")

	if wideW-narrowW < 30 {
		t.Fatalf("expected significant width change from wide to narrow title, got wide=%.1f narrow=%.1f", wideW, narrowW)
	}
	if midW <= narrowW+4 || midW >= wideW-4 {
		t.Fatalf("expected smooth intermediate tab width during shrink, got wide=%.1f mid=%.1f narrow=%.1f", wideW, midW, narrowW)
	}
	if midCloseX <= narrowCloseX+4 || midCloseX >= wideCloseX-4 {
		t.Fatalf("expected close button (x) to glide smoothly with tab edge, got wide=%.1f mid=%.1f narrow=%.1f", wideCloseX, midCloseX, narrowCloseX)
	}
	if midAddX <= narrowAddX+4 || midAddX >= wideAddX-4 {
		t.Fatalf("expected + button to glide smoothly with tab strip, got wide=%.1f mid=%.1f narrow=%.1f", wideAddX, midAddX, narrowAddX)
	}
	// Close button and + button must remain locked at the same relative spacing mid-flight.
	midGap := midAddX - midCloseX
	if math.Abs(float64(midGap-baseGap)) > 2.5 {
		t.Fatalf("expected + button and close button to stay in lockstep, gap wide=%.1f mid=%.1f narrow=%.1f", baseGap, midGap, narrowAddX-narrowCloseX)
	}
	if tt.FrameRequested() {
		t.Fatal("expected tab transition to settle cleanly to 0 FPS")
	}

	// Reverse transition: narrow ("Google") -> wide ("Google Doodles - Google").
	post(func() {
		v.tabs[0].Snapshot.URL = "https://doodles.google/"
		v.tabs[0].Snapshot.Title = "Google Doodles - Google"
		pv.bumpBrowser()
	})
	tt.Frame()
	tt.Advance(65 * time.Millisecond)
	growW, growCloseX, growAddX := measure("Google Doodles - Google")
	if growW <= narrowW+4 || growW >= wideW-4 {
		t.Fatalf("expected smooth intermediate tab width during expand, got narrow=%.1f mid=%.1f wide=%.1f", narrowW, growW, wideW)
	}
	if growCloseX <= narrowCloseX+4 || growCloseX >= wideCloseX-4 {
		t.Fatalf("expected close button to glide right on expand, got narrow=%.1f mid=%.1f wide=%.1f", narrowCloseX, growCloseX, wideCloseX)
	}
	if growAddX <= narrowAddX+4 || growAddX >= wideAddX-4 {
		t.Fatalf("expected + button to glide right on expand, got narrow=%.1f mid=%.1f wide=%.1f", narrowAddX, growAddX, wideAddX)
	}
	settleFrames(t, tt, 700*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("expected expand transition to settle cleanly to 0 FPS")
	}

	// Under ReduceMotion, width changes snap immediately without animating.
	post(func() { s.setReduceMotionPref(true) })
	tt.Frame()
	post(func() {
		v.tabs[0].Snapshot.Title = "Google"
		pv.bumpBrowser()
	})
	tt.Frame()
	rmW, _, rmAddX := measure("Google")
	if math.Abs(float64(rmW-narrowW)) > 1 || math.Abs(float64(rmAddX-narrowAddX)) > 1 {
		t.Fatalf("ReduceMotion must snap immediately, got w=%.1f (want %.1f) addX=%.1f (want %.1f)", rmW, narrowW, rmAddX, narrowAddX)
	}
}
