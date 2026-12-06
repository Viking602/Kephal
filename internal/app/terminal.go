package app

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strconv"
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
	closed   bool
}

func (s *terminalSession) isExited() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return true
	}
	_, running, _ := s.term.Status()
	return !running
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
	if s.closed {
		s.mu.Unlock()
		return nil, domain.ErrNotFound
	}
	if owner == "" || s.owner != owner {
		s.mu.Unlock()
		return nil, domain.ErrConflict
	}
	if method == "stop" {
		s.closed = true
		cancel := s.cancel
		s.mu.Unlock()
		if cancel != nil {
			cancel()
		}
		return true, s.term.Close()
	}
	attached := s.scope
	s.mu.Unlock()
	var err error
	switch method {
	case "colors":
		if p.Colors != (terminal.DefaultColors{}) {
			s.term.SetDefaultColors(p.Colors)
		}
	case "frame":
		return s.term.Snapshot(p.After), nil
	case "stream":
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
	if s.closed {
		s.mu.Unlock()
		return nil
	}
	s.closed = true
	cancel := s.cancel
	s.mu.Unlock()
	if cancel != nil {
		cancel()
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
		if s != nil {
			return true, nil
		}
		if a.runtimeSettings().CLITerminal.ProgramResumeEnabled() && a.termResume != nil {
			if _, ok := a.termResume.Load("thread:" + p.ThreadID + ":1"); ok {
				return true, nil
			}
		}
		return false, nil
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
	cur := a.terminals.sessions[threadID]
	if cur == nil {
		a.terminals.mu.Unlock()
		return nil
	}
	if expected != nil && cur != expected {
		a.terminals.mu.Unlock()
		return domain.ErrConflict
	}
	a.terminals.mu.Unlock()

	result, err := cur.control(attachment, "stop", TerminalControl{})
	if result != nil {
		a.terminals.mu.Lock()
		if a.terminals.sessions[threadID] == cur {
			delete(a.terminals.sessions, threadID)
		}
		a.terminals.mu.Unlock()
		if a.termResume != nil {
			_ = a.termResume.DeleteSession("thread:" + threadID)
		}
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
		return a.cliTerms.attachDirectPTY(p, func(id string) {
			if a.termResume != nil && isBuiltinCLIBlock(id) {
				_ = a.termResume.DeleteSession("cli:" + id)
			}
		})
	default:
		return nil, domain.ErrInvalid
	}
}

func (a *App) resolveSessionTerminal(ctx context.Context, p TerminalParams) (*terminalSession, error) {
	if p.Attachment == "" || p.Protocol != NativeTerminalProtocol {
		return nil, fmt.Errorf("%w: incompatible terminal attachment", domain.ErrInvalid)
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if a.isStopping() {
		return nil, domain.ErrConflict
	}

	a.terminals.mu.Lock()
	if cur := a.terminals.sessions[p.ThreadID]; cur != nil {
		if !p.Reopen || !cur.isExited() {
			a.terminals.mu.Unlock()
			return cur, nil
		}
	} else if len(a.terminals.sessions) >= 4 {
		hasExited := false
		for _, candidate := range a.terminals.sessions {
			if candidate.isExited() {
				hasExited = true
				break
			}
		}
		if !hasExited {
			a.terminals.mu.Unlock()
			return nil, fmt.Errorf("%w: exit a shell before opening another terminal", domain.ErrConflict)
		}
	}
	a.terminals.mu.Unlock()

	// Query DB, read runtime settings, and spawn the ConPTY/PTY outside a.terminals.mu
	// so terminal setup never creates an AB-BA lock cycle with a.mu or blocks status/control RPCs.
	thread, err := a.db.Thread(p.ThreadID)
	if err != nil {
		return nil, err
	}
	cliCfg := a.runtimeSettings().CLITerminal
	plainShell := tern.BuildPlainShellCommand(cliCfg)
	resumeEnabled := cliCfg.ProgramResumeEnabled()
	sessionKey := "thread:" + p.ThreadID
	launchCmd := plainShell
	launchDir := thread.Worktree
	consumedResume := false
	if resumeEnabled && a.termResume != nil {
		if saved, ok := a.termResume.Load(sessionKey + ":1"); ok {
			consumedResume = true
			launchCmd = terminal.BuildResumeShellCommand(plainShell, saved)
			if saved.Cwd != "" {
				if info, serr := os.Stat(saved.Cwd); serr == nil && info.IsDir() {
					launchDir = saved.Cwd
				}
			}
		}
	}
	onResume := a.terminalResumeSaver(sessionKey, resumeEnabled)
	opts := terminal.Options{
		Command:        launchCmd,
		Dir:            launchDir,
		Colors:         p.Colors,
		SessionID:      sessionKey,
		DisableOSC7577: !resumeEnabled,
		OnResumeChange: onResume,
	}
	splitOpts := terminal.Options{
		Command:        plainShell,
		Dir:            thread.Worktree,
		Colors:         p.Colors,
		SessionID:      sessionKey,
		DisableOSC7577: !resumeEnabled,
		OnResumeChange: onResume,
	}
	term, err := terminal.Start(opts, splitOpts)
	if err != nil {
		return nil, err
	}
	if consumedResume && a.termResume != nil {
		_ = a.termResume.Delete(sessionKey + ":1")
	}

	var toClose []*terminalSession
	a.terminals.mu.Lock()
	if a.terminals.closed || ctx.Err() != nil {
		a.terminals.mu.Unlock()
		_ = term.Close()
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		return nil, domain.ErrConflict
	}
	sessions := a.terminals.sessions
	if cur := sessions[p.ThreadID]; cur != nil {
		if !p.Reopen || !cur.isExited() {
			a.terminals.mu.Unlock()
			_ = term.Close()
			return cur, nil
		}
		delete(sessions, p.ThreadID)
		toClose = append(toClose, cur)
	} else if len(sessions) >= 4 {
		var replacedID string
		for id, candidate := range sessions {
			if candidate.isExited() {
				replacedID = id
				toClose = append(toClose, candidate)
				break
			}
		}
		if replacedID == "" {
			a.terminals.mu.Unlock()
			_ = term.Close()
			return nil, fmt.Errorf("%w: exit a shell before opening another terminal", domain.ErrConflict)
		}
		delete(sessions, replacedID)
	}
	s := &terminalSession{term: term}
	sessions[p.ThreadID] = s
	a.terminals.mu.Unlock()

	for _, old := range toClose {
		_ = old.close()
	}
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
	a.terminals.closed = true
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

// ApplyPaneProgramStatus mirrors a ProgramStatus record into a running built-in
// terminal pane identified by KEPHAL_PANE_ID (<session_id>:<pane_id>).
func (a *App) ApplyPaneProgramStatus(paneSpec string, rec terminal.ProgramStatus) bool {
	if a == nil {
		return false
	}
	paneSpec = strings.TrimSpace(paneSpec)
	sep := strings.LastIndexByte(paneSpec, ':')
	if sep <= 0 || sep >= len(paneSpec)-1 {
		return false
	}
	sessionKey := paneSpec[:sep]
	paneID, err := strconv.Atoi(paneSpec[sep+1:])
	if err != nil || paneID <= 0 {
		return false
	}

	var term *terminal.Session
	if tid, ok := strings.CutPrefix(sessionKey, "thread:"); ok {
		a.terminals.mu.Lock()
		if s := a.terminals.sessions[tid]; s != nil {
			term = s.term
		}
		a.terminals.mu.Unlock()
	} else if cid, ok := strings.CutPrefix(sessionKey, "cli:"); ok {
		if a.cliTerms != nil {
			a.cliTerms.mu.Lock()
			if tab := a.cliTerms.builtin[cid]; tab != nil {
				term = tab.term
			}
			a.cliTerms.mu.Unlock()
		}
	} else {
		a.terminals.mu.Lock()
		if s := a.terminals.sessions[sessionKey]; s != nil {
			term = s.term
		}
		a.terminals.mu.Unlock()
		if term == nil && a.cliTerms != nil {
			a.cliTerms.mu.Lock()
			if tab := a.cliTerms.builtin[sessionKey]; tab != nil {
				term = tab.term
			}
			a.cliTerms.mu.Unlock()
		}
	}
	if term == nil {
		return false
	}
	return term.ApplyProgramStatus(paneID, rec)
}

// terminalResumeSaver returns the OnResumeChange callback that persists each
// pane's OSC 7577 resume record under "<sessionKey>:<pane>", or nil when program
// resume is off. Session terminals and built-in CLI tabs share it.
func (a *App) terminalResumeSaver(sessionKey string, enabled bool) func(int, *terminal.ResumeRecord) {
	if !enabled || a.termResume == nil {
		return nil
	}
	store := a.termResume
	return func(paneID int, rec *terminal.ResumeRecord) {
		_ = store.Save(fmt.Sprintf("%s:%d", sessionKey, paneID), rec)
	}
}
