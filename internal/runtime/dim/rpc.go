package dim

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"

	"github.com/MoeForge/moego/json"
)

type rpcNotification struct {
	Method    string
	SessionID string
	Params    json.RawMessage
}

// rpcClient multiplexes JSON-RPC 2.0 requests and session-scoped server
// notifications over a single NDJSON Unix socket or Windows Named Pipe.
type rpcClient struct {
	conn net.Conn

	writeMu sync.Mutex
	nextID  atomic.Int64

	pendingMu sync.Mutex
	pending   map[int64]chan rpcResponse

	subMu       sync.RWMutex
	subscribers map[string][]chan rpcNotification

	hello   helloResult
	closeCh chan struct{}
	closeOnce sync.Once

	errMu    sync.Mutex
	closeErr error
}

type rpcResponse struct {
	result json.RawMessage
	err    error
}

func newRPCClient(conn net.Conn) *rpcClient {
	c := &rpcClient{
		conn:        conn,
		pending:     make(map[int64]chan rpcResponse),
		subscribers: make(map[string][]chan rpcNotification),
		closeCh:     make(chan struct{}),
	}
	go c.readLoop()
	return c
}

// negotiateHello performs the Dim `hello` handshake with protocol v4 -> v3
// step-down, opening a fresh connection per attempt as required by Dim's server.
func negotiateHello(ctx context.Context, endpoint string) (*rpcClient, error) {
	for version := uint32(protocolVersionMax); version >= protocolVersionFloor; version-- {
		conn, err := dialEndpoint(ctx, endpoint)
		if err != nil {
			return nil, err
		}
		client := newRPCClient(conn)
		var res helloResult
		err = client.Call(ctx, "hello", helloParams{
			ProtocolVersion: version,
			ClientKind:      "other",
			ClientName:      "vortex",
		}, &res)
		if err == nil {
			client.hello = res
			return client, nil
		}
		_ = client.Close()
		var rpcErr *rpcError
		if errors.As(err, &rpcErr) && rpcErr.isProtocolVersionRefused() && version > protocolVersionFloor {
			continue
		}
		return nil, err
	}
	return nil, fmt.Errorf("dim daemon did not accept protocol versions %d..%d", protocolVersionFloor, protocolVersionMax)
}

func (c *rpcClient) Features() []string {
	return c.hello.Features
}

func (c *rpcClient) HasFeature(name string) bool {
	return slices.Contains(c.hello.Features, name)
}

func (c *rpcClient) ServerVersion() string {
	return c.hello.ServerVersion
}

func (c *rpcClient) ProtocolVersion() uint32 {
	return c.hello.ProtocolVersion
}

func (c *rpcClient) Closed() <-chan struct{} {
	return c.closeCh
}

func (c *rpcClient) IsClosed() bool {
	select {
	case <-c.closeCh:
		return true
	default:
		return false
	}
}

func (c *rpcClient) CloseErr() error {
	c.errMu.Lock()
	defer c.errMu.Unlock()
	return c.closeErr
}

func (c *rpcClient) Close() error {
	c.closeWithError(nil)
	return nil
}

func (c *rpcClient) closeWithError(err error) {
	c.closeOnce.Do(func() {
		c.errMu.Lock()
		c.closeErr = err
		c.errMu.Unlock()

		_ = c.conn.Close()

		c.pendingMu.Lock()
		for id, ch := range c.pending {
			respErr := err
			if respErr == nil {
				respErr = io.ErrClosedPipe
			}
			ch <- rpcResponse{err: respErr}
			delete(c.pending, id)
		}
		c.pendingMu.Unlock()

		close(c.closeCh)
	})
}

func (c *rpcClient) Call(ctx context.Context, method string, params any, out any) error {
	if c.IsClosed() {
		if err := c.CloseErr(); err != nil {
			return err
		}
		return io.ErrClosedPipe
	}
	if params == nil {
		params = struct{}{}
	}
	id := c.nextID.Add(1)
	req := rpcRequest{
		JSONRPC: "2.0",
		ID:      id,
		Method:  method,
		Params:  params,
	}
	payload, err := json.Marshal(req)
	if err != nil {
		return err
	}
	if len(payload)+1 > maxFrameBytes {
		return fmt.Errorf("dim rpc request %s exceeds 16 MiB frame limit (%d bytes)", method, len(payload))
	}
	payload = append(payload, '\n')

	respCh := make(chan rpcResponse, 1)
	c.pendingMu.Lock()
	if c.IsClosed() {
		c.pendingMu.Unlock()
		return io.ErrClosedPipe
	}
	c.pending[id] = respCh
	c.pendingMu.Unlock()

	c.writeMu.Lock()
	_, writeErr := c.conn.Write(payload)
	c.writeMu.Unlock()
	if writeErr != nil {
		c.pendingMu.Lock()
		delete(c.pending, id)
		c.pendingMu.Unlock()
		c.closeWithError(writeErr)
		return writeErr
	}

	select {
	case <-ctx.Done():
		c.pendingMu.Lock()
		delete(c.pending, id)
		c.pendingMu.Unlock()
		return ctx.Err()
	case resp := <-respCh:
		if resp.err != nil {
			return resp.err
		}
		if out != nil && len(resp.result) > 0 && string(resp.result) != "null" {
			if err := json.Unmarshal(resp.result, out); err != nil {
				return fmt.Errorf("decode %s response: %w", method, err)
			}
		}
		return nil
	}
}

func (c *rpcClient) Subscribe(sessionID string) (<-chan rpcNotification, func()) {
	ch := make(chan rpcNotification, 256)
	c.subMu.Lock()
	c.subscribers[sessionID] = append(c.subscribers[sessionID], ch)
	c.subMu.Unlock()

	unsub := func() {
		c.subMu.Lock()
		list := c.subscribers[sessionID]
		for i, item := range list {
			if item == ch {
				list = append(list[:i], list[i+1:]...)
				break
			}
		}
		if len(list) == 0 {
			delete(c.subscribers, sessionID)
		} else {
			c.subscribers[sessionID] = list
		}
		c.subMu.Unlock()
	}
	return ch, unsub
}

func (c *rpcClient) readLoop() {
	reader := bufio.NewReaderSize(c.conn, 64*1024)
	for {
		line, err := reader.ReadBytes('\n')
		if len(line) > maxFrameBytes {
			c.closeWithError(fmt.Errorf("dim rpc frame exceeded 16 MiB (%d bytes)", len(line)))
			return
		}
		trimmed := strings.TrimSpace(string(line))
		if trimmed != "" {
			c.dispatchLine([]byte(trimmed))
		}
		if err != nil {
			c.closeWithError(err)
			return
		}
	}
}

func (c *rpcClient) dispatchLine(line []byte) {
	var env rpcEnvelope
	if err := json.Unmarshal(line, &env); err != nil {
		return
	}
	// Response frame when id is present and non-null.
	if len(env.ID) > 0 && string(env.ID) != "null" {
		id, ok := parseNumericID(env.ID)
		if !ok {
			return
		}
		c.pendingMu.Lock()
		ch := c.pending[id]
		if ch != nil {
			delete(c.pending, id)
		}
		c.pendingMu.Unlock()
		if ch != nil {
			if env.Error != nil {
				ch <- rpcResponse{err: env.Error}
			} else {
				ch <- rpcResponse{result: env.Result}
			}
		}
		return
	}
	if env.Method == "" {
		return
	}
	var sessionHeader struct {
		SessionID string `json:"sessionId"`
	}
	if len(env.Params) > 0 {
		_ = json.Unmarshal(env.Params, &sessionHeader)
	}
	notice := rpcNotification{
		Method:    env.Method,
		SessionID: sessionHeader.SessionID,
		Params:    env.Params,
	}
	if notice.SessionID != "" {
		c.subMu.RLock()
		targets := slices.Clone(c.subscribers[notice.SessionID])
		c.subMu.RUnlock()
		for _, ch := range targets {
			select {
			case ch <- notice:
			default:
			}
		}
	}
}

func parseNumericID(raw json.RawMessage) (int64, bool) {
	s := strings.TrimSpace(string(raw))
	s = strings.Trim(s, `"`)
	v, err := strconv.ParseInt(s, 10, 64)
	if err != nil {
		return 0, false
	}
	return v, true
}
