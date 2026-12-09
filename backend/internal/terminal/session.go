package terminal

import (
	"context"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"slices"
	"strings"
	"sync"
	"time"
)

const (
	MaxInputBytes    = 1 << 20
	maxSessionPanes  = 8
	minFrameInterval = 4 * time.Millisecond
	syncHoldTimeout  = 50 * time.Millisecond
)

var (
	ErrPaneNotFound = errors.New("terminal pane not found")
	ErrPaneLimit    = errors.New("terminal pane limit reached")
	ErrLastPane     = errors.New("cannot close the last terminal pane")
)

type pane struct {
	id       int
	resize   sync.Mutex
	ptySize  Size // last successful system resize, protected by resize
	screen   *screen
	pty      ptyProcess
	writes   chan []byte
	probeCh  chan struct{}
	stop     chan struct{}
	ended    bool
	exitCode int
}

// Session owns a split tree and the shell, emulator and history of every leaf.
// Frame payloads are immutable once returned, including image data and layout.
type Session struct {
	mu          sync.Mutex
	sessionID   string
	panes       map[int]*pane
	layout      *Layout
	shell       Options
	seq         int64
	layoutRev   int64
	nextPane    int
	nextSplit   int
	active      int
	changed     chan struct{}
	lastFrameAt time.Time
	closed      bool
	wait        sync.WaitGroup
}

func Start(opts, splitShell Options) (*Session, error) {
	if len(opts.Command) == 0 || opts.Command[0] == "" {
		return nil, errors.New("terminal shell executable is required")
	}
	sid := strings.TrimSpace(opts.SessionID)
	if sid == "" {
		sid = strings.TrimSpace(splitShell.SessionID)
	}
	s := &Session{sessionID: sid, panes: make(map[int]*pane), shell: splitShell, changed: make(chan struct{})}
	size := Size{Cols: 80, Rows: 24}
	s.nextPane++
	paneID := s.nextPane
	launchOpts, oscToken := preparePaneLaunch(opts, s.sessionID, paneID)
	proc, err := startPTY(launchOpts, size, oscToken)
	if err != nil {
		return nil, err
	}
	p := s.addPane(paneID, proc, opts, size, oscToken)
	s.layout = &Layout{Pane: p.id}
	s.active = p.id
	s.changeLayout()
	s.run(p)
	return s, nil
}

func preparePaneLaunch(opts Options, sessionID string, paneID int) (Options, string) {
	launchOpts := opts
	if sessionID != "" {
		env := slices.Clone(opts.Env)
		env = append(env, fmt.Sprintf("KEPHAL_PANE_ID=%s:%d", sessionID, paneID))
		launchOpts.Env = env
	}
	var oscToken string
	if !opts.DisableOSC7577 {
		if tok, err := GenerateOSC7577Token(); err == nil {
			oscToken = tok
		}
	}
	return launchOpts, oscToken
}

func (s *Session) addPane(paneID int, proc ptyProcess, opts Options, size Size, oscToken string) *pane {
	p := &pane{id: paneID, screen: newScreen(size), pty: proc, ptySize: size, writes: make(chan []byte, 16), probeCh: make(chan struct{}, 1), stop: make(chan struct{})}
	p.screen.defaultColors = opts.Colors
	p.screen.loc.initCwd(opts.Dir)
	p.screen.osc7577.token = oscToken
	p.screen.osc7577.ptyDev = proc.ptyDev()
	if cb := opts.OnResumeChange; cb != nil {
		pid := paneID
		p.screen.osc7577.onChange = func(rec *ResumeRecord) {
			cb(pid, rec)
		}
	}
	p.screen.rev = s.seq + 1
	for _, l := range p.screen.main.lines {
		l.rev = s.seq + 1
	}
	s.panes[p.id] = p
	return p
}

func (s *Session) run(p *pane) {
	readDone := make(chan struct{})
	writerDone := make(chan struct{})
	probeDone := make(chan struct{})
	go func() {
		defer close(probeDone)
		for {
			select {
			case <-p.stop:
				return
			case <-p.probeCh:
				// Debounce briefly so cd/ssh/exit completes before inspecting foreground state.
				timer := time.NewTimer(180 * time.Millisecond)
				select {
				case <-p.stop:
					timer.Stop()
					return
				case <-timer.C:
				}
				// Drain any signal queued during debounce.
				select {
				case <-p.probeCh:
				default:
				}
				s.mu.Lock()
				alive := s.panes[p.id] == p && !s.closed && !p.ended
				needCwd := alive && !p.screen.loc.osc7Seen
				s.mu.Unlock()
				if !alive {
					return
				}
				fgSSH, atLocalShell, probedCwd, ok := probePTYForeground(p.pty, needCwd)
				if !ok {
					continue
				}
				s.mu.Lock()
				if s.panes[p.id] == p && !s.closed && !p.ended {
					if p.screen.applyForegroundProbe(fgSSH, atLocalShell, probedCwd) {
						p.screen.rev = s.seq + 1
						s.notify()
					}
				}
				s.mu.Unlock()
			}
		}
	}()
	go func() {
		defer close(writerDone)
		for {
			select {
			case <-p.stop:
				return
			case data := <-p.writes:
				for len(data) > 0 {
					n, err := p.pty.Write(data)
					if err != nil || n == 0 {
						return
					}
					data = data[n:]
				}
			}
		}
	}()
	go func() {
		defer close(readDone)
		buf := make([]byte, 64<<10)
		for {
			n, err := p.pty.Read(buf)
			if n != 0 {
				s.mu.Lock()
				if s.panes[p.id] == p && !s.closed {
					p.screen.rev = s.seq + 1
					reply := p.screen.parser.feed(p.screen, buf[:n])
					_ = p.enqueue(reply)
					if p.screen.loc.consumeProbeNeeded() {
						p.triggerProbe()
					}
					s.notify()
				}
				s.mu.Unlock()
			}
			if err != nil {
				return
			}
		}
	}()
	s.wait.Go(func() {
		code := p.pty.Wait()
		// A background child can still hold a Unix slave descriptor.
		timer := time.NewTimer(500 * time.Millisecond)
		select {
		case <-readDone:
		case <-timer.C:
			_ = p.pty.Close()
			<-readDone
		}
		timer.Stop()
		_ = p.pty.Close()
		close(p.stop)
		<-writerDone
		<-probeDone
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.panes[p.id] == p && !s.closed {
			p.ended, p.exitCode, p.screen.rev = true, code, s.seq+1
			if p.screen.programStatus.pruneEphemeral() {
				p.screen.statusRev = p.screen.rev
			}
			p.screen.osc7577.pruneExitedPIDs()
			s.notify()
		}
	})
}

func (p *pane) enqueue(data []byte) error {
	if len(data) == 0 {
		return nil
	}
	select {
	case p.writes <- data:
		return nil
	default:
		return errors.New("terminal input queue is full")
	}
}

func (s *Session) notify() {
	s.seq++
	close(s.changed)
	s.changed = make(chan struct{})
}

func (s *Session) changeLayout() {
	s.layoutRev = s.seq + 1
	s.notify()
}

func (s *Session) writingPane(id int) *pane {
	if id != 0 {
		return s.panes[id]
	}
	if p := s.panes[s.active]; p != nil {
		return p
	}
	for n := s.layout; n != nil; n = n.A {
		if n.Pane != 0 {
			return s.panes[n.Pane]
		}
	}
	return nil
}

// SetDefaultColors updates the colors reported by all current and future panes.
func (s *Session) SetDefaultColors(colors DefaultColors) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.shell.Colors = colors
	for _, p := range s.panes {
		p.screen.defaultColors = colors
	}
}

func (s *Session) Focus(id int) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.panes[id] == nil {
		return ErrPaneNotFound
	}
	if id != s.active {
		s.active = id
		s.notify()
	}
	return nil
}

func (p *pane) triggerProbe() {
	if p.probeCh == nil {
		return
	}
	select {
	case p.probeCh <- struct{}{}:
	default:
	}
}

func bytesTriggerLocationProbe(data []byte) bool {
	for _, b := range data {
		if b == '\r' || b == '\n' || b == 0x03 || b == 0x04 {
			return true
		}
	}
	return false
}

func (s *Session) Send(id int, in Input, raw []byte) error {
	if len(raw)+len(in.Text) > MaxInputBytes || len(in.Key) > 64 {
		return errors.New("terminal input exceeds limit")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	p := s.writingPane(id)
	if p == nil {
		return ErrPaneNotFound
	}
	if s.closed || p.ended {
		return os.ErrClosed
	}
	var payload []byte
	if in.Kind != "" {
		payload = p.screen.input(in)
	} else {
		payload = slices.Clone(raw)
	}
	if bytesTriggerLocationProbe(payload) {
		p.screen.loc.noteUserSubmit()
		p.triggerProbe()
	}
	return p.enqueue(payload)
}

func (s *Session) Resize(id int, size Size) error {
	size = size.normalized()
	s.mu.Lock()
	p := s.writingPane(id)
	s.mu.Unlock()
	if p == nil {
		return ErrPaneNotFound
	}
	p.resize.Lock()
	defer p.resize.Unlock()
	s.mu.Lock()
	if s.panes[p.id] != p || s.closed {
		s.mu.Unlock()
		return ErrPaneNotFound
	}
	if p.screen.size != size {
		p.screen.rev = s.seq + 1
		p.screen.resize(size)
		s.notify()
	}
	ended := p.ended
	s.mu.Unlock()
	if ended || p.ptySize == size {
		return nil
	}
	// Applications can repaint at the new size before the syscall returns.
	// The grid is ready and the ConPTY reader can keep draining its pipe.
	if err := p.pty.Resize(size); err != nil && !errors.Is(err, os.ErrClosed) {
		return err
	}
	p.ptySize = size
	return nil
}

func (s *Session) Split(id int, vertical bool) error {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return os.ErrClosed
	}
	at := s.writingPane(id)
	if at == nil {
		s.mu.Unlock()
		return ErrPaneNotFound
	}
	if len(s.panes) >= maxSessionPanes {
		s.mu.Unlock()
		return ErrPaneLimit
	}
	opts, size := s.shell, at.screen.size
	s.nextPane++
	paneID := s.nextPane
	sessionID := s.sessionID
	s.wait.Add(1)
	s.mu.Unlock()
	defer s.wait.Done()
	if len(opts.Command) == 0 || opts.Command[0] == "" {
		return errors.New("terminal shell executable is required")
	}
	launchOpts, oscToken := preparePaneLaunch(opts, sessionID, paneID)
	proc, err := startPTY(launchOpts, size, oscToken)
	if err != nil {
		return err
	}
	s.mu.Lock()
	switch {
	case s.closed:
		err = os.ErrClosed
	case s.panes[at.id] != at:
		err = ErrPaneNotFound
	case len(s.panes) >= maxSessionPanes:
		err = ErrPaneLimit
	}
	if err != nil {
		s.mu.Unlock()
		drained := make(chan struct{})
		go func() {
			_, _ = io.Copy(io.Discard, proc)
			close(drained)
		}()
		_ = proc.Close()
		proc.Wait()
		<-drained
		return err
	}
	defer s.mu.Unlock()
	p := s.addPane(paneID, proc, opts, size, oscToken)
	s.nextSplit++
	s.layout, _ = replaceLayout(s.layout, func(n *Layout) bool { return n.Pane == at.id }, func(n *Layout) *Layout {
		return &Layout{A: n, B: &Layout{Pane: p.id}, Split: s.nextSplit, Ratio: 0.5, Vertical: vertical}
	})
	s.active = p.id
	s.changeLayout()
	s.run(p)
	return nil
}

func (s *Session) Ratio(id int, ratio float64) error {
	if id <= 0 || math.IsNaN(ratio) || math.IsInf(ratio, 0) {
		return errors.New("invalid terminal split ratio")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return os.ErrClosed
	}
	var found bool
	s.layout, found = replaceLayout(s.layout, func(n *Layout) bool { return n.Split == id }, func(n *Layout) *Layout {
		newNode := *n
		newNode.Ratio = min(max(ratio, 0.15), 0.85)
		return &newNode
	})
	if !found {
		return ErrPaneNotFound
	}
	s.changeLayout()
	return nil
}

func replaceLayout(node *Layout, match func(*Layout) bool, change func(*Layout) *Layout) (*Layout, bool) {
	if match(node) {
		return change(node), true
	}
	if node.Pane != 0 {
		return node, false
	}
	n := *node
	if left, ok := replaceLayout(n.A, match, change); ok {
		if left == nil {
			return n.B, true
		}
		n.A = left
		return &n, true
	}
	if right, ok := replaceLayout(n.B, match, change); ok {
		if right == nil {
			return n.A, true
		}
		n.B = right
		return &n, true
	}
	return node, false
}

func (s *Session) ClosePane(id int) error {
	s.mu.Lock()
	p := s.panes[id]
	if p == nil || s.closed {
		s.mu.Unlock()
		return ErrPaneNotFound
	}
	if len(s.panes) < 2 {
		s.mu.Unlock()
		return ErrLastPane
	}
	delete(s.panes, id)
	s.layout, _ = replaceLayout(s.layout, func(n *Layout) bool { return n.Pane == id }, func(*Layout) *Layout { return nil })
	if s.active == id {
		s.active = s.writingPane(0).id
	}
	s.changeLayout()
	s.mu.Unlock()
	return p.pty.Close()
}

func (s *Session) Status() (Size, bool, int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var size Size
	var code int
	if p := s.writingPane(0); p != nil {
		size, code = p.screen.size, p.exitCode
	}
	for _, p := range s.panes {
		if !p.ended {
			return size, true, 0
		}
	}
	return size, false, code
}

// ActivePaneLocation returns the active pane's current OSC title, live local CWD,
// and inferred remote location snapshot.
func (s *Session) ActivePaneLocation() PaneLocationSnapshot {
	s.mu.Lock()
	defer s.mu.Unlock()
	p := s.writingPane(0)
	if p == nil || p.screen == nil {
		return PaneLocationSnapshot{}
	}
	return p.screen.locationSnapshot()
}

// PrimaryProgramStatus returns the highest-priority OSC 7501 status record
// across all panes in the session (or nil when none are active).
func (s *Session) PrimaryProgramStatus() *ProgramStatus {
	s.mu.Lock()
	defer s.mu.Unlock()
	var all []ProgramStatus
	ids := make([]int, 0, len(s.panes))
	for id := range s.panes {
		ids = append(ids, id)
	}
	slices.Sort(ids)
	for _, id := range ids {
		p := s.panes[id]
		if snap := p.screen.programStatus.snapshot(); len(snap) > 0 {
			all = append(all, snap...)
		}
	}
	return SelectPrimaryProgramStatus(all)
}

func (s *Session) Close() error {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil
	}
	s.closed = true
	s.notify()
	panes := make([]*pane, 0, len(s.panes))
	for _, p := range s.panes {
		panes = append(panes, p)
	}
	s.mu.Unlock()
	var err error
	for _, p := range panes {
		err = errors.Join(err, p.pty.Close())
	}
	return err
}

func (s *Session) Wait() { s.wait.Wait() }

func (s *Session) frameHoldLocked(after int64) (syncActive bool, immediate bool) {
	if after == 0 || s.layoutRev > after {
		return false, true
	}
	for _, p := range s.panes {
		if p.ended && p.screen.rev > after {
			return false, true
		}
		if !p.ended && p.screen.syncOutput && p.screen.rev > after {
			syncActive = true
		}
	}
	return syncActive, false
}

func (s *Session) NextFrame(ctx context.Context, after int64) (Frame, error) {
	var syncDeadline time.Time
	for {
		s.mu.Lock()
		if s.closed {
			s.mu.Unlock()
			return Frame{}, io.EOF
		}
		if after < 0 || after > s.seq {
			after = 0
		}
		if s.seq > after {
			syncActive, immediate := s.frameHoldLocked(after)
			now := time.Now()
			if syncActive && !immediate {
				if syncDeadline.IsZero() {
					syncDeadline = now.Add(syncHoldTimeout)
				}
				if wait := syncDeadline.Sub(now); wait > 0 {
					change := s.changed
					s.mu.Unlock()
					timer := time.NewTimer(wait)
					select {
					case <-ctx.Done():
						timer.Stop()
						return Frame{}, ctx.Err()
					case <-change:
						timer.Stop()
					case <-timer.C:
					}
					continue
				}
			}
			if !immediate && !s.lastFrameAt.IsZero() {
				if wait := minFrameInterval - now.Sub(s.lastFrameAt); wait > 0 {
					s.mu.Unlock()
					timer := time.NewTimer(wait)
					select {
					case <-ctx.Done():
						timer.Stop()
						return Frame{}, ctx.Err()
					case <-timer.C:
					}
					continue
				}
			}
			s.lastFrameAt = now
			f := s.frame(after)
			s.mu.Unlock()
			return f, nil
		}
		change := s.changed
		s.mu.Unlock()
		select {
		case <-ctx.Done():
			return Frame{}, ctx.Err()
		case <-change:
		}
	}
}

func (s *Session) Snapshot(after int64) Frame {
	s.mu.Lock()
	defer s.mu.Unlock()
	if after < 0 || after > s.seq {
		after = 0
	}
	return s.frame(after)
}

func (s *Session) frame(after int64) Frame {
	f := Frame{Sequence: s.seq, BaseSequence: after, Active: s.active}
	if s.layoutRev > after {
		f.Layout = s.layout
	}
	ids := make([]int, 0, len(s.panes))
	for id, p := range s.panes {
		if after == 0 || p.screen.rev > after {
			ids = append(ids, id)
		}
	}
	slices.Sort(ids)
	for _, id := range ids {
		p := s.panes[id]
		sc := p.screen
		b := sc.active()
		loc := sc.locationSnapshot()
		snap := PaneFrame{
			ID: id, Size: sc.size, Title: loc.Title, Cwd: loc.Cwd,
			Location: loc.Location, RemoteTarget: loc.RemoteTarget, Alternate: sc.altActive,
			Cursor:       Cursor{Row: b.row, Col: b.col, Visible: sc.visible, Shape: sc.cursorShape},
			HistoryStart: sc.history.start, HistoryEnd: sc.history.start + int64(sc.history.count),
			MouseTracking: sc.mouseMode != 0, Ended: p.ended, ExitCode: p.exitCode,
		}
		for i, l := range b.lines {
			if after == 0 || b.scrolled > after || l.rev > after {
				snap.Rows = append(snap.Rows, l.wire(i))
			}
		}
		// History revisions increase from oldest to newest. Most frames only
		// append a small suffix, and cursor-only frames append nothing.
		first := sc.history.count
		for first > 0 && (after == 0 || sc.history.at(first-1).rev > after) {
			first--
		}
		for i := first; i < sc.history.count; i++ {
			snap.History = append(snap.History, sc.history.at(i).line.wire(i))
		}
		sc.graphics.frame(&snap, after)
		if after == 0 {
			if statuses := sc.programStatus.snapshot(); len(statuses) > 0 {
				snap.ProgramStatusChanged = true
				snap.ProgramStatuses = statuses
			}
		} else if sc.statusRev > after {
			snap.ProgramStatusChanged = true
			snap.ProgramStatuses = sc.programStatus.snapshot()
		}
		f.Panes = append(f.Panes, snap)
	}
	return f
}

// ApplyProgramStatus injects a ProgramStatus record directly into a pane using
// the same programStatusStore.apply path as OSC 7501 parsing (Design 8.3).
func (s *Session) ApplyProgramStatus(paneID int, rec ProgramStatus) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return false
	}
	p := s.panes[paneID]
	if p == nil && paneID <= 0 {
		p = s.panes[s.active]
	}
	if p == nil || p.screen == nil {
		return false
	}
	if !p.screen.programStatus.apply(rec) {
		return false
	}
	p.screen.rev = s.seq + 1
	p.screen.statusRev = p.screen.rev
	s.notify()
	return true
}

// PaneProgramStatus returns a snapshot of active ProgramStatus records on paneID.
func (s *Session) PaneProgramStatus(paneID int) []ProgramStatus {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil
	}
	p := s.panes[paneID]
	if p == nil && paneID <= 0 {
		p = s.panes[s.active]
	}
	if p == nil || p.screen == nil {
		return nil
	}
	return p.screen.programStatus.snapshot()
}

// PaneResumeRecord returns the active validated OSC 7577 resume record for paneID, if any.
func (s *Session) PaneResumeRecord(paneID int) (ResumeRecord, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return ResumeRecord{}, false
	}
	p := s.panes[paneID]
	if p == nil && paneID <= 0 {
		p = s.panes[s.active]
	}
	if p == nil || p.screen == nil {
		return ResumeRecord{}, false
	}
	rec := p.screen.osc7577.latestRecord()
	if rec == nil {
		return ResumeRecord{}, false
	}
	return *rec, true
}
