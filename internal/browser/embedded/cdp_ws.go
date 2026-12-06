package embedded

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gobwas/ws"
	"github.com/gobwas/ws/wsutil"
)

type cdpEnvelope struct {
	ID        int64           `json:"id,omitempty"`
	SessionID string          `json:"sessionId,omitempty"`
	Method    string          `json:"method,omitempty"`
	Params    json.RawMessage `json:"params,omitempty"`
	Result    json.RawMessage `json:"result,omitempty"`
	Error     *struct {
		Code    int    `json:"code"`
		Message string `json:"message"`
	} `json:"error,omitempty"`
}

type cdpReply struct {
	result json.RawMessage
	err    error
}

type cdpClient struct {
	conn      net.Conn
	writeSlot chan struct{}
	mu        sync.Mutex
	waiters   map[int64]chan cdpReply
	nextID    atomic.Int64
	onEvent   func(sessionID, method string, params json.RawMessage)
	closed    chan struct{}
	once      sync.Once
}

func dialCDP(ctx context.Context, wsURL string, onEvent func(sessionID, method string, params json.RawMessage)) (*cdpClient, error) {
	conn, _, _, err := ws.Dial(ctx, wsURL)
	if err != nil {
		return nil, err
	}
	c := newCDPClient(conn, onEvent)
	go c.readLoop()
	return c, nil
}

func newCDPClient(conn net.Conn, onEvent func(sessionID, method string, params json.RawMessage)) *cdpClient {
	return &cdpClient{
		conn:      conn,
		writeSlot: make(chan struct{}, 1),
		waiters:   make(map[int64]chan cdpReply),
		onEvent:   onEvent,
		closed:    make(chan struct{}),
	}
}

func (c *cdpClient) Close() {
	c.once.Do(func() {
		close(c.closed)
		_ = c.conn.Close()
		c.mu.Lock()
		for id, ch := range c.waiters {
			ch <- cdpReply{err: errors.New("cdp connection closed")}
			delete(c.waiters, id)
		}
		c.mu.Unlock()
	})
}

func (c *cdpClient) readLoop() {
	defer c.Close()
	for {
		data, op, err := wsutil.ReadServerData(c.conn)
		if err != nil {
			return
		}
		if op != ws.OpText && op != ws.OpBinary {
			continue
		}
		var env cdpEnvelope
		if json.Unmarshal(data, &env) != nil {
			continue
		}
		if env.ID != 0 {
			c.mu.Lock()
			ch := c.waiters[env.ID]
			delete(c.waiters, env.ID)
			c.mu.Unlock()
			if ch != nil {
				if env.Error != nil {
					ch <- cdpReply{err: fmt.Errorf("cdp %d: %s", env.Error.Code, env.Error.Message)}
				} else {
					res := env.Result
					if len(res) == 0 {
						res = json.RawMessage(`{}`)
					}
					ch <- cdpReply{result: res}
				}
			}
			continue
		}
		if env.Method != "" && c.onEvent != nil {
			c.onEvent(env.SessionID, env.Method, env.Params)
		}
	}
}

func (c *cdpClient) writePayload(ctx context.Context, payload map[string]any) error {
	b, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	select {
	case c.writeSlot <- struct{}{}:
		defer func() { <-c.writeSlot }()
	case <-c.closed:
		return errors.New("cdp connection closed")
	case <-ctx.Done():
		return ctx.Err()
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	deadline := time.Now().Add(3 * time.Second)
	if until, ok := ctx.Deadline(); ok && until.Before(deadline) {
		deadline = until
	}
	_ = c.conn.SetWriteDeadline(deadline)
	err = wsutil.WriteClientText(c.conn, b)
	_ = c.conn.SetWriteDeadline(time.Time{})
	if err != nil {
		c.Close() // A partial WebSocket frame cannot be resumed by another writer.
	}
	return err
}

func (c *cdpClient) Send(sessionID, method string, params any) error {
	id := c.nextID.Add(1)
	payload := map[string]any{"id": id, "method": method}
	if sessionID != "" {
		payload["sessionId"] = sessionID
	}
	if params != nil {
		payload["params"] = params
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	return c.writePayload(ctx, payload)
}

func (c *cdpClient) Call(ctx context.Context, sessionID, method string, params any) (json.RawMessage, error) {
	id := c.nextID.Add(1)
	ch := make(chan cdpReply, 1)
	c.mu.Lock()
	select {
	case <-c.closed:
		c.mu.Unlock()
		return nil, errors.New("cdp connection closed")
	default:
	}
	c.waiters[id] = ch
	c.mu.Unlock()

	payload := map[string]any{"id": id, "method": method}
	if sessionID != "" {
		payload["sessionId"] = sessionID
	}
	if params != nil {
		payload["params"] = params
	}
	if err := c.writePayload(ctx, payload); err != nil {
		c.mu.Lock()
		delete(c.waiters, id)
		c.mu.Unlock()
		return nil, err
	}

	select {
	case rep := <-ch:
		return rep.result, rep.err
	case <-ctx.Done():
		c.mu.Lock()
		delete(c.waiters, id)
		c.mu.Unlock()
		return nil, ctx.Err()
	case <-c.closed:
		return nil, errors.New("cdp connection closed")
	}
}
