package ui

import (
	"bytes"
	"math"
	"testing"
	"time"

	"kephal/internal/domain"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func TestRunningToolStepSmoothSettleAndZeroIconJump(t *testing.T) {
	now := time.Date(2026, 4, 15, 10, 0, 0, 0, time.UTC)
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	thID := s.selected
	runID := "run-step-settle"
	s.snapshot.Runs = []domain.Run{{
		ID:        runID,
		ThreadID:  thID,
		Kind:      "agent",
		State:     domain.Running,
		CreatedAt: now.Add(-15 * time.Second),
		StartedAt: now.Add(-15 * time.Second),
	}}
	v := s.session(thID)
	v.history = []domain.Entry{
		{Seq: 1, ID: "ws/in", RunID: runID, Kind: "input", Title: "User", Text: "查询 opencode go oauth 认证方式"},
		{Seq: 2, ID: "ws/1", RunID: runID, Kind: "tool", Title: "search_web", Status: "completed",
			StartedAt: now.Add(-14 * time.Second), EndedAt: now.Add(-9700 * time.Millisecond),
			Text: `{"query":"\"anomalyco/opencode\" \"opencode go\" oauth"}`},
		{Seq: 3, ID: "ws/2", RunID: runID, Kind: "tool", Title: "search_web", Status: "completed",
			StartedAt: now.Add(-9 * time.Second), EndedAt: now.Add(-5900 * time.Millisecond),
			Text: `{"query":"\"opencode\" \"go\" oauth login device"}`},
		{Seq: 4, ID: "ws/3", RunID: runID, Kind: "tool", Title: "search_web", Status: "inProgress",
			StartedAt: now.Add(-500 * time.Millisecond),
			Text:      `{"query":"\"opencode\" \"opencode-go\" oauth OR auth"}`},
	}
	v.setExpanded(workSegmentKey(runID, 0), true)

	tt, c := newTesterWithContext(s.view, 1180, 760, ui.TesterOptions{Now: now})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(64 * time.Millisecond)

	settledVerbRect, okSettledVerb := tt.Find("搜索网页")
	liveVerbRect, okLiveVerb := tt.Find("正在搜索网页")
	liveQueryRect, okLiveQuery := tt.Find(`"opencode" "opencode-go" oauth OR auth`)
	if !okSettledVerb || !okLiveVerb || !okLiveQuery {
		t.Fatalf("expected settled + running web search steps visible, texts=%v", tt.Texts())
	}
	// Unified 20x20 icon slot guarantees zero 2px horizontal jump between running and settled rows.
	if dx := math.Abs(float64(settledVerbRect.X - liveVerbRect.X)); dx > 0.5 {
		t.Fatalf("expected running and settled step verbs to share exact X column (20x20 icon slot), settled.X=%.1f live.X=%.1f",
			settledVerbRect.X, liveVerbRect.X)
	}
	if _, okSnap := v.liveStepSnap["step/ws/3"]; !okSnap {
		t.Fatalf("expected liveStepSnap recorded while ws/3 is running, keys=%v", v.liveStepSnap)
	}

	// Step 3 completes (4.1s): must enter smooth 280ms settle animation instead of snapping in 1 frame.
	c.Post(func() {
		v.history[3].Status = "completed"
		v.history[3].StartedAt = c.Now().Add(-4100 * time.Millisecond)
		v.history[3].EndedAt = c.Now()
		syncTraceHistory(s, v)
	})
	tt.Frame()
	tt.Advance(80 * time.Millisecond)

	if v.stepSettleAnims["step/ws/3"] == nil {
		t.Fatalf("expected active stepSettleAnim for ws/3 at 80ms, active=%v", v.stepSettleAnims)
	}
	midQueryRect, okMidQuery := tt.Find(`"opencode" "opencode-go" oauth OR auth`)
	if !okMidQuery {
		t.Fatalf("missing ws/3 query mid-settle, texts=%v", tt.Texts())
	}
	// Query must still be gliding smoothly leftward mid-settle (not teleported in 1 frame).
	if !(midQueryRect.X < liveQueryRect.X-0.5) {
		t.Fatalf("expected ws/3 query to start gliding leftward by 80ms: live.X=%.1f mid.X=%.1f", liveQueryRect.X, midQueryRect.X)
	}

	tt.Advance(320 * time.Millisecond)
	if v.stepSettleAnims["step/ws/3"] != nil {
		t.Fatalf("expected stepSettleAnim for ws/3 to finish and clean up after 400ms")
	}
	settledQueryRect, okSettledQuery := tt.Find(`"opencode" "opencode-go" oauth OR auth`)
	if !okSettledQuery {
		t.Fatalf("missing ws/3 query after settle, texts=%v", tt.Texts())
	}
	if !(settledQueryRect.X < midQueryRect.X && midQueryRect.X < liveQueryRect.X) {
		t.Fatalf("expected ws/3 query to glide smoothly leftward during settle (settled=%.1f < mid=%.1f < live=%.1f)",
			settledQueryRect.X, midQueryRect.X, liveQueryRect.X)
	}
	if !tt.HasText("4.1s") {
		t.Fatalf("expected settled duration '4.1s' visible after settle, texts=%v", tt.Texts())
	}
}

func TestRunningReadEditCommandStepsSmoothSettle(t *testing.T) {
	now := time.Date(2026, 4, 15, 10, 5, 0, 0, time.UTC)
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.snapshot.Runs = []domain.Run{{
		ID: "r1", ThreadID: s.selected, Kind: "agent", State: domain.Running,
		CreatedAt: now.Add(-5 * time.Second), StartedAt: now.Add(-5 * time.Second),
	}}
	v := s.session(s.selected)

	readRow := ui.NewSignalFunc(timelineRow{
		kind: timelineRowToolStep, key: "step-read", runID: "r1",
		tools: []domain.Entry{{
			ID: "t-read", RunID: "r1", Kind: "tool", Title: "read_file", Status: "inProgress",
			StartedAt: now.Add(-1500 * time.Millisecond),
			Text:      `{"Path":"internal/ui/trace_steps.go"}`,
		}},
	}, nil)
	editRow := ui.NewSignalFunc(timelineRow{
		kind: timelineRowToolStep, key: "step-edit", runID: "r1",
		tools: []domain.Entry{{
			ID: "t-edit", RunID: "r1", Kind: "tool", Title: "edit_file", Status: "inProgress",
			StartedAt: now.Add(-1500 * time.Millisecond),
			Text:      `{"Path":"internal/ui/trace_steps.go"}`,
		}},
	}, nil)
	cmdRow := ui.NewSignalFunc(timelineRow{
		kind: timelineRowToolStep, key: "step-cmd", runID: "r1",
		tools: []domain.Entry{{
			ID: "t-cmd", RunID: "r1", Kind: "tool", Title: "Shell · go test", Status: "inProgress",
			StartedAt: now.Add(-2 * time.Second),
			Text:      "go test ./internal/ui",
		}},
	}, nil)

	tt, c := newTesterWithContext(func() {
		_, p := s.applyTheme()
		ui.Column().Style(style.Width(style.Fill), style.Padding(12), style.Gap(4)).Children(func() {
			ui.Dynamic(func() {
				r := readRow.Get()
				s.v1StepRow(p, v, &r)
			})
			ui.Dynamic(func() {
				r := editRow.Get()
				s.v1StepRow(p, v, &r)
			})
			ui.Dynamic(func() {
				r := cmdRow.Get()
				s.v1StepRow(p, v, &r)
			})
		})
	}, 640, 220, ui.TesterOptions{Now: now})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(64 * time.Millisecond)

	if len(v.liveStepSnap) != 3 {
		t.Fatalf("expected 3 running step snapshots recorded, got %d", len(v.liveStepSnap))
	}
	if !v.liveStepSnap["step/t-cmd"].hadDuration {
		t.Fatalf("expected running command >=1s to record hadDuration=true")
	}

	c.Post(func() {
		r1 := readRow.Peek()
		r1.tools = []domain.Entry{{
			ID: "t-read", RunID: "r1", Kind: "tool", Title: "read_file", Status: "completed",
			StartedAt: now.Add(-1500 * time.Millisecond), EndedAt: c.Now(),
			Text: `{"Path":"internal/ui/trace_steps.go"}`,
		}}
		readRow.Set(r1)

		r2 := editRow.Peek()
		r2.tools = []domain.Entry{{
			ID: "t-edit", RunID: "r1", Kind: "tool", Title: "edit_file", Status: "completed",
			StartedAt: now.Add(-1500 * time.Millisecond), EndedAt: c.Now(),
			Text: `{"Path":"internal/ui/trace_steps.go"}` + "\n@@ -1,2 +1,4 @@\n+a\n+b\n",
		}}
		editRow.Set(r2)

		r3 := cmdRow.Peek()
		r3.tools = []domain.Entry{{
			ID: "t-cmd", RunID: "r1", Kind: "tool", Title: "Shell · go test", Status: "interrupted",
			StartedAt: now.Add(-2 * time.Second), EndedAt: c.Now(),
			Text: "go test ./internal/ui",
		}}
		cmdRow.Set(r3)
	})
	tt.Frame()
	tt.Advance(90 * time.Millisecond)
	if len(v.stepSettleAnims) != 3 {
		t.Fatalf("expected all 3 steps actively settling at 90ms, got %d (%v)", len(v.stepSettleAnims), v.stepSettleAnims)
	}
	midImg := tt.Image()

	tt.Advance(320 * time.Millisecond)
	if len(v.stepSettleAnims) != 0 {
		t.Fatalf("expected all step settle animations to clean up cleanly, remaining=%d", len(v.stepSettleAnims))
	}
	settledImg := tt.Image()
	if bytes.Equal(midImg.Pix, settledImg.Pix) {
		t.Fatal("expected rendered pixels to evolve smoothly between mid-settle and settled states")
	}

	// Strictly 0 FPS once all settle animations complete.
	settledFrames := tt.Stats().Frames
	tt.Advance(500 * time.Millisecond)
	if tt.Stats().Frames != settledFrames {
		t.Fatalf("expected 0 FPS after steps settled, got +%d frames", tt.Stats().Frames-settledFrames)
	}
}

func TestExploreGroupSmoothSettleAndZeroIdleFPS(t *testing.T) {
	now := time.Date(2026, 4, 15, 10, 10, 0, 0, time.UTC)
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.snapshot.Runs = []domain.Run{{
		ID: "r-exp", ThreadID: s.selected, Kind: "agent", State: domain.Running,
		CreatedAt: now.Add(-5 * time.Second), StartedAt: now.Add(-5 * time.Second),
	}}
	v := s.session(s.selected)

	grpRow := ui.NewSignalFunc(timelineRow{
		kind: timelineRowToolGroup, key: "grp-exp", runID: "r-exp",
		tools: []domain.Entry{
			{ID: "e1", RunID: "r-exp", Kind: "tool", Title: "read_file", Status: "inProgress",
				StartedAt: now.Add(-2 * time.Second), Text: `{"Path":"a.go"}`},
			{ID: "e2", RunID: "r-exp", Kind: "tool", Title: "grep_search", Status: "inProgress",
				StartedAt: now.Add(-2 * time.Second), Text: `{"Query":"foo"}`},
		},
	}, nil)

	tt, c := newTesterWithContext(func() {
		_, p := s.applyTheme()
		ui.Box().Style(style.Width(style.Fill), style.Padding(12)).Children(func() {
			ui.Dynamic(func() {
				r := grpRow.Get()
				s.v1ExploreGroup(p, v, &r)
			})
		})
	}, 640, 100, ui.TesterOptions{Now: now})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(64 * time.Millisecond)

	liveCounts, okLive := tt.Find("1 个文件 · 1 次搜索")
	if !okLive {
		t.Fatalf("expected running explore counts visible, texts=%v", tt.Texts())
	}
	if !tt.HasText("并行 2") {
		t.Fatalf("expected running parallel badge visible, texts=%v", tt.Texts())
	}

	c.Post(func() {
		r := grpRow.Peek()
		r.tools = []domain.Entry{
			{ID: "e1", RunID: "r-exp", Kind: "tool", Title: "read_file", Status: "completed",
				StartedAt: now.Add(-2 * time.Second), EndedAt: c.Now(), Text: `{"Path":"a.go"}`},
			{ID: "e2", RunID: "r-exp", Kind: "tool", Title: "grep_search", Status: "completed",
				StartedAt: now.Add(-2 * time.Second), EndedAt: c.Now(), Text: `{"Query":"foo"}`},
		}
		r.toolSummary = nil
		grpRow.Set(r)
	})
	tt.Frame()
	tt.Advance(80 * time.Millisecond)
	if v.stepSettleAnims["explore/grp-exp/group"] == nil {
		t.Fatalf("expected explore group settle animation active at 80ms")
	}
	midCounts, okMid := tt.Find("1 个文件 · 1 次搜索")
	if !okMid {
		t.Fatalf("missing explore counts mid-settle")
	}

	tt.Advance(320 * time.Millisecond)
	if len(v.stepSettleAnims) != 0 {
		t.Fatalf("expected explore group settle animation to clean up, remaining=%d", len(v.stepSettleAnims))
	}
	settledCounts, okSettled := tt.Find("1 个文件 · 1 次搜索")
	if !okSettled {
		t.Fatalf("missing explore counts after settle")
	}
	if !(settledCounts.X < midCounts.X && midCounts.X < liveCounts.X) {
		t.Fatalf("expected explore counts to glide smoothly leftward (settled=%.1f < mid=%.1f < live=%.1f)",
			settledCounts.X, midCounts.X, liveCounts.X)
	}
	framesAtRest := tt.Stats().Frames
	tt.Advance(500 * time.Millisecond)
	if tt.Stats().Frames != framesAtRest {
		t.Fatalf("expected 0 FPS once explore group settled, got +%d frames", tt.Stats().Frames-framesAtRest)
	}
}

func TestSubagentCompactRowSmoothSettleAndZeroIdleFPS(t *testing.T) {
	now := time.Date(2026, 4, 15, 10, 15, 0, 0, time.UTC)
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	th, _ := s.current()
	v := s.session(th.ID)

	running := ui.NewSignal(true)
	tt, c := newTesterWithContext(func() {
		_, p := s.applyTheme()
		ui.Box().Style(style.Width(style.Fill), style.Padding(12)).Children(func() {
			ui.Dynamic(func() {
				isRun := running.Get()
				e := domain.Entry{
					ID:        "sub-1",
					RunID:     "r-sub",
					Kind:      "tool",
					Title:     "kephal:subagent",
					Status:    "inProgress",
					StartedAt: now.Add(-3 * time.Second),
				}
				if !isRun {
					e.Status = "completed"
					e.EndedAt = now
				}
				info := subagentInfo{
					Role:       "Codebase Researcher",
					IsRunning:  isRun,
					ChildCount: 4,
					StartedAt:  e.StartedAt,
					EndedAt:    e.EndedAt,
				}
				s.subagentCompactRow(p, th, e, info, now, false)
			})
		})
	}, 640, 96, ui.TesterOptions{Now: now})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(64 * time.Millisecond)

	if _, ok := v.liveStepSnap["sub/sub-1"]; !ok {
		t.Fatalf("expected subagent liveStepSnap recorded while running")
	}

	c.Post(func() { running.Set(false) })
	tt.Frame()
	tt.Advance(80 * time.Millisecond)
	if v.stepSettleAnims["sub/sub-1"] == nil {
		t.Fatalf("expected subagent settle animation active at 80ms")
	}
	midImg := tt.Image()

	tt.Advance(320 * time.Millisecond)
	if len(v.stepSettleAnims) != 0 {
		t.Fatalf("expected subagent settle animation to clean up, remaining=%d", len(v.stepSettleAnims))
	}
	settledImg := tt.Image()
	if bytes.Equal(midImg.Pix, settledImg.Pix) {
		t.Fatal("expected subagent avatar/status pixels to transition smoothly between mid-settle and settled")
	}

	framesAtRest := tt.Stats().Frames
	tt.Advance(500 * time.Millisecond)
	if tt.Stats().Frames != framesAtRest {
		t.Fatalf("expected 0 FPS once subagent row settled, got +%d frames", tt.Stats().Frames-framesAtRest)
	}
}

func TestReasoningBrainSmoothSettleAndIdleZeroFPS(t *testing.T) {
	now := time.Date(2026, 4, 15, 10, 20, 0, 0, time.UTC)
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	th, _ := s.current()
	v := s.session(th.ID)
	runID := "r-think"
	s.snapshot.Runs = []domain.Run{{
		ID: runID, ThreadID: th.ID, Kind: "agent", State: domain.Running,
		CreatedAt: now.Add(-5 * time.Second), StartedAt: now.Add(-5 * time.Second),
	}}
	v.history = []domain.Entry{{
		Seq: 1, ID: "th-1", RunID: runID, Kind: "reasoning", Title: "Thinking", Status: "inProgress",
		StartedAt: now.Add(-4 * time.Second),
		Text:      "**分析工具状态切换**\n检查图标和动词的过渡方式。",
	}}
	rowSig := ui.NewSignalFunc(timelineRow{
		kind: timelineRowEntry, key: "th-1", runID: runID, entry: v.history[0], isLive: true,
	}, nil)

	tt, c := newTesterWithContext(func() {
		s.applyTheme()
		ui.Box().Style(style.Width(style.Fill), style.Padding(12)).Children(func() {
			s.reasoningBlockReactive(func() domain.Thread { return th }, v, rowSig.Get, true)
		})
	}, 640, 220, ui.TesterOptions{Now: now})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	tt.Advance(64 * time.Millisecond)
	liveImg := tt.Image()

	c.Post(func() {
		v.history[0].Status = "completed"
		v.history[0].EndedAt = c.Now()
		s.snapshot.Runs[0].State = domain.Completed
		s.snapshot.Runs[0].FinishedAt = c.Now()
		s.runsRevision++
		bumpU64(s.rxInit().runsRev)
		syncTraceHistory(s, v)
		r := rowSig.Peek()
		r.entry = v.history[0]
		r.isLive = false
		rowSig.Set(r)
	})
	tt.Frame()
	tt.Advance(90 * time.Millisecond)
	midImg := tt.Image()
	if bytes.Equal(liveImg.Pix, midImg.Pix) {
		t.Fatal("expected reasoning header pixels to begin settling by 90ms")
	}

	tt.Advance(450 * time.Millisecond)
	settledImg := tt.Image()
	if bytes.Equal(midImg.Pix, settledImg.Pix) {
		t.Fatal("expected reasoning brain & label to continue settling smoothly from 90ms to rest")
	}

	framesAtRest := tt.Stats().Frames
	tt.Advance(500 * time.Millisecond)
	if tt.Stats().Frames != framesAtRest {
		t.Fatalf("expected 0 FPS after reasoning settled, got +%d frames", tt.Stats().Frames-framesAtRest)
	}
}

func TestHistoricalRowsAndReduceMotionZeroSettleOverhead(t *testing.T) {
	now := time.Date(2026, 4, 15, 10, 25, 0, 0, time.UTC)
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	th, _ := s.current()
	v := s.session(th.ID)

	// 1. Historical already-settled rows allocate ZERO settle animations and tick at 0 FPS.
	histStep := timelineRow{
		kind: timelineRowToolStep, key: "hist-step", runID: "r-hist",
		tools: []domain.Entry{{
			ID: "h1", RunID: "r-hist", Kind: "tool", Title: "search_web", Status: "completed",
			StartedAt: now.Add(-10 * time.Second), EndedAt: now.Add(-6 * time.Second),
			Text: `{"query":"already settled"}`,
		}},
	}
	histGroup := timelineRow{
		kind: timelineRowToolGroup, key: "hist-grp", runID: "r-hist",
		tools: []domain.Entry{{
			ID: "h2", RunID: "r-hist", Kind: "tool", Title: "read_file", Status: "completed",
			StartedAt: now.Add(-10 * time.Second), EndedAt: now.Add(-8 * time.Second),
			Text: `{"Path":"README.md"}`,
		}},
	}
	ttHist := ui.NewTesterWith(func() {
		_, p := s.applyTheme()
		ui.Column().Style(style.Width(style.Fill), style.Padding(12), style.Gap(4)).Children(func() {
			s.v1StepRow(p, v, &histStep)
			s.v1ExploreGroup(p, v, &histGroup)
			s.subagentCompactRow(p, th, domain.Entry{
				ID: "hsub", RunID: "r-hist", Kind: "tool", Title: "kephal:subagent", Status: "completed",
				StartedAt: now.Add(-10 * time.Second), EndedAt: now.Add(-7 * time.Second),
			}, subagentInfo{Role: "Worker", IsRunning: false}, now, false)
		})
	}, 640, 180, ui.TesterOptions{Now: now})
	ttHist.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	ttHist.Frame()
	if len(v.liveStepSnap) != 0 || len(v.stepSettleAnims) != 0 {
		t.Fatalf("expected 0 snapshots and 0 settle anims for historical rows, got snap=%d anim=%d", len(v.liveStepSnap), len(v.stepSettleAnims))
	}
	baseFrames := ttHist.Stats().Frames
	ttHist.Advance(500 * time.Millisecond)
	if ttHist.Stats().Frames != baseFrames {
		t.Fatalf("expected strictly 0 FPS for historical settled rows, got +%d frames", ttHist.Stats().Frames-baseFrames)
	}

	// 2. ReduceMotion skips running -> settled animations immediately at 0 FPS.
	s.snapshot.Runs = []domain.Run{{
		ID: "r-rm", ThreadID: "rm-thread", Kind: "agent", State: domain.Running,
		CreatedAt: now.Add(-5 * time.Second), StartedAt: now.Add(-5 * time.Second),
	}}
	vRM := s.session("rm-thread")
	rmRow := ui.NewSignalFunc(timelineRow{
		kind: timelineRowToolStep, key: "rm-step", runID: "r-rm",
		tools: []domain.Entry{{
			ID: "rm1", RunID: "r-rm", Kind: "tool", Title: "search_web", Status: "inProgress",
			StartedAt: now.Add(-2 * time.Second), Text: `{"query":"reduce motion"}`,
		}},
	}, nil)
	ttRM, cRM := newTesterWithContext(func() {
		_, p := s.applyTheme()
		ui.Box().Style(style.Width(style.Fill), style.Padding(12)).Children(func() {
			ui.Dynamic(func() {
				r := rmRow.Get()
				s.v1StepRow(p, vRM, &r)
			})
		})
	}, 640, 100, ui.TesterOptions{Now: now})
	ttRM.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	ttRM.Frame()
	cRM.Post(func() {
		r := rmRow.Peek()
		r.tools = []domain.Entry{{
			ID: "rm1", RunID: "r-rm", Kind: "tool", Title: "search_web", Status: "completed",
			StartedAt: now.Add(-2 * time.Second), EndedAt: cRM.Now(), Text: `{"query":"reduce motion"}`,
		}}
		rmRow.Set(r)
	})
	ttRM.Frame()
	if len(vRM.stepSettleAnims) != 0 {
		t.Fatalf("expected ReduceMotion to skip stepSettleAnim immediately, got %d", len(vRM.stepSettleAnims))
	}
	rmFrames := ttRM.Stats().Frames
	ttRM.Advance(500 * time.Millisecond)
	if ttRM.Stats().Frames != rmFrames {
		t.Fatalf("expected 0 FPS under ReduceMotion after settle, got +%d frames", ttRM.Stats().Frames-rmFrames)
	}
}
