package ipc

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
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

func readFrame(r io.Reader, v any) error {
	var size [4]byte
	if _, err := io.ReadFull(r, size[:]); err != nil {
		return err
	}
	n := binary.BigEndian.Uint32(size[:])
	if n == 0 || n > maxFrame {
		return fmt.Errorf("IPC frame size %d is outside bounds", n)
	}
	b := make([]byte, n)
	if _, err := io.ReadFull(r, b); err != nil {
		return err
	}
	return json.Unmarshal(b, v)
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
	if _, err := w.Write(size[:]); err != nil {
		return err
	}
	_, err = w.Write(b)
	return err
}

type Client struct{ DataDir string }

func (c Client) Call(ctx context.Context, method, commandID string, params, result any) error {
	ctx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()
	b, err := json.Marshal(params)
	if err != nil {
		return err
	}
	request := Request{Version: Version, RequestID: domain.ID(), CommandID: commandID, Method: method, Params: b}
	conn, err := dial(ctx, c.DataDir)
	if err != nil {
		return err
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	deadline, _ := ctx.Deadline()
	_ = conn.SetDeadline(deadline)
	if err := writeFrame(conn, request); err != nil {
		return err
	}
	var response Response
	if err := readFrame(conn, &response); err != nil {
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

func Serve(ctx context.Context, ln net.Listener, handler Handler) error {
	defer ln.Close()
	stop := context.AfterFunc(ctx, func() { _ = ln.Close() })
	defer stop()
	var workers sync.WaitGroup
	defer workers.Wait()
	slots := make(chan struct{}, 32)
	for {
		conn, err := ln.Accept()
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			return err
		}
		select {
		case slots <- struct{}{}:
			workers.Go(func() {
				defer func() { <-slots }()
				serveOne(ctx, conn, handler)
			})
		default:
			_ = conn.Close()
		}
	}
}

func serveOne(ctx context.Context, conn net.Conn, handler Handler) {
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	_ = conn.SetDeadline(time.Now().Add(42 * time.Second))
	var req Request
	if err := readFrame(conn, &req); err != nil {
		return
	}
	res := Response{Version: Version, RequestID: req.RequestID}
	if req.Version != Version {
		res.Error = &Error{Code: "version", Message: fmt.Sprintf("IPC v%d is required", Version)}
	} else {
		result, err := handler(ctx, req)
		if err == nil {
			res.Result, err = json.Marshal(result)
		}
		if err != nil {
			res.Error = requestError(err)
		}
	}
	_ = writeFrame(conn, res)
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
