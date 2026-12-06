package ipc

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

const (
	Version  = 1
	maxFrame = 256 << 20
)

type Request struct {
	Version   int             `json:"version"`
	RequestID string          `json:"request_id"`
	CommandID string          `json:"command_id,omitempty"`
	Method    string          `json:"method"`
	Params    json.RawMessage `json:"params,omitempty"`
	TimeoutMs int             `json:"timeout_ms,omitempty"`
}

type Response struct {
	Version   int             `json:"version"`
	RequestID string          `json:"request_id"`
	Result    json.RawMessage `json:"result,omitempty"`
	Error     *Error          `json:"error,omitempty"`
}

type Error struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (e *Error) Error() string { return e.Message }

func readFrameBuf(r io.Reader, scratch *[]byte, v any) error {
	var size [4]byte
	if _, err := io.ReadFull(r, size[:]); err != nil {
		return err
	}
	n := binary.BigEndian.Uint32(size[:])
	if n == 0 || n > maxFrame {
		return fmt.Errorf("IPC frame size %d is outside bounds", n)
	}
	var b []byte
	if scratch != nil && cap(*scratch) >= int(n) {
		b = (*scratch)[:n]
	} else {
		b = make([]byte, n)
		if scratch != nil {
			*scratch = b
		}
	}
	if _, err := io.ReadFull(r, b); err != nil {
		return err
	}
	return json.Unmarshal(b, v)
}

func readFrame(r io.Reader, v any) error {
	return readFrameBuf(r, nil, v)
}

func writeFrame(w io.Writer, v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	if len(b) == 0 || len(b) > maxFrame {
		return errors.New("IPC response exceeds frame limit")
	}
	var size [4]byte
	binary.BigEndian.PutUint32(size[:], uint32(len(b)))
	bufs := net.Buffers{size[:], b}
	_, err = bufs.WriteTo(w)
	return err
}

type Client struct{ DataDir string }

func (c Client) Call(ctx context.Context, method, commandID string, params, result any) error {
	if _, hasDeadline := ctx.Deadline(); !hasDeadline {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, 45*time.Second)
		defer cancel()
	}
	deadline, _ := ctx.Deadline()
	timeoutMs := int(time.Until(deadline).Milliseconds())
	if timeoutMs < 1000 {
		timeoutMs = 1000
	}
	b, err := json.Marshal(params)
	if err != nil {
		return err
	}
	request := Request{
		Version:   Version,
		RequestID: domain.ID(),
		CommandID: commandID,
		Method:    method,
		Params:    b,
		TimeoutMs: timeoutMs,
	}
	conn, err := dial(ctx, c.DataDir)
	if err != nil {
		return err
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	_ = conn.SetDeadline(deadline)
	if err := writeFrame(conn, request); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return err
	}
	var response Response
	if err := readFrame(conn, &response); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return err
	}
	if response.Version != Version || response.RequestID != request.RequestID {
		return errors.New("incompatible IPC response or wrong request ID")
	}
	if response.Error != nil {
		return response.Error
	}
	if result != nil {
		return json.Unmarshal(response.Result, result)
	}
	return nil
}

type Handler func(context.Context, Request) (any, error)

func isLongPollMethod(method string) bool {
	switch method {
	case "events", "tool.ask_user", "tool.ask_user_wait", "tool.subagent_wait", "tool.session_messages":
		return true
	default:
		return false
	}
}

func Serve(ctx context.Context, ln net.Listener, handler Handler) error {
	ctx, cancel := context.WithCancel(ctx)
	defer ln.Close()
	stop := context.AfterFunc(ctx, func() { _ = ln.Close() })
	defer stop()
	var workers sync.WaitGroup
	defer func() {
		cancel()
		workers.Wait()
	}()
	acceptCap := make(chan struct{}, 512)
	slots := make(chan struct{}, 128)
	waitSlots := make(chan struct{}, 128)
	streams := make(chan struct{}, 64)
	for {
		conn, err := ln.Accept()
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			return err
		}
		select {
		case acceptCap <- struct{}{}:
			workers.Go(func() {
				defer func() { <-acceptCap }()
				serveOne(ctx, conn, handler, slots, waitSlots, streams)
			})
		default:
			_ = conn.Close()
		}
	}
}

func serveOne(ctx context.Context, conn net.Conn, handler Handler, slots, waitSlots, streams chan struct{}) {
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	_ = conn.SetReadDeadline(time.Now().Add(15 * time.Second))
	var req Request
	if err := readFrame(conn, &req); err != nil {
		return
	}

	res := Response{Version: Version, RequestID: req.RequestID}
	if req.Version != Version {
		_ = conn.SetWriteDeadline(time.Now().Add(time.Second))
		res.Error = &Error{Code: "version", Message: fmt.Sprintf("IPC v%d is required", Version)}
		_ = writeFrame(conn, res)
		return
	}

	// Each connection carries a single request. Closing it cancels both ordinary
	// RPCs and streams, including while a request is queued for admission.
	connCtx, cancelConn := context.WithCancel(ctx)
	defer cancelConn()
	_ = conn.SetReadDeadline(time.Time{})
	go func() {
		var b [1]byte
		_, _ = conn.Read(b[:])
		cancelConn()
	}()

	admission := slots
	if isLongPollMethod(req.Method) {
		admission = waitSlots
	}
	timer := time.NewTimer(3 * time.Second)
	defer timer.Stop()
	select {
	case admission <- struct{}{}:
	case <-connCtx.Done():
		return
	case <-timer.C:
		_ = conn.SetWriteDeadline(time.Now().Add(time.Second))
		res.Error = &Error{Code: "busy", Message: "IPC server is busy; retry shortly"}
		_ = writeFrame(conn, res)
		return
	}
	timer.Stop()
	release := sync.OnceFunc(func() { <-admission })
	defer release()

	reqTimeout := 42 * time.Second
	if req.TimeoutMs > 0 {
		reqTimeout = time.Duration(max(1000, min(req.TimeoutMs, int((35*time.Minute)/time.Millisecond)))) * time.Millisecond
	}
	reqCtx, reqCancel := context.WithTimeout(connCtx, reqTimeout)
	defer reqCancel()
	_ = conn.SetWriteDeadline(time.Now().Add(reqTimeout + 3*time.Second))

	result, err := invokeHandler(reqCtx, handler, req)
	if stream, ok := result.(Stream); ok && err == nil {
		select {
		case streams <- struct{}{}:
			release()
			defer func() { <-streams }()
			serveStream(connCtx, conn, req, stream)
			return
		default:
			err = fmt.Errorf("%w: too many open terminal streams", domain.ErrConflict)
		}
	}
	if err == nil {
		res.Result, err = json.Marshal(result)
	}
	if err != nil {
		res.Error = requestError(err)
	}
	_ = writeFrame(conn, res)
}

func invokeHandler(ctx context.Context, handler Handler, req Request) (result any, err error) {
	defer func() {
		if recover() != nil {
			slog.Error("IPC handler panicked", "method", req.Method)
			err = errors.New("internal IPC handler error")
		}
	}()
	return handler(ctx, req)
}

func requestError(err error) *Error {
	code := "operation_failed"
	switch {
	case errors.Is(err, domain.ErrNotFound):
		code = "not_found"
	case errors.Is(err, domain.ErrConflict):
		code = "conflict"
	case errors.Is(err, domain.ErrInvalid):
		code = "invalid"
	}
	return &Error{Code: code, Message: err.Error()}
}
