package ui

import (
	"path/filepath"
	"slices"
	"strings"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"

	"kephal/internal/app"
	"kephal/internal/ui/kubai"
)

// sidebarProjectScopeRow is the shared project scope strip — the searchable project
// filter trigger (全部项目 · N ⌃⌄) plus the add-project button. The session sidebar and
// the terminal sidebar both render this one component so project switching and
// filtering behave identically in desktop and terminal mode.
func (s *desktop) sidebarProjectScopeRow() {
	rx := s.rxInit()
	ui.Show(func() bool {
		for _, project := range rx.projects.Get() {
			if !project.Archived {
				return true
			}
		}
		return false
	}, func() {
		ui.Row().Key("sidebar-proj-scope-row").Style(
			style.Width(style.Fill), style.Padding(8, 12, 2, 10), style.Gap(6),
			style.Align(style.Center), style.NoShrink(true),
		).Children(func() {
			ui.Box().Style(style.Grow(1), style.MinWidth(0)).Children(func() { s.sidebarProjectFilterPopover(true) })
			label := s.trSig("Add project")
			hovered := ui.NewSignal(false)
			addBtn := ui.ButtonBase().Key("add-project").Label(label).
				Disabled(func() bool { return !rx.connected.Get() }).Style(
				style.Width(28), style.Height(28), style.Radius(7.5), style.NoShrink(true),
				style.Align(style.Center), style.Justify(style.Center),
				style.BorderWidth(1), style.BorderColor(style.Transparent),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					if !rx.connected.Get() {
						return style.Of(style.Opacity(0.45), style.Cursor(style.CursorNotAllowed), style.Background(style.Transparent), style.TextColor(p.IconMuted), p.TransitionAttr)
					}
					if hovered.Get() {
						return style.Of(style.Cursor(style.CursorPointer), style.Background(p.SidebarRowHover), style.TextColor(p.Text), p.TransitionAttr)
					}
					return style.Of(style.Cursor(style.CursorPointer), style.Background(style.Transparent), style.TextColor(p.IconMuted), p.TransitionAttr)
				}),
			).OnHover(hovered.Set)
			addFocus := syncModalTriggerFocus(addBtn, rx.pickerOpen.Get, func() bool { return rx.settings.Get() || rx.paletteOpen.Get() })
			addBtn.Children(func() { ui.Icon(kubai.FolderPlus()).Style(style.FontSize(15)) }).OnClick(func() {
				addFocus.Arm(addBtn.FocusVisible())
				s.pickProject()
			})
			overlay.Tooltip(addBtn, label, overlay.TooltipProps{})
		})
	})
}

// projectIDForPath maps a working directory to the project whose Path (or Git root)
// contains it, preferring the deepest match. Terminal tabs carry only a cwd, so this
// is how they take part in the sidebar project filter.
func (s *desktop) projectIDForPath(dir string) string {
	dir = strings.TrimSpace(dir)
	if dir == "" {
		return ""
	}
	dir = filepath.Clean(dir)
	bestID, bestLen := "", -1
	for _, pr := range s.snapshot.Projects {
		for _, root := range []string{pr.Path, pr.GitRoot} {
			root = strings.TrimSpace(root)
			if root == "" {
				continue
			}
			root = filepath.Clean(root)
			if (dir == root || isPathUnderDir(dir, root)) && len(root) > bestLen {
				bestID, bestLen = pr.ID, len(root)
			}
		}
	}
	return bestID
}

// cliTabMatchesSidebarFilter applies the same project (and running-only) filter the
// session list uses to a terminal tab.
func (s *desktop) cliTabMatchesSidebarFilter(tb app.TernTab) bool {
	if s.filterActiveOnly && !tb.Live {
		return false
	}
	ids := s.activeFilterProjectIDs()
	if len(ids) == 0 {
		return true
	}
	return slices.Contains(ids, s.projectIDForPath(tb.Cwd))
}

// sidebarSingleFilterProjectID returns the filtered project when exactly one is selected.
func (s *desktop) sidebarSingleFilterProjectID() string {
	if ids := s.activeFilterProjectIDs(); len(ids) == 1 {
		return ids[0]
	}
	return ""
}
