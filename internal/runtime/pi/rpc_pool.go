package pi

import (
	"sort"
	"sync"
	"time"
)

const (
	rpcIdleTTL = 10 * time.Minute
	rpcMaxIdle = 4
)

// rpcPool keeps warm `pi --mode rpc` processes per thread between turns (idle TTL plus
// an LRU cap), so follow-up turns skip Node/Pi startup, extension loading, and session reload.
type rpcPool struct {
	mu      sync.Mutex
	idleTTL time.Duration
	maxIdle int
	closed  bool
	entries map[string]*rpcConn
}

func newRPCPool() *rpcPool {
	return &rpcPool{idleTTL: rpcIdleTTL, maxIdle: rpcMaxIdle, entries: make(map[string]*rpcConn)}
}

// acquire returns the idle connection for threadKey when it is alive, matches launchSig,
// and holds sessionRef; any mismatching idle entry is closed.
func (p *rpcPool) acquire(threadKey, launchSig, sessionRef string) *rpcConn {
	if p == nil || threadKey == "" {
		return nil
	}
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return nil
	}
	c := p.entries[threadKey]
	if c == nil || c.inUse {
		p.mu.Unlock()
		return nil
	}
	if c.timer != nil {
		c.timer.Stop()
		c.timer = nil
	}
	if !c.alive() || c.launchSig != launchSig || sessionRef == "" || c.sessionRef != sessionRef {
		delete(p.entries, threadKey)
		p.mu.Unlock()
		c.close()
		return nil
	}
	c.inUse = true
	p.mu.Unlock()
	return c
}

func (p *rpcPool) register(c *rpcConn) {
	if p == nil || c == nil || c.threadKey == "" {
		return
	}
	var stale *rpcConn
	p.mu.Lock()
	if p.closed {
		c.evictOnRelease = true
		p.mu.Unlock()
		return
	}
	if old := p.entries[c.threadKey]; old != nil && old != c && !old.inUse {
		if old.timer != nil {
			old.timer.Stop()
			old.timer = nil
		}
		stale = old
	}
	c.inUse = true
	p.entries[c.threadKey] = c
	p.mu.Unlock()
	if stale != nil {
		stale.close()
	}
}

func (p *rpcPool) release(c *rpcConn, keep bool) {
	if c == nil {
		return
	}
	if p == nil {
		c.close()
		return
	}
	var toClose []*rpcConn
	p.mu.Lock()
	c.inUse = false
	canKeep := keep && !p.closed && !c.evictOnRelease && c.alive() && c.sessionRef != "" && p.entries[c.threadKey] == c
	if !canKeep {
		if c.timer != nil {
			c.timer.Stop()
			c.timer = nil
		}
		if p.entries[c.threadKey] == c {
			delete(p.entries, c.threadKey)
		}
		p.mu.Unlock()
		c.close()
		return
	}
	c.lastUsed = time.Now()
	c.timer = time.AfterFunc(p.idleTTL, func() { p.reapIfIdle(c) })
	var idle []*rpcConn
	for _, e := range p.entries {
		if !e.inUse {
			idle = append(idle, e)
		}
	}
	if len(idle) > p.maxIdle {
		sort.Slice(idle, func(i, j int) bool { return idle[i].lastUsed.Before(idle[j].lastUsed) })
		for _, victim := range idle[:len(idle)-p.maxIdle] {
			if victim == c {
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
	for _, v := range toClose {
		v.close()
	}
}

func (p *rpcPool) reapIfIdle(target *rpcConn) {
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

// EvictThread closes an idle connection for threadKey, or marks an active one to close
// when its turn finishes.
func (p *rpcPool) EvictThread(threadKey string) {
	if p == nil || threadKey == "" {
		return
	}
	var victim *rpcConn
	p.mu.Lock()
	if c := p.entries[threadKey]; c != nil {
		if c.inUse {
			c.evictOnRelease = true
		} else {
			if c.timer != nil {
				c.timer.Stop()
				c.timer = nil
			}
			delete(p.entries, threadKey)
			victim = c
		}
	}
	p.mu.Unlock()
	if victim != nil {
		victim.close()
	}
}

// EvictAll closes all idle connections and marks in-use ones to close when their turn finishes,
// keeping the pool open for subsequent turns (used when Pi plugins are installed/updated/removed).
func (p *rpcPool) EvictAll() {
	if p == nil {
		return
	}
	var victims []*rpcConn
	p.mu.Lock()
	for key, c := range p.entries {
		if c.inUse {
			c.evictOnRelease = true
			continue
		}
		if c.timer != nil {
			c.timer.Stop()
			c.timer = nil
		}
		delete(p.entries, key)
		victims = append(victims, c)
	}
	p.mu.Unlock()
	for _, c := range victims {
		c.close()
	}
}

// Close closes all idle connections and stops pooling.
func (p *rpcPool) Close() {
	if p == nil {
		return
	}
	var victims []*rpcConn
	p.mu.Lock()
	p.closed = true
	for key, c := range p.entries {
		if c.inUse {
			c.evictOnRelease = true
			continue
		}
		if c.timer != nil {
			c.timer.Stop()
			c.timer = nil
		}
		delete(p.entries, key)
		victims = append(victims, c)
	}
	p.mu.Unlock()
	for _, c := range victims {
		c.close()
	}
}
