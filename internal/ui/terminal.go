package ui

import (
	"context"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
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
		if !s.post(func() { s.finishOpenTerminal(id, pv, view, err) }) && view != nil {
			view.Close()
		}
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
	if pv.terminal != nil || pv.terminalBusy || pv.terminalClosing || pv.terminalChecking || s.ctx == nil {
		return
	}
	pv.terminalChecking = true
	generation := pv.terminalCloseGeneration
	go func() {
		var exists bool
		if local := s.localApp(); local != nil {
			exists = local.HasThreadTerminal(id)
		} else {
			ctx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
			defer cancel()
			_ = s.client.Call(ctx, "terminal.status", "", app.TerminalParams{ThreadID: id}, &exists)
		}
		s.post(func() {
			pv.terminalChecking = false
			if exists && s.panels[id] == pv && pv.terminalCloseGeneration == generation && !pv.terminalClosing {
				s.openTerminal(id)
			}
		})
	}()
}

func (s *desktop) bottom(c *ui.Context, p palette, t domain.Thread, compact bool) {
	s.gitLogBottomDrawer(c, p, t, compact)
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
				allStatuses := pv.terminal.liveProgramStatuses()
				if primary := pv.terminal.liveProgramStatus(); primary != nil {
					s.renderProgramStatusPill(c, p, "ws-terminal-osc7501", *primary, allStatuses, 180)
				} else {
					status, dot := s.tr("Attached"), p.Success
					if pv.terminal.allExited() {
						status, dot = s.trPair("Exited", "已退出"), p.TextSubtle
					}
					ui.Row(c.Key("ws-terminal-status")).Gap(5).AlignItems(ui.Center).Shrink(0).Children(func() {
						ui.Box(c).Size(5, 5).Radius(2.5).Background(dot).Shrink(0)
						ui.Text(c, status).FontSize(11).TextColor(p.TextMuted).SingleLine()
					})
				}
			}
			ui.Spacer(c)
			workspaceToolbarActions(c.Key("ws-terminal-actions"), p).Children(func() {
				s.terminalToolbarActions(c, p, t.ID, pv, true)
			})
		})

		s.terminalBody(c, p, t, pv, "ws-terminal-view-"+t.ID, false, terminalSidebar)
	})
}
