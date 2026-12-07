package ui

import (
	"context"
	"errors"
	"strings"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/terminal"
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

// cliTabDisplayTitle returns the active built-in PTY pane's live OSC title when
// present (so SSH/shell titles like "maintain@app-159-115:~" sync directly to the
// top header bar and sidebar tab list), falling back to tb.Title.
func (s *desktop) cliTabDisplayTitle(tb app.TernTab) string {
	if s.workbench.cliPTYs != nil {
		if pv := s.workbench.cliPTYs[tb.BlockID]; pv != nil && pv.term != nil {
			if live := pv.term.liveTitle(); live != "" {
				return live
			}
		}
	}
	return tb.Title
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
