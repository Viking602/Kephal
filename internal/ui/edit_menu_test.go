package ui

import (
	"path/filepath"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
)

func TestGlassComposerEditMenu(t *testing.T) {
	for _, appearance := range []string{"light", "dark"} {
		t.Run(appearance, func(t *testing.T) {
			s := demoDesktop()
			s.snapshot.Approvals = nil
			s.prefs.Appearance = appearance
			s.prefs.Language = "zh-Hans"
			s.openNew()
			s.setNewComposerDraft("需要复制的草稿")
			tt := ui.NewTester(s.view, 1280, 860)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.SetLocale("zh-Hans")
			tt.Advance(500 * time.Millisecond)
			message := s.tr("Message")
			if err := tt.Click(message); err != nil {
				t.Fatal(err)
			}
			tt.Command("selectAll")
			tt.Key(ui.Shift, ui.KeyF10)
			if item, ok := tt.AccessByRole(ui.RoleMenuItem, "复制"); !ok || item.Disabled {
				t.Fatalf("Shift+F10 did not open the edit menu with Copy enabled: %q", tt.Texts())
			}
			tt.Key(0, ui.KeyEscape)
			if !tt.Focused(message) {
				t.Fatal("closing the edit menu did not restore the composer focus")
			}
			if err := tt.RightClick(message); err != nil {
				t.Fatal(err)
			}
			copyRow, ok := tt.Find("复制")
			if !ok || copyRow.H != 30 {
				t.Fatalf("expected the shared 30px glass menu row, got %+v", copyRow)
			}
			tt.MoveTo(copyRow.Center())
			tt.Advance(250 * time.Millisecond)
			saveShotIfRequested(t, "glass-composer-edit-menu-"+appearance, tt.Image())
			tt.ClickAt(copyRow.Center())
			if tt.Clipboard() != s.newDraft {
				t.Fatalf("copy did not use the composer selection: %q", tt.Clipboard())
			}
		})
	}
}

func TestGlassMarkdownContextMenus(t *testing.T) {
	const markdown = "Windows **便携包**已构建完成。\n\n附件 [构建预览](dist/preview.png)"
	for _, appearance := range []string{"light", "dark"} {
		t.Run(appearance, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Appearance, s.prefs.Language = appearance, "zh-Hans"
			s.prefs.ShowChecks, s.prefs.ShowWorkspace = false, false
			s.snapshot.Approvals, s.snapshot.Runs = nil, nil
			worktree := t.TempDir()
			s.snapshot.Threads[0].Worktree = worktree
			s.session(s.selected).history = []domain.Entry{{ID: "markdown-menu", Kind: "assistant", Text: markdown}}

			tt := ui.NewTester(s.view, 1100, 760)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.SetLocale("zh-Hans")
			tt.Frame()
			for _, menu := range []struct {
				target, action, clipboard, shot string
				link                            bool
			}{
				{"Windows 便携包已构建完成。", "复制为 Markdown", markdown, "glass-markdown-menu-", false},
				{"构建预览", "复制路径", filepath.Join(worktree, "dist", "preview.png"), "glass-attachment-menu-", true},
			} {
				var target ui.Rect
				var ok bool
				if menu.link {
					var link ui.AccessInfo
					link, ok = tt.AccessByRole(ui.RoleLink, menu.target)
					target = link.Bounds
				} else {
					target, ok = tt.Find(menu.target)
				}
				if !ok || target.Empty() {
					t.Fatalf("could not find the visible context menu target %q at %+v", menu.target, target)
				}
				tt.RightClickAt(ui.Point{X: target.X + min(target.W/2, 90), Y: target.Y + target.H/2})
				row, ok := tt.Find(menu.action)
				if !ok || row.H < 29.99 || row.H > 30.01 {
					t.Fatalf("expected a 30px glass menu row for %q at %v, got %+v in %q", menu.action, target, row, tt.Texts())
				}
				copyItem, ok := tt.AccessByRole(ui.RoleMenuItem, "复制")
				if !ok || !copyItem.Disabled {
					t.Fatal("Copy should be disabled when there is no text selection")
				}
				tt.MoveTo(row.Center())
				tt.Advance(250 * time.Millisecond)
				saveShotIfRequested(t, menu.shot+appearance, tt.Image())
				tt.Key(0, ui.KeyEnter)
				if tt.Clipboard() != menu.clipboard {
					t.Fatalf("%s copied %q, want %q", menu.action, tt.Clipboard(), menu.clipboard)
				}
				tt.Advance(250 * time.Millisecond)
			}
		})
	}
}
