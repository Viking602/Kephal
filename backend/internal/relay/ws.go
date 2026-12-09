package relay

import (
	"bufio"
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gobwas/ws"
	"github.com/gobwas/ws/wsutil"
)

type wsMessage struct {
	data     []byte
	isBinary bool
}

// wsConn wraps a gobwas/ws client connection with serialized writes and clean control-frame handling.
type wsConn struct {
	conn    net.Conn
	br      *bufio.Reader
	writeMu sync.Mutex
	closed  atomic.Bool

	closeOnce sync.Once
	done      chan struct{}

	mu          sync.Mutex
	closeCode   int
	closeReason string
	closeErr    error
}

type wsDialOptions struct {
	Headers   map[string]string
	Protocols []string
	Timeout   time.Duration
}

func dialWS(ctx context.Context, rawURL string, opts wsDialOptions) (*wsConn, error) {
	dialer := ws.Dialer{
		Protocols: opts.Protocols,
	}
	if opts.Timeout > 0 {
		dialer.Timeout = opts.Timeout
	} else {
		dialer.Timeout = 20 * time.Second
	}
	if len(opts.Headers) > 0 {
		hdr := make(http.Header, len(opts.Headers))
		for k, v := range opts.Headers {
			hdr.Set(k, v)
		}
		dialer.Header = ws.HandshakeHeaderHTTP(hdr)
	}
	conn, br, _, err := dialer.Dial(ctx, rawURL)
	if err != nil {
		return nil, err
	}
	if br == nil {
		br = bufio.NewReader(conn)
	}
	return &wsConn{
		conn:      conn,
		br:        br,
		done:      make(chan struct{}),
		closeCode: 1006,
	}, nil
}

func (c *wsConn) SendText(text string) error {
	if c.closed.Load() {
		return errors.New("websocket is closed")
	}
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	if c.closed.Load() {
		return errors.New("websocket is closed")
	}
	_ = c.conn.SetWriteDeadline(time.Now().Add(15 * time.Second))
	err := wsutil.WriteClientMessage(c.conn, ws.OpText, []byte(text))
	_ = c.conn.SetWriteDeadline(time.Time{})
	return err
}

func (c *wsConn) SendBinary(data []byte) error {
	if c.closed.Load() {
		return errors.New("websocket is closed")
	}
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	if c.closed.Load() {
		return errors.New("websocket is closed")
	}
	_ = c.conn.SetWriteDeadline(time.Now().Add(15 * time.Second))
	err := wsutil.WriteClientMessage(c.conn, ws.OpBinary, data)
	_ = c.conn.SetWriteDeadline(time.Time{})
	return err
}

func (c *wsConn) sendControl(op ws.OpCode, payload []byte) error {
	if c.closed.Load() {
		return nil
	}
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	if c.closed.Load() {
		return nil
	}
	_ = c.conn.SetWriteDeadline(time.Now().Add(10 * time.Second))
	err := wsutil.WriteClientMessage(c.conn, op, payload)
	_ = c.conn.SetWriteDeadline(time.Time{})
	return err
}

func (c *wsConn) Close(code int, reason string) error {
	var err error
	c.closeOnce.Do(func() {
		c.closed.Store(true)
		code = SanitizeCloseCode(code)
		// Interrupt any in-flight blocked write so writeMu can never deadlock Close().
		_ = c.conn.SetWriteDeadline(time.Now().Add(500 * time.Millisecond))
		if c.writeMu.TryLock() {
			_ = c.conn.SetWriteDeadline(time.Now().Add(2 * time.Second))
			body := ws.NewCloseFrameBody(ws.StatusCode(code), reason)
			_ = wsutil.WriteClientMessage(c.conn, ws.OpClose, body)
			err = c.conn.Close()
			c.writeMu.Unlock()
		} else {
			err = c.conn.Close()
		}
		close(c.done)
	})
	return err
}

func (c *wsConn) Done() <-chan struct{} {
	return c.done
}

func (c *wsConn) CloseInfo() (code int, reason string, err error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.closeCode, c.closeReason, c.closeErr
}

// ReadMessage reads the next complete text or binary WebSocket message, transparently answering
// Ping control frames and recording Close frame status/reason.
func (c *wsConn) ReadMessage() (wsMessage, error) {
	for {
		hdr, err := ws.ReadHeader(c.br)
		if err != nil {
			c.recordClose(1006, err.Error(), err)
			return wsMessage{}, err
		}
		if hdr.OpCode.IsControl() {
			payload := make([]byte, hdr.Length)
			if hdr.Length > 0 {
				if _, err := io.ReadFull(c.br, payload); err != nil {
					c.recordClose(1006, err.Error(), err)
					return wsMessage{}, err
				}
				if hdr.Masked {
					ws.Cipher(payload, hdr.Mask, 0)
				}
			}
			switch hdr.OpCode {
			case ws.OpPing:
				_ = c.sendControl(ws.OpPong, payload)
			case ws.OpPong:
				// ignore
			case ws.OpClose:
				code := 1000
				reason := ""
				if len(payload) >= 2 {
					sc, r := ws.ParseCloseFrameData(payload)
					code = int(sc)
					reason = r
				}
				c.recordClose(code, reason, io.EOF)
				_ = c.Close(code, reason)
				return wsMessage{}, io.EOF
			}
			continue
		}

		op := hdr.OpCode
		var msgBuf []byte
		for {
			chunk := make([]byte, hdr.Length)
			if hdr.Length > 0 {
				if _, err := io.ReadFull(c.br, chunk); err != nil {
					c.recordClose(1006, err.Error(), err)
					return wsMessage{}, err
				}
				if hdr.Masked {
					ws.Cipher(chunk, hdr.Mask, 0)
				}
				msgBuf = append(msgBuf, chunk...)
			}
			if hdr.Fin {
				break
			}
			for {
				hdr, err = ws.ReadHeader(c.br)
				if err != nil {
					c.recordClose(1006, err.Error(), err)
					return wsMessage{}, err
				}
				if hdr.OpCode.IsControl() {
					ctrl := make([]byte, hdr.Length)
					if hdr.Length > 0 {
						if _, err := io.ReadFull(c.br, ctrl); err != nil {
							c.recordClose(1006, err.Error(), err)
							return wsMessage{}, err
						}
						if hdr.Masked {
							ws.Cipher(ctrl, hdr.Mask, 0)
						}
					}
					if hdr.OpCode == ws.OpPing {
						_ = c.sendControl(ws.OpPong, ctrl)
					} else if hdr.OpCode == ws.OpClose {
						code := 1000
						reason := ""
						if len(ctrl) >= 2 {
							sc, r := ws.ParseCloseFrameData(ctrl)
							code = int(sc)
							reason = r
						}
						c.recordClose(code, reason, io.EOF)
						_ = c.Close(code, reason)
						return wsMessage{}, io.EOF
					}
					continue
				}
				break
			}
		}
		return wsMessage{data: msgBuf, isBinary: op == ws.OpBinary}, nil
	}
}

func (c *wsConn) recordClose(code int, reason string, err error) {
	c.mu.Lock()
	if c.closeErr == nil {
		c.closeCode = code
		c.closeReason = reason
		c.closeErr = err
	}
	c.mu.Unlock()
}
