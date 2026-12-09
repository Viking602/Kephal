//go:build darwin || linux

package terminal

import (
	"context"
	"strings"
	"testing"
	"time"
)

func TestSessionPTYAndSplit(t *testing.T) {
	root := Options{Command: []string{"/bin/sh", "-c", "test -t 0 && printf 'root-ready\\n' && IFS= read -r line && printf 'root:%s\\n' \"$line\"; exit 7"}}
	child := Options{Command: []string{"/bin/sh", "-c", "printf 'split-ready\\n'; IFS= read -r line; stty size; printf 'split:%s\\n' \"$line\""}}
	session, err := Start(root, child)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		_ = session.Close()
		session.Wait()
	}()
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer cancel()
	var seq int64
	waitFor := func(check func(PaneFrame) bool) {
		t.Helper()
		for {
			msg, err := session.NextFrame(ctx, seq)
			if err != nil {
				t.Fatalf("waiting for terminal at sequence %d: %v", seq, err)
			}
			seq = msg.Sequence
			snap := session.Snapshot(0)
			for _, p := range snap.Panes {
				if check(p) {
					return
				}
			}
		}
	}
	readText := func(p PaneFrame) string {
		var s strings.Builder
		for _, line := range p.Rows {
			for _, r := range line.Runs {
				s.WriteString(r.Text)
			}
			s.WriteByte('\n')
		}
		return s.String()
	}
	waitFor(func(p PaneFrame) bool { return p.ID == 1 && strings.Contains(readText(p), "root-ready") })
	if err := session.Split(1, true); err != nil {
		t.Fatal(err)
	}
	waitFor(func(p PaneFrame) bool { return p.ID == 2 && strings.Contains(readText(p), "split-ready") })
	if err := session.Resize(2, Size{Cols: 100, Rows: 31}); err != nil {
		t.Fatal(err)
	}
	if err := session.Send(2, Input{}, []byte("中文\n")); err != nil {
		t.Fatal(err)
	}
	waitFor(func(p PaneFrame) bool {
		text := readText(p)
		return p.ID == 2 && p.Ended && strings.Contains(text, "31 100") && strings.Contains(text, "split:中文")
	})
	if err := session.Send(1, Input{}, []byte("ok\n")); err != nil {
		t.Fatal(err)
	}
	waitFor(func(p PaneFrame) bool {
		return p.ID == 1 && p.Ended && p.ExitCode == 7 && strings.Contains(readText(p), "root:ok")
	})
	if snap := session.Snapshot(0); snap.Layout.A.Pane != 1 || snap.Layout.B.Pane != 2 || snap.Active != 2 {
		t.Fatal("split layout did not survive a fresh attach")
	}
	before := session.Snapshot(0)
	if err := session.Resize(1, Size{Cols: 4, Rows: 3}); err != nil {
		t.Fatal(err)
	}
	delta := session.Snapshot(before.Sequence)
	fresh := session.Snapshot(0).Panes[0]
	if len(delta.Panes) != 1 || delta.Panes[0].ID != 1 || !fresh.Ended || fresh.ExitCode != 7 ||
		len(delta.Panes[0].History) != len(fresh.History) || len(fresh.History) == 0 {
		t.Fatalf("ended pane resize delta = %+v", delta)
	}
	var output strings.Builder
	for _, row := range append(fresh.History, fresh.Rows...) {
		for _, run := range row.Runs {
			output.WriteString(run.Text)
		}
		if !row.Wrapped {
			output.WriteByte('\n')
		}
	}
	if got := output.String(); !strings.Contains(got, "root-ready\n") || !strings.Contains(got, "root:ok\n") {
		t.Fatalf("reflowed shell transcript = %q", got)
	}
}
