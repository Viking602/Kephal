package ui

import (
	"image"
	"testing"
)

func TestSidebarTopActionsDoNotShowSelectedState(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ReduceMotion = true
	s.prefs.Appearance = "light"
	tt, viewContext := newUITesterWithContext(func() {
		s.atelierExpandedSidebar(func() bool { return true })
	}, 320, 640)
	region := image.Rect(12, 12, 270, 116)
	before := tt.Image()
	for _, state := range []struct {
		mode string
		new  bool
	}{{workbenchBoard, false}, {workbenchDAG, false}, {workbenchDAG, true}} {
		viewContext.Post(func() {
			s.setWorkbenchMode(state.mode)
			s.setComposingNew(state.new)
		})
		tt.Frame()
		after := tt.Image()
		for y := region.Min.Y; y < region.Max.Y; y++ {
			for x := region.Min.X; x < region.Max.X; x++ {
				if before.RGBAAt(x, y) != after.RGBAAt(x, y) {
					t.Fatalf("top actions changed appearance for mode %q, new session %t at (%d, %d)", state.mode, state.new, x, y)
				}
			}
		}
	}
	saveShotIfRequested(t, "sidebar-top-actions-no-selection", tt.Image())
}
