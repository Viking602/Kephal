package ui

import (
	"context"
	"encoding/json"
	"slices"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
	"kephal/internal/ipc"
)

func TestSessionTerminalCloseButtons(t *testing.T) {
	for _, label := range []string{"Close tab", "Close terminal and workspace", "Close terminal"} {
		t.Run(label, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Language = "en"
			s.prefs.BottomTab = 1
			s.prefs.ShowChecks = label == "Close terminal"
			s.prefs.ShowWorkspace = !s.prefs.ShowChecks
			s.page = wsPageTerminal
			s.wsOpenTabs = []int{wsPageTerminal}
			thread, ok := s.current()
			if !ok {
				t.Fatal("missing test thread")
			}
			viewCtx, cancelView := context.WithCancel(context.Background())
			defer cancelView()
			pv := s.panel(thread.ID)
			pv.terminal = &nativeTerminalView{ctx: viewCtx, cancel: cancelView}
			tt := ui.NewTester(func(c *ui.Context) {
				p := resolvePalette("spring-missive", false, c.Preferences())
				if s.prefs.ShowWorkspace {
					s.workspace(c, p, thread, false)
				} else if s.prefs.ShowChecks {
					s.bottom(c, p, thread, false)
				}
			}, 680, 420)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			if s.prefs.ShowWorkspace {
				s.toggleWorkspacePanel()
				s.toggleWorkspacePanel()
				if pv.terminal == nil || viewCtx.Err() != nil {
					t.Fatal("toggling workspace visibility closed the terminal")
				}
			}
			if err := tt.Click(label); err != nil {
				t.Fatal(err)
			}
			if pv.terminal != nil || viewCtx.Err() == nil {
				t.Fatal("the close button left the terminal attached")
			}
			if label != "Close terminal" && slices.Contains(s.wsOpenTabs, wsPageTerminal) {
				t.Fatal("the closed workspace tab is still in the tab strip")
			}
			if label == "Close terminal and workspace" && s.prefs.ShowWorkspace {
				t.Fatal("the workspace should close with its terminal")
			}
		})
	}
}

func TestSessionTerminalCloseDuringAttachThenReopen(t *testing.T) {
	dir := t.TempDir()
	listener, err := ipc.Listen(dir)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	type request struct {
		method string
		params app.TerminalParams
	}
	calls := make(chan request, 4)
	go func() {
		_ = ipc.Serve(ctx, listener, func(callCtx context.Context, req ipc.Request) (any, error) {
			var params app.TerminalParams
			if err := json.Unmarshal(req.Params, &params); err != nil {
				return nil, err
			}
			select {
			case calls <- request{req.Method, params}:
			case <-callCtx.Done():
				return nil, callCtx.Err()
			}
			if req.Method == "terminal.attach" {
				return app.TerminalAttachment{Protocol: app.NativeTerminalProtocol}, nil
			}
			return true, nil
		})
	}()
	nextRequest := func() request {
		t.Helper()
		select {
		case call := <-calls:
			return call
		case <-ctx.Done():
			t.Fatal("the terminal RPC did not arrive")
			return request{}
		}
	}

	s := demoDesktop()
	s.ctx, s.client = ctx, ipc.Client{DataDir: dir}
	id := s.selected
	pv := s.panel(id)
	pv.terminalBusy, pv.terminalAttachment = true, "opening-shell"
	s.closeTerminal(id)
	s.openTerminal(id)
	if !pv.terminalBusy || !pv.terminalClosing || !pv.terminalOpenAfterClose {
		t.Fatal("the reopen must wait for the outstanding attachment and stop")
	}

	viewCtx, cancelView := context.WithCancel(ctx)
	defer cancelView()
	s.finishOpenTerminal(id, pv, &nativeTerminalView{ctx: viewCtx, cancel: cancelView}, nil)
	if pv.terminal != nil || viewCtx.Err() == nil {
		t.Fatal("an attachment returned after closing and was kept alive")
	}
	stop := nextRequest()
	if stop.method != "terminal.stop" || stop.params.Attachment != "opening-shell" || stop.params.ThreadID != id {
		t.Fatalf("unexpected close request: %+v", stop)
	}
	s.finishCloseTerminal(id, pv, nil)
	open := nextRequest()
	if open.method != "terminal.attach" || open.params.ThreadID != id || open.params.Attachment == "" ||
		open.params.Attachment == stop.params.Attachment || open.params.Reopen {
		t.Fatalf("expected a fresh shell attachment after the stop: %+v", open)
	}
}
