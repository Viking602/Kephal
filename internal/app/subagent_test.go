package app

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

type fakeSubagentParentRuntime struct {
	started chan agent.Spec
	release chan struct{}
}

func (r *fakeSubagentParentRuntime) Probe(context.Context) agent.Info {
	return agent.Info{
		Name:      "AGY",
		Available: true,
		Models: []domain.ModelInfo{
			{ID: "gemini-2.5-pro", Name: "Gemini 2.5 Pro", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}},
		},
	}
}

func (r *fakeSubagentParentRuntime) Execute(ctx context.Context, spec agent.Spec, sink agent.Sink, controls <-chan agent.Control) agent.Outcome {
	_ = sink.Bound("parent-sess-"+spec.Thread.ID, "gemini-2.5-pro")
	_ = sink.Started("turn-" + spec.Run.ID)
	select {
	case r.started <- spec:
	default:
	}
	select {
	case <-r.release:
		return agent.Result(domain.Completed, "parent done")
	case c := <-controls:
		if c.Kind == "cancel" {
			return agent.Result(domain.Cancelled, "parent cancelled")
		}
		return agent.Result(domain.Completed, "parent done")
	case <-ctx.Done():
		return agent.Result(domain.Interrupted, "parent stopped")
	}
}

type fakeSubagentWorkerRuntime struct {
	name      string
	models    []domain.ModelInfo
	mu        sync.Mutex
	calls     []agent.Spec
	delay     time.Duration
	blockTill chan struct{}
	onStart   chan agent.Spec
}

func (r *fakeSubagentWorkerRuntime) Probe(context.Context) agent.Info {
	return agent.Info{
		Name:      r.name,
		Available: true,
		Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "oauth"},
		Models:    r.models,
	}
}

func (r *fakeSubagentWorkerRuntime) Execute(ctx context.Context, spec agent.Spec, sink agent.Sink, controls <-chan agent.Control) agent.Outcome {
	r.mu.Lock()
	r.calls = append(r.calls, spec)
	idx := len(r.calls)
	r.mu.Unlock()

	if r.onStart != nil {
		select {
		case r.onStart <- spec:
		default:
		}
	}

	sessID := spec.Thread.ProviderID
	if sessID == "" {
		sessID = strings.ToLower(r.name) + "-sub-sess-" + string(rune('0'+idx))
	}
	_ = sink.Bound(sessID, spec.Thread.Model)
	_ = sink.Started("sub-turn-" + spec.Run.ID)
	_ = sink.Update(agent.Update{
		ID:     "t1",
		Kind:   "tool",
		Title:  "read_file",
		Text:   `{"file_path":"internal/app/app.go"}`,
		Status: "inProgress",
	})
	_ = sink.Update(agent.Update{
		ID:     "t1",
		Kind:   "tool",
		Title:  "read_file",
		Text:   `{"file_path":"internal/app/app.go"}`,
		Status: "completed",
	})

	if r.delay > 0 {
		timer := time.NewTimer(r.delay)
		defer timer.Stop()
		select {
		case <-timer.C:
		case c := <-controls:
			if c.Kind == "cancel" {
				return agent.Result(domain.Cancelled, "cancelled by control")
			}
		case <-ctx.Done():
			return agent.Result(domain.Cancelled, "cancelled by context")
		}
	}
	if r.blockTill != nil {
		select {
		case <-r.blockTill:
		case c := <-controls:
			if c.Kind == "cancel" {
				return agent.Result(domain.Cancelled, "cancelled by control")
			}
		case <-ctx.Done():
			return agent.Result(domain.Cancelled, "cancelled by context")
		}
	}

	reply := "Review from " + r.name + " model=" + spec.Thread.Model + " effort=" + string(spec.Thread.Effort)
	if spec.Thread.ProviderID != "" {
		reply += " resumed=" + spec.Thread.ProviderID
	}
	_ = sink.Update(agent.Update{
		ID:     "a1",
		Kind:   "assistant",
		Title:  r.name,
		Text:   reply,
		Status: "completed",
	})
	return agent.Result(domain.Completed, "done")
}

func (r *fakeSubagentWorkerRuntime) snapshotCalls() []agent.Spec {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]agent.Spec(nil), r.calls...)
}

func setupSubagentTestApp(t *testing.T, parent *fakeSubagentParentRuntime, codexWorker, claudeWorker *fakeSubagentWorkerRuntime) (*App, string, func(string, string, any, any) error, func()) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	dir := t.TempDir()
	projDir := filepath.Join(dir, "workspace")
	if err := os.MkdirAll(filepath.Join(projDir, "subpkg"), 0o755); err != nil {
		t.Fatal(err)
	}
	db, err := store.Open(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	adapters := map[string]agent.Adapter{
		"agy": parent,
	}
	if codexWorker != nil {
		adapters["codex"] = codexWorker
	}
	if claudeWorker != nil {
		adapters["claude"] = claudeWorker
	}
	a, err := New(ctx, dir, db, adapters, cancel)
	if err != nil {
		t.Fatal(err)
	}
	call := func(method, cmdID string, params any, out any) error {
		b, err := json.Marshal(params)
		if err != nil {
			return err
		}
		res, err := a.Handle(ctx, ipc.Request{Version: ipc.Version, RequestID: domain.ID(), CommandID: cmdID, Method: method, Params: b})
		if err != nil {
			return err
		}
		if out != nil {
			raw, err := json.Marshal(res)
			if err != nil {
				return err
			}
			return json.Unmarshal(raw, out)
		}
		return nil
	}
	cleanup := func() {
		select {
		case <-parent.release:
		default:
			close(parent.release)
		}
		cancel()
		a.Wait()
		_ = db.Close()
	}
	return a, projDir, call, cleanup
}

func TestSubagentModelAndEffortResolution(t *testing.T) {
	models := []domain.ModelInfo{
		{
			ID:      "gpt-6.2-sol",
			Name:    "Sol 6.2",
			Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh},
		},
		{
			ID:      "gpt-6.2-astra",
			Name:    "Astra 6.2",
			Aliases: []string{"astra"},
			Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh},
		},
		{
			ID:      "claude-opus-4-6",
			Name:    "Opus 4.6",
			Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortMax},
		},
	}

	parent := &fakeSubagentParentRuntime{started: make(chan agent.Spec, 4), release: make(chan struct{})}
	codexRT := &fakeSubagentWorkerRuntime{name: "Codex", models: models[:2]}
	claudeRT := &fakeSubagentWorkerRuntime{name: "Claude", models: models[2:]}
	a, _, _, cleanup := setupSubagentTestApp(t, parent, codexRT, claudeRT)
	defer cleanup()

	cases := []struct {
		rt, query, wantID string
	}{
		{"codex", "Astra 6.2", "gpt-6.2-astra"},
		{"codex", "gpt-6.2-astra", "gpt-6.2-astra"},
		{"codex", "astra", "gpt-6.2-astra"},
		{"codex", "astra 6.2", "gpt-6.2-astra"},
		{"claude", "opus 4.6", "claude-opus-4-6"},
		{"claude", "CLAUDE-OPUS-4-6", "claude-opus-4-6"},
	}
	for _, tc := range cases {
		id, _, _, warn, err := a.resolveSubagentModel(context.Background(), tc.rt, tc.query)
		if err != nil {
			t.Fatalf("resolveSubagentModel(%s, %q) failed: %v", tc.rt, tc.query, err)
		}
		if id != tc.wantID || warn != "" {
			t.Fatalf("resolveSubagentModel(%s, %q) = (%q, warn=%q), want (%q, \"\")", tc.rt, tc.query, id, warn, tc.wantID)
		}
	}

	// Slug passthrough emits warning; unmatched display name with spaces fails with available models.
	id, _, _, warn, err := a.resolveSubagentModel(context.Background(), "codex", "gpt-9.9-future")
	if err != nil || id != "gpt-9.9-future" || warn == "" {
		t.Fatalf("expected slug passthrough with warning, got id=%q warn=%q err=%v", id, warn, err)
	}
	if _, _, _, _, err := a.resolveSubagentModel(context.Background(), "codex", "Nonexistent Model 99"); err == nil {
		t.Fatal("expected error for unmatched whitespace display name")
	}

	// Effort aliases (English + Chinese) and clamping.
	req, eff, eWarn, err := resolveSubagentEffort("深度", &models[1], domain.RuntimeConfig{})
	if err != nil || req != domain.EffortHigh || eff != domain.EffortHigh || eWarn != "" {
		t.Fatalf("expected Chinese '深度' -> high, got req=%q eff=%q warn=%q err=%v", req, eff, eWarn, err)
	}
	_, eff, eWarn, err = resolveSubagentEffort("ultra", &models[1], domain.RuntimeConfig{})
	if err != nil || eff != domain.EffortXHigh || !strings.Contains(eWarn, "clamped to xhigh") {
		t.Fatalf("expected ultra clamped to xhigh on gpt-6.2-astra, got eff=%q warn=%q err=%v", eff, eWarn, err)
	}
	_, eff, _, err = resolveSubagentEffort("超高", &models[1], domain.RuntimeConfig{})
	if err != nil || eff != domain.EffortXHigh {
		t.Fatalf("expected '超高' -> xhigh, got eff=%q err=%v", eff, err)
	}
	if _, _, _, err := resolveSubagentEffort("impossible_effort", &models[1], domain.RuntimeConfig{}); err == nil {
		t.Fatal("expected error for invalid effort")
	}
}

func TestSubagentDelegationSyncParallelFollowupAndCancel(t *testing.T) {
	parent := &fakeSubagentParentRuntime{started: make(chan agent.Spec, 4), release: make(chan struct{})}
	codexModels := []domain.ModelInfo{
		{ID: "gpt-6.2-astra", Name: "Astra 6.2", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh}},
	}
	claudeModels := []domain.ModelInfo{
		{ID: "claude-opus-4-6", Name: "Opus 4.6", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortMax}},
	}
	codexRT := &fakeSubagentWorkerRuntime{name: "Codex", models: codexModels}
	claudeRT := &fakeSubagentWorkerRuntime{name: "Claude", models: claudeModels, delay: 80 * time.Millisecond}

	a, projDir, call, cleanup := setupSubagentTestApp(t, parent, codexRT, claudeRT)
	defer cleanup()

	var proj domain.Project
	if err := call("project.import", "proj-sub-001", ProjectParams{Path: projDir}, &proj); err != nil {
		t.Fatal(err)
	}
	var thr domain.Thread
	if err := call("thread.create", "thr-sub-001", CreateParams{ProjectID: proj.ID, Runtime: "agy", Title: "Parent AGY"}, &thr); err != nil {
		t.Fatal(err)
	}
	if err := call("run.send", "send-sub-001", TextParams{ThreadID: thr.ID, Text: "启动codex subagent 使用Astra 6.2 进行 review"}, nil); err != nil {
		t.Fatal(err)
	}

	var parentSpec agent.Spec
	select {
	case parentSpec = <-parent.started:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for parent run")
	}
	tok := parentSpec.Tools.Token
	if !strings.Contains(parentSpec.Run.Input, "<kephal_subagent_delegation>") {
		t.Fatalf("expected first turn to inject <kephal_subagent_delegation>, got %q", parentSpec.Run.Input)
	}
	if second := a.appendSubagentDelegationContext(thr, true, nil, "second turn", "second turn"); second != "second turn" {
		t.Fatalf("expected second turn to omit <kephal_subagent_delegation>, got %q", second)
	}
	if subIn := a.appendSubagentDelegationContext(domain.Thread{ID: "sub-x", Runtime: "codex", Role: "subagent"}, true, nil, "sub prompt", "sub prompt"); subIn != "sub prompt" {
		t.Fatalf("subagent role must never receive delegation hint, got %q", subIn)
	}
	fresh := domain.Thread{ID: "thr-lazy-hint", Runtime: "codex"}
	if got := a.appendSubagentDelegationContext(fresh, true, nil, "analyze the architecture", "analyze the architecture"); got != "analyze the architecture" {
		t.Fatalf("ordinary turn must stay untouched, got %q", got)
	}
	if got := a.appendSubagentDelegationContext(fresh, true, nil, "call api pipeline", "call api pipeline"); got != "call api pipeline" {
		t.Fatalf("word-bounded matching must not false-trigger on api/pipeline, got %q", got)
	}
	if got := a.appendSubagentDelegationContext(fresh, true, nil, "用pi帮我审查代码", "用pi帮我审查代码"); !strings.Contains(got, "<kephal_subagent_delegation>") {
		t.Fatalf("expected CJK + word-bounded runtime prompt to trigger one-time hint, got %q", got)
	}
	if got := a.appendSubagentDelegationContext(fresh, true, nil, "再用 codex subagent 检查一遍", "再用 codex subagent 检查一遍"); got != "再用 codex subagent 检查一遍" {
		t.Fatalf("expected hint not to duplicate on subsequent delegation turn, got %q", got)
	}

	// 1. list_agents returns Codex & Claude catalogs
	var catalog ListAgentsResult
	if err := call("tool.list_agents", "", ToolParams{Token: tok}, &catalog); err != nil {
		t.Fatalf("tool.list_agents failed: %v", err)
	}
	if len(catalog.Agents) < 3 {
		t.Fatalf("expected agy/codex/claude in catalog, got %+v", catalog.Agents)
	}

	// 2. Synchronous delegate_task using display name "Astra 6.2" + high effort + read_only
	roTrue := true
	var res SubagentResult
	if err := call("tool.subagent_start", "", ToolParams{
		Token:       tok,
		Agent:       "codex",
		Model:       "Astra 6.2",
		Effort:      "high",
		ReadOnly:    &roTrue,
		Name:        "Astra Review",
		Text:        "Review the repository",
		Workdir:     "subpkg",
		WaitSeconds: 10,
	}, &res); err != nil {
		t.Fatalf("tool.subagent_start failed: %v", err)
	}
	if res.Status != "completed" || res.Agent != "codex" || res.Model != "gpt-6.2-astra" || res.ModelName != "Astra 6.2" || res.Effort != "high" || !res.ReadOnly {
		t.Fatalf("unexpected sync subagent result: %+v", res)
	}
	if res.ProviderSessionID == "" || !strings.Contains(res.Output, "gpt-6.2-astra") || res.StepsCount != 1 {
		t.Fatalf("expected bound session ID, output, and 1 step, got %+v", res)
	}
	codexCalls := codexRT.snapshotCalls()
	if len(codexCalls) != 1 || codexCalls[0].Thread.Role != "subagent-readonly" || !strings.Contains(codexCalls[0].Run.Input, "<kephal_subagent_readonly>") {
		t.Fatalf("expected subagent-readonly role & prompt guard, got %+v", codexCalls)
	}
	if codexCalls[0].Profile != nil {
		for _, srv := range codexCalls[0].Profile.MCPServers {
			if domain.CanonicalBuiltinMCPID(srv.ID) != "" {
				t.Fatalf("subagent profile must not expose host MCP %q", srv.ID)
			}
		}
	}

	// Verify live vsub- entry flushed into parent timeline.
	var tl []domain.Entry
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		var snap domain.Snapshot
		if err := call("snapshot", "", ThreadParams{ThreadID: thr.ID}, &snap); err == nil {
			tl = tl[:0]
			for _, e := range snap.Timeline {
				if e.Kind == "tool" && e.Title == "kephal:subagent" {
					tl = append(tl, e)
				}
			}
			if len(tl) > 0 && tl[0].Status == "completed" {
				break
			}
		}
		time.Sleep(25 * time.Millisecond)
	}
	if len(tl) == 0 || tl[0].Status != "completed" || !strings.Contains(tl[0].Text, `"modelName":"Astra 6.2"`) || !strings.Contains(tl[0].Text, `"_steps"`) {
		t.Fatalf("expected completed kephal:subagent entry in parent timeline, got %+v", tl)
	}

	// 3. Workdir traversal rejection
	if err := call("tool.subagent_start", "", ToolParams{
		Token:   tok,
		Agent:   "codex",
		Text:    "escape",
		Workdir: "../outside",
	}, nil); err == nil {
		t.Fatal("expected workdir traversal to fail")
	}

	// 4. Followup resumes ProviderSessionID with updated effort
	var followRes SubagentResult
	if err := call("tool.subagent_followup", "", ToolParams{
		Token:       tok,
		ID:          res.SubagentID,
		Text:        "Clarify finding #1",
		Effort:      "xhigh",
		WaitSeconds: 10,
	}, &followRes); err != nil {
		t.Fatalf("tool.subagent_followup failed: %v", err)
	}
	if followRes.Status != "completed" || followRes.Effort != "xhigh" || !strings.Contains(followRes.Output, "resumed="+res.ProviderSessionID) {
		t.Fatalf("unexpected followup result: %+v", followRes)
	}

	// 5. Parallel background subagents + wait_all + status list
	var bg1, bg2 SubagentResult
	if err := call("tool.subagent_start", "", ToolParams{Token: tok, Agent: "claude", Model: "opus 4.6", Effort: "max", Text: "Task 1", Background: true}, &bg1); err != nil {
		t.Fatal(err)
	}
	if err := call("tool.subagent_start", "", ToolParams{Token: tok, Agent: "claude", Model: "opus 4.6", Effort: "low", Text: "Task 2", Background: true}, &bg2); err != nil {
		t.Fatal(err)
	}
	waitAll := true
	var waitRes SubagentWaitResult
	if err := call("tool.subagent_wait", "", ToolParams{
		Token:       tok,
		IDs:         []string{bg1.SubagentID, bg2.SubagentID},
		WaitAll:     &waitAll,
		WaitSeconds: 10,
	}, &waitRes); err != nil {
		t.Fatalf("tool.subagent_wait failed: %v", err)
	}
	if !waitRes.Done || waitRes.TimedOut || len(waitRes.Results) != 2 || waitRes.Results[0].Status != "completed" || waitRes.Results[1].Status != "completed" {
		t.Fatalf("unexpected waitAll result: %+v", waitRes)
	}
	var listRes SubagentListResult
	if err := call("tool.subagent_status", "", ToolParams{Token: tok}, &listRes); err != nil {
		t.Fatalf("tool.subagent_status list failed: %v", err)
	}
	if len(listRes.Subagents) != 3 {
		t.Fatalf("expected 3 subagents in status list, got %d", len(listRes.Subagents))
	}
}

func TestSubagentPermissionNonEscalationAndCancellation(t *testing.T) {
	parent := &fakeSubagentParentRuntime{started: make(chan agent.Spec, 4), release: make(chan struct{})}
	block := make(chan struct{})
	startedSub := make(chan agent.Spec, 4)
	codexRT := &fakeSubagentWorkerRuntime{
		name:      "Codex",
		models:    []domain.ModelInfo{{ID: "gpt-6.2-astra", Name: "Astra 6.2", IsDefault: true}},
		blockTill: block,
		onStart:   startedSub,
	}

	a, projDir, call, cleanup := setupSubagentTestApp(t, parent, codexRT, nil)
	defer cleanup()

	var proj domain.Project
	if err := call("project.import", "proj-sub-sec", ProjectParams{Path: projDir}, &proj); err != nil {
		t.Fatal(err)
	}
	var thr domain.Thread
	if err := call("thread.create", "thr-sub-sec", CreateParams{
		ProjectID:      proj.ID,
		Runtime:        "agy",
		Title:          "Supervised Parent",
		PermissionMode: domain.ModeApprovalRequired,
	}, &thr); err != nil {
		t.Fatal(err)
	}
	if err := call("run.send", "send-sub-sec", TextParams{ThreadID: thr.ID, Text: "Delegate"}, nil); err != nil {
		t.Fatal(err)
	}
	parentSpec := <-parent.started
	tok := parentSpec.Tools.Token

	// Even when caller asks for read_only=false, supervised parent forces read_only=true.
	roFalse := false
	var bg SubagentResult
	if err := call("tool.subagent_start", "", ToolParams{
		Token:      tok,
		Agent:      "codex",
		ReadOnly:   &roFalse,
		Text:       "Try writing",
		Background: true,
	}, &bg); err != nil {
		t.Fatal(err)
	}
	if !bg.ReadOnly || len(bg.Warnings) == 0 {
		t.Fatalf("expected supervised parent to force readOnly=true with warning, got %+v", bg)
	}
	select {
	case <-startedSub:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for subagent start")
	}

	// Explicit subagent_cancel cancels running subagent.
	var cancelRes SubagentResult
	if err := call("tool.subagent_cancel", "", ToolParams{Token: tok, ID: bg.SubagentID}, &cancelRes); err != nil {
		t.Fatal(err)
	}
	var waitRes SubagentWaitResult
	if err := call("tool.subagent_wait", "", ToolParams{Token: tok, ID: bg.SubagentID, WaitSeconds: 5}, &waitRes); err != nil {
		t.Fatal(err)
	}
	if !waitRes.Done || waitRes.Results[0].Status != "cancelled" {
		t.Fatalf("expected cancelled subagent after tool.subagent_cancel, got %+v", waitRes)
	}

	// Second running subagent is cancelled automatically when parent run is cancelled.
	var bg2 SubagentResult
	if err := call("tool.subagent_start", "", ToolParams{
		Token:      tok,
		Agent:      "codex",
		Text:       "Long task",
		Background: true,
	}, &bg2); err != nil {
		t.Fatal(err)
	}
	select {
	case <-startedSub:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for second subagent start")
	}
	if err := call("run.cancel", "cancel-parent-001", RunParams{RunID: parentSpec.Run.ID}, nil); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		if sub, ok := a.subagents.lookupForThread(bg2.SubagentID, thr.ID); ok {
			if st := sub.snapshot(); st.Status == "cancelled" {
				return
			}
		}
		time.Sleep(25 * time.Millisecond)
	}
	t.Fatal("expected parent run.cancel to cancel child subagent")
}

func TestClassifyObservedToolKephalSubagent(t *testing.T) {
	cases := []struct {
		name, title, text string
		want              observedToolClass
	}{
		{"host-readonly", "kephal:subagent", `{"executorAgent":"codex","readOnly":true}`, toolClassReadOnly},
		{"host-write", "kephal:subagent", `{"executorAgent":"codex","readOnly":false}`, toolClassMutating},
		{"codex-list-agents", "kephal / list_agents", `{}`, toolClassReadOnly},
		{"claude-subagent-status", "mcp__kephal__subagent_status", `{}`, toolClassReadOnly},
		{"legacy-claude-subagent-status", "mcp__kephal__subagent_status", `{}`, toolClassReadOnly},
		{"codex-delegate-ro", "kephal / delegate_task", `{"agent":"codex","read_only":true}`, toolClassReadOnly},
		{"codex-delegate-rw", "kephal / delegate_task", `{"agent":"codex","read_only":false}`, toolClassMutating},
		{"agy-delegate-ro", "call_mcp_tool", `{"ServerName":"kephal","ToolName":"delegate_task","Arguments":{"agent":"codex","read_only":true}}`, toolClassReadOnly},
		{"agy-delegate-rw", "call_mcp_tool", `{"ServerName":"kephal","ToolName":"delegate_task","Arguments":{"agent":"codex","mode":"write"}}`, toolClassMutating},
		{"legacy-agy-delegate-ro", "call_mcp_tool", `{"ServerName":"kephal","ToolName":"delegate_task","Arguments":{"read_only":true}}`, toolClassReadOnly},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, _, _, _ := classifyObservedTool(tc.title, tc.text, "/repo")
			if got != tc.want {
				t.Fatalf("classifyObservedTool(%q, %q) = %v, want %v", tc.title, tc.text, got, tc.want)
			}
		})
	}
}

func TestSubagentAgentMentionDirectiveInjection(t *testing.T) {
	parent := &fakeSubagentParentRuntime{started: make(chan agent.Spec, 4), release: make(chan struct{})}
	codexModels := []domain.ModelInfo{
		{ID: "gpt-6.2-astra", Name: "Astra 6.2", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh}},
	}
	claudeModels := []domain.ModelInfo{
		{ID: "claude-opus-4-6", Name: "Opus 4.6", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortMax}},
	}
	codexRT := &fakeSubagentWorkerRuntime{name: "Codex", models: codexModels}
	claudeRT := &fakeSubagentWorkerRuntime{name: "Claude", models: claudeModels}

	a, _, _, cleanup := setupSubagentTestApp(t, parent, codexRT, claudeRT)
	defer cleanup()

	_, _ = a.ensureRuntimeCatalog(context.Background(), "codex", false)
	_, _ = a.ensureRuntimeCatalog(context.Background(), "claude", false)

	thr := domain.Thread{ID: "thr-mention-001", Runtime: "agy"}

	// Turn 1: explicit @codex/Astra-6.2:high injects <kephal_agent_mention_directive> with pre-resolved model ID.
	t1Raw := "@codex/Astra-6.2:high 帮我 review"
	t1 := a.appendSubagentDelegationContext(thr, true, nil, t1Raw, "<handoff>\n"+t1Raw)
	if !strings.Contains(t1, "<kephal_agent_mention_directive>") ||
		!strings.Contains(t1, `agent="codex"`) ||
		!strings.Contains(t1, `model="gpt-6.2-astra"`) ||
		!strings.Contains(t1, `effort="high"`) {
		t.Fatalf("Turn 1 missing resolved @codex directive:\n%s", t1)
	}

	// Turn 2 on SAME thread: explicit @claude/opus-4-6:max ALSO injects <kephal_agent_mention_directive> (every-turn).
	t2Raw := "@claude/opus-4-6:max 检查鉴权"
	t2 := a.appendSubagentDelegationContext(thr, true, nil, t2Raw, t2Raw)
	if !strings.Contains(t2, "<kephal_agent_mention_directive>") ||
		!strings.Contains(t2, `agent="claude"`) ||
		!strings.Contains(t2, `model="claude-opus-4-6"`) ||
		!strings.Contains(t2, `effort="max"`) {
		t.Fatalf("Turn 2 missing @claude mention directive on same thread:\n%s", t2)
	}

	// Multi-agent mention includes both agents and parallel background/wait guidance.
	multiRaw := "让 @codex 和 @claude 并行检查"
	multi := a.appendSubagentDelegationContext(thr, true, nil, multiRaw, multiRaw)
	if !strings.Contains(multi, `agent="codex"`) || !strings.Contains(multi, `agent="claude"`) ||
		!strings.Contains(multi, "background: true") || !strings.Contains(multi, "subagent_wait") {
		t.Fatalf("Multi-agent mention missing expected guidance:\n%s", multi)
	}

	// Structured Delegations attached from Composer chip with clean prompt text (no inline @codex)
	roTrue := true
	structOut := a.appendSubagentDelegationContext(thr, true, []domain.AgentMention{{
		Agent:    "codex",
		Model:    "Astra 6.2",
		Effort:   domain.EffortHigh,
		ReadOnly: &roTrue,
	}}, "帮我审查代码并验证问题", "帮我审查代码并验证问题")
	if !strings.Contains(structOut, "<kephal_agent_mention_directive>") ||
		!strings.Contains(structOut, `agent="codex"`) ||
		!strings.Contains(structOut, `model="gpt-6.2-astra"`) ||
		!strings.Contains(structOut, `effort="high"`) ||
		!strings.Contains(structOut, `read_only=true`) {
		t.Fatalf("Structured Delegations missing resolved directive:\n%s", structOut)
	}

	// Non-mention email and subagent role must NOT inject directive.
	if got := a.appendSubagentDelegationContext(thr, true, nil, "contact dev@codex.ai", "contact dev@codex.ai"); strings.Contains(got, "<kephal_agent_mention_directive>") {
		t.Fatalf("email address must not trigger @agent directive:\n%s", got)
	}
	if got := a.appendSubagentDelegationContext(domain.Thread{ID: "sub-m", Runtime: "codex", Role: "subagent"}, true, nil, "@claude check", "@claude check"); got != "@claude check" {
		t.Fatalf("subagent role must never receive @agent directive, got %q", got)
	}
}

func TestSubagentReviewSecurityFollowupAndRecovery(t *testing.T) {
	parent := &fakeSubagentParentRuntime{started: make(chan agent.Spec, 8), release: make(chan struct{})}
	codexModels := []domain.ModelInfo{
		{ID: "gpt-6.2-astra", Name: "Astra 6.2", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh}},
	}
	claudeModels := []domain.ModelInfo{
		{ID: "claude-opus-4-6", Name: "Opus 4.6", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortMax}},
	}
	codexRT := &fakeSubagentWorkerRuntime{name: "Codex", models: codexModels}
	claudeRT := &fakeSubagentWorkerRuntime{name: "Claude", models: claudeModels}

	a, projDir, call, cleanup := setupSubagentTestApp(t, parent, codexRT, claudeRT)
	defer cleanup()

	// 1. resolveSubagentWorkdir blocks traversal and symlink escapes outside parent worktree.
	if got, err := resolveSubagentWorkdir(projDir, "subpkg"); err != nil || !strings.HasSuffix(strings.ToLower(got), "subpkg") {
		t.Fatalf("expected valid inner subdir resolved, got %q err=%v", got, err)
	}
	outsideDir := filepath.Join(filepath.Dir(projDir), "outside-escape")
	if err := os.MkdirAll(outsideDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if _, err := resolveSubagentWorkdir(projDir, "../outside-escape"); !errors.Is(err, domain.ErrInvalid) {
		t.Fatalf("expected ErrInvalid on ../outside-escape traversal, got %v", err)
	}
	if _, err := resolveSubagentWorkdir(projDir, outsideDir); !errors.Is(err, domain.ErrInvalid) {
		t.Fatalf("expected ErrInvalid on absolute external workdir, got %v", err)
	}
	symlinkPath := filepath.Join(projDir, "escape-link")
	if err := os.Symlink(outsideDir, symlinkPath); err == nil {
		if _, werr := resolveSubagentWorkdir(projDir, symlinkPath); !errors.Is(werr, domain.ErrInvalid) {
			t.Fatalf("expected ErrInvalid on symlink escaping parent worktree, got %v", werr)
		}
	}

	var proj domain.Project
	if err := call("project.import", "proj-sec-002", ProjectParams{Path: projDir}, &proj); err != nil {
		t.Fatal(err)
	}

	// 2. Claude approval-required rejects run.send with Delegations.
	var claudeSup domain.Thread
	if err := call("thread.create", "thr-cl-sup", CreateParams{
		ProjectID:      proj.ID,
		Runtime:        "claude",
		Title:          "Claude Supervised",
		PermissionMode: domain.ModeApprovalRequired,
	}, &claudeSup); err != nil {
		t.Fatal(err)
	}
	roTrue := true
	roFalse := false
	if err := call("run.send", "send-cl-sup-del", TextParams{
		ThreadID:    claudeSup.ID,
		Text:        "check",
		Delegations: []domain.AgentMention{{Agent: "codex", ReadOnly: &roTrue}},
	}, nil); !errors.Is(err, domain.ErrInvalid) {
		t.Fatalf("expected ErrInvalid when sending delegations on Claude approval-required mode, got %v", err)
	}

	// 3. DraftDelegations persist via draft.save and survive store reload.
	var agyThr domain.Thread
	if err := call("thread.create", "thr-agy-sec2", CreateParams{
		ProjectID:      proj.ID,
		Runtime:        "agy",
		Title:          "AGY Parent",
		PermissionMode: domain.ModeFullAccess,
	}, &agyThr); err != nil {
		t.Fatal(err)
	}
	if err := call("draft.save", "draft-del-01", TextParams{
		ThreadID:    agyThr.ID,
		Text:        "",
		Delegations: []domain.AgentMention{{ID: "d1", Agent: "codex", Model: "gpt-6.2-astra", ReadOnly: &roTrue}},
	}, nil); err != nil {
		t.Fatalf("draft.save with delegations failed: %v", err)
	}
	storedThr, err := a.db.Thread(agyThr.ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(storedThr.DraftDelegations) != 1 || storedThr.DraftDelegations[0].Agent != "codex" || storedThr.DraftDelegations[0].ReadOnly == nil || !*storedThr.DraftDelegations[0].ReadOnly {
		t.Fatalf("expected DraftDelegations persisted, got %+v", storedThr.DraftDelegations)
	}

	// 4. Stored @codex(ro) enforces read-only even when parent is FullAccess and caller requests read_only=false.
	var r1 domain.Run
	if err := call("run.send", "send-ro-enforced", TextParams{
		ThreadID:    agyThr.ID,
		Text:        "review",
		Delegations: []domain.AgentMention{{ID: "del-ro", Agent: "codex", Model: "gpt-6.2-astra", ReadOnly: &roTrue}},
	}, &r1); err != nil {
		t.Fatal(err)
	}
	parentSpec1 := <-parent.started
	tok1 := parentSpec1.Tools.Token

	var roRes SubagentResult
	if err := call("tool.subagent_start", "", ToolParams{
		Token:       tok1,
		Agent:       "codex",
		Model:       "gpt-6.2-astra",
		ReadOnly:    &roFalse,
		Text:        "Review files",
		WaitSeconds: 10,
	}, &roRes); err != nil {
		t.Fatalf("tool.subagent_start failed: %v", err)
	}
	if !roRes.ReadOnly || len(roRes.Warnings) == 0 {
		t.Fatalf("expected stored RO delegation to force read_only=true with warning, got %+v", roRes)
	}

	// Queue a delegated follow-up run while run 1 is active and verify run.edit accepts empty text.
	var qRun domain.Run
	if err := call("run.send", "send-queued-del", TextParams{
		ThreadID:    agyThr.ID,
		Text:        "temp",
		Delegations: []domain.AgentMention{{ID: "del-rw", Agent: "codex", ReadOnly: &roFalse}},
	}, &qRun); err != nil {
		t.Fatal(err)
	}
	if err := call("run.edit", "edit-empty-del", EditRunParams{RunID: qRun.ID, Text: ""}, nil); err != nil {
		t.Fatalf("expected run.edit with empty text to succeed for delegated run, got %v", err)
	}

	// Start a writable subagent on run 1 so follow-up downgrade can be verified across runs.
	var rwRes SubagentResult
	if err := call("tool.subagent_start", "", ToolParams{
		Token:       tok1,
		Agent:       "claude",
		Model:       "claude-opus-4-6",
		ReadOnly:    &roFalse,
		Text:        "Initial check",
		WaitSeconds: 10,
	}, &rwRes); err != nil {
		t.Fatalf("writable claude start failed: %v", err)
	}
	if rwRes.ReadOnly || rwRes.ProviderSessionID == "" {
		t.Fatalf("expected writable claude subagent with ProviderSessionID, got %+v", rwRes)
	}

	// appendSubagentRecoveryOrDelegationContext emits <kephal_subagent_recovery> instead of duplicate mentions when run already spawned children.
	recPrompt := a.appendSubagentRecoveryOrDelegationContext(agyThr, true, r1, r1.Input)
	if !strings.Contains(recPrompt, "<kephal_subagent_recovery>") || strings.Contains(recPrompt, "<kephal_agent_mention_directive>") {
		t.Fatalf("expected <kephal_subagent_recovery> without duplicate mention directive, got:\n%s", recPrompt)
	}

	// Release run 1 -> queued qRun becomes active -> release qRun so thread.mode can change when idle.
	parent.release <- struct{}{}
	<-parent.started
	parent.release <- struct{}{}
	idleDeadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(idleDeadline) {
		var snap domain.Snapshot
		if err := call("snapshot", "", ThreadParams{ThreadID: agyThr.ID}, &snap); err == nil {
			busy := false
			for _, rn := range snap.Runs {
				if rn.ThreadID == agyThr.ID && rn.State != domain.Completed && rn.State != domain.Cancelled && rn.State != domain.Failed && rn.State != domain.Interrupted {
					busy = true
					break
				}
			}
			if !busy {
				break
			}
		}
		time.Sleep(20 * time.Millisecond)
	}

	// Switch thread mode to approval-required BEFORE follow-up on writable claude subagent, then start run 3.
	if err := call("thread.mode", "mode-ro-001", ThreadModeParams{
		ThreadID:       agyThr.ID,
		PermissionMode: domain.ModeApprovalRequired,
	}, nil); err != nil {
		t.Fatal(err)
	}
	if err := call("run.send", "send-fu-run3", TextParams{ThreadID: agyThr.ID, Text: "follow up"}, nil); err != nil {
		t.Fatal(err)
	}
	parentSpec3 := <-parent.started
	tok3 := parentSpec3.Tools.Token

	var fuRes SubagentResult
	if err := call("tool.subagent_followup", "", ToolParams{
		Token:       tok3,
		ID:          rwRes.SubagentID,
		Text:        "Followup after parent downgrade",
		WaitSeconds: 10,
	}, &fuRes); err != nil {
		t.Fatalf("tool.subagent_followup failed: %v", err)
	}
	if !fuRes.ReadOnly {
		t.Fatalf("expected followup to downgrade to read-only after parent mode change, got %+v", fuRes)
	}
	claudeCalls := claudeRT.snapshotCalls()
	if len(claudeCalls) != 2 {
		t.Fatalf("expected 2 claude calls, got %d", len(claudeCalls))
	}
	if claudeCalls[1].Thread.ProviderID != "" || claudeCalls[1].Thread.Role != "subagent-readonly" || claudeCalls[1].Thread.PermissionMode != domain.ModeApprovalRequired {
		t.Fatalf("expected downgraded followup to clear ProviderID & use subagent-readonly + approval mode, got %+v", claudeCalls[1].Thread)
	}

	// Verify totalOutputBytes reset on follow-up allows fresh output in Turn 2.
	if subObj, ok := a.subagents.lookupForThread(rwRes.SubagentID, agyThr.ID); ok {
		subObj.mu.Lock()
		truncated := subObj.outputTruncated
		subObj.mu.Unlock()
		if truncated {
			t.Fatal("expected outputTruncated reset after follow-up")
		}
	}

	// appendSubagentDelegationContext skips peer messages, distinguishes RO/RW @codex, and strips multiline m.Raw.
	peerBody := domain.FormatPeerMessage("Other", "codex", "thr-peer", "@codex should not trigger directive")
	if got := a.appendSubagentDelegationContext(agyThr, true, nil, peerBody, peerBody); got != peerBody {
		t.Fatalf("peer message must not trigger <kephal_agent_mention_directive>, got:\n%s", got)
	}
	multiOut := a.appendSubagentDelegationContext(agyThr, true, []domain.AgentMention{
		{Agent: "codex", ReadOnly: &roTrue, Raw: "@codex\nEVIL_LINE"},
		{Agent: "codex", ReadOnly: &roFalse},
	}, "task", "task")
	if strings.Contains(multiOut, "EVIL_LINE") || !strings.Contains(multiOut, "read_only=true") || !strings.Contains(multiOut, "read_only=false") {
		t.Fatalf("expected sanitized single-line label & distinct RO/RW codex directives, got:\n%s", multiOut)
	}
}

func TestSubagentSilentRetryRecoversMidTurnVerification(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = db.Close() }()

	parent := &fakeSubagentParentRuntime{
		started: make(chan agent.Spec, 2),
		release: make(chan struct{}),
	}
	var workerCalls []agent.Spec
	var workerEvictions []string
	var workerMu sync.Mutex
	worker := &scriptedRetryRuntime{
		handler: func(attempt int, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
			workerMu.Lock()
			workerCalls = append(workerCalls, spec)
			workerMu.Unlock()
			_ = sink.Bound("sub-agy-sess-1", spec.Thread.Model)
			_ = sink.Started("sub-turn-" + spec.Run.ID)
			if attempt == 0 {
				_ = sink.Update(agent.Update{ID: "t1", Kind: "tool", Title: "read_file", Text: `{"path":"a.go"}`, Status: "completed"})
				_ = sink.Update(agent.Update{ID: "a1", Kind: "assistant", Title: "AGY", Text: "Part 1. ", Status: "completed"})
				out := agent.Result(domain.Failed, "AGY account verification required (HTTP 403 from Google Cloud Code Assist). Try Continue/Retry; if it persists, run `agy` in a terminal to complete verification in your browser.")
				out.SilentRetry = true
				return out
			}
			_ = sink.Update(agent.Update{ID: "t1", Kind: "tool", Title: "read_file", Text: `{"path":"b.go"}`, Status: "completed"})
			_ = sink.Update(agent.Update{ID: "a1", Kind: "assistant", Title: "AGY", Text: "Part 2 done.", Status: "completed"})
			return agent.Result(domain.Completed, "")
		},
	}

	a, err := New(ctx, root, db, map[string]agent.Adapter{
		"agy":    parent,
		"claude": worker,
	}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	a.silentRetryDelays = []time.Duration{10 * time.Millisecond, 10 * time.Millisecond}
	defer func() {
		close(parent.release)
		cancel()
		a.Wait()
	}()

	call := func(method, cmdID string, in, out any) error {
		b, err := json.Marshal(in)
		if err != nil {
			return err
		}
		res, err := a.Handle(ctx, ipc.Request{Method: method, CommandID: cmdID, Params: b})
		if err != nil {
			return err
		}
		if out != nil {
			raw, err := json.Marshal(res)
			if err != nil {
				return err
			}
			return json.Unmarshal(raw, out)
		}
		return nil
	}

	repo := createGitProject(t, root, "sub-silent-repo")
	var proj domain.Project
	if err := call("project.import", "imp-sub-silent", ProjectParams{Path: repo}, &proj); err != nil {
		t.Fatal(err)
	}
	var thr domain.Thread
	if err := call("thread.create", "thr-sub-silent", CreateParams{
		ProjectID: proj.ID,
		Title:     "Parent Thread",
		Runtime:   "agy",
		Model:     "gemini-2.5-pro",
	}, &thr); err != nil {
		t.Fatal(err)
	}
	if err := call("run.send", "send-sub-silent", TextParams{ThreadID: thr.ID, Text: "delegate"}, nil); err != nil {
		t.Fatal(err)
	}
	parentSpec := <-parent.started

	var delRes SubagentResult
	if err := call("tool.subagent_start", "", ToolParams{
		Token:       parentSpec.Tools.Token,
		Agent:       "claude",
		Text:        "inspect files",
		WaitSeconds: 10,
	}, &delRes); err != nil {
		t.Fatalf("tool.subagent_start failed: %v", err)
	}
	if delRes.Status != "completed" {
		t.Fatalf("expected subagent to recover silently and complete, got %+v", delRes)
	}
	if !strings.Contains(delRes.Output, "Part 1.") || !strings.Contains(delRes.Output, "Part 2 done.") {
		t.Fatalf("expected subagent output to preserve both attempts without ID collision, got %q", delRes.Output)
	}

	workerMu.Lock()
	calls := append([]agent.Spec(nil), workerCalls...)
	workerMu.Unlock()
	worker.mu.Lock()
	workerEvictions = append([]string(nil), worker.evictions...)
	worker.mu.Unlock()
	if len(calls) != 2 {
		t.Fatalf("expected 2 subagent attempts, got %d", len(calls))
	}
	if calls[1].Thread.ProviderID != "sub-agy-sess-1" || calls[1].Run.Input != autoRetryContinuePrompt {
		t.Fatalf("expected subagent silent retry to resume bound session with continue prompt, got %+v", calls[1])
	}
	if len(workerEvictions) != 1 {
		t.Fatalf("expected subagent silent retry to evict thread once, got %v", workerEvictions)
	}
}
