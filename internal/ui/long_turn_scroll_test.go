package ui

import (
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
)

// Keep a long completed turn among shorter turns so scroll frames exercise
// both the folded receipt and different viewports of its expanded tool list.
func longTurnScrollDesktop() (*desktop, string) {
	s := demoDesktop()
	s.win = &mygo.Window{}
	s.lastAppIconKey = "spring-missive|true"
	s.prefs.ShowWorkspace = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil
	v := s.session(s.selected)
	v.history = nil
	now := time.Now().Add(-24 * time.Hour)
	var longID string
	for turn := 0; turn < 9; turn++ {
		id := fmt.Sprintf("scroll-turn-%d", turn)
		start := now.Add(time.Duration(turn) * time.Hour)
		steps := 1
		if turn == 4 {
			longID, steps = id, 156
		}
		add := func(kind, title, status, body string) {
			seq := int64(len(v.history) + 1)
			v.history = append(v.history, domain.Entry{
				Seq: seq, ID: fmt.Sprintf("entry-%d", seq), RunID: id, Kind: kind,
				Title: title, Status: status, Text: body, StartedAt: start, EndedAt: start.Add(time.Second),
			})
			start = start.Add(9 * time.Second)
		}
		run := domain.Run{ID: id, ThreadID: s.selected, Kind: "agent", State: domain.Completed, CreatedAt: start, StartedAt: start}
		add("input", "User", "", "Review the changes and run the checks.")
		for i := 0; i < steps; i++ {
			if steps > 1 && i < 122 && i%2 == 0 {
				add("tool", "File changes", "completed", fmt.Sprintf("internal/part_%02d.go\n@@ -1,20 +1,20 @@\n%s", i/2, strings.Repeat("-old line\n+new line\n", 20)))
			} else {
				status := "completed (0)"
				if steps > 1 && i < 24 && i%2 == 1 {
					status = "failed (1)"
				}
				title := fmt.Sprintf(`Shell · powershell -NoProfile -Command "go test ./internal/... -run TestPart%02d -count=1"`, i)
				add("tool", title, status, strings.Repeat("package test output\n", 50))
			}
		}
		add("assistant", "Codex", "completed", "Updated the files and ran the verification checks.")
		run.FinishedAt = start
		s.snapshot.Runs = append(s.snapshot.Runs, run)
	}
	return s, longID
}

func TestLongTurnDisclosureReusesRowsDuringScroll(t *testing.T) {
	s, id := longTurnScrollDesktop()
	v := s.session(s.selected)
	collapsed := s.timelineListRows(s.selected, v)
	var header *timelineRow
	for _, r := range collapsed {
		if r.model != nil && r.model.runID == id && r.model.kind == timelineRowWorkHeader && !r.model.isSegment {
			header = r.model
			break
		}
	}
	if header == nil || header.traceStats.Steps != 156 || header.traceStats.EditedFiles != 61 || header.traceStats.RealFailures != 12 {
		t.Fatal("missing long turn with 156 steps, 61 files and 12 failures")
	}
	v.setExpanded(header.key, true)
	collapsed = s.timelineListRows(s.selected, v)
	segment := settledSegmentKey(id, 0)
	v.toggleTimelineDetails(segment)
	rows := s.timelineListRows(s.selected, v)
	if len(rows) < len(collapsed)+150 {
		t.Fatalf("expanded %d folded models into %d virtual rows, closed list had %d", len(header.folded), len(rows), len(collapsed))
	}
	var last *detailReveal
	for _, r := range rows {
		if r.reveal != nil {
			last = r.reveal
		}
	}
	for _, k := range []float32{0.2, 0.45, 0.8} {
		v.disclosureAnims[segment].progress = k
		next := s.timelineListRows(s.selected, v)
		if &next[0] != &rows[0] || last.opacity() != k {
			t.Fatal("scroll rebuilt the list or stopped updating the visible selection of steps")
		}
	}
	v.toggleTimelineDetails(segment)
	anim := v.disclosureAnims[segment]
	if anim.opening || anim.from != 0.8 {
		t.Fatal("closing mid-flight should continue from the current opacity")
	}
	delete(v.disclosureAnims, segment)
	if n := len(s.timelineListRows(s.selected, v)); n != len(collapsed) {
		t.Fatalf("closed turn has %d rows, want %d", n, len(collapsed))
	}
}

func TestHistoryScrollCachesFollowUpdates(t *testing.T) {
	s := demoDesktop()
	s.win = &mygo.Window{}
	th, _ := s.current()
	s.snapshot.Runs = []domain.Run{{ID: "working", ThreadID: th.ID, State: domain.Running}}
	v := &sessionView{}
	s.sessions[th.ID] = v
	sub := domain.Entry{Seq: 2, ID: "sub", RunID: "working", Kind: "tool", Title: "spawn_agent", Status: "running", Text: `{"model":"gpt-6.2-sol"}`}
	plan := domain.Entry{Seq: 3, ID: "plan", RunID: "working", Kind: "plan", Text: `[{"step":"verify","status":"pending"}]`}
	reply := domain.Entry{Seq: 4, ID: "reply", RunID: "working", Kind: "assistant", Text: "a"}
	v.merge([]domain.Entry{sub, plan, reply}, false)
	items, _ := s.threadSubagents(th)
	p, _ := s.sessionPlan(v)
	if len(items) != 1 || !items[0].Info.IsRunning || p.TotalSteps != 1 || p.AllDone {
		t.Fatal("initial subagent or plan state is incorrect")
	}
	reply.Text += "b"
	v.merge([]domain.Entry{reply}, false)
	again, _ := s.threadSubagents(th)
	next, _ := s.sessionPlan(v)
	if &again[0] != &items[0] || &next.Plan.Steps[0] != &p.Plan.Steps[0] {
		t.Fatal("streaming reply text invalidated unchanged tool and plan data")
	}
	s.snapshot.Runs[0].State = domain.Completed
	s.runsChanged()
	again, _ = s.threadSubagents(th)
	if again[0].Info.IsRunning {
		t.Fatal("subagent kept running after the parent completed")
	}
	older := domain.Entry{Seq: 1, ID: "older", Kind: "tool", RunID: "older-run", Title: "spawn_agent", Status: "completed"}
	plan.Text = `[{"step":"verify","status":"completed"}]`
	sub.Status = "failed"
	v.merge([]domain.Entry{older, sub, plan}, false)
	s.setSelectedSubagentID(older.ID)
	again, _ = s.threadSubagents(th)
	if len(again) != 1 || again[0].Entry.ID != older.ID {
		t.Fatal("paging older entries did not refresh the selected run")
	}
	s.setSelectedSubagentID("")
	again, _ = s.threadSubagents(th)
	next, _ = s.sessionPlan(v)
	if len(again) != 1 || !again[0].Info.IsError || !next.AllDone {
		t.Fatal("same-ID tool and plan updates were not reflected")
	}
}

func BenchmarkLongTurnScroll(b *testing.B) {
	for _, expanded := range []bool{false, true} {
		name := "Folded"
		if expanded {
			name = "Expanded"
		}
		b.Run(name, func(b *testing.B) {
			s, id := longTurnScrollDesktop()
			v := s.session(s.selected)
			header := ""
			for _, row := range s.cachedTimelineRows(s.selected, v) {
				if row.runID == id && row.kind == timelineRowWorkHeader && !row.isSegment {
					header = row.key
					if row.traceStats.Steps != 156 {
						b.Fatalf("expected 156 steps, got %d", row.traceStats.Steps)
					}
				}
			}
			if header == "" {
				b.Fatal("missing long turn receipt")
			}
			if expanded {
				v.setExpanded(header, true)
				v.setExpanded(settledSegmentKey(id, 0), true)
			}
			rows := s.timelineListRows(s.selected, v)
			var first int
			for i, row := range rows {
				if row.key == header {
					first = i
					break
				}
			}
			rec := ui.NewRecorder(s.view, ui.RecorderOptions{Width: 1440, Height: 900, FrameRate: 60})
			defer rec.Close()
			var at time.Duration
			for i := 0; i < 12; i++ {
				at += 150 * time.Millisecond
				rec.Frame(at, nil)
			}
			start, span := first-4, 6
			if expanded {
				start, span = first, 120
				if len(rows) <= start+span {
					b.Fatalf("scroll range exceeds the %d virtual rows", len(rows))
				}
			}
			b.ReportAllocs()
			b.ResetTimer()
			for i := 0; i < b.N; i++ {
				phase := i % (2 * span)
				at += time.Second / 60
				rec.Frame(at, func() {
					scrollBenchmarkToApproximateRow(v, start+min(phase, 2*span-phase))
				})
			}
		})
	}
}

func scrollBenchmarkToApproximateRow(v *sessionView, row int) {
	last := max(1, v.timelineCount-1)
	fraction := float32(min(max(row, 0), last)) / float32(last)
	v.timelineScroll.ScrollTo(0, fraction*v.timelineScroll.MaxY())
}

// Exercise update frames while the user is scrolling away from the active tool.
// Codex streams shell output under a command title. AGY ACP replaces a tool's
// structured input and output under a short tool name.
func runningTurnScrollDesktop(runtimeID string) (*desktop, []domain.Entry) {
	s := demoDesktop()
	s.win = &mygo.Window{}
	s.lastAppIconKey = "spring-missive|true"
	s.prefs.ShowWorkspace = false
	s.snapshot.Approvals = nil
	const runID = "active-run"
	start := time.Now().Add(-26 * time.Minute)
	for i := range s.snapshot.Threads {
		if s.snapshot.Threads[i].ID == s.selected {
			s.snapshot.Threads[i].Runtime = runtimeID
		}
	}
	s.snapshot.Runs = []domain.Run{{ID: runID, ThreadID: s.selected, Kind: "agent", State: domain.Running, StartedAt: start, CreatedAt: start}}
	var entries []domain.Entry
	add := func(kind, title, status, body string) {
		seq := int64(len(entries) + 1)
		at := start.Add(time.Duration(seq) * time.Second)
		e := domain.Entry{Seq: seq, ID: fmt.Sprintf("active-%d", seq), RunID: runID, Kind: kind, Title: title, Status: status, Text: body, StartedAt: at}
		if status == "completed" {
			e.EndedAt = at.Add(time.Second)
		}
		entries = append(entries, e)
	}
	add("input", "User", "completed", "Check the files and run verification.")
	for i := 0; i < 156; i++ {
		if i%6 == 0 {
			add("reasoning", "Thinking", "completed", fmt.Sprintf("Inspecting group %d and checking the results.", i/6))
		}
		status := "completed"
		if i == 155 {
			status = "inProgress"
		}
		if i%2 == 0 && i < 122 {
			path := fmt.Sprintf("internal/part_%02d.go", i/2)
			if runtimeID == "agy" {
				add("tool", "replace_file_content", status, fmt.Sprintf(`{"TargetFile":%q,"ReplacementContent":"updated contents"}`, path))
			} else {
				add("tool", "File changes", status, path+"\n@@ -1,20 +1,20 @@\n"+strings.Repeat("-old line\n+new line\n", 20))
			}
			continue
		}
		if runtimeID == "agy" {
			add("tool", "run_command", status, fmt.Sprintf(`{"CommandLine":"go test ./internal/part_%02d"}`, i)+"\nPassed")
		} else {
			title := fmt.Sprintf(`Shell · "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" -Command "go test ./internal/part_%02d -count=1"`, i)
			add("tool", title, status, strings.Repeat("ok   internal/part   文件检查通过\n", 160))
		}
	}
	v := s.session(s.selected)
	v.history = nil
	v.timelineLoaded, v.loadedDraft = true, true
	v.merge(entries, false)
	return s, entries
}

func TestCodexStreamUpdatesVisibleRowsInPlace(t *testing.T) {
	s, entries := runningTurnScrollDesktop("codex")
	v := s.session(s.selected)
	cmd := entries[len(entries)-1]
	reply := domain.Entry{Seq: cmd.Seq + 1, ID: "reply", Kind: "assistant", RunID: cmd.RunID, Status: "inProgress", Text: "Checking"}
	usage := domain.Entry{Seq: reply.Seq + 1, ID: "usage", Kind: "usage", RunID: cmd.RunID, Text: "100"}
	v.merge([]domain.Entry{reply, usage}, false)
	before := s.cachedTimelineRows(s.selected, v)
	var step, message *timelineRow
	for i := range before {
		row := &before[i]
		if row.entry.ID == reply.ID {
			message = row
		}
		for j := range row.folded {
			child := &row.folded[j]
			if len(child.tools) == 1 && child.tools[0].ID == cmd.ID {
				step = child
				v.setExpanded(row.key, true)
			}
		}
	}
	if step == nil || message == nil || message.usage == nil {
		t.Fatal("fixture must expose the active command and the assistant usage badge")
	}
	s.toolSummary(step)
	list := s.timelineListRows(s.selected, v)
	th, _ := s.current()
	now := time.Now()
	s.computeSessionStats(th, v, s.snapshot.Runs[0], true, now)
	reply.Text += " the files"
	usage.Text = "250"
	cmd.OutputTail = "compiled\n"
	cmd.Text += cmd.OutputTail
	v.applyTimeline(domain.ThreadTimeline{Entries: []domain.Entry{cmd, reply, usage}, Delta: true})
	cmd.OutputTail += "verified\n"
	cmd.Text += "verified\n"
	v.applyTimeline(domain.ThreadTimeline{Entries: []domain.Entry{cmd}, Delta: true})
	after := s.cachedTimelineRows(s.selected, v)
	if &before[0] != &after[0] || step.tools[0].Text != cmd.Text || step.tools[0].OutputTail != cmd.OutputTail ||
		step.toolSummary != nil || message.entry.Text != reply.Text || message.usage.TotalTokens != 250 {
		t.Fatal("batched command, reply or usage lost a live update or rebuilt the timeline")
	}
	if current := s.timelineListRows(s.selected, v); &current[0] != &list[0] {
		t.Fatal("updating stdout recreated the expanded virtual list")
	}
	if stats := s.computeSessionStats(th, v, s.snapshot.Runs[0], true, now); stats.TotalTokens != 250 {
		t.Fatal("telemetry did not refresh with its usage badge")
	}
	cmd.Status = "failed (1)"
	v.applyTimeline(domain.ThreadTimeline{Entries: []domain.Entry{cmd}, Delta: true})
	after = s.cachedTimelineRows(s.selected, v)
	var failures int
	for _, row := range after {
		failures += row.traceStats.RealFailures
	}
	if failures != 1 || &before[0] == &after[0] {
		t.Fatal("command completion must refresh the segment status and failure count")
	}
}

func TestForegroundDeltaPreservesPagingAndPendingHandoffs(t *testing.T) {
	v := &sessionView{}
	pending := domain.Entry{Seq: 20, ID: "handoff", Kind: "handoff", Status: "pending"}
	reply := domain.Entry{Seq: 21, ID: "reply", Kind: "assistant", Text: "a"}
	v.applyTimeline(domain.ThreadTimeline{Entries: []domain.Entry{pending, reply}, HasOlder: true})
	reply.Text += "b"
	old := domain.Entry{Seq: 1, ID: "older", Kind: "tool"}
	v.applyTimeline(domain.ThreadTimeline{Entries: []domain.Entry{old, reply}, Delta: true})
	if !v.older || len(v.history) != 2 || v.history[0].ID != pending.ID || v.history[1].Text != "ab" {
		t.Fatal("a delta moved the paging cursor, removed the pending handoff or missed the new text")
	}
	v.applyTimeline(domain.ThreadTimeline{Entries: []domain.Entry{old, reply}})
	if v.older || len(v.history) != 2 || v.history[0].ID != old.ID {
		t.Fatal("a full snapshot must reconcile the removed handoff and page boundary")
	}
}

func BenchmarkRunningTurnScroll(b *testing.B) {
	for _, runtimeID := range []string{"codex", "agy"} {
		b.Run(runtimeID, func(b *testing.B) {
			s, entries := runningTurnScrollDesktop(runtimeID)
			v := s.session(s.selected)
			last := &entries[len(entries)-1]
			stdout := last.Text + "\n"
			snap := s.snapshot
			snap.TimelineDelta = true
			snap.Timeline = entries[len(entries)-1:]
			rec := ui.NewRecorder(s.view, ui.RecorderOptions{Width: 1440, Height: 900, FrameRate: 60})
			defer rec.Close()
			at := time.Second
			for i := 0; i < 12; i++ {
				at += 150 * time.Millisecond
				rec.Frame(at, nil)
			}
			b.ReportAllocs()
			b.ResetTimer()
			for i := 0; i < b.N; i++ {
				last.OutputTail = fmt.Sprintf("test package %d completed\n", i)
				last.Text = stdout + last.OutputTail
				last.OutputBytes += len(last.OutputTail)
				last.OutputLines++
				phase := i % 36
				at += time.Second / 60
				rec.Frame(at, func() {
					s.useSnapshot(s.selected, snap)
					scrollBenchmarkToApproximateRow(v, 3+min(phase, 36-phase))
				})
			}
		})
	}
}
