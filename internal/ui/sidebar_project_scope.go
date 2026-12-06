package ui

import (
	"path/filepath"
	"slices"
	"strings"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"

	"kephal/internal/app"
	"kephal/internal/ui/kubai"
)

// sidebarProjectScopeRow is the shared project scope strip — the searchable project
// filter trigger (全部项目 · N ⌃⌄) plus the add-project button. The session sidebar and
// the terminal sidebar both render this one component so project switching and
// filtering behave identically in desktop and terminal mode.
func (s *desktop) sidebarProjectScopeRow(c *ui.Context, p palette) {
	if len(s.sortedVisibleProjects()) == 0 {
		return
	}
	ui.Row(c.Key("sidebar-proj-scope-row")).FillWidth().Padding(8, 12, 2, 10).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
		ui.Box(c).Grow(1).MinWidth(0).Children(func() {
			s.sidebarProjectFilterPopover(c, p, true)
		})
		addBtn := ui.ButtonBase(c.Key("add-project")).Label(s.tr("Add project")).Size(28, 28).Radius(7.5).Center().
			Disabled(!s.connected).Background(ui.Transparent).Border(1, ui.Transparent).
			Cursor(ui.CursorPointer).Shrink(0).Transition(p.Transition)
		addFg := p.IconMuted
		if !s.connected {
			addBtn.Opacity(0.45).Cursor(ui.CursorNotAllowed)
		} else if addBtn.Hovered() {
			addBtn.Background(p.SidebarRowHover)
			addFg = p.Text
		}
		addBtn.Children(func() { ui.Icon(c, kubai.FolderPlus()).FontSize(15).TextColor(addFg) }).OnClick(func() {
			armModalTriggerFocus(addBtn, "project-picker", addBtn.FocusVisible())
			s.pickProject()
		})
		syncModalTriggerFocus(addBtn, "project-picker", s.picker.open, s.settings || s.paletteOpen)
		overlay.Tooltip(c, addBtn, s.tr("Add project"), overlay.TooltipProps{})
	})
}

// pathWithin reports whether path equals root or lies beneath it.
func pathWithin(path, root string) bool {
	if path == "" || root == "" {
		return false
	}
	rel, err := filepath.Rel(root, path)
	if err != nil {
		return false
	}
	return rel == "." || (rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)))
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
			if pathWithin(dir, root) && len(root) > bestLen {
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
