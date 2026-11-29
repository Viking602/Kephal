package ui

import (
	"context"
	"io"
	"time"

	"vortex/internal/app"
	"vortex/internal/domain"
	"vortex/internal/ipc"
	"github.com/egoist/mygo/plugins/terminal"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"vortex/internal/ui/kubai"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

type terminalConn struct {
	client ipc.Client
	ctx    context.Context
	cancel context.CancelFunc
	params app.TerminalParams
	ready  chan struct{}
	term   *terminal.Terminal
	after  int64
	data   []byte
	ended  bool
	report func(error)
}

func (c *terminalConn) Read(b []byte) (int, error) {
	select {
	case <-c.ready:
	case <-c.ctx.Done():
		return 0, io.EOF
	}
	for len(c.data) == 0 {
		if c.ended {
			return 0, io.EOF
		}
		p := c.params
		p.After = c.after
		var f app.TerminalFrame
		if err := c.client.Call(c.ctx, "terminal.frame", "", p, &f); err != nil {
			if c.ctx.Err() == nil && !isIPCNotFound(err) && !isIPCConflict(err) {
				c.report(err)
			}
			return 0, io.EOF
		}
		if f.Cols > 0 && f.Rows > 0 {
			cols, rows := c.term.Size()
			if cols != f.Cols || rows != f.Rows {
				c.term.Resize(f.Cols, f.Rows)
			}
		}
		c.after, c.data, c.ended = f.Sequence, f.Data, f.Ended
		if len(c.data) == 0 && !c.ended {
			select {
			case <-c.ctx.Done():
				return 0, io.EOF
			case <-time.After(85 * time.Millisecond):
			}
		}
	}
	n := copy(b, c.data)
	c.data = c.data[n:]
	return n, nil
}

func (c *terminalConn) Write(b []byte) (int, error) {
	p := c.params
	p.Input = b
	if err := c.client.Call(c.ctx, "terminal.input", "", p, nil); err != nil {
		return 0, err
	}
	return len(b), nil
}

func (c *terminalConn) Resize(cols, rows int) error {
	p := c.params
	p.Cols, p.Rows = max(cols, 10), max(rows, 3)
	return c.client.Call(c.ctx, "terminal.resize", "", p, nil)
}

func (c *terminalConn) Close() error {
	c.cancel()
	return nil
}

func (s *desktop) openTerminal(id string) {
	pv := s.panel(id)
	if pv.terminalBusy || pv.terminal != nil || s.ctx == nil {
		return
	}
	pv.terminalBusy = true
	pv.terminalIssue = ""
	preset := s.prefs.Theme
	codeFont := s.codeFontFamily()
	go func() {
		params := app.TerminalParams{ThreadID: id, Attachment: domain.ID()}
		err := s.client.Call(s.ctx, "terminal.attach", "", params, nil)
		var term *terminal.Terminal
		if err == nil {
			ctx, cancel := context.WithCancel(s.ctx)
			conn := &terminalConn{client: s.client, ctx: ctx, cancel: cancel, params: params, ready: make(chan struct{}),
				report: func(err error) { s.post(func() { s.pushErrorToast(err.Error()) }) }}
			lt, dt := terminalThemes(preset, ui.Preferences{})
			term, err = terminal.New(terminal.Options{
				Conn: conn, ResizeByConn: true, Scrollback: 1 << 20, NoClipboardWrite: true, ImageLimit: 1,
				Font:  terminal.Font{Family: codeFont},
				Theme: lt, DarkTheme: dt,
			})
			if err != nil {
				cancel()
			} else {
				conn.term = term
				close(conn.ready)
			}
		}
		s.post(func() {
			pv.terminalBusy = false
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			pv.terminal, pv.attachment, pv.terminalThemeKey, pv.terminalFontKey = term, params.Attachment, preset, codeFont
		})
	}()
}

func (s *desktop) stopTerminal(id string, pv *panelView) {
	attachment := pv.attachment
	if pv.terminal != nil {
		_ = pv.terminal.Close()
		pv.terminal, pv.attachment, pv.terminalIssue, pv.terminalThemeKey, pv.terminalFontKey = nil, "", "", "", ""
	}
	s.callQuiet("terminal.stop", app.TerminalParams{ThreadID: id, Attachment: attachment}, nil, func(err error) {
		if err != nil && !isIPCNotFound(err) && !isIPCConflict(err) {
			s.pushErrorToast(err.Error())
		}
	})
}

func (s *desktop) tryAttachTerminal(id string) {
	pv := s.panel(id)
	if pv.terminal != nil || pv.terminalBusy || s.ctx == nil {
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

			if s.prefs.BottomTab == 1 && pv.terminal != nil {
				if p.Nebula {
					nebulaDangerButton(c, p, "terminal-stop", s.tr("Stop terminal"), kubai.Square(), 24, false, false, func() {
						s.stopTerminal(t.ID, pv)
					})
				} else {
					lobeBtn(c, p, "terminal-stop", s.tr("Stop terminal"), btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
						Icon:    kubai.Square(),
						Danger:  true,
					}).OnClick(func() { s.stopTerminal(t.ID, pv) })
				}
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

		// Prevent mounting a single *terminal.Terminal in both the bottom drawer and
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

		s.terminalBody(c, p, t, pv, "terminal-view", compact)
	})
}

func (s *desktop) terminalBody(c *ui.Context, p palette, t domain.Thread, pv *panelView, viewKey string, compact bool) {
	if pv.terminal == nil {
		termEmptyHint := s.tr("Session terminal runs inside this project directory.")
		if showsWorktreeContext(t, s.projectFor(t.ProjectID)) {
			termEmptyHint = s.tr("Session terminal runs inside this worktree.")
		}
		ui.Column(c).Grow(1).MinHeight(120).FillWidth().Center().Gap(10).Padding(16).Background(p.TerminalBg).Children(func() {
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
	if pv.terminalThemeKey != s.prefs.Theme {
		lt, dt := terminalThemes(s.prefs.Theme, c.Preferences())
		pv.terminal.SetTheme(lt, dt)
		pv.terminalThemeKey = s.prefs.Theme
	}
	if pv.terminalFontKey != p.CodeFont {
		pv.terminal.SetFont(terminal.Font{Family: p.CodeFont})
		pv.terminalFontKey = p.CodeFont
	}
	view := terminal.View(c.Key(viewKey), pv.terminal).FillWidth()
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
	ui.Column(c.Key("ws-terminal-panel-"+t.ID)).Fill().Grow(1).MinWidth(0).MinHeight(0).Children(func() {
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
			if pv.terminal != nil {
				if p.Nebula {
					nebulaDangerButton(c, p, "ws-terminal-stop", s.tr("Stop terminal"), kubai.Square(), 24, false, false, func() {
						s.stopTerminal(t.ID, pv)
					})
				} else {
					lobeBtn(c, p, "ws-terminal-stop", s.tr("Stop terminal"), btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
						Icon:    kubai.Square(),
						Danger:  true,
					}).OnClick(func() { s.stopTerminal(t.ID, pv) })
				}
			}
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

		s.terminalBody(c, p, t, pv, "ws-terminal-view-"+t.ID, false)
	})
}
