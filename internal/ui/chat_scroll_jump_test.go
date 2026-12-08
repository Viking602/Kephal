package ui

import (
	"fmt"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
)

func TestScrollToBottomPillShowsOnlyWhenContentOccluded(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.Appearance = "light"
	s.prefs.SidebarHidden = true
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil

	snap := s.snapshot
	snap.Timeline = nil
	for i := 0; i < 24; i++ {
		id := fmt.Sprintf("occ-msg-%02d", i)
		snap.Timeline = append(snap.Timeline, domain.Entry{
			Seq:   int64(i + 1),
			ID:    id,
			RunID: id,
			Kind:  "assistant",
			Title: "Assistant",
			Text:  fmt.Sprintf("Message %02d: testing scroll-to-bottom occlusion threshold cleanly.", i),
		})
	}
	s.useSnapshot(s.selected, snap)
	v := s.session(s.selected)

	tt, c := newTesterWithContext(s.view, 1120, 740)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	settleTesterFrames(tt, 600*time.Millisecond)

	maxY := v.timelineScroll.MaxY()
	if maxY < 200 {
		t.Fatalf("expected scrollable timeline (maxY=%.1f)", maxY)
	}

	// 1. Resting at bottom -> pill must be hidden.
	if tt.HasText(s.tr("Scroll to bottom")) {
		t.Fatal("Scroll to bottom pill should be hidden at resting bottom")
	}

	// 2. Scroll up 25px and 45px: still entirely inside the empty resting gap above
	//    the composer box (last message is NOT occluded) -> pill MUST remain hidden!
	for _, delta := range []float32{25, 45} {
		c.Post(func() { v.timelineScroll.ScrollTo(0, maxY-delta) })
		tt.Frame()
		tt.Frame()
		if tt.HasText(s.tr("Scroll to bottom")) {
			t.Fatalf("Scroll to bottom pill appeared prematurely at dist=%.1fpx when no content is occluded", delta)
		}
	}

	// 3. Scroll up 120px: the last messages are now genuinely occluded behind the
	//    composer card -> pill MUST appear!
	c.Post(func() { v.timelineScroll.ScrollTo(0, maxY-120) })
	tt.Frame()
	tt.Frame()
	if !tt.HasText(s.tr("Scroll to bottom")) {
		t.Fatal("expected Scroll to bottom pill to appear once content is occluded behind composer")
	}

	// 4. Scroll back down into the unoccluded breathing gap (dist=30px) -> pill hides again.
	c.Post(func() { v.timelineScroll.ScrollTo(0, maxY-30) })
	tt.Frame()
	tt.Frame()
	if tt.HasText(s.tr("Scroll to bottom")) {
		t.Fatal("expected Scroll to bottom pill to hide again once all content is visible above composer")
	}

	// 5. Scroll up again and click the pill -> jumps cleanly to bottom and hides.
	c.Post(func() { v.timelineScroll.ScrollTo(0, maxY-180) })
	tt.Frame()
	tt.Frame()
	if err := tt.Click(s.tr("Scroll to bottom")); err != nil {
		t.Fatalf("click Scroll to bottom: %v", err)
	}
	settleTesterFrames(tt, 600*time.Millisecond)
	if tt.HasText(s.tr("Scroll to bottom")) || v.canScrollToBottom() {
		t.Fatalf("expected click to reach bottom and hide pill (y=%.1f maxY=%.1f)", v.timelineScroll.Y(), v.timelineScroll.MaxY())
	}
}
