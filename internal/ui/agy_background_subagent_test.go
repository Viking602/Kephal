package ui

import (
	"testing"
	"time"

	"kephal/internal/domain"

	"github.com/egoist/mygo/ui"
)

func TestAGYBackgroundSubagentsShowBottomLiveBarBelowWaitingMessage(t *testing.T) {
	now := time.Now().UTC()
	s := nebulaDemoDesktop("light")
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	thread := s.snapshot.Threads[0]
	thread.Runtime = "agy"
	s.snapshot.Threads[0] = thread
	s.selected = thread.ID

	const runID = "run-agy-bg-wait"
	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  thread.ID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-45 * time.Second),
		StartedAt: now.Add(-45 * time.Second),
	}}

	v := &sessionView{
		expanded: map[string]bool{},
		history: []domain.Entry{
			{Seq: 1, ID: "in-1", RunID: runID, Kind: "input", Title: "User", Text: "排查所有可能阻塞线程的问题"},
			{
				Seq: 2, ID: "call_sub_1", RunID: runID, Kind: "tool", Title: "invoke_subagent", Status: "inProgress",
				StartedAt: now.Add(-40 * time.Second),
				Text:      `{"Role":"Store Lock Auditor","TypeName":"research","Prompt":"Audit store locks","background":true,"conversationId":"child-1","_stepCount":12,"_steps":[{"tool":"read_file","target":"internal/store/runs.go","status":"inProgress"}]}`,
			},
			{
				Seq: 3, ID: "call_sub_2", RunID: runID, Kind: "tool", Title: "invoke_subagent", Status: "inProgress",
				StartedAt: now.Add(-40 * time.Second),
				Text:      `{"Role":"UI Queue Auditor","TypeName":"research","Prompt":"Audit UI writeLoop","background":true,"conversationId":"child-2","_stepCount":8,"_steps":[{"tool":"read_file","target":"internal/ui/ui.go","status":"inProgress"}]}`,
			},
			{
				Seq: 4, ID: "think-23", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "completed",
				StartedAt: now.Add(-12 * time.Second), EndedAt: now.Add(-10 * time.Second),
				Text: "Pointer move messages drop silently under high-frequency conditions.",
			},
			{
				Seq: 5, ID: "msg-24", RunID: runID, Kind: "assistant", Title: "AGY", Status: "completed",
				StartedAt: now.Add(-10 * time.Second), EndedAt: now.Add(-9 * time.Second),
				Text: "正在等待各子模块深度审计结果汇总，随后将统一修复所有可能导致线程/会话阻塞或卡死的问题。",
			},
		},
	}
	s.sessions[thread.ID] = v

	for _, tc := range []struct {
		name       string
		msgStatus  string
	}{
		{"settled-waiting-message", "completed"},
		{"open-waiting-message", "inProgress"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			v.history[4].Status = tc.msgStatus
			v.timelineCache.rows = nil
			v.subagents = nil
			s.subagentPanelOpen = false
			s.selectedSubagentID = ""

			rows := s.buildTimelineRows(thread.ID, v.history)
			var liveBars []timelineRow
			msgIdx, tailIdx := -1, -1
			for i, r := range rows {
				if r.runID != runID {
					continue
				}
				if r.kind == timelineRowEntry && r.entry.ID == "msg-24" {
					msgIdx = i
				}
				if r.kind == timelineRowWorkHeader && r.isLive {
					liveBars = append(liveBars, r)
					tailIdx = i
				}
			}
			if len(liveBars) != 1 {
				t.Fatalf("expected exactly 1 bottom live bar, got %d: %+v", len(liveBars), liveBars)
			}
			if liveBars[0].key != "live-tail/"+runID {
				t.Fatalf("expected live-tail bar, got %q", liveBars[0].key)
			}
			if msgIdx < 0 || tailIdx <= msgIdx {
				t.Fatalf("expected live-tail (%d) directly below waiting message (%d)", tailIdx, msgIdx)
			}
			if !liveBars[0].showTurnSubagents {
				t.Fatal("bottom live-tail bar must expose showTurnSubagents=true")
			}

			tt := ui.NewTester(s.view, 1280, 860)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()

			for _, want := range []string{
				"正在等待各子模块深度审计结果汇总",
				"等待 2 个子智能体",
				"2 个子智能体",
				"Store Lock Auditor 第 12 步",
				"中断",
			} {
				if !tt.HasText(want) {
					t.Fatalf("expected %q visible below waiting message, texts=%v", want, tt.Texts())
				}
			}

			if err := tt.Click(s.tr("Toggle subagents panel")); err != nil {
				t.Fatalf("click subagents toggle: %v", err)
			}
			tt.Frame()
			if !s.subagentPanelOpen || s.selectedSubagentID != "call_sub_1" {
				t.Fatalf("expected subagent panel open on call_sub_1, open=%v selected=%q", s.subagentPanelOpen, s.selectedSubagentID)
			}
			if !tt.HasText("Store Lock Auditor") || !tt.HasText("读取 runs.go") {
				t.Fatalf("expected live child step inside subagent panel, texts=%v", tt.Texts())
			}
		})
	}
}

func TestBackgroundCommandShowsBottomLiveBarAndOrbPhase(t *testing.T) {
	now := time.Now().UTC()
	s := nebulaDemoDesktop("dark")
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	thread := s.snapshot.Threads[0]
	thread.Runtime = "agy"
	s.snapshot.Threads[0] = thread
	s.selected = thread.ID

	const runID = "run-bg-cmd"
	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  thread.ID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-20 * time.Second),
		StartedAt: now.Add(-20 * time.Second),
	}}
	v := &sessionView{
		expanded: map[string]bool{},
		history: []domain.Entry{
			{Seq: 1, ID: "in-1", RunID: runID, Kind: "input", Text: "跑一下测试"},
			{Seq: 2, ID: "cmd-1", RunID: runID, Kind: "tool", Title: "run_command", Status: "inProgress", StartedAt: now.Add(-15 * time.Second), Text: `{"CommandLine":"go test ./..."}`},
			{Seq: 3, ID: "msg-1", RunID: runID, Kind: "assistant", Title: "AGY", Status: "completed", Text: "后台测试正在运行，等待结果。"},
		},
	}
	s.sessions[thread.ID] = v

	if got := inferActiveOrbPhase(v.history, runID, domain.Running, false, false); got != phaseToolTest {
		t.Fatalf("inferActiveOrbPhase with background go test = %v, want phaseToolTest (%v)", got, phaseToolTest)
	}

	rows := s.buildTimelineRows(thread.ID, v.history)
	foundTail := false
	for _, r := range rows {
		if r.runID == runID && r.kind == timelineRowWorkHeader && r.isLive && r.key == "live-tail/"+runID {
			foundTail = true
		}
	}
	if !foundTail {
		t.Fatalf("expected live-tail bar below waiting message for background command, rows=%+v", rows)
	}

	tt := ui.NewTester(s.view, 1280, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	if !tt.HasText("后台测试正在运行，等待结果。") || !tt.HasText("正在测试") || !tt.HasText("中断") {
		t.Fatalf("expected waiting message + live testing bar + interrupt button, texts=%v", tt.Texts())
	}
}
