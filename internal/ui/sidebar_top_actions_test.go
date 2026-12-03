package ui

import (
	"image"
	"testing"

	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
)

func TestSidebarTopActionsDoNotShowSelectedState(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-Hans"
	s.prefs.ReduceMotion = true
	p := resolvePalette("spring-missive", false, ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt := ui.NewTester(func(c *ui.Context) {
		s.atelierExpandedSidebar(c, p, resolveAtelierChrome(p), domain.Thread{}, false, true)
	}, 320, 640)
	region := image.Rect(12, 12, 270, 116)
	before := tt.Image()
	for _, state := range []struct {
		mode string
		new  bool
	}{{workbenchBoard, false}, {workbenchDAG, false}, {workbenchDAG, true}} {
		s.workbench.mode, s.composingNew = state.mode, state.new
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
