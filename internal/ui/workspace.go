package ui

import (
	"fmt"
	"math"
	"path"
	"path/filepath"
	"strings"
	"time"

	"vortex/internal/app"
	"vortex/internal/domain"
	"vortex/internal/workspace"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

func shortWorkspaceLabel(branch, projName, fallback string) string {
	b := strings.TrimSpace(branch)
	if b == "" {
		if strings.TrimSpace(projName) != "" {
			return projName
		}
		return fallback
	}
	if pfx, suffix, ok := splitAutoWorktreeBranch(b); ok && len(suffix) > 12 {
		isHex := true
		for i := 0; i < len(suffix); i++ {
			ch := suffix[i]
			if !((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F')) {
				isHex = false
				break
			}
		}
		if isHex {
			return pfx + suffix[:8]
		}
	}
	return b
}

func (s *desktop) workspace(c *ui.Context, p palette, t domain.Thread) {
	pv := s.panel(t.ID)
	proj := s.projectFor(t.ProjectID)
	showWT := showsWorktreeContext(t, proj)
	ui.Column(c.Key(t.ID + "/workspace")).Fill().Grow(1).MinWidth(0).MinHeight(0).
		Background(p.Sidebar).BorderWidth(0, 0, 0, 1).BorderColor(p.SidebarBorder).Children(func() {
		// Sleek 2-row Inspector Header
		ui.Column(c).Padding(9, 12, 0, 12).Gap(6).Shrink(0).
			BorderWidth(0, 0, 1, 0).BorderColor(p.SidebarBorder).Children(func() {
			// Row 1: Compact workspace identity pill + quiet icon actions
			ui.Row(c).Height(28).AlignItems(ui.Center).Gap(6).Children(func() {
				headerBranch := displayThreadBranch(t, proj)
				if showWT && strings.TrimSpace(t.Branch) != "" {
					headerBranch = t.Branch
				}
				wsIcon := lucide.GitBranch()
				if headerBranch == "" {
					wsIcon = lucide.Folder()
				}
				label := shortWorkspaceLabel(headerBranch, proj.Name, s.tr("Workspace"))
				tip := t.Worktree
				if headerBranch != "" && t.Worktree != "" {
					tip = headerBranch + "\n" + t.Worktree
				} else if headerBranch != "" {
					tip = headerBranch
				}
				pill := ui.Row(c).Height(24).Padding(0, 8).Gap(6).Radius(7).AlignItems(ui.Center).
					Background(p.Canvas.Alpha(0.7)).Border(1, p.BorderSubtle).MinWidth(0)
				pill.Children(func() {
					ui.Icon(c, wsIcon).FontSize(12).TextColor(p.Accent).Shrink(0)
					ui.Text(c, label).Font(p.CodeFont).FontSize(11.5).FontWeight(580).TextColor(p.Text).
						SingleLine().Ellipsis("…").MinWidth(0)
				})
				if tip != "" {
					overlay.Tooltip(c, pill, tip, overlay.TooltipProps{})
				}

				if showWT && proj.HasChanges {
					warnBadge := ui.Box(c).Size(22, 22).Radius(6).Center().Shrink(0).
						Background(p.WarningSurface.Alpha(0.75)).Border(1, p.Warning.Alpha(0.28))
					warnBadge.Children(func() {
						ui.Icon(c, lucide.TriangleAlert()).FontSize(12).TextColor(p.Warning)
					})
					overlay.Tooltip(c, warnBadge, s.tr("Original checkout has changes")+" — "+s.tr("The imported repository has local changes. This worktree starts from its committed baseline."), overlay.TooltipProps{})
				}

				ui.Spacer(c)

				if t.Worktree != "" {
					openBtn := ui.ButtonBase(c.Key("ws-open-finder")).Label(s.tr("Open in Finder")).
						Size(24, 24).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
					if openBtn.Hovered() {
						openBtn.Background(p.SidebarRowHover)
					}
					openBtn.Children(func() {
						ui.Icon(c, lucide.FolderOpen()).FontSize(13).TextColor(p.IconMuted)
					}).OnClick(func() { s.openFolderInOS(t.Worktree) })
					overlay.Tooltip(c, openBtn, s.tr("Open in Finder"), overlay.TooltipProps{})

					copyTip := s.tr("Copy folder path")
					if showWT {
						copyTip = s.tr("Copy worktree path")
					}
					cp := action.CopyButton(c.Key("copy-worktree"), t.Worktree, action.CopyButtonProps{Size: ltheme.Small})
					overlay.Tooltip(c, cp, copyTip, overlay.TooltipProps{})
				}
				closeBtn := ui.ButtonBase(c.Key("close-workspace")).Label(s.tr("Hide workspace")).
					Size(24, 24).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
				if closeBtn.Hovered() {
					closeBtn.Background(p.SidebarRowHover)
				}
				closeBtn.Children(func() {
					ui.Icon(c, lucide.X()).FontSize(13.5).TextColor(p.IconMuted)
				}).OnClick(func() { s.prefs.ShowWorkspace = false })
				overlay.Tooltip(c, closeBtn, s.tr("Hide workspace"), overlay.TooltipProps{Hotkey: "mod+\\"})
			})

			// Row 2: Clean underline tab bar (no clunky nested border boxes)
			tabs := []struct {
				label string
				icon  *ui.SVG
				badge string
			}{
				{s.tr("Files"), lucide.Folder(), ""},
				{s.tr("Changes"), lucide.FileDiff(), countBadge(len(pv.changes))},
				{s.tr("Runs short"), lucide.Activity(), ""},
				{s.tr("Handoffs"), lucide.GitPullRequest(), countBadge(len(s.snapshot.Tasks))},
				{s.tr("Browser"), lucide.Globe(), ""},
			}
			ui.Row(c.Key("workspace-tabs")).FillWidth().Gap(2).AlignItems(ui.End).Children(func() {
				for i, tab := range tabs {
					idx := i
					active := s.page == idx
					btn := ui.ButtonBase(c.Key(fmt.Sprintf("ws-tab-%d", idx))).Label(tab.label).
						Height(32).Padding(0, 7).Column().Justify(ui.SpaceBetween).AlignItems(ui.Center).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					fg := p.TextMuted
					icCol := p.IconMuted
					if active {
						fg = p.Text
						icCol = p.Accent
					} else if btn.Hovered() {
						fg = p.Text
						icCol = p.TextMuted
					}
					btn.Children(func() {
						ui.Row(c).Grow(1).AlignItems(ui.Center).Gap(5).Children(func() {
							ui.Icon(c, tab.icon).FontSize(12.5).TextColor(icCol).Shrink(0)
							fw := 480
							if active {
								fw = 600
							}
							ui.Text(c, tab.label).FontSize(12).FontWeight(fw).TextColor(fg).SingleLine()
							if tab.badge != "" {
								badgeBg := p.SurfaceHover
								badgeFg := p.TextMuted
								if active {
									badgeBg = p.AccentSurface
									badgeFg = p.Accent
								}
								ui.Text(c, tab.badge).FontSize(10).FontWeight(620).FontFeatures("tnum").
									TextColor(badgeFg).Padding(0, 4.5).Radius(999).Background(badgeBg).SingleLine()
							}
						})
						if active {
							ui.Box(c).FillWidth().Height(2).Radius(2, 2, 0, 0).Background(p.Accent)
						} else {
							ui.Box(c).FillWidth().Height(2)
						}
					}).OnClick(func() {
						s.page = idx
						s.refreshPanel()
					})
				}
			})
		})

		if pv.issue != "" {
			ui.Column(c).Padding(8, 12, 0, 12).Shrink(0).Children(func() {
				feedback.Alert(c, pv.issue, feedback.AlertProps{
					Type:       feedback.Warning,
					Variant:    feedback.Soft,
					Selectable: true,
				})
			})
		}

		reduceMotion := s.reduceMotion(c)
		paneHost := ui.Column(c.Key("workspace-pane-host")).Grow(1).FillWidth().MinWidth(0).MinHeight(0).Clip()
		paneProg, paneDir := s.localRevealAnim(c, paneHost, "ws-page-anim", fmt.Sprintf("ws:%d", s.page), s.page, 190*time.Millisecond, reduceMotion)
		paneHost.Children(func() {
			stage := ui.Column(c.Key(fmt.Sprintf("workspace-pane-%d", s.page))).Grow(1).FillWidth().MinWidth(0).MinHeight(0)
			if paneProg < 0.999 {
				stage.Translate((1-paneProg)*14*paneDir, 0).Opacity(0.22 + 0.78*paneProg)
			}
			stage.Children(func() {
				switch s.page {
				case 0:
					s.filePanel(c, p, t, pv)
				case 1:
					s.diffPanel(c, p, t, pv)
				case 2:
					s.runPanel(c, p, t)
				case 3:
					s.tasks(c, p, t)
				case 4:
					s.browser(c, p, t, &pv.browser)
				}
			})
		})
	})
}

func countBadge(n int) string {
	if n <= 0 {
		return ""
	}
	return fmt.Sprint(n)
}

func (s *desktop) cliActiveWorkspaceProject() domain.Project {
	var activeCwd string
	for _, tb := range s.workbench.ternStatus.Tabs {
		if tb.BlockID == s.workbench.activeBlockID && strings.TrimSpace(tb.Cwd) != "" {
			activeCwd = filepath.Clean(strings.TrimSpace(tb.Cwd))
			break
		}
	}
	if activeCwd != "" {
		for _, pr := range s.snapshot.Projects {
			if pr.Path != "" && strings.EqualFold(filepath.Clean(pr.Path), activeCwd) {
				return pr
			}
		}
	}
	return s.projectFor(s.activeBoardProjectID())
}

// workspaceTarget resolves the thread or project inspected by the right Workspace Panel
// across both GUI conversation mode and CLI mode.
func (s *desktop) workspaceTarget(t domain.Thread, found bool) (domain.Thread, bool) {
	if s.composingNew {
		return domain.Thread{}, false
	}
	switch s.workbench.mode {
	case workbenchSessions:
		return t, found
	case workbenchCLI:
		proj := s.cliActiveWorkspaceProject()
		if found && (proj.ID == "" || t.ProjectID == proj.ID) {
			return t, true
		}
		if proj.ID != "" && strings.TrimSpace(proj.Path) != "" {
			return domain.Thread{
				ID:         "cli-proj:" + proj.ID,
				ProjectID:  proj.ID,
				Title:      proj.Name,
				Worktree:   proj.Path,
				Branch:     proj.Branch,
				BaseCommit: proj.BaseCommit,
			}, true
		}
		return t, found
	default:
		return domain.Thread{}, false
	}
}

func workspaceFileParams(id, p string) app.FileParams {
	if strings.HasPrefix(id, "cli-proj:") {
		return app.FileParams{ProjectID: strings.TrimPrefix(id, "cli-proj:"), Path: p}
	}
	return app.FileParams{ThreadID: id, Path: p}
}

func workspaceSaveParams(id, p, digest, text string) app.SaveParams {
	if strings.HasPrefix(id, "cli-proj:") {
		return app.SaveParams{ProjectID: strings.TrimPrefix(id, "cli-proj:"), Path: p, Digest: digest, Text: text}
	}
	return app.SaveParams{ThreadID: id, Path: p, Digest: digest, Text: text}
}

func (s *desktop) refreshPanel() {
	t, found := s.current()
	wsT, wsFound := s.workspaceTarget(t, found)
	targetID := wsT.ID
	if !wsFound {
		targetID = s.selected
	}
	if targetID == "" {
		return
	}
	pv := s.panel(targetID)
	switch s.page {
	case 0:
		s.loadFiles(targetID, pv.dir)
	case 1:
		s.loadChangesFor(targetID, true)
	}
}

func (s *desktop) loadFiles(id, dir string) {
	pv := s.panel(id)
	pv.dir, pv.busy, pv.issue = dir, true, ""
	if s.ctx == nil {
		pv.busy = false
		return
	}
	go func() {
		var nodes []workspace.FileNode
		err := s.client.Call(s.ctx, "files", "", workspaceFileParams(id, dir), &nodes)
		s.post(func() {
			if pv.dir != dir {
				return
			}
			pv.busy = false
			if err != nil {
				pv.issue = err.Error()
				return
			}
			pv.files, pv.loaded = nodes, true
		})
	}()
}

func (s *desktop) filePanel(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	if pv.edit != nil || pv.file.Binary {
		s.fileEditor(c, p, t, pv)
		return
	}

	// Build clickable breadcrumb segments
	cleanDir := strings.Trim(strings.ReplaceAll(pv.dir, `\`, `/`), "/")
	var crumbs []struct{ label, path string }
	crumbs = append(crumbs, struct{ label, path string }{s.tr("Root"), "."})
	if cleanDir != "" && cleanDir != "." {
		acc := ""
		for _, seg := range strings.Split(cleanDir, "/") {
			if seg == "" || seg == "." {
				continue
			}
			if acc == "" {
				acc = seg
			} else {
				acc += "/" + seg
			}
			crumbs = append(crumbs, struct{ label, path string }{seg, acc})
		}
	}

	// Filter files in the active directory
	q := strings.ToLower(strings.TrimSpace(pv.fileFilter))
	filtered := pv.files
	if q != "" {
		filtered = make([]workspace.FileNode, 0, len(pv.files))
		for _, f := range pv.files {
			if strings.Contains(strings.ToLower(f.Name), q) {
				filtered = append(filtered, f)
			}
		}
	}

	// Compact breadcrumb + count + refresh bar
	ui.Column(c).Shrink(0).Padding(8, 10, 6, 10).Gap(7).Children(func() {
		ui.Row(c).FillWidth().Height(24).Gap(4).AlignItems(ui.Center).Children(func() {
			canUp := len(crumbs) > 1
			upBtn := ui.ButtonBase(c.Key("file-up")).Label(s.tr("Parent folder")).Disabled(!canUp).
				Size(24, 24).Radius(6).Center().Shrink(0).Transition(p.Transition)
			upFg := p.IconMuted
			if !canUp {
				upFg = p.TextSubtle.Alpha(0.45)
			} else {
				upBtn.Cursor(ui.CursorPointer)
				if upBtn.Hovered() {
					upBtn.Background(p.SidebarRowHover)
					upFg = p.Text
				}
			}
			upBtn.Children(func() {
				ui.Icon(c, lucide.ArrowLeft()).FontSize(13).TextColor(upFg)
			}).OnClick(func() {
				pv.fileFilter = ""
				s.loadFiles(t.ID, path.Dir(pv.dir))
			})

			// Clickable breadcrumb trail (show last 3 segments cleanly if deeply nested)
			startCrumb := 0
			if len(crumbs) > 3 {
				startCrumb = len(crumbs) - 3
			}
			ui.Row(c).Grow(1).MinWidth(0).Gap(2).AlignItems(ui.Center).Children(func() {
				if startCrumb > 0 {
					ui.Text(c, "…").FontSize(11.5).TextColor(p.TextSubtle).Padding(0, 2).SingleLine()
					ui.Icon(c, lucide.ChevronRight()).FontSize(11).TextColor(p.TextSubtle.Alpha(0.65)).Shrink(0)
				}
				for idx := startCrumb; idx < len(crumbs); idx++ {
					cr := crumbs[idx]
					isLast := idx == len(crumbs)-1
					if idx > startCrumb {
						ui.Icon(c, lucide.ChevronRight()).FontSize(11).TextColor(p.TextSubtle.Alpha(0.65)).Shrink(0)
					}
					cb := ui.ButtonBase(c.Key("crumb-"+cr.path)).Label(cr.label).Disabled(isLast).
						Height(22).Padding(0, 5).Radius(5).AlignItems(ui.Center).Transition(p.Transition)
					fg := p.TextMuted
					fw := 460
					if isLast {
						fg = p.Text
						fw = 580
					} else {
						cb.Cursor(ui.CursorPointer)
						if cb.Hovered() {
							cb.Background(p.SidebarRowHover)
							fg = p.Text
						}
					}
					cb.Children(func() {
						ui.Text(c, cr.label).FontSize(11.5).FontWeight(fw).TextColor(fg).SingleLine().Ellipsis("…")
					}).OnClick(func() {
						pv.fileFilter = ""
						s.loadFiles(t.ID, cr.path)
					})
				}
			})

			if len(pv.files) > 0 {
				ui.Text(c, fmt.Sprintf("%d %s", len(filtered), s.tr("items"))).
					FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0).Padding(0, 2)
			}

			refBtn := ui.ButtonBase(c.Key("file-refresh")).Label(s.tr("Refresh")).Disabled(pv.busy).
				Size(24, 24).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
			if refBtn.Hovered() && !pv.busy {
				refBtn.Background(p.SidebarRowHover)
			}
			refBtn.Children(func() {
				ui.Icon(c, lucide.RefreshCw()).FontSize(12.5).TextColor(p.IconMuted)
			}).OnClick(func() { s.loadFiles(t.ID, pv.dir) })
			overlay.Tooltip(c, refBtn, s.tr("Refresh"), overlay.TooltipProps{})
		})

		// Sleek inline filter box
		searchBox := ui.Row(c.Key("ws-file-filter-box")).FillWidth().Height(28).Padding(0, 8).Gap(6).
			Radius(8).AlignItems(ui.Center).Background(p.Canvas).Border(1, p.BorderSubtle).Transition(p.Transition)
		if searchBox.FocusWithin() {
			searchBox.BorderColor(p.Accent.Alpha(0.55))
		}
		searchBox.Children(func() {
			ui.Icon(c, lucide.Search()).FontSize(12.5).TextColor(p.TextSubtle).Shrink(0)
			ui.TextInputBase(c.Key("ws-file-filter"), &pv.fileFilter).
				Placeholder(s.tr("Filter files…")).PlaceholderColor(p.TextSubtle).
				Label(s.tr("Filter files…")).Grow(1).MinWidth(0).
				FontSize(12).TextColor(p.Text).FocusRing(false)
			if pv.fileFilter != "" {
				clr := ui.ButtonBase(c.Key("ws-file-filter-clear")).Label(s.tr("Clear search")).
					Size(18, 18).Radius(9).Center().Cursor(ui.CursorPointer)
				if clr.Hovered() {
					clr.Background(p.SurfaceHover)
				}
				clr.Children(func() {
					ui.Icon(c, lucide.X()).FontSize(11).TextColor(p.TextMuted)
				}).OnClick(func() { pv.fileFilter = "" })
			}
		})
	})

	if len(pv.files) == 0 && !pv.busy && pv.loaded {
		if p.Nebula {
			nebulaEmptyState(c, p, lucide.Folder(), s.tr("This folder is empty."), "", "", nil)
		} else {
			display.Empty(c, display.EmptyProps{
				Icon:  lucide.Folder(),
				Title: s.tr("This folder is empty."),
			})
		}
		return
	}
	if len(filtered) == 0 && q != "" {
		if p.Nebula {
			nebulaEmptyState(c, p, lucide.Search(), s.tr("No matching files"), "", "", nil)
		} else {
			display.Empty(c, display.EmptyProps{
				Icon:  lucide.Search(),
				Title: s.tr("No matching files"),
			})
		}
		return
	}

	// Map modified file paths for Nebula status badges (M/A/D) on workspace file tree rows (Spec 5.7).
	changedMap := make(map[string]string, len(pv.changes))
	for _, ch := range pv.changes {
		st := strings.TrimSpace(ch.Status)
		if st == "" {
			st = "M"
		}
		changedMap[strings.ReplaceAll(ch.Path, `\`, `/`)] = st
	}

	ui.List(c.Key("file-list-"+pv.dir), &pv.fileList, len(filtered), func(i int) {
		f := filtered[i]
		rowH := float32(30)
		if p.Nebula {
			rowH = 26
		}
		row := ui.Row(c.Key("frow-"+f.Path)).FillWidth().Height(rowH).Padding(0, 8, 0, 10).
			AlignItems(ui.Center).Radius(7).Gap(8).Cursor(ui.CursorPointer).Transition(p.Transition)
		hovered := row.Hovered()
		if hovered {
			row.Background(p.SidebarRowHover)
		}
		actionClicked := false
		row.Children(func() {
			if f.Directory {
				if p.Nebula {
					ui.Icon(c, lucide.Folder()).FontSize(14).TextColor(p.Accent).Shrink(0)
				} else {
					folderIconView(c, 15.5)
				}
			} else {
				fileIconView(c, f.Name, 14.5)
			}
			fw := 440
			if f.Directory {
				fw = 520
			}
			ui.Text(c, f.Name).FontSize(12.5).FontWeight(fw).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0).Grow(1)
			if !f.Directory {
				if st, ok := changedMap[strings.ReplaceAll(f.Path, `\`, `/`)]; ok {
					_, stFg := gitStatusPalette(p, st)
					ui.Text(c, st).Font(p.CodeFont).FontSize(10.5).FontWeight(680).TextColor(stFg).SingleLine().Shrink(0)
				}
			}
			if f.Directory {
				chevCol := p.TextSubtle.Alpha(0.65)
				if hovered {
					chevCol = p.TextMuted
				}
				ui.Icon(c, lucide.ChevronRight()).FontSize(12).TextColor(chevCol).Shrink(0)
			} else if hovered {
				cpBtn := ui.ButtonBase(c.Key("fcopy-"+f.Path)).Label(s.tr("Copy relative path")).
					Size(22, 22).Radius(5).Center().Shrink(0).Cursor(ui.CursorPointer)
				if cpBtn.Hovered() {
					cpBtn.Background(p.SidebarRowSelected)
				}
				cpBtn.Children(func() {
					ui.Icon(c, lucide.Copy()).FontSize(11.5).TextColor(p.IconMuted)
				})
				overlay.Tooltip(c, cpBtn, s.tr("Copy relative path"), overlay.TooltipProps{})
				if cpBtn.Clicked() {
					actionClicked = true
					c.WriteClipboard(f.Path)
				}
			}
		})
		if row.Clicked() && !actionClicked {
			if f.Directory {
				pv.fileFilter = ""
				s.loadFiles(t.ID, f.Path)
			} else {
				s.openFile(t.ID, f.Path)
			}
		}
	}).Grow(1).MinHeight(0).Padding(0, 8, 10, 8).Gap(1)
}

func (s *desktop) openFile(id, name string) {
	pv := s.panel(id)
	pv.issue, pv.busy, pv.requestFile = "", true, name
	if isPreviewableImagePath(name) {
		if strings.HasPrefix(id, "cli-proj:") {
			if pr := s.projectFor(strings.TrimPrefix(id, "cli-proj:")); pr.Path != "" {
				pv.file = workspace.File{Path: name, Binary: true}
				pv.edit = nil
				pv.busy = false
				return
			}
		}
		for _, th := range s.snapshot.Threads {
			if th.ID == id && th.Worktree != "" {
				pv.file = workspace.File{Path: name, Binary: true}
				pv.edit = nil
				pv.busy = false
				return
			}
		}
	}
	if s.ctx == nil {
		pv.busy = false
		return
	}
	go func() {
		var result workspace.File
		err := s.client.Call(s.ctx, "file", "", workspaceFileParams(id, name), &result)
		s.post(func() {
			if pv.requestFile != name {
				return
			}
			pv.busy = false
			if err != nil {
				pv.issue = err.Error()
				return
			}
			pv.file, pv.edit = result, nil
			if !result.Binary {
				buf := editor.NewBuffer(result.Text)
				buf.SetLanguage(editor.LanguageFor(result.Path))
				pv.edit = &editor.State{Buffer: buf, Font: ui.Font{Family: s.codeFontFamily(), Size: 13}, SoftWrap: true}
			}
		})
	}()
}

func (s *desktop) fileEditor(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	dirty := pv.edit != nil && pv.edit.Buffer.Modified()
	isImgFile := pv.file.Binary && isPreviewableImagePath(pv.file.Path) && t.Worktree != ""
	var imgAbsPath string
	var imgSrc ui.ImageSource
	var imgSize int64
	if isImgFile {
		imgAbsPath = filepath.Join(t.Worktree, filepath.FromSlash(pv.file.Path))
		imgSrc, imgSize, _ = loadPreviewImageSource(imgAbsPath)
	}
	ui.Row(c).Padding(6, 10).Gap(6).AlignItems(ui.Center).Shrink(0).
		BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		toolbarIconBtn(c, p, "file-close", s.tr("Back to files"), "", lucide.ChevronLeft(), false, false).OnClick(func() {
			closeFile := func() { pv.file, pv.edit, pv.issue, pv.requestFile = workspace.File{}, nil, "", "" }
			if dirty {
				s.ask(s.tr("Discard unsaved edits?"), closeFile)
			} else {
				closeFile()
			}
		})
		ui.Row(c).Gap(6).AlignItems(ui.Center).Grow(1).MinWidth(0).Children(func() {
			fileIconView(c, pv.file.Path, 14)
			ui.Text(c, path.Base(pv.file.Path)).Font(p.CodeFont).FontSize(12).FontWeight(560).
				TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
			if isImgFile && imgSrc != nil {
				if iw, ih := ui.ImageSize(imgSrc); iw > 0 && ih > 0 {
					ui.Text(c, fmt.Sprintf("%d×%d", int(math.Round(float64(iw))), int(math.Round(float64(ih))))).
						Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
				}
			}
			if dirty {
				ui.Box(c).Size(7, 7).Radius(3.5).Background(p.Warning).Shrink(0)
			}
		})
		if isImgFile {
			lobeBtn(c, p, "open-img-viewer", s.tr("Open in viewer"), btnOpts{
				Variant: action.Default,
				Size:    ltheme.Small,
				Icon:    lucide.Maximize2(),
			}).OnClick(func() {
				s.openWorkspaceImageGallery(t, pv, pv.file.Path)
			})
		} else {
			toolbarIconBtn(c, p, "reload-file", s.tr("Reload"), "", lucide.RefreshCw(), false, pv.busy).OnClick(func() {
				reload := func() { s.openFile(t.ID, pv.file.Path) }
				if dirty {
					s.ask(s.tr("Discard unsaved edits?"), reload)
				} else {
					reload()
				}
			})
			lobeBtn(c, p, "save-file", s.tr("Save"), btnOpts{
				Variant:  action.Primary,
				Size:     ltheme.Small,
				Disabled: !dirty || pv.saving,
				Loading:  pv.saving,
			}).OnClick(func() { s.saveFile(t.ID, pv) })
		}
	})
	if isImgFile {
		ui.Column(c).Grow(1).FillWidth().MinHeight(0).Padding(16).Gap(10).Center().Background(p.CodeBg).Children(func() {
			if imgSrc == nil {
				display.Empty(c, display.EmptyProps{
					Icon:  lucide.ImageOff(),
					Title: s.tr("Unable to load image"),
				})
				return
			}
			previewBtn := ui.ButtonBase(c.Key("ws-img-preview-"+pv.file.Path)).Label(s.tr("Open in viewer")).
				Grow(1).FillWidth().MinHeight(0).Center().Radius(10).Padding(12).
				Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorZoomIn).Clip()
			previewBtn.Children(func() {
				ui.Image(c, imgSrc).Fill().Fit(ui.Contain).Label(path.Base(pv.file.Path))
			}).OnClick(func() {
				s.openWorkspaceImageGallery(t, pv, pv.file.Path)
			})
			var metaParts []string
			if iw, ih := ui.ImageSize(imgSrc); iw > 0 && ih > 0 {
				metaParts = append(metaParts, fmt.Sprintf("%d × %d", int(math.Round(float64(iw))), int(math.Round(float64(ih)))))
			}
			if sz := formatByteSize(imgSize); sz != "" {
				metaParts = append(metaParts, sz)
			}
			metaParts = append(metaParts, s.tr("Click image to zoom"))
			ui.Text(c, strings.Join(metaParts, " · ")).FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
		})
		return
	}
	if pv.file.Binary {
		display.Empty(c, display.EmptyProps{
			Icon:  lucide.File(),
			Title: s.tr("This file is binary."),
		})
		return
	}
	pv.edit.Font.Family = p.CodeFont
	pv.edit.Theme = p.editorTheme(c.Theme())
	editor.View(c.Key(pv.file.Path), pv.edit).Grow(1).FillWidth().MinHeight(0)
}

func (s *desktop) saveFile(id string, pv *panelView) {
	if pv.edit == nil || pv.saving {
		return
	}
	state := pv.edit
	text := state.Buffer.String()
	var f workspace.File
	pv.saving, pv.issue = true, ""
	s.call("file.save", workspaceSaveParams(id, pv.file.Path, pv.file.Digest, text), &f, func(err error) {
		pv.saving = false
		if pv.edit != state {
			return
		}
		if err != nil {
			pv.issue = err.Error()
			return
		}
		pv.file = f
		if state.Buffer.String() == text {
			state.Buffer.MarkSaved()
		}
	})
}

func (s *desktop) loadChanges(force bool) {
	t, found := s.current()
	wsT, wsFound := s.workspaceTarget(t, found)
	id := wsT.ID
	if !wsFound {
		id = s.selected
	}
	if id == "" {
		return
	}
	s.loadChangesFor(id, force)
}

func (s *desktop) loadChangesFor(id string, force bool) {
	pv := s.panel(id)
	if pv.listingChanges && !force {
		return
	}
	pv.listingChanges, pv.issue = true, ""
	if s.ctx == nil {
		pv.listingChanges = false
		return
	}
	go func() {
		var changes []workspace.Change
		err := s.client.Call(s.ctx, "changes", "", workspaceFileParams(id, ""), &changes)
		s.post(func() {
			pv.listingChanges = false
			if err != nil {
				pv.issue = err.Error()
				return
			}
			pv.changes = changes
			if pv.diffPath != "" {
				for _, change := range changes {
					if change.Path == pv.diffPath {
						s.openDiff(id, pv.diffPath)
						return
					}
				}
				pv.diff, pv.diffPath, pv.binaryDiff = nil, "", false
			}
		})
	}()
}

func (s *desktop) openDiff(id, name string) {
	pv := s.panel(id)
	pv.diffPath, pv.issue = name, ""
	if s.ctx == nil {
		return
	}
	go func() {
		var f workspace.FileDiff
		err := s.client.Call(s.ctx, "diff", "", workspaceFileParams(id, name), &f)
		s.post(func() {
			if pv.diffPath != name {
				return
			}
			if err != nil {
				pv.diff, pv.issue = nil, err.Error()
				return
			}
			pv.binaryDiff = f.Binary
			old, after := editor.NewBuffer(f.Before), editor.NewBuffer(f.After)
			language := editor.LanguageFor(f.Path)
			old.SetLanguage(language)
			after.SetLanguage(language)
			layoutMode := editor.DiffUnified
			if s.prefs.DiffSplit {
				layoutMode = editor.DiffSplit
			}
			pv.diff = &editor.DiffState{Old: old, New: after, Font: ui.Font{Family: s.codeFontFamily(), Size: 13}, Layout: layoutMode, Wrap: true}
		})
	}()
}

func gitStatusPalette(p palette, status string) (bg, fg ui.Color) {
	switch strings.TrimSpace(status) {
	case "A", "?", "??":
		return p.SuccessSurface, p.Success
	case "D":
		return p.DangerSurface, p.Danger
	case "R", "C":
		return p.AccentSurface, p.Accent
	default:
		return p.WarningSurface, p.Warning
	}
}

func (s *desktop) diffPanel(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	ui.Row(c).Padding(7, 10).Gap(6).AlignItems(ui.Center).Shrink(0).
		BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		if pv.diffPath != "" {
			toolbarIconBtn(c, p, "changes-back", s.tr("Back to changes"), "", lucide.ChevronLeft(), false, false).
				OnClick(func() { pv.diff, pv.diffPath, pv.binaryDiff = nil, "", false })
			fileIconView(c, pv.diffPath, 14)
			ui.Text(c, pv.diffPath).Font(p.CodeFont).FontSize(11.5).FontWeight(550).TextColor(p.Text).
				Grow(1).SingleLine().Ellipsis("…").MinWidth(0)
			if p.Nebula {
				// Spec 5.7, 22-turn-changes-diff / 23-side-by-side-diff: inline Unified / Split segmented control
				ui.Row(c).Padding(2).Gap(2).Radius(8).Background(p.Surface).Border(1, p.BorderSubtle).Shrink(0).Children(func() {
					uBtn := ui.ButtonBase(c.Key("diff-mode-unified")).Label(s.tr("Unified diff")).
						Height(22).Padding(0, 7).Radius(6).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
					if !s.prefs.DiffSplit {
						uBtn.Background(p.SurfaceRaised).Border(1, p.BorderStrong)
					} else if uBtn.Hovered() {
						uBtn.Background(p.SurfaceHover)
					}
					uCol := p.TextMuted
					uW := 500
					if !s.prefs.DiffSplit {
						uCol = p.Text
						uW = 620
					}
					uBtn.Children(func() {
						ui.Text(c, s.tr("Unified")).FontSize(11).FontWeight(uW).TextColor(uCol).SingleLine()
					}).OnClick(func() { s.prefs.DiffSplit = false })

					sBtn := ui.ButtonBase(c.Key("diff-mode-split")).Label(s.tr("Split diff")).
						Height(22).Padding(0, 7).Radius(6).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
					if s.prefs.DiffSplit {
						sBtn.Background(p.SurfaceRaised).Border(1, p.BorderStrong)
					} else if sBtn.Hovered() {
						sBtn.Background(p.SurfaceHover)
					}
					sCol := p.TextMuted
					sW := 500
					if s.prefs.DiffSplit {
						sCol = p.Text
						sW = 620
					}
					sBtn.Children(func() {
						ui.Text(c, s.tr("Side by side")).FontSize(11).FontWeight(sW).TextColor(sCol).SingleLine()
					}).OnClick(func() { s.prefs.DiffSplit = true })
				})
			} else {
				diffIcon := lucide.Columns2()
				diffTip := s.tr("Split diff")
				if s.prefs.DiffSplit {
					diffIcon = lucide.AlignLeft()
					diffTip = s.tr("Unified diff")
				}
				toolbarIconBtn(c, p, "toggle-diff-layout", diffTip, "", diffIcon, s.prefs.DiffSplit, false).OnClick(func() {
					s.prefs.DiffSplit = !s.prefs.DiffSplit
				})
			}
		} else {
			var totalAdded, totalRemoved int
			for _, ch := range pv.changes {
				totalAdded += ch.Added
				totalRemoved += ch.Removed
			}
			ui.Row(c).Grow(1).MinWidth(0).AlignItems(ui.Center).Gap(7).Children(func() {
				ui.Text(c, fmt.Sprintf("%d %s", len(pv.changes), s.tr("changed files"))).FontSize(12).FontWeight(540).TextColor(p.TextMuted).SingleLine()
				renderDiffDeltaPair(c, p, totalAdded, totalRemoved, 11.5, 560)
			})
		}
		toolbarIconBtn(c, p, "refresh-changes", s.tr("Refresh"), "", lucide.RefreshCw(), false, pv.listingChanges).
			OnClick(func() { s.loadChanges(false) })
	})

	if pv.binaryDiff {
		display.Empty(c, display.EmptyProps{
			Icon:  lucide.FileDiff(),
			Title: s.tr("Binary file changed."),
		})
		return
	}
	if pv.diff != nil {
		if s.prefs.DiffSplit {
			pv.diff.Layout = editor.DiffSplit
			if p.Nebula {
				// Spec 5.7, 23-side-by-side-diff: Baseline vs Worktree header bar
				ui.Row(c).FillWidth().Height(26).Background(p.Surface).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Shrink(0).Children(func() {
					baseLbl := s.tr("Baseline")
					if t.BaseCommit != "" {
						baseLbl += " · " + t.BaseCommit[:min(7, len(t.BaseCommit))]
					}
					ui.Row(c).Grow(1).Basis(0).Padding(0, 12).AlignItems(ui.Center).
						BorderWidth(0, 1, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
						ui.Text(c, baseLbl).Font(p.CodeFont).FontSize(11).FontWeight(560).TextColor(p.TextSubtle).SingleLine()
					})
					rightDiffLbl := s.tr("Current")
					if showsWorktreeContext(t, s.projectFor(t.ProjectID)) {
						rightDiffLbl = s.tr("Worktree")
					}
					ui.Row(c).Grow(1).Basis(0).Padding(0, 12).AlignItems(ui.Center).Children(func() {
						ui.Text(c, rightDiffLbl).Font(p.CodeFont).FontSize(11).FontWeight(560).TextColor(p.Accent).SingleLine()
					})
				})
			}
		} else {
			pv.diff.Layout = editor.DiffUnified
		}
		pv.diff.Font.Family = p.CodeFont
		pv.diff.Theme = p.editorTheme(c.Theme())
		editor.DiffView(c.Key(pv.diffPath), pv.diff).Grow(1).FillWidth().MinHeight(0)
		return
	}
	if pv.diffPath == "" {
		if !t.HasGitBaseline() {
			if p.Nebula {
				nebulaEmptyState(c, p, lucide.Folder(), s.tr("Plain folder mode"),
					s.tr("This directory does not have a Git baseline yet. Files and terminal work directly in the folder."), "", nil)
			} else {
				display.Empty(c, display.EmptyProps{
					Icon:        lucide.Folder(),
					Title:       s.tr("Plain folder mode"),
					Description: s.tr("This directory does not have a Git baseline yet. Files and terminal work directly in the folder."),
				})
			}
			return
		}
		if len(pv.changes) == 0 && !pv.listingChanges {
			cleanDesc := s.tr("Modified files in this session will appear here.")
			if showsWorktreeContext(t, s.projectFor(t.ProjectID)) {
				cleanDesc = s.tr("Modified files in this session's worktree will appear here.")
			}
			if p.Nebula {
				nebulaEmptyState(c, p, lucide.CircleCheck(), s.tr("Working tree clean"),
					cleanDesc, "", nil)
			} else {
				display.Empty(c, display.EmptyProps{
					Icon:        lucide.CircleCheck(),
					Title:       s.tr("Working tree clean"),
					Description: cleanDesc,
				})
			}
			return
		}
		ui.List(c.Key("changes-list"), &pv.changeList, len(pv.changes), func(i int) {
			change := pv.changes[i]
			base := path.Base(change.Path)
			dir := path.Dir(change.Path)
			row := ui.ButtonBase(c.Key(change.Path)).Label(change.Path).FillWidth().MinHeight(38).Padding(5, 10).
				Justify(ui.Start).Radius(7).Gap(8).Cursor(ui.CursorPointer).Transition(p.Transition)
			if row.Hovered() {
				row.Background(p.SidebarRowHover)
			}
			row.Children(func() {
				stBg, stFg := gitStatusPalette(p, change.Status)
				stTxt := strings.TrimSpace(change.Status)
				if stTxt == "" {
					stTxt = "M"
				}
				ui.Box(c).MinWidth(18).Height(18).Padding(0, 4).Radius(5).Center().Shrink(0).
					Background(stBg).Border(1, stFg.Alpha(0.24)).Children(func() {
					ui.Text(c, stTxt).Font(p.CodeFont).FontSize(10).FontWeight(680).TextColor(stFg).SingleLine()
				})
				fileIconView(c, change.Path, 15)
				ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
					ui.Text(c, base).FontSize(12.5).FontWeight(540).TextColor(p.Text).SingleLine().Ellipsis("…")
					if dir != "." && dir != "" {
						ui.Text(c, dir).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
					}
				})
				if change.Binary {
					ui.Text(c, s.tr("Binary")).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
				} else {
					renderDiffDeltaPair(c, p, change.Added, change.Removed, 11, 560)
				}
			}).OnClick(func() { s.openDiff(t.ID, change.Path) })
		}).Grow(1).MinHeight(0).Padding(4, 8, 10, 8).Gap(2)
	}
}

func (s *desktop) runPanel(c *ui.Context, p palette, t domain.Thread) {
	ui.Scroll(c).Grow(1).MinHeight(0).Padding(10, 12).Children(func() {
		ui.Column(c).Gap(8).FillWidth().Children(func() {
			count := 0
			for _, r := range s.snapshot.Runs {
				if r.ThreadID != t.ID {
					continue
				}
				runItem := r
				count++
				ui.Column(c.Key(runItem.ID)).Gap(6).Padding(10, 12).Radius(10).
					Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
					name := s.tr("Agent turn")
					switch runItem.Kind {
					case "check":
						name = s.tr("Verification command")
					case "browser":
						name = s.tr("Browser check")
					case "review":
						name = s.tr("Claude review")
					}
					ui.Row(c).Gap(7).AlignItems(ui.Center).Children(func() {
						switch runItem.Kind {
						case "check":
							ui.Icon(c, lucide.Terminal()).FontSize(14).TextColor(p.IconMuted).Shrink(0)
						case "browser":
							runtimeLogo(c, "chrome", 14)
						case "review":
							runtimeLogo(c, "claude", 14)
						default:
							runtimeLogo(c, t.Runtime, 14)
						}
						ui.Text(c, name).FontSize(12.5).FontWeight(600).TextColor(p.Text).Grow(1).MinWidth(0).SingleLine()
						ui.Text(c, runItem.CreatedAt.Local().Format("15:04")).Font(p.CodeFont).FontFeatures("tnum").
							FontSize(11).TextColor(p.TextSubtle).Shrink(0)
					})
					ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
						display.Tag(c, s.state(runItem.State), display.TagProps{
							Color: s.stateTagColor(runItem.State),
							Size:  ltheme.Small,
							Round: true,
						})
						if runItem.ArtifactID != "" {
							ui.Text(c, runItem.ArtifactID[:min(12, len(runItem.ArtifactID))]).Font(p.CodeFont).
								FontSize(10.5).TextColor(p.TextSubtle).Padding(2, 6).Radius(5).Background(p.Surface).Selectable()
						}
					})
					if runItem.Detail != "" {
						ui.Text(c, runItem.Detail).FontSize(12).LineHeight(1.45).Selectable().TextColor(p.TextMuted)
					}
					if runItem.State == domain.Queued {
						lobeBtn(c, p, "withdraw-"+runItem.ID, s.tr("Withdraw"), btnOpts{
							Variant: action.Text,
							Size:    ltheme.Small,
							Danger:  true,
						}).AlignSelf(ui.Start).OnClick(func() { s.changeRun("run.cancel", runItem.ID) })
					}
				})
			}
			if count == 0 {
				display.Empty(c, display.EmptyProps{
					Icon:  lucide.Activity(),
					Title: s.tr("No runs yet."),
				})
			}
		})
	})
}

func (s *desktop) checkBar(c *ui.Context, p palette, t domain.Thread) {
	pv := s.panel(t.ID)
	ui.Column(c.Key("checks-"+t.ID)).Gap(10).Grow(1).MinHeight(0).Padding(10, 14).Children(func() {
		if t.TaskID != "" {
			feedback.Alert(c, s.tr("This task runs its saved verification command automatically."), feedback.AlertProps{
				Type:    feedback.Info,
				Variant: feedback.Soft,
			})
		} else {
			ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Children(func() {
					field.Input(c.Key("check-input"), &pv.check, field.InputProps{
						Placeholder: "go test ./...",
						Prefix:      lucide.Terminal(),
						Variant:     field.InputOutlined,
						Size:        ltheme.Middle,
					}).Label(s.tr("Verification command")).Font(p.CodeFont)
				})
				lobeBtn(c, p, "run-check", s.tr("Run check"), btnOpts{
					Variant:  action.Primary,
					Size:     ltheme.Middle,
					Icon:     lucide.Play(),
					Disabled: len(pv.check) > app.MaxInput || strings.TrimSpace(pv.check) == "" || !s.connected,
				}).OnClick(func() {
					command := pv.check
					s.call("run.check", app.TextParams{ThreadID: t.ID, Text: command}, nil, func(err error) {
						if err == nil && pv.check == command {
							pv.check = ""
						}
					})
				})
			})
		}

		// Recent verification checks in this session
		ui.Scroll(c.Key("recent-checks")).Grow(1).MinHeight(0).FillWidth().Children(func() {
			ui.Column(c).Gap(6).FillWidth().Children(func() {
				shown := 0
				for _, r := range s.snapshot.Runs {
					if r.ThreadID != t.ID || r.Kind != "check" {
						continue
					}
					shown++
					ui.Row(c.Key("chk-"+r.ID)).Padding(7, 10).Gap(8).Radius(8).AlignItems(ui.Center).
						Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
						display.Tag(c, s.state(r.State), display.TagProps{
							Color: s.stateTagColor(r.State),
							Size:  ltheme.Small,
							Round: true,
						})
						cmdText := r.Input
						if cmdText == "" {
							cmdText = r.Detail
						}
						ui.Text(c, cmdText).Font(p.CodeFont).FontSize(12).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						ui.Text(c, r.CreatedAt.Local().Format("15:04")).Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle).Shrink(0)
					})
				}
				if shown == 0 {
					ui.Text(c, s.tr("Run a verification command to record exit code, output, and code snapshot.")).
						FontSize(12).TextColor(p.TextSubtle)
				}
			})
		})
	})
}
