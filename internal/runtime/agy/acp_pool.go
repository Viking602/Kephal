package agy

import (
	"sort"
	"sync"
	"time"
)

const (
	acpIdleTTL = 10 * time.Minute
	acpMaxIdle = 4
)

// acpPool keeps warm `agy acp` processes per thread between turns (idle TTL plus an LRU
// cap), so follow-up turns skip process start-up, the initialize handshake and
// session/resume. It mirrors streamjson.SessionPool's lifecycle rules.
type acpPool struct {
	mu      sync.Mutex
	idleTTL time.Duration
	maxIdle int
	closed  bool
	entries map[string]*acpConn
}

func newACPPool() *acpPool {
	return &acpPool{idleTTL: acpIdleTTL, maxIdle: acpMaxIdle, entries: make(map[string]*acpConn)}
}

// acquire returns the idle connection for threadKey when it is alive, was launched with the
// same signature and is bound to sessionID; any mismatching idle entry is closed.
func (p *acpPool) acquire(threadKey, launchSig, sessionID string) *acpConn {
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
	if !c.alive() || c.launchSig != launchSig || sessionID == "" || c.sessionID != sessionID {
		delete(p.entries, threadKey)
		p.mu.Unlock()
		c.close()
		return nil
	}
	c.inUse = true
	p.mu.Unlock()
	return c
}

func (p *acpPool) register(c *acpConn) {
	if p == nil || c == nil || c.threadKey == "" {
		return
	}
	var stale *acpConn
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

func (p *acpPool) release(c *acpConn, keep bool) {
	if c == nil {
		return
	}
	if p == nil {
		c.close()
		return
	}
	var toClose []*acpConn
	p.mu.Lock()
	c.inUse = false
	canKeep := keep && !p.closed && !c.evictOnRelease && c.alive() && c.sessionID != "" && p.entries[c.threadKey] == c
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
	var idle []*acpConn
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

func (p *acpPool) reapIfIdle(target *acpConn) {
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

// EvictThread closes an idle connection for threadKey, or marks an active one to close when
// its turn ends.
func (p *acpPool) EvictThread(threadKey string) {
	if p == nil || threadKey == "" {
		return
	}
	var victim *acpConn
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

// Close closes all idle connections and stops pooling.
func (p *acpPool) Close() {
	if p == nil {
		return
	}
	var victims []*acpConn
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
