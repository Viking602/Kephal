package ui

import (
	"image"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
)

func maxRectRGBDiff(a, b *image.RGBA, r ui.Rect) int {
	if a == nil || b == nil {
		return 255
	}
	ab := a.Bounds()
	x0 := max(ab.Min.X, int(r.X))
	y0 := max(ab.Min.Y, int(r.Y))
	x1 := min(ab.Max.X, int(r.X+r.W))
	y1 := min(ab.Max.Y, int(r.Y+r.H))
	maxDiff := 0
	for y := y0; y < y1; y++ {
		for x := x0; x < x1; x++ {
			offA := a.PixOffset(x, y)
			offB := b.PixOffset(x, y)
			for c := 0; c < 3; c++ {
				d := int(a.Pix[offA+c]) - int(b.Pix[offB+c])
				if d < 0 {
					d = -d
				}
				if d > maxDiff {
					maxDiff = d
				}
			}
		}
	}
	return maxDiff
}

// TestSidebarSelectedRowZeroFlickerOnDraftSaveAndMetadataUpdates verifies that:
//  1. Draft-save snapshot broadcasts every 300ms while typing do not churn rx.threads /
//     rx.snapshotRev, do not remount the selected sidebar row, and cause 0 pixel flicker.
//  2. Thread metadata updates (Model, Effort, ContextWindow, Epoch, Title) keep the exact
//     same sidebar row element mounted without replaying sidebarRowTransition's Enter fade/slide.
func TestSidebarSelectedRowZeroFlickerOnDraftSaveAndMetadataUpdates(t *testing.T) {
	for _, themeID := range []string{"spring-missive", "nebula-glass"} {
		t.Run(themeID, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Theme = themeID
			s.prefs.Appearance = "light"
			s.prefs.Language = "zh-CN"
			s.prefs.ReduceMotion = false
			s.prefs.SidebarHidden = false
			s.prefs.ShowWorkspace = false
			s.prefs.ShowChecks = false
			s.snapshot.Approvals = nil
			// Make all runs completed so no background spinner is ticking on the selected row.
			for i := range s.snapshot.Runs {
				s.snapshot.Runs[i].State = domain.Completed
			}

			th, ok := s.current()
			if !ok {
				t.Fatal("missing default demo thread")
			}

			tt, post := newTesterWithPost(s.view, 1280, 800)
			tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
			// Let initial mount transitions settle completely.
			for i := 0; i < 40; i++ {
				tt.Advance(20 * time.Millisecond)
				tt.Frame()
			}

			rowElBefore, ok := s.sidebarGlideReg().getRowEl(th.ID)
			if !ok || !rowElBefore.Valid() {
				t.Fatalf("expected sidebar row element registered for %q", th.ID)
			}
			rowRect := rowElBefore.LayoutBounds()
			if rowRect.W < 60 || rowRect.H < 20 {
				t.Fatalf("unexpected sidebar row bounds: %+v", rowRect)
			}

			beforeImg := tt.Image()
			beforeSnapRev := s.rxInit().snapshotRev.Peek()

			// Phase A: simulate daemon snapshot emitted by draft.save 300ms after typing.
			draftSnap := s.snapshot
			draftSnap.CutoffSeq++
			draftSnap.Threads = append([]domain.Thread(nil), s.snapshot.Threads...)
			for i := range draftSnap.Threads {
				if draftSnap.Threads[i].ID == th.ID {
					draftSnap.Threads[i].Draft = "正在输入一条消息测试侧边栏不闪动"
					draftSnap.Threads[i].DraftDelegations = []domain.AgentMention{{ID: "m1", Agent: "codex"}}
				}
			}
			post(func() {
				s.useSnapshot(th.ID, draftSnap)
			})
			tt.Advance(16 * time.Millisecond)
			tt.Frame()

			if gotRev := s.rxInit().snapshotRev.Peek(); gotRev != beforeSnapRev {
				t.Fatalf("draft-only snapshot should not bump snapshotRev: before=%d after=%d", beforeSnapRev, gotRev)
			}
			rowElAfterDraft, ok := s.sidebarGlideReg().getRowEl(th.ID)
			if !ok || rowElAfterDraft != rowElBefore {
				t.Fatal("draft-save snapshot destroyed and remounted the selected sidebar row")
			}
			if diff := maxRectRGBDiff(beforeImg, tt.Image(), rowRect); diff > 0 {
				t.Fatalf("selected sidebar row flickered on draft-save snapshot (max RGB diff=%d)", diff)
			}

			// Phase B: simulate non-draft thread metadata update (Model / Effort / ContextWindow / Epoch).
			metaSnap := s.snapshot
			metaSnap.CutoffSeq++
			metaSnap.Threads = append([]domain.Thread(nil), s.snapshot.Threads...)
			for i := range metaSnap.Threads {
				if metaSnap.Threads[i].ID == th.ID {
					metaSnap.Threads[i].Model = "gpt-5.4"
					metaSnap.Threads[i].Effort = domain.EffortHigh
					metaSnap.Threads[i].ContextWindow = 1000000
					metaSnap.Threads[i].Epoch++
				}
			}
			post(func() {
				s.useSnapshot(th.ID, metaSnap)
			})
			tt.Advance(16 * time.Millisecond)
			tt.Frame()

			rowElAfterMeta, ok := s.sidebarGlideReg().getRowEl(th.ID)
			if !ok || rowElAfterMeta != rowElBefore {
				t.Fatal("thread metadata update destroyed and remounted the selected sidebar row")
			}
			if diff := maxRectRGBDiff(beforeImg, tt.Image(), rowRect); diff > 0 {
				t.Fatalf("selected sidebar row flickered on thread metadata update (max RGB diff=%d)", diff)
			}

			// Phase C: simulate AI title update -> row stays mounted in-place and updates title text reactively.
			const newTitle = "更新后的会话标题"
			titleSnap := s.snapshot
			titleSnap.CutoffSeq++
			titleSnap.Threads = append([]domain.Thread(nil), s.snapshot.Threads...)
			for i := range titleSnap.Threads {
				if titleSnap.Threads[i].ID == th.ID {
					titleSnap.Threads[i].Title = newTitle
				}
			}
			post(func() {
				s.useSnapshot(th.ID, titleSnap)
			})
			tt.Advance(16 * time.Millisecond)
			tt.Frame()

			rowElAfterTitle, ok := s.sidebarGlideReg().getRowEl(th.ID)
			if !ok || rowElAfterTitle != rowElBefore {
				t.Fatal("thread title update destroyed and remounted the selected sidebar row")
			}
			if !tt.HasText(newTitle) {
				t.Fatalf("expected updated sidebar title %q to render reactively in-place", newTitle)
			}
		})
	}
}
