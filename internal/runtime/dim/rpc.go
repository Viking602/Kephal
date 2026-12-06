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
	"time"

	"github.com/MoeForge/moego/json"
)

type rpcNotification struct {
	Method string
	Params json.RawMessage
}

const (
	maxPendingNotifications = 1024
	maxPendingNoticeBytes   = 32 * 1024 * 1024
)

var errNotificationOverflow = errors.New("dim session notification queue exceeded its limit")

// A turn may issue RPCs while consuming notifications. Queue notices without
// blocking the reader so replies can still be delivered on the same connection.
type rpcSubscription struct {
	ready chan struct{}
	mu    sync.Mutex
	queue []rpcNotification
	bytes int
	err   error
}

func (s *rpcSubscription) push(notice rpcNotification) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.err != nil {
		return
	}
	size := len(notice.Method) + len(notice.Params)
	if len(s.queue) >= maxPendingNotifications || s.bytes+size > maxPendingNoticeBytes {
		s.err = errNotificationOverflow
	} else {
		s.queue = append(s.queue, notice)
		s.bytes += size
	}
	s.signal()
}

func (s *rpcSubscription) next() (rpcNotification, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.queue) == 0 {
		return rpcNotification{}, s.err
	}
	notice := s.queue[0]
	s.queue[0] = rpcNotification{}
	if len(s.queue) == 1 {
		s.queue = s.queue[:0]
	} else {
		s.queue = s.queue[1:]
	}
	s.bytes -= len(notice.Method) + len(notice.Params)
	if len(s.queue) > 0 || s.err != nil {
		s.signal()
	}
	return notice, nil
}

func (s *rpcSubscription) drain() ([]rpcNotification, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	notices := s.queue
	s.queue = nil
	s.bytes = 0
	return notices, s.err
}

func (s *rpcSubscription) signal() {
	select {
	case s.ready <- struct{}{}:
	default:
	}
}

// rpcClient multiplexes JSON-RPC 2.0 requests and session-scoped server
// notifications over a single NDJSON Unix socket or Windows Named Pipe.
type rpcClient struct {
	conn net.Conn

	writeGate chan struct{}
	nextID    atomic.Int64

	pendingMu sync.Mutex
	pending   map[int64]chan rpcResponse

	subMu       sync.RWMutex
	subscribers map[string][]*rpcSubscription

	hello     helloResult
	closeCh   chan struct{}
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
		writeGate:   make(chan struct{}, 1),
		pending:     make(map[int64]chan rpcResponse),
		subscribers: make(map[string][]*rpcSubscription),
		closeCh:     make(chan struct{}),
	}
	go c.readLoop()
	return c
}

// negotiateHello performs the Dim `hello` handshake with protocol v4 -> v3
// step-down, opening a fresh connection per attempt as required by Dim's server.
func negotiateHello(ctx context.Context, endpoint string) (*rpcClient, error) {
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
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
			ClientName:      "kephal",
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

		close(c.closeCh)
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

	})
}

func (c *rpcClient) Call(ctx context.Context, method string, params any, out any) error {
	if _, bounded := ctx.Deadline(); !bounded {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, time.Minute)
		defer cancel()
	}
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
	defer func() {
		c.pendingMu.Lock()
		delete(c.pending, id)
		c.pendingMu.Unlock()
	}()

	if err := c.writeRequest(ctx, payload); err != nil {
		return err
	}

	select {
	case <-ctx.Done():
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

func (c *rpcClient) writeRequest(ctx context.Context, payload []byte) error {
	select {
	case c.writeGate <- struct{}{}:
		defer func() { <-c.writeGate }()
	case <-ctx.Done():
		return ctx.Err()
	case <-c.closeCh:
		return io.ErrClosedPipe
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	deadline := time.Now().Add(15 * time.Second)
	if dl, ok := ctx.Deadline(); ok && dl.Before(deadline) {
		deadline = dl
	}
	if err := c.conn.SetWriteDeadline(deadline); err != nil {
		c.closeWithError(err)
		return err
	}
	interrupted := make(chan struct{})
	stop := context.AfterFunc(ctx, func() {
		_ = c.conn.SetWriteDeadline(time.Now())
		close(interrupted)
	})
	n, err := c.conn.Write(payload)
	if !stop() {
		<-interrupted
	}
	if err == nil && n != len(payload) {
		err = io.ErrShortWrite
	}
	if err != nil {
		c.closeWithError(err)
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return err
	}
	_ = c.conn.SetWriteDeadline(time.Time{})
	return nil
}
func (c *rpcClient) Subscribe(sessionID string) (*rpcSubscription, func()) {
	sub := &rpcSubscription{ready: make(chan struct{}, 1)}
	c.subMu.Lock()
	c.subscribers[sessionID] = append(c.subscribers[sessionID], sub)
	c.subMu.Unlock()

	unsub := func() {
		c.subMu.Lock()
		list := c.subscribers[sessionID]
		if i := slices.Index(list, sub); i >= 0 {
			list = slices.Delete(list, i, i+1)
		}
		if len(list) == 0 {
			delete(c.subscribers, sessionID)
		} else {
			c.subscribers[sessionID] = list
		}
		c.subMu.Unlock()
	}
	return sub, unsub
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
	if sessionHeader.SessionID == "" {
		return
	}
	notice := rpcNotification{Method: env.Method, Params: env.Params}
	c.subMu.RLock()
	for _, sub := range c.subscribers[sessionHeader.SessionID] {
		sub.push(notice)
	}
	c.subMu.RUnlock()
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
