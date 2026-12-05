package ui

import (
	"fmt"
	"reflect"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
	"unsafe"

	"github.com/egoist/mygo"
	"kephal/internal/domain"
)

func sessionPerformanceHistory(turns, steps int) ([]domain.Run, []domain.Entry) {
	runs := make([]domain.Run, 0, turns)
	history := make([]domain.Entry, 0, turns*(steps+2))
	start := time.Unix(1700000000, 0)
	output := strings.Repeat("checked source line\n", 64)
	for i := range turns {
		id := fmt.Sprintf("run-%05d", i)
		stamp := start.Add(time.Duration(i) * time.Hour)
		runs = append(runs, domain.Run{ID: id, Kind: "agent", State: domain.Completed, StartedAt: stamp, FinishedAt: stamp.Add(time.Minute)})
		add := func(kind, title, body string) {
			seq := int64(len(history) + 1)
			history = append(history, domain.Entry{ID: fmt.Sprintf("entry-%d", seq), RunID: id, Seq: seq, Kind: kind, Status: "completed", Title: title, Text: body, StartedAt: stamp, EndedAt: stamp.Add(time.Second)})
		}
		add("input", "User", "Check the workspace and summarize the results.")
		for j := range steps {
			if j%5 == 0 {
				add("tool", "File changes", fmt.Sprintf("internal/part_%d.go\n@@ -1 +1 @@\n-old\n+new\n", j))
			} else {
				add("tool", "Shell · go test ./internal/...", fmt.Sprintf("package %d/%d\n%s", i, j, output))
			}
		}
		add("assistant", "Codex", "The workspace checks finished.")
	}
	return runs, history
}

func TestToolOutputPreviewsShareOnlyMatchingText(t *testing.T) {
	text := strings.Clone("first line\n中文末行\n")
	e := domain.Entry{Kind: "tool", Text: text, OutputHead: strings.Clone("first line"), OutputTail: strings.Clone("中文末行")}
	shared := shareToolOutput(e)
	if shared.Text != e.Text || shared.OutputHead != e.OutputHead || shared.OutputTail != e.OutputTail ||
		unsafe.StringData(shared.OutputHead) != unsafe.StringData(text) ||
		unsafe.StringData(shared.OutputTail) != unsafe.StringData(text[len("first line\n"):]) {
		t.Fatal("matching previews should use the original UTF-8 output")
	}
	e.Text = "first line\r\n…"
	e.OutputHead, e.OutputTail = "first line\n", "last part outside the retained text"
	shared = shareToolOutput(e)
	if shared.OutputHead != e.OutputHead || shared.OutputTail != e.OutputTail {
		t.Fatal("normalized or truncated previews must keep their original bytes")
	}
}

func TestPendingQuestionsAcrossStreamAndSteer(t *testing.T) {
	var v sessionView
	ask := func(id string, seq int64) domain.Entry {
		return domain.Entry{ID: id, Seq: seq, Kind: "event", Title: "async_user_input",
			Text: `{"questions":[{"id":"q","question":"Continue?"}]}`}
	}
	stream := domain.Entry{ID: "reply", Seq: 2, Kind: "assistant", Text: "Working"}
	v.merge([]domain.Entry{ask("first", 1), stream, ask("second", 3)}, false)
	got := pendingAsyncUserInputEntries(&v)
	if len(got) != 2 || got[0].ID != "first" || got[1].ID != "second" {
		t.Fatalf("pending questions out of order: %v", got)
	}
	stream.Text += " now"
	v.merge([]domain.Entry{stream}, false)
	if updated := pendingAsyncUserInputEntries(&v); len(updated) != 2 || &updated[0] != &got[0] {
		t.Fatal("streaming text invalidated pending questions")
	}
	v.dismissedAsyncAsks = map[string]bool{"first": true}
	if got := pendingAsyncUserInputEntries(&v); len(got) != 1 || got[0].ID != "second" {
		t.Fatal("a locally dismissed question remained visible")
	}
	v.merge([]domain.Entry{{ID: "steer", Seq: 4, Kind: "steer"}, ask("third", 5)}, false)
	if got := pendingAsyncUserInputEntries(&v); len(got) != 1 || got[0].ID != "third" {
		t.Fatal("a steer must retire only the preceding questions")
	}
}

func sessionPerformanceDesktop(runs []domain.Run, history []domain.Entry) (*desktop, *sessionView) {
	s := demoDesktop()
	s.win = &mygo.Window{}
	for i := range runs {
		runs[i].ThreadID = s.selected
	}
	s.snapshot.Runs = runs
	s.runsChanged()
	v := &sessionView{expanded: map[string]bool{}}
	s.sessions[s.selected] = v
	v.applyTimeline(domain.ThreadTimeline{Entries: history})
	s.timelineListRows(s.selected, v)
	return s, v
}

func BenchmarkSessionColdTimeline(b *testing.B) {
	for _, tc := range []struct {
		name         string
		turns, steps int
	}{{"SingleLongTurn", 1, 4096}, {"ManyTurns", 512, 8}} {
		b.Run(tc.name, func(b *testing.B) {
			runs, history := sessionPerformanceHistory(tc.turns, tc.steps)
			b.ReportAllocs()
			b.ResetTimer()
			for range b.N {
				s, _ := sessionPerformanceDesktop(runs, history)
				runtime.KeepAlive(s)
			}
		})
	}
}

func BenchmarkSessionLiveToolCompletion(b *testing.B) {
	runs, history := sessionPerformanceHistory(512, 8)
	runs[len(runs)-1].State = domain.Running
	history = history[:len(history)-1]
	s, v := sessionPerformanceDesktop(runs, history)
	entry := history[len(history)-1]
	change := domain.ThreadTimeline{Delta: true, Entries: []domain.Entry{entry}}
	b.ReportAllocs()
	b.ResetTimer()
	for i := range b.N {
		if i%2 == 0 {
			change.Entries[0].Status = "running"
		} else {
			change.Entries[0].Status = "completed"
		}
		v.applyTimeline(change)
		s.timelineListRows(s.selected, v)
	}
}

func TestLiveTimelineTailMatchesFullRebuild(t *testing.T) {
	runs, entries := sessionPerformanceHistory(6, 8)
	runs[len(runs)-1].State = domain.Running
	s, v := sessionPerformanceDesktop(runs, entries)
	live := runs[len(runs)-1].ID
	first := &v.timelineCache.rows[0]
	check := func() {
		t.Helper()
		got := s.timelineListRows(s.selected, v)
		wantRows := s.buildTimelineRows(s.selected, v.history)
		if !reflect.DeepEqual(v.timelineCache.rows, wantRows) {
			t.Fatal("incremental rows differ from a full chronological rebuild")
		}
		fresh := &sessionView{expanded: v.expanded, disclosureAnims: v.disclosureAnims}
		want := s.buildTimelineListRows(fresh, wantRows)
		if !reflect.DeepEqual(got, want) {
			t.Fatal("incremental disclosures or visible row order differ from a full rebuild")
		}
	}
	update := func(e domain.Entry) { v.applyTimeline(domain.ThreadTimeline{Delta: true, Entries: []domain.Entry{e}}) }
	last := entries[len(entries)-2]
	last.Status = "running"
	update(last)
	check()
	if &v.timelineCache.rows[0] != first {
		t.Fatal("a live status change rebuilt preceding turns")
	}
	v.expanded["work-hdr/"+runs[1].ID] = true
	v.expanded[settledSegmentKey(runs[1].ID, 0)] = true
	last.Status = "failed (1)"
	update(last)
	check()
	// Two updates can arrive before the next frame, including an edit to
	// history which must invalidate a previously reusable prefix.
	historical := entries[3]
	historical.Title, historical.Text = "File changes", "renamed.go\n@@ -1 +1 @@\n-old\n+new"
	update(historical)
	update(domain.Entry{ID: "late-hook", Seq: 1000, RunID: live, Kind: "hook", Title: "postToolUse", Status: "completed"})
	check()
	earlier := domain.Entry{ID: "earlier", Seq: 0, RunID: live, Kind: "assistant", Text: "Interleaved event"}
	v.merge([]domain.Entry{earlier}, false)
	check()
	if v.timelineCache.tailRun != "" {
		t.Fatal("interleaved events should use the full builder")
	}
	s.snapshot.Runs = slices.Clone(runs)
	s.snapshot.Runs[len(runs)-1].State = domain.Completed
	s.runsChanged()
	check()
}
