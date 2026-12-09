package codex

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
	defaultCodexIdleTTL = 10 * time.Minute
	defaultCodexMaxIdle = 4
)

type codexServer struct {
	threadKey string
	launchSig string

	proc      *stdio.Process
	rpc       *rpc
	life      context.Context
	closeLife context.CancelFunc

	loadedThreadID  string
	loadedThreadSig string
	loadedModel     string

	inUse          bool
	evictOnRelease bool
	lastUsed       time.Time
	timer          *time.Timer
	closeOnce      sync.Once
}

func (s *codexServer) close() {
	if s == nil {
		return
	}
	s.closeOnce.Do(func() {
		if s.rpc != nil {
			s.rpc.setActive(false)
		}
		if s.proc != nil {
			s.proc.Close()
		}
		if s.closeLife != nil {
			s.closeLife()
		}
	})
}

type serverPool struct {
	mu      sync.Mutex
	idleTTL time.Duration
	maxIdle int
	closed  bool
	entries map[string]*codexServer
}

func newServerPool(idleTTL time.Duration, maxIdle int) *serverPool {
	if idleTTL <= 0 {
		idleTTL = defaultCodexIdleTTL
	}
	if maxIdle <= 0 {
		maxIdle = defaultCodexMaxIdle
	}
	return &serverPool{
		idleTTL: idleTTL,
		maxIdle: maxIdle,
		entries: make(map[string]*codexServer),
	}
}

// acquire returns an idle warm codex app-server matching threadKey and launchSig.
// If a cached entry for threadKey is dead or has a different launchSig, it is
// evicted and closed cleanly before returning nil.
func (p *serverPool) acquire(threadKey, launchSig string) *codexServer {
	if p == nil || threadKey == "" {
		return nil
	}
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return nil
	}
	srv := p.entries[threadKey]
	if srv == nil || srv.inUse {
		p.mu.Unlock()
		return nil
	}
	if srv.timer != nil {
		srv.timer.Stop()
		srv.timer = nil
	}
	if !srv.rpc.alive() || srv.launchSig != launchSig {
		delete(p.entries, threadKey)
		p.mu.Unlock()
		srv.close()
		return nil
	}
	srv.inUse = true
	srv.rpc.drainInbox()
	srv.rpc.setActive(true)
	p.mu.Unlock()
	return srv
}

// register installs a freshly started active server for threadKey. Any prior idle
// server under the same key is closed cleanly outside the lock.
func (p *serverPool) register(srv *codexServer) {
	if p == nil || srv == nil || srv.threadKey == "" {
		return
	}
	var stale *codexServer
	p.mu.Lock()
	if p.closed {
		srv.evictOnRelease = true
		p.mu.Unlock()
		return
	}
	if old := p.entries[srv.threadKey]; old != nil && old != srv && !old.inUse {
		if old.timer != nil {
			old.timer.Stop()
			old.timer = nil
		}
		stale = old
	}
	srv.inUse = true
	p.entries[srv.threadKey] = srv
	p.mu.Unlock()
	if stale != nil {
		stale.close()
	}
}

// release returns srv to the warm pool if keep is true and the server is still healthy,
// otherwise closes and removes it immediately.
func (p *serverPool) release(srv *codexServer, keep bool) {
	if srv == nil {
		return
	}
	if p == nil {
		srv.close()
		return
	}
	var toClose []*codexServer
	p.mu.Lock()
	srv.inUse = false
	canKeep := keep && !p.closed && !srv.evictOnRelease && srv.rpc.alive() && p.entries[srv.threadKey] == srv
	if !canKeep {
		if srv.timer != nil {
			srv.timer.Stop()
			srv.timer = nil
		}
		if p.entries[srv.threadKey] == srv {
			delete(p.entries, srv.threadKey)
		}
		toClose = append(toClose, srv)
		p.mu.Unlock()
		for _, c := range toClose {
			c.close()
		}
		return
	}
	srv.rpc.setActive(false)
	srv.rpc.drainInbox()
	srv.lastUsed = time.Now()
	srv.timer = time.AfterFunc(p.idleTTL, func() {
		p.reapIfIdle(srv)
	})

	// Enforce maxIdle LRU cap across idle servers.
	var idle []*codexServer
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
			if victim == srv {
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

func (p *serverPool) reapIfIdle(target *codexServer) {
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

func (p *serverPool) evictThread(threadKey string) {
	if p == nil || threadKey == "" {
		return
	}
	var victim *codexServer
	p.mu.Lock()
	if srv := p.entries[threadKey]; srv != nil {
		if srv.inUse {
			srv.evictOnRelease = true
		} else {
			if srv.timer != nil {
				srv.timer.Stop()
				srv.timer = nil
			}
			delete(p.entries, threadKey)
			victim = srv
		}
	}
	p.mu.Unlock()
	if victim != nil {
		victim.close()
	}
}

func (p *serverPool) closeAll() {
	if p == nil {
		return
	}
	var victims []*codexServer
	p.mu.Lock()
	p.closed = true
	for key, srv := range p.entries {
		if srv.inUse {
			srv.evictOnRelease = true
			continue
		}
		if srv.timer != nil {
			srv.timer.Stop()
			srv.timer = nil
		}
		delete(p.entries, key)
		victims = append(victims, srv)
	}
	p.mu.Unlock()
	for _, srv := range victims {
		srv.close()
	}
}

func (p *serverPool) idleCount() int {
	if p == nil {
		return 0
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	n := 0
	for _, srv := range p.entries {
		if !srv.inUse {
			n++
		}
	}
	return n
}

func codexLaunchSig(resolved platform.ResolvedExecutable, cwd string, args, env []string) string {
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
		Args:   args,
		Env:    sortedEnv,
	})
	return domain.Digest(b)
}

// codexThreadSig hashes the thread-level RPC parameters that take effect on
// thread/start or thread/resume (model and serviceTier are passed per-turn in
// turn/start and therefore do not force a thread/resume round-trip).
func codexThreadSig(params map[string]any) string {
	subset := map[string]any{}
	for _, k := range []string{"cwd", "approvalPolicy", "approvalsReviewer", "sandbox", "config", "developerInstructions"} {
		if v, ok := params[k]; ok {
			subset[k] = v
		}
	}
	b, _ := json.Marshal(subset)
	return domain.Digest(b)
}
