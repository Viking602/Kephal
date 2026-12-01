package ui

import (
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"vortex/internal/app"
	"vortex/internal/domain"
	"vortex/internal/ui/kubai"
)

func (s *desktop) openTerminal(id string) {
	pv := s.panel(id)
	if pv.terminalBusy || (pv.terminal != nil && !pv.terminal.allExited()) || s.ctx == nil {
		return
	}
	pv.terminalBusy = true
	pv.terminalIssue = ""
	reopen := pv.terminal != nil
	token := domain.ID()
	go func() {
		params := func(control app.TerminalControl) any {
			return app.TerminalParams{ThreadID: id, Attachment: token, Reopen: reopen && control.Protocol != 0, TerminalControl: control}
		}
		var view *nativeTerminalView
		var err error
		view, err = s.attachNativeTerminal(s.ctx, "terminal.", params, func() {
			s.post(func() {
				if pv.terminal == view {
					pv.terminal = nil
				}
			})
		})
		s.post(func() {
			pv.terminalBusy = false
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			if pv.terminal != nil {
				pv.terminal.Close()
			}
			pv.terminal = view
			view.start()
		})
	}()
}

func (s *desktop) tryAttachTerminal(id string) {
	pv := s.panel(id)
	if pv.terminal != nil || pv.terminalBusy || s.ctx == nil {
		return
	}
	if local := s.localApp(); local != nil {
		if local.HasThreadTerminal(id) {
			s.openTerminal(id)
		}
		return
	}
	go func() {
		var exists bool
		err := s.client.Call(s.ctx, "terminal.status", "", app.TerminalParams{ThreadID: id}, &exists)
		if err == nil && exists {
			s.post(func() { s.openTerminal(id) })
		}
	}()
}

func (s *desktop) bottom(c *ui.Context, p palette, t domain.Thread, compact bool) {
	pv := s.panel(t.ID)
	container := ui.Column(c.Key("bottom-"+t.ID)).FillWidth().MinHeight(0).
		Background(p.Sidebar).BorderWidth(1, 0, 0, 0).BorderColor(p.SidebarBorder)
	if !compact {
		container.Fill()
	}

	container.Children(func() {
		// Terminal Drawer Header Bar
		ui.Row(c).Height(38).Padding(0, 12).Gap(8).AlignItems(ui.Center).Shrink(0).
			Background(p.Toolbar).BorderWidth(0, 0, 1, 0).BorderColor(p.ToolbarBorder).Children(func() {
			seg := action.Segmented(c.Key("bottom-tabs"), &s.prefs.BottomTab, []string{
				s.tr("Verification"),
				s.tr("Terminal"),
			}, action.SegmentedProps{Size: ltheme.Small})
			if seg.Changed() && s.prefs.BottomTab == 1 {
				s.tryAttachTerminal(t.ID)
			}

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
				s.terminalToolbarActions(c, p, t.ID, pv)
			}
			if !compact {
				toolbarIconBtn(c, p, "toggle-checks", s.tr("Hide"), "mod+j", kubai.X(), false, false).
					OnClick(func() { s.prefs.ShowChecks = false })
			}
		})

		if s.prefs.BottomTab == 0 {
			s.checkBar(c, p, t)
			return
		}

		if pv.terminalIssue != "" {
			s.pushErrorToast(pv.terminalIssue)
			pv.terminalIssue = ""
		}

		// Prevent mounting a single terminal view in both the bottom drawer and
		// the right workspace panel simultaneously (which would fight over PTY resize).
		if s.prefs.ShowWorkspace && s.page == wsPageTerminal {
			ui.Column(c.Key("bottom-terminal-docked-right")).Grow(1).MinHeight(120).FillWidth().Center().Gap(10).Padding(16).Background(p.TerminalBg).Children(func() {
				ui.Icon(c, kubai.SquareTerminal()).FontSize(20).TextColor(p.TextSubtle)
				ui.Text(c, s.tr("Terminal is open in the right panel.")).FontSize(12).TextColor(p.TextMuted).TextAlign(ui.Center)
				lobeBtn(c, p, "bottom-terminal-reclaim", s.tr("Move to bottom"), btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Icon:    kubai.PanelBottom(),
				}).OnClick(func() {
					s.closeWorkspaceTab(wsPageTerminal)
					s.prefs.ShowChecks = true
					s.prefs.BottomTab = 1
					if t.ID != "" {
						s.tryAttachTerminal(t.ID)
					}
				})
			})
			return
		}

		s.terminalBody(c, p, t, pv, "terminal-view", compact, terminalWorkspace)
	})
}

func (s *desktop) terminalToolbarActions(c *ui.Context, p palette, threadID string, pv *panelView) {
	if pv.terminal != nil && pv.terminal.allExited() {
		toolbarIconBtn(c, p, "terminal-reopen", s.trPair("Reopen terminal", "重新打开终端"), "", kubai.RotateCcw(), false, pv.terminalBusy).
			OnClick(func() { s.openTerminal(threadID) })
	}
	toolbarIconBtn(c, p, "terminal-settings", s.trPair("Terminal settings", "终端设置"), "", kubai.SlidersHorizontal(), false, false).
		OnClick(s.openTerminalAppearance)
}

func (s *desktop) openTerminalAppearance() {
	s.openSettings(9, "")
	s.cliTerm.showAppearance = true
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
	proj := s.projectFor(t.ProjectID)
	ui.Column(c.Key("ws-terminal-panel-" + t.ID)).Fill().Grow(1).MinWidth(0).MinHeight(0).Children(func() {
		ui.Row(c.Key("ws-terminal-header")).FillWidth().Height(36).Padding(0, 12).Gap(8).
			AlignItems(ui.Center).Shrink(0).
			Background(p.Toolbar).BorderWidth(0, 0, 1, 0).BorderColor(p.ToolbarBorder).Children(func() {
			if branch := displayThreadBranch(t, proj); branch != "" {
				pill := ui.Row(c).Height(22).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center)
				if p.Nebula {
					pill.Background(p.Surface).Border(1, p.BorderSubtle)
				}
				pill.Children(func() {
					ui.Icon(c, kubai.GitBranch()).FontSize(11).TextColor(p.Accent)
					ui.Text(c, branch).Font(p.CodeFont).FontSize(11).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(180)
				})
			}
			if pv.terminal != nil {
				feedback.Badge(c, feedback.BadgeProps{Status: feedback.BadgeSuccess, Text: s.tr("Attached")}, nil).FontSize(11).AlignSelf(ui.Center)
			}
			ui.Spacer(c)
			s.terminalToolbarActions(c, p, t.ID, pv)
			toolbarIconBtn(c, p, "ws-terminal-move-bottom", s.tr("Move to bottom"), "", kubai.PanelBottom(), false, false).
				OnClick(func() {
					s.closeWorkspaceTab(wsPageTerminal)
					s.prefs.ShowChecks = true
					s.prefs.BottomTab = 1
					if t.ID != "" {
						s.tryAttachTerminal(t.ID)
					}
				})
		})

		s.terminalBody(c, p, t, pv, "ws-terminal-view-"+t.ID, false, terminalSidebar)
	})
}
