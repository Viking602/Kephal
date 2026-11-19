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
	ui.Column(c).Fill().MinWidth(0).MinHeight(0).Background(p.Canvas).Children(func() {
		s.header(c, p, t, found, !withSidebar)
		s.noticeBar(c, p)
		if s.composingNew {
			s.newSessionCanvas(c, p)
			return
		}
		topWorkArea := func() {
			if s.prefs.ShowWorkspace && found {
				ui.SplitPercent(c.Key("workspace-split"), &s.prefs.Main,
					func() { s.conversation(c, p, t, true) },
					func() { s.workspace(c, p, t) },
				).Grow(1).MinHeight(0).Fill()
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
	})
}

func (s *desktop) noticeBar(c *ui.Context, p palette) {
	if s.notice == "" {
		return
	}
	ui.Row(c).Padding(8, 16).Background(p.Canvas).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		closed := false
		feedback.Alert(c, s.notice, feedback.AlertProps{
			Type:       feedback.Warning,
			Variant:    feedback.Soft,
			Selectable: true,
			Closed:     &closed,
		}).Grow(1)
		if closed {
			s.notice = ""
		}
	})
}

func (s *desktop) header(c *ui.Context, p palette, t domain.Thread, found, fullWidth bool) {
	bar := c.TitleBar()
	headerH := max(bar.Height, 44)
	leftPad := float32(14)
	if fullWidth && bar.Left > 0 {
		leftPad = max(leftPad, bar.Left+10)
	}
	rightPad := float32(14)
	if bar.Right > 0 {
		rightPad = max(rightPad, bar.Right+10)
	}

	ui.Row(c).Height(headerH).Padding(0, rightPad, 0, leftPad).Gap(8).AlignItems(ui.Center).Shrink(0).
		Background(p.Toolbar).BorderWidth(0, 0, 1, 0).BorderColor(p.ToolbarBorder).DragWindow().Children(func() {
		if fullWidth && s.prefs.SidebarHidden {
			toolbarIconBtn(c, p, "expand-sidebar", s.tr("Show sidebar"), "mod+b", lucide.PanelLeft(), false, false).
				OnClick(func() { s.prefs.SidebarHidden = false })
		}
		if s.composingNew {
			proj := s.projectFor(s.project)
			if proj.Name != "" {
				projectMonogram(c, proj.Name, p.Dark, 20)
				ui.Text(c, proj.Name).FontSize(12.5).FontWeight(500).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(150)
				ui.Icon(c, lucide.ChevronRight()).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
			}
			ui.Text(c, s.tr("New session")).FontSize(13).FontWeight(620).TextColor(p.Text).SingleLine()
			shownModel := displayModelName(s, s.newRuntime, s.newModel, s.runtimeSettings.ConfigFor(s.newRuntime).Model)
			ui.Row(c).Height(24).Padding(0, 7).Gap(5).Radius(6).AlignItems(ui.Center).Shrink(0).
				Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
				modelLogo(c, s.newRuntime, shownModel, 13)
				ui.Text(c, shownModel).FontSize(11).FontWeight(540).TextColor(p.Text).SingleLine().Ellipsis("…").MaxWidth(150)
			})
		} else if found {
			proj := s.projectFor(t.ProjectID)
			projectMonogram(c, proj.Name, p.Dark, 20)
			ui.Text(c, proj.Name).FontSize(12.5).FontWeight(500).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(150)
			ui.Icon(c, lucide.ChevronRight()).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
			ui.Text(c, t.Title).FontSize(13).FontWeight(620).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)

			if t.Branch != "" {
				br := ui.ButtonBase(c.Key("header-branch")).Label(t.Branch).Height(24).Padding(0, 8).Gap(5).Radius(6).
					AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer).Background(p.Surface).Border(1, p.BorderSubtle)
				if br.Hovered() {
					br.Background(p.SurfaceHover).BorderColor(p.Border)
				}
				br.Children(func() {
					ui.Icon(c, lucide.GitBranch()).FontSize(12).TextColor(p.TextMuted).Shrink(0)
					ui.Text(c, t.Branch).Font("monospace").FontSize(11).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(150)
				}).OnClick(func() { s.openWorkspaceTab(1) })
				overlay.Tooltip(c, br, s.tr("View branch changes"), overlay.TooltipProps{})
			}

			headerModel := s.effectiveThreadModel(t)
			headerModelLabel := headerModel
			if headerModelLabel == "" {
				headerModelLabel = runtimeName(t.Runtime)
			}
			ui.Row(c).Height(24).Padding(0, 7).Gap(5).Radius(6).AlignItems(ui.Center).Shrink(0).
				Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
				modelLogo(c, t.Runtime, headerModel, 13)
				ui.Text(c, headerModelLabel).FontSize(11).FontWeight(540).TextColor(p.Text).SingleLine().Ellipsis("…").MaxWidth(150)
			})

			if t.Role != "reviewer" {
				if t.Runtime == "codex" {
					s.speedTierBadge(c, p, s.effectiveThreadSpeed(t))
				}
				if mode := s.effectiveThreadMode(t); mode == domain.ModeBypass || mode == domain.ModeAuto {
					s.permissionModeBadge(c, p, mode)
				}
			}

			if t.TaskID != "" {
				display.Tag(c, s.tr("Worker"), display.TagProps{
					Color: display.TagInfo,
					Size:  ltheme.Small,
					Round: true,
				})
			}
		} else {
			ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
				if fullWidth {
					ui.Box(c).Size(22, 22).Radius(6).Center().Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.3)).Children(func() {
						ui.Icon(c, akivliBrandIcon).FontSize(13).TextColor(p.Accent)
					})
				}
				ui.Text(c, s.tr("Local workbench")).FontSize(13).FontWeight(600).TextColor(p.Text)
			})
		}

		ui.Spacer(c)

		if found && !s.composingNew {
			state := s.threadState(t.ID)
			switch state {
			case domain.Dispatching, domain.Running:
				statusPill(c, s.state(state), p.Accent, p.AccentSurface, true)
			case domain.Cancelling, domain.NeedsReconcile:
				statusPill(c, s.state(state), p.Warning, p.WarningSurface, false)
			case domain.Failed:
				statusPill(c, s.state(state), p.Danger, p.DangerSurface, false)
			}
		}

		width, _ := c.Size()
		narrow := width < 840
		if found && !s.composingNew {
			settled := s.isSettled(t.ID)
			settleTip := s.tr("Settle session")
			settleIcon := lucide.CircleCheck()
			if settled {
				settleTip = s.tr("Reopen session")
				settleIcon = lucide.RotateCcw()
			}
			toolbarIconBtn(c, p, "toggle-settle", settleTip, "mod+e", settleIcon, settled, false).
				OnClick(func() { s.setSettled(t.ID, !settled) })
		}
		if !narrow && found && !s.composingNew {
			changeBadge := ""
			if pv := s.panels[t.ID]; pv != nil && len(pv.changes) > 0 {
				changeBadge = fmt.Sprint(len(pv.changes))
			}
			toolbarPill(c, p, "header-diff", s.tr("Changes"), s.tr("Inspect git changes"), "", lucide.FileDiff(), changeBadge, s.prefs.ShowWorkspace && s.page == 1).
				OnClick(func() { s.openWorkspaceTab(1) })
			toolbarPill(c, p, "show-checks", s.tr("Terminal"), s.tr("Toggle terminal drawer"), "mod+j", lucide.Terminal(), "", s.prefs.ShowChecks).
				OnClick(func() { s.toggleTerminal(t) })
			toolbarPill(c, p, "toggle-workspace", s.tr("Workspace"), s.tr("Toggle workspace panel"), "mod+\\", lucide.PanelRight(), "", s.prefs.ShowWorkspace).
				OnClick(func() {
					s.prefs.ShowWorkspace = !s.prefs.ShowWorkspace
					if s.prefs.ShowWorkspace {
						s.refreshPanel()
					}
				})
		}
		if narrow && s.narrowPage != 0 {
			toolbarIconBtn(c, p, "settings-button", s.tr("Settings"), "mod+,", lucide.Settings(), false, false).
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
		leftPad = max(leftPad, bar.Left+8)
	}

	ui.Column(c).Fill().MinHeight(0).Background(p.Sidebar).BorderWidth(0, 1, 0, 0).BorderColor(p.SidebarBorder).Children(func() {
		if !compact {
			ui.Row(c).Height(headerH).Padding(0, 8, 0, leftPad).Gap(6).AlignItems(ui.Center).Shrink(0).
				BorderWidth(0, 0, 1, 0).BorderColor(p.SidebarBorder).DragWindow().Children(func() {
				ui.Box(c).Size(22, 22).Radius(6).Center().Shrink(0).
					Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.32)).Children(func() {
					ui.Icon(c, akivliBrandIcon).FontSize(13).TextColor(p.Accent)
				})
				ui.Text(c, "akivli").FontSize(14).FontWeight(700).TextColor(p.Text).SingleLine()
				ui.Spacer(c)
				toolbarIconBtn(c, p, "open-palette", s.tr("Command palette"), "mod+k", lucide.Command(), false, false).
					OnClick(s.openPalette)
				toolbarIconBtn(c, p, "collapse-sidebar", s.tr("Hide sidebar"), "mod+b", lucide.PanelLeft(), false, false).
					OnClick(func() { s.prefs.SidebarHidden = true })
			})
		}

		// T3 Code Sidebar V2 top action bar: inline borderless Search + Filter + Add Project + New Thread
		ui.Column(c).Padding(8, 10, 6, 10).Gap(6).Shrink(0).Children(func() {
			ui.Row(c).Height(32).Gap(4).AlignItems(ui.Center).Children(func() {
				searchRow := ui.Row(c).Grow(1).MinWidth(0).Height(30).Padding(0, 6).Gap(7).Radius(8).AlignItems(ui.Center)
				if searchRow.Hovered() || searchRow.FocusWithin() {
					searchRow.Background(p.SidebarRowHover)
				}
				searchRow.Children(func() {
					ui.Icon(c, lucide.Search()).FontSize(15).TextColor(p.IconMuted).Shrink(0)
					in := ui.TextInputBase(c.Key("search-sessions"), &s.search).
						Placeholder(s.tr("Search")).PlaceholderColor(p.TextMuted).
						Label(s.tr("Search sessions")).Grow(1).MinWidth(0).FontSize(13).TextColor(p.Text).FocusRing(false)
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
						clr.Children(func() { ui.Icon(c, lucide.X()).FontSize(12).TextColor(p.TextMuted) }).
							OnClick(func() { s.search = ""; s.searchFocus = true })
					}
				})

				// Filter dropdown menu (ListFilter)
				filterItems := []overlay.MenuItem{
					{
						Key:   "all",
						Label: s.tr("All projects"),
						Icon:  filterCheckIcon(s.filterProject == "" && !s.filterActiveOnly),
					},
					{
						Key:   "active",
						Label: s.tr("Active only"),
						Icon:  filterCheckIcon(s.filterActiveOnly),
					},
				}
				if len(s.snapshot.Projects) > 0 {
					filterItems = append(filterItems, overlay.MenuItem{Divider: true})
					for _, pr := range s.snapshot.Projects {
						filterItems = append(filterItems, overlay.MenuItem{
							Key:   "proj:" + pr.ID,
							Label: pr.Name,
							Icon:  filterCheckIcon(s.filterProject == pr.ID),
						})
					}
				}
				hasFilter := s.filterProject != "" || s.filterActiveOnly
				chosen := overlay.DropdownMenu(c.Key("sidebar-filter-menu"), &s.filterMenuOpen, overlay.DropdownMenuProps{
					Items: filterItems,
				}, func(trigger ui.Element) {
					b := action.StyleActionIcon(c, trigger, lucide.ListFilter(), action.ActionIconProps{
						Variant:   action.ActionIconBorderless,
						BlockSize: 28,
						GlyphSize: 16,
						Active:    hasFilter || s.filterMenuOpen,
						Title:     s.tr("Filter sessions"),
					})
					if hasFilter {
						b.TextColor(p.Accent).Background(p.AccentSurface)
					}
				})
				switch {
				case chosen == "all":
					s.filterProject, s.filterActiveOnly = "", false
				case chosen == "active":
					s.filterActiveOnly = !s.filterActiveOnly
				case strings.HasPrefix(chosen, "proj:"):
					pid := strings.TrimPrefix(chosen, "proj:")
					if s.filterProject == pid {
						s.filterProject = ""
					} else {
						s.filterProject = pid
					}
				}

				// Add Git project (FolderPlus)
				toolbarIconBtn(c, p, "add-project", s.tr("Open Git project"), "", lucide.FolderPlus(), false, !s.connected).
					OnClick(s.pickProject)

				// New session (SquarePen)
				toolbarIconBtn(c, p, "new-session", s.tr("New session"), "mod+n", lucide.SquarePen(), s.composingNew, !s.connected).
					OnClick(func() {
						if len(s.snapshot.Projects) == 0 {
							s.pickProject()
							return
						}
						targetProj := s.filterProject
						if targetProj == "" {
							targetProj = s.project
						}
						if targetProj == "" {
							targetProj = s.snapshot.Projects[0].ID
						}
						s.openNewFor(targetProj)
					})
			})

			// Active filter tags bar
			if s.filterProject != "" || s.filterActiveOnly {
				ui.Row(c).Gap(6).Wrap().AlignItems(ui.Center).Padding(0, 2).Children(func() {
					if s.filterProject != "" {
						display.Tag(c.Key("flt-proj"), s.projectFor(s.filterProject).Name, display.TagProps{
							Color:    display.TagInfo,
							Size:     ltheme.Small,
							Round:    true,
							Closable: true,
							OnClose:  func() { s.filterProject = "" },
						})
					}
					if s.filterActiveOnly {
						display.Tag(c.Key("flt-active"), s.tr("Active only"), display.TagProps{
							Color:    display.TagProcessing,
							Size:     ltheme.Small,
							Round:    true,
							Closable: true,
							OnClose:  func() { s.filterActiveOnly = false },
						})
					}
				})
			}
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
						runtimeLogo(c, "git", 22)
						ui.Text(c, s.tr("No projects yet.")).FontSize(13).FontWeight(580).TextColor(p.Text)
						ui.Text(c, s.tr("Import a Git repository to start creating isolated sessions.")).
							FontSize(12).TextColor(p.TextMuted).TextAlign(ui.Center)
						lobeBtn(c, p, "empty-add-project", s.tr("Open Git project"), btnOpts{
							Variant:  action.Primary,
							Size:     ltheme.Small,
							Icon:     lucide.FolderPlus(),
							Disabled: !s.connected,
						}).OnClick(s.pickProject)
					})
					return
				}

				if len(activeThreads) == 0 && len(settledThreads) == 0 {
					if query != "" || s.filterProject != "" || s.filterActiveOnly {
						display.Empty(c, display.EmptyProps{
							Icon:  lucide.Search(),
							Title: s.tr("No matching sessions."),
							Action: func() {
								if s.filterProject != "" || s.filterActiveOnly || s.search != "" {
									lobeBtn(c, p, "reset-filters", s.tr("Clear filters"), btnOpts{
										Variant: action.Default,
										Size:    ltheme.Small,
									}).OnClick(func() {
										s.search, s.filterProject, s.filterActiveOnly = "", "", false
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

		// Sidebar footer — clean and quiet like T3 Code / Synara / Cindy;
		// local daemon & provider readiness live inside Settings.
		ui.Row(c).Shrink(0).BorderWidth(1, 0, 0, 0).BorderColor(p.SidebarBorder).Padding(8, 10).AlignItems(ui.Center).Children(func() {
			settingsBtn := ui.ButtonBase(c.Key("settings-button")).Label(s.tr("Settings")).Grow(1).Height(32).
				Padding(0, 8).Gap(8).Radius(7).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(uiButtonTransition)
			if settingsBtn.Hovered() {
				settingsBtn.Background(p.SidebarRowHover)
			}
			settingsBtn.Children(func() {
				ui.Icon(c, lucide.Settings()).FontSize(14).TextColor(p.IconMuted).Shrink(0)
				ui.Text(c, s.tr("Settings")).FontSize(13).FontWeight(500).TextColor(p.TextMuted).Grow(1)
				display.Hotkey(c, "mod+comma", display.HotkeyProps{Compact: true, Size: ltheme.Small})
			}).OnClick(func() { s.openSettings(-1, "") })
		})
	})
}

func filterCheckIcon(checked bool) *ui.SVG {
	if checked {
		return lucide.Check()
	}
	return nil
}

func (s *desktop) filteredInboxThreads(query string) []domain.Thread {
	type item struct {
		thread domain.Thread
		at     time.Time
		order  int
	}
	var list []item
	for i, th := range s.snapshot.Threads {
		if s.filterProject != "" && th.ProjectID != s.filterProject {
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
		projectMonogramMuted(c, proj.Name, p, 20)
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
	items := []overlay.MenuItem{
		{Key: "toggle-settle", Label: toggleLabel, Icon: toggleIcon},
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
		FillWidth().Padding(10, 12).Gap(7).Radius(12).Cursor(ui.CursorPointer).Transition(uiButtonTransition)

	switch {
	case selected:
		border := p.Border
		shadowColor := ui.RGBA(15, 15, 25, 0.06)
		if p.Dark {
			border = p.BorderStrong
			shadowColor = ui.RGBA(0, 0, 0, 0.30)
		}
		card.Background(p.SurfaceRaised).Border(1, border).Shadow(0, 1, 4, 0, shadowColor)
	case card.Hovered():
		card.Background(p.SidebarRowHover).Border(1, p.BorderSubtle)
	default:
		card.Background(ui.Transparent).Border(1, ui.Transparent)
	}

	card.Children(func() {
		// Row 1: Monogram + Project Name | Status dot + Relative Time (or hover Settle button)
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(7).Children(func() {
			projectMonogram(c, proj.Name, p.Dark, 19)
			ui.Text(c, proj.Name).FontSize(12.5).FontWeight(500).TextColor(p.TextMuted).
				SingleLine().Ellipsis("…").MinWidth(0).Grow(1)
			switch state {
			case domain.Running, domain.Dispatching:
				feedback.Badge(c, feedback.BadgeProps{Status: feedback.BadgeProcessing}, nil).AlignSelf(ui.Center)
			case domain.Failed:
				feedback.Badge(c, feedback.BadgeProps{Status: feedback.BadgeError}, nil).AlignSelf(ui.Center)
			case domain.Cancelling, domain.NeedsReconcile:
				feedback.Badge(c, feedback.BadgeProps{Status: feedback.BadgeWarning}, nil).AlignSelf(ui.Center)
			}
			canSettle := state != domain.Running && state != domain.Dispatching && state != domain.Cancelling && state != domain.NeedsReconcile && state != domain.Queued
			if card.Hovered() && canSettle {
				settleBtn := ui.ButtonBase(c.Key("settle-"+t.ID)).Label(s.tr("Settle session")).
					Size(22, 22).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
				if settleBtn.Hovered() {
					settleBtn.Background(p.SurfaceHover)
				}
				settleBtn.Children(func() { ui.Icon(c, lucide.CircleCheck()).FontSize(13).TextColor(p.TextMuted) })
				overlay.Tooltip(c, settleBtn, s.tr("Settle session"), overlay.TooltipProps{})
				if settleBtn.Clicked() {
					actionClicked = true
					s.setSettled(t.ID, true)
				}
			} else if relTime != "" {
				ui.Text(c, relTime).FontSize(12).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Shrink(0)
			}
		})

		// Row 2: Crisp Thread Title
		titleWeight := 500
		titleColor := p.Text
		if selected {
			titleWeight = 600
		} else if !card.Hovered() {
			titleColor = p.Text.Mix(p.TextMuted, 0.14)
		}
		ui.Text(c, t.Title).FontSize(14).FontWeight(titleWeight).LineHeight(1.35).TextColor(titleColor).
			MaxLines(2).Ellipsis("…").MinWidth(0)

		// Row 3: Branch Name (+ optional Task pill) | Full-color AI Brand Logo
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
			if branch != "" {
				ui.Text(c, branch).FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0)
			}
			if t.TaskID != "" {
				ui.Text(c, s.tr("Task")).FontSize(10).FontWeight(580).TextColor(p.Accent).
					Padding(1, 5).Radius(4).Background(p.AccentSurface).SingleLine().Shrink(0)
			}
			ui.Spacer(c)
			runtimeLogo(c, t.Runtime, 18)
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
			id: "cmd:open-project", title: s.tr("Open Git project"), group: s.tr("Commands"),
			icon: aiBrandSVG("git", false), run: s.pickProject,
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
			id: "cmd:agents-launch", title: s.tr("Agents & Launch"), subtitle: "Codex · Claude Code · AGY · Bypass",
			group: s.tr("Commands"), icon: lucide.Terminal(), run: func() { s.openSettings(1, "") },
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
	feedback.Modal(c.Key("confirm-modal"), &s.needsConfirm, feedback.ModalProps{
		Title:    s.tr("Confirm action"),
		Width:    400,
		NoFooter: true,
	}, func() {
		ui.Column(c).Gap(16).Children(func() {
			ui.Text(c, s.confirmLabel).FontSize(13.5).LineHeight(1.5).TextColor(p.Text)
			ui.Row(c).Gap(8).Justify(ui.End).Children(func() {
				lobeBtn(c, p, "dismiss-confirmation", s.tr("Cancel"), btnOpts{Variant: action.Default}).
					OnClick(func() { s.needsConfirm = false })
				lobeBtn(c, p, "apply-confirmation", s.tr("Continue"), btnOpts{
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
	s.confirmLabel, s.confirm, s.needsConfirm = label, yes, true
}

func (s *desktop) changeRun(method string, id string) {
	s.call(method, app.RunParams{RunID: id}, nil, nil)
}
