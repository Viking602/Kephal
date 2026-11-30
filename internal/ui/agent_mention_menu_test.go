package ui

import (
	"testing"
	"time"

	"vortex/internal/app"
	"vortex/internal/domain"

	"github.com/egoist/mygo/ui"
)

func TestDetectInlineAgentMentionTrigger(t *testing.T) {
	cases := []struct {
		name      string
		draft     string
		wantStage agentMentionStage
		wantAgent string
		wantModel string
		wantQuery string
	}{
		{"bare_at", "@", agentMentionAgent, "", "", ""},
		{"agent_prefix", "@co", agentMentionAgent, "", "", "co"},
		{"cjk_prefix", "让@cl", agentMentionAgent, "", "", "cl"},
		{"model_stage_empty", "@codex/", agentMentionModel, "codex", "", ""},
		{"model_stage_query", "@codex/astra", agentMentionModel, "codex", "", "astra"},
		{"effort_stage_direct", "@codex:", agentMentionEffort, "codex", "", ""},
		{"effort_stage_direct_query", "@codex:hi", agentMentionEffort, "codex", "", "hi"},
		{"effort_stage_after_model", "@codex/gpt-6.2-astra:xh", agentMentionEffort, "codex", "gpt-6.2-astra", "xh"},
		{"effort_stage_cjk", "@claude/opus:最", agentMentionEffort, "claude", "opus", "最"},
		{"email_ignored", "dev@codex", agentMentionNone, "", "", ""},
		{"npm_scope_ignored", "npm:@pi/pkg", agentMentionNone, "", "", ""},
		{"slash_cmd_ignored", "/model", agentMentionNone, "", "", ""},
		{"after_space_closed", "@codex review", agentMentionNone, "", "", ""},
		{"colon_sentence_ignored", "@codex:帮我查下", agentMentionNone, "", "", ""},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := detectInlineAgentMentionTrigger(tc.draft)
			if got.stage != tc.wantStage || got.agentID != tc.wantAgent || got.modelID != tc.wantModel || got.query != tc.wantQuery {
				t.Fatalf("detectInlineAgentMentionTrigger(%q) = %+v, want stage=%v agent=%q model=%q query=%q",
					tc.draft, got, tc.wantStage, tc.wantAgent, tc.wantModel, tc.wantQuery)
			}
		})
	}
}

func TestAgentMentionMenuFlowAndMessageBadges(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "dark"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil

	threadID := s.selected // thr-1 (codex)
	runID := "run-mention-demo"
	s.snapshot.Runs = []domain.Run{
		{
			ID:         runID,
			ThreadID:   threadID,
			Kind:       "agent",
			State:      domain.Completed,
			CreatedAt:  now.Add(-20 * time.Second),
			StartedAt:  now.Add(-18 * time.Second),
			FinishedAt: now.Add(-5 * time.Second),
		},
	}
	v := s.session(threadID)
	v.history = []domain.Entry{
		{
			Seq:    1,
			ID:     "e-in-mention",
			RunID:  runID,
			Kind:   "input",
			Title:  "User",
			Text:   "请帮我审计认证代码",
			Status: "completed",
			Delegations: []domain.AgentMention{
				{Agent: "claude", Model: "opus", Effort: domain.EffortMax},
			},
		},
		{
			Seq:    2,
			ID:     "e-asst-mention",
			RunID:  runID,
			Kind:   "assistant",
			Title:  "Codex",
			Text:   "已通过 Claude 完成审核。",
			Status: "completed",
		},
	}

	tester := ui.NewTester(s.view, 1280, 820)
	tester.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	settle := func() {
		tester.Frame()
		for elapsed := time.Duration(0); tester.FramePending() && elapsed < composerMarqueeSweepDuration+500*time.Millisecond; elapsed += 16 * time.Millisecond {
			tester.Advance(16 * time.Millisecond)
		}
		if tester.FramePending() {
			t.Fatal("UI did not settle to 0 FPS at idle")
		}
	}

	// 1. Sent user message with structured Delegations shows clean badge without duplicate inline text.
	settle()
	if !tester.HasText("Claude · Claude Opus 5.5 · max") {
		t.Fatalf("expected user bubble badge 'Claude · Claude Opus 5.5 · max', texts=%v", tester.Texts())
	}

	// 2. Typing "@" opens Stage 1 menu; clicking @claude strips "@" from draft and attaches chip.
	v.draft = "@"
	settle()
	if !tester.HasText("@ 委托子代理") || !tester.HasText("@codex · Codex") || !tester.HasText("@claude · Claude Code") {
		t.Fatalf("expected Stage 1 @agent delegation menu, texts=%v", tester.Texts())
	}
	claudeBtn, ok := tester.AccessByRole(ui.RoleButton, "@claude")
	if !ok {
		t.Fatalf("expected clickable @claude row, texts=%v", tester.Texts())
	}
	tester.ClickAt(claudeBtn.Bounds.X+claudeBtn.Bounds.W/2, claudeBtn.Bounds.Y+claudeBtn.Bounds.H/2)
	settle()
	if v.draft != "" {
		t.Fatalf("expected empty draft after attaching @claude chip (zero duplicate text), got %q", v.draft)
	}
	if len(v.delegations) != 1 || v.delegations[0].Agent != "claude" {
		t.Fatalf("expected v.delegations=[claude], got %+v", v.delegations)
	}
	if tester.HasText("↑↓ 选择 · Enter 确认 · Tab 选模型/深度 · Esc 关闭") {
		t.Fatal("expected @ menu to close after choosing @claude")
	}

	// 3. Click delegation chip -> opens inline config popover; pick Model + Thinking depth + Read-only.
	chipCfgBtn, ok := tester.AccessByRole(ui.RoleButton, "Claude Code · 配置子代理")
	if !ok {
		t.Fatalf("expected clickable delegation chip config button, texts=%v", tester.Texts())
	}
	tester.ClickAt(chipCfgBtn.Bounds.X+chipCfgBtn.Bounds.W/2, chipCfgBtn.Bounds.Y+chipCfgBtn.Bounds.H/2)
	settle()

	opusBtn, ok := tester.AccessByRole(ui.RoleButton, "Claude Opus 5.5")
	if !ok {
		t.Fatalf("expected Claude Opus 5.5 inside chip popover, texts=%v", tester.Texts())
	}
	tester.ClickAt(opusBtn.Bounds.X+opusBtn.Bounds.W/2, opusBtn.Bounds.Y+opusBtn.Bounds.H/2)
	settle()

	maxBtn, ok := tester.AccessByRole(ui.RoleButton, "max")
	if !ok {
		t.Fatalf("expected max effort pill inside chip popover, texts=%v", tester.Texts())
	}
	tester.ClickAt(maxBtn.Bounds.X+maxBtn.Bounds.W/2, maxBtn.Bounds.Y+maxBtn.Bounds.H/2)
	settle()

	roBtn, ok := tester.AccessByRole(ui.RoleButton, "只读")
	if !ok {
		t.Fatalf("expected 只读 mode toggle inside chip popover, texts=%v", tester.Texts())
	}
	tester.ClickAt(roBtn.Bounds.X+roBtn.Bounds.W/2, roBtn.Bounds.Y+roBtn.Bounds.H/2)
	settle()

	if v.delegations[0].Model != "opus" || v.delegations[0].Effort != domain.EffortMax ||
		v.delegations[0].ReadOnly == nil || !*v.delegations[0].ReadOnly {
		t.Fatalf("expected updated delegation {claude, opus, max, ro=true}, got %+v", v.delegations[0])
	}

	// Close popover by clicking outside (on composer input or top edge), then remove Claude chip cleanly.
	rmBtn, ok := tester.AccessByRole(ui.RoleButton, "移除子代理指令")
	if !ok {
		t.Fatalf("expected remove chip button, texts=%v", tester.Texts())
	}
	tester.ClickAt(rmBtn.Bounds.X+rmBtn.Bounds.W/2, rmBtn.Bounds.Y+rmBtn.Bounds.H/2)
	settle()
	if len(v.delegations) != 0 {
		t.Fatalf("expected delegations cleared after clicking remove, got %+v", v.delegations)
	}

	// 4. Drill down from inline "帮我审查 @codex": Tab -> Model -> Tab -> high -> strips token & keeps "帮我审查"
	v.draft = "帮我审查 @codex"
	settle()
	modelDrill, ok := tester.AccessByRole(ui.RoleButton, "@codex · 选择模型")
	if !ok {
		t.Fatalf("expected model drill button for @codex, texts=%v", tester.Texts())
	}
	tester.ClickAt(modelDrill.Bounds.X+modelDrill.Bounds.W/2, modelDrill.Bounds.Y+modelDrill.Bounds.H/2)
	settle()
	if v.draft != "帮我审查 @codex/" {
		t.Fatalf("expected draft '帮我审查 @codex/' after drilling into models, got %q", v.draft)
	}

	effDrill, ok := tester.AccessByRole(ui.RoleButton, "gpt-6.2-astra · 选择深度")
	if !ok {
		t.Fatalf("expected effort drill button for gpt-6.2-astra, texts=%v", tester.Texts())
	}
	tester.ClickAt(effDrill.Bounds.X+effDrill.Bounds.W/2, effDrill.Bounds.Y+effDrill.Bounds.H/2)
	settle()
	if v.draft != "帮我审查 @codex/gpt-6.2-astra:" {
		t.Fatalf("expected draft '帮我审查 @codex/gpt-6.2-astra:' after drilling into effort, got %q", v.draft)
	}

	highBtn, ok := tester.AccessByRole(ui.RoleButton, "high")
	if !ok {
		t.Fatalf("expected high effort row in Stage 3 menu, texts=%v", tester.Texts())
	}
	tester.ClickAt(highBtn.Bounds.X+highBtn.Bounds.W/2, highBtn.Bounds.Y+highBtn.Bounds.H/2)
	settle()
	if v.draft != "帮我审查" {
		t.Fatalf("expected trigger stripped leaving clean draft '帮我审查', got %q", v.draft)
	}
	if len(v.delegations) != 1 || v.delegations[0].Agent != "codex" || v.delegations[0].Model != "gpt-6.2-astra" || v.delegations[0].Effort != domain.EffortHigh {
		t.Fatalf("expected structured delegation {codex, gpt-6.2-astra, high}, got %+v", v.delegations)
	}
	if !tester.HasText("GPT-6.2-Astra · high") {
		t.Fatalf("expected delegation chip summary 'GPT-6.2-Astra · high', texts=%v", tester.Texts())
	}

	// 5. Sending message transfers Delegations onto queued run & clears composer delegations.
	s.send(threadID)
	settle()
	if len(v.delegations) != 0 {
		t.Fatalf("expected composer delegations cleared after send, got %+v", v.delegations)
	}
	if len(s.snapshot.Runs) == 0 || len(s.snapshot.Runs[0].Delegations) != 1 ||
		s.snapshot.Runs[0].Delegations[0].Agent != "codex" || s.snapshot.Runs[0].Delegations[0].Model != "gpt-6.2-astra" {
		t.Fatalf("expected queued run to carry Delegations, got %+v", s.snapshot.Runs[0])
	}
	if !tester.HasText("Codex · GPT-6.2-Astra · high") {
		t.Fatalf("expected queued/launching user bubble to display clean delegation badge, texts=%v", tester.Texts())
	}

	// 6. Manual inline "@codex review" typed without popup must NOT create duplicate chip above textarea.
	v.draft = "@codex review"
	settle()
	if len(v.delegations) != 0 {
		t.Fatalf("expected manual inline text not to auto-attach duplicate chip, got %+v", v.delegations)
	}
	if _, found := tester.AccessByRole(ui.RoleButton, "移除子代理指令"); found {
		t.Fatal("manual inline '@codex review' must not spawn duplicate remove chip")
	}

	// 7. New-session canvas also opens "@" delegation menu.
	s.openNew()
	s.newDraft = "@"
	settle()
	if !tester.HasText("@ 委托子代理") || !tester.HasText("@codex · Codex") {
		t.Fatalf("expected @ menu on new-session canvas, texts=%v", tester.Texts())
	}
}

func TestAgentMentionStabilitySteerAndDraftHydration(t *testing.T) {
	now := time.Now().UTC()
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "dark"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil

	threadID := s.selected // thr-1 (codex)
	s.snapshot.Runs = []domain.Run{
		{
			ID:         "run-idle-0",
			ThreadID:   threadID,
			Kind:       "agent",
			State:      domain.Completed,
			CreatedAt:  now.Add(-20 * time.Second),
			StartedAt:  now.Add(-18 * time.Second),
			FinishedAt: now.Add(-5 * time.Second),
		},
	}
	roTrue := true
	roFalse := false
	for i := range s.snapshot.Threads {
		if s.snapshot.Threads[i].ID == threadID {
			s.snapshot.Threads[i].Draft = "draft text"
			s.snapshot.Threads[i].DraftDelegations = []domain.AgentMention{
				{Agent: "codex", Model: "gpt-6.2-astra", ReadOnly: &roTrue},
			}
			break
		}
	}

	tester := ui.NewTester(s.view, 1280, 820)
	tester.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	settle := func() {
		tester.Frame()
		for elapsed := time.Duration(0); tester.FramePending() && elapsed < composerMarqueeSweepDuration+500*time.Millisecond; elapsed += 16 * time.Millisecond {
			tester.Advance(16 * time.Millisecond)
		}
		if tester.FramePending() {
			t.Fatal("UI did not settle to 0 FPS at idle")
		}
	}

	// 1. Draft & DraftDelegations hydrate from thread snapshot via useSnapshot.
	v := s.session(threadID)
	v.loadedDraft = false
	s.useSnapshot(threadID, s.snapshot)
	settle()
	if v.draft != "draft text" || len(v.delegations) != 1 || v.delegations[0].Agent != "codex" || v.delegations[0].ReadOnly == nil || !*v.delegations[0].ReadOnly {
		t.Fatalf("expected Draft & DraftDelegations hydrated, draft=%q dels=%+v", v.draft, v.delegations)
	}

	// 2. Duplicate check distinguishes ReadOnly flags; stable chip ID survives removing an earlier chip.
	if !s.addComposerDelegation(&v.delegations, domain.AgentMention{Agent: "codex", Model: "gpt-6.2-astra", ReadOnly: &roFalse}) {
		t.Fatal("expected distinct ReadOnly flag delegation to be added")
	}
	if !s.addComposerDelegation(&v.delegations, domain.AgentMention{Agent: "claude", Model: "opus", Effort: domain.EffortMax}) {
		t.Fatal("expected claude delegation to be added")
	}
	if len(v.delegations) != 3 {
		t.Fatalf("expected 3 delegations, got %+v", v.delegations)
	}
	secondID := v.delegations[1].ID
	thirdID := v.delegations[2].ID
	if secondID == "" || thirdID == "" || secondID == thirdID {
		t.Fatalf("expected distinct non-empty stable delegation IDs, got %+v", v.delegations)
	}
	v.agentMentionMenu.chipOpenPtr("sess-" + threadID + "-del-" + thirdID)
	*v.agentMentionMenu.chipOpenPtr("sess-" + threadID + "-del-" + thirdID) = true
	settle()

	// Remove first chip; third chip remains tracked by ID and can toggle Read-only cleanly.
	v.delegations = v.delegations[1:]
	settle()
	roBtn, ok := tester.AccessByRole(ui.RoleButton, "只读")
	if !ok {
		t.Fatalf("expected Claude popover still open after removing earlier chip, texts=%v", tester.Texts())
	}
	tester.ClickAt(roBtn.Bounds.X+roBtn.Bounds.W/2, roBtn.Bounds.Y+roBtn.Bounds.H/2)
	settle()
	idx := findDelegationByID(v.delegations, thirdID)
	if idx < 0 || v.delegations[idx].ReadOnly == nil || !*v.delegations[idx].ReadOnly {
		t.Fatalf("expected Claude chip updated via stable ID after earlier removal, got %+v", v.delegations)
	}

	// 3. Running Codex turn disables Steer ("引导") whenever composer carries Delegations,
	//    and demo promoteQueued refuses steer promotion for delegated runs.
	s.snapshot.Runs = []domain.Run{
		{ID: "run-live-1", ThreadID: threadID, Kind: "agent", State: domain.Running, CreatedAt: now, StartedAt: now},
	}
	v.draft = "check this"
	tester.Frame()
	if _, hasSteer := tester.AccessByRole(ui.RoleButton, "引导"); hasSteer {
		t.Fatal("expected Steer button hidden when composer has structured delegations")
	}
	s.send(threadID)
	tester.Frame()
	if len(v.delegations) != 0 {
		t.Fatalf("expected delegations cleared after queue send, got %+v", v.delegations)
	}
	queued := s.queuedAgentRuns(threadID)
	if len(queued) != 1 || len(queued[0].Delegations) == 0 {
		t.Fatalf("expected queued run with Delegations, got %+v", queued)
	}

	// Editing queued run with Delegations permits empty text.
	s.startEditQueued(v, queued[0])
	v.editingQueueDraft = ""
	s.saveEditQueued(v)
	tester.Frame()
	queuedAfter := s.queuedAgentRuns(threadID)
	if len(queuedAfter) != 1 || queuedAfter[0].Input != "" {
		t.Fatalf("expected queued delegated run to accept empty text edit, got %+v", queuedAfter)
	}

	// Demo promoteQueued must NOT steer-promote a delegated run into history.
	histLenBefore := len(v.history)
	for i := range s.snapshot.Threads {
		if s.snapshot.Threads[i].ID == threadID {
			thread := s.snapshot.Threads[i]
			active, _ := s.active(threadID)
			s.promoteQueued(thread, queuedAfter[0], app.QueuePromotionFor(queuedAfter[0], thread, active))
			break
		}
	}
	if len(v.history) != histLenBefore {
		t.Fatalf("delegated queued run must not promote to mid-turn steer in demo mode")
	}

	// 4. Keyboard Tab in composer syncs TextKey text without stale token.
	s.snapshot.Runs = []domain.Run{
		{ID: "run-idle-0", ThreadID: threadID, Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-20 * time.Second), StartedAt: now.Add(-18 * time.Second), FinishedAt: now.Add(-5 * time.Second)},
	}
	v.draft = ""
	settle()
	msgAcc, ok := tester.Access("消息")
	if !ok {
		t.Fatalf("focus composer failed: access '消息' not found")
	}
	tester.ClickAt(msgAcc.Bounds.X+msgAcc.Bounds.W/2, msgAcc.Bounds.Y+msgAcc.Bounds.H/2)
	settle()
	tester.Type("@co")
	settle()
	tester.Key(0, ui.KeyTab)
	settle()
	if v.draft != "@codex/" {
		t.Fatalf("expected Tab drill to produce '@codex/', got %q", v.draft)
	}
	// Selecting model with Enter strips @codex/ and syncs key text so subsequent typing stays clean.
	tester.Type("gpt-6.2-astra")
	settle()
	tester.Key(0, ui.KeyEnter)
	settle()
	tester.Type("hello")
	settle()
	if v.draft != "hello" {
		t.Fatalf("expected clean live widget text after Enter synced TextKey, got %q", v.draft)
	}
}
