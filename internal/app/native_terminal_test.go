//go:build darwin || linux

package app

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/store"
	"kephal/internal/terminal"
)

func TestNativeTerminalReopenAfterShellExit(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	db, err := store.Open(ctx, t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	projectPath := t.TempDir()
	_, err = db.Command(ctx, "project", "import", func(c *store.Command) (any, error) {
		return c.Import(domain.Project{ID: "project", Path: projectPath}, projectPath)
	})
	if err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"a", "b", "c", "d", "e"} {
		dir := t.TempDir()
		_, err := db.Command(ctx, id, "create", func(c *store.Command) (any, error) {
			return c.CreateThread(domain.Thread{ID: id, ProjectID: "project", Worktree: dir})
		})
		if err != nil {
			t.Fatal(err)
		}
	}
	a := &App{db: db}
	a.settings.CLITerminal = domain.CLITerminalConfig{Shell: domain.CLIShellCustom, CustomShellPath: "/bin/sh"}
	a.terminals.sessions = make(map[string]*terminalSession)
	defer a.closeTerminals()
	call := func(id, action string, reopen bool, control TerminalControl) error {
		t.Helper()
		p, err := json.Marshal(TerminalParams{ThreadID: id, Attachment: "client", Reopen: reopen, TerminalControl: control})
		if err != nil {
			t.Fatal(err)
		}
		_, err = a.terminal(ctx, ipc.Request{Method: "terminal." + action, Params: p})
		return err
	}
	attach := func(id string, reopen bool) *terminalSession {
		t.Helper()
		if err := call(id, "attach", reopen, TerminalControl{Protocol: NativeTerminalProtocol}); err != nil {
			t.Fatal(err)
		}
		return a.terminals.sessions[id]
	}
	exitPane := func(id string, pane int) {
		t.Helper()
		if err := call(id, "input", false, TerminalControl{Pane: pane, Input: []byte("exit 7\r")}); err != nil {
			t.Fatal(err)
		}
		term := a.terminals.sessions[id].term
		var after int64
		for {
			f, err := term.NextFrame(ctx, after)
			if err != nil {
				t.Fatal(err)
			}
			for _, p := range f.Panes {
				if p.ID == pane && p.Ended && p.ExitCode == 7 {
					return
				}
			}
			after = f.Sequence
		}
	}
	original := attach("a", false)
	if err := call("a", "split", false, TerminalControl{Pane: 1}); err != nil {
		t.Fatal(err)
	}
	exitPane("a", 1)
	if attach("a", true) != original {
		t.Fatal("reopening a partially exited terminal killed a live split")
	}
	exitPane("a", 2)
	if attach("a", false) != original {
		t.Fatal("reattaching discarded the finished terminal transcript")
	}
	if attach("a", true) == original {
		t.Fatal("explicit reopen did not start a new shell")
	}
	for _, id := range []string{"b", "c", "d"} {
		attach(id, false)
	}
	if err := call("e", "attach", false, TerminalControl{Protocol: NativeTerminalProtocol}); !errors.Is(err, domain.ErrConflict) {
		t.Fatalf("four live sessions should fill the limit: %v", err)
	}
	exitPane("c", 1)
	if err := call("missing-thread", "attach", false, TerminalControl{Protocol: NativeTerminalProtocol}); err == nil || a.terminals.sessions["c"] == nil {
		t.Fatal("failed attachment discarded an exited terminal transcript")
	}
	attach("e", false)
	if a.terminals.sessions["c"] != nil || len(a.terminals.sessions) != 4 {
		t.Fatal("exited shell did not free a slot for a new terminal")
	}
}

func TestNativeTerminalStreamThroughBothEntrypoints(t *testing.T) {
	for _, tc := range []struct{ name, prefix string }{
		{"conversation", "terminal."},
		{"workbench", "tern.pty."},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
			defer cancel()
			term, err := terminal.Start(
				terminal.Options{Command: []string{"/bin/sh", "-c", "printf 'ready\\n'; IFS= read -r line; printf 'got:%s\\n' \"$line\"; exit 7"}},
				terminal.Options{Command: []string{"/bin/sh", "-c", "printf 'second\\n'; IFS= read -r line"}},
			)
			if err != nil {
				t.Fatal(err)
			}
			a := &App{cliTerms: newCLITerminals()}
			a.terminals.sessions = map[string]*terminalSession{"thread": {term: term}}
			a.cliTerms.builtin["vpty-test"] = &cliPTYTab{terminalSession: terminalSession{term: term}}
			defer func() { a.closeTerminals(); a.cliTerms.closeAll() }()
			dir := t.TempDir()
			listener, err := ipc.Listen(dir)
			if err != nil {
				t.Fatal(err)
			}
			done := make(chan struct{})
			go func() {
				defer close(done)
				_ = ipc.Serve(ctx, listener, a.Handle)
			}()
			defer func() { cancel(); <-done }()

			client := ipc.Client{DataDir: dir}
			params := func(owner string, control TerminalControl) any {
				if tc.prefix == "terminal." {
					return TerminalParams{ThreadID: "thread", Attachment: owner, TerminalControl: control}
				}
				return CLITerminalPTYParams{BlockID: "vpty-test", Attachment: owner, TerminalControl: control}
			}
			call := func(owner, method string, control TerminalControl, dst any) {
				t.Helper()
				if err := client.Call(ctx, tc.prefix+method, "", params(owner, control), dst); err != nil {
					t.Fatalf("%s: %v", method, err)
				}
			}
			var attachment TerminalAttachment
			call("first", "attach", TerminalControl{Protocol: NativeTerminalProtocol}, &attachment)
			if attachment.Protocol != NativeTerminalProtocol {
				t.Fatal("missing attachment handshake")
			}
			sub, unsub := context.WithCancel(ctx)
			defer unsub()
			frames := make(chan terminal.Frame, 16)
			ended := make(chan error, 1)
			go func() {
				var reader terminal.StreamReader
				ended <- client.Subscribe(sub, tc.prefix+"stream", params("first", TerminalControl{}), func(data []byte) error {
					f, err := reader.Read(data)
					if err != nil || f == nil {
						return err
					}
					select {
					case frames <- *f:
						return nil
					case <-sub.Done():
						return sub.Err()
					}
				})
			}()
			var after int64
			wait := func(match func(terminal.Frame) bool) {
				t.Helper()
				for {
					select {
					case f := <-frames:
						if f.BaseSequence != after || f.Sequence <= after {
							t.Fatalf("out-of-order frame %+v after %d", f, after)
						}
						after = f.Sequence
						if match(f) {
							return
						}
					case err := <-ended:
						t.Fatalf("terminal stream ended early: %v", err)
					case <-ctx.Done():
						t.Fatal(ctx.Err())
					}
				}
			}
			wait(func(f terminal.Frame) bool {
				for _, p := range f.Panes {
					for _, row := range p.Rows {
						for _, run := range row.Runs {
							if strings.Contains(run.Text, "ready") {
								return true
							}
						}
					}
				}
				return false
			})
			call("first", "split", TerminalControl{Pane: 1, Vertical: true}, nil)
			wait(func(f terminal.Frame) bool { return f.Layout != nil && f.Layout.Split != 0 && f.Active == 2 })
			call("first", "input", TerminalControl{Pane: 1, Event: terminal.Input{Kind: "text", Text: "test\n"}}, nil)
			wait(func(f terminal.Frame) bool {
				for _, p := range f.Panes {
					if p.ID == 1 && p.Ended && p.ExitCode == 7 {
						return true
					}
				}
				return false
			})
			unsub()
			call("second", "attach", TerminalControl{Protocol: NativeTerminalProtocol}, &attachment)
			var snap terminal.Frame
			call("second", "frame", TerminalControl{}, &snap)
			if snap.Layout == nil || !snap.Layout.Vertical || len(snap.Panes) != 2 || !snap.Panes[0].Ended {
				t.Fatalf("fresh attachment lost pane state: %+v", snap)
			}
		})
	}
}
