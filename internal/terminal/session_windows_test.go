package terminal

import (
	"context"
	"strings"
	"testing"
	"time"
)

func TestConPTYStartsAndReturnsExitStatus(t *testing.T) {
	opts := Options{Command: []string{"cmd.exe", "/d", "/q", "/c", "echo conpty-ready & pause > nul & exit /b 7"}}
	session, err := Start(opts, opts)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		_ = session.Close()
		session.Wait()
	}()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	var seq int64
	var ready bool
	for {
		frame, err := session.NextFrame(ctx, seq)
		if err != nil {
			t.Fatal(err)
		}
		seq = frame.Sequence
		for _, pane := range frame.Panes {
			if pane.Ended {
				if !ready || pane.ExitCode != 7 {
					t.Fatalf("exit code %d, rendered ready message %v", pane.ExitCode, ready)
				}
				return
			}
			for _, row := range pane.Rows {
				for _, run := range row.Runs {
					if !ready && strings.Contains(run.Text, "conpty-ready") {
						ready = true
						if err := session.Resize(1, Size{Cols: 92, Rows: 31}); err != nil {
							t.Fatal(err)
						}
						if err := session.Send(1, Input{Kind: "key", Key: "Enter"}, nil); err != nil {
							t.Fatal(err)
						}
					}
				}
			}
		}
	}
}
