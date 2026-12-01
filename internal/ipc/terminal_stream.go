package ipc

import (
	"bufio"
	"context"
	"errors"
	"io"
	"net"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

// Stream is a handler result for a long-lived sequence of responses to a
// single request. A closed reader cancels the stream even when it is idle.
type Stream func(context.Context, func(any) error) error

func (c Client) Subscribe(ctx context.Context, method string, params any, receive func([]byte) error) error {
	payload, err := json.Marshal(params)
	if err != nil {
		return err
	}
	req := Request{Version: Version, RequestID: domain.ID(), Method: method, Params: payload}
	dialCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	conn, err := dial(dialCtx, c.DataDir)
	cancel()
	if err != nil {
		return err
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	if err := writeFrame(conn, req); err != nil {
		return err
	}
	br := bufio.NewReaderSize(conn, 64<<10)
	var scratch []byte
	for {
		var res Response
		if err := readFrameBuf(br, &scratch, &res); err != nil {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			return err
		}
		if res.Version != Version || res.RequestID != req.RequestID {
			return errors.New("incompatible terminal stream response")
		}
		if res.Error != nil {
			return res.Error
		}
		if err := receive(res.Result); err != nil {
			return err
		}
	}
}

func serveStream(ctx context.Context, conn net.Conn, req Request, stream Stream) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	_ = conn.SetDeadline(time.Time{})
	go func() {
		var b [1]byte
		_, _ = conn.Read(b[:])
		cancel()
	}()
	err := stream(ctx, func(value any) error {
		data, err := json.Marshal(value)
		if err != nil {
			return err
		}
		_ = conn.SetWriteDeadline(time.Now().Add(10 * time.Second))
		return writeFrame(conn, Response{Version: Version, RequestID: req.RequestID, Result: data})
	})
	if err != nil && ctx.Err() == nil && !errors.Is(err, io.EOF) && !errors.Is(err, context.Canceled) {
		_ = conn.SetWriteDeadline(time.Now().Add(time.Second))
		_ = writeFrame(conn, Response{Version: Version, RequestID: req.RequestID, Error: requestError(err)})
	}
}
