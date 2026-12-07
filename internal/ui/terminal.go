package ui

import (
	"context"
	"fmt"
	"time"

	"github.com/egoist/mygo/style"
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
	pv.bumpTerminal()
	reopen := pv.terminal != nil
	if pv.terminalAttachment == "" {
		pv.terminalAttachment = domain.ID()
	}
	token := pv.terminalAttachment
	colors := s.prefs.TerminalAppearance.resolve(s.palPeek()).defaultColors()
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
					pv.bumpTerminal()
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
		pv.bumpTerminal()
		s.stopTerminal(id, pv)
		return
	}
	if err != nil {
		pv.bumpTerminal()
		s.pushErrorToast(err.Error())
		return
	}
	if pv.terminal != nil {
		pv.terminal.Close()
	}
	pv.terminal = view
	pv.bumpTerminal()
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
	pv.bumpTerminal()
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
	pv.bumpTerminal()
	go func() {
		ctx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
		defer cancel()
		err := s.client.Call(ctx, "terminal.stop", "", app.TerminalParams{ThreadID: id, Attachment: attachment}, nil)
		s.post(func() { s.finishCloseTerminal(id, pv, err) })
	}()
}

func (s *desktop) finishCloseTerminal(id string, pv *panelView, err error) {
	pv.terminalBusy = false
	if err != nil && !isIPCNotFound(err) {
		pv.bumpTerminal()
		s.pushErrorToast(err.Error())
		return
	}
	pv.terminalAttachment = ""
	pv.terminalClosing = false
	reopen := pv.terminalOpenAfterClose
	pv.terminalOpenAfterClose = false
	pv.bumpTerminal()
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
		ctx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
		defer cancel()
		_ = s.client.Call(ctx, "terminal.status", "", app.TerminalParams{ThreadID: id}, &exists)
		s.post(func() {
			pv.terminalChecking = false
			if exists && s.panels[id] == pv && pv.terminalCloseGeneration == generation && !pv.terminalClosing {
				s.openTerminal(id)
			}
		})
	}()
}

func (s *desktop) bottom(compact bool) {
	s.gitLogBottomDrawer(compact)
}

func (s *desktop) terminalToolbarActions(p palette, threadID string, pv *panelView, compact bool) {
	rx := s.rxInit()
	prx := pv.rxInit()
	pal := func() palette {
		if rx.viewBound {
			return s.pal()
		}
		return p
	}
	showReopen := func() bool {
		_ = prx.terminalRev.Get()
		if pv.terminal == nil {
			return false
		}
		rev, _, _ := pv.terminal.rxInit()
		_ = rev.Get()
		return pv.terminal.allExited()
	}
	reopenDisabled := func() bool {
		_ = prx.terminalRev.Get()
		return pv.terminalBusy
	}
	ui.Show(showReopen, func() {
		if compact {
			sidebarIconBtn(pal, "terminal-reopen", s.trPairSig("Reopen terminal", "重新打开终端"), "", kubai.RotateCcw(), false, reopenDisabled).
				OnClick(func() { s.openTerminal(threadID) })
		} else {
			toolbarIconBtn(pal, "terminal-reopen", s.trPairSig("Reopen terminal", "重新打开终端"), "", kubai.RotateCcw(), false, reopenDisabled).
				OnClick(func() { s.openTerminal(threadID) })
		}
	})
	if compact {
		sidebarIconBtn(pal, "terminal-settings", s.trPairSig("Terminal settings", "终端设置"), "", kubai.SlidersHorizontal(), false, false).
			OnClick(s.openTerminalAppearance)
	} else {
		toolbarIconBtn(pal, "terminal-settings", s.trPairSig("Terminal settings", "终端设置"), "", kubai.SlidersHorizontal(), false, false).
			OnClick(s.openTerminalAppearance)
	}
}

func (s *desktop) openTerminalAppearance() {
	s.openSettings(9, "")
	s.cliTerm.showAppearance = true
	s.bumpCLITerm()
	s.bumpSettings()
}

func (s *desktop) terminalBody(p palette, t domain.Thread, pv *panelView, viewKey string, compact bool, surface terminalSurface) {
	rx := s.rxInit()
	prx := pv.rxInit()
	pal := func() palette {
		if rx.viewBound {
			return s.pal()
		}
		return p
	}
	termPtr := func() *nativeTerminalView {
		_ = prx.terminalRev.Get()
		return pv.terminal
	}
	ui.DynamicOn(termPtr, func(term *nativeTerminalView) {
		if term == nil {
			hintText := func() string {
				_ = rx.language.Get()
				if showsWorktreeContext(t, s.projectForReactive(t.ProjectID)) {
					return s.tr("Session terminal runs inside this worktree.")
				}
				return s.tr("Session terminal runs inside this project directory.")
			}
			ui.Column().Style(
				style.Grow(1),
				style.MinHeight(120),
				style.Width(style.Fill),
				style.Align(style.Center),
				style.Justify(style.Center),
				style.Gap(10),
				style.Padding(16),
				style.Background(func() style.Color {
					_ = rx.prefsRev.Get()
					return s.prefs.TerminalAppearance.resolve(pal()).backdrop
				}),
			).Children(func() {
				ui.Show(func() bool { return pal().Nebula }, func() {
					ui.Box().Style(
						style.Width(40),
						style.Height(40),
						style.Radius(12),
						style.Align(style.Center),
						style.Justify(style.Center),
						style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							cur := pal()
							return style.Of(style.Background(cur.Surface), style.BorderColor(cur.Border))
						}),
					).Children(func() {
						ui.Icon(kubai.Terminal()).Style(
							style.FontSize(19),
							style.TextColor(func() style.Color { return pal().Accent }),
						)
					})
					ui.Text(hintText).Style(
						style.FontSize(12),
						style.TextColor(func() style.Color { return pal().TextMuted }),
						style.TextAlign(style.Center),
					)
					nebulaGradientButton(
						pal,
						viewKey+"-open",
						s.trSig("Open terminal"),
						kubai.Terminal(),
						28,
						func() bool {
							_ = prx.terminalRev.Get()
							return !rx.connected.Get() || pv.terminalBusy
						},
						func() { s.openTerminal(t.ID) },
					)
				}, func() {
					ui.Icon(kubai.Terminal()).Style(
						style.FontSize(22),
						style.TextColor(func() style.Color { return pal().TextSubtle }),
					)
					ui.Text(hintText).Style(
						style.FontSize(12),
						style.TextColor(func() style.Color { return pal().TextMuted }),
						style.TextAlign(style.Center),
					)
					lobeBtn(pal, viewKey+"-open", s.trSig("Open terminal"), btnOpts{
						Variant: action.Primary,
						Size:    ltheme.Small,
						Icon:    kubai.Terminal(),
						LoadingFn: func() bool {
							_ = prx.terminalRev.Get()
							return pv.terminalBusy
						},
						DisabledFn: func() bool {
							return !rx.connected.Get()
						},
					}).OnClick(func() { s.openTerminal(t.ID) })
				})
			})
			return
		}
		attrs := []style.Attr{style.Width(style.Fill)}
		if compact {
			attrs = append(attrs, style.Height(180))
		} else {
			attrs = append(attrs, style.Grow(1), style.MinHeight(0))
		}
		s.nativeTerminal(term, surface).Key(viewKey).Style(attrs...)
	})
}

// terminalPanel renders the integrated session terminal inside the right workspace panel.
func (s *desktop) terminalPanel(p palette, t domain.Thread, pv *panelView) {
	rx := s.rxInit()
	prx := pv.rxInit()
	pal := func() palette {
		if rx.viewBound {
			return s.pal()
		}
		return p
	}
	ui.Watch(func() string {
		_ = prx.terminalRev.Get()
		return pv.terminalIssue
	}, func(issue, _ string) {
		if issue != "" {
			pv.terminalIssue = ""
			s.pushErrorToast(issue)
		}
	})

	branchText := func() string {
		return displayThreadBranch(t, s.projectForReactive(t.ProjectID))
	}

	ui.Column().Key("ws-terminal-panel-"+t.ID).Style(
		style.Width(style.Fill),
		style.Height(style.Fill),
		style.Grow(1),
		style.MinWidth(0),
		style.MinHeight(0),
	).Children(func() {
		ui.Row().Key("ws-terminal-toolbar").Style(
			style.Width(style.Fill),
			style.Height(36),
			style.Padding(0, 10),
			style.Gap(8),
			style.Align(style.Center),
			style.NoShrink(true),
			style.BorderWidth(0, 0, 1, 0),
			style.BorderColor(func() style.Color { return liquidGlassBorder(pal()).Alpha(0.6) }),
		).MaterialFunc(func() ui.Material {
			cur := pal()
			return translucentGlassMaterial(cur, resolveAtelierChrome(cur).TopbarBg, 0.44, 0.44)
		}).Children(func() {
			ui.Show(func() bool { return branchText() != "" }, func() {
				ui.Row().Key("ws-terminal-branch").Style(
					style.Height(22),
					style.MaxWidth(156),
					style.MinWidth(0),
					style.Padding(0, 7),
					style.Gap(5),
					style.Radius(6),
					style.Align(style.Center),
					style.BorderWidth(1),
					style.Dynamic(func() style.Attr {
						cur := pal()
						return style.Of(
							style.Background(settingsGlassTrackBg(cur)),
							style.BorderColor(cur.BorderSubtle),
						)
					}),
				).Children(func() {
					ui.Icon(kubai.GitBranch()).Style(
						style.FontSize(11),
						style.TextColor(func() style.Color { return pal().Accent }),
						style.NoShrink(true),
					)
					ui.Text(branchText).Style(
						style.Font(func() string { return pal().CodeFont }),
						style.FontSize(11),
						style.TextColor(func() style.Color { return pal().Text }),
						style.SingleLine(true),
						style.Ellipsis("…"),
						style.MinWidth(0),
					)
				})
			})

			statusKey := func() string {
				_ = prx.terminalRev.Get()
				if pv.terminal == nil {
					return "none"
				}
				rev, _, _ := pv.terminal.rxInit()
				_ = rev.Get()
				all := pv.terminal.liveProgramStatuses()
				if primary := pv.terminal.liveProgramStatus(); primary != nil {
					pct := -1
					if primary.Progress != nil {
						pct = *primary.Progress
					}
					return fmt.Sprintf("osc|%s|%s|%s|%s|%s|%d|%d", primary.ID, primary.State, primary.Kind, primary.Title, primary.Message, pct, len(all))
				}
				if pv.terminal.allExited() {
					return "exited"
				}
				return "attached"
			}
			ui.DynamicOn(statusKey, func(sk string) {
				if sk == "none" || pv.terminal == nil {
					return
				}
				if primary := pv.terminal.liveProgramStatus(); primary != nil {
					s.renderProgramStatusPill(p, "ws-terminal-osc7501", *primary, pv.terminal.liveProgramStatuses(), 180)
					return
				}
				exited := sk == "exited"
				ui.Row().Key("ws-terminal-status").Style(style.Gap(5), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					ui.Box().Style(
						style.Width(5),
						style.Height(5),
						style.Radius(2.5),
						style.NoShrink(true),
						style.Background(func() style.Color {
							cur := pal()
							if exited {
								return cur.TextSubtle
							}
							return cur.Success
						}),
					)
					ui.Text(func() string {
						_ = rx.language.Get()
						if exited {
							return s.trPair("Exited", "已退出")
						}
						return s.tr("Attached")
					}).Style(
						style.FontSize(11),
						style.TextColor(func() style.Color { return pal().TextMuted }),
						style.SingleLine(true),
					)
				})
			})

			ui.Spacer()
			ui.Row().Key("ws-terminal-actions").Style(
				style.Height(28),
				style.Padding(0, 2),
				style.Gap(1),
				style.Radius(8),
				style.Align(style.Center),
				style.NoShrink(true),
				style.BorderWidth(1),
				style.Dynamic(func() style.Attr {
					cur := pal()
					return style.Of(
						style.Background(settingsGlassTrackBg(cur)),
						style.BorderColor(cur.BorderSubtle),
					)
				}),
			).Children(func() {
				s.terminalToolbarActions(p, t.ID, pv, true)
			})
		})

		s.terminalBody(p, t, pv, "ws-terminal-view-"+t.ID, false, terminalSidebar)
	})
}
