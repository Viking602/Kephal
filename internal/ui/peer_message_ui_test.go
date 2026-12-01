package ui

import (
	"strings"
	"testing"
	"time"

	"kephal/internal/domain"

	"github.com/egoist/mygo/ui"
)

func TestPeerMessageBubblesRenderAndNavigate(t *testing.T) {
	now := time.Now()
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "light"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	targetID := s.selected
	senderThread := domain.Thread{
		ID:        "thr-peer-browser",
		ProjectID: s.project,
		Title:     "分析opencode-rune项目的浏览器实现",
		Runtime:   "agy",
	}
	s.snapshot.Threads = append(s.snapshot.Threads, senderThread)

	runActive := "run-peer-1"
	runIdleWake := "run-peer-2"
	s.snapshot.Runs = []domain.Run{
		{
			ID:         runActive,
			ThreadID:   targetID,
			Kind:       "agent",
			State:      domain.Completed,
			Input:      "修复跨会话文件变动不同步",
			CreatedAt:  now.Add(-2 * time.Minute),
			StartedAt:  now.Add(-118 * time.Second),
			FinishedAt: now.Add(-60 * time.Second),
		},
		{
			ID:         runIdleWake,
			ThreadID:   targetID,
			Kind:       "agent",
			State:      domain.Completed,
			Input:      domain.FormatPeerMessage(senderThread.Title, senderThread.Runtime, senderThread.ID, "后端接口已就绪，可以继续跑集成测试。"),
			CreatedAt:  now.Add(-40 * time.Second),
			StartedAt:  now.Add(-39 * time.Second),
			FinishedAt: now.Add(-10 * time.Second),
		},
	}

	peerSteerWire := domain.FormatPeerMessage(senderThread.Title, senderThread.Runtime, senderThread.ID, "internal/app/execute.go 已经释放，你可以直接编辑。")
	v := s.session(targetID)
	v.history = []domain.Entry{
		{Seq: 1, ID: runActive + "/input", RunID: runActive, Kind: "input", Title: "User", Text: "修复跨会话文件变动不同步"},
		{Seq: 2, ID: runActive + "/peer-MSG001", RunID: runActive, Kind: "steer", Title: senderThread.Title, Text: peerSteerWire, Status: "acknowledged"},
		{Seq: 3, ID: runActive + "/peer-LEGACY002", RunID: runActive, Kind: "steer", Title: "", Text: "", Status: "acknowledged"},
		{Seq: 4, ID: runActive + "/user-steer-1", RunID: runActive, Kind: "steer", Title: "", Text: "顺便补充一下单元测试", Status: "acknowledged"},
		{Seq: 5, ID: runActive + "/asst-1", RunID: runActive, Kind: "assistant", Title: "AGY", Text: "收到，已处理完成。", Status: "completed"},
		{Seq: 6, ID: runIdleWake + "/input", RunID: runIdleWake, Kind: "input", Title: "User", Text: domain.FormatPeerMessage(senderThread.Title, senderThread.Runtime, senderThread.ID, "后端接口已就绪，可以继续跑集成测试。")},
		{Seq: 7, ID: runIdleWake + "/asst-2", RunID: runIdleWake, Kind: "assistant", Title: "AGY", Text: "集成测试全部通过。", Status: "completed"},
	}

	tester := ui.NewTester(s.view, 1280, 960)
	tester.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tester.Frame()
	for elapsed := time.Duration(0); tester.FramePending() && elapsed < 900*time.Millisecond; elapsed += 16 * time.Millisecond {
		tester.Advance(16 * time.Millisecond)
	}
	if tester.FramePending() {
		t.Fatal("peer message bubbles did not settle to 0 FPS at idle")
	}

	texts := tester.Texts()
	joined := strings.Join(texts, "\n")

	// 1. Peer steer & peer idle-wake bubbles render fixed header, sender session title, clean body, and distinct footer labels.
	for _, want := range []string{
		"跨会话消息",
		"来自",
		"分析opencode-rune项目的浏览器实现",
		"internal/app/execute.go 已经释放，你可以直接编辑。",
		"跨会话引导",
		"已收到",
		"后端接口已就绪，可以继续跑集成测试。",
		"跨会话唤醒",
		// Legacy empty peer steer record renders a clean explanatory placeholder instead of an empty bubble.
		"历史跨会话协作消息（旧版本未保存正文）",
		// Normal human user steering still keeps its own label and body.
		"顺便补充一下单元测试",
		"引导消息",
	} {
		if !tester.HasText(want) {
			t.Fatalf("expected %q in rendered peer message UI, got texts:\n%s", want, joined)
		}
	}

	// 2. Raw internal wire protocol header & reply hint boilerplate must NOT leak into the rendered chat body.
	for _, forbidden := range []string{
		"[Peer message from",
		"Please reply directly to thread_id=",
		"via kephal.message_send",
	} {
		if strings.Contains(joined, forbidden) {
			t.Fatalf("did not expect raw wire protocol text %q in rendered UI, got:\n%s", forbidden, joined)
		}
	}

	// 3. Clicking the sender session chip in the peer bubble navigates directly to the sender thread.
	btn, ok := tester.AccessByRole(ui.RoleButton, senderThread.Title)
	if !ok {
		t.Fatalf("expected clickable sender session button %q, texts=%v", senderThread.Title, texts)
	}
	tester.ClickAt(btn.Bounds.X+btn.Bounds.W/2, btn.Bounds.Y+btn.Bounds.H/2)
	tester.Frame()
	if s.selected != senderThread.ID {
		t.Fatalf("expected clicking sender session chip to switch to %q, got %q", senderThread.ID, s.selected)
	}
}
