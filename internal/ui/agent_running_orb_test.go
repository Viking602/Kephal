package ui

import (
	"fmt"
	"testing"
	"time"

	"kephal/internal/domain"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func TestOrbPhaseAndSubagentExecutorInference(t *testing.T) {
	phaseCases := []struct {
		name         string
		history      []domain.Entry
		state        domain.State
		approval     bool
		needsConfirm bool
		want         orbPhase
	}{
		{"idle", nil, "", false, false, phaseIdle},
		{"done", nil, domain.Completed, false, false, phaseDone},
		{"error", nil, domain.Failed, false, false, phaseError},
		{"interrupted", nil, domain.Interrupted, false, false, phaseInterrupted},
		{"reconcile", nil, domain.NeedsReconcile, false, false, phaseConfirm},
		{"confirm-flag", nil, domain.Running, false, true, phaseConfirm},
		{"approval", nil, domain.Running, true, false, phaseApproval},
		{"thinking", []domain.Entry{{RunID: "r1", Kind: "reasoning", Status: "inProgress", Text: "plan"}}, domain.Running, false, false, phaseThinking},
		{"search", []domain.Entry{{RunID: "r1", Kind: "tool", Title: "grep", Status: "inProgress"}}, domain.Running, false, false, phaseToolSearch},
		{"shell", []domain.Entry{{RunID: "r1", Kind: "tool", Title: "shell", Status: "inProgress", Text: "npm run dev"}}, domain.Running, false, false, phaseToolShell},
		{"test", []domain.Entry{{RunID: "r1", Kind: "tool", Title: "shell", Status: "inProgress", Text: "go test ./..."}}, domain.Running, false, false, phaseToolTest},
		{"edit", []domain.Entry{{RunID: "r1", Kind: "tool", Title: "edit_file", Status: "inProgress"}}, domain.Running, false, false, phaseToolEdit},
		{"web", []domain.Entry{{RunID: "r1", Kind: "tool", Title: "web_fetch", Status: "inProgress"}}, domain.Running, false, false, phaseToolWeb},
		{"sleep", []domain.Entry{{RunID: "r1", Kind: "tool", Title: "sleep", Status: "inProgress"}}, domain.Running, false, false, phaseToolWait},
		{"subagent-wait", []domain.Entry{{RunID: "r1", Kind: "tool", Title: "mcp__kephal__subagent_wait", Status: "inProgress"}}, domain.Running, false, false, phaseToolWait},
		{"shell-with-wait-in-title", []domain.Entry{{RunID: "r1", Kind: "tool", Title: "Shell · echo awaiting approval", Status: "running"}}, domain.Running, false, false, phaseToolShell},
		{"streaming", []domain.Entry{{RunID: "r1", Kind: "assistant", Status: "inProgress", Text: "streaming"}}, domain.Running, false, false, phaseStreaming},
	}
	for _, tc := range phaseCases {
		if got := inferActiveOrbPhase(tc.history, "r1", tc.state, tc.approval, tc.needsConfirm); got != tc.want {
			t.Errorf("inferActiveOrbPhase(%s) = %d, want %d", tc.name, got, tc.want)
		}
	}

	execCases := []struct {
		name   string
		info   subagentInfo
		parent string
		want   string
	}{
		{"provider-hint-wins", subagentInfo{ProviderHint: "claude", Model: "gpt-5.4", AgentType: "agy"}, "codex", "claude"},
		{"model-when-no-hint", subagentInfo{Model: "claude-opus-4-6", AgentType: "agy"}, "codex", "claude"},
		{"opencode-hint", subagentInfo{ProviderHint: "opencode"}, "codex", "opencode"},
		{"agent-type-fallback", subagentInfo{AgentType: "agy"}, "codex", "agy"},
		{"parent-fallback", subagentInfo{Role: "research"}, "claude", "claude"},
	}
	for _, tc := range execCases {
		if got := inferSubagentExecutor(tc.info, tc.parent); got != tc.want {
			t.Errorf("inferSubagentExecutor(%s) = %q, want %q", tc.name, got, tc.want)
		}
	}
}

func TestDimWaitActivityAndApproval(t *testing.T) {
	s := nebulaDemoDesktop("light")
	s.prefs.Language = "zh-CN"
	s.snapshot.Threads[0].Runtime = "dim"
	th := s.snapshot.Threads[0]
	now := time.Now().UTC()
	run := domain.Run{ID: "dim-run", ThreadID: th.ID, Kind: "agent", State: domain.Running, StartedAt: now.Add(-25 * time.Second)}
	s.snapshot.Runs = []domain.Run{run}
	wait := domain.Entry{Seq: 2, ID: "tool-wait", RunID: run.ID, Kind: "tool", Title: "wait", Text: `{"timeoutMs":300000}`, Status: "inProgress", StartedAt: run.StartedAt}
	v := s.session(th.ID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "prompt", RunID: run.ID, Kind: "input", Text: "等待后台测试结果"},
		wait,
	}
	v.setExpanded(workSegmentKey(run.ID, 0), true)

	tt, c := newTesterWithContext(s.view, 1200, 760, ui.TesterOptions{Now: now})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	if !tt.HasText("等待中") || !tt.HasText("正在等待后台任务或新消息") || tt.HasText("等待审批") {
		t.Fatalf("unexpected sidebar or tool text during Dim wait: %v", tt.Texts())
	}
	saveShotIfRequested(t, "dim-wait", tt.Image())

	checkActivity := func(wantPhase orbPhase, wantKind nowLineKind) {
		t.Helper()
		info := s.deriveNowLineInfo(th, run, v, now)
		if ph := s.threadOrbPhase(th, run.State); ph != wantPhase || info.phase != wantPhase || info.kind != wantKind {
			t.Fatalf("sidebar phase %v, activity phase %v and kind %v, want %v and %v", ph, info.phase, info.kind, wantPhase, wantKind)
		}
	}
	checkActivity(phaseToolWait, nowKindExec)
	c.Post(func() {
		prev := s.snapshot
		s.snapshot.Approvals = []domain.Approval{{ID: "permission", ThreadID: th.ID, RunID: run.ID, Method: "dim/approval/exec"}}
		s.syncSnapshotSignals(prev, s.snapshot)
	})
	tt.Frame()
	checkActivity(phaseApproval, nowKindWait)
	if !tt.HasText("等待审批") {
		t.Fatal("pending Dim permission request should override the wait badge")
	}
	c.Post(func() {
		prev := s.snapshot
		approved := s.snapshot.Approvals[0]
		approved.Decision = "approved"
		s.snapshot.Approvals = []domain.Approval{approved}
		s.syncSnapshotSignals(prev, s.snapshot)
	})
	tt.Frame()
	checkActivity(phaseToolWait, nowKindExec)

	c.Post(func() {
		v.history[1].Status = "completed"
		v.history[1].Text += "\nwait ended: timeout"
		v.historyRevision++
		v.syncTimelineSignals(run.ID)
	})
	tt.Frame()
	checkActivity(phaseThinking, nowKindThink)
	if pt := s.classifyToolEntry(v.history[1]); pt.IsRunning || pt.IsRealError || pt.Label != "等待结束" {
		t.Fatalf("timed out wait should be a finished tool step: %+v", pt)
	}
	if phase := subagentOrbPhase(subagentInfo{Action: subActionWait, IsRunning: true}); phase != phaseToolWait {
		t.Fatalf("subagent wait phase = %v, want %v", phase, phaseToolWait)
	}
}

func TestAgentRunningOrbReduceMotionAndSettleZeroFPS(t *testing.T) {
	// 1. ReduceMotion on an active thinking orb must render at 0 FPS (no continuous frames).
	t.Run("reduce-motion-0fps", func(t *testing.T) {
		tt := ui.NewTester(func() {
			ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
				agentOrb("rm-orb", "claude", phaseThinking, 44, true, agentOrbOpts{
					Dark:         true,
					ReduceMotion: true,
					Satellites: []satOrbSpec{
						{ID: "s1", Executor: "codex", Phase: phaseToolSearch, Status: satRun},
					},
					CoreScale:   0.66,
					OrbitRadius: 1.55,
					SatScale:    0.30,
					StatusRing:  true,
				}, ui.Element{}, 0, 0)
			})
		}, 120, 120)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Advance(200 * time.Millisecond)
		if tt.FrameRequested() {
			t.Fatal("agentOrb with ReduceMotion=true must settle to 0 FPS")
		}
	})

	// 2. Stopping a live orb (完成 / 失败 / 已中断) contracts it into the brand mark in ≤400ms,
	//    then drops to 0 FPS. A freshly mounted settled orb (history rows) is static immediately.
	for _, ph := range []orbPhase{phaseDone, phaseError, phaseInterrupted} {
		ph := ph
		phName := fmt.Sprintf("phase-%d", ph)
		t.Run("settle-0fps-"+phName, func(t *testing.T) {
			cur := ui.NewSignal(phaseThinking)
			tt := ui.NewTester(func() {
				ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
					ui.DynamicOn(cur.Get, func(phase orbPhase) {
						agentOrb("settle-"+phName, "codex", phase, 34, true, agentOrbOpts{
							Dark: true,
						}, ui.Element{}, 0, 0)
					})
				})
			}, 100, 100)
			tt.Advance(300 * time.Millisecond)
			cur.Set(ph)
			tt.Frame()
			tt.Advance(100 * time.Millisecond)
			if !tt.FrameRequested() {
				t.Fatalf("phase %d should still be contracting 100ms after the run stopped", ph)
			}
			settled := false
			for i := 0; i < 12; i++ {
				tt.Advance(40 * time.Millisecond)
				if !tt.FrameRequested() {
					settled = true
					break
				}
			}
			if !settled {
				t.Fatalf("phase %d did not settle to 0 FPS within ~580ms of stopping", ph)
			}
		})
		t.Run("settled-mount-static-"+phName, func(t *testing.T) {
			tt := ui.NewTester(func() {
				ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
					agentOrb("mount-"+phName, "claude", ph, 34, true, agentOrbOpts{Dark: false}, ui.Element{}, 0, 0)
				})
			}, 100, 100)
			tt.Advance(40 * time.Millisecond)
			if tt.FrameRequested() {
				t.Fatalf("freshly mounted settled orb (phase %d) must render at 0 FPS", ph)
			}
		})
	}
}

func TestSubagentPanelOverflowFilteringAndCompactDrawer(t *testing.T) {
	now := time.Now().UTC()
	s := nebulaDemoDesktop("dark")
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.selected = s.snapshot.Threads[0].ID
	thID := s.selected
	s.snapshot.Runs = []domain.Run{
		{ID: "run-ov", ThreadID: thID, Kind: "agent", State: domain.Running, CreatedAt: now.Add(-24 * time.Second), StartedAt: now.Add(-24 * time.Second)},
	}
	subs := []struct {
		id, exec, model, role, status string
	}{
		{"sub-1", "claude", "claude-opus-4-6", "审查安全边界与权限模型", "running"},
		{"sub-2", "agy", "gemini-2.5-pro", "检索 UI 粒子着色规范", "running"},
		{"sub-3", "opencode", "opencode", "验证构建脚本与跨平台兼容", "running"},
		{"sub-4", "codex", "gpt-5.4", "运行核心单元测试", "completed"},
		{"sub-5", "claude", "claude-sonnet-4-6", "校验浅色主题对比度", "completed"},
		{"sub-6", "agy", "gemini-2.5-flash", "检查窄屏抽屉布局", "running"},
		{"sub-7", "codex", "gpt-5.4-mini", "核对热键与焦点管理", "failed"},
		{"sub-8", "opencode", "opencode", "整理文档变更索引", "completed"},
	}
	entries := []domain.Entry{
		{Seq: 1, ID: "in-1", RunID: "run-ov", Kind: "input", Title: "User", Text: "并行分派 8 个跨 agent 子代理检查整个版本。"},
	}
	for i, sb := range subs {
		entries = append(entries, domain.Entry{
			Seq:    int64(i + 2),
			ID:     sb.id,
			RunID:  "run-ov",
			Kind:   "tool",
			Title:  "delegate_task",
			Status: sb.status,
			Text:   fmt.Sprintf(`{"executorAgent":%q,"model":%q,"title":%q,"task":%q}`, sb.exec, sb.model, sb.role, "执行 "+sb.role),
		})
	}
	s.sessions[thID] = &sessionView{history: entries, expanded: map[string]bool{}}

	tt, c := newTesterWithContext(s.view, 1420, 880, ui.TesterOptions{Now: now})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// 0. Content-first default: 8 live subagents stay folded inside work-hdr/run-ov until expanded,
	// with a quiet clickable "8 个子智能体" chip on the work bar.
	if !tt.HasText("8 个子智能体") {
		t.Fatalf("expected compact '8 个子智能体' chip on collapsed live work bar, texts=%v", tt.Texts())
	}
	if tt.HasText("展开其余 4 个子智能体") {
		t.Fatal("live subagents should stay folded by default so main conversation stays content-first")
	}

	// 1. Expand live work bar -> timeline overflow: 8 subagents show "展开其余 4 个子智能体" button.
	v := s.session(thID)
	c.Post(func() { v.setExpanded(workSegmentKey("run-ov", 0), true) })
	tt.Frame()
	if err := tt.Click("展开其余 4 个子智能体"); err != nil {
		t.Fatalf("expected 6+ timeline overflow button after expanding work-hdr, got err: %v", err)
	}
	tt.Frame()
	if !v.isExpanded("sub-more-sub-1") {
		t.Fatal("clicking overflow toggle should expand all 8 subagents")
	}
	// Scroll timeline to bottom so "收起子智能体" clears the floating bottom composer, then collapse.
	c.Post(v.scrollTimelineToEnd)
	tt.Frame()
	if err := tt.Click("收起子智能体"); err != nil {
		t.Fatalf("expected collapse button after expanding overflow, got err: %v", err)
	}
	if v.isExpanded("sub-more-sub-1") {
		t.Fatal("clicking collapse button should collapse back to 4 visible subagents")
	}

	// 2. Open dedicated Subagent Side Panel via header/capsule toggle.
	c.Post(func() { s.setSubagentPanelOpen(true) })
	tt.Frame()

	// 3. Filter chips appear when >= 6 subagents; clicking Claude filters to Claude subagents.
	if err := tt.Click("Claude"); err != nil {
		t.Fatalf("expected Claude filter chip in 8-subagent panel, got err: %v", err)
	}
	if s.subagentFilterAgent != "claude" {
		t.Fatalf("subagentFilterAgent = %q, want claude", s.subagentFilterAgent)
	}

	// 4. Escape closes the Subagent Side Panel cleanly.
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if s.subagentPanelOpen {
		t.Fatal("Escape should close subagentPanelOpen")
	}

	// 5. Compact <640px renders bottom drawer cleanly without panic.
	c.Post(func() {
		s.setSubagentPanelOpen(true)
		s.setNarrowPage(1)
	})
	tt.Resize(580, 840)
	tt.Frame()
}

func TestMessageArrivalMotionOnlyForLiveReplies(t *testing.T) {
	s := &desktop{}
	var histK, liveK float32
	var histLive, liveSeen bool
	var c *ui.Context
	tt := ui.NewTester(func() {
		c = ui.Current()
		histK, histLive = s.messageAppear("hist-1", false, false)
		liveK, liveSeen = s.messageAppear("live-1", true, false)
		ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), s.messageArrivalOpacity("live-1", true))
	}, 40, 40)
	sampleLive := func(streaming bool) {
		c.Post(func() { liveK, liveSeen = s.messageAppear("live-1", streaming, false) })
		tt.Frame()
	}
	if histK != 1 || histLive {
		t.Fatalf("history message must render static at once, got k=%.2f live=%v", histK, histLive)
	}
	if !(liveK < 0.5) || !liveSeen {
		t.Fatalf("new streaming message should start its arrival, got k=%.2f", liveK)
	}
	tt.Advance(120 * time.Millisecond)
	sampleLive(true)
	if !(liveK > 0.3 && liveK < 1) {
		t.Fatalf("arrival should be mid-way at 120ms, got %.2f", liveK)
	}
	tt.Advance(200 * time.Millisecond)
	sampleLive(true)
	if liveK != 1 {
		t.Fatalf("arrival should finish within 240ms, got %.2f", liveK)
	}
	sampleLive(false)
	tt.Advance(20 * time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("arrival motion must return to 0 FPS once finished")
	}
	if liveK != 1 {
		t.Fatal("finished message must not replay its arrival")
	}
	var rmK float32
	rmT := ui.NewTester(func() { rmK, _ = s.messageAppear("live-rm", true, true) }, 40, 40)
	rmT.Frame()
	if rmK != 1 {
		t.Fatalf("ReduceMotion must show new replies at once, got %.2f", rmK)
	}
}

func TestSidebarLiveCardShowsRunDuration(t *testing.T) {
	s := demoDesktop()
	s.prefs.Appearance = "light"
	s.snapshot.Approvals = nil
	now := time.Now().UTC()
	s.snapshot.Runs = []domain.Run{{
		ID: "run-sb-live", ThreadID: s.selected, Kind: "agent", State: domain.Running,
		StartedAt: now.Add(-63 * time.Second),
	}}
	tt := ui.NewTesterWith(s.view, 1180, 680, ui.TesterOptions{Now: now})
	tt.Frame()
	if !tt.HasText("1 分 3 秒") {
		t.Fatal("sidebar live card should show the live run duration (1 分 3 秒), not a relative time")
	}
	ticked := false
	for i := 0; i < 6 && !ticked; i++ {
		tt.Advance(500 * time.Millisecond)
		ticked = tt.HasText("1 分 5 秒")
	}
	if !ticked {
		t.Fatal("sidebar live duration should keep ticking (1 分 5 秒 within ~3s)")
	}
}
