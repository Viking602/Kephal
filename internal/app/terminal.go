package app

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/terminal"
	"kephal/internal/tern"
)

const NativeTerminalProtocol = 1

type TerminalControl struct {
	Colors   terminal.DefaultColors `json:"colors,omitzero"`
	Protocol int                    `json:"protocol,omitempty"`
	After    int64                  `json:"after,omitempty"`
	Pane     int                    `json:"pane,omitempty"`
	Size     terminal.Size          `json:"size,omitzero"`
	Event    terminal.Input         `json:"event,omitzero"`
	Input    []byte                 `json:"input,omitempty"`
	Vertical bool                   `json:"vertical,omitempty"`
	Split    int                    `json:"split,omitempty"`
	Ratio    float64                `json:"ratio,omitempty"`
}

type TerminalParams struct {
	ThreadID, Attachment string
	Reopen               bool `json:",omitempty"`
	TerminalControl
}

type TerminalAttachment struct {
	Protocol int
}

type TerminalFrame = terminal.Frame

// DirectTerminal is an in-process zero-IPC handle to an attached terminalSession.
type DirectTerminal struct {
	session *terminalSession
	owner   string
	scope   context.Context
	onStop  func() error
}

func (d *DirectTerminal) NextFrame(ctx context.Context, after int64) (terminal.Frame, error) {
	d.session.mu.Lock()
	if d.session.closed {
		d.session.mu.Unlock()
		return terminal.Frame{}, domain.ErrNotFound
	}
	if d.owner == "" || d.session.owner != d.owner {
		d.session.mu.Unlock()
		return terminal.Frame{}, domain.ErrConflict
	}
	term := d.session.term
	d.session.mu.Unlock()

	streamCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	stop := context.AfterFunc(d.scope, cancel)
	defer stop()

	f, err := term.NextFrame(streamCtx, after)
	if err != nil {
		if ctx.Err() != nil {
			return terminal.Frame{}, ctx.Err()
		}
		if d.scope.Err() != nil {
			d.session.mu.Lock()
			closed := d.session.closed
			d.session.mu.Unlock()
			if closed {
				return terminal.Frame{}, domain.ErrNotFound
			}
			return terminal.Frame{}, domain.ErrConflict
		}
		return terminal.Frame{}, err
	}
	return f, nil
}

func (d *DirectTerminal) Control(action string, p TerminalControl) error {
	if action == "stop" && d.onStop != nil {
		return d.onStop()
	}
	_, err := d.session.control(d.owner, action, p)
	if errors.Is(err, terminal.ErrPaneNotFound) {
		return domain.ErrNotFound
	}
	return err
}

type terminalSession struct {
	term   *terminal.Session
	mu     sync.Mutex
	owner  string
	scope  context.Context
	cancel context.CancelFunc
	closed bool
}

type terminals struct {
	mu       sync.Mutex
	sessions map[string]*terminalSession
}

// lockIfExited reserves a finished session for replacement. The caller
// unlocks it after starting the new shell or abandoning the attempt.
func (s *terminalSession) lockIfExited() bool {
	s.mu.Lock()
	if _, running, _ := s.term.Status(); running {
		s.mu.Unlock()
		return false
	}
	return true
}

func (s *terminalSession) attach(owner string, p TerminalControl) (TerminalAttachment, error) {
	if _, err := s.attachDirect(owner, p, nil); err != nil {
		return TerminalAttachment{}, err
	}
	return TerminalAttachment{Protocol: NativeTerminalProtocol}, nil
}

func (s *terminalSession) attachDirect(owner string, p TerminalControl, onStop func() error) (*DirectTerminal, error) {
	if owner == "" || len(owner) > 80 || p.Protocol != NativeTerminalProtocol {
		return nil, fmt.Errorf("%w: incompatible terminal attachment", domain.ErrInvalid)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil, domain.ErrNotFound
	}
	if s.owner != owner {
		if s.cancel != nil {
			s.cancel()
		}
		s.owner = owner
		s.scope, s.cancel = context.WithCancel(context.Background())
	}
	if p.Colors != (terminal.DefaultColors{}) {
		s.term.SetDefaultColors(p.Colors)
	}
	return &DirectTerminal{
		session: s,
		owner:   owner,
		scope:   s.scope,
		onStop:  onStop,
	}, nil
}

func (s *terminalSession) control(owner, method string, p TerminalControl) (any, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil, domain.ErrNotFound
	}
	if owner == "" || s.owner != owner {
		return nil, domain.ErrConflict
	}
	var err error
	switch method {
	case "colors":
		if p.Colors != (terminal.DefaultColors{}) {
			s.term.SetDefaultColors(p.Colors)
		}
	case "frame":
		return s.term.Snapshot(p.After), nil
	case "stream":
		attached := s.scope
		return ipc.Stream(func(ctx context.Context, emit func(any) error) error {
			ctx, cancel := context.WithCancel(ctx)
			defer cancel()
			stop := context.AfterFunc(attached, cancel)
			defer stop()
			after := p.After
			for {
				if err := ctx.Err(); err != nil {
					return err
				}
				frame, err := s.term.NextFrame(ctx, after)
				if err != nil {
					return err
				}
				if err := frame.WriteUpdates(emit); err != nil {
					return err
				}
				after = frame.Sequence
			}
		}), nil
	case "input":
		err = s.term.Send(p.Pane, p.Event, p.Input)
	case "resize":
		if p.Size.Cols < 1 || p.Size.Cols > 500 || p.Size.Rows < 1 || p.Size.Rows > 200 {
			return nil, domain.ErrInvalid
		}
		err = s.term.Resize(p.Pane, p.Size)
	case "focus":
		err = s.term.Focus(p.Pane)
	case "split":
		err = s.term.Split(p.Pane, p.Vertical)
	case "ratio":
		err = s.term.Ratio(p.Split, p.Ratio)
	case "closePane":
		err = s.term.ClosePane(p.Pane)
	case "stop":
		err = s.closeLocked()
	default:
		return nil, domain.ErrInvalid
	}
	if errors.Is(err, terminal.ErrPaneNotFound) {
		return nil, domain.ErrNotFound
	}
	return true, err
}

func (s *terminalSession) close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.closeLocked()
}

func (s *terminalSession) closeLocked() error {
	if s.closed {
		return nil
	}
	s.closed = true
	if s.cancel != nil {
		s.cancel()
	}
	return s.term.Close()
}

func (a *App) terminal(ctx context.Context, req ipc.Request) (any, error) {
	p, err := params[TerminalParams](req)
	if err != nil || p.ThreadID == "" || len(p.Attachment) > 80 {
		return nil, domain.ErrInvalid
	}
	action, _ := strings.CutPrefix(req.Method, "terminal.")
	switch action {
	case "attach":
		return a.attachSessionTerminal(ctx, p)
	case "stop":
		return true, a.StopThreadTerminal(p.ThreadID, p.Attachment)
	}
	a.terminals.mu.Lock()
	s := a.terminals.sessions[p.ThreadID]
	a.terminals.mu.Unlock()
	if action == "status" {
		return s != nil, nil
	}
	if s == nil {
		return nil, domain.ErrNotFound
	}
	return s.control(p.Attachment, action, p.TerminalControl)
}

func (a *App) attachSessionTerminal(ctx context.Context, p TerminalParams) (TerminalAttachment, error) {
	s, err := a.resolveSessionTerminal(ctx, p)
	if err != nil {
		return TerminalAttachment{}, err
	}
	return s.attach(p.Attachment, p.TerminalControl)
}

func (a *App) HasThreadTerminal(threadID string) bool {
	if a == nil || threadID == "" {
		return false
	}
	a.terminals.mu.Lock()
	exists := a.terminals.sessions[threadID] != nil
	a.terminals.mu.Unlock()
	return exists
}

// StopThreadTerminal closes the terminal controlled by this attachment.
func (a *App) StopThreadTerminal(threadID, attachment string) error {
	return a.stopThreadTerminal(threadID, attachment, nil)
}

func (a *App) stopThreadTerminal(threadID, attachment string, expected *terminalSession) error {
	a.terminals.mu.Lock()
	defer a.terminals.mu.Unlock()
	cur := a.terminals.sessions[threadID]
	if cur == nil {
		return nil
	}
	if expected != nil && cur != expected {
		return domain.ErrConflict
	}
	result, err := cur.control(attachment, "stop", TerminalControl{})
	if result != nil {
		delete(a.terminals.sessions, threadID)
	}
	return err
}

// AttachDirectTerminal attaches directly in-memory without any IPC socket or JSON framing.
func (a *App) AttachDirectTerminal(ctx context.Context, prefix string, rawParams any) (*DirectTerminal, error) {
	if a == nil {
		return nil, domain.ErrNotFound
	}
	switch prefix {
	case "terminal.":
		p, ok := rawParams.(TerminalParams)
		if !ok || p.ThreadID == "" || len(p.Attachment) > 80 {
			return nil, domain.ErrInvalid
		}
		s, err := a.resolveSessionTerminal(ctx, p)
		if err != nil {
			return nil, err
		}
		return s.attachDirect(p.Attachment, p.TerminalControl, func() error {
			return a.stopThreadTerminal(p.ThreadID, p.Attachment, s)
		})
	case "tern.pty.":
		p, ok := rawParams.(CLITerminalPTYParams)
		if !ok || p.BlockID == "" || len(p.Attachment) > 80 {
			return nil, domain.ErrInvalid
		}
		if a.cliTerms == nil {
			return nil, domain.ErrNotFound
		}
		return a.cliTerms.attachDirectPTY(p)
	default:
		return nil, domain.ErrInvalid
	}
}

func (a *App) resolveSessionTerminal(ctx context.Context, p TerminalParams) (*terminalSession, error) {
	if p.Attachment == "" || p.Protocol != NativeTerminalProtocol {
		return nil, fmt.Errorf("%w: incompatible terminal attachment", domain.ErrInvalid)
	}
	a.terminals.mu.Lock()
	defer a.terminals.mu.Unlock()
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	sessions := a.terminals.sessions
	replacedID := p.ThreadID
	finished := sessions[p.ThreadID]
	if finished != nil {
		if !p.Reopen || !finished.lockIfExited() {
			return finished, nil
		}
	} else if len(sessions) >= 4 {
		for id, candidate := range sessions {
			if candidate.lockIfExited() {
				replacedID, finished = id, candidate
				break
			}
		}
		if finished == nil {
			return nil, fmt.Errorf("%w: exit a shell before opening another terminal", domain.ErrConflict)
		}
	}
	if finished != nil {
		defer finished.mu.Unlock()
	}
	thread, err := a.db.Thread(p.ThreadID)
	if err != nil {
		return nil, err
	}
	opts := terminal.Options{Command: tern.BuildPlainShellCommand(a.runtimeSettings().CLITerminal), Dir: thread.Worktree, Colors: p.Colors}
	term, err := terminal.Start(opts, opts)
	if err != nil {
		return nil, err
	}
	if finished != nil {
		_ = finished.closeLocked()
		delete(sessions, replacedID)
	}
	s := &terminalSession{term: term}
	sessions[p.ThreadID] = s
	return s, nil
}

func (a *App) closeThreadTerminals(threadIDs []string) {
	a.terminals.mu.Lock()
	var toClose []*terminalSession
	for _, tid := range threadIDs {
		if s := a.terminals.sessions[tid]; s != nil {
			delete(a.terminals.sessions, tid)
			toClose = append(toClose, s)
		}
	}
	a.terminals.mu.Unlock()
	for _, s := range toClose {
		_ = s.close()
	}
}

func (a *App) closeTerminals() {
	a.terminals.mu.Lock()
	sessions := a.terminals.sessions
	a.terminals.sessions = make(map[string]*terminalSession)
	a.terminals.mu.Unlock()
	var wait sync.WaitGroup
	for _, s := range sessions {
		wait.Go(func() {
			_ = s.close()
			s.term.Wait()
		})
	}
	wait.Wait()
}
