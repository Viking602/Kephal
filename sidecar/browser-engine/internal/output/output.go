package output

import (
	"encoding/json"
	"net"
	"sync"

	"kephal-browser-engine/internal/wire"
)

type Role uint8

const (
	RoleUnknown Role = iota
	RoleControl
	RoleSurface
)

const clientWriteQueueSize = 512

type clientConn struct {
	id      uint64
	role    Role
	conn    net.Conn
	texture string
	port    string

	mu     sync.Mutex
	closed bool
	ch     chan []byte
}

type TextureSurface struct {
	ID   uint64
	Port string
}

func (c *clientConn) enqueue(line []byte) bool {
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return false
	}
	select {
	case c.ch <- line:
		c.mu.Unlock()
		return true
	default:
		c.closed = true
		close(c.ch)
		c.mu.Unlock()
		_ = c.conn.Close()
		return false
	}
}

func (c *clientConn) close() {
	c.mu.Lock()
	if !c.closed {
		c.closed = true
		close(c.ch)
	}
	c.mu.Unlock()
}

// Hub routes NDJSON EngineMsg events to simultaneously connected Kephal Daemon
// ("control") and MyGo GUI ("surface") AF_UNIX clients.
type Hub struct {
	mu      sync.RWMutex
	clients map[uint64]*clientConn
}

func NewHub() *Hub {
	return &Hub{clients: make(map[uint64]*clientConn)}
}

func (h *Hub) Add(id uint64, conn net.Conn) {
	c := &clientConn{
		id:   id,
		role: RoleUnknown,
		conn: conn,
		ch:   make(chan []byte, clientWriteQueueSize),
	}
	h.mu.Lock()
	prev := h.clients[id]
	h.clients[id] = c
	h.mu.Unlock()
	if prev != nil {
		prev.close()
	}
	go h.writeLoop(c)
}

func (h *Hub) writeLoop(c *clientConn) {
	const maxBatchBytes = 64 * 1024
	var batch []byte
	for line := range c.ch {
		batch = append(batch[:0], line...)
		// Coalesce immediately queued frames/events into a single socket Write
		// to minimize AF_UNIX syscalls during high-frequency 240/250 Hz bursts.
	drain:
		for len(batch) < maxBatchBytes {
			select {
			case next, ok := <-c.ch:
				if !ok {
					break drain
				}
				batch = append(batch, next...)
			default:
				break drain
			}
		}
		if _, err := c.conn.Write(batch); err != nil {
			h.removeClient(c)
			_ = c.conn.Close()
			return
		}
	}
}

func (h *Hub) removeClient(c *clientConn) {
	h.mu.Lock()
	if cur := h.clients[c.id]; cur == c {
		delete(h.clients, c.id)
	}
	h.mu.Unlock()
	c.close()
}

func (h *Hub) SetRole(id uint64, role Role) {
	h.mu.Lock()
	if c := h.clients[id]; c != nil {
		c.role = role
	}
	h.mu.Unlock()
}

func (h *Hub) SetTextureFormat(id uint64, format, port string) {
	h.mu.Lock()
	if c := h.clients[id]; c != nil && c.role == RoleSurface {
		c.texture, c.port = format, port
	}
	h.mu.Unlock()
}

// A shared texture has a single reader. Multiple GUI connections use the
// existing SHM broadcast path.
func (h *Hub) TextureSurface(format string) TextureSurface {
	h.mu.RLock()
	defer h.mu.RUnlock()
	var surface TextureSurface
	for _, c := range h.clients {
		if c.role != RoleSurface {
			continue
		}
		if surface.ID != 0 || c.texture != format {
			return TextureSurface{}
		}
		surface = TextureSurface{ID: c.id, Port: c.port}
	}
	return surface
}

func (h *Hub) Remove(id uint64) int {
	h.mu.Lock()
	c := h.clients[id]
	delete(h.clients, id)
	n := len(h.clients)
	h.mu.Unlock()
	if c != nil {
		c.close()
	}
	return n
}

func (h *Hub) HasClients() bool {
	h.mu.RLock()
	n := len(h.clients)
	h.mu.RUnlock()
	return n > 0
}

func marshalLine(msg wire.EngineMsg) ([]byte, bool) {
	b, err := json.Marshal(msg)
	if err != nil {
		return nil, false
	}
	return append(b, '\n'), true
}

func (h *Hub) SendTo(id uint64, msg wire.EngineMsg) {
	line, ok := marshalLine(msg)
	if !ok {
		return
	}
	h.mu.RLock()
	c := h.clients[id]
	h.mu.RUnlock()
	if c == nil {
		return
	}
	if !c.enqueue(line) {
		h.removeClient(c)
	}
}

// SendControl delivers control-plane messages to Daemon ("control") clients.
func (h *Hub) SendControl(msg wire.EngineMsg) {
	line, ok := marshalLine(msg)
	if !ok {
		return
	}
	h.mu.RLock()
	targets := make([]*clientConn, 0, len(h.clients))
	for _, c := range h.clients {
		if c.role == RoleControl || c.role == RoleUnknown {
			targets = append(targets, c)
		}
	}
	h.mu.RUnlock()
	for _, c := range targets {
		if !c.enqueue(line) {
			h.removeClient(c)
		}
	}
}

// SendFrame delivers SHM pool/frame messages directly to GUI ("surface") clients.
// If no surface client is attached yet, falls back to control clients so headless
// single-client tests still receive frames.
func (h *Hub) SendFrame(msg wire.EngineMsg) {
	line, ok := marshalLine(msg)
	if !ok {
		return
	}
	h.mu.RLock()
	hasSurface := false
	for _, c := range h.clients {
		if c.role == RoleSurface {
			hasSurface = true
			break
		}
	}
	targets := make([]*clientConn, 0, len(h.clients))
	for _, c := range h.clients {
		if hasSurface {
			if c.role == RoleSurface {
				targets = append(targets, c)
			}
		} else if c.role == RoleControl || c.role == RoleUnknown {
			targets = append(targets, c)
		}
	}
	h.mu.RUnlock()
	for _, c := range targets {
		if !c.enqueue(line) {
			h.removeClient(c)
		}
	}
}
