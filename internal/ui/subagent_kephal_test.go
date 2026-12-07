package ui

import (
	"testing"
	"time"

	"kephal/internal/domain"

	"github.com/egoist/mygo/ui"
)

func TestKephalSubagentParsingDeduplicationAndToolClassify(t *testing.T) {
	now := time.Now().UTC()
	s := nebulaDemoDesktop("dark")
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.selected = s.snapshot.Threads[0].ID
	thID := s.selected
	runs := []domain.Run{
		{ID: "run-vx", ThreadID: thID, Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-5 * time.Second), StartedAt: now.Add(-5 * time.Second), FinishedAt: now},
	}
	s.snapshot.Runs = runs

	entries := []domain.Entry{
		{Seq: 1, ID: "in-1", RunID: "run-vx", Kind: "input", Title: "User", Text: "启动codex subagent 使用Astra 6.2 进行 review"},
		{Seq: 2, ID: "ls-1", RunID: "run-vx", Kind: "tool", Title: "kephal / list_agents", Status: "completed", Text: `{"agent":"codex"}`},
		// Raw MCP wrappers that MUST be hidden when vsub- exists and succeeded
		{Seq: 3, ID: "wrap-1", RunID: "run-vx", Kind: "tool", Title: "kephal / delegate_task", Status: "completed", Text: `{"agent":"codex","model":"Astra 6.2","effort":"high","prompt":"review"}`},
		{Seq: 4, ID: "wrap-2", RunID: "run-vx", Kind: "tool", Title: "mcp__kephal__delegate_task", Status: "completed", Text: `{"agent":"pi","model":"gpt-5.4","effort":"medium","prompt":"check"}`},
		{Seq: 5, ID: "wrap-3", RunID: "run-vx", Kind: "tool", Title: "call_mcp_tool", Status: "completed", Text: `{"ServerName":"kephal","ToolName":"delegate_task","Arguments":{"agent":"claude","model":"opus 4.6"}}`},
		{Seq: 6, ID: "wrap-4", RunID: "run-vx", Kind: "tool", Title: "kephal / subagent_wait", Status: "completed", Text: `{"subagent_id":"sub1"}`},
		// Canonical host entries
		{
			Seq: 7, ID: "run-vx/vsub-1", RunID: "run-vx", Kind: "tool", Title: "kephal:subagent", Status: "completed",
			StartedAt: now.Add(-4 * time.Second), EndedAt: now.Add(-1 * time.Second),
			Text: `{"subagentId":"sub1","executorAgent":"codex","model":"gpt-6.2-astra","modelName":"Astra 6.2","effort":"high","readOnly":true,"title":"Astra Review","prompt":"review repo","output":"Found 1 bug.","_stepCount":2,"_steps":[{"tool":"read_file","target":"app.go","status":"completed"},{"tool":"shell","target":"git diff","status":"completed"}]}`,
		},
		{
			Seq: 8, ID: "run-vx/vsub-2", RunID: "run-vx", Kind: "tool", Title: "kephal:subagent", Status: "completed",
			StartedAt: now.Add(-3 * time.Second), EndedAt: now.Add(-1 * time.Second),
			Text: `{"subagentId":"sub2","executorAgent":"pi","model":"gpt-5.4","modelName":"GPT-5.4","effort":"medium","readOnly":false,"title":"Pi Check","prompt":"verify"}`,
		},
		// Failed raw delegate_task MUST remain visible even when vsub- exists in the same run
		{Seq: 9, ID: "wrap-err", RunID: "run-vx", Kind: "tool", Title: "kephal / delegate_task", Status: "failed", Text: `{"agent":"codex","model":"Unknown Model"}`},
	}

	// 1. list_agents is a calm tool entry, NOT a subagent card
	if isSubagentToolEntry(entries[1]) {
		t.Fatal("kephal / list_agents must not be classified as a subagent card")
	}
	pt := s.classifyToolEntry(entries[1])
	if pt.Category != toolCatMCP || pt.Label == "" {
		t.Fatalf("expected MCP tool classification for list_agents, got %+v", pt)
	}
	agyList := domain.Entry{Kind: "tool", Title: "call_mcp_tool", Status: "completed", Text: `{"ServerName":"kephal","ToolName":"list_agents","Arguments":{"agent":"codex"}}`}
	if isSubagentToolEntry(agyList) {
		t.Fatal("AGY call_mcp_tool(kephal, list_agents) must not be a subagent card")
	}
	if agyPT := s.classifyToolEntry(agyList); agyPT.Category != toolCatMCP || agyPT.Object != "codex" {
		t.Fatalf("expected AGY list_agents MCP tool label, got %+v", agyPT)
	}

	// 2. collectSubagentsForRun deduplicates wrappers, preserves vsub-1, vsub-2, and failed wrap-err
	items, sats := s.collectSubagentsForRun(&sessionView{history: entries}, "run-vx", "agy")
	if len(items) != 3 || len(sats) != 3 {
		t.Fatalf("expected 3 subagent items (vsub-1, vsub-2, failed wrap-err), got %d", len(items))
	}
	if items[0].Info.ModelName != "Astra 6.2" || items[0].Info.Effort != "high" || !items[0].Info.ReadOnly || items[0].Spec.Executor != "codex" || items[0].Spec.Model != "Astra 6.2" {
		t.Fatalf("unexpected parsed vsub-1 info=%+v spec=%+v", items[0].Info, items[0].Spec)
	}
	if items[1].Spec.Executor != "pi" || !items[1].IsCross {
		t.Fatalf("unexpected parsed vsub-2 spec=%+v isCross=%v", items[1].Spec, items[1].IsCross)
	}
	if !items[2].Info.IsError || items[2].Info.Model != "Unknown Model" {
		t.Fatalf("expected failed delegate_task wrapper preserved, got %+v", items[2].Info)
	}

	// 3. Timeline rows keep list_agents & deduplicated subagent entries cleanly
	rows := s.buildTimelineRows(thID, entries)
	subCount := countSubagentsInRows(rows)
	if subCount != 3 {
		t.Fatalf("expected 3 subagents in timeline rows after wrapper dedup, got %d", subCount)
	}

	// 4. Legacy non-Kephal delegate_task (no vsub- in run) remains untouched
	legacy := []domain.Entry{
		{Seq: 1, ID: "leg-1", RunID: "run-leg", Kind: "tool", Title: "delegate_task", Status: "completed", Text: `{"executorAgent":"codex","model":"gpt-5.4","title":"Legacy"}`},
	}
	legItems, _ := s.collectSubagentsForRun(&sessionView{history: legacy}, "run-leg", "agy")
	if len(legItems) != 1 || legItems[0].Info.Role != "Legacy" {
		t.Fatalf("legacy non-Kephal delegate_task should remain intact, got %+v", legItems)
	}

	// 5. subagent_status without subagent_id or referencing another run's subagent must stay visible,
	//    while wrappers matching an entry in the same run (e.g. sub1) remain hidden.
	hostIdx := hostKephalSubagentsByRun(entries)
	statusAll := domain.Entry{Seq: 10, ID: "st-all", RunID: "run-vx", Kind: "tool", Title: "kephal / subagent_status", Status: "completed", Text: `{}`}
	statusOther := domain.Entry{Seq: 11, ID: "st-other", RunID: "run-vx", Kind: "tool", Title: "kephal / subagent_status", Status: "completed", Text: `{"subagent_id":"sub-other-turn"}`}
	statusSame := domain.Entry{Seq: 12, ID: "st-same", RunID: "run-vx", Kind: "tool", Title: "kephal / subagent_status", Status: "completed", Text: `{"subagent_id":"sub1"}`}
	waitOther := domain.Entry{Seq: 13, ID: "wt-other", RunID: "run-vx", Kind: "tool", Title: "kephal / subagent_wait", Status: "completed", Text: `{"subagent_id":"sub-other-turn"}`}
	if isHiddenKephalSubagentWrapper(statusAll, hostIdx) {
		t.Fatal("kephal / subagent_status without subagent_id must remain visible")
	}
	if isHiddenKephalSubagentWrapper(statusOther, hostIdx) {
		t.Fatal("kephal / subagent_status for another run's subagent must remain visible")
	}
	if !isHiddenKephalSubagentWrapper(statusSame, hostIdx) {
		t.Fatal("kephal / subagent_status matching same-run sub1 should be deduplicated")
	}
	if isHiddenKephalSubagentWrapper(waitOther, hostIdx) {
		t.Fatal("kephal / subagent_wait for another run's subagent must remain visible")
	}

	// 6. Render Subagent Panel across Spring Missive & Nebula (Dark/Light), verify 0 FPS idle settle,
	//    structured badges, multi-tab switcher, and accordion toggles.
	for _, tc := range []struct {
		name       string
		theme      string
		appearance string
	}{
		{"nebula-dark", "nebula", "dark"},
		{"nebula-light", "nebula", "light"},
		{"spring-light", "spring", "light"},
		{"spring-dark", "spring", "dark"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := nebulaDemoDesktop(tc.appearance)
			s.prefs.Theme = tc.theme
			s.prefs.Language = "zh-CN"
			s.snapshot.Threads[0].Runtime = "agy"
			s.snapshot.Runs = runs
			s.sessions[thID] = &sessionView{history: entries, expanded: map[string]bool{}}
			s.setSelected(thID)
			s.setSubagentPanelOpen(true)
			s.setSelectedSubagentID("run-vx/vsub-1")

			tt := ui.NewTester(s.view, 1420, 880)
			tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
			tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
			tt.Frame()
			for elapsed := time.Duration(0); tt.FrameRequested() && elapsed < 600*time.Millisecond; elapsed += 16 * time.Millisecond {
				tt.Advance(16 * time.Millisecond)
			}
			if tt.FrameRequested() {
				t.Fatalf("%s: expected settled subagent panel to reach 0 FPS at idle", tc.name)
			}

			for _, want := range []string{"Astra Review", "Astra 6.2 · high", "只读", "由 AGY 委派", s.tr("Done"), "1/3", "执行步骤", "委派任务"} {
				if !tt.HasText(want) {
					t.Fatalf("%s: expected %q in redesigned Subagent Panel, texts=%v", tc.name, want, tt.Texts())
				}
			}

			// Expand Execution Trace & Delegated Prompt accordions cleanly.
			if err := tt.Click("执行步骤 · 2 步"); err != nil {
				t.Fatalf("%s: click execution steps accordion: %v", tc.name, err)
			}
			if err := tt.Click("委派任务"); err != nil {
				t.Fatalf("%s: click task prompt accordion: %v", tc.name, err)
			}
			tt.Frame()
			for elapsed := time.Duration(0); tt.FrameRequested() && elapsed < 400*time.Millisecond; elapsed += 16 * time.Millisecond {
				tt.Advance(16 * time.Millisecond)
			}
			if !tt.HasText("读取 app.go") || !tt.HasText("review repo") {
				t.Fatalf("%s: expected expanded step & task prompt details, texts=%v", tc.name, tt.Texts())
			}

			// Switch to second subagent via tab switcher.
			if err := tt.Click("Pi Check"); err != nil {
				t.Fatalf("%s: click Pi Check tab: %v", tc.name, err)
			}
			tt.Frame()
			if s.selectedSubagentID != "run-vx/vsub-2" {
				t.Fatalf("%s: expected selectedSubagentID=run-vx/vsub-2, got %q", tc.name, s.selectedSubagentID)
			}
		})
	}
}

func TestLiveWorkBarShowsSubagentsFromEarlierSegment(t *testing.T) {
	now := time.Now().UTC()
	s := nebulaDemoDesktop("dark")
	s.prefs.Language = "en"
	s.snapshot.Approvals = nil
	thread := s.snapshot.Threads[0]
	s.selected = thread.ID
	const runID = "run-background-delegate"
	s.snapshot.Runs = []domain.Run{
		{ID: runID, ThreadID: thread.ID, Kind: "agent", State: domain.Running, CreatedAt: now.Add(-10 * time.Second), StartedAt: now.Add(-10 * time.Second)},
	}
	const subEntryID = "vsub-background"
	v := &sessionView{expanded: map[string]bool{}, history: []domain.Entry{
		{Seq: 1, ID: "input", RunID: runID, Kind: "input", Text: "Check the app"},
		{Seq: 2, ID: subEntryID, RunID: runID, Kind: "tool", Title: "kephal:subagent", Status: "inProgress", Text: `{"subagentId":"background","executorAgent":"codex","title":"Review in background","background":true}`},
		{Seq: 3, ID: "reasoning", RunID: runID, Kind: "reasoning", Text: "Continue with local changes", Status: "completed"},
		{Seq: 4, ID: "test", RunID: runID, Kind: "tool", Title: "Shell · npm test", Status: "inProgress"},
	}}
	s.sessions[thread.ID] = v
	rows := s.buildTimelineRows(thread.ID, v.history)
	var latest timelineRow
	for _, row := range rows {
		if row.kind == timelineRowWorkHeader && row.isLive {
			latest = row
		}
	}
	if latest.key != workSegmentKey(runID, 1) {
		t.Fatalf("latest live bar = %q, want second tool segment", latest.key)
	}
	tt := ui.NewTester(func() {
		c := ui.Current()
		s.v1LiveWorkBar(resolvePalette(s.prefs.Theme, true, c.Preferences()), thread, v, latest)
	}, 1000, 360)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	if !tt.HasText("1 subagent") {
		t.Fatalf("latest bar is missing the background subagent chip: %v", tt.Texts())
	}
	if err := tt.Click("Toggle subagents panel"); err != nil {
		t.Fatal(err)
	}
	if !s.subagentPanelOpen || s.selectedSubagentID != subEntryID {
		t.Fatalf("panel open = %v, selected subagent = %q", s.subagentPanelOpen, s.selectedSubagentID)
	}
}
