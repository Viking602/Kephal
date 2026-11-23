package ui

import (
	"fmt"
	"strings"
	"time"

	"akivli/internal/domain"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

func (s *desktop) springOpenNewSession() {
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

func (s *desktop) springChangeStats(t domain.Thread, found bool) (files, added, removed int) {
	if !found {
		return 0, 0, 0
	}
	pv := s.panels[t.ID]
	if pv == nil || len(pv.changes) == 0 {
		return 0, 0, 0
	}
	files = len(pv.changes)
	for _, ch := range pv.changes {
		added += ch.Added
		removed += ch.Removed
	}
	return files, added, removed
}

// springShell renders the Spring Missive v2 "Floating Porcelain Atelier" 4-zone layout:
//  1. Full-width unified frameless top command bar (brand + branch pill | mode switcher | quota + dock toggle)
//  2. Far-left 42px floating activity rail (+ FAB, chats, workspace, subagents | search, theme, settings)
//  3. Calm borderless session shelf resting directly on the silver-ash plaid tray
//  4. Elevated floating ivory porcelain main stage island (+ collapsible right workspace/subagent islands)
func (s *desktop) springShell(c *ui.Context, p palette, t domain.Thread, found, resetPanels bool) {
	winW, winH := c.Size()
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion

	s.springTopCommandBar(c, p, t, found)
	s.noticeBar(c, p)

	body := ui.Row(c.Key("spring-atelier-body")).Grow(1).FillWidth().MinWidth(0).MinHeight(0).
		Padding(8, 8, 8, 8).Gap(8)

	shelfOpen := !s.prefs.SidebarHidden
	shelfProg := panelRevealProgress(body, "spring-shelf-open", shelfOpen, reduceMotion, false)
	wsOpen := s.prefs.ShowWorkspace && found && !s.composingNew
	wsProg := panelRevealProgress(body, "spring-ws-open", wsOpen, reduceMotion, resetPanels)
	subOpen := s.subagentPanelOpen && found && !s.composingNew
	subProg := panelRevealProgress(body, "spring-sub-open", subOpen, reduceMotion, resetPanels)

	shelfW := clampF32(s.prefs.Sidebar-62, 200, 310)
	if shelfW < 200 {
		shelfW = 216
	}

	body.Children(func() {
		// ── Zone 2A: Slim Far-Left Floating Activity Rail (42px) ──
		s.springActivityRail(c, p, t, found)

		// ── Zone 2B: Calm Borderless Session Shelf on L0 Plaid Tray ──
		if shelfOpen && shelfProg >= 0.995 {
			ui.Box(c.Key("spring-shelf-slot")).Width(shelfW).FillHeight().MinHeight(0).Shrink(0).Children(func() {
				s.springSessionShelf(c, p)
			})
		} else if shelfProg > 0.005 {
			ui.Box(c.Key("spring-shelf-anim")).Width(shelfW * shelfProg).FillHeight().MinHeight(0).Clip().Shrink(0).Children(func() {
				ui.Box(c).Width(shelfW).FillHeight().MinHeight(0).
					Opacity(clampF32(shelfProg*1.12, 0, 1)).
					Translate(-(1-shelfProg)*18, 0).Children(func() {
					s.springSessionShelf(c, p)
				})
			})
		}

		// ── Zone 3 & 4: Main Floating Porcelain Island + Collapsible Right Islands ──
		renderMainAndRight := func() {
			s.springMainIsland(c, p, t, found, winH, reduceMotion, resetPanels)
		}

		if wsOpen && wsProg >= 0.995 {
			// Draggable split between Main Porcelain Island and Right Workspace Floating Island
			ui.SplitPercent(c.Key("spring-workspace-split"), &s.prefs.Main,
				func() {
					ui.Box(c).Fill().MinWidth(0).MinHeight(0).Padding(0, 4, 0, 0).Children(renderMainAndRight)
				},
				func() {
					ui.Box(c).Fill().MinWidth(0).MinHeight(0).Padding(0, 0, 0, 4).Children(func() {
						s.springFloatingRightIsland(c, p, "spring-ws-island", func() {
							s.workspace(c, p, t)
						})
					})
				},
			).Grow(1).Fill().MinWidth(0).MinHeight(0)
		} else if wsProg > 0.005 && found && !s.composingNew {
			availW := max(winW-66-shelfW*shelfProg, 420)
			wsTargetW := clampF32(availW*(1-s.prefs.Main/100), 270, max(310, availW*0.58))
			ui.Box(c.Key("spring-main-slot")).Grow(1).FillHeight().MinWidth(0).MinHeight(0).Children(renderMainAndRight)
			ui.Box(c.Key("spring-ws-anim")).Width(wsTargetW * wsProg).FillHeight().MinHeight(0).Clip().Shrink(0).Children(func() {
				ui.Box(c).Width(wsTargetW).FillHeight().MinHeight(0).
					Opacity(clampF32(wsProg*1.15, 0, 1)).
					Translate((1-wsProg)*22, 0).Children(func() {
					s.springFloatingRightIsland(c, p, "spring-ws-island-anim", func() {
						s.workspace(c, p, t)
					})
				})
			})
		} else {
			ui.Box(c.Key("spring-main-only")).Grow(1).FillHeight().MinWidth(0).MinHeight(0).Children(renderMainAndRight)
		}

		if subProg > 0.005 && found && !s.composingNew {
			const panelW = float32(412)
			ui.Box(c.Key("spring-sub-slot")).Width(panelW * subProg).FillHeight().MinHeight(0).Clip().Shrink(0).Children(func() {
				ui.Box(c).Width(panelW).FillHeight().MinHeight(0).
					Opacity(clampF32(subProg*1.15, 0, 1)).
					Translate((1-subProg)*22, 0).Children(func() {
					s.springFloatingRightIsland(c, p, "spring-sub-island", func() {
						s.subagentPanel(c, p, t, s.sessions[t.ID], false)
					})
				})
			})
		}
	})
}

func (s *desktop) springFloatingRightIsland(c *ui.Context, p palette, key string, content func()) {
	bd := p.Border
	bg := p.SurfaceRaised
	sh := p.Shadow.Alpha(0.45)
	if p.Dark {
		bg = ui.Hex("#161C2E")
		bd = ui.RGBA(255, 255, 255, 0.11)
		sh = ui.RGBA(0, 0, 0, 0.42)
	}
	ui.Column(c.Key(key)).Fill().MinWidth(0).MinHeight(0).Radius(14).Clip().
		Background(bg).Border(1, bd).Shadow(0, 6, 20, 0, sh).Children(content)
}

// springTopCommandBar renders Zone 1: the full-width unified frameless top bar.
func (s *desktop) springTopCommandBar(c *ui.Context, p palette, t domain.Thread, found bool) {
	bar := c.TitleBar()
	barH := max(bar.Height, 44)
	leftPad := float32(12)
	if bar.Left > 0 {
		leftPad = max(leftPad, bar.Left+12)
	}
	rightPad := float32(12)
	if bar.Right > 0 {
		rightPad = max(rightPad, bar.Right+10)
	}
	winW, _ := c.Size()
	changeFiles, _, _ := s.springChangeStats(t, found)

	ui.Row(c.Key("spring-cmd-topbar")).FillWidth().Height(barH).Padding(3, rightPad, 0, leftPad).Gap(10).
		AlignItems(ui.Center).Shrink(0).
		Background(p.Toolbar).BorderWidth(0, 0, 1, 0).BorderColor(p.ToolbarBorder).DragWindow().Children(func() {
		// ── Left: Crystal Starlight Crest + Akivili + | + Project/Branch Pill + Nav ──
		ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
			nebulaBrandSquircle(c, p, 24, 7.5)
			ui.Text(c, "Akivili").Font(defaultAppFont).FontSize(13.5).FontWeight(700).LetterSpacing(-0.15).
				TextColor(p.Text).SingleLine().Shrink(0)

			var proj domain.Project
			var branchLabel string
			if s.composingNew {
				proj = s.projectFor(s.project)
				branchLabel = proj.Name
			} else if found {
				proj = s.projectFor(t.ProjectID)
				branchLabel = displayThreadBranch(t, proj)
				if branchLabel == "" {
					branchLabel = proj.Name
				}
			}
			if branchLabel != "" {
				ui.Box(c).Width(1).Height(14).Background(p.BorderStrong.Alpha(0.75)).Shrink(0)
				pillBg := ui.RGBA(255, 255, 255, 0.88)
				if p.Dark {
					pillBg = ui.RGBA(255, 255, 255, 0.08)
				}
				ui.Row(c).Height(25).Padding(0, 9, 0, 4).Gap(6).Radius(12.5).AlignItems(ui.Center).Shrink(0).
					Background(pillBg).Border(1, p.Border).Children(func() {
					// Antique champagne-gold monogram badge
					mono := monogramLetters(proj.Name)
					if mono == "" {
						mono = "AK"
					}
					badgeBg := ui.Hex("#F7E9C8")
					badgeBd := ui.Hex("#D8B874").Alpha(0.75)
					badgeFg := ui.Hex("#6B501E")
					if p.Dark {
						badgeBg = ui.RGBA(226, 195, 133, 0.20)
						badgeBd = ui.RGBA(226, 195, 133, 0.42)
						badgeFg = ui.Hex("#E2C385")
					}
					ui.Box(c).Size(17, 17).Radius(8.5).Center().Shrink(0).
						Background(badgeBg).Border(1, badgeBd).Children(func() {
						ui.Text(c, mono).Font(defaultAppFont).FontSize(8.5).FontWeight(700).TextColor(badgeFg).SingleLine()
					})
					ui.Text(c, branchLabel).Font(defaultAppFont).FontSize(11).FontWeight(540).
						TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(170)
				})
			}

			// Quiet Back / Forward history controls
			ui.Row(c).Gap(1).AlignItems(ui.Center).Shrink(0).Children(func() {
				sidebarIconBtn(c, p, "nav-back", s.tr("Back"), "", lucide.ChevronLeft(), false, !s.canNavBack()).OnClick(s.navBack)
				sidebarIconBtn(c, p, "nav-forward", s.tr("Forward"), "", lucide.ChevronRight(), false, !s.canNavForward()).OnClick(s.navForward)
			})
		})

		ui.Spacer(c)

		// ── Center: Mode Segmented Capsule (对话 | 变更 N | 终端) ──
		if found && !s.composingNew {
			segBg := ui.RGBA(230, 226, 214, 0.76)
			segBd := ui.RGBA(204, 197, 181, 0.70)
			if p.Dark {
				segBg = ui.RGBA(255, 255, 255, 0.06)
				segBd = ui.RGBA(255, 255, 255, 0.11)
			}
			modeBtn := func(key, label string, count int, active bool, onClick func()) {
				b := ui.ButtonBase(c.Key(key)).Label(label).Height(22).Padding(0, 10).Gap(5).Radius(11).
					AlignItems(ui.Center).Justify(ui.Center).Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
				fg := p.TextMuted
				weight := 560
				if active {
					if p.Dark {
						b.Background(ui.RGBA(41, 178, 161, 0.24)).Border(1, p.AccentFill.Alpha(0.45))
						fg = p.Accent
					} else {
						b.Background(ui.Hex("#FFFFFF")).Border(1, ui.Transparent).Shadow(0, 1, 4, 0, ui.RGBA(36, 42, 53, 0.09))
						fg = p.Primary
					}
					weight = 660
				} else if b.Hovered() {
					fg = p.Text
					b.Background(p.SurfaceHover.Alpha(0.65))
				}
				b.Children(func() {
					ui.Text(c, label).FontSize(11.5).FontWeight(weight).TextColor(fg).SingleLine()
					if count > 0 {
						ui.Row(c).Height(15).Padding(0, 5).Radius(7.5).AlignItems(ui.Center).
							Background(p.AccentFill.Alpha(0.14)).Children(func() {
							ui.Text(c, fmt.Sprintf("%d", count)).Font(defaultAppFont).FontSize(9.5).FontWeight(660).TextColor(p.Primary).SingleLine()
						})
					}
				}).OnClick(onClick)
			}

			ui.Row(c.Key("spring-mode-capsule")).Height(28).Padding(3).Gap(2).Radius(14).
				AlignItems(ui.Center).Shrink(0).Background(segBg).Border(1, segBd).Children(func() {
				chatActive := !s.prefs.ShowWorkspace && !s.prefs.ShowChecks && !s.subagentPanelOpen
				chatLabel := "Chat"
				if s.isZH() {
					chatLabel = "对话"
				}
				modeBtn("spring-mode-chat", chatLabel, 0, chatActive, func() {
					s.prefs.ShowWorkspace = false
					s.prefs.ShowChecks = false
					s.subagentPanelOpen = false
				})
				modeBtn("spring-mode-diff", s.tr("Changes"), changeFiles, s.prefs.ShowWorkspace, func() {
					s.prefs.ShowWorkspace = !s.prefs.ShowWorkspace
					if s.prefs.ShowWorkspace {
						s.page = 1 // Changes tab
						s.refreshPanel()
					}
				})
				modeBtn("spring-mode-term", s.tr("Terminal"), 0, s.prefs.ShowChecks, func() {
					s.toggleTerminal(t)
				})
			})
		}

		ui.Spacer(c)

		// ── Right: Quota Pill + Right Workspace Island Toggle ──
		ui.Row(c).Gap(7).AlignItems(ui.Center).Shrink(0).Children(func() {
			if winW >= 960 {
				s.headerQuotaPill(c, p)
			}
			if found && !s.composingNew {
				dockBtn := ui.ButtonBase(c.Key("toggle-workspace")).Label(s.tr("Toggle workspace panel")).
					Size(28, 26).Radius(8).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
				icCol := p.IconMuted
				if s.prefs.ShowWorkspace {
					dockBtn.Background(p.AccentFill.Alpha(0.14)).Border(1, p.AccentFill.Alpha(0.36))
					icCol = p.Primary
				} else if dockBtn.Hovered() {
					dockBtn.Background(p.SurfaceRaised).Border(1, p.BorderStrong)
					icCol = p.Text
				} else {
					btnBg := ui.RGBA(255, 255, 255, 0.86)
					if p.Dark {
						btnBg = ui.RGBA(255, 255, 255, 0.06)
					}
					dockBtn.Background(btnBg).Border(1, p.Border)
				}
				dockBtn.Children(func() {
					ui.Icon(c, lucide.PanelRight()).FontSize(14).TextColor(icCol)
				}).OnClick(func() {
					s.prefs.ShowWorkspace = !s.prefs.ShowWorkspace
					if s.prefs.ShowWorkspace {
						s.refreshPanel()
					}
				})
				overlay.Tooltip(c, dockBtn, s.tr("Toggle workspace panel"), overlay.TooltipProps{Hotkey: "mod+\\"})
			}
		})
	})
}

// springActivityRail renders Zone 2A: the slim far-left floating icon rail (42px).
func (s *desktop) springActivityRail(c *ui.Context, p palette, t domain.Thread, found bool) {
	railBg := ui.RGBA(252, 251, 247, 0.80)
	railBd := ui.RGBA(226, 222, 210, 0.92)
	if p.Dark {
		railBg = ui.RGBA(22, 28, 46, 0.84)
		railBd = ui.RGBA(255, 255, 255, 0.10)
	}
	changeFiles, _, _ := s.springChangeStats(t, found)
	_, subs := s.threadSubagents(t)

	ui.Column(c.Key("spring-activity-rail")).Width(42).FillHeight().MinHeight(0).Shrink(0).
		Radius(13).Background(railBg).Border(1, railBd).
		Padding(7, 0, 7, 0).Gap(6).AlignItems(ui.Center).Children(func() {
		// Top: Glowing Crystal Mint "+" New Session FAB
		newDisabled := !s.connected
		fab := ui.ButtonBase(c.Key("new-session")).Label(s.tr("New session")).
			Size(30, 30).Radius(9).Center().Shrink(0).Disabled(newDisabled).Transition(p.Transition)
		if newDisabled {
			fab.Opacity(0.45).Cursor(ui.CursorNotAllowed)
		} else {
			fab.Cursor(ui.CursorPointer)
		}
		fabHov := fab.Hovered()
		fab.Draw(func(pt *ui.Painter, r ui.Rect) {
			a := float32(0.95)
			if fabHov {
				a = 1.0
			}
			pt.Shadow(r, 9, 0, 3, 10, 0, p.SendGrad[0].Alpha(0.32))
			pt.FillGradient(r, ui.LinearGradient{
				Angle: 135,
				Stops: []ui.GradientStop{
					{Color: p.SendGrad[0].Alpha(a), At: 0},
					{Color: p.SendGrad[1].Alpha(a), At: 1},
				},
			}, 9)
			pt.Stroke(r, ui.RGBA(255, 255, 255, 0.52), 9, 1)
		})
		fab.Children(func() {
			ui.Icon(c, lucide.Plus()).FontSize(16).TextColor(ui.Hex("#FFFFFF"))
		}).OnClick(s.springOpenNewSession)
		overlay.Tooltip(c, fab, s.tr("New session"), overlay.TooltipProps{Hotkey: "mod+n"})

		railBtn := func(key, tip, hk string, icon *ui.SVG, active, disabled, goldDot bool, onClick func()) {
			b := ui.ButtonBase(c.Key(key)).Label(tip).Size(30, 30).Radius(8.5).Center().Shrink(0).
				Disabled(disabled).Transition(p.Transition)
			fg := p.IconMuted
			if disabled {
				b.Opacity(0.42).Cursor(ui.CursorNotAllowed)
			} else {
				b.Cursor(ui.CursorPointer)
				switch {
				case active:
					if p.Dark {
						b.Background(ui.RGBA(41, 178, 161, 0.20)).Border(1, p.AccentFill.Alpha(0.45))
						fg = p.Accent
					} else {
						b.Background(ui.Hex("#FFFFFF")).Border(1, p.AccentFill.Alpha(0.35)).
							Shadow(0, 2, 6, 0, p.AccentFill.Alpha(0.14))
						fg = p.Primary
					}
				case b.Hovered():
					b.Background(p.SurfaceRaised.Alpha(0.85)).Border(1, ui.Transparent)
					fg = p.Text
				default:
					b.Border(1, ui.Transparent)
				}
			}
			b.Children(func() {
				ui.Icon(c, icon).FontSize(15).TextColor(fg)
				if goldDot {
					ui.Box(c).Absolute().Top(4).Right(4).Size(5.5, 5.5).Radius(3).Background(ui.Hex("#B8904C"))
				}
			}).OnClick(onClick)
			overlay.Tooltip(c, b, tip, overlay.TooltipProps{Hotkey: hk})
		}

		// Middle navigation icons
		railBtn("rail-sessions", s.tr("Sessions"), "mod+b", lucide.MessageSquare(), !s.prefs.SidebarHidden, false, false, func() {
			s.prefs.SidebarHidden = !s.prefs.SidebarHidden
		})
		railBtn("rail-workspace", s.tr("Workspace"), "mod+\\", lucide.Folder(), s.prefs.ShowWorkspace && found, !found || s.composingNew, changeFiles > 0, func() {
			s.prefs.ShowWorkspace = !s.prefs.ShowWorkspace
			if s.prefs.ShowWorkspace {
				s.refreshPanel()
			}
		})
		railBtn("rail-subagents", s.tr("Subagents"), "", lucide.Sparkles(), s.subagentPanelOpen && found, !found || s.composingNew || len(subs) == 0, len(subs) > 0, func() {
			s.subagentPanelOpen = !s.subagentPanelOpen
		})

		ui.Spacer(c)

		// Bottom utility icons: Search (Cmd+K), Appearance toggle, Settings (Cmd+,)
		railBtn("rail-search", s.tr("Command palette"), "mod+k", lucide.Search(), s.paletteOpen, false, false, func() {
			s.openPalette()
		})
		themeTip := s.tr("Switch to dark mode")
		themeIcon := lucide.Moon()
		if p.Dark {
			themeTip = s.tr("Switch to light mode")
			themeIcon = lucide.Sun()
		}
		railBtn("toggle-appearance", themeTip, "", themeIcon, false, false, false, func() {
			if p.Dark {
				s.prefs.Appearance = "light"
			} else {
				s.prefs.Appearance = "dark"
			}
		})
		railBtn("settings-button", s.tr("Settings"), "mod+,", lucide.Settings(), s.settings, false, false, func() {
			s.openSettings(-1, "")
		})
	})
}

// springSessionShelf renders Zone 2B: the calm borderless session shelf resting directly
// on the L0 silver-ash plaid tray (only the selected/live session pops as a porcelain card).
func (s *desktop) springSessionShelf(c *ui.Context, p palette) {
	projects := s.sortedVisibleProjects()
	query := strings.ToLower(strings.TrimSpace(s.search))
	now := c.Now()
	var activeThreads, settledThreads []domain.Thread
	if len(s.snapshot.Projects) > 0 {
		activeThreads, settledThreads = s.splitInboxThreads(query)
	}
	liveThreads, dayGroups := s.groupSidebarThreads(activeThreads, now)
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion

	ui.Column(c.Key("spring-session-shelf")).Fill().MinHeight(0).Padding(2, 2, 0, 2).Gap(4).Children(func() {
		// Compact project selector strip when projects exist
		if len(projects) > 0 {
			ui.Row(c).FillWidth().Padding(0, 4, 2, 4).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
				ui.Box(c).Grow(1).MinWidth(0).Children(func() {
					s.sidebarProjectFilterPopover(c, p, true)
				})
				addBtn := ui.ButtonBase(c.Key("add-project")).Label(s.tr("Add project")).Size(24, 24).Radius(7).Center().
					Disabled(!s.connected).Cursor(ui.CursorPointer).Shrink(0)
				if addBtn.Hovered() {
					addBtn.Background(p.SurfaceRaised.Alpha(0.8))
				}
				addBtn.Children(func() { ui.Icon(c, lucide.FolderPlus()).FontSize(13.5).TextColor(p.TextSubtle) }).OnClick(s.pickProject)
				overlay.Tooltip(c, addBtn, s.tr("Add project"), overlay.TooltipProps{})
			})
		}

		// Inline search strip only when a query is active (otherwise Cmd+K / rail search keeps shelf airy)
		if s.search != "" || s.searchFocus {
			searchRow := ui.Row(c).FillWidth().Height(30).Padding(0, 7, 0, 9).Gap(6).Radius(9).
				AlignItems(ui.Center).Background(p.SurfaceRaised).Border(1, p.AccentFill.Alpha(0.40)).Shrink(0)
			searchRow.Children(func() {
				ui.Icon(c, lucide.Search()).FontSize(13).TextColor(p.TextSubtle).Shrink(0)
				in := ui.TextInputBase(c.Key("search-sessions"), &s.search).
					Placeholder(s.tr("Search sessions…")).PlaceholderColor(p.TextSubtle).
					Label(s.tr("Search sessions")).Grow(1).MinWidth(0).FontSize(12).TextColor(p.Text).FocusRing(false)
				if s.searchFocus {
					s.searchFocus = false
					in.Focus()
				}
				clr := ui.ButtonBase(c.Key("clear-search")).Label(s.tr("Clear search")).
					Size(18, 18).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
				if clr.Hovered() {
					clr.Background(p.SurfaceHover)
				}
				clr.Children(func() { ui.Icon(c, lucide.X()).FontSize(11).TextColor(p.TextMuted) }).
					OnClick(func() { s.search = "" })
			})
		}

		// ── ✦ 进行中 · N  +  [运行中] pill ──
		ui.Row(c).FillWidth().Padding(4, 6, 2, 6).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
			ui.Text(c, "✦").FontSize(10.5).TextColor(p.Accent2).SingleLine().Shrink(0)
			cntEl := ui.Text(c.Key("sb-live-count"), fmt.Sprintf("%s · %d", s.tr("In progress"), len(liveThreads))).
				FontSize(11).FontWeight(650).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Grow(1)
			if !reduceMotion && p.Transition.Duration >= 0 {
				cntEl.ContentTransition(ui.ContentTransition{Animation: &ui.Animation{Duration: 180 * time.Millisecond, Ease: ui.EaseOut}})
			}
			ro := ui.ButtonBase(c.Key("filter-running-only")).Label(s.tr("Running only")).
				Height(20).Padding(0, 7).Radius(10).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
			fg := p.TextSubtle
			if s.filterActiveOnly {
				ro.Background(p.AccentFill.Alpha(0.14)).Border(1, p.AccentFill.Alpha(0.36))
				fg = p.Primary
			} else if ro.Hovered() {
				ro.Background(p.SurfaceRaised).Border(1, p.Border)
				fg = p.Text
			} else {
				pillBg := ui.RGBA(255, 255, 255, 0.65)
				if p.Dark {
					pillBg = ui.RGBA(255, 255, 255, 0.06)
				}
				ro.Background(pillBg).Border(1, p.Border)
			}
			ro.Children(func() {
				ui.Text(c, s.tr("Running only")).FontSize(10.5).FontWeight(560).TextColor(fg).SingleLine()
			}).OnClick(func() { s.filterActiveOnly = !s.filterActiveOnly })
		})

		// Scrollable borderless session list directly on the plaid tray
		ui.Scroll(c).Grow(1).MinHeight(0).FillWidth().Children(func() {
			ui.Column(c).FillWidth().Padding(0, 2, 8, 2).Gap(3).Children(func() {
				if len(s.snapshot.Projects) == 0 {
					ui.Column(c).Margin(6, 4).Padding(18, 12).Gap(10).Radius(12).AlignItems(ui.Center).
						Background(p.SurfaceRaised.Alpha(0.85)).Border(1, p.BorderStrong).BorderStyle(ui.BorderDashed).Children(func() {
						ui.Text(c, s.tr("No projects yet.")).FontSize(12.5).FontWeight(600).TextColor(p.Text)
						ui.Text(c, s.tr("Import a local folder or Git repository to start creating sessions.")).
							FontSize(11.5).LineHeight(1.45).TextColor(p.TextMuted).TextAlign(ui.Center)
						nebulaSecondaryButton(c, p, "sidebar-empty-add-proj", s.tr("Add project"), lucide.FolderPlus(), 28, !s.connected, s.pickProject)
					})
					return
				}
				if len(activeThreads) == 0 {
					msg := s.tr("No sessions yet")
					if query != "" || len(s.activeFilterProjectIDs()) > 0 || s.filterActiveOnly {
						msg = s.tr("No matching sessions.")
					}
					ui.Box(c.Key("sb-empty-state")).FillWidth().Transition(sidebarGroupHeaderTransition(p, reduceMotion)).Children(func() {
						nebulaEmptyState(c, p, lucide.Search(), msg, "", "", nil)
					})
					return
				}
				groupTr := sidebarGroupHeaderTransition(p, reduceMotion)
				for _, th := range liveThreads {
					s.nebulaSessionRow(c, p, th, now, query)
				}
				for _, g := range dayGroups {
					if len(g.threads) == 0 {
						continue
					}
					ui.Row(c.Key("sb-group-"+g.key)).FillWidth().Height(24).Padding(6, 6, 0, 6).
						AlignItems(ui.Center).Shrink(0).Transition(groupTr).Children(func() {
						ui.Text(c, s.tr(g.label)).FontSize(10.5).FontWeight(640).TextColor(p.TextSubtle).SingleLine().Grow(1)
						ui.Text(c, fmt.Sprintf("%d", len(g.threads))).Font(defaultAppFont).FontSize(10).TextColor(p.TextSubtle).SingleLine()
					})
					for _, th := range g.threads {
						s.nebulaSessionRow(c, p, th, now, query)
					}
				}
			})
		})

		// Docked Settled drawer at bottom of shelf
		if len(settledThreads) > 0 {
			s.settledSection(c, p, settledThreads, query, now)
		}
	})
}

// springMainIsland renders Zone 3: the Elevated Floating Ivory Porcelain Stage Island
// containing the slim session sub-header, editorial conversation stream, optional collapsible
// terminal drawer, and floating halo composer.
func (s *desktop) springMainIsland(c *ui.Context, p palette, t domain.Thread, found bool, winH float32, reduceMotion, resetPanels bool) {
	islandBd := ui.Hex("#E2DED2")
	islandSh := ui.RGBA(36, 42, 53, 0.065)
	if p.Dark {
		islandBd = ui.RGBA(255, 255, 255, 0.11)
		islandSh = ui.RGBA(0, 0, 0, 0.45)
	}

	island := ui.Column(c.Key("spring-porcelain-island")).Fill().MinWidth(0).MinHeight(0).
		Radius(14).Clip().Border(1, islandBd).Shadow(0, 6, 22, 0, islandSh)
	island.Draw(func(pt *ui.Painter, r ui.Rect) {
		drawSpringIslandBg(pt, r, p.Dark, 14)
	})

	island.Children(func() {
		// ── Slim Island Session Sub-Header (38px) ──
		if found && !s.composingNew {
			subBg := ui.RGBA(255, 255, 255, 0.62)
			if p.Dark {
				subBg = ui.RGBA(255, 255, 255, 0.03)
			}
			changeFiles, added, removed := s.springChangeStats(t, found)
			ui.Row(c.Key("spring-island-hdr")).FillWidth().Height(38).Padding(0, 16).Gap(8).
				AlignItems(ui.Center).Shrink(0).
				Background(subBg).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				// Glowing Firefly crystal-mint status dot
				dotCol := p.AccentFill
				if state := s.threadState(t.ID); state == domain.Failed {
					dotCol = p.Danger
				}
				ui.Box(c).Size(7, 7).Radius(3.5).Background(dotCol).Shadow(0, 0, 0, 2.5, dotCol.Alpha(0.22)).Shrink(0)
				ui.Text(c, t.Title).FontSize(13).FontWeight(660).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0).Shrink(1)
				if t.TaskID != "" {
					display.Tag(c, s.tr("Worker"), display.TagProps{
						Color: display.TagInfo,
						Size:  ltheme.Small,
						Round: true,
					})
				}
				ui.Spacer(c)
				if state := s.threadState(t.ID); state == domain.NeedsReconcile {
					statusPill(c, s.state(state), p.Warning, p.WarningSurface, false)
				}
				if changeFiles > 0 {
					diffBtn := ui.ButtonBase(c.Key("spring-inline-diff")).Label(s.tr("Changes")).
						Height(23).Padding(0, 9).Gap(6).Radius(11.5).AlignItems(ui.Center).Shrink(0).
						Cursor(ui.CursorPointer).Background(p.AccentFill.Alpha(0.09)).
						Border(1, p.AccentFill.Alpha(0.32)).Transition(p.Transition)
					if diffBtn.Hovered() {
						diffBtn.Background(p.AccentFill.Alpha(0.16)).BorderColor(p.AccentFill)
					}
					diffBtn.Children(func() {
						filesLbl := fmt.Sprintf("%d files", changeFiles)
						if s.isZH() {
							filesLbl = fmt.Sprintf("%d 个文件", changeFiles)
						}
						ui.Text(c, filesLbl).FontSize(10.5).FontWeight(580).TextColor(p.TextMuted).SingleLine()
						renderDiffDeltaPair(c, p, added, removed, 10.5, 650)
					}).OnClick(func() {
						s.prefs.ShowWorkspace = !s.prefs.ShowWorkspace
						if s.prefs.ShowWorkspace {
							s.page = 1
							s.refreshPanel()
						}
					})
				}
			})
		}

		// ── Main Stage Content (New Session OR Conversation + Collapsible Bottom Terminal) ──
		if s.composingNew {
			s.newSessionCanvas(c, p)
			return
		}

		chkWrap := ui.Column(c.Key("spring-checks-stage")).Grow(1).Fill().MinWidth(0).MinHeight(0)
		chkOpen := s.prefs.ShowChecks && found
		chkProg := panelRevealProgress(chkWrap, "spring-checks-open", chkOpen, reduceMotion, resetPanels)
		chkWrap.Children(func() {
			if chkOpen && chkProg >= 0.995 {
				ui.SplitVerticalPercent(c.Key("spring-terminal-split"), &s.prefs.TerminalSplit,
					func() { s.conversation(c, p, t, found) },
					func() { s.bottom(c, p, t, false) },
				).Grow(1).MinHeight(0).Fill()
			} else if chkProg > 0.005 && found {
				availH := max(winH-110, 320)
				chkTargetH := clampF32(availH*(1-s.prefs.TerminalSplit/100), 170, max(210, availH*0.58))
				ui.Column(c.Key("spring-conv-slot")).Grow(1).FillWidth().MinWidth(0).MinHeight(0).Children(func() {
					s.conversation(c, p, t, found)
				})
				ui.Box(c.Key("spring-term-anim")).FillWidth().Height(chkTargetH * chkProg).Clip().Shrink(0).Children(func() {
					ui.Box(c).FillWidth().Height(chkTargetH).
						Opacity(clampF32(chkProg*1.15, 0, 1)).
						Translate(0, (1-chkProg)*18).Children(func() {
						s.bottom(c, p, t, false)
					})
				})
			} else {
				s.conversation(c, p, t, found)
			}
		})
	})
}
