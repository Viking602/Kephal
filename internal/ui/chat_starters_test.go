package ui

import (
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
)

func TestNewSessionStarterCards(t *testing.T) {
	for _, appearance := range []string{"light", "dark"} {
		t.Run(appearance, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Appearance = appearance
			s.prefs.ShowChecks = false
			s.prefs.ShowWorkspace = false
			s.snapshot.Approvals = nil
			s.openNew()

			tt := ui.NewTester(s.view, 1180, 760)
			tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()

			titles := []string{"Map the repository", "Inspect recent changes", "Run tests and diagnose"}
			prompts := []string{
				"Explore this repository and summarize its structure, build steps, and entry points.",
				"Check git status and recent commits, and highlight anything that needs attention.",
				"Run the project test suite, explain any failures, and suggest minimal fixes.",
			}
			saveShotIfRequested(t, "new-session-starters-"+appearance, tt.Image())
			var prev ui.Rect
			for i, title := range titles {
				label := s.tr(title)
				card, ok := tt.AccessByRole(ui.RoleButton, label)
				if !ok || card.Bounds.W < 100 {
					t.Fatalf("starter %q missing or too narrow: %+v", label, card.Bounds)
				}
				if i > 0 && (card.Bounds.X < prev.X+prev.W || card.Bounds.Y != prev.Y || card.Bounds.H != prev.H) {
					t.Fatalf("starter %q is not aligned with the previous card: %+v vs %+v", label, card.Bounds, prev)
				}
				prev = card.Bounds
				tt.Move(card.Bounds.X+card.Bounds.W/2, card.Bounds.Y+card.Bounds.H/2)
				tt.Advance(160 * time.Millisecond)
				if hovered, _ := tt.AccessByRole(ui.RoleButton, label); hovered.Bounds != card.Bounds {
					t.Fatalf("starter %q moved on hover: %+v to %+v", label, card.Bounds, hovered.Bounds)
				}
				if err := tt.Click(label); err != nil {
					t.Fatalf("click starter %q: %v", label, err)
				}
				if want := s.tr(prompts[i]); s.newDraft != want {
					t.Fatalf("starter %q set draft to %q; want %q", label, s.newDraft, want)
				}
			}
		})
	}
}
