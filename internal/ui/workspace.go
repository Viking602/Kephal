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
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	"vortex/internal/ui/kubai"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

const (
	wsPageFiles    = 0
	wsPageChanges  = 1
	wsPageRuns     = 2
	wsPageHandoffs = 3
	wsPageBrowser  = 4
	wsPagePR       = 5
	wsPageIssues   = 6
	wsPageLauncher = 7
)

type wsTabMeta struct {
	page     int
	labelKey string
	shortKey string
	descKey  string
	hotkey   string
	icon     func() *ui.SVG
}

var workspacePanelCatalog = []wsTabMeta{
	{page: wsPageFiles, labelKey: "Files", shortKey: "Files", descKey: "Browse files, edit code, and preview Markdown", hotkey: "F", icon: kubai.Folder},
	{page: wsPageChanges, labelKey: "Changes", shortKey: "Changes", descKey: "Inspect working tree diffs and review changes", hotkey: "D", icon: kubai.FileDiff},
	{page: wsPagePR, labelKey: "Pull Requests", shortKey: "PR", descKey: "Review PRs, replies, CI monitor & repair, and merge", hotkey: "P", icon: kubai.GitPullRequest},
	{page: wsPageIssues, labelKey: "Issues", shortKey: "Issues", descKey: "Browse, reply to, and dispatch GitHub Issues to Agent", hotkey: "I", icon: kubai.CircleAlert},
	{page: wsPageBrowser, labelKey: "Browser", shortKey: "Browser", descKey: "Preview local dev servers and web pages", hotkey: "B", icon: kubai.Globe},
	{page: wsPageRuns, labelKey: "Runs short", shortKey: "Runs short", descKey: "Inspect agent turns and verification checks", hotkey: "R", icon: kubai.Activity},
	{page: wsPageHandoffs, labelKey: "Handoffs", shortKey: "Handoffs", descKey: "Inspect delegated tasks and handoffs", hotkey: "H", icon: kubai.GitFork},
}

func workspaceTabMetaFor(page int) (wsTabMeta, bool) {
	for _, m := range workspacePanelCatalog {
		if m.page == page {
			return m, true
		}
	}
	return wsTabMeta{}, false
}

func isMarkdownPath(p string) bool {
	switch strings.ToLower(path.Ext(strings.TrimSpace(p))) {
	case ".md", ".markdown", ".mdx":
		return true
	default:
		return false
	}
}

func (s *desktop) ensureWorkspaceTabsInit() {
	if s.wsOpenTabs == nil {
		s.wsOpenTabs = []int{wsPageFiles, wsPageChanges, wsPagePR, wsPageIssues}
	}
	if s.page != wsPageLauncher {
		if _, ok := workspaceTabMetaFor(s.page); ok {
			found := false
			for _, p := range s.wsOpenTabs {
				if p == s.page {
					found = true
					break
				}
			}
			if !found {
				s.wsOpenTabs = append(s.wsOpenTabs, s.page)
			}
		}
	}
}

func (s *desktop) openWorkspacePage(page int) {
	s.ensureWorkspaceTabsInit()
	if page == wsPageLauncher {
		if s.page != wsPageLauncher {
			s.wsPrevPage = s.page
		}
		s.page = wsPageLauncher
		return
	}
	found := false
	for _, p := range s.wsOpenTabs {
		if p == page {
			found = true
			break
		}
	}
	if !found {
		s.wsOpenTabs = append(s.wsOpenTabs, page)
		s.wsTabScroll.X = math.MaxFloat32
	}
	s.page = page
	s.refreshPanel()
}

func (s *desktop) toggleWorkspaceLauncher() {
	s.ensureWorkspaceTabsInit()
	if s.page == wsPageLauncher {
		if len(s.wsOpenTabs) > 0 {
			target := s.wsPrevPage
			valid := false
			for _, p := range s.wsOpenTabs {
				if p == target {
					valid = true
					break
				}
			}
			if !valid {
				target = s.wsOpenTabs[0]
			}
			s.page = target
			s.refreshPanel()
		}
		return
	}
	s.wsPrevPage = s.page
	s.page = wsPageLauncher
}

func (s *desktop) closeWorkspaceTab(page int) {
	s.ensureWorkspaceTabsInit()
	idx := -1
	for i, p := range s.wsOpenTabs {
		if p == page {
			idx = i
			break
		}
	}
	if idx < 0 {
		return
	}
	s.wsOpenTabs = append(s.wsOpenTabs[:idx], s.wsOpenTabs[idx+1:]...)
	if s.page == page {
		if len(s.wsOpenTabs) == 0 {
			s.page = wsPageLauncher
		} else {
			nextIdx := idx
			if nextIdx >= len(s.wsOpenTabs) {
				nextIdx = len(s.wsOpenTabs) - 1
			}
			s.page = s.wsOpenTabs[nextIdx]
			s.refreshPanel()
		}
	}
}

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
	s.ensureWorkspaceTabsInit()
	pv := s.panel(t.ID)
	proj := s.projectFor(t.ProjectID)
	showWT := showsWorktreeContext(t, proj)

	ui.Column(c.Key(t.ID + "/workspace")).Fill().Grow(1).MinWidth(0).MinHeight(0).
		Background(p.Sidebar).BorderWidth(0, 0, 0, 1).BorderColor(p.SidebarBorder).Children(func() {
		// Cindy + T3 inspired 2-row Right Dock Chrome:
		// Row 1: [+] Launcher | Dynamic Closeable Panel Tabs | [↗↙ Expand] [× Hide]
		// Row 2: Slim Workspace Context Strip (branch/worktree pill, GitHub repo chip, quick OS actions)
		ui.Column(c).Padding(7, 10, 5, 10).Gap(5).Shrink(0).
			BorderWidth(0, 0, 1, 0).BorderColor(p.SidebarBorder).Children(func() {
			// Row 1: Dock tab strip with '+' panel launcher and expand/close actions
			ui.Row(c.Key("workspace-dock-bar")).FillWidth().Height(28).AlignItems(ui.Center).Gap(4).Children(func() {
				launcherActive := s.page == wsPageLauncher
				addBtn := ui.ButtonBase(c.Key("ws-open-launcher")).Label(s.tr("Open panel")).
					Size(24, 24).Radius(6.5).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
				addIconCol := p.IconMuted
				if launcherActive {
					addBtn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.38))
					addIconCol = p.Accent
				} else if addBtn.Hovered() {
					addBtn.Background(p.SidebarRowHover).Border(1, p.BorderSubtle)
					addIconCol = p.Text
				} else {
					addBtn.Background(p.Canvas.Alpha(0.55)).Border(1, p.BorderSubtle)
				}
				addBtn.Children(func() {
					ui.Icon(c, kubai.Plus()).FontSize(13.5).TextColor(addIconCol)
				}).OnClick(func() { s.toggleWorkspaceLauncher() })
				overlay.Tooltip(c, addBtn, s.tr("Open panel"), overlay.TooltipProps{})

				// Dynamic open panel tabs (horizontally scrollable when many tabs are open)
				ui.ScrollHorizontal(c.Key("workspace-tabs-scroll")).TrackScroll(&s.wsTabScroll).Scrollbars(false).Grow(1).MinWidth(0).Height(28).Children(func() {
					ui.Row(c.Key("workspace-tabs")).Height(28).Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
						for _, tabPage := range s.wsOpenTabs {
							meta, ok := workspaceTabMetaFor(tabPage)
							if !ok {
								continue
							}
							idx := tabPage
							active := s.page == idx
							label := s.tr(meta.shortKey)
							var badge string
							var dotColor ui.Color
							hasDot := false
							switch idx {
							case wsPageChanges:
								badge = countBadge(len(pv.changes))
							case wsPageHandoffs:
								badge = countBadge(len(s.snapshot.Tasks))
							case wsPagePR:
								if pv.gh.prLoaded {
									badge = countBadge(len(pv.gh.prList))
								}
								if pv.gh.prDetail != nil {
									switch pv.gh.prDetail.CheckSummary {
									case "fail":
										dotColor, hasDot = p.Danger, true
									case "pending":
										dotColor, hasDot = p.Warning, true
									case "pass":
										dotColor, hasDot = p.Success, true
									}
								} else {
									for _, pr := range pv.gh.prList {
										if pr.IsCurrentBranch {
											switch pr.CheckSummary {
											case "fail":
												dotColor, hasDot = p.Danger, true
											case "pending":
												dotColor, hasDot = p.Warning, true
											case "pass":
												dotColor, hasDot = p.Success, true
											}
											break
										}
									}
								}
								if pv.gh.prWatchEnabled && !hasDot {
									dotColor, hasDot = p.Accent, true
								}
							case wsPageIssues:
								if pv.gh.issueLoaded {
									badge = countBadge(len(pv.gh.issueList))
								}
							}

							pill := ui.Row(c.Key(fmt.Sprintf("ws-tab-%d", idx))).Height(24).Padding(0, 5, 0, 7).Gap(4).
								Radius(7).AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
							fg := p.TextMuted
							icCol := p.IconMuted
							if active {
								pill.Background(p.SurfaceRaised).Border(1, p.BorderStrong.Alpha(0.75))
								fg = p.Text
								icCol = p.Accent
							} else if pill.Hovered() {
								pill.Background(p.SidebarRowHover).Border(1, p.BorderSubtle)
								fg = p.Text
								icCol = p.TextMuted
							} else {
								pill.Border(1, ui.Transparent)
							}
							var closeClicked bool
							pill.Children(func() {
								ui.Icon(c, meta.icon()).FontSize(12).TextColor(icCol).Shrink(0)
								fw := 490
								if active {
									fw = 610
								}
								ui.Text(c, label).FontSize(11.5).FontWeight(fw).TextColor(fg).SingleLine()
								if hasDot {
									ui.Box(c).Size(6, 6).Radius(3).Background(dotColor).Shrink(0)
								}
								if badge != "" {
									badgeBg := p.SurfaceHover
									badgeFg := p.TextMuted
									if active {
										badgeBg = p.AccentSurface
										badgeFg = p.Accent
									}
									ui.Text(c, badge).FontSize(9.5).FontWeight(640).FontFeatures("tnum").
										TextColor(badgeFg).Padding(0, 4).Radius(999).Background(badgeBg).SingleLine()
								}
								showClose := active || pill.Hovered()
								if showClose {
									cl := ui.ButtonBase(c.Key(fmt.Sprintf("ws-tab-close-%d", idx))).Label(s.tr("Close tab")).
										Size(15, 15).Radius(4).Center().Shrink(0).Cursor(ui.CursorPointer)
									clCol := p.TextSubtle
									if cl.Hovered() {
										cl.Background(p.SurfaceHover)
										clCol = p.Text
									}
									cl.Children(func() {
										ui.Icon(c, kubai.X()).FontSize(9.5).TextColor(clCol)
									})
									if cl.Clicked() {
										closeClicked = true
										s.closeWorkspaceTab(idx)
									}
								}
							})
							if pill.Clicked() && !closeClicked {
								s.page = idx
								s.refreshPanel()
							}
						}
					})
				})

				// Right window controls: Expand/Restore split + Hide workspace
				expIcon := kubai.Maximize2()
				expTip := s.tr("Expand panel")
				if s.wsExpanded {
					expIcon = kubai.Minimize2()
					expTip = s.tr("Restore split")
				}
				expBtn := ui.ButtonBase(c.Key("ws-toggle-expand")).Label(expTip).
					Size(24, 24).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
				expCol := p.IconMuted
				if s.wsExpanded {
					expBtn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.35))
					expCol = p.Accent
				} else if expBtn.Hovered() {
					expBtn.Background(p.SidebarRowHover)
					expCol = p.Text
				}
				expBtn.Children(func() {
					ui.Icon(c, expIcon).FontSize(12.5).TextColor(expCol)
				}).OnClick(func() {
					s.wsExpanded = !s.wsExpanded
					if !s.wsExpanded && len(s.wsOpenTabs) > 1 && s.page == s.wsOpenTabs[len(s.wsOpenTabs)-1] {
						s.wsTabScroll.X = math.MaxFloat32
					}
				})
				overlay.Tooltip(c, expBtn, expTip, overlay.TooltipProps{})

				closeBtn := ui.ButtonBase(c.Key("close-workspace")).Label(s.tr("Hide workspace")).
					Size(24, 24).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
				if closeBtn.Hovered() {
					closeBtn.Background(p.SidebarRowHover)
				}
				closeBtn.Children(func() {
					ui.Icon(c, kubai.X()).FontSize(13.5).TextColor(p.IconMuted)
				}).OnClick(func() {
					s.prefs.ShowWorkspace = false
					s.wsExpanded = false
				})
				overlay.Tooltip(c, closeBtn, s.tr("Hide workspace"), overlay.TooltipProps{Hotkey: "mod+\\"})
			})

			// Row 2: Slim workspace identity & quick OS actions
			ui.Row(c).Height(22).AlignItems(ui.Center).Gap(6).Children(func() {
				headerBranch := displayThreadBranch(t, proj)
				if showWT && strings.TrimSpace(t.Branch) != "" {
					headerBranch = t.Branch
				}
				wsIcon := kubai.GitBranch()
				if headerBranch == "" {
					wsIcon = kubai.Folder()
				}
				label := shortWorkspaceLabel(headerBranch, proj.Name, s.tr("Workspace"))
				tip := t.Worktree
				if headerBranch != "" && t.Worktree != "" {
					tip = headerBranch + "\n" + t.Worktree
				} else if headerBranch != "" {
					tip = headerBranch
				}
				pill := ui.Row(c).Height(20).Padding(0, 7).Gap(5).Radius(6).AlignItems(ui.Center).
					Background(p.Canvas.Alpha(0.65)).Border(1, p.BorderSubtle).MinWidth(0)
				pill.Children(func() {
					ui.Icon(c, wsIcon).FontSize(11).TextColor(p.Accent).Shrink(0)
					ui.Text(c, label).Font(p.CodeFont).FontSize(11).FontWeight(560).TextColor(p.Text).
						SingleLine().Ellipsis("…").MinWidth(0)
				})
				if tip != "" {
					overlay.Tooltip(c, pill, tip, overlay.TooltipProps{})
				}

				if pv.gh.repoSlug != "" {
					repoChip := ui.ButtonBase(c.Key("ws-repo-chip")).Label(pv.gh.repoSlug).
						Height(20).Padding(0, 6).Gap(4).Radius(6).AlignItems(ui.Center).MinWidth(0).Shrink(1).
						Background(p.Surface.Alpha(0.75)).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
					if repoChip.Hovered() {
						repoChip.Background(p.SurfaceHover).BorderColor(p.Accent.Alpha(0.4))
					}
					repoChip.Children(func() {
						ui.Icon(c, kubai.GitPullRequest()).FontSize(10.5).TextColor(p.TextSubtle).Shrink(0)
						ui.Text(c, pv.gh.repoSlug).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0)
					}).OnClick(func() { s.openWorkspacePage(wsPagePR) })
				}

				if showWT && proj.HasChanges {
					warnBadge := ui.Box(c).Size(20, 20).Radius(5).Center().Shrink(0).
						Background(p.WarningSurface.Alpha(0.75)).Border(1, p.Warning.Alpha(0.28))
					warnBadge.Children(func() {
						ui.Icon(c, kubai.TriangleAlert()).FontSize(11).TextColor(p.Warning)
					})
					overlay.Tooltip(c, warnBadge, s.tr("Original checkout has changes")+" — "+s.tr("The imported repository has local changes. This worktree starts from its committed baseline."), overlay.TooltipProps{})
				}

				ui.Spacer(c)

				if t.Worktree != "" {
					openBtn := ui.ButtonBase(c.Key("ws-open-finder")).Label(s.tr("Open in Finder")).
						Size(22, 20).Radius(5).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
					if openBtn.Hovered() {
						openBtn.Background(p.SidebarRowHover)
					}
					openBtn.Children(func() {
						ui.Icon(c, kubai.FolderOpen()).FontSize(12).TextColor(p.IconMuted)
					}).OnClick(func() { s.openFolderInOS(t.Worktree) })
					overlay.Tooltip(c, openBtn, s.tr("Open in Finder"), overlay.TooltipProps{})

					copyTip := s.tr("Copy folder path")
					if showWT {
						copyTip = s.tr("Copy worktree path")
					}
					cp := action.CopyButton(c.Key("copy-worktree"), t.Worktree, action.CopyButtonProps{Size: ltheme.Small})
					overlay.Tooltip(c, cp, copyTip, overlay.TooltipProps{})
				}
			})
		})

		if pv.issue != "" {
			s.pushErrorToast(pv.issue)
			pv.issue = ""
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
				case wsPageFiles:
					s.filePanel(c, p, t, pv)
				case wsPageChanges:
					s.diffPanel(c, p, t, pv)
				case wsPageRuns:
					s.runPanel(c, p, t)
				case wsPageHandoffs:
					s.tasks(c, p, t)
				case wsPageBrowser:
					s.browser(c, p, t, &pv.browser)
				case wsPagePR:
					s.prPanel(c, p, t, pv)
				case wsPageIssues:
					s.issuePanel(c, p, t, pv)
				case wsPageLauncher:
					s.workspaceLauncher(c, p, t, pv)
				default:
					s.filePanel(c, p, t, pv)
				}
			})
		})
	})
}

// workspaceLauncher renders the Cindy & T3 inspired "Open Panel" quick-picker inside the right dock.
func (s *desktop) workspaceLauncher(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	isOpen := func(pg int) bool {
		for _, openP := range s.wsOpenTabs {
			if openP == pg {
				return true
			}
		}
		return false
	}

	launcher := ui.Scroll(c.Key("ws-launcher-scroll")).Focusable().Grow(1).FillWidth().MinHeight(0)
	if !s.settings && !s.paletteOpen && !s.picker.open && !s.needsConfirm {
		switch {
		case launcher.Shortcut(0, ui.KeyF):
			s.openWorkspacePage(wsPageFiles)
		case launcher.Shortcut(0, ui.KeyD):
			s.openWorkspacePage(wsPageChanges)
		case launcher.Shortcut(0, ui.KeyP):
			s.openWorkspacePage(wsPagePR)
		case launcher.Shortcut(0, ui.KeyI):
			s.openWorkspacePage(wsPageIssues)
		case launcher.Shortcut(0, ui.KeyB):
			s.openWorkspacePage(wsPageBrowser)
		case launcher.Shortcut(0, ui.KeyR):
			s.openWorkspacePage(wsPageRuns)
		case launcher.Shortcut(0, ui.KeyH):
			s.openWorkspacePage(wsPageHandoffs)
		case launcher.Shortcut(0, ui.KeyT):
			if !s.workbench.cliMode && s.workbench.mode == workbenchSessions {
				s.toggleTerminal(t)
				s.toggleWorkspaceLauncher()
			}
		}
	}
	launcher.Children(func() {
		ui.Column(c).FillWidth().Padding(24, 18, 28, 18).AlignItems(ui.Center).Children(func() {
			ui.Column(c).FillWidth().MaxWidth(360).Gap(10).Children(func() {
				ui.Column(c).Gap(3).Padding(0, 4, 6, 4).Children(func() {
					ui.Text(c, s.tr("Open panel")).FontSize(14).FontWeight(650).TextColor(p.Text)
					ui.Text(c, s.tr("Choose a panel to open, or press its shortcut key")).FontSize(11.5).TextColor(p.TextSubtle)
				})

				renderRow := func(key, title, desc, hotkey string, icon *ui.SVG, open bool, badge string, onClick func()) {
					row := ui.ButtonBase(c.Key("ws-launch-"+key)).Label(title).
						FillWidth().MinHeight(46).Padding(8, 11).Gap(10).Radius(10).AlignItems(ui.Center).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					if row.Hovered() {
						row.Background(p.SurfaceRaised).Border(1, p.BorderStrong.Alpha(0.7))
					} else {
						row.Background(p.Canvas.Alpha(0.45)).Border(1, p.BorderSubtle)
					}
					row.Children(func() {
						tileBg := p.Surface
						icCol := p.IconMuted
						if open || row.Hovered() {
							tileBg = p.AccentSurface
							icCol = p.Accent
						}
						ui.Box(c).Size(28, 28).Radius(8).Center().Shrink(0).Background(tileBg).Children(func() {
							ui.Icon(c, icon).FontSize(14).TextColor(icCol)
						})
						ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
							ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
								ui.Text(c, title).FontSize(12.5).FontWeight(590).TextColor(p.Text).SingleLine()
								if open {
									ui.Box(c).Size(5.5, 5.5).Radius(3).Background(p.Accent).Shrink(0)
								}
								if badge != "" {
									ui.Text(c, badge).FontSize(10).FontWeight(620).FontFeatures("tnum").
										TextColor(p.Accent).Padding(0, 5).Radius(999).Background(p.AccentSurface).SingleLine()
								}
							})
							ui.Text(c, desc).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
						})
						ui.Box(c).MinWidth(22).Height(22).Padding(0, 6).Radius(6).Center().Shrink(0).
							Background(p.Surface).Border(1, p.Border).Children(func() {
							ui.Text(c, hotkey).Font(p.CodeFont).FontSize(10.5).FontWeight(640).TextColor(p.TextMuted).SingleLine()
						})
					}).OnClick(onClick)
				}

				for _, item := range workspacePanelCatalog {
					it := item
					var badge string
					switch it.page {
					case wsPageChanges:
						badge = countBadge(len(pv.changes))
					case wsPagePR:
						if pv.gh.prLoaded {
							badge = countBadge(len(pv.gh.prList))
						}
					case wsPageIssues:
						if pv.gh.issueLoaded {
							badge = countBadge(len(pv.gh.issueList))
						}
					case wsPageHandoffs:
						badge = countBadge(len(s.snapshot.Tasks))
					}
					renderRow(
						fmt.Sprintf("page-%d", it.page),
						s.tr(it.labelKey),
						s.tr(it.descKey),
						it.hotkey,
						it.icon(),
						isOpen(it.page),
						badge,
						func() { s.openWorkspacePage(it.page) },
					)
				}

				// Terminal quick entry (T3-style shortcut T)
				if !s.workbench.cliMode && s.workbench.mode == workbenchSessions {
					renderRow(
						"terminal",
						s.tr("Terminal"),
						s.tr("Toggle integrated session terminal"),
						"T",
						kubai.SquareTerminal(),
						s.prefs.ShowChecks && s.prefs.BottomTab == 1,
						"",
						func() {
							s.toggleTerminal(t)
							s.toggleWorkspaceLauncher()
						},
					)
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
	case wsPageFiles:
		s.loadFiles(targetID, pv.dir)
	case wsPageChanges:
		s.loadChangesFor(targetID, true)
	case wsPagePR:
		s.loadGitHubPRs(targetID, false)
	case wsPageIssues:
		s.loadGitHubIssues(targetID, false)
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
				s.pushErrorToast(err.Error())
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
				ui.Icon(c, kubai.ArrowLeft()).FontSize(13).TextColor(upFg)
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
					ui.Icon(c, kubai.ChevronRight()).FontSize(11).TextColor(p.TextSubtle.Alpha(0.65)).Shrink(0)
				}
				for idx := startCrumb; idx < len(crumbs); idx++ {
					cr := crumbs[idx]
					isLast := idx == len(crumbs)-1
					if idx > startCrumb {
						ui.Icon(c, kubai.ChevronRight()).FontSize(11).TextColor(p.TextSubtle.Alpha(0.65)).Shrink(0)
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
				ui.Icon(c, kubai.RefreshCw()).FontSize(12.5).TextColor(p.IconMuted)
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
			ui.Icon(c, kubai.Search()).FontSize(12.5).TextColor(p.TextSubtle).Shrink(0)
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
					ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.TextMuted)
				}).OnClick(func() { pv.fileFilter = "" })
			}
		})
	})

	if len(pv.files) == 0 && !pv.busy && pv.loaded {
		if p.Nebula {
			nebulaEmptyState(c, p, kubai.Folder(), s.tr("This folder is empty."), "", "", nil)
		} else {
			display.Empty(c, display.EmptyProps{
				Icon:  kubai.Folder(),
				Title: s.tr("This folder is empty."),
			})
		}
		return
	}
	if len(filtered) == 0 && q != "" {
		if p.Nebula {
			nebulaEmptyState(c, p, kubai.Search(), s.tr("No matching files"), "", "", nil)
		} else {
			display.Empty(c, display.EmptyProps{
				Icon:  kubai.Search(),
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
					ui.Icon(c, kubai.Folder()).FontSize(14).TextColor(p.Accent).Shrink(0)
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
				ui.Icon(c, kubai.ChevronRight()).FontSize(12).TextColor(chevCol).Shrink(0)
			} else if hovered {
				cpBtn := ui.ButtonBase(c.Key("fcopy-"+f.Path)).Label(s.tr("Copy relative path")).
					Size(22, 22).Radius(5).Center().Shrink(0).Cursor(ui.CursorPointer)
				if cpBtn.Hovered() {
					cpBtn.Background(p.SidebarRowSelected)
				}
				cpBtn.Children(func() {
					ui.Icon(c, kubai.Copy()).FontSize(11.5).TextColor(p.IconMuted)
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
				s.pushErrorToast(err.Error())
				return
			}
			pv.file, pv.edit = result, nil
			if isMarkdownPath(result.Path) && !result.Binary {
				pv.mdPreview = true
				pv.mdPreviewPath = result.Path
			} else {
				pv.mdPreview = false
				pv.mdPreviewPath = ""
			}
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
	isMDFile := !pv.file.Binary && isMarkdownPath(pv.file.Path)
	if isMDFile && pv.mdPreviewPath != pv.file.Path {
		pv.mdPreview = true
		pv.mdPreviewPath = pv.file.Path
	}
	var imgAbsPath string
	var imgSrc ui.ImageSource
	var imgSize int64
	if isImgFile {
		imgAbsPath = filepath.Join(t.Worktree, filepath.FromSlash(pv.file.Path))
		imgSrc, imgSize, _ = loadPreviewImageSource(imgAbsPath)
	}
	ui.Row(c).Padding(6, 10).Gap(6).AlignItems(ui.Center).Shrink(0).
		BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		toolbarIconBtn(c, p, "file-close", s.tr("Back to files"), "", kubai.ChevronLeft(), false, false).OnClick(func() {
			closeFile := func() {
				pv.file, pv.edit, pv.issue, pv.requestFile = workspace.File{}, nil, "", ""
				pv.mdPreview, pv.mdPreviewPath = false, ""
			}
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
		if isMDFile {
			ui.Row(c.Key("ws-md-mode-seg")).Padding(2).Gap(2).Radius(8).Background(p.Surface).Border(1, p.BorderSubtle).Shrink(0).Children(func() {
				prevBtn := ui.ButtonBase(c.Key("ws-md-mode-preview")).Label(s.tr("Preview")).
					Height(22).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
				pFg := p.TextMuted
				pW := 500
				if pv.mdPreview {
					prevBtn.Background(p.SurfaceRaised).Border(1, p.BorderStrong)
					pFg = p.Accent
					pW = 620
				} else if prevBtn.Hovered() {
					prevBtn.Background(p.SurfaceHover)
				}
				prevBtn.Children(func() {
					ui.Icon(c, kubai.Eye()).FontSize(11.5).TextColor(pFg).Shrink(0)
					ui.Text(c, s.tr("Preview")).FontSize(11).FontWeight(pW).TextColor(pFg).SingleLine()
				}).OnClick(func() { pv.mdPreview = true })

				srcBtn := ui.ButtonBase(c.Key("ws-md-mode-source")).Label(s.tr("Source")).
					Height(22).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
				sFg := p.TextMuted
				sW := 500
				if !pv.mdPreview {
					srcBtn.Background(p.SurfaceRaised).Border(1, p.BorderStrong)
					sFg = p.Text
					sW = 620
				} else if srcBtn.Hovered() {
					srcBtn.Background(p.SurfaceHover)
				}
				srcBtn.Children(func() {
					ui.Icon(c, kubai.Code()).FontSize(11.5).TextColor(sFg).Shrink(0)
					ui.Text(c, s.tr("Source")).FontSize(11).FontWeight(sW).TextColor(sFg).SingleLine()
				}).OnClick(func() { pv.mdPreview = false })
			})
		}
		if isImgFile {
			lobeBtn(c, p, "open-img-viewer", s.tr("Open in viewer"), btnOpts{
				Variant: action.Default,
				Size:    ltheme.Small,
				Icon:    kubai.Maximize2(),
			}).OnClick(func() {
				s.openWorkspaceImageGallery(t, pv, pv.file.Path)
			})
		} else {
			toolbarIconBtn(c, p, "reload-file", s.tr("Reload"), "", kubai.RefreshCw(), false, pv.busy).OnClick(func() {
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
					Icon:  kubai.ImageOff(),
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
			Icon:  kubai.File(),
			Title: s.tr("This file is binary."),
		})
		return
	}
	if isMDFile && pv.mdPreview {
		mdText := pv.file.Text
		if pv.edit != nil {
			mdText = pv.edit.Buffer.String()
		}
		ui.Scroll(c.Key("ws-md-preview-scroll-"+pv.file.Path)).Grow(1).FillWidth().MinHeight(0).Background(p.Canvas).Children(func() {
			ui.Column(c).FillWidth().Padding(16, 18, 28, 18).Gap(8).Children(func() {
				if strings.TrimSpace(mdText) == "" {
					ui.Text(c, s.tr("Empty Markdown document")).FontSize(12.5).TextColor(p.TextSubtle)
					return
				}
				s.chatMarkdown(c, t, "ws-md-doc/"+pv.file.Path, mdText, lmarkdown.MarkdownProps{
					Variant:    lmarkdown.Default,
					FontSize:   13.5,
					LineHeight: 1.66,
				})
			})
		})
		return
	}
	if pv.edit == nil {
		buf := editor.NewBuffer(pv.file.Text)
		buf.SetLanguage(editor.LanguageFor(pv.file.Path))
		pv.edit = &editor.State{Buffer: buf, Font: ui.Font{Family: s.codeFontFamily(), Size: 13}, SoftWrap: true}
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
			s.pushErrorToast(err.Error())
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
				s.pushErrorToast(err.Error())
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
				pv.diff = nil
				s.pushErrorToast(err.Error())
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
			toolbarIconBtn(c, p, "changes-back", s.tr("Back to changes"), "", kubai.ChevronLeft(), false, false).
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
				diffIcon := kubai.Columns2()
				diffTip := s.tr("Split diff")
				if s.prefs.DiffSplit {
					diffIcon = kubai.AlignLeft()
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
		toolbarIconBtn(c, p, "refresh-changes", s.tr("Refresh"), "", kubai.RefreshCw(), false, pv.listingChanges).
			OnClick(func() { s.loadChanges(false) })
	})

	if pv.binaryDiff {
		display.Empty(c, display.EmptyProps{
			Icon:  kubai.FileDiff(),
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
				nebulaEmptyState(c, p, kubai.Folder(), s.tr("Plain folder mode"),
					s.tr("This directory does not have a Git baseline yet. Files and terminal work directly in the folder."), "", nil)
			} else {
				display.Empty(c, display.EmptyProps{
					Icon:        kubai.Folder(),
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
				nebulaEmptyState(c, p, kubai.CircleCheck(), s.tr("Working tree clean"),
					cleanDesc, "", nil)
			} else {
				display.Empty(c, display.EmptyProps{
					Icon:        kubai.CircleCheck(),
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
							ui.Icon(c, kubai.Terminal()).FontSize(14).TextColor(p.IconMuted).Shrink(0)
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
					Icon:  kubai.Activity(),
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
						Prefix:      kubai.Terminal(),
						Variant:     field.InputOutlined,
						Size:        ltheme.Middle,
					}).Label(s.tr("Verification command")).Font(p.CodeFont)
				})
				lobeBtn(c, p, "run-check", s.tr("Run check"), btnOpts{
					Variant:  action.Primary,
					Size:     ltheme.Middle,
					Icon:     kubai.Play(),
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
