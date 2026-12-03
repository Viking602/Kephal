package ui

import (
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
)

func TestSidebarSessionSelectionFollowsVisiblePage(t *testing.T) {
	s := nebulaDemoDesktop("light")
	s.prefs.Theme = "firefly"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.snapshot.Approvals = nil
	thread, ok := s.thread(s.selected)
	if !ok {
		t.Fatal("expected a selected session in the fixture")
	}
	tt := ui.NewTester(s.view, 1360, 880)
	tt.SetPreferences(ui.Preferences{TextScale: 1})
	tt.Frame()
	tt.Frame()
	if !s.sidebarGlideActive {
		t.Fatal("expected a highlight on the conversation page")
	}
	for _, page := range []struct {
		name string
		open func()
	}{
		{"task-board", func() { s.setWorkbenchMode(workbenchBoard) }},
		{"dag", func() { s.setWorkbenchMode(workbenchDAG) }},
		{"new-session", s.atelierOpenNewSession},
	} {
		t.Run(page.name, func(t *testing.T) {
			page.open()
			tt.Frame()
			if s.sidebarGlideActive || s.visibleSessionSelection() != "" || s.selected != thread.ID {
				t.Fatal("leaving the conversation should clear its highlight without forgetting the session")
			}
			tt.Advance(300 * time.Millisecond)
			if page.name == "dag" {
				saveShotIfRequested(t, "sidebar-dag-without-session-selection", tt.Image())
			}
			s.selectThread(thread)
			tt.Frame()
			tt.Advance(300 * time.Millisecond)
			if !s.sidebarGlideActive || s.visibleSessionSelection() != thread.ID {
				t.Fatal("returning to the conversation should restore its highlight")
			}
		})
	}
}
