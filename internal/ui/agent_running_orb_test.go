package ui

import (
	"fmt"
	"math"
	"testing"
	"time"

	"akivli/internal/domain"
	"github.com/egoist/mygo/ui"
)

func TestAgentRunningOrbPresetsAnd25Loops(t *testing.T) {
	// 1. Verify baked OpenCode point cloud matches akivili-orb-clouds.json (340 finite points).
	if len(bakedLogoOpenCode) != 340 {
		t.Fatalf("bakedLogoOpenCode len = %d, want 340", len(bakedLogoOpenCode))
	}
	if raw := rawCloudForBrand("opencode"); len(raw) != 340 {
		t.Fatalf("rawCloudForBrand(opencode) len = %d, want 340", len(raw))
	}
	for i, pt := range bakedLogoOpenCode {
		if math.IsNaN(float64(pt.x)) || math.IsNaN(float64(pt.y)) || math.IsNaN(float64(pt.z)) || math.IsNaN(float64(pt.e)) {
			t.Fatalf("bakedLogoOpenCode[%d] contains NaN", i)
		}
		if math.Abs(float64(pt.x)) > 1.5 || math.Abs(float64(pt.y)) > 1.5 || math.Abs(float64(pt.z)) > 1.5 {
			t.Fatalf("bakedLogoOpenCode[%d] out of normalized bounds: %+v", i, pt)
		}
	}

	// 2. Verify all 31 procedural loops (incl. dedicated think / search / shape / solve / work / listen forms) stay finite and bounded.
	if orbLoopCount != 31 {
		t.Fatalf("expected 31 loops, got %d", orbLoopCount)
	}
	ctx := &orbLoopCtx{cloud: bakedLogoOpenCode, pt: 0.45}
	for lp := orbLoop(0); lp < orbLoopCount; lp++ {
		for _, ts := range []float64{0.0, 1.3, 4.7} {
			for i := 0; i < 64; i++ {
				x, y, z, sz, hl, a := evalOrbLoop(lp, i, 64, ts, ctx)
				for name, val := range map[string]float64{"x": x, "y": y, "z": z, "sz": sz, "hl": hl, "a": a} {
					if math.IsNaN(val) || math.IsInf(val, 0) {
						t.Fatalf("loop %d (t=%.1f, i=%d) produced non-finite %s=%v", lp, ts, i, name, val)
					}
				}
				if math.Abs(x) > 5 || math.Abs(y) > 5 || math.Abs(z) > 5 {
					t.Fatalf("loop %d (t=%.1f, i=%d) exploded: (%.2f, %.2f, %.2f)", lp, ts, i, x, y, z)
				}
			}
		}
	}

	// 3. Verify all 4 presets × 13 phases resolve cleanly & scale with Effort.
	agents := []string{"codex", "claude", "agy", "opencode"}
	phases := []orbPhase{
		phaseIdle, phaseThinking, phaseToolShell, phaseToolSearch, phaseToolEdit,
		phaseToolTest, phaseToolWeb, phaseStreaming, phaseApproval, phaseConfirm,
		phaseError, phaseDone, phaseInterrupted,
	}
	for _, ag := range agents {
		for _, ph := range phases {
			pr := resolveOrbParams(ag, ph, domain.EffortHigh)
			if pr.Dots <= 0 || pr.DotSize <= 0 || pr.Spread <= 0 {
				t.Fatalf("resolveOrbParams(%s, %d) invalid geometry: %+v", ag, ph, pr)
			}
			var buf [maxOrbDots]orbDotFrame
			n := evalAgentOrbFrame(&buf, pr, 34, 1.6, 0.5, true, false, false, 0, 0, 0)
			if n < 12 || n > maxOrbDots {
				t.Fatalf("evalAgentOrbFrame(%s, %d) bad dot count %d", ag, ph, n)
			}
		}
		low := resolveOrbParams(ag, phaseThinking, domain.EffortLow)
		ultra := resolveOrbParams(ag, phaseThinking, domain.EffortUltra)
		if !(low.Dots < ultra.Dots) {
			t.Fatalf("expected EffortLow dots (%.2f) < EffortUltra dots (%.2f) for %s", low.Dots, ultra.Dots, ag)
		}
	}

	// 4. Verify all 13 inferActiveOrbPhase mappings.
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
		{"streaming", []domain.Entry{{RunID: "r1", Kind: "assistant", Status: "inProgress", Text: "streaming"}}, domain.Running, false, false, phaseStreaming},
	}
	for _, tc := range phaseCases {
		if got := inferActiveOrbPhase(tc.history, "r1", tc.state, tc.approval, tc.needsConfirm); got != tc.want {
			t.Errorf("inferActiveOrbPhase(%s) = %d, want %d", tc.name, got, tc.want)
		}
	}

	// 5. Verify inferSubagentExecutor precedence: ProviderHint > Model > AgentType > parentRuntime.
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

func TestAgentRunningOrbReduceMotionAndSettleZeroFPS(t *testing.T) {
	// 1. ReduceMotion on an active thinking orb must render at 0 FPS (no continuous frames).
	t.Run("reduce-motion-0fps", func(t *testing.T) {
		tt := ui.NewTester(func(c *ui.Context) {
			ui.Box(c).Fill().Center().Children(func() {
				agentOrb(c, "rm-orb", "claude", phaseThinking, 44, true, agentOrbOpts{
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
		if tt.FramePending() {
			t.Fatal("agentOrb with ReduceMotion=true must settle to 0 FPS")
		}
	})

	// 2. Stopping a live orb (完成 / 失败 / 已中断) contracts it into the brand mark in ≤400ms,
	//    then drops to 0 FPS. A freshly mounted settled orb (history rows) is static immediately.
	for _, ph := range []orbPhase{phaseDone, phaseError, phaseInterrupted} {
		ph := ph
		phName := fmt.Sprintf("phase-%d", ph)
		t.Run("settle-0fps-"+phName, func(t *testing.T) {
			cur := phaseThinking
			tt := ui.NewTester(func(c *ui.Context) {
				ui.Box(c).Fill().Center().Children(func() {
					agentOrb(c, "settle-"+phName, "codex", cur, 34, true, agentOrbOpts{
						Dark: true,
					}, ui.Element{}, 0, 0)
				})
			}, 100, 100)
			tt.Advance(300 * time.Millisecond)
			cur = ph
			tt.Frame()
			tt.Advance(100 * time.Millisecond)
			if !tt.FramePending() {
				t.Fatalf("phase %d should still be contracting 100ms after the run stopped", ph)
			}
			settled := false
			for i := 0; i < 12; i++ {
				tt.Advance(40 * time.Millisecond)
				if !tt.FramePending() {
					settled = true
					break
				}
			}
			if !settled {
				t.Fatalf("phase %d did not settle to 0 FPS within ~580ms of stopping", ph)
			}
		})
		t.Run("settled-mount-static-"+phName, func(t *testing.T) {
			tt := ui.NewTester(func(c *ui.Context) {
				ui.Box(c).Fill().Center().Children(func() {
					agentOrb(c, "mount-"+phName, "claude", ph, 34, true, agentOrbOpts{Dark: false}, ui.Element{}, 0, 0)
				})
			}, 100, 100)
			tt.Advance(40 * time.Millisecond)
			if tt.FramePending() {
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

	tt := ui.NewTester(s.view, 1420, 880)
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
	s.sessions[thID].expanded["work-hdr/run-ov"] = true
	tt.Frame()
	if err := tt.Click("展开其余 4 个子智能体"); err != nil {
		t.Fatalf("expected 6+ timeline overflow button after expanding work-hdr, got err: %v", err)
	}
	tt.Frame()
	if !s.sessions[thID].expanded["sub-more-sub-1"] {
		t.Fatal("clicking overflow toggle should expand all 8 subagents")
	}
	// Scroll timeline to bottom so "收起子智能体" clears the floating bottom composer, then collapse.
	s.sessions[thID].list.ScrollTo(999, ui.End)
	tt.Frame()
	if err := tt.Click("收起子智能体"); err != nil {
		t.Fatalf("expected collapse button after expanding overflow, got err: %v", err)
	}
	if s.sessions[thID].expanded["sub-more-sub-1"] {
		t.Fatal("clicking collapse button should collapse back to 4 visible subagents")
	}

	// 2. Open dedicated Subagent Side Panel via header/capsule toggle.
	s.subagentPanelOpen = true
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
	s.subagentPanelOpen = true
	s.narrowPage = 1
	tc := ui.NewTester(s.view, 580, 840)
	tc.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tc.Frame()
}

func TestThinkExecFormsAndStateMorph(t *testing.T) {
	// 1. 思考 and each tool activity phase resolve to their dedicated particle form for every agent,
	//    never echo the static logo mid-run, and re-form within 240–400ms.
	wantLoops := map[orbPhase]orbLoop{
		phaseThinking:   loopThink,
		phaseToolSearch: loopMeridian,
		phaseToolEdit:   loopShape,
		phaseToolTest:   loopSolve,
		phaseToolShell:  loopOrbitWork,
		phaseToolWeb:    loopListen,
	}
	for _, ag := range []string{"codex", "claude", "agy", "opencode"} {
		for ph, wantLoop := range wantLoops {
			pr := resolveOrbParams(ag, ph, domain.EffortDefault)
			if pr.Loop != wantLoop || pr.LogoMix != 0 {
				t.Fatalf("%s phase %d: want loop=%d without logo echo, got loop=%d logoMix=%.2f", ag, ph, wantLoop, pr.Loop, pr.LogoMix)
			}
		}
		for _, ph := range []orbPhase{phaseThinking, phaseToolSearch, phaseToolEdit, phaseToolTest, phaseToolShell, phaseToolWeb, phaseApproval, phaseStreaming} {
			if ms := resolveOrbParams(ag, ph, domain.EffortDefault).CrossMorphMs; ms < 240 || ms > 400 {
				t.Fatalf("%s phase %d: state morph %.0fms outside 240–400ms", ag, ph, ms)
			}
		}
	}

	// 2. Silhouettes differ clearly at 16px: 思考 has a filled core, while hollow perimeter/orbit
	//    tool forms (编辑 loopShape / 运行命令 loopOrbitWork) keep their center open.
	coreShare := func(ph orbPhase) float64 {
		var buf [maxOrbDots]orbDotFrame
		n := evalAgentOrbFrame(&buf, resolveOrbParams("codex", ph, domain.EffortDefault), 16, 1.7, 1.7, true, false, false, 0, 0, 0)
		in, vis := 0, 0
		for i := 0; i < n; i++ {
			if buf[i].a < 0.02 {
				continue
			}
			vis++
			if math.Hypot(float64(buf[i].nx), float64(buf[i].ny)) < 0.5 {
				in++
			}
		}
		if vis == 0 {
			return 0
		}
		return float64(in) / float64(vis)
	}
	think := coreShare(phaseThinking)
	edit := coreShare(phaseToolEdit)
	shell := coreShare(phaseToolShell)
	if !(think > 0.30 && edit < think && shell < think) {
		t.Fatalf("expected 思考 core share (%.2f) > 0.30 and > 编辑 (%.2f) & 命令 (%.2f)", think, edit, shell)
	}

	// 3. Rapid switches (思考 → 执行 → 审批 mid-morph) keep re-forming smoothly, then a stop
	//    contracts and drops to 0 FPS.
	cur := phaseThinking
	tt := ui.NewTester(func(c *ui.Context) {
		agentOrb(c, "morph-orb", "claude", cur, 34, true, agentOrbOpts{Dark: true}, ui.Element{}, 0, 0)
	}, 80, 80)
	tt.Advance(200 * time.Millisecond)
	for _, ph := range []orbPhase{phaseToolShell, phaseApproval, phaseThinking} {
		cur = ph
		tt.Frame()
		tt.Advance(120 * time.Millisecond) // redirect before the 320ms morph ends
		if !tt.FramePending() {
			t.Fatalf("orb stopped animating after redirect to phase %d", ph)
		}
	}
	cur = phaseDone
	tt.Frame()
	stopped := false
	for i := 0; i < 15; i++ {
		tt.Advance(40 * time.Millisecond)
		if !tt.FramePending() {
			stopped = true
			break
		}
	}
	if !stopped {
		t.Fatal("orb did not reach 0 FPS after stopping")
	}

	// 4. ReduceMotion switches states directly: no morph frames.
	rmCur := phaseThinking
	rm := ui.NewTester(func(c *ui.Context) {
		agentOrb(c, "rm-morph", "codex", rmCur, 34, true, agentOrbOpts{Dark: true, ReduceMotion: true}, ui.Element{}, 0, 0)
	}, 80, 80)
	rm.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	rm.Advance(100 * time.Millisecond)
	rmCur = phaseToolShell
	rm.Frame()
	rm.Advance(20 * time.Millisecond)
	if rm.FramePending() {
		t.Fatal("ReduceMotion state switch must be immediate (0 FPS)")
	}
}

func TestMessageArrivalMotionOnlyForLiveReplies(t *testing.T) {
	s := &desktop{}
	var histK, liveK float32
	var histLive, liveSeen bool
	streaming := true
	tt := ui.NewTester(func(c *ui.Context) {
		histK, histLive = s.messageAppear(c, "hist-1", false, false)
		liveK, liveSeen = s.messageAppear(c, "live-1", streaming, false)
	}, 40, 40)
	tt.Frame()
	if histK != 1 || histLive {
		t.Fatalf("history message must render static at once, got k=%.2f live=%v", histK, histLive)
	}
	if !(liveK < 0.5) || !liveSeen {
		t.Fatalf("new streaming message should start its arrival, got k=%.2f", liveK)
	}
	tt.Advance(120 * time.Millisecond)
	if !(liveK > 0.3 && liveK < 1) {
		t.Fatalf("arrival should be mid-way at 120ms, got %.2f", liveK)
	}
	tt.Advance(200 * time.Millisecond)
	if liveK != 1 {
		t.Fatalf("arrival should finish within 240ms, got %.2f", liveK)
	}
	streaming = false
	tt.Frame()
	tt.Advance(20 * time.Millisecond)
	if tt.FramePending() {
		t.Fatal("arrival motion must return to 0 FPS once finished")
	}
	if liveK != 1 {
		t.Fatal("finished message must not replay its arrival")
	}
	var rmK float32
	rmT := ui.NewTester(func(c *ui.Context) { rmK, _ = s.messageAppear(c, "live-rm", true, true) }, 40, 40)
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
	tt := ui.NewTester(s.view, 1180, 680)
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
