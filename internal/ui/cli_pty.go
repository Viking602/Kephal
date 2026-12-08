package ui

import (
	"context"
	"errors"
	"strings"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/terminal"
	"kephal/internal/tern"
)

func isIPCNotFound(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, domain.ErrNotFound) {
		return true
	}
	var rpcErr *ipc.Error
	if errors.As(err, &rpcErr) && rpcErr.Code == "not_found" {
		return true
	}
	return strings.EqualFold(strings.TrimSpace(err.Error()), domain.ErrNotFound.Error())
}

func isIPCConflict(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, domain.ErrConflict) {
		return true
	}
	var rpcErr *ipc.Error
	return errors.As(err, &rpcErr) && rpcErr.Code == "conflict"
}

type cliPTYClientView struct {
	term         *nativeTerminalView
	busy         bool
	closed       bool
	attachCancel context.CancelFunc
	issue        string
}

func (s *desktop) cliPTYView(blockID string) *cliPTYClientView {
	if s.workbench.cliPTYs == nil {
		s.workbench.cliPTYs = make(map[string]*cliPTYClientView)
	}
	v := s.workbench.cliPTYs[blockID]
	if v == nil {
		v = &cliPTYClientView{}
		s.workbench.cliPTYs[blockID] = v
	}
	return v
}

func isDefaultPlainShellTabTitle(title, initialCwd string) bool {
	if tern.IsGenericPlainShellTitle(title) {
		return true
	}
	if initialLoc := tern.FormatTerminalPathName(initialCwd); initialLoc != "" && strings.EqualFold(strings.TrimSpace(title), initialLoc) {
		return true
	}
	return false
}

func (s *desktop) cliTabLiveState(tb app.TernTab) (rawTitle, liveLocation, liveRemoteTarget, liveCwd string) {
	if s.workbench.cliPTYs != nil {
		if pv := s.workbench.cliPTYs[tb.BlockID]; pv != nil && pv.term != nil && pv.term.display.Load() != nil {
			rawTitle = pv.term.liveRawTitle()
			liveLocation = pv.term.liveLocation()
			liveRemoteTarget = pv.term.liveRemoteTarget()
			liveCwd = pv.term.liveCwd()
			if liveCwd == "" {
				liveCwd = strings.TrimSpace(tb.LiveCwd)
			}
			if liveCwd == "" {
				liveCwd = strings.TrimSpace(tb.Cwd)
			}
			return rawTitle, liveLocation, liveRemoteTarget, liveCwd
		}
	}
	rawTitle = strings.TrimSpace(tb.LiveTitle)
	liveLocation = strings.TrimSpace(tb.LiveLocation)
	liveRemoteTarget = strings.TrimSpace(tb.LiveRemoteTarget)
	liveCwd = strings.TrimSpace(tb.LiveCwd)
	if liveCwd == "" {
		liveCwd = strings.TrimSpace(tb.Cwd)
	}
	return rawTitle, liveLocation, liveRemoteTarget, liveCwd
}

// cliTabDisplayTitle resolves the live title shown in the left sidebar and top
// CLI header bar:
//   - Plain terminal ("shell"): prioritizes live OSC titles, active remote SSH
//     address/host, live working directory name, or explicit custom titles —
//     never falling back to "SHELL CLI".
//   - Agent CLI tabs: prioritizes meaningful live OSC titles, falling back to
//     the agent tab title.
func (s *desktop) cliTabDisplayTitle(tb app.TernTab) string {
	rawTitle, liveLocation, _, liveCwd := s.cliTabLiveState(tb)
	if tern.IsPlainShellKind(tb.AgentKind) {
		if osc := formatTerminalPaneTitle(rawTitle); osc != "" {
			return osc
		}
		if liveLocation != "" {
			return liveLocation
		}
		if isTerminalPathTitle(rawTitle) {
			if loc := tern.FormatTerminalPathName(rawTitle); loc != "" {
				return loc
			}
		}
		if custom := strings.TrimSpace(tb.Title); custom != "" && !isDefaultPlainShellTabTitle(custom, tb.Cwd) {
			return custom
		}
		if loc := tern.FormatTerminalPathName(liveCwd); loc != "" {
			return loc
		}
		return s.trPair("Terminal", "终端")
	}
	if osc := formatTerminalPaneTitle(rawTitle); osc != "" {
		return osc
	}
	return tb.Title
}

func (s *desktop) cliTabDisplayCwd(tb app.TernTab) string {
	_, _, _, liveCwd := s.cliTabLiveState(tb)
	return liveCwd
}

func (s *desktop) cliTabDisplayAddressHint(tb app.TernTab) string {
	_, _, remoteTarget, liveCwd := s.cliTabLiveState(tb)
	if remoteTarget != "" {
		title := s.cliTabDisplayTitle(tb)
		if !strings.Contains(strings.ToLower(title), strings.ToLower(remoteTarget)) {
			return remoteTarget
		}
	}
	return compactPathTail(liveCwd)
}

func cliSidebarSubtitlePath(cwd, title string) string {
	title = strings.TrimSpace(title)
	if loc := tern.FormatTerminalPathName(cwd); loc == "~" && title == "~" {
		return ""
	}
	if short := cliShortDirName(cwd); short != "" && !strings.EqualFold(short, title) {
		return short
	}
	if tail := compactPathTail(cwd); tail != "" && !strings.EqualFold(tail, title) {
		return tail
	}
	return ""
}

// cliTabProgramStatus resolves the tab's live OSC 7501 program status from its
// attached built-in PTY view when available, falling back to the daemon snapshot.
func (s *desktop) cliTabProgramStatus(tb app.TernTab) (*terminal.ProgramStatus, []terminal.ProgramStatus) {
	if s.workbench.cliPTYs != nil {
		if pv := s.workbench.cliPTYs[tb.BlockID]; pv != nil && pv.term != nil {
			all := pv.term.liveProgramStatuses()
			if primary := terminal.SelectPrimaryProgramStatus(all); primary != nil {
				return primary, all
			}
			if pv.term.display.Load() != nil {
				return nil, nil
			}
		}
	}
	if tb.ProgramStatus != nil {
		cp := *tb.ProgramStatus
		return &cp, []terminal.ProgramStatus{cp}
	}
	return nil, nil
}

func (s *desktop) ensureCLIBuiltinPTYAttached(blockID string) {
	if !strings.HasPrefix(blockID, "vpty-") || s.ctx == nil || s.isBlockClosing(blockID) {
		return
	}
	pv := s.cliPTYView(blockID)
	if pv.busy || pv.term != nil || pv.closed {
		return
	}
	attachCtx, attachCancel := context.WithCancel(s.ctx)
	pv.busy = true
	pv.attachCancel = attachCancel
	pv.issue = ""
	s.bumpCLITerm()
	token := domain.ID()
	colors := s.prefs.TerminalAppearance.resolve(s.framePalette).defaultColors()
	go func() {
		params := func(control app.TerminalControl) any {
			return app.CLITerminalPTYParams{BlockID: blockID, Attachment: token, TerminalControl: control}
		}
		var view *nativeTerminalView
		var err error
		view, err = s.attachNativeTerminal(attachCtx, "tern.pty.", colors, params, func() {
			s.post(func() {
				if pv.term == view && s.workbench.cliPTYs[blockID] == pv {
					s.releaseCLIBuiltinPTY(blockID)
					s.refreshTernStatus()
					s.bumpCLITerm()
				}
			})
		})
		canceled := attachCtx.Err() != nil
		attachCancel()
		if !s.post(func() {
			defer s.bumpCLITerm()
			pv.busy = false
			pv.attachCancel = nil
			if canceled || pv.closed || s.isBlockClosing(blockID) || s.workbench.cliPTYs[blockID] != pv {
				if view != nil {
					view.Close()
				}
				return
			}
			if err != nil {
				if isIPCNotFound(err) {
					s.releaseCLIBuiltinPTY(blockID)
					s.refreshTernStatus()
					return
				}
				pv.issue = err.Error()
				return
			}
			view.onMetaChange = s.bumpCLITerm
			pv.term = view
			view.start()
		}) && view != nil {
			view.Close()
		}
	}()
}

func (s *desktop) releaseCLIBuiltinPTY(blockID string) {
	if s.workbench.cliPTYs == nil {
		return
	}
	if pv, ok := s.workbench.cliPTYs[blockID]; ok {
		pv.closed = true
		if pv.attachCancel != nil {
			pv.attachCancel()
			pv.attachCancel = nil
		}
		if pv.term != nil {
			pv.term.Close()
			pv.term = nil
		}
		delete(s.workbench.cliPTYs, blockID)
	}
}

func (s *desktop) closeAllCLIBuiltinPTYs() {
	for id := range s.workbench.cliPTYs {
		s.releaseCLIBuiltinPTY(id)
	}
}
