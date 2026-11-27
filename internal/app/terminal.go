package app

import (
	"context"
	"fmt"
	"sync"

	"vortex/internal/domain"
	"vortex/internal/ipc"
	"vortex/internal/tern"
	"github.com/egoist/mygo/plugins/terminal"
)

type TerminalParams struct {
	ThreadID, Attachment string
	After                int64
	Cols, Rows           int
	Input                []byte
}

type TerminalFrame struct {
	Sequence   int64
	Data       []byte
	Cols, Rows int
	Ended      bool
	ExitCode   int
}

type terminalSession struct {
	term   *terminal.Terminal
	mirror *terminal.Mirror
	owner  string
	last   TerminalFrame
}

type terminals struct {
	mu       sync.Mutex
	sessions map[string]*terminalSession
}

func (a *App) terminal(_ context.Context, req ipc.Request) (any, error) {
	p, err := params[TerminalParams](req)
	if err != nil || p.ThreadID == "" || len(p.Attachment) > 80 {
		return nil, domain.ErrInvalid
	}
	a.terminals.mu.Lock()
	defer a.terminals.mu.Unlock()
	s := a.terminals.sessions[p.ThreadID]
	switch req.Method {
	case "terminal.status":
		return s != nil, nil
	case "terminal.attach":
		if p.Attachment == "" {
			return nil, domain.ErrInvalid
		}
		if s == nil {
			if len(a.terminals.sessions) >= 4 {
				return nil, fmt.Errorf("%w: close a terminal before opening another", domain.ErrConflict)
			}
			t, err := a.db.Thread(p.ThreadID)
			if err != nil {
				return nil, err
			}
			shellCmd := tern.BuildPlainShellCommand(a.runtimeSettings().CLITerminal)
			term, err := terminal.New(terminal.Options{
				Command: shellCmd, Dir: t.Worktree, Scrollback: 1 << 20, NoClipboardWrite: true, ImageLimit: 1,
			})
			if err != nil {
				return nil, err
			}
			s = &terminalSession{term: term}
			a.terminals.sessions[p.ThreadID] = s
		}
		if s.owner == p.Attachment {
			return true, nil
		}
		mirror, err := s.term.NewMirror()
		if err != nil {
			return nil, err
		}
		if s.mirror != nil {
			s.mirror.Close()
		}
		s.mirror, s.owner, s.last = mirror, p.Attachment, TerminalFrame{}
		return true, nil
	case "terminal.stop":
		if s == nil {
			return true, nil
		}
	}
	if s == nil || p.Attachment == "" || s.owner != p.Attachment {
		return nil, domain.ErrConflict
	}
	switch req.Method {
	case "terminal.frame":
		if p.After > s.last.Sequence {
			return nil, domain.ErrConflict
		}
		if p.After < s.last.Sequence {
			return s.last, nil
		}
		data, _ := s.mirror.Frame()
		col, row := s.term.Size()
		f := TerminalFrame{Sequence: s.last.Sequence, Cols: col, Rows: row}
		select {
		case <-s.term.Done():
			f.Ended, f.ExitCode = true, s.term.ExitCode()
		default:
		}
		if len(data) > 0 || f.Cols != s.last.Cols || f.Rows != s.last.Rows || f.Ended != s.last.Ended {
			f.Sequence++
			f.Data = data
			s.last = f
		}
		return f, nil
	case "terminal.input":
		if len(p.Input) > 48<<10 {
			return nil, domain.ErrInvalid
		}
		s.term.Send(p.Input)
		return true, nil
	case "terminal.resize":
		if p.Cols < 10 || p.Cols > 500 || p.Rows < 3 || p.Rows > 200 {
			return nil, domain.ErrInvalid
		}
		s.term.Resize(p.Cols, p.Rows)
		return true, nil
	case "terminal.stop":
		delete(a.terminals.sessions, p.ThreadID)
		s.mirror.Close()
		return true, s.term.Close()
	default:
		return nil, domain.ErrInvalid
	}
}

func (a *App) closeThreadTerminals(threadIDs []string) {
	if len(threadIDs) == 0 {
		return
	}
	a.terminals.mu.Lock()
	var toClose []*terminalSession
	for _, tid := range threadIDs {
		if s, ok := a.terminals.sessions[tid]; ok {
			delete(a.terminals.sessions, tid)
			toClose = append(toClose, s)
		}
	}
	a.terminals.mu.Unlock()
	for _, s := range toClose {
		if s.mirror != nil {
			s.mirror.Close()
		}
		_ = s.term.Close()
	}
}

func (a *App) closeTerminals() {
	a.terminals.mu.Lock()
	defer a.terminals.mu.Unlock()
	var wait sync.WaitGroup
	for _, s := range a.terminals.sessions {
		wait.Go(func() {
			if s.mirror != nil {
				s.mirror.Close()
			}
			_ = s.term.Close()
			<-s.term.Done()
		})
	}
	wait.Wait()
}
