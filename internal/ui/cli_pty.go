package ui

import (
	"context"
	"io"
	"strings"
	"time"

	"vortex/internal/app"
	"vortex/internal/domain"
	"vortex/internal/ipc"
	"github.com/egoist/mygo/plugins/terminal"
	"github.com/egoist/mygo/ui"
)

type cliPTYClientView struct {
	term       *terminal.Terminal
	attachment string
	busy       bool
	issue      string
	themeKey   string
	fontKey    string
}

type cliPTYConn struct {
	client ipc.Client
	ctx    context.Context
	cancel context.CancelFunc
	params app.CLITerminalPTYParams
	ready  chan struct{}
	term   *terminal.Terminal
	after  int64
	data   []byte
	ended  bool
	report func(error)
}

func (c *cliPTYConn) Read(b []byte) (int, error) {
	select {
	case <-c.ready:
	case <-c.ctx.Done():
		return 0, io.EOF
	}
	for len(c.data) == 0 {
		if c.ended {
			return 0, io.EOF
		}
		p := c.params
		p.After = c.after
		var f app.TerminalFrame
		if err := c.client.Call(c.ctx, "tern.pty.frame", "", p, &f); err != nil {
			if c.ctx.Err() == nil {
				c.report(err)
			}
			return 0, io.EOF
		}
		if f.Cols > 0 && f.Rows > 0 {
			cols, rows := c.term.Size()
			if cols != f.Cols || rows != f.Rows {
				c.term.Resize(f.Cols, f.Rows)
			}
		}
		c.after, c.data, c.ended = f.Sequence, f.Data, f.Ended
		if len(c.data) == 0 && !c.ended {
			select {
			case <-c.ctx.Done():
				return 0, io.EOF
			case <-time.After(75 * time.Millisecond):
			}
		}
	}
	n := copy(b, c.data)
	c.data = c.data[n:]
	return n, nil
}

func (c *cliPTYConn) Write(b []byte) (int, error) {
	p := c.params
	p.Input = b
	if err := c.client.Call(c.ctx, "tern.pty.input", "", p, nil); err != nil {
		return 0, err
	}
	return len(b), nil
}

func (c *cliPTYConn) Resize(cols, rows int) error {
	p := c.params
	p.Cols, p.Rows = max(cols, 10), max(rows, 3)
	return c.client.Call(c.ctx, "tern.pty.resize", "", p, nil)
}

func (c *cliPTYConn) Close() error {
	c.cancel()
	return nil
}

func (s *desktop) cliPTYView(blockID string) *cliPTYClientView {
	if s.workbench.cliPTYs == nil {
		s.workbench.cliPTYs = make(map[string]*cliPTYClientView)
	}
	v := s.workbench.cliPTYs[blockID]
	if v == nil {
		v = &cliPTYClientView{}
		s.workbench.cliPTYs[blockID] = v
	}
	return v
}

func (s *desktop) ensureCLIBuiltinPTYAttached(blockID string) {
	if !strings.HasPrefix(blockID, "vpty-") || s.ctx == nil {
		return
	}
	pv := s.cliPTYView(blockID)
	if pv.busy || pv.term != nil {
		return
	}
	pv.busy = true
	pv.issue = ""
	preset := s.prefs.Theme
	codeFont := s.codeFontFamily()
	go func() {
		params := app.CLITerminalPTYParams{BlockID: blockID, Attachment: domain.ID()}
		err := s.client.Call(s.ctx, "tern.pty.attach", "", params, nil)
		var term *terminal.Terminal
		if err == nil {
			ctx, cancel := context.WithCancel(s.ctx)
			conn := &cliPTYConn{
				client: s.client,
				ctx:    ctx,
				cancel: cancel,
				params: params,
				ready:  make(chan struct{}),
				report: func(err error) { s.post(func() { s.pushErrorToast(err.Error()) }) },
			}
			lt, dt := terminalThemes(preset, ui.Preferences{})
			term, err = terminal.New(terminal.Options{
				Conn:             conn,
				ResizeByConn:     true,
				Scrollback:       1 << 20,
				NoClipboardWrite: true,
				ImageLimit:       1,
				Font:             terminal.Font{Family: codeFont},
				Theme:            lt,
				DarkTheme:        dt,
			})
			if err != nil {
				cancel()
			} else {
				conn.term = term
				close(conn.ready)
			}
		}
		s.post(func() {
			pv.busy = false
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			pv.term = term
			pv.attachment = params.Attachment
			pv.themeKey = preset
			pv.fontKey = codeFont
		})
	}()
}

func (s *desktop) releaseCLIBuiltinPTY(blockID string) {
	if s.workbench.cliPTYs == nil {
		return
	}
	if pv, ok := s.workbench.cliPTYs[blockID]; ok {
		if pv.term != nil {
			_ = pv.term.Close()
		}
		delete(s.workbench.cliPTYs, blockID)
	}
}

func (s *desktop) closeAllCLIBuiltinPTYs() {
	for id, pv := range s.workbench.cliPTYs {
		if pv != nil && pv.term != nil {
			_ = pv.term.Close()
		}
		delete(s.workbench.cliPTYs, id)
	}
}
