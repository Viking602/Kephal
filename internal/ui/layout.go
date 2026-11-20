package ui

import (
	"cmp"
	"fmt"
	"slices"
	"strings"
	"time"

	"akivli/internal/app"
	"akivli/internal/domain"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/layout"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/nav"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

func (s *desktop) view(c *ui.Context) {
	_, p := s.applyTheme(c)
	t, found := s.current()
	width, _ := c.Size()
	narrow := width < 840

	if c.Shortcut(ui.Cmd, ui.KeyK) {
		if s.paletteOpen {
			s.paletteOpen = false
		} else {
			s.openPalette()
		}
	}
	if c.Shortcut(ui.Cmd, ui.KeyB) && !narrow {
		s.prefs.SidebarHidden = !s.prefs.SidebarHidden
	}
	if c.Shortcut(ui.Cmd, ui.KeyJ) && found {
		s.toggleTerminal(t)
	}
	if c.Shortcut(ui.Cmd, ui.KeyBackslash) && found && !narrow {
		s.prefs.ShowWorkspace = !s.prefs.ShowWorkspace
		if s.prefs.ShowWorkspace {
			s.refreshPanel()
		}
	}
	if c.Shortcut(ui.Cmd, ui.KeyN) && s.connected && s.project != "" {
		s.openNew()
	}
	if c.Shortcut(ui.Cmd, ui.KeyComma) {
		if s.settings {
			s.settings = false
		} else {
			s.openSettings(-1, "")
		}
	}
	if s.settings && !s.paletteOpen && !s.picker.open && !s.needsConfirm && !s.handoff.open && !s.reviewOpen && c.Shortcut(0, ui.KeyEscape) {
		s.settings = false
	} else if s.composingNew && !s.settings && !s.paletteOpen && !s.picker.open && !s.needsConfirm && !s.newModelPopOpen && !s.newEffortPopOpen && !s.newSpeedPopOpen && !s.newProjectMenuOpen && found && c.Shortcut(0, ui.KeyEscape) {
		s.composingNew = false
	} else if found && !s.settings && !s.composingNew && !s.paletteOpen && !s.picker.open && s.sessions[t.ID] != nil && s.sessions[t.ID].editingQueueID != "" && c.Shortcut(0, ui.KeyEscape) {
		s.cancelEditQueued(s.sessions[t.ID])
	}
	if c.Shortcut(ui.Cmd, ui.KeyE) && found && !s.settings && !s.composingNew {
		s.setSettled(t.ID, !s.isSettled(t.ID))
	}

	ui.Column(c).Fill().Background(p.Canvas).TextColor(p.Text).Children(func() {
		if s.settings {
			s.settingsView(c, p, narrow)
		} else if narrow {
			s.header(c, p, t, found, true)
			s.noticeBar(c, p)
			s.compactLayout(c, p, t, found)
		} else if s.prefs.SidebarHidden {
			s.mainArea(c, p, t, found, false)
		} else {
			ui.Split(c.Key("shell"), &s.prefs.Sidebar, func() {
				s.sidebar(c, p, false)
			}, func() {
				s.mainArea(c, p, t, found, true)
			}).Grow(1).MinHeight(0)
		}
		s.dialogs(c, p)
		s.commandPalette(c, p)
		s.handoffDialog(c, p)
		s.reviewDialog(c, p)
	})
	s.persistLayout()
}

func (s *desktop) mainArea(c *ui.Context, p palette, t domain.Thread, found, withSidebar bool) {
	width, _ := c.Size()
	showOverview := width >= 1080 && !s.prefs.ShowWorkspace && !s.prefs.HideOverview && (found || (s.composingNew && s.project != ""))
	// On active threads below ultrawide screens, dock the overview card in a clean right gutter
	// so it never covers right-aligned user message bubbles.
	dockOverview := showOverview && !s.composingNew && width < 1560

	ui.Column(c).Fill().MinWidth(0).MinHeight(0).Background(p.Canvas).Children(func() {
		s.header(c, p, t, found, !withSidebar)
		s.noticeBar(c, p)

		ui.Column(c).Grow(1).FillWidth().MinWidth(0).MinHeight(0).Children(func() {
			if s.composingNew {
				s.newSessionCanvas(c, p)
			} else {
				topWorkArea := func() {
					if s.prefs.ShowWorkspace && found {
						ui.SplitPercent(c.Key("workspace-split"), &s.prefs.Main,
							func() { s.conversation(c, p, t, true) },
							func() { s.workspace(c, p, t) },
						).Grow(1).MinHeight(0).Fill()
					} else if dockOverview {
						ui.Row(c).Grow(1).Fill().MinWidth(0).MinHeight(0).AlignItems(ui.Stretch).Children(func() {
							ui.Column(c).Grow(1).MinWidth(0).MinHeight(0).Children(func() {
								s.conversation(c, p, t, found)
							})
							ui.Column(c).Width(268).Shrink(0).Padding(14, 16, 14, 0).Children(func() {
								s.floatingOverviewCard(c, p, t, found, false)
							})
						})
					} else {
						s.conversation(c, p, t, found)
					}
				}
				if s.prefs.ShowChecks && found {
					ui.SplitVerticalPercent(c.Key("terminal-split"), &s.prefs.TerminalSplit,
						topWorkArea,
						func() { s.bottom(c, p, t, false) },
					).Grow(1).MinHeight(0).Fill()
				} else {
					topWorkArea()
				}
			}

			// Floating top-right environment & git overview card (New Session or ultrawide screens)
			if showOverview && !dockOverview {
				s.floatingOverviewCard(c, p, t, found, true)
			}
		})
	})
}

func (s *desktop) floatingOverviewCard(c *ui.Context, p palette, t domain.Thread, found, floating bool) {
	var proj domain.Project
	var branch, dirPath string
	var changeCount int
	if s.composingNew {
		proj = s.projectFor(s.project)
		branch = proj.Branch
		dirPath = proj.Path
	} else if found {
		proj = s.projectFor(t.ProjectID)
		branch = t.Branch
		if branch == "" {
			branch = proj.Branch
		}
		dirPath = t.Worktree
		if dirPath == "" {
			dirPath = proj.Path
		}
		if pv := s.panels[t.ID]; pv != nil {
			changeCount = len(pv.changes)
		}
	}
	if proj.ID == "" {
		return
	}

	rowBtn := func(key, label string, icon *ui.SVG, trailing func(), onClick func()) {
		b := ui.ButtonBase(c.Key(key)).Label(label).FillWidth().Height(30).Padding(0, 10).Gap(8).
			Radius(7).AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
		if b.Hovered() {
			b.Background(p.SurfaceHover)
		}
		b.Children(func() {
			ui.Icon(c, icon).FontSize(13.5).TextColor(p.IconMuted).Shrink(0)
			ui.Text(c, label).FontSize(12.5).FontWeight(480).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
			if trailing != nil {
				trailing()
			}
		}).OnClick(onClick)
	}

	card := ui.Column(c.Key("floating-overview-card")).Width(252).
		Padding(6).Gap(2).Radius(12).Background(p.SurfaceRaised).Border(1, p.BorderSubtle).
		Shadow(0, 6, 20, 0, p.Shadow)
	if floating {
		card.Absolute().Top(14).Right(16)
	}
	card.Children(func() {
		// Row 1: Host machine + copy/open folder icon
		ui.Row(c).FillWidth().Height(30).Padding(0, 6, 0, 10).Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Icon(c, lucide.Laptop()).FontSize(13.5).TextColor(p.IconMuted).Shrink(0)
			ui.Text(c, s.displayHostName()).FontSize(12.5).FontWeight(520).TextColor(p.Text).
				SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
			if dirPath != "" {
				cp := ui.ButtonBase(c.Key("ov-copy-dir")).Label(s.tr("Copy worktree path")).
					Size(24, 24).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
				if cp.Hovered() {
					cp.Background(p.SurfaceHover)
				}
				cp.Children(func() {
					ui.Icon(c, lucide.Folder()).FontSize(13).TextColor(p.IconMuted)
				}).OnClick(func() { c.WriteClipboard(dirPath) })
				overlay.Tooltip(c, cp, dirPath, overlay.TooltipProps{})
			}
		})

		// Row 2: Open files / workspace
		if found && !s.composingNew {
			rowBtn("ov-open-files", s.tr("Browse workspace files"), lucide.FolderOpen(), nil, func() {
				s.openWorkspaceTab(0)
			})
			rowBtn("ov-open-terminal", s.tr("Open terminal"), lucide.Plus(), nil, func() {
				s.toggleTerminal(t)
			})
		} else {
			rowBtn("ov-switch-project", proj.Name, lucide.FolderOpen(), func() {
				ui.Icon(c, lucide.ChevronDown()).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
			}, s.pickProject)
		}

		// Divider
		ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle).Margin(4, 6, 4, 6)

		// Bottom Git / Plain folder section
		if proj.HasGitBaseline() {
			ui.Row(c).FillWidth().Height(30).Padding(0, 10).Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, lucide.GitBranch()).FontSize(13.5).TextColor(p.IconMuted).Shrink(0)
				lbl := branch
				if lbl == "" {
					lbl = "HEAD"
				}
				ui.Text(c, lbl).Font("monospace").FontSize(12).FontWeight(500).TextColor(p.Text).
					SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
			})

			if found && !s.composingNew {
				rowBtn("ov-refresh-changes", s.tr("Refresh changes"), lucide.RefreshCw(), nil, func() {
					s.loadChanges(true)
				})
				rowBtn("ov-view-diff", s.tr("Changes"), lucide.FileDiff(), func() {
					if changeCount > 0 {
						ui.Text(c, fmt.Sprintf("+%d", changeCount)).Font("monospace").FontFeatures("tnum").
							FontSize(11.5).FontWeight(600).TextColor(p.Success).SingleLine().Shrink(0)
					} else {
						ui.Text(c, "0").Font("monospace").FontFeatures("tnum").
							FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
					}
				}, func() {
					s.openWorkspaceTab(1)
				})
			}
		} else {
			ui.Row(c).FillWidth().Height(30).Padding(0, 10).Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, lucide.Folder()).FontSize(13.5).TextColor(p.IconMuted).Shrink(0)
				ui.Text(c, s.tr("Plain folder mode")).FontSize(12).TextColor(p.TextMuted).SingleLine().Grow(1)
			})
		}
	})
}

func (s *desktop) noticeBar(c *ui.Context, p palette) {
	if s.notice == "" {
		return
	}
	ui.Row(c).FillWidth().MinWidth(0).Padding(8, 16).Background(p.Canvas).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		closed := false
		feedback.Alert(c, s.notice, feedback.AlertProps{
			Type:       feedback.Warning,
			Variant:    feedback.Soft,
			Selectable: true,
			Closed:     &closed,
		}).Grow(1).MinWidth(0)
		if closed {
			s.notice = ""
		}
	})
}

func (s *desktop) header(c *ui.Context, p palette, t domain.Thread, found, fullWidth bool) {
	bar := c.TitleBar()
	headerH := max(bar.Height, 44)
	leftPad := float32(16)
	if fullWidth && bar.Left > 0 {
		leftPad = max(leftPad, bar.Left+12)
	}
	rightPad := float32(14)
	if bar.Right > 0 {
		rightPad = max(rightPad, bar.Right+10)
	}

	ui.Row(c).Height(headerH).Padding(0, rightPad, 0, leftPad).Gap(8).AlignItems(ui.Center).Shrink(0).
		Background(p.Toolbar).BorderWidth(0, 0, 1, 0).BorderColor(p.ToolbarBorder).DragWindow().Children(func() {
		if fullWidth && s.prefs.SidebarHidden {
			sidebarIconBtn(c, p, "expand-sidebar", s.tr("Show sidebar"), "mod+b", lucide.PanelLeft(), false, false).
				OnClick(func() { s.prefs.SidebarHidden = false })
		}
		if s.composingNew {
			proj := s.projectFor(s.project)
			if proj.Name != "" {
				projectBadge(c, proj, p.Dark, 18)
				ui.Text(c, proj.Name).FontSize(13).FontWeight(500).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(160)
				ui.Text(c, "/").FontSize(12.5).TextColor(p.TextSubtle).SingleLine()
			}
			ui.Text(c, s.tr("New session")).FontSize(13).FontWeight(600).TextColor(p.Text).SingleLine()
		} else if found {
			proj := s.projectFor(t.ProjectID)
			projectBadge(c, proj, p.Dark, 18)
			ui.Text(c, proj.Name).FontSize(13).FontWeight(500).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(160)
			ui.Text(c, "/").FontSize(12.5).TextColor(p.TextSubtle).SingleLine()
			ui.Text(c, t.Title).FontSize(13).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)

			if t.TaskID != "" {
				display.Tag(c, s.tr("Worker"), display.TagProps{
					Color: display.TagInfo,
					Size:  ltheme.Small,
					Round: true,
				})
			}
		} else {
			ui.Text(c, s.tr("Local workbench")).FontSize(13).FontWeight(600).TextColor(p.Text)
		}

		ui.Spacer(c)

		if found && !s.composingNew {
			state := s.threadState(t.ID)
			switch state {
			case domain.NeedsReconcile:
				statusPill(c, s.state(state), p.Warning, p.WarningSurface, false)
			case domain.Failed:
				statusPill(c, s.state(state), p.Danger, p.DangerSurface, false)
			}
		}

		width, _ := c.Size()
		narrow := width < 840
		if !narrow && (found || (s.composingNew && s.project != "")) {
			ui.Row(c).Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
				// 1. Floating overview card toggle
				if width >= 1040 {
					ovActive := !s.prefs.ShowWorkspace && !s.prefs.HideOverview
					sidebarIconBtn(c, p, "toggle-overview", s.tr("Workspace overview"), "", lucide.LayoutList(), ovActive, false).
						OnClick(func() {
							if s.prefs.ShowWorkspace {
								s.prefs.ShowWorkspace = false
								s.prefs.HideOverview = false
							} else {
								s.prefs.HideOverview = !s.prefs.HideOverview
							}
						})
				}
				if found && !s.composingNew {
					// 2. Bottom terminal drawer toggle
					sidebarIconBtn(c, p, "show-checks", s.tr("Toggle terminal drawer"), "mod+j", lucide.PanelBottom(), s.prefs.ShowChecks, false).
						OnClick(func() { s.toggleTerminal(t) })
					// 3. Right workspace / diff split panel toggle
					sidebarIconBtn(c, p, "toggle-workspace", s.tr("Toggle workspace panel"), "mod+\\", lucide.PanelRight(), s.prefs.ShowWorkspace, false).
						OnClick(func() {
							s.prefs.ShowWorkspace = !s.prefs.ShowWorkspace
							if s.prefs.ShowWorkspace {
								s.refreshPanel()
							}
						})
				}
			})
		}
		if narrow && s.narrowPage != 0 {
			sidebarIconBtn(c, p, "settings-button", s.tr("Settings"), "mod+,", lucide.Settings(), false, false).
				OnClick(func() { s.openSettings(-1, "") })
		}
	})
}

func (s *desktop) compactLayout(c *ui.Context, p palette, t domain.Thread, found bool) {
	ui.Row(c).Padding(8, 14).Background(p.Toolbar).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		nav.Tabs(c.Key("compact-tabs"), &s.narrowPage, nav.TabsProps{
			Variant: nav.TabsRounded,
			Size:    ltheme.Small,
			Items: []nav.TabItem{
				{Label: s.tr("Projects"), Icon: lucide.Folder()},
				{Label: s.tr("Conversation"), Icon: lucide.Sparkles()},
				{Label: s.tr("Workspace"), Icon: lucide.PanelRight()},
			},
		}, nil)
	})
	switch s.narrowPage {
	case 0:
		s.sidebar(c, p, true)
	case 1:
		if s.composingNew {
			s.newSessionCanvas(c, p)
		} else {
			s.conversation(c, p, t, found)
		}
	default:
		if found && !s.composingNew {
			ui.Column(c).Grow(1).MinHeight(0).Children(func() {
				s.workspace(c, p, t)
				s.bottom(c, p, t, true)
			})
		} else {
			s.empty(c, p, s.tr("Choose a session"), s.tr("Files and changes are tied to a session's worktree."), "", nil)
		}
	}
}

func (s *desktop) projectFor(id string) domain.Project {
	for _, pr := range s.snapshot.Projects {
		if pr.ID == id {
			return pr
		}
	}
	return domain.Project{}
}

func (s *desktop) sidebar(c *ui.Context, p palette, compact bool) {
	bar := c.TitleBar()
	headerH := max(bar.Height, 44)
	leftPad := float32(12)
	if !compact && bar.Left > 0 {
		leftPad = max(leftPad, bar.Left+10)
	}

	openNewSession := func() {
		if len(s.snapshot.Projects) == 0 {
			s.pickProject()
			return
		}
		targetProj := ""
		if ids := s.activeFilterProjectIDs(); len(ids) > 0 {
			targetProj = ids[0]
		}
		if targetProj == "" {
			if cur := s.projectFor(s.project); cur.ID != "" && !cur.Archived {
				targetProj = cur.ID
			}
		}
		if targetProj == "" {
			if vis := s.sortedVisibleProjects(); len(vis) > 0 {
				targetProj = vis[0].ID
			} else {
				targetProj = s.snapshot.Projects[0].ID
			}
		}
		s.openNewFor(targetProj)
	}

	ui.Column(c).Fill().MinHeight(0).Background(p.Sidebar).BorderWidth(0, 1, 0, 0).BorderColor(p.SidebarBorder).Children(func() {
		if !compact {
			hdr := ui.Row(c).Height(headerH).Padding(0, 8, 0, leftPad).Gap(6).AlignItems(ui.Center).Shrink(0).DragWindow()
			if bar.Left == 0 {
				hdr.BorderWidth(0, 0, 1, 0).BorderColor(p.SidebarBorder)
			}
			hdr.Children(func() {
				if bar.Left > 0 {
					// macOS T3 Code titlebar: [traffic lights] [|] Akivli   ← →
					sidebarIconBtn(c, p, "collapse-sidebar", s.tr("Hide sidebar"), "mod+b", lucide.PanelLeft(), false, false).
						OnClick(func() { s.prefs.SidebarHidden = true })
					ui.Text(c, "Akivli").FontSize(13.5).FontWeight(700).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
					ui.Spacer(c)
					ui.Row(c).Gap(1).AlignItems(ui.Center).Shrink(0).Children(func() {
						sidebarIconBtn(c, p, "nav-back", s.tr("Back"), "", lucide.ArrowLeft(), false, !s.canNavBack()).
							OnClick(s.navBack)
						sidebarIconBtn(c, p, "nav-forward", s.tr("Forward"), "", lucide.ArrowRight(), false, !s.canNavForward()).
							OnClick(s.navForward)
					})
				} else {
					ui.Text(c, "Akivli").FontSize(13.5).FontWeight(700).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
					ui.Spacer(c)
					ui.Row(c).Gap(2).AlignItems(ui.Center).Shrink(0).Children(func() {
						sidebarIconBtn(c, p, "nav-back", s.tr("Back"), "", lucide.ArrowLeft(), false, !s.canNavBack()).
							OnClick(s.navBack)
						sidebarIconBtn(c, p, "nav-forward", s.tr("Forward"), "", lucide.ArrowRight(), false, !s.canNavForward()).
							OnClick(s.navForward)
						sidebarIconBtn(c, p, "collapse-sidebar", s.tr("Hide sidebar"), "mod+b", lucide.PanelLeft(), false, false).
							OnClick(func() { s.prefs.SidebarHidden = true })
					})
				}
			})
		}

		// Quiet borderless Search + compact Filter / Add Project / New Session row (T3 Code Sidebar V2)
		searchPadTop := float32(6)
		if !compact && bar.Left > 0 {
			searchPadTop = 2
		}
		ui.Column(c).Padding(searchPadTop, 8, 6, 8).Gap(6).Shrink(0).Children(func() {
			ui.Row(c).Height(30).Gap(4).AlignItems(ui.Center).Children(func() {
				searchRow := ui.Row(c).Grow(1).MinWidth(0).Height(28).Padding(0, 6).Gap(6).Radius(7).
					AlignItems(ui.Center).Transition(uiButtonTransition)
				if searchRow.FocusWithin() {
					searchRow.Background(p.SurfaceRaised).Border(1, p.Border)
				} else if searchRow.Hovered() {
					searchRow.Background(p.SidebarRowHover)
				}
				searchRow.Children(func() {
					ui.Icon(c, lucide.Search()).FontSize(13.5).TextColor(p.IconMuted).Shrink(0)
					in := ui.TextInputBase(c.Key("search-sessions"), &s.search).
						Placeholder(s.tr("Search")).PlaceholderColor(p.TextSubtle).
						Label(s.tr("Search sessions")).Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false)
					if s.searchFocus {
						s.searchFocus = false
						in.Focus()
					}
					if s.search != "" {
						clr := ui.ButtonBase(c.Key("clear-search")).Label(s.tr("Clear search")).
							Size(18, 18).Radius(9).Center().Shrink(0).Cursor(ui.CursorPointer)
						if clr.Hovered() {
							clr.Background(p.SurfaceHover)
						}
						clr.Children(func() { ui.Icon(c, lucide.X()).FontSize(11.5).TextColor(p.TextMuted) }).
							OnClick(func() { s.search = ""; s.searchFocus = true })
					}
				})

				ui.Row(c).Gap(2).AlignItems(ui.Center).Shrink(0).Children(func() {
					if len(s.snapshot.Projects) > 0 {
						s.sidebarProjectFilterPopover(c, p)
						sidebarIconBtn(c, p, "add-project", s.tr("Add project"), "", lucide.FolderPlus(), false, !s.connected).
							OnClick(s.pickProject)
					} else {
						sidebarIconBtn(c, p, "add-project", s.tr("Open project"), "", lucide.FolderPlus(), false, !s.connected).
							OnClick(s.pickProject)
					}
					sidebarIconBtn(c, p, "new-session", s.tr("New session"), "mod+n", lucide.SquarePen(), s.composingNew, !s.connected || len(s.snapshot.Projects) == 0).
						OnClick(openNewSession)
				})
			})
		})

		// Flat inbox thread cards
		query := strings.ToLower(strings.TrimSpace(s.search))
		now := c.Now()
		var activeThreads, settledThreads []domain.Thread
		if len(s.snapshot.Projects) > 0 {
			activeThreads, settledThreads = s.splitInboxThreads(query)
		}

		ui.Scroll(c).Grow(1).MinHeight(0).FillWidth().Children(func() {
			ui.Column(c).FillWidth().Padding(4, 10, 12, 10).Gap(6).Children(func() {
				if len(s.snapshot.Projects) == 0 {
					ui.Column(c).Padding(20, 14).Gap(10).Radius(12).AlignItems(ui.Center).
						Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
						ui.Box(c).Size(36, 36).Radius(10).Center().Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.24)).Children(func() {
							ui.Icon(c, lucide.FolderPlus()).FontSize(18).TextColor(p.Accent)
						})
						ui.Text(c, s.tr("No projects yet.")).FontSize(13).FontWeight(580).TextColor(p.Text)
						ui.Text(c, s.tr("Import a local folder or Git repository to start creating sessions.")).
							FontSize(12).LineHeight(1.45).TextColor(p.TextMuted).TextAlign(ui.Center)
						lobeBtn(c, p, "empty-add-project", s.tr("Open project"), btnOpts{
							Variant:  action.Primary,
							Size:     ltheme.Small,
							Icon:     lucide.FolderPlus(),
							Disabled: !s.connected,
						}).OnClick(s.pickProject)
					})
					return
				}

				if len(activeThreads) == 0 && len(settledThreads) == 0 {
					if query != "" || len(s.activeFilterProjectIDs()) > 0 || s.filterActiveOnly {
						display.Empty(c, display.EmptyProps{
							Icon:  lucide.Search(),
							Title: s.tr("No matching sessions."),
							Action: func() {
								if len(s.activeFilterProjectIDs()) > 0 || s.filterActiveOnly || s.search != "" {
									lobeBtn(c, p, "reset-filters", s.tr("Clear filters"), btnOpts{
										Variant: action.Default,
										Size:    ltheme.Small,
									}).OnClick(func() {
										s.search, s.filterActiveOnly = "", false
										s.clearProjectFilter()
									})
								}
							},
						})
					} else {
						display.Empty(c, display.EmptyProps{
							Icon:        lucide.SquarePen(),
							Title:       s.tr("No sessions yet"),
							Description: s.tr("Create a session in the selected project to start working."),
							Action: func() {
								lobeBtn(c, p, "empty-new-session", s.tr("New session"), btnOpts{
									Variant:  action.Primary,
									Size:     ltheme.Small,
									Icon:     lucide.SquarePen(),
									Disabled: !s.connected,
								}).OnClick(func() { s.openNewFor(s.snapshot.Projects[0].ID) })
							},
						})
					}
					return
				}

				for _, thread := range activeThreads {
					s.sessionCard(c, p, thread, now)
				}
			})
		})

		// Docked Settled section pinned at the bottom of the sidebar, right above Settings
		if len(settledThreads) > 0 {
			s.settledSection(c, p, settledThreads, query, now)
		}

		// Compact icon-strip sidebar footer (T3 Code style)
		ui.Row(c).Shrink(0).Height(40).BorderWidth(1, 0, 0, 0).BorderColor(p.SidebarBorder).
			Padding(0, 10).Gap(4).AlignItems(ui.Center).Children(func() {
			sidebarIconBtn(c, p, "settings-button", s.tr("Settings"), "mod+comma", lucide.Settings(), false, false).
				OnClick(func() { s.openSettings(-1, "") })
			sidebarIconBtn(c, p, "open-palette", s.tr("Command palette"), "mod+k", lucide.Command(), false, false).
				OnClick(s.openPalette)
			sidebarIconBtn(c, p, "open-usage-stats", s.tr("Usage & stats"), "", lucide.BarChart(), false, false).
				OnClick(func() { s.openSettings(4, "") })
		})
	})
}

func filterCheckIcon(checked bool) *ui.SVG {
	if checked {
		return lucide.Check()
	}
	return nil
}

// sidebarProjectFilterPopover renders T3 Code's searchable project scope filter:
// the trigger icon transforms into the selected project's icon (or stacked icons for multi-select),
// and each row exposes hover Project Settings (⚙) and Pin (📌) controls.
func (s *desktop) sidebarProjectFilterPopover(c *ui.Context, p palette) {
	selectedIDs := s.activeFilterProjectIDs()
	selectedProjects := make([]domain.Project, 0, len(selectedIDs))
	selectedNames := make([]string, 0, len(selectedIDs))
	for _, id := range selectedIDs {
		if pr := s.projectFor(id); pr.ID != "" {
			selectedProjects = append(selectedProjects, pr)
			selectedNames = append(selectedNames, pr.Name)
		}
	}

	tip := s.tr("Filter threads by project")
	if len(selectedNames) > 0 {
		tip += ": " + strings.Join(selectedNames, ", ")
	}
	if s.filterActiveOnly {
		tip += " · " + s.tr("Active only")
	}

	hasFilter := len(selectedProjects) > 0 || s.filterActiveOnly
	trigger := ui.ButtonBase(c.Key("sidebar-filter-menu")).Label(s.tr("Filter threads by project")).
		Size(26, 26).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
	switch {
	case s.filterMenuOpen:
		trigger.Background(p.SidebarRowSelected)
	case hasFilter:
		trigger.Background(p.AccentSurface)
	case trigger.Hovered():
		trigger.Background(p.SidebarRowHover)
	}
	trigger.Children(func() {
		if len(selectedProjects) >= 2 {
			ui.Row(c).AlignItems(ui.Center).Children(func() {
				projectBadge(c, selectedProjects[0], p.Dark, 14)
				ui.Box(c).Margin(0, 0, 0, -5).Radius(4).Border(1.5, p.Sidebar).Children(func() {
					projectBadge(c, selectedProjects[1], p.Dark, 14)
				})
			})
		} else if len(selectedProjects) == 1 {
			projectBadge(c, selectedProjects[0], p.Dark, 17)
		} else {
			icCol := p.IconMuted
			if hasFilter || s.filterMenuOpen || trigger.Hovered() {
				icCol = p.Text
			}
			if s.filterActiveOnly {
				icCol = p.Accent
			}
			ui.Icon(c, lucide.ListFilter()).FontSize(14.5).TextColor(icCol)
		}
		if s.filterActiveOnly {
			ui.Box(c).Absolute().Top(2).Right(2).Size(5.5, 5.5).Radius(3).Background(p.Accent).Border(1, p.Sidebar)
		}
	})
	overlay.Tooltip(c, trigger, tip, overlay.TooltipProps{})

	if trigger.Clicked() {
		s.filterMenuOpen = !s.filterMenuOpen
		if s.filterMenuOpen {
			s.projectFilterQuery = ""
			s.projectFilterFocus = true
		}
	}

	ui.PopoverBase(c.Key("sidebar-filter-pop"), trigger, &s.filterMenuOpen, func(panel ui.Element) {
		panel.AttachTo(trigger, ui.AnchorBottomStart, ui.AnchorTopStart).Margin(6, 0, 0, 0).AttachedOrigin()
		panel.Width(284).Radius(12).Background(p.SurfaceRaised).Border(1, p.Border).
			Shadow(0, 12, 34, 0, p.Shadow).Clip().TextColor(p.Text)

		panel.Children(func() {
			ui.Column(c).FillWidth().Children(func() {
				// Top search input (T3 Code ComboboxSearchInput)
				ui.Row(c).FillWidth().Height(38).Padding(0, 10).Gap(7).AlignItems(ui.Center).
					BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
					ui.Icon(c, lucide.Search()).FontSize(13.5).TextColor(p.IconMuted).Shrink(0)
					in := ui.TextInputBase(c.Key("sidebar-filter-search"), &s.projectFilterQuery).
						Placeholder(s.tr("Search projects…")).PlaceholderColor(p.TextSubtle).
						Label(s.tr("Search projects…")).Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false)
					if s.projectFilterFocus {
						s.projectFilterFocus = false
						in.Focus()
					}
					if s.projectFilterQuery != "" {
						clr := ui.ButtonBase(c.Key("sidebar-filter-clear-q")).Label(s.tr("Clear search")).
							Size(18, 18).Radius(9).Center().Shrink(0).Cursor(ui.CursorPointer)
						if clr.Hovered() {
							clr.Background(p.SurfaceHover)
						}
						clr.Children(func() { ui.Icon(c, lucide.X()).FontSize(11).TextColor(p.TextMuted) }).
							OnClick(func() { s.projectFilterQuery = ""; s.projectFilterFocus = true })
					}
				})

				// Scrollable project list (All projects + active projects sorted pinned-first)
				q := strings.ToLower(strings.TrimSpace(s.projectFilterQuery))
				visibleProjects := s.sortedVisibleProjects()
				var matched []domain.Project
				for _, pr := range visibleProjects {
					if q == "" || strings.Contains(strings.ToLower(pr.Name+" "+pr.Path), q) {
						matched = append(matched, pr)
					}
				}
				showAllRow := q == "" || strings.Contains(strings.ToLower(s.tr("All projects")+" all projects"), q)

				ui.Scroll(c.Key("sidebar-filter-list")).MaxHeight(272).FillWidth().Children(func() {
					ui.Column(c).FillWidth().Padding(5).Gap(1).Children(func() {
						if !showAllRow && len(matched) == 0 {
							ui.Row(c).FillWidth().Padding(18, 10).Center().Children(func() {
								ui.Text(c, s.tr("No matching projects.")).FontSize(12.5).TextColor(p.TextMuted)
							})
							return
						}

						if showAllRow {
							allSelected := len(selectedIDs) == 0
							allRow := ui.ButtonBase(c.Key("sidebar-filter-all")).Label(s.tr("All projects")).
								FillWidth().Height(32).Padding(0, 8).Gap(9).Radius(7).
								AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
							if allRow.Hovered() {
								allRow.Background(p.SurfaceHover)
							}
							allRow.Children(func() {
								ui.Box(c).Size(20, 20).Center().Shrink(0).Children(func() {
									ui.Icon(c, lucide.Folder()).FontSize(15).TextColor(p.IconMuted)
									if allSelected {
										ui.Box(c).Absolute().Bottom(-1).Right(-2).Size(10, 10).Radius(5).Center().
											Background(p.Accent).Border(1.5, p.SurfaceRaised).Children(func() {
											ui.Icon(c, lucide.Check()).FontSize(6.5).TextColor(p.AccentFg)
										})
									}
								})
								weight := 480
								if allSelected {
									weight = 580
								}
								ui.Text(c, s.tr("All projects")).FontSize(13).FontWeight(weight).TextColor(p.Text).SingleLine().Grow(1).MinWidth(0)
							}).OnClick(func() {
								s.clearProjectFilter()
								s.filterMenuOpen = false
							})
						}

						for _, pr := range matched {
							proj := pr
							isSelected := s.isProjectFiltered(proj.ID)
							actionClicked := false

							row := ui.ButtonBase(c.Key("sidebar-filter-proj-"+proj.ID)).Label(s.tr("Filter by project") + ": " + proj.Name).
								FillWidth().Height(32).Padding(0, 6, 0, 8).Gap(9).Radius(7).
								AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
							if row.Hovered() {
								row.Background(p.SurfaceHover)
							}
							row.Children(func() {
								ui.Box(c).Size(20, 20).Center().Shrink(0).Children(func() {
									projectBadge(c, proj, p.Dark, 18)
									if isSelected {
										ui.Box(c).Absolute().Bottom(-1).Right(-2).Size(10, 10).Radius(5).Center().
											Background(p.Accent).Border(1.5, p.SurfaceRaised).Children(func() {
											ui.Icon(c, lucide.Check()).FontSize(6.5).TextColor(p.AccentFg)
										})
									}
								})
								weight := 480
								if isSelected {
									weight = 580
								}
								ui.Text(c, proj.Name).FontSize(13).FontWeight(weight).TextColor(p.Text).
									SingleLine().Ellipsis("…").Grow(1).MinWidth(0)

								// Right ProjectRowActions (T3 Code exact layout: hover ⚙ Settings + far-right 📌 Pin)
								ui.Row(c).Gap(2).AlignItems(ui.Center).Shrink(0).Children(func() {
									if row.Hovered() {
										cfgBtn := ui.ButtonBase(c.Key("sidebar-filter-cfg-"+proj.ID)).Label(s.tr("Project settings") + ": " + proj.Name).
											Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer).Transition(uiButtonTransition)
										if cfgBtn.Hovered() {
											cfgBtn.Background(p.SidebarRowSelected)
										}
										cfgBtn.Children(func() {
											ui.Icon(c, lucide.Settings()).FontSize(13).TextColor(p.IconMuted)
										})
										overlay.Tooltip(c, cfgBtn, s.tr("Project settings"), overlay.TooltipProps{})
										if cfgBtn.Clicked() {
											actionClicked = true
											s.openProjectSettings(proj.ID)
										}
									}

									if proj.Pinned || row.Hovered() {
										pinTip := s.tr("Pin project")
										if proj.Pinned {
											pinTip = s.tr("Unpin project")
										}
										pinBtn := ui.ButtonBase(c.Key("sidebar-filter-pin-"+proj.ID)).Label(pinTip + ": " + proj.Name).
											Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer).Transition(uiButtonTransition)
										if pinBtn.Hovered() {
											pinBtn.Background(p.SidebarRowSelected)
										}
										pinCol := p.IconMuted
										if proj.Pinned {
											pinCol = p.Accent
										}
										pinBtn.Children(func() {
											ui.Icon(c, lucide.Pin()).FontSize(13).TextColor(pinCol)
										})
										overlay.Tooltip(c, pinBtn, pinTip, overlay.TooltipProps{})
										if pinBtn.Clicked() {
											actionClicked = true
											nextPinned := !proj.Pinned
											s.updateProject(app.ProjectUpdateParams{
												ProjectID: proj.ID,
												Pinned:    &nextPinned,
											})
										}
									} else {
										// Reserve far-right pin slot for crisp alignment across rows
										ui.Box(c).Size(22, 22).Shrink(0)
									}
								})
							})

							if row.Clicked() && !actionClicked {
								if c.Modifiers()&ui.Shift != 0 {
									s.toggleProjectFilterKey(proj.ID)
								} else {
									s.setSingleProjectFilter(proj.ID)
									s.filterMenuOpen = false
								}
							}
						}
					})
				})

				// Quiet footer strip: Active-only toggle + quick Project settings entry
				ui.Row(c).FillWidth().Height(36).Padding(0, 8).Gap(6).AlignItems(ui.Center).
					BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
					actBtn := ui.ButtonBase(c.Key("sidebar-filter-active-only")).Label(s.tr("Active only")).
						Height(24).Padding(0, 8).Gap(5).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
					if s.filterActiveOnly {
						actBtn.Background(p.AccentSurface)
					} else if actBtn.Hovered() {
						actBtn.Background(p.SurfaceHover)
					}
					actFg := p.TextMuted
					if s.filterActiveOnly {
						actFg = p.Accent
					}
					actBtn.Children(func() {
						if s.filterActiveOnly {
							ui.Icon(c, lucide.Check()).FontSize(12).TextColor(actFg).Shrink(0)
						} else {
							ui.Icon(c, lucide.Activity()).FontSize(12).TextColor(p.IconMuted).Shrink(0)
						}
						ui.Text(c, s.tr("Active only")).FontSize(11.5).FontWeight(520).TextColor(actFg).SingleLine()
					}).OnClick(func() {
						s.filterActiveOnly = !s.filterActiveOnly
					})

					ui.Spacer(c)

					manageBtn := ui.ButtonBase(c.Key("sidebar-filter-open-settings")).Label(s.tr("Project settings")).
						Height(24).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
					if manageBtn.Hovered() {
						manageBtn.Background(p.SurfaceHover)
					}
					manageBtn.Children(func() {
						ui.Icon(c, lucide.Settings()).FontSize(12).TextColor(p.IconMuted).Shrink(0)
						ui.Text(c, s.tr("Project settings")).FontSize(11.5).FontWeight(500).TextColor(p.TextMuted).SingleLine()
					}).OnClick(func() {
						targetID := ""
						if len(selectedIDs) > 0 {
							targetID = selectedIDs[0]
						} else if cur := s.projectFor(s.project); cur.ID != "" {
							targetID = cur.ID
						}
						s.openProjectSettings(targetID)
					})
				})
			})
		})
	})
}

func (s *desktop) filteredInboxThreads(query string) []domain.Thread {
	type item struct {
		thread domain.Thread
		at     time.Time
		order  int
	}
	filterIDs := s.activeFilterProjectIDs()
	var list []item
	for i, th := range s.snapshot.Threads {
		if len(filterIDs) > 0 && !slices.Contains(filterIDs, th.ProjectID) {
			continue
		}
		if s.filterActiveOnly {
			st := s.threadState(th.ID)
			if st != domain.Running && st != domain.Dispatching && st != domain.Cancelling && st != domain.NeedsReconcile {
				continue
			}
		}
		proj := s.projectFor(th.ProjectID)
		if query != "" {
			haystack := strings.ToLower(proj.Name + " " + th.Title + " " + th.Branch + " " + th.Model + " " + th.Runtime)
			if !strings.Contains(haystack, query) {
				continue
			}
		}
		list = append(list, item{thread: th, at: s.threadActivityTime(th.ID), order: i})
	}
	slices.SortStableFunc(list, func(a, b item) int {
		if !a.at.IsZero() && !b.at.IsZero() && !a.at.Equal(b.at) {
			if a.at.After(b.at) {
				return -1
			}
			return 1
		}
		if !a.at.IsZero() && b.at.IsZero() {
			return -1
		}
		if a.at.IsZero() && !b.at.IsZero() {
			return 1
		}
		return cmp.Compare(a.order, b.order)
	})
	out := make([]domain.Thread, len(list))
	for i, it := range list {
		out[i] = it.thread
	}
	return out
}

func (s *desktop) threadActivityTime(id string) time.Time {
	var latest time.Time
	for _, r := range s.snapshot.Runs {
		if r.ThreadID == id && r.CreatedAt.After(latest) {
			latest = r.CreatedAt
		}
	}
	return latest
}

func (s *desktop) formatRelativeTime(now, at time.Time) string {
	if at.IsZero() {
		return ""
	}
	d := now.Sub(at)
	if d < 0 {
		d = 0
	}
	switch {
	case d < time.Minute:
		return s.tr("just now")
	case d < time.Hour:
		mins := int(d / time.Minute)
		if s.prefs.Language == "en" {
			return fmt.Sprintf("%dm", mins)
		}
		return fmt.Sprintf("%d %s", mins, s.tr("min"))
	case d < 24*time.Hour:
		hrs := int(d / time.Hour)
		if s.prefs.Language == "en" {
			return fmt.Sprintf("%dh", hrs)
		}
		return fmt.Sprintf("%d %s", hrs, s.tr("hr"))
	default:
		days := int(d / (24 * time.Hour))
		if s.prefs.Language == "en" {
			return fmt.Sprintf("%dd", days)
		}
		return fmt.Sprintf("%d %s", days, s.tr("d"))
	}
}

func (s *desktop) splitInboxThreads(query string) (active, settled []domain.Thread) {
	all := s.filteredInboxThreads(query)
	for _, th := range all {
		if s.isSettled(th.ID) {
			settled = append(settled, th)
		} else {
			active = append(active, th)
		}
	}
	return active, settled
}

func (s *desktop) settledSection(c *ui.Context, p palette, items []domain.Thread, query string, now time.Time) {
	open := query != "" || !s.prefs.SettledCollapsed
	ui.Column(c.Key("settled-section")).Shrink(0).FillWidth().
		BorderWidth(1, 0, 0, 0).BorderColor(p.SidebarBorder).
		Padding(6, 10, 8, 10).Gap(4).Children(func() {
		hdr := ui.ButtonBase(c.Key("settled-toggle")).Label(s.tr("Settled")).FillWidth().Height(28).
			Padding(0, 6).Gap(6).Radius(7).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
		if hdr.Hovered() {
			hdr.Background(p.SidebarRowHover)
		}
		hdr.Children(func() {
			ui.Text(c, s.tr("Settled")).FontSize(12.5).FontWeight(500).TextColor(p.TextMuted).SingleLine()
			ui.Spacer(c)
			ui.Text(c, fmt.Sprint(len(items))).FontSize(12).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
			chev := lucide.ChevronRight()
			if open {
				chev = lucide.ChevronDown()
			}
			ui.Icon(c, chev).FontSize(14).TextColor(p.IconMuted).Shrink(0)
		}).OnClick(func() { s.prefs.SettledCollapsed = !s.prefs.SettledCollapsed })

		if open {
			ui.Scroll(c.Key("settled-scroll")).MaxHeight(220).FillWidth().Children(func() {
				ui.Column(c).FillWidth().Gap(2).Children(func() {
					for _, thread := range items {
						s.settledRow(c, p, thread, now)
					}
				})
			})
		}
	})
}

func (s *desktop) settledRow(c *ui.Context, p palette, t domain.Thread, now time.Time) {
	selected := !s.composingNew && t.ID == s.selected
	proj := s.projectFor(t.ProjectID)
	relTime := s.formatRelativeTime(now, s.threadActivityTime(t.ID))
	branch := t.Branch
	if branch == "" {
		branch = proj.Branch
	}

	actionClicked := false
	row := ui.ButtonBase(c.Key("settled-"+t.ID)).Label(t.Title).FillWidth().Height(34).Padding(0, 8).
		Gap(9).Radius(9).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
	switch {
	case selected:
		border := p.Border
		if p.Dark {
			border = p.BorderStrong
		}
		row.Background(p.SurfaceRaised).Border(1, border)
	case row.Hovered():
		row.Background(p.SidebarRowHover).Border(1, ui.Transparent)
	default:
		row.Background(ui.Transparent).Border(1, ui.Transparent)
	}

	row.Children(func() {
		projectBadgeMuted(c, proj, p, 20)
		titleColor := p.TextMuted
		weight := 460
		if selected || row.Hovered() {
			titleColor = p.Text
			if selected {
				weight = 540
			}
		}
		ui.Text(c, t.Title).FontSize(13.5).FontWeight(weight).TextColor(titleColor).SingleLine().Ellipsis("…").MinWidth(0).Grow(1)
		if row.Hovered() {
			reopen := ui.ButtonBase(c.Key("reopen-"+t.ID)).Label(s.tr("Reopen session")).
				Size(22, 22).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
			if reopen.Hovered() {
				reopen.Background(p.SurfaceHover)
			}
			reopen.Children(func() { ui.Icon(c, lucide.RotateCcw()).FontSize(13).TextColor(p.TextMuted) })
			overlay.Tooltip(c, reopen, s.tr("Reopen session"), overlay.TooltipProps{})
			if reopen.Clicked() {
				actionClicked = true
				s.setSettled(t.ID, false)
			}
		} else if relTime != "" {
			ui.Text(c, relTime).FontSize(12).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Shrink(0)
		}
	})
	if row.Clicked() && !actionClicked {
		s.selectThread(t)
		s.narrowPage = 1
	}
	s.threadContextMenu(c, row, t, branch, true)
}

func (s *desktop) threadContextMenu(c *ui.Context, target ui.Element, t domain.Thread, branch string, settled bool) {
	toggleLabel, toggleIcon := s.tr("Settle session"), lucide.CircleCheck()
	if settled {
		toggleLabel, toggleIcon = s.tr("Reopen session"), lucide.RotateCcw()
	}
	proj := s.projectFor(t.ProjectID)
	items := []overlay.MenuItem{
		{Key: "toggle-settle", Label: toggleLabel, Icon: toggleIcon},
	}
	if proj.ID != "" {
		items = append(items, overlay.MenuItem{Divider: true})
		if !proj.Archived {
			filterLbl := s.tr("Filter by project")
			if s.isProjectFiltered(proj.ID) && len(s.activeFilterProjectIDs()) == 1 {
				filterLbl = s.tr("Show all projects")
			}
			items = append(items, overlay.MenuItem{Key: "filter-project", Label: filterLbl, Icon: lucide.ListFilter()})
		}
		items = append(items, overlay.MenuItem{Key: "project-settings", Label: s.tr("Project settings"), Icon: lucide.Settings()})
	}
	if branch != "" || t.Worktree != "" {
		items = append(items, overlay.MenuItem{Divider: true})
	}
	if branch != "" {
		items = append(items, overlay.MenuItem{Key: "copy-branch", Label: s.tr("Copy branch name"), Icon: lucide.GitBranch()})
	}
	if t.Worktree != "" {
		items = append(items, overlay.MenuItem{Key: "copy-wt", Label: s.tr("Copy worktree path"), Icon: lucide.Copy()})
	}
	switch overlay.ContextMenu(c, target, overlay.DropdownMenuProps{Items: items}) {
	case "toggle-settle":
		s.setSettled(t.ID, !settled)
	case "filter-project":
		if s.isProjectFiltered(proj.ID) && len(s.activeFilterProjectIDs()) == 1 {
			s.clearProjectFilter()
		} else {
			s.setSingleProjectFilter(proj.ID)
		}
	case "project-settings":
		s.openProjectSettings(proj.ID)
	case "copy-branch":
		c.WriteClipboard(branch)
	case "copy-wt":
		c.WriteClipboard(t.Worktree)
	}
}

func (s *desktop) sessionCard(c *ui.Context, p palette, t domain.Thread, now time.Time) {
	selected := !s.composingNew && t.ID == s.selected
	proj := s.projectFor(t.ProjectID)
	state := s.threadState(t.ID)
	relTime := s.formatRelativeTime(now, s.threadActivityTime(t.ID))
	branch := t.Branch
	if branch == "" {
		branch = proj.Branch
	}

	actionClicked := false
	card := ui.ButtonBase(c.Key(t.ID)).Label(t.Title).Column().AlignItems(ui.Stretch).Justify(ui.Start).
		FillWidth().Padding(9, 10).Gap(5).Radius(10).Cursor(ui.CursorPointer).Transition(uiButtonTransition)

	switch {
	case selected:
		card.Background(p.SidebarRowSelected)
	case card.Hovered():
		card.Background(p.SidebarRowHover)
	default:
		card.Background(ui.Transparent)
	}

	card.Children(func() {
		// Row 1: Project icon + Project Name | Running indicator / Relative Time / Hover Settle action
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
			projectBadge(c, proj, p.Dark, 17)
			ui.Text(c, proj.Name).FontSize(12).FontWeight(500).TextColor(p.TextMuted).
				SingleLine().Ellipsis("…").MinWidth(0).Grow(1)

			canSettle := state != domain.Running && state != domain.Dispatching && state != domain.Cancelling && state != domain.NeedsReconcile && state != domain.Queued
			switch {
			case state == domain.Running || state == domain.Dispatching:
				ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
					spin := ui.Icon(c, lucide.LoaderCircle()).FontSize(11).TextColor(p.Accent).Shrink(0)
					spin.Rotate(spin.Loop("spin", time.Second, ui.Linear) * 360)
					lbl := s.tr("Active")
					if relTime != "" {
						lbl += " " + relTime
					}
					ui.Text(c, lbl).FontSize(11).FontWeight(540).TextColor(p.Accent).SingleLine()
				})
			case card.Hovered() && canSettle:
				settleBtn := ui.ButtonBase(c.Key("settle-"+t.ID)).Label(s.tr("Settle session")).
					Height(20).Padding(0, 5).Gap(3).Radius(5).AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer)
				if settleBtn.Hovered() {
					settleBtn.Background(p.SurfaceHover)
				}
				settleBtn.Children(func() {
					ui.Icon(c, lucide.Check()).FontSize(11.5).TextColor(p.TextMuted).Shrink(0)
					ui.Text(c, s.tr("Settle")).FontSize(11).FontWeight(500).TextColor(p.TextMuted).SingleLine()
				})
				overlay.Tooltip(c, settleBtn, s.tr("Settle session"), overlay.TooltipProps{})
				if settleBtn.Clicked() {
					actionClicked = true
					s.setSettled(t.ID, true)
				}
			default:
				if state == domain.Failed {
					feedback.Badge(c, feedback.BadgeProps{Status: feedback.BadgeError}, nil).AlignSelf(ui.Center)
				} else if state == domain.Cancelling || state == domain.NeedsReconcile {
					feedback.Badge(c, feedback.BadgeProps{Status: feedback.BadgeWarning}, nil).AlignSelf(ui.Center)
				}
				if relTime != "" {
					ui.Text(c, relTime).FontSize(11.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
				}
			}
		})

		// Row 2: Crisp Thread Title
		titleWeight := 480
		titleColor := p.Text
		if selected {
			titleWeight = 580
		} else if !card.Hovered() {
			titleColor = p.Text.Mix(p.TextMuted, 0.12)
		}
		ui.Text(c, t.Title).FontSize(13).FontWeight(titleWeight).LineHeight(1.35).TextColor(titleColor).
			MaxLines(2).Ellipsis("…").MinWidth(0)

		// Row 3: Branch Name or Local Folder (+ optional Task pill) | Full-color AI Brand Logo
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
			if branch != "" {
				ui.Text(c, branch).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MinWidth(0)
			} else {
				ui.Text(c, s.tr("Local folder")).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MinWidth(0)
			}
			if t.TaskID != "" {
				ui.Text(c, s.tr("Task")).FontSize(10).FontWeight(580).TextColor(p.Accent).
					Padding(1, 5).Radius(4).Background(p.AccentSurface).SingleLine().Shrink(0)
			}
			ui.Spacer(c)
			runtimeLogo(c, t.Runtime, 15)
		})
	})
	if card.Clicked() && !actionClicked {
		s.selectThread(t)
		s.narrowPage = 1
	}
	s.threadContextMenu(c, card, t, branch, false)
}

func (s *desktop) empty(c *ui.Context, p palette, title, body, actionLabel string, run func()) {
	ui.Column(c).Grow(1).MinHeight(0).MinWidth(0).FillWidth().Center().Padding(28).Background(p.Canvas).Children(func() {
		ui.Column(c).MaxWidth(440).Gap(12).AlignItems(ui.Center).Children(func() {
			ui.Box(c).Size(48, 48).Radius(14).Center().Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.28)).Children(func() {
				ui.Icon(c, akivliBrandIcon).FontSize(24).TextColor(p.Accent)
			})
			ui.Text(c, title).FontSize(22).FontWeight(650).TextColor(p.Text).TextAlign(ui.Center)
			ui.Text(c, body).FontSize(13.5).LineHeight(1.55).TextAlign(ui.Center).TextColor(p.TextMuted)

			if run != nil {
				lobeBtn(c, p, "empty-primary-action", actionLabel, btnOpts{
					Variant:  action.Primary,
					Size:     ltheme.Middle,
					Icon:     lucide.Plus(),
					Disabled: !s.connected,
				}).Margin(8, 0, 0, 0).OnClick(run)
			}
		})
	})
}

func (s *desktop) stateColor(p palette, state domain.State) ui.Color {
	switch state {
	case domain.Running, domain.Dispatching:
		return p.Accent
	case domain.Cancelling, domain.NeedsReconcile:
		return p.Warning
	case domain.Failed:
		return p.Danger
	case domain.Completed:
		return p.Success
	default:
		return p.TextMuted
	}
}

func (s *desktop) stateTagColor(state domain.State) display.TagColor {
	switch state {
	case domain.Running, domain.Dispatching:
		return display.TagProcessing
	case domain.Cancelling, domain.NeedsReconcile:
		return display.TagWarning
	case domain.Failed:
		return display.TagError
	case domain.Completed:
		return display.TagSuccess
	default:
		return display.TagGray
	}
}

func (s *desktop) threadState(id string) domain.State {
	var recent domain.State
	for _, r := range s.snapshot.Runs {
		if r.ThreadID != id {
			continue
		}
		if recent == "" {
			recent = r.State
		}
		switch r.State {
		case domain.Running, domain.Dispatching, domain.Cancelling, domain.NeedsReconcile:
			return r.State
		}
	}
	return recent
}

type paletteEntry struct {
	id, title, subtitle, group, hotkey string
	icon                               *ui.SVG
	project                            string
	runtimeID                          string
	run                                func()
}

func (s *desktop) commandPalette(c *ui.Context, p palette) {
	if !s.paletteOpen {
		return
	}
	t, found := s.current()
	var all []paletteEntry
	for _, th := range s.snapshot.Threads {
		thread := th
		proj := s.projectFor(thread.ProjectID)
		sub := proj.Name
		if thread.Branch != "" {
			sub += " · " + thread.Branch
		}
		all = append(all, paletteEntry{
			id:        "thread:" + thread.ID,
			title:     thread.Title,
			subtitle:  sub,
			group:     s.tr("Sessions"),
			project:   proj.Name,
			runtimeID: thread.Runtime,
			run:       func() { s.selectThread(thread); s.narrowPage = 1 },
		})
	}
	if s.connected && s.project != "" {
		all = append(all, paletteEntry{
			id: "cmd:new-session", title: s.tr("New session"), subtitle: s.projectFor(s.project).Name,
			group: s.tr("Commands"), hotkey: "mod+n", icon: lucide.Plus(), run: s.openNew,
		})
	}
	if s.connected {
		all = append(all, paletteEntry{
			id: "cmd:open-project", title: s.tr("Open project"), group: s.tr("Commands"),
			icon: lucide.FolderPlus(), run: s.pickProject,
		})
	}
	all = append(all,
		paletteEntry{
			id: "cmd:toggle-sidebar", title: s.tr("Toggle sidebar"), group: s.tr("Commands"),
			hotkey: "mod+b", icon: lucide.PanelLeft(), run: func() { s.prefs.SidebarHidden = !s.prefs.SidebarHidden },
		},
	)
	if found {
		settleTitle, settleIcon := s.tr("Settle session"), lucide.CircleCheck()
		if s.isSettled(t.ID) {
			settleTitle, settleIcon = s.tr("Reopen session"), lucide.RotateCcw()
		}
		all = append(all,
			paletteEntry{
				id: "cmd:settle", title: settleTitle, group: s.tr("Commands"),
				hotkey: "mod+e", icon: settleIcon, run: func() { s.setSettled(t.ID, !s.isSettled(t.ID)) },
			},
			paletteEntry{
				id: "cmd:changes", title: s.tr("Inspect git changes"), group: s.tr("Commands"),
				icon: lucide.FileDiff(), run: func() { s.openWorkspaceTab(1) },
			},
			paletteEntry{
				id: "cmd:workspace", title: s.tr("Toggle workspace panel"), group: s.tr("Commands"),
				hotkey: "mod+\\", icon: lucide.PanelRight(), run: func() {
					s.prefs.ShowWorkspace = !s.prefs.ShowWorkspace
					if s.prefs.ShowWorkspace {
						s.refreshPanel()
					}
				},
			},
			paletteEntry{
				id: "cmd:terminal", title: s.tr("Toggle terminal drawer"), group: s.tr("Commands"),
				hotkey: "mod+j", icon: lucide.Terminal(), run: func() { s.toggleTerminal(t) },
			},
		)
	}
	all = append(all,
		paletteEntry{
			id: "cmd:appearance", title: s.tr("Switch dark / light appearance"), group: s.tr("Commands"),
			icon: lucide.Moon(), run: func() {
				if s.prefs.Appearance == "dark" {
					s.prefs.Appearance = "light"
				} else {
					s.prefs.Appearance = "dark"
				}
			},
		},
		paletteEntry{
			id: "cmd:agents-launch", title: s.tr("Agents & Launch"), subtitle: "Codex · Claude Code · AGY",
			group: s.tr("Commands"), icon: lucide.Terminal(), run: func() { s.openSettings(1, "") },
		},
		paletteEntry{
			id: "cmd:project-settings", title: s.tr("Project settings"),
			group: s.tr("Commands"), icon: lucide.PanelsTopLeft(), run: func() { s.openProjectSettings(s.project) },
		},
		paletteEntry{
			id: "cmd:settings", title: s.tr("Settings"), group: s.tr("Commands"),
			hotkey: "mod+comma", icon: lucide.Settings(), run: func() { s.openSettings(-1, "") },
		},
	)

	query := strings.ToLower(strings.TrimSpace(s.paletteQuery))
	var matches []paletteEntry
	for _, item := range all {
		if query == "" || strings.Contains(strings.ToLower(item.title+" "+item.subtitle+" "+item.group), query) {
			matches = append(matches, item)
		}
	}
	if len(matches) == 0 {
		s.paletteIndex = 0
	} else if s.paletteIndex >= len(matches) {
		s.paletteIndex = 0
	} else if s.paletteIndex < 0 {
		s.paletteIndex = len(matches) - 1
	}

	feedback.Modal(c.Key("command-palette"), &s.paletteOpen, feedback.ModalProps{
		Title:    s.tr("Command palette"),
		Width:    560,
		NoFooter: true,
	}, func() {
		ui.Column(c).Gap(10).Children(func() {
			in := field.SearchBar(c.Key("palette-query"), &s.paletteQuery, field.SearchBarProps{
				Placeholder: s.tr("Jump to session or run a command…"),
				Variant:     field.InputOutlined,
				Size:        ltheme.Middle,
			}).Label(s.tr("Command palette"))
			if s.paletteFocus {
				s.paletteFocus = false
				in.Focus()
			}
			in.OnTextKey(func(key ui.TextKey) bool {
				switch key.Key {
				case ui.KeyDown:
					if len(matches) > 0 {
						s.paletteIndex = (s.paletteIndex + 1) % len(matches)
					}
					return true
				case ui.KeyUp:
					if len(matches) > 0 {
						s.paletteIndex = (s.paletteIndex - 1 + len(matches)) % len(matches)
					}
					return true
				case ui.KeyEnter:
					if len(matches) > 0 && s.paletteIndex >= 0 && s.paletteIndex < len(matches) {
						chosen := matches[s.paletteIndex]
						s.paletteOpen = false
						if chosen.run != nil {
							chosen.run()
						}
						return true
					}
				case ui.KeyEscape:
					s.paletteOpen = false
					return true
				case ui.KeyK:
					if key.Mods == ui.Cmd {
						s.paletteOpen = false
						return true
					}
				}
				return false
			})

			ui.Scroll(c.Key("palette-list")).MaxHeight(340).FillWidth().Children(func() {
				ui.Column(c).Gap(2).FillWidth().Children(func() {
					if len(matches) == 0 {
						display.Empty(c, display.EmptyProps{
							Icon:  lucide.Search(),
							Title: s.tr("No matching sessions."),
						})
						return
					}
					lastGroup := ""
					for i, item := range matches {
						entry := item
						if entry.group != lastGroup {
							lastGroup = entry.group
							ui.Text(c, lastGroup).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).Padding(8, 8, 4, 8)
						}
						row := ui.ButtonBase(c.Key(entry.id)).Label(entry.title).FillWidth().MinHeight(38).
							Padding(6, 10).Gap(10).Radius(8).Justify(ui.Start).Cursor(ui.CursorPointer)
						if i == s.paletteIndex {
							row.Background(p.SurfaceHover)
						} else if row.Hovered() {
							row.Background(p.Surface)
						}
						row.Children(func() {
							if entry.project != "" {
								projectMonogram(c, entry.project, p.Dark, 20)
							} else if entry.icon != nil {
								ui.Icon(c, entry.icon).FontSize(15).TextColor(p.IconMuted).Shrink(0)
							}
							ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
								ui.Text(c, entry.title).FontSize(13).FontWeight(540).TextColor(p.Text).SingleLine().Ellipsis("…")
								if entry.subtitle != "" {
									ui.Text(c, entry.subtitle).FontSize(11).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
								}
							})
							if entry.runtimeID != "" {
								runtimeLogo(c, entry.runtimeID, 14)
							}
							if entry.hotkey != "" {
								display.Hotkey(c, entry.hotkey, display.HotkeyProps{Compact: true, Size: ltheme.Small})
							}
						}).OnClick(func() {
							s.paletteOpen = false
							if entry.run != nil {
								entry.run()
							}
						})
					}
				})
			})

			layout.Divider(c, layout.DividerProps{})
			ui.Row(c).Gap(12).AlignItems(ui.Center).Children(func() {
				ui.Text(c, s.tr("↑ ↓ navigate · Enter select · Esc close")).FontSize(11).TextColor(p.TextSubtle)
			})
		})
	})
}

func (s *desktop) dialogs(c *ui.Context, p palette) {
	s.projectPickerModal(c, p)

	// Confirmation Modal
	confirmTitle := s.confirmTitle
	if confirmTitle == "" {
		confirmTitle = s.tr("Confirm action")
	}
	confirmAction := s.confirmAction
	if confirmAction == "" {
		confirmAction = s.tr("Continue")
	}
	feedback.Modal(c.Key("confirm-modal"), &s.needsConfirm, feedback.ModalProps{
		Title:    confirmTitle,
		Width:    440,
		NoFooter: true,
	}, func() {
		ui.Column(c).Gap(16).Children(func() {
			ui.Text(c, s.confirmLabel).FontSize(13).LineHeight(1.55).TextColor(p.Text)
			ui.Row(c).Gap(8).Justify(ui.End).Children(func() {
				lobeBtn(c, p, "dismiss-confirmation", s.tr("Cancel"), btnOpts{Variant: action.Default}).
					OnClick(func() { s.needsConfirm = false })
				lobeBtn(c, p, "apply-confirmation", confirmAction, btnOpts{
					Variant: action.Default,
					Danger:  true,
				}).OnClick(func() {
					s.needsConfirm = false
					if s.confirm != nil {
						s.confirm()
					}
				})
			})
		})
	})
}

func (s *desktop) ask(label string, yes func()) {
	s.askWith("", label, "", yes)
}

func (s *desktop) askWith(title, label, actionLabel string, yes func()) {
	s.confirmTitle = title
	s.confirmLabel = label
	s.confirmAction = actionLabel
	s.confirm = yes
	s.needsConfirm = true
}

func (s *desktop) changeRun(method string, id string) {
	s.call(method, app.RunParams{RunID: id}, nil, nil)
}
