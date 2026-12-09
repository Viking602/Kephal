package streamjson

import (
	"context"
	"sort"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	"kephal/internal/runtime/stdio"
)

const (
	defaultStreamIdleTTL = 10 * time.Minute
	defaultStreamMaxIdle = 4
)

type warmSession struct {
	threadKey string
	launchSig string

	proc      *stdio.Process
	life      context.Context
	closeLife context.CancelFunc

	sessionID string
	model     string

	pumpMu  sync.Mutex
	exited  bool
	turnCh  chan stdio.Packet
	turnEnd chan struct{}
	dead    chan struct{}

	// Pool-owned fields guarded by SessionPool.mu.
	inUse          bool
	evictOnRelease bool
	lastUsed       time.Time
	timer          *time.Timer
	closeOnce      sync.Once
}

func newWarmSession(threadKey, launchSig string, proc *stdio.Process, life context.Context, closeLife context.CancelFunc) (*warmSession, <-chan stdio.Packet, func()) {
	s := &warmSession{
		threadKey: threadKey,
		launchSig: launchSig,
		proc:      proc,
		life:      life,
		closeLife: closeLife,
		dead:      make(chan struct{}),
	}
	ch, detach := s.beginTurn()
	go s.pump()
	return s, ch, detach
}

func (s *warmSession) pump() {
	defer func() {
		s.pumpMu.Lock()
		s.exited = true
		ch := s.turnCh
		s.turnCh = nil
		s.turnEnd = nil
		s.pumpMu.Unlock()
		if ch != nil {
			close(ch)
		}
		close(s.dead)
	}()
	for pkt := range s.proc.Packets {
		s.pumpMu.Lock()
		ch := s.turnCh
		end := s.turnEnd
		s.pumpMu.Unlock()
		if ch == nil {
			// While idle between turns, drain and discard stray stdout packets
			// so the child process never blocks on a full stdout pipe.
			continue
		}
		select {
		case ch <- pkt:
		case <-end:
		case <-s.life.Done():
			return
		}
	}
}

func (s *warmSession) beginTurn() (<-chan stdio.Packet, func()) {
	s.pumpMu.Lock()
	if s.exited {
		s.pumpMu.Unlock()
		return nil, func() {}
	}
	ch := make(chan stdio.Packet, 128)
	end := make(chan struct{})
	s.turnCh = ch
	s.turnEnd = end
	s.pumpMu.Unlock()

	var once sync.Once
	detach := func() {
		once.Do(func() {
			s.pumpMu.Lock()
			if s.turnCh == ch {
				s.turnCh = nil
				s.turnEnd = nil
			}
			s.pumpMu.Unlock()
			close(end)
		})
	}
	return ch, detach
}

func (s *warmSession) alive() bool {
	if s == nil {
		return false
	}
	select {
	case <-s.dead:
		return false
	default:
		return true
	}
}

func (s *warmSession) close() {
	if s == nil {
		return
	}
	s.closeOnce.Do(func() {
		if s.closeLife != nil {
			s.closeLife()
		}
		if s.proc != nil {
			s.proc.Close()
		}
		if s.dead != nil {
			<-s.dead
		}
	})
}

// SessionPool maintains warm bidirectional stream-json CLI subprocesses keyed
// by thread ID, with idle TTL auto-reclaim and an LRU cap.
type SessionPool struct {
	mu      sync.Mutex
	idleTTL time.Duration
	maxIdle int
	closed  bool
	entries map[string]*warmSession
}

// NewPool creates a stream-json session pool with default idle TTL and LRU limits.
func NewPool() *SessionPool {
	return newSessionPool(defaultStreamIdleTTL, defaultStreamMaxIdle)
}

func newSessionPool(idleTTL time.Duration, maxIdle int) *SessionPool {
	if idleTTL <= 0 {
		idleTTL = defaultStreamIdleTTL
	}
	if maxIdle <= 0 {
		maxIdle = defaultStreamMaxIdle
	}
	return &SessionPool{
		idleTTL: idleTTL,
		maxIdle: maxIdle,
		entries: make(map[string]*warmSession),
	}
}

// acquire returns an idle warm session matching threadKey, launchSig, and
// expectedSessionID. If an idle entry exists for threadKey but is dead or
// mismatched (including when expectedSessionID is empty for a fresh session),
// it is evicted and closed cleanly before returning nil.
func (p *SessionPool) acquire(threadKey, launchSig, expectedSessionID string) *warmSession {
	if p == nil || threadKey == "" {
		return nil
	}
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return nil
	}
	sess := p.entries[threadKey]
	if sess == nil || sess.inUse {
		p.mu.Unlock()
		return nil
	}
	if sess.timer != nil {
		sess.timer.Stop()
		sess.timer = nil
	}
	matches := sess.alive() &&
		sess.launchSig == launchSig &&
		expectedSessionID != "" &&
		sess.sessionID == expectedSessionID
	if !matches {
		delete(p.entries, threadKey)
		p.mu.Unlock()
		sess.close()
		return nil
	}
	sess.inUse = true
	p.mu.Unlock()
	return sess
}

func (p *SessionPool) register(sess *warmSession) {
	if p == nil || sess == nil || sess.threadKey == "" {
		return
	}
	var stale *warmSession
	p.mu.Lock()
	if p.closed {
		sess.evictOnRelease = true
		p.mu.Unlock()
		return
	}
	if old := p.entries[sess.threadKey]; old != nil && old != sess && !old.inUse {
		if old.timer != nil {
			old.timer.Stop()
			old.timer = nil
		}
		stale = old
	}
	sess.inUse = true
	p.entries[sess.threadKey] = sess
	p.mu.Unlock()
	if stale != nil {
		stale.close()
	}
}

func (p *SessionPool) release(sess *warmSession, keep bool) {
	if sess == nil {
		return
	}
	if p == nil {
		sess.close()
		return
	}
	var toClose []*warmSession
	p.mu.Lock()
	sess.inUse = false
	canKeep := keep && !p.closed && !sess.evictOnRelease && sess.alive() && sess.sessionID != "" && p.entries[sess.threadKey] == sess
	if !canKeep {
		if sess.timer != nil {
			sess.timer.Stop()
			sess.timer = nil
		}
		if p.entries[sess.threadKey] == sess {
			delete(p.entries, sess.threadKey)
		}
		toClose = append(toClose, sess)
		p.mu.Unlock()
		for _, c := range toClose {
			c.close()
		}
		return
	}
	sess.lastUsed = time.Now()
	sess.timer = time.AfterFunc(p.idleTTL, func() {
		p.reapIfIdle(sess)
	})

	var idle []*warmSession
	for _, entry := range p.entries {
		if !entry.inUse {
			idle = append(idle, entry)
		}
	}
	if len(idle) > p.maxIdle {
		sort.Slice(idle, func(i, j int) bool {
			return idle[i].lastUsed.Before(idle[j].lastUsed)
		})
		excess := len(idle) - p.maxIdle
		for i := 0; i < excess; i++ {
			victim := idle[i]
			if victim == sess {
				continue
			}
			if victim.timer != nil {
				victim.timer.Stop()
				victim.timer = nil
			}
			delete(p.entries, victim.threadKey)
			toClose = append(toClose, victim)
		}
	}
	p.mu.Unlock()
	for _, c := range toClose {
		c.close()
	}
}

func (p *SessionPool) reapIfIdle(target *warmSession) {
	p.mu.Lock()
	cur := p.entries[target.threadKey]
	if cur != target || cur.inUse {
		p.mu.Unlock()
		return
	}
	cur.timer = nil
	delete(p.entries, target.threadKey)
	p.mu.Unlock()
	cur.close()
}

// EvictThread closes any idle session for threadKey, or marks an active one
// to be closed immediately when its current turn finishes.
func (p *SessionPool) EvictThread(threadKey string) {
	if p == nil || threadKey == "" {
		return
	}
	var victim *warmSession
	p.mu.Lock()
	if sess := p.entries[threadKey]; sess != nil {
		if sess.inUse {
			sess.evictOnRelease = true
		} else {
			if sess.timer != nil {
				sess.timer.Stop()
				sess.timer = nil
			}
			delete(p.entries, threadKey)
			victim = sess
		}
	}
	p.mu.Unlock()
	if victim != nil {
		victim.close()
	}
}

// Close closes all idle sessions immediately and prevents future pooling.
func (p *SessionPool) Close() {
	if p == nil {
		return
	}
	var victims []*warmSession
	p.mu.Lock()
	p.closed = true
	for key, sess := range p.entries {
		if sess.inUse {
			sess.evictOnRelease = true
			continue
		}
		if sess.timer != nil {
			sess.timer.Stop()
			sess.timer = nil
		}
		delete(p.entries, key)
		victims = append(victims, sess)
	}
	p.mu.Unlock()
	for _, sess := range victims {
		sess.close()
	}
}

func (p *SessionPool) idleCount() int {
	if p == nil {
		return 0
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	n := 0
	for _, sess := range p.entries {
		if !sess.inUse {
			n++
		}
	}
	return n
}

func streamLaunchSig(resolved platform.ResolvedExecutable, cwd string, argsNoResume, env []string) string {
	sortedEnv := append([]string(nil), env...)
	sort.Strings(sortedEnv)
	b, _ := json.Marshal(struct {
		Path   string   `json:"p"`
		Prefix []string `json:"x"`
		Cwd    string   `json:"c"`
		Args   []string `json:"a"`
		Env    []string `json:"e"`
	}{
		Path:   resolved.Path,
		Prefix: resolved.PrefixArgs,
		Cwd:    cwd,
		Args:   argsNoResume,
		Env:    sortedEnv,
	})
	return domain.Digest(b)
}
