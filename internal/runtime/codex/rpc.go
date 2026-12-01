package codex

import (
	"context"
	"errors"
	"fmt"
	"strconv"
	"sync"
	"sync/atomic"

	"github.com/MoeForge/moego/json"

	"kephal/internal/runtime/stdio"
)

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

func (e *rpcError) Error() string {
	return fmt.Sprintf("Codex RPC %d: %s", e.Code, e.Message)
}

type envelope struct {
	ID     json.RawMessage `json:"id,omitempty"`
	Method string          `json:"method,omitempty"`
	Params json.RawMessage `json:"params,omitempty"`
	Result json.RawMessage `json:"result,omitempty"`
	Error  *rpcError       `json:"error,omitempty"`
}

type rpc struct {
	p       *stdio.Process
	inbox   chan envelope
	done    chan struct{}
	active  atomic.Bool
	mu      sync.Mutex
	next    int
	pending map[string]chan envelope
	readErr error
}

func connect(ctx context.Context, p *stdio.Process) *rpc {
	r := &rpc{p: p, inbox: make(chan envelope, 512), done: make(chan struct{}), pending: make(map[string]chan envelope)}
	r.active.Store(true)
	go func() {
		defer close(r.done)
		defer close(r.inbox)
		for packet := range p.Packets {
			if packet.Err != nil {
				r.readErr = packet.Err
				return
			}
			var msg envelope
			if err := json.Unmarshal(packet.JSON, &msg); err != nil {
				r.readErr = err
				return
			}
			if msg.Method == "" {
				r.mu.Lock()
				reply, tracked := r.pending[string(msg.ID)]
				delete(r.pending, string(msg.ID))
				r.mu.Unlock()
				switch {
				case !tracked:
					continue
				case reply != nil:
					reply <- msg
					continue
				}
				// An asynchronous reply is delivered in order with turn notifications.
			}
			if !r.active.Load() {
				// While the pooled app-server sits idle between turns, discard stray
				// notifications so r.inbox never blocks or leaks into the next turn.
				if len(msg.ID) != 0 {
					_ = r.reject(msg.ID)
				}
				continue
			}
			select {
			case r.inbox <- msg:
			case <-ctx.Done():
				r.readErr = ctx.Err()
				return
			}
		}
		r.readErr = errors.New("Codex closed stdout")
	}()
	return r
}

func (r *rpc) setActive(v bool) {
	r.active.Store(v)
}

func (r *rpc) alive() bool {
	select {
	case <-r.done:
		return false
	default:
		return true
	}
}

func (r *rpc) drainInbox() {
	for {
		select {
		case _, ok := <-r.inbox:
			if !ok {
				return
			}
		default:
			return
		}
	}
}

// sendRequest routes the response through inbox when reply is nil.
func (r *rpc) sendRequest(method string, params any, reply chan envelope) (string, error) {
	r.mu.Lock()
	r.next++
	id := strconv.Itoa(r.next)
	r.pending[id] = reply
	r.mu.Unlock()
	if err := r.p.Write(map[string]any{"id": json.RawMessage(id), "method": method, "params": params}); err != nil {
		r.forgetRequest(id)
		return "", err
	}
	return id, nil
}

func (r *rpc) forgetRequest(id string) {
	r.mu.Lock()
	delete(r.pending, id)
	r.mu.Unlock()
}

func (r *rpc) call(ctx context.Context, method string, params any, v any) error {
	ch := make(chan envelope, 1)
	id, err := r.sendRequest(method, params, ch)
	if err != nil {
		return err
	}
	defer r.forgetRequest(id)
	select {
	case msg := <-ch:
		return unwrap(msg, v)
	case <-r.done:
		select {
		case msg := <-ch:
			return unwrap(msg, v)
		default:
			return r.readErr
		}
	case <-ctx.Done():
		return ctx.Err()
	}
}

func unwrap(msg envelope, v any) error {
	if msg.Error != nil {
		return msg.Error
	}
	if v == nil {
		return nil
	}
	return json.Unmarshal(msg.Result, v)
}

func (r *rpc) notify(method string) error {
	return r.p.Write(map[string]any{"method": method})
}

func (r *rpc) answer(id json.RawMessage, decision string) error {
	return r.p.Write(map[string]any{"id": id, "result": map[string]string{"decision": decision}})
}

func (r *rpc) respond(id json.RawMessage, result any) error {
	return r.p.Write(map[string]any{"id": id, "result": result})
}

func (r *rpc) reject(id json.RawMessage) error {
	return r.p.Write(map[string]any{"id": id, "error": rpcError{Code: -32601, Message: "This client does not support this server request"}})
}
