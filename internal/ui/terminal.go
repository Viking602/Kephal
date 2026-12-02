package ui

import (
	"context"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

func (s *desktop) openTerminal(id string) {
	pv := s.panel(id)
	if pv.terminalClosing {
		pv.terminalOpenAfterClose = true
		if !pv.terminalBusy {
			s.stopTerminal(id, pv)
		}
		return
	}
	if pv.terminalBusy || (pv.terminal != nil && !pv.terminal.allExited()) || s.ctx == nil {
		return
	}
	pv.terminalBusy = true
	pv.terminalIssue = ""
	reopen := pv.terminal != nil
	if pv.terminalAttachment == "" {
		pv.terminalAttachment = domain.ID()
	}
	token := pv.terminalAttachment
	colors := s.prefs.TerminalAppearance.resolve(s.framePalette).defaultColors()
	go func() {
		params := func(control app.TerminalControl) any {
			return app.TerminalParams{ThreadID: id, Attachment: token, Reopen: reopen && control.Protocol != 0, TerminalControl: control}
		}
		var view *nativeTerminalView
		var err error
		view, err = s.attachNativeTerminal(s.ctx, "terminal.", colors, params, func() {
			s.post(func() {
				if pv.terminal == view {
					pv.terminal = nil
				}
			})
		})
		s.post(func() { s.finishOpenTerminal(id, pv, view, err) })
	}()
}

func (s *desktop) finishOpenTerminal(id string, pv *panelView, view *nativeTerminalView, err error) {
	pv.terminalBusy = false
	if pv.terminalClosing || s.panels[id] != pv {
		if view != nil {
			view.Close()
		}
		s.stopTerminal(id, pv)
		return
	}
	if err != nil {
		s.pushErrorToast(err.Error())
		return
	}
	if pv.terminal != nil {
		pv.terminal.Close()
	}
	pv.terminal = view
	view.start()
}

func (s *desktop) closeTerminal(id string) {
	pv := s.panel(id)
	pv.terminalCloseGeneration++
	pv.terminalOpenAfterClose = false
	pv.terminalClosing = true
	pv.terminalIssue = ""
	if pv.terminal != nil {
		pv.terminal.Close()
		pv.terminal = nil
	}
	// An in-flight attach still owns this token. Stop it when its result arrives.
	if !pv.terminalBusy {
		s.stopTerminal(id, pv)
	}
}

func (s *desktop) stopTerminal(id string, pv *panelView) {
	attachment := pv.terminalAttachment
	if attachment == "" || s.ctx == nil {
		s.finishCloseTerminal(id, pv, nil)
		return
	}
	pv.terminalBusy = true
	go func() {
		var err error
		if local := s.localApp(); local != nil {
			err = local.StopThreadTerminal(id, attachment)
		} else {
			ctx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
			defer cancel()
			err = s.client.Call(ctx, "terminal.stop", "", app.TerminalParams{ThreadID: id, Attachment: attachment}, nil)
		}
		s.post(func() { s.finishCloseTerminal(id, pv, err) })
	}()
}

func (s *desktop) finishCloseTerminal(id string, pv *panelView, err error) {
	pv.terminalBusy = false
	if err != nil && !isIPCNotFound(err) {
		s.pushErrorToast(err.Error())
		return
	}
	pv.terminalAttachment = ""
	pv.terminalClosing = false
	reopen := pv.terminalOpenAfterClose
	pv.terminalOpenAfterClose = false
	if reopen && s.panels[id] == pv {
		s.openTerminal(id)
	}
}

func (s *desktop) tryAttachTerminal(id string) {
	pv := s.panel(id)
	if pv.terminal != nil || pv.terminalBusy || pv.terminalClosing || s.ctx == nil {
		return
	}
	if local := s.localApp(); local != nil {
		if local.HasThreadTerminal(id) {
			s.openTerminal(id)
		}
		return
	}
	generation := pv.terminalCloseGeneration
	go func() {
		var exists bool
		err := s.client.Call(s.ctx, "terminal.status", "", app.TerminalParams{ThreadID: id}, &exists)
		if err == nil && exists {
			s.post(func() {
				if s.panels[id] == pv && pv.terminalCloseGeneration == generation && !pv.terminalClosing {
					s.openTerminal(id)
				}
			})
		}
	}()
}

func (s *desktop) bottom(c *ui.Context, p palette, t domain.Thread, compact bool) {
	pv := s.panel(t.ID)
	reduceMotion := s.reduceMotion(c)
	container := ui.Column(c.Key("bottom-"+t.ID)).FillWidth().MinHeight(0).
		BorderWidth(1, 0, 0, 0).BorderColor(p.SidebarBorder)
	if !compact {
		container.Fill()
	}

	tabKey := "bottom-body-checks"
	if s.prefs.BottomTab == 1 {
		tabKey = "bottom-body-terminal"
	}
	tabProg, tabDir := s.localRevealAnim(c, container, "bottom-tab-body-"+t.ID, tabKey, s.prefs.BottomTab, 180*time.Millisecond, reduceMotion)

	container.Children(func() {
		// Terminal Drawer Header Bar
		ui.Row(c).Height(38).Padding(0, 12).Gap(8).AlignItems(ui.Center).Shrink(0).
			Background(p.Toolbar).BorderWidth(0, 0, 1, 0).BorderColor(p.ToolbarBorder).Children(func() {
			tabLabels := []string{
				s.tr("Verification"),
				s.tr("Terminal"),
			}
			tabTrack := ui.Row(c.Key("bottom-tabs")).Height(26).Padding(2, 2).Gap(2).Radius(7).
				AlignItems(ui.Center).Shrink(0).Background(p.Surface).Border(1, p.BorderSubtle)
			var tabItems []elasticPillItem
			var tabGlide bool
			paintBottomPill := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
				if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
					return
				}
				rad := min(float32(5.5), min(pr.W, pr.H)*0.5)
				pt.Fill(pr, scaleColorAlpha(p.SurfaceRaised, alpha), rad)
				pt.Stroke(pr, scaleColorAlpha(p.Border, alpha), rad, 1)
			}
			tabTrack.Children(func() {
				for i, lbl := range tabLabels {
					idx := i
					active := s.prefs.BottomTab == idx
					tabKeyID := "checks"
					if idx == 1 {
						tabKeyID = "terminal"
					}
					btn := ui.ButtonBase(c.Key("bottom-tab-"+tabKeyID)).Label(lbl).
						Height(22).Padding(0, 9).Radius(5.5).AlignItems(ui.Center).Shrink(0).
						Cursor(ui.CursorPointer)
					tabItems = append(tabItems, elasticPillItem{Key: tabKeyID, El: btn})
					fg := p.TextMuted
					if active {
						paintElasticPillFallback(btn, &tabGlide, 0, paintBottomPill)
						fg = p.Text
						s.consumeBottomDrawerFocusInside(btn)
					} else if btn.Hovered() {
						btn.Background(p.SurfaceHover.Alpha(0.6))
						fg = p.Text
					}
					btn.Children(func() {
						ui.Text(c, lbl).FontSize(11.5).FontWeight(560).TextColor(fg).SingleLine()
					}).OnClick(func() {
						if s.prefs.BottomTab == idx {
							return
						}
						s.prefs.BottomTab = idx
						if idx == 1 {
							s.tryAttachTerminal(t.ID)
						}
					})
				}
			})
			activeTabKey := "checks"
			if s.prefs.BottomTab == 1 {
				activeTabKey = "terminal"
			}
			tabSnap := attachElasticPill(tabTrack, "bottom-tabs-"+t.ID, activeTabKey, tabItems, elasticPillOpts{
				Axis:            elasticPillHorizontal,
				MaxCrossSqueeze: 0.15,
				ReduceMotion:    reduceMotion,
				Instant:         p.Transition.Duration < 0 || s.themeWave.active,
			}, paintBottomPill)
			tabGlide = tabSnap.Active

			if s.prefs.BottomTab == 1 && pv.terminal != nil {
				feedback.Badge(c, feedback.BadgeProps{Status: feedback.BadgeSuccess, Text: s.tr("Attached")}, nil).FontSize(11).AlignSelf(ui.Center)
			}

			proj := s.projectFor(t.ProjectID)
			termHint := s.tr("Session terminal runs inside this project directory.")
			if showsWorktreeContext(t, proj) {
				termHint = s.tr("Session terminal runs inside this worktree.")
			}
			if branch := displayThreadBranch(t, proj); branch != "" {
				pill := ui.Row(c).Height(22).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center)
				if p.Nebula {
					pill.Background(p.Surface).Border(1, p.BorderSubtle)
				}
				pill.Children(func() {
					ui.Icon(c, kubai.GitBranch()).FontSize(11).TextColor(p.Accent)
					ui.Text(c, branch).Font(p.CodeFont).FontSize(11).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(160)
				})
			}
			if p.Nebula && s.prefs.BottomTab == 1 && !compact {
				ui.Text(c, termHint).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MinWidth(0)
			}

			ui.Spacer(c)

			if s.prefs.BottomTab == 1 {
				s.terminalToolbarActions(c, p, t.ID, pv, false)
			}
			if !compact {
				closeTip, closeHotkey := s.tr("Hide"), "mod+j"
				ownsTerminal := s.prefs.BottomTab == 1 && !(s.prefs.ShowWorkspace && s.page == wsPageTerminal)
				if ownsTerminal {
					closeTip, closeHotkey = s.trPair("Close terminal", "关闭终端"), ""
				}
				var closeBtn ui.Element
				closeBtn = toolbarIconBtn(c, p, "toggle-checks", closeTip, closeHotkey, kubai.X(), false, false)
				closeBtn.OnClick(func() {
					s.markBottomDrawerClosedByKeyboard(closeBtn.FocusVisible())
					if ownsTerminal {
						s.closeTerminal(t.ID)
					}
					s.prefs.ShowChecks = false
				})
			}
		})

		if s.prefs.BottomTab == 0 {
			container.Background(p.Sidebar)
			body := ui.Column(c.Key("bottom-checks-body")).Grow(1).FillWidth().MinHeight(0)
			if tabProg < 0.999 {
				if reduceMotion {
					body.Opacity(tabProg)
				} else {
					applyDirectionalReveal(body, tabProg, tabDir, true, 14, 0)
				}
			}
			body.Children(func() {
				s.checkBar(c, p, t)
			})
			return
		}

		if pv.terminalIssue != "" {
			s.pushErrorToast(pv.terminalIssue)
			pv.terminalIssue = ""
		}

		// Prevent mounting a single terminal view in both the bottom drawer and
		// the right workspace panel simultaneously (which would fight over PTY resize).
		if s.prefs.ShowWorkspace && s.page == wsPageTerminal {
			reclaim := ui.Column(c.Key("bottom-terminal-docked-right")).Grow(1).MinHeight(120).FillWidth().Center().Gap(10).Padding(16).
				Background(s.prefs.TerminalAppearance.resolve(p).backdrop)
			if tabProg < 0.999 {
				if reduceMotion {
					reclaim.Opacity(tabProg)
				} else {
					applyDirectionalReveal(reclaim, tabProg, tabDir, true, 14, 0)
				}
			}
			reclaim.Children(func() {
				ui.Icon(c, kubai.SquareTerminal()).FontSize(20).TextColor(p.TextSubtle)
				ui.Text(c, s.tr("Terminal is open in the right panel.")).FontSize(12).TextColor(p.TextMuted).TextAlign(ui.Center)
				lobeBtn(c, p, "bottom-terminal-reclaim", s.tr("Move to bottom"), btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Icon:    kubai.PanelBottom(),
				}).OnClick(func() {
					s.moveTerminalToBottom(t.ID)
				})
			})
			return
		}

		termWrap := ui.Column(c.Key("bottom-terminal-body")).Grow(1).FillWidth().MinHeight(0)
		if tabProg < 0.999 {
			if reduceMotion || pv.terminal != nil {
				termWrap.Opacity(tabProg)
			} else {
				applyDirectionalReveal(termWrap, tabProg, tabDir, true, 14, 0)
			}
		}
		termWrap.Children(func() {
			s.terminalBody(c, p, t, pv, "terminal-view", compact, terminalWorkspace)
		})
	})
}

func (s *desktop) terminalToolbarActions(c *ui.Context, p palette, threadID string, pv *panelView, compact bool) {
	iconButton := toolbarIconBtn
	if compact {
		iconButton = sidebarIconBtn
	}
	if pv.terminal != nil && pv.terminal.allExited() {
		iconButton(c, p, "terminal-reopen", s.trPair("Reopen terminal", "重新打开终端"), "", kubai.RotateCcw(), false, pv.terminalBusy).
			OnClick(func() { s.openTerminal(threadID) })
	}
	iconButton(c, p, "terminal-settings", s.trPair("Terminal settings", "终端设置"), "", kubai.SlidersHorizontal(), false, false).
		OnClick(s.openTerminalAppearance)
}

func (s *desktop) openTerminalAppearance() {
	s.openSettings(9, "")
	s.cliTerm.showAppearance = true
}

func (s *desktop) moveTerminalToBottom(threadID string) {
	s.removeWorkspaceTab(wsPageTerminal)
	s.prefs.ShowChecks = true
	s.prefs.BottomTab = 1
	if threadID != "" {
		s.tryAttachTerminal(threadID)
	}
}

func (s *desktop) terminalBody(c *ui.Context, p palette, t domain.Thread, pv *panelView, viewKey string, compact bool, surface terminalSurface) {
	if pv.terminal == nil {
		termEmptyHint := s.tr("Session terminal runs inside this project directory.")
		if showsWorktreeContext(t, s.projectFor(t.ProjectID)) {
			termEmptyHint = s.tr("Session terminal runs inside this worktree.")
		}
		ui.Column(c).Grow(1).MinHeight(120).FillWidth().Center().Gap(10).Padding(16).Background(s.prefs.TerminalAppearance.resolve(p).backdrop).Children(func() {
			if p.Nebula {
				ui.Box(c).Size(40, 40).Radius(12).Center().Background(p.Surface).Border(1, p.Border).Children(func() {
					ui.Icon(c, kubai.Terminal()).FontSize(19).TextColor(p.Accent)
				})
				ui.Text(c, termEmptyHint).
					FontSize(12).TextColor(p.TextMuted).TextAlign(ui.Center)
				nebulaGradientButton(c, p, viewKey+"-open", s.tr("Open terminal"), kubai.Terminal(), 28, !s.connected || pv.terminalBusy, func() {
					s.openTerminal(t.ID)
				})
			} else {
				ui.Icon(c, kubai.Terminal()).FontSize(22).TextColor(p.TextSubtle)
				ui.Text(c, termEmptyHint).
					FontSize(12).TextColor(p.TextMuted).TextAlign(ui.Center)
				lobeBtn(c, p, viewKey+"-open", s.tr("Open terminal"), btnOpts{
					Variant:  action.Primary,
					Size:     ltheme.Small,
					Icon:     kubai.Terminal(),
					Loading:  pv.terminalBusy,
					Disabled: !s.connected,
				}).OnClick(func() { s.openTerminal(t.ID) })
			}
		})
		return
	}
	view := s.nativeTerminal(c.Key(viewKey), p, pv.terminal, surface).FillWidth()
	if compact {
		view.Height(180)
	} else {
		view.Grow(1).MinHeight(0)
	}
}

// terminalPanel renders the integrated session terminal inside the right workspace panel.
func (s *desktop) terminalPanel(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	if pv.terminalIssue != "" {
		s.pushErrorToast(pv.terminalIssue)
		pv.terminalIssue = ""
	}
	branch := displayThreadBranch(t, s.projectFor(t.ProjectID))
	ui.Column(c.Key("ws-terminal-panel-" + t.ID)).Fill().Grow(1).MinWidth(0).MinHeight(0).Children(func() {
		workspaceToolbar(c.Key("ws-terminal-header"), p).Children(func() {
			if branch != "" {
				ui.Row(c.Key("ws-terminal-branch")).Height(22).MaxWidth(156).MinWidth(0).
					Padding(0, 7).Gap(5).Radius(6).AlignItems(ui.Center).
					Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Children(func() {
					ui.Icon(c, kubai.GitBranch()).FontSize(11).TextColor(p.Accent).Shrink(0)
					ui.Text(c, branch).Font(p.CodeFont).FontSize(11).TextColor(p.Text).
						SingleLine().Ellipsis("…").MinWidth(0)
				})
			}
			if pv.terminal != nil {
				status, dot := s.tr("Attached"), p.Success
				if pv.terminal.allExited() {
					status, dot = s.trPair("Exited", "已退出"), p.TextSubtle
				}
				ui.Row(c.Key("ws-terminal-status")).Gap(5).AlignItems(ui.Center).Shrink(0).Children(func() {
					ui.Box(c).Size(5, 5).Radius(2.5).Background(dot).Shrink(0)
					ui.Text(c, status).FontSize(11).TextColor(p.TextMuted).SingleLine()
				})
			}
			ui.Spacer(c)
			workspaceToolbarActions(c.Key("ws-terminal-actions"), p).Children(func() {
				s.terminalToolbarActions(c, p, t.ID, pv, true)
				sidebarIconBtn(c, p, "ws-terminal-move-bottom", s.tr("Move to bottom"), "", kubai.PanelBottom(), false, false).
					OnClick(func() { s.moveTerminalToBottom(t.ID) })
			})
		})

		s.terminalBody(c, p, t, pv, "ws-terminal-view-"+t.ID, false, terminalSidebar)
	})
}
