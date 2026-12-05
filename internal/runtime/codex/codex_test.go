package codex

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	goruntime "runtime"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

func TestMain(m *testing.M) {
	if len(os.Args) > 1 && os.Args[1] == "app-server" {
		var err error
		if outcome := os.Getenv("CODEX_TEST_RESET_FIXTURE"); outcome != "" {
			err = serveQuotaResetFixture(outcome)
		} else if os.Getenv("CODEX_TEST_POOL_FIXTURE") != "" {
			err = servePoolFixture()
		} else {
			err = serveFixture()
		}
		if err != nil {
			os.Exit(2)
		}
		os.Exit(0)
	}
	os.Exit(m.Run())
}

func serveFixture() error {
	scanner := bufio.NewScanner(os.Stdin)
	enc := json.NewEncoder(os.Stdout)
	send := func(method string, params any) error {
		return enc.Encode(map[string]any{"method": method, "params": params})
	}
	var resumed bool
	for scanner.Scan() {
		var m envelope
		if err := json.Unmarshal(scanner.Bytes(), &m); err != nil {
			return err
		}
		reply := func(result any) error {
			return enc.Encode(map[string]any{"id": m.ID, "result": result})
		}
		switch m.Method {
		case "":
			var answer struct{ Decision string }
			if string(m.ID) != `"approval-fixture"` || json.Unmarshal(m.Result, &answer) != nil || answer.Decision != "accept" {
				return fmt.Errorf("unexpected approval result")
			}
			if err := send("serverRequest/resolved", map[string]any{"threadId": "native-thread", "requestId": "approval-fixture"}); err != nil {
				return err
			}
			return send("turn/completed", map[string]any{"threadId": "native-thread", "turn": turn{ID: "native-turn", Status: "completed"}})
		case "initialized":
		case "initialize":
			if err := reply(map[string]string{"userAgent": "fixture"}); err != nil {
				return err
			}
		case "account/read":
			if err := reply(map[string]any{"account": map[string]string{"type": "chatgpt"}, "requiresOpenaiAuth": false}); err != nil {
				return err
			}
		case "model/list":
			if err := reply(map[string]any{
				"data": []map[string]any{
					{
						"id":                     "gpt-6.2-sol",
						"model":                  "gpt-6.2-sol",
						"displayName":            "GPT-6.2-Sol",
						"description":            "Fast, go-to model for coding.",
						"hidden":                 false,
						"isDefault":              true,
						"defaultReasoningEffort": "low",
						"supportedReasoningEfforts": []map[string]string{
							{"reasoningEffort": "low"},
							{"reasoningEffort": "medium"},
							{"reasoningEffort": "high"},
							{"reasoningEffort": "xhigh"},
							{"reasoningEffort": "max"},
							{"reasoningEffort": "ultra"},
						},
					},
					{
						"id":          "hidden-internal",
						"model":       "hidden-internal",
						"displayName": "Hidden",
						"hidden":      true,
					},
				},
				"nextCursor": "",
			}); err != nil {
				return err
			}
		case "thread/start", "thread/resume":
			var p struct {
				ThreadID string
				Config   map[string]int64
			}
			if err := json.Unmarshal(m.Params, &p); err != nil {
				return err
			}
			wantWindow := int64(272_000)
			if m.Method == "thread/resume" {
				if p.ThreadID != "native-thread" {
					return fmt.Errorf("incorrect explicit session recovery")
				}
				resumed = true
				wantWindow = 500_000
			}
			if p.Config["model_context_window"] != wantWindow {
				return fmt.Errorf("expected context window %d on %s, got %+v", wantWindow, m.Method, p.Config)
			}
			if err := reply(map[string]any{"thread": map[string]string{"id": "native-thread"}, "model": "fixture-model"}); err != nil {
				return err
			}
		case "turn/start":
			var p struct{ Input []map[string]string }
			if err := json.Unmarshal(m.Params, &p); err != nil {
				return err
			}
			if len(p.Input) != 2 || p.Input[0]["type"] != "text" ||
				!strings.Contains(p.Input[0]["text"], "hello") ||
				!strings.Contains(p.Input[0]["text"], "[Attached file \"report.md\" is saved at: /tmp/report.md]") ||
				p.Input[1]["type"] != "localImage" || p.Input[1]["path"] != "/tmp/shot.png" {
				return fmt.Errorf("unexpected turn inputs: %+v", p.Input)
			}
			if err := reply(map[string]any{"turn": turn{ID: "native-turn", Status: "inProgress"}}); err != nil {
				return err
			}
			if err := send("turn/completed", map[string]any{"threadId": "native-thread", "turn": turn{ID: "other-turn", Status: "completed"}}); err != nil {
				return err
			}
			// A single fragmented event larger than a default Scanner token.
			line, err := json.Marshal(map[string]any{"method": "item/agentMessage/delta", "params": map[string]string{
				"threadId": "native-thread", "turnId": "native-turn", "itemId": "large", "delta": strings.Repeat("中", 30_000),
			}})
			if err != nil {
				return err
			}
			for len(line) > 0 {
				n := min(len(line), 997)
				if _, err := os.Stdout.Write(line[:n]); err != nil {
					return err
				}
				line = line[n:]
			}
			if _, err := fmt.Fprintln(os.Stdout); err != nil {
				return err
			}
			if !resumed {
				err := enc.Encode(map[string]any{"id": "approval-fixture", "method": "item/commandExecution/requestApproval",
					"params": map[string]string{"threadId": "native-thread", "turnId": "native-turn", "itemId": "command", "command": "echo hello"}})
				if err != nil {
					return err
				}
			}
		case "turn/interrupt":
			if err := reply(map[string]string{}); err != nil {
				return err
			}
			return send("turn/completed", map[string]any{"threadId": "native-thread", "turn": turn{ID: "native-turn", Status: "interrupted"}})
		case "thread/read":
			var p struct {
				ThreadID string `json:"threadId"`
			}
			_ = json.Unmarshal(m.Params, &p)
			if err := reply(map[string]any{
				"thread": map[string]any{
					"id":              p.ThreadID,
					"model":           "gpt-6.2-sol",
					"reasoningEffort": "max",
					"agentNickname":   "Sartre",
					"source": map[string]any{
						"subAgent": map[string]any{
							"thread_spawn": map[string]any{
								"agent_path":     "/root/greet",
								"agent_nickname": "Sartre",
							},
						},
					},
					"turns": []map[string]any{
						{
							"id":     "sub-turn-1",
							"status": "completed",
							"items": []map[string]any{
								{"type": "userMessage", "content": []map[string]any{{"type": "text", "text": "用中文打个招呼"}}},
								{"type": "reasoning", "summary": []string{"**Checking repo**"}, "content": []string{"Checking git status"}},
								{"type": "commandExecution", "command": "git status --short", "status": "completed"},
								{"type": "agentMessage", "text": "你好", "phase": "final_answer"},
							},
						},
					},
				},
			}); err != nil {
				return err
			}
		}
	}
	return scanner.Err()
}

type fixtureSink struct {
	bound, started, decided string
	size                    int
	usageText               string
	resume                  bool
	control                 chan agent.Control
}

func (s *fixtureSink) Bound(id, _ string) error { s.bound = id; return nil }
func (s *fixtureSink) Started(id string) error  { s.started = id; return nil }
func (s *fixtureSink) Update(u agent.Update) error {
	if u.Kind == "usage" {
		s.usageText = u.Text
		return nil
	}
	s.size += len(u.Text)
	if s.resume && u.ID == "large" {
		s.control <- agent.Control{Kind: "cancel"}
	}
	return nil
}
func (s *fixtureSink) Approval(a agent.ApprovalRequest) error {
	s.control <- agent.Control{Kind: "approval", ID: a.ID, Decision: "accept"}
	return nil
}
func (s *fixtureSink) ApprovalResolved(_, state string) error { s.decided = state; return nil }

func TestAppServerApprovalsLargeFramesAndInterrupt(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	spec := agent.Spec{
		Thread: domain.Thread{Worktree: t.TempDir(), Runtime: "codex", Model: "fixture-model", ContextWindow: 272_000},
		Run: domain.Run{ID: "fixture", Input: "hello", Attachments: []domain.Attachment{
			{Name: "report.md", Path: "/tmp/report.md", MIMEType: "text/markdown"},
			{Name: "shot.png", Path: "/tmp/shot.png", MIMEType: "image/png"},
		}},
	}
	run := func(resume bool) (agent.Outcome, *fixtureSink) {
		controls := make(chan agent.Control, 2)
		sink := &fixtureSink{resume: resume, control: controls}
		result := (Adapter{Executable: exe}).Execute(ctx, spec, sink, controls)
		if sink.bound != "native-thread" || sink.started != "native-turn" || sink.size != 90_000 {
			t.Fatalf("wrong handshake or fragmented payload: %+v result=%+v", sink, result)
		}
		return result, sink
	}
	got, sink := run(false)
	if got.State != domain.Completed || sink.decided != "resolved" {
		t.Fatalf("approval did not resolve: %+v sink=%+v", got, sink)
	}
	if m, ok := domain.ParseUsage(sink.usageText); !ok || m.TokensPerSec <= 0 || m.OutputTokens <= 0 {
		t.Fatalf("expected live token speed usage telemetry, got %q (%+v)", sink.usageText, m)
	}
	spec.Thread.ProviderID = "native-thread"
	spec.Thread.ContextWindow = 500_000
	got, _ = run(true)
	if got.State != domain.Interrupted {
		t.Fatalf("provider did not confirm interruption: %+v", got)
	}
}

func TestBuildArgsModesAndPreview(t *testing.T) {
	// Default mode (empty) resolves to full-access
	args, params, err := BuildArgs(domain.Thread{Worktree: "/repo"}, domain.RuntimeConfig{}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(args) < 3 || args[0] != "app-server" {
		t.Fatalf("unexpected default args: %v", args)
	}
	if params["approvalPolicy"] != "never" || params["sandbox"] != "danger-full-access" {
		t.Fatalf("unexpected default full-access RPC params: %+v", params)
	}

	// Approval-required mode: read-only sandbox + untrusted approval
	_, reqParams, err := BuildArgs(domain.Thread{Worktree: "/repo", PermissionMode: domain.ModeApprovalRequired}, domain.RuntimeConfig{}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if reqParams["approvalPolicy"] != "untrusted" || reqParams["approvalsReviewer"] != "user" || reqParams["sandbox"] != "read-only" {
		t.Fatalf("unexpected approval-required RPC params: %+v", reqParams)
	}

	// Auto-accept-edits mode: workspace-write sandbox + user reviewer on-request
	_, editsParams, err := BuildArgs(domain.Thread{Worktree: "/repo", PermissionMode: domain.ModeAutoAcceptEdits}, domain.RuntimeConfig{}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if editsParams["approvalPolicy"] != "on-request" || editsParams["approvalsReviewer"] != "user" || editsParams["sandbox"] != "workspace-write" {
		t.Fatalf("unexpected auto-accept-edits RPC params: %+v", editsParams)
	}

	// Auto mode: auto_review reviewer
	_, autoParams, err := BuildArgs(domain.Thread{Worktree: "/repo", PermissionMode: domain.ModeAuto}, domain.RuntimeConfig{}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if autoParams["approvalPolicy"] != "on-request" || autoParams["approvalsReviewer"] != "auto_review" || autoParams["sandbox"] != "workspace-write" {
		t.Fatalf("unexpected auto RPC params: %+v", autoParams)
	}

	// Full-access mode: never + danger-full-access + CLI -c flags + effort + extra args + default model fallback
	bypassCfg := domain.RuntimeConfig{
		Mode:      domain.ModeFullAccess,
		Model:     "gpt-5.3-codex",
		Effort:    domain.EffortHigh,
		ExtraArgs: "--enable web_search_request",
	}
	bypassArgs, bypassParams, err := BuildArgs(domain.Thread{Worktree: "/repo"}, bypassCfg, nil)
	if err != nil {
		t.Fatal(err)
	}
	joined := strings.Join(bypassArgs, " ")
	if !strings.Contains(joined, "-c approval_policy=never") || !strings.Contains(joined, "-c sandbox_mode=danger-full-access") ||
		!strings.Contains(joined, "-c model_reasoning_effort=high") || !strings.Contains(joined, "--enable web_search_request") {
		t.Fatalf("bypass/effort flags missing from CLI args: %v", bypassArgs)
	}
	if bypassParams["approvalPolicy"] != "never" || bypassParams["sandbox"] != "danger-full-access" || bypassParams["model"] != "gpt-5.3-codex" {
		t.Fatalf("unexpected bypass RPC params: %+v", bypassParams)
	}
	if _, hasReviewer := bypassParams["approvalsReviewer"]; hasReviewer {
		t.Fatalf("bypass mode should omit approvalsReviewer: %+v", bypassParams)
	}
	preview := (Adapter{}).Preview(domain.Thread{Worktree: "/repo"}, bypassCfg)
	if preview.RPCParams["effort"] != "high" {
		t.Fatalf("preview missing effort RPC param: %+v", preview)
	}

	// Fast & Ultrafast service tiers
	fastArgs, fastParams, err := BuildArgs(domain.Thread{Worktree: "/repo", ServiceTier: domain.TierFast}, domain.RuntimeConfig{}, nil)
	if err != nil {
		t.Fatal(err)
	}
	fastJoined := strings.Join(fastArgs, " ")
	if !strings.Contains(fastJoined, "-c features.fast_mode=true") || !strings.Contains(fastJoined, "-c service_tier=fast") || fastParams["serviceTier"] != "fast" {
		t.Fatalf("fast tier not propagated: args=%v params=%+v", fastArgs, fastParams)
	}

	ultraArgs, ultraParams, err := BuildArgs(domain.Thread{Worktree: "/repo"}, domain.RuntimeConfig{ServiceTier: domain.TierUltrafast}, nil)
	if err != nil {
		t.Fatal(err)
	}
	ultraJoined := strings.Join(ultraArgs, " ")
	if !strings.Contains(ultraJoined, "-c features.ultrafast_mode=true") || !strings.Contains(ultraJoined, "-c service_tier=ultrafast") || ultraParams["serviceTier"] != "ultrafast" {
		t.Fatalf("ultrafast tier not propagated: args=%v params=%+v", ultraArgs, ultraParams)
	}

	// Explicit Standard thread override clears runtime Ultrafast default
	stdArgs, stdParams, err := BuildArgs(domain.Thread{Worktree: "/repo", ServiceTier: domain.TierStandard}, domain.RuntimeConfig{ServiceTier: domain.TierUltrafast}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if tier, present := stdParams["serviceTier"]; !present || tier != nil || strings.Contains(strings.Join(stdArgs, " "), "service_tier=ultrafast") {
		t.Fatalf("explicit standard tier should override runtime ultrafast: args=%v params=%+v", stdArgs, stdParams)
	}
}

func TestContextWindowChoicesFromNativeCatalog(t *testing.T) {
	windows := parseContextWindows([]byte(`{"models":[
		{"slug":"limited","context_window":272000,"max_context_window":272000},
		{"slug":"sol","context_window":500000,"max_context_window":872000,"effective_context_window_percent":95},
		{"slug":"long","context_window":272000,"max_context_window":1050000},
		{"slug":"unknown-cap","context_window":500000}
	]}`))
	for _, test := range []struct {
		id   string
		want []int64
	}{
		{"limited", nil},
		{"sol", []int64{272_000, 500_000, 872_000}},
		{"long", []int64{272_000, 500_000, 1_000_000}},
		{"unknown-cap", nil},
	} {
		if got := windows[test.id].Choices(); !slices.Equal(got, test.want) {
			t.Errorf("%s choices = %v, want %v", test.id, got, test.want)
		}
	}
	if got := windows["sol"].Usable(272_000); got != 258_400 {
		t.Fatalf("usable window = %d, want 258400", got)
	}
}

func TestParseModelListPage(t *testing.T) {
	raw := json.RawMessage(`{
		"data": [
			{
				"id": "gpt-6.2-sol",
				"model": "gpt-6.2-sol",
				"displayName": "GPT-6.2-Sol",
				"description": "Fast, go-to model for coding.",
				"hidden": false,
				"isDefault": true,
				"defaultReasoningEffort": "low",
				"supportedReasoningEfforts": [
					{"reasoningEffort": "low"},
					{"reasoningEffort": "medium"},
					{"reasoningEffort": "high"},
					{"reasoningEffort": "xhigh"},
					{"reasoningEffort": "max"},
					{"reasoningEffort": "ultra"}
				],
				"serviceTiers": [
					{"id": "priority", "name": "Fast", "description": "2x speed, increased usage"},
					{"id": "ultrafast", "name": "Ultrafast", "description": "Fastest responses"}
				]
			},
			{
				"id": "gpt-6-hidden",
				"model": "gpt-6-hidden",
				"displayName": "Hidden Model",
				"hidden": true
			},
			{
				"id": "gpt-6.1-terra",
				"model": "gpt-6.1-terra",
				"displayName": "GPT-6.1 Terra",
				"hidden": false,
				"isDefault": false,
				"defaultReasoningEffort": "low",
				"supportedReasoningEfforts": [
					{"reasoningEffort": "low"},
					{"reasoningEffort": "medium"},
					{"reasoningEffort": "high"}
				],
				"serviceTiers": [
					{"id": "priority", "name": "Fast", "description": "1.5x speed"}
				]
			}
		],
		"nextCursor": "page-2"
	}`)
	models, next, err := ParseModelListPage(raw)
	if err != nil {
		t.Fatal(err)
	}
	if next != "page-2" {
		t.Fatalf("expected nextCursor=page-2, got %q", next)
	}
	if len(models) != 2 {
		t.Fatalf("expected 2 visible models, got %+v", models)
	}
	if models[0].ID != "gpt-6.2-sol" || models[0].Name != "GPT-6.2-Sol" || !models[0].IsDefault || models[0].DefaultEffort != domain.EffortLow {
		t.Fatalf("unexpected first model: %+v", models[0])
	}
	if len(models[0].Efforts) != 6 || models[0].Efforts[5] != domain.EffortUltra {
		t.Fatalf("expected ultra effort on gpt-6.2-sol, got %+v", models[0].Efforts)
	}
	if len(models[0].ServiceTiers) != 3 || !models[0].SupportsServiceTier(domain.TierUltrafast) {
		t.Fatalf("expected 3 service tiers (standard/fast/ultrafast) on gpt-6.2-sol, got %+v", models[0].ServiceTiers)
	}
	if models[1].ID != "gpt-6.1-terra" || len(models[1].ServiceTiers) != 2 || models[1].SupportsServiceTier(domain.TierUltrafast) {
		t.Fatalf("gpt-6.1-terra should only support standard+fast (no ultrafast), got %+v", models[1].ServiceTiers)
	}

	// Overlay user ~/.codex/config.toml defaults via ApplyConfigDefaults
	applied := ApplyConfigDefaults(models, ConfigDefaults{
		Model:       "gpt-6.1-terra",
		Effort:      domain.EffortMax,
		ServiceTier: domain.TierUltrafast,
	})
	if applied[0].IsDefault || !applied[1].IsDefault {
		t.Fatalf("expected configured model gpt-6.1-terra to become default: %+v", applied)
	}
	// gpt-6.2-sol supports both max and ultrafast
	if applied[0].DefaultEffort != domain.EffortMax || applied[0].DefaultServiceTier != domain.TierUltrafast {
		t.Fatalf("expected gpt-6.2-sol to inherit max+ultrafast, got eff=%s tier=%s", applied[0].DefaultEffort, applied[0].DefaultServiceTier)
	}
	// gpt-6.1-terra (fixture above) supports neither max nor ultrafast, so it keeps its model-native defaults
	if applied[1].DefaultEffort != domain.EffortLow || applied[1].DefaultServiceTier != domain.TierStandard {
		t.Fatalf("expected unsupported config defaults not to override gpt-6.1-terra, got eff=%s tier=%s", applied[1].DefaultEffort, applied[1].DefaultServiceTier)
	}
}

func TestCollabAgentToolCallCaptured(t *testing.T) {
	if !isToolItemType("collabAgentToolCall") {
		t.Fatal("expected collabAgentToolCall to be treated as a tool item type")
	}
	raw := []byte(`{
		"type": "collabAgentToolCall",
		"id": "collab-1",
		"tool": "wait",
		"status": "completed",
		"senderThreadId": "thr-root",
		"receiverThreadIds": ["thr-sub-1", "thr-sub-2"],
		"prompt": "Audit auth middleware and router guards",
		"model": "gpt-6.2-sol",
		"reasoningEffort": "high",
		"agentsStates": {
			"thr-sub-1": {"status": "completed", "message": "Found missing origin check in guard.ts"},
			"thr-sub-2": {"status": "running", "message": null}
		}
	}`)
	var it item
	if err := json.Unmarshal(raw, &it); err != nil {
		t.Fatal(err)
	}
	u := itemUpdate(it, true)
	if u.Kind != "tool" || u.Title != "collab:wait" || u.Status != "completed" {
		t.Fatalf("unexpected collab update: %+v", u)
	}
	var payload map[string]any
	if err := json.Unmarshal([]byte(u.Text), &payload); err != nil {
		t.Fatalf("expected structured JSON payload in Text, got %q: %v", u.Text, err)
	}
	if payload["provider"] != "codex" || payload["model"] != "gpt-6.2-sol" || payload["reasoningEffort"] != "high" {
		t.Fatalf("missing metadata in collab payload: %+v", payload)
	}
	states, ok := payload["agentsStates"].(map[string]any)
	if !ok || len(states) != 2 {
		t.Fatalf("expected 2 agentsStates entries, got %+v", payload["agentsStates"])
	}
}

type recordingSink struct {
	updates []agent.Update
}

func (s *recordingSink) Bound(string, string) error            { return nil }
func (s *recordingSink) Started(string) error                  { return nil }
func (s *recordingSink) Approval(agent.ApprovalRequest) error  { return nil }
func (s *recordingSink) ApprovalResolved(string, string) error { return nil }
func (s *recordingSink) Update(u agent.Update) error           { s.updates = append(s.updates, u); return nil }

func TestSubAgentActivityLifecycleAndWindowsUTF8Instructions(t *testing.T) {
	_, params, err := BuildArgs(domain.Thread{Worktree: "/repo"}, domain.RuntimeConfig{}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if goruntime.GOOS == "windows" {
		di, _ := params["developerInstructions"].(string)
		if !strings.Contains(di, "OutputEncoding") || !strings.Contains(di, "-Encoding UTF8") {
			t.Fatalf("expected Windows UTF-8 developerInstructions, got %q", di)
		}
	}

	sink := &recordingSink{}
	r := &run{
		thread:    "root-thr",
		turn:      "root-turn",
		sink:      sink,
		subagents: make(map[string]*subAgentState),
		speed:     agent.NewSpeedTracker(time.Now(), ""),
	}

	// 1. Codex 0.167.2 emits item/completed with kind="started" carrying model & reasoningEffort
	startedEnv := envelope{
		Method: "item/completed",
		Params: json.RawMessage(`{
			"threadId": "root-thr",
			"turnId": "root-turn",
			"item": {
				"type": "subAgentActivity",
				"id": "call_ac372487043b4129bd0ed07f6265edca",
				"kind": "started",
				"agentThreadId": "01a1f8d6-9abc-76a2-81dd-057e10a315a8",
				"agentPath": "/root/greet",
				"model": "gpt-6.2-sol",
				"reasoningEffort": "max"
			}
		}`),
	}
	if _, err := r.handle(context.Background(), startedEnv); err != nil {
		t.Fatal(err)
	}
	if len(sink.updates) != 1 {
		t.Fatalf("expected 1 update after started, got %d", len(sink.updates))
	}
	u1 := sink.updates[0]
	if u1.ID != "subagent-01a1f8d6-9abc-76a2-81dd-057e10a315a8" || u1.Title != "collab:subAgent" || u1.Status != "inProgress" {
		t.Fatalf("unexpected started subAgentActivity update: %+v", u1)
	}

	// 2. Codex emits item/completed with kind="completed", different item.id, and model/effort null
	completedEnv := envelope{
		Method: "item/completed",
		Params: json.RawMessage(`{
			"threadId": "root-thr",
			"turnId": "root-turn",
			"item": {
				"type": "subAgentActivity",
				"id": "subagent-completed-01a1f8d6-9bb2-70d1-9329-df56fe9e3d8d",
				"kind": "completed",
				"agentThreadId": "01a1f8d6-9abc-76a2-81dd-057e10a315a8",
				"agentPath": "/root/greet",
				"model": null,
				"reasoningEffort": null
			}
		}`),
	}
	if _, err := r.handle(context.Background(), completedEnv); err != nil {
		t.Fatal(err)
	}
	if len(sink.updates) != 2 {
		t.Fatalf("expected 2 updates after completed, got %d", len(sink.updates))
	}
	u2 := sink.updates[1]
	if u2.ID != u1.ID || u2.Status != "completed" {
		t.Fatalf("expected completed update to reuse entry ID %q and finish cleanly, got %+v", u1.ID, u2)
	}
	var payload map[string]any
	if err := json.Unmarshal([]byte(u2.Text), &payload); err != nil {
		t.Fatalf("invalid subagent payload JSON: %v", err)
	}
	if payload["model"] != "gpt-6.2-sol" || payload["reasoningEffort"] != "max" || payload["role"] != "greet" || payload["agentPath"] != "/root/greet" {
		t.Fatalf("expected started metadata preserved on completion, got %+v", payload)
	}

	// 3. Interrupted subagent maps cleanly to status="interrupted"
	interruptedEnv := envelope{
		Method: "item/completed",
		Params: json.RawMessage(`{
			"threadId": "root-thr",
			"turnId": "root-turn",
			"item": {
				"type": "subAgentActivity",
				"id": "subagent-int-2",
				"kind": "interrupted",
				"agentThreadId": "thr-sub-2",
				"agentPath": "/root/audit"
			}
		}`),
	}
	if _, err := r.handle(context.Background(), interruptedEnv); err != nil {
		t.Fatal(err)
	}
	if got := sink.updates[2]; got.ID != "subagent-thr-sub-2" || got.Status != "interrupted" {
		t.Fatalf("unexpected interrupted subAgentActivity update: %+v", got)
	}
}

func TestSubAgentActivityHydratesFromThreadRead(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	resolved, err := (Adapter{Executable: exe}).resolve(domain.RuntimeConfig{})
	if err != nil {
		t.Fatal(err)
	}
	p, err := open(ctx, resolved, t.TempDir(), []string{"app-server", "--listen", "stdio://"}, domain.RuntimeConfig{}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer p.Close()
	rpcConn := connect(ctx, p)
	if err := initialize(ctx, rpcConn); err != nil {
		t.Fatal(err)
	}

	sink := &recordingSink{}
	r := &run{
		rpc:       rpcConn,
		thread:    "root-thr",
		turn:      "root-turn",
		sink:      sink,
		subagents: make(map[string]*subAgentState),
		speed:     agent.NewSpeedTracker(time.Now(), ""),
	}
	env := envelope{
		Method: "item/completed",
		Params: json.RawMessage(`{
			"threadId": "root-thr",
			"turnId": "root-turn",
			"item": {
				"type": "subAgentActivity",
				"id": "subagent-completed-1",
				"kind": "completed",
				"agentThreadId": "01a1f8d6-9abc-76a2-81dd-057e10a315a8",
				"agentPath": "/root/greet"
			}
		}`),
	}
	if _, err := r.handle(ctx, env); err != nil {
		t.Fatal(err)
	}
	if len(sink.updates) != 1 {
		t.Fatalf("expected 1 hydrated update, got %d", len(sink.updates))
	}
	var payload map[string]any
	if err := json.Unmarshal([]byte(sink.updates[0].Text), &payload); err != nil {
		t.Fatal(err)
	}
	if payload["nickname"] != "Sartre" || payload["output"] != "你好" || payload["model"] != "gpt-6.2-sol" || payload["reasoningEffort"] != "max" {
		t.Fatalf("expected thread/read hydration fields, got %+v", payload)
	}
	if cnt, _ := payload["_stepCount"].(float64); int(cnt) != 1 {
		t.Fatalf("expected 1 hydrated child step, got %+v", payload)
	}
}

func TestFileChangePatchUpdatedStreaming(t *testing.T) {
	sink := &recordingSink{}
	r := &run{
		thread:    "root-thr",
		turn:      "root-turn",
		sink:      sink,
		subagents: make(map[string]*subAgentState),
		speed:     agent.NewSpeedTracker(time.Now(), ""),
	}

	patch1 := envelope{
		Method: "item/fileChange/patchUpdated",
		Params: json.RawMessage(`{
			"threadId": "root-thr",
			"turnId": "root-turn",
			"itemId": "fc-1",
			"changes": [
				{"path": "internal/ui/chat.go", "kind": {"type": "update"}, "diff": "@@ -1,2 +1,4 @@\n-old\n+new1\n+new2\n+new3\n"}
			]
		}`),
	}
	patch2 := envelope{
		Method: "item/fileChange/patchUpdated",
		Params: json.RawMessage(`{
			"threadId": "root-thr",
			"turnId": "root-turn",
			"itemId": "fc-1",
			"changes": [
				{"path": "internal/ui/chat.go", "kind": {"type": "update"}, "diff": "@@ -1,2 +1,4 @@\n-old\n+new1\n+new2\n+new3\n"},
				{"path": "internal/ui/ui_test.go", "kind": {"type": "update"}, "diff": "@@ -10,1 +10,3 @@\n-fail\n+pass1\n+pass2\n"}
			]
		}`),
	}
	if _, err := r.handle(context.Background(), patch1); err != nil {
		t.Fatal(err)
	}
	if _, err := r.handle(context.Background(), patch2); err != nil {
		t.Fatal(err)
	}
	if len(sink.updates) != 2 {
		t.Fatalf("expected 2 live patchUpdated updates, got %d", len(sink.updates))
	}
	if sink.updates[0].ID != "fc-1" || sink.updates[0].Title != "File changes" || sink.updates[0].Status != "inProgress" || sink.updates[0].Append {
		t.Fatalf("unexpected first patchUpdated update: %+v", sink.updates[0])
	}
	if !strings.Contains(sink.updates[1].Text, "internal/ui/chat.go") || !strings.Contains(sink.updates[1].Text, "internal/ui/ui_test.go") {
		t.Fatalf("expected second patchUpdated snapshot to contain both files, got %q", sink.updates[1].Text)
	}
}

func TestCodexFullEventCoverageAndInteractiveRequests(t *testing.T) {
	sink := &recordingSink{}
	r := &run{
		thread:    "root-thr",
		turn:      "root-turn",
		sink:      sink,
		pending:   make(map[string]pendingApproval),
		subagents: make(map[string]*subAgentState),
		speed:     agent.NewSpeedTracker(time.Now(), ""),
	}

	events := []envelope{
		{Method: "turn/plan/updated", Params: json.RawMessage(`{"threadId":"root-thr","turnId":"root-turn","explanation":"Step by step","plan":[{"step":"Audit CLIs","status":"completed"},{"step":"Build UI","status":"inProgress"}]}`)},
		{Method: "item/plan/delta", Params: json.RawMessage(`{"threadId":"root-thr","turnId":"root-turn","itemId":"plan-1","delta":"## Plan\n- step 1"}`)},
		{Method: "item/reasoning/summaryPartAdded", Params: json.RawMessage(`{"threadId":"root-thr","turnId":"root-turn","itemId":"rs-1","summaryIndex":1}`)},
		{Method: "item/mcpToolCall/progress", Params: json.RawMessage(`{"threadId":"root-thr","turnId":"root-turn","itemId":"mcp-1","message":"Indexing 42 files…"}`)},
		{Method: "thread/compacted", Params: json.RawMessage(`{"threadId":"root-thr","turnId":"root-turn"}`)},
		{Method: "model/rerouted", Params: json.RawMessage(`{"threadId":"root-thr","turnId":"root-turn","fromModel":"gpt-6.2-sol","toModel":"gpt-6.2-safe","reason":"highRiskCyberActivity"}`)},
		{Method: "hook/started", Params: json.RawMessage(`{"threadId":"root-thr","turnId":"root-turn","run":{"id":"hk-1","eventName":"preToolUse","handlerType":"command","status":"running"}}`)},
		{Method: "hook/completed", Params: json.RawMessage(`{"threadId":"root-thr","turnId":"root-turn","run":{"id":"hk-1","eventName":"preToolUse","handlerType":"command","status":"completed","durationMs":18}}`)},
		{Method: "item/autoApprovalReview/completed", Params: json.RawMessage(`{"threadId":"root-thr","turnId":"root-turn","reviewId":"rev-1","targetItemId":"cmd-1","review":{"status":"approved","riskLevel":"low","rationale":"Read-only check"}}`)},
		{Method: "error", Params: json.RawMessage(`{"threadId":"root-thr","turnId":"root-turn","willRetry":true,"error":{"message":"429 rate limited","codexErrorInfo":"rateLimitExceeded"}}`)},
		{Method: "warning", Params: json.RawMessage(`{"threadId":"root-thr","message":"Sandbox fallback active"}`)},
		{Method: "account/rateLimits/updated", Params: json.RawMessage(`{"rateLimits":{"limitName":"5h","primary":{"usedPercent":88,"resetsAt":1795180000}}}`)},
		{Method: "item/completed", Params: json.RawMessage(`{"threadId":"root-thr","turnId":"root-turn","item":{"type":"imageView","id":"iv-1","path":"/tmp/shot.png"}}`)},
		{Method: "item/completed", Params: json.RawMessage(`{"threadId":"root-thr","turnId":"root-turn","item":{"type":"enteredReviewMode","id":"rm-1","review":"PR #12"}}`)},
	}
	for _, ev := range events {
		if _, err := r.handle(context.Background(), ev); err != nil {
			t.Fatalf("handle(%s) failed: %v", ev.Method, err)
		}
	}

	kinds := make(map[string]int)
	titles := make(map[string]int)
	for _, u := range sink.updates {
		kinds[u.Kind]++
		titles[u.Title]++
	}
	if kinds["plan"] < 2 {
		t.Fatalf("expected plan updates from turn/plan/updated + item/plan/delta, got kinds=%+v", kinds)
	}
	if kinds["event"] < 5 || titles["compact"] == 0 || titles["reroute"] == 0 || titles["hook"] == 0 || titles["guardian"] == 0 || titles["ratelimit"] == 0 || titles["review_mode"] == 0 {
		t.Fatalf("missing runtime event updates: kinds=%+v titles=%+v", kinds, titles)
	}
	if kinds["diagnostic"] < 2 || titles["retry"] == 0 || titles["warning"] == 0 {
		t.Fatalf("missing diagnostic updates: kinds=%+v titles=%+v", kinds, titles)
	}
	if titles["Image · /tmp/shot.png"] == 0 {
		t.Fatalf("missing imageView tool update: titles=%+v", titles)
	}
	finalRetryStatus := ""
	for _, u := range sink.updates {
		if u.Kind == "diagnostic" && u.Title == "retry" {
			finalRetryStatus = u.Status
		}
	}
	if finalRetryStatus != "completed" {
		t.Fatalf("expected Codex retry diagnostic to settle to completed after subsequent item progress, got %q", finalRetryStatus)
	}
}

func TestCodexTokenUsageBucketCacheNormalization(t *testing.T) {
	// Codex reports inputTokens inclusive of cachedInputTokens:
	// e.g. 5,037,600 input (5,000,000 cached + 37,600 uncached) + 5,800 output = 5,043,400 total (~99.25% hit).
	b := tokenUsageBucket{
		TotalTokens:       5043400,
		InputTokens:       5037600,
		CachedInputTokens: 5000000,
		OutputTokens:      5800,
	}
	m := b.toMetrics()
	if m.InputTokens != 37600 || m.CacheReadTokens != 5000000 || m.CacheWriteTokens != 0 || m.OutputTokens != 5800 || m.TotalTokens != 5043400 {
		t.Fatalf("unexpected Codex cache normalization: %+v", m)
	}
	if hit, ok := m.CacheHitRate(); !ok || hit < 99.2 || hit > 99.3 {
		t.Fatalf("expected ~99.25%% cache hit rate, got %.2f%% ok=%v", hit, ok)
	}

	// Additive cacheWriteInputTokens variant: totalTokens == inputTokens + cacheWrite + output
	bAdd := tokenUsageBucket{
		TotalTokens:           21500,
		InputTokens:           20000,
		CachedInputTokens:     15000,
		CacheWriteInputTokens: 1000,
		OutputTokens:          500,
	}
	mAdd := bAdd.toMetrics()
	if mAdd.InputTokens != 5000 || mAdd.CacheReadTokens != 15000 || mAdd.CacheWriteTokens != 1000 || mAdd.TotalTokens != 21500 {
		t.Fatalf("unexpected additive cacheWrite normalization: %+v", mAdd)
	}

	// Inclusive cacheWriteInputTokens variant: totalTokens == inputTokens + output
	bInc := tokenUsageBucket{
		TotalTokens:           20500,
		InputTokens:           20000,
		CachedInputTokens:     15000,
		CacheWriteInputTokens: 1000,
		OutputTokens:          500,
	}
	mInc := bInc.toMetrics()
	if mInc.InputTokens != 4000 || mInc.CacheReadTokens != 15000 || mInc.CacheWriteTokens != 1000 || mInc.TotalTokens != 20500 || !mInc.CacheKnown {
		t.Fatalf("unexpected inclusive cacheWrite normalization: %+v", mInc)
	}

	// Explicit cold-cache Codex turn (cachedInputTokens=0) must still set CacheKnown=true -> 0.0% hit
	bCold := tokenUsageBucket{
		TotalTokens:       19160,
		InputTokens:       19155,
		CachedInputTokens: 0,
		OutputTokens:      5,
	}
	mCold := bCold.toMetrics()
	if !mCold.CacheKnown || mCold.InputTokens != 19155 {
		t.Fatalf("expected CacheKnown=true on cold Codex turn: %+v", mCold)
	}
	if hit, ok := mCold.CacheHitRate(); !ok || hit != 0 {
		t.Fatalf("expected 0.0%% hit on cold Codex turn, got %.2f%% ok=%v", hit, ok)
	}

	// Verify thread/tokenUsage/updated captures exact last-step ContextTokens and modelContextWindow
	var sink captureSink
	r := &run{
		thread: "t1",
		turn:   "turn1",
		sink:   &sink,
		speed:  agent.NewSpeedTracker(time.Now(), ""),
	}
	payload := json.RawMessage(`{"threadId":"t1","turnId":"turn1","tokenUsage":{"last":{"totalTokens":148200,"inputTokens":146000,"cachedInputTokens":138000,"outputTokens":2200},"total":{"totalTokens":11000000,"inputTokens":10900000,"cachedInputTokens":10750000,"outputTokens":100000},"modelContextWindow":475000}}`)
	if _, err := r.handle(context.Background(), envelope{Method: "thread/tokenUsage/updated", Params: payload}); err != nil {
		t.Fatalf("handle tokenUsage: %v", err)
	}
	snap := r.speed.Snapshot(time.Now())
	if snap.ContextTokens != 148200 || snap.ContextWindow != 475000 {
		t.Fatalf("expected ContextTokens=148200 ContextWindow=475000, got %+v", snap)
	}
}

type captureSink struct {
	updates []agent.Update
}

func (s *captureSink) Bound(string, string) error            { return nil }
func (s *captureSink) Started(string) error                  { return nil }
func (s *captureSink) Update(u agent.Update) error           { s.updates = append(s.updates, u); return nil }
func (s *captureSink) Approval(agent.ApprovalRequest) error  { return nil }
func (s *captureSink) ApprovalResolved(string, string) error { return nil }

func TestCodexReasoningSummaryEnabledAndContentDecoded(t *testing.T) {
	args, _, err := BuildArgs(domain.Thread{Worktree: "/repo"}, domain.RuntimeConfig{}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(strings.Join(args, " "), "-c model_reasoning_summary=detailed") {
		t.Fatalf("expected default -c model_reasoning_summary=detailed in args, got %v", args)
	}
	preview := (Adapter{}).Preview(domain.Thread{Worktree: "/repo"}, domain.RuntimeConfig{})
	if preview.RPCParams["summary"] != "detailed" {
		t.Fatalf("expected preview RPCParams summary=detailed, got %+v", preview.RPCParams)
	}

	// Explicit user override in ExtraArgs must be respected without appending another summary flag.
	customArgs, _, err := BuildArgs(domain.Thread{Worktree: "/repo"}, domain.RuntimeConfig{
		ExtraArgs: "-c model_reasoning_summary=concise",
	}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(strings.Join(customArgs, " "), "model_reasoning_summary=detailed") {
		t.Fatalf("expected explicit ExtraArgs summary override preserved, got %v", customArgs)
	}

	// Verify polymorphic item.content (userMessage objects vs reasoning strings) and item.output (array vs string).
	var sink captureSink
	r := &run{
		thread: "t1",
		turn:   "turn1",
		sink:   &sink,
		speed:  agent.NewSpeedTracker(time.Now(), ""),
	}
	userPayload := json.RawMessage(`{"threadId":"t1","turnId":"turn1","item":{"type":"userMessage","id":"msg_u1","clientId":null,"content":[{"type":"text","text":"看一下当前终端是怎么实现的","text_elements":[]}]}}`)
	if _, err := r.handle(context.Background(), envelope{Method: "item/started", Params: userPayload}); err != nil {
		t.Fatalf("handle userMessage item/started failed: %v", err)
	}
	fnPayload := json.RawMessage(`{"threadId":"t1","turnId":"turn1","item":{"type":"functionCallOutput","id":"fn_1","name":"lookup","output":[{"type":"inputText","text":"ok"}]}}`)
	if _, err := r.handle(context.Background(), envelope{Method: "item/completed", Params: fnPayload}); err != nil {
		t.Fatalf("handle functionCallOutput array body failed: %v", err)
	}
	payload := json.RawMessage(`{"threadId":"t1","turnId":"turn1","item":{"type":"reasoning","id":"rs_1","summary":[],"content":["Step 1: inspect cache","Step 2: patch handler"]}}`)
	if _, err := r.handle(context.Background(), envelope{Method: "item/completed", Params: payload}); err != nil {
		t.Fatalf("handle reasoning item/completed: %v", err)
	}
	if len(sink.updates) == 0 || sink.updates[len(sink.updates)-1].Kind != "reasoning" || sink.updates[len(sink.updates)-1].Text != "Step 1: inspect cache\n\nStep 2: patch handler" {
		t.Fatalf("expected decoded reasoning content, got %+v", sink.updates)
	}

	// account/rateLimits/updated with float usedPercent must decode cleanly (not fail int unmarshal).
	rlPayload := json.RawMessage(`{"rateLimits":{"limitName":"Codex","primary":{"usedPercent":85.6,"windowDurationMins":300,"resetsAt":1800000000}}}`)
	if _, err := r.handle(context.Background(), envelope{Method: "account/rateLimits/updated", Params: rlPayload}); err != nil {
		t.Fatalf("handle float rateLimits failed: %v", err)
	}
	if last := sink.updates[len(sink.updates)-1]; last.Kind != "event" || last.Title != "ratelimit" || !strings.Contains(last.Text, `"usedPercent":86`) {
		t.Fatalf("expected rounded ratelimit event, got %+v", last)
	}
}

func TestParseSkillsListAndTurnInputs(t *testing.T) {
	raw := json.RawMessage(`{
		"data": [{
			"cwd": "D:\\code\\Akivili",
			"skills": [
				{
					"name": "frontend-design",
					"description": "Long description",
					"path": "C:\\Users\\demo\\.agents\\skills\\frontend-design\\SKILL.md",
					"scope": "user",
					"enabled": true,
					"pluginId": null,
					"interface": {"displayName": "Frontend Design", "shortDescription": "Build polished UIs"}
				},
				{
					"name": "disabled-skill",
					"description": "Should be skipped",
					"path": "C:\\Users\\demo\\.agents\\skills\\disabled\\SKILL.md",
					"scope": "user",
					"enabled": false
				},
				{
					"name": "repo-skill",
					"description": "Project helper",
					"path": "D:\\code\\Akivili\\.agents\\skills\\repo-skill\\SKILL.md",
					"scope": "repo",
					"enabled": true
				}
			]
		}]
	}`)
	parsed := ParseSkillsList(raw)
	if len(parsed) != 2 {
		t.Fatalf("expected 2 enabled skills, got %+v", parsed)
	}
	if parsed[0].Name != "frontend-design" || parsed[0].DisplayName != "Frontend Design" || parsed[0].Description != "Build polished UIs" || parsed[0].Kind != domain.CommandKindSkill {
		t.Fatalf("unexpected first skill: %+v", parsed[0])
	}
	if parsed[1].Name != "repo-skill" || parsed[1].Scope != "project" {
		t.Fatalf("expected repo scope normalized to project, got %+v", parsed[1])
	}

	inputs := buildCodexTurnInputs("", "Use $repo-skill to check layout", nil, []domain.SkillInvocation{
		{Name: "frontend-design", Path: parsed[0].Path},
	}, parsed)
	if len(inputs) != 3 {
		t.Fatalf("expected text + 2 native skill inputs, got %+v", inputs)
	}
	if inputs[0]["type"] != "text" {
		t.Fatalf("expected text input first, got %+v", inputs[0])
	}
	if inputs[1]["type"] != "skill" || inputs[1]["name"] != "frontend-design" || inputs[1]["path"] != parsed[0].Path {
		t.Fatalf("expected explicit native skill input, got %+v", inputs[1])
	}
	if inputs[2]["type"] != "skill" || inputs[2]["name"] != "repo-skill" || inputs[2]["path"] != parsed[1].Path {
		t.Fatalf("expected inline $repo-skill native input, got %+v", inputs[2])
	}
}

func TestCodexCompactOnlyLifecycle(t *testing.T) {
	var sink captureSink
	r := &run{
		thread:      "t1",
		turn:        "",
		compactOnly: true,
		sink:        &sink,
		speed:       agent.NewSpeedTracker(time.Now(), ""),
	}
	if _, err := r.handle(context.Background(), envelope{
		Method: "turn/started",
		Params: json.RawMessage(`{"threadId":"t1","turn":{"id":"compact-turn-9","status":"inProgress"}}`),
	}); err != nil {
		t.Fatalf("turn/started failed: %v", err)
	}
	if r.turn != "compact-turn-9" {
		t.Fatalf("expected compact run to adopt turn ID, got %q", r.turn)
	}
	if _, err := r.handle(context.Background(), envelope{
		Method: "thread/compacted",
		Params: json.RawMessage(`{"threadId":"t1","turnId":"compact-turn-9"}`),
	}); err != nil {
		t.Fatalf("thread/compacted failed: %v", err)
	}
	if len(sink.updates) == 0 || sink.updates[0].Title != "compact" || !strings.Contains(sink.updates[0].Text, `"manual"`) {
		t.Fatalf("expected manual compact event, got %+v", sink.updates)
	}
	out, err := r.handle(context.Background(), envelope{
		Method: "turn/completed",
		Params: json.RawMessage(`{"threadId":"t1","turn":{"id":"compact-turn-9","status":"completed"}}`),
	})
	if err != nil || out == nil || out.State != domain.Completed {
		t.Fatalf("expected completed compact turn, got out=%+v err=%v", out, err)
	}
}

func TestWrapCodexRPCErr(t *testing.T) {
	if got := wrapCodexRPCErr("initialize", nil); got != nil {
		t.Fatalf("expected nil, got %v", got)
	}

	rpcErr := &rpcError{Code: -32600, Message: "invalid params"}
	if got := wrapCodexRPCErr("thread/resume", rpcErr); !errors.Is(got, rpcErr) || got.Error() != rpcErr.Error() {
		t.Fatalf("expected rpcError preserved verbatim, got %v", got)
	}

	dlErr := wrapCodexRPCErr("initialize", context.DeadlineExceeded)
	if !errors.Is(dlErr, context.DeadlineExceeded) || !strings.Contains(dlErr.Error(), "Codex initialize timed out") {
		t.Fatalf("expected wrapped deadline error with method name, got %v", dlErr)
	}

	plain := errors.New("broken pipe")
	genErr := wrapCodexRPCErr("thread/start", plain)
	if !errors.Is(genErr, plain) || !strings.Contains(genErr.Error(), "Codex thread/start failed") {
		t.Fatalf("expected wrapped generic error with method name, got %v", genErr)
	}
}

func TestPrepareCodexProbeHomeZeroIntrusion(t *testing.T) {
	fakeHome := t.TempDir()
	t.Setenv("HOME", fakeHome)
	t.Setenv("USERPROFILE", fakeHome)
	t.Setenv("CODEX_SQLITE_HOME", filepath.Join(fakeHome, ".codex"))

	hostCodex := filepath.Join(fakeHome, ".codex")
	if err := os.MkdirAll(filepath.Join(hostCodex, "sessions"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(hostCodex, "auth.json"), []byte(`{"tokens":{}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(hostCodex, "config.toml"), []byte("model = \"gpt-5.4\"\nmodel_reasoning_effort = \"high\"\nservice_tier = \"fast\"\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	dataDir := t.TempDir()
	overrides, cleanup := prepareCodexProbeHome(agent.WithDataDir(context.Background(), dataDir), nil)
	defer cleanup()

	wantProbeHome := filepath.Join(dataDir, "runtime-profiles", "codex", "probe")
	if len(overrides) != 1 || overrides[0].Key != "CODEX_HOME" || overrides[0].Value != wantProbeHome {
		t.Fatalf("expected CODEX_HOME=%q, got %+v", wantProbeHome, overrides)
	}
	if _, err := os.Lstat(filepath.Join(wantProbeHome, "auth.json")); err != nil {
		t.Fatalf("expected auth.json linked in probe home: %v", err)
	}
	if _, err := os.Lstat(filepath.Join(wantProbeHome, "sessions")); !os.IsNotExist(err) {
		t.Fatalf("probe home must NOT link host sessions dir (err=%v)", err)
	}
	if raw, err := os.ReadFile(filepath.Join(wantProbeHome, "config.toml")); err != nil || !strings.Contains(string(raw), "hooks = false") {
		t.Fatalf("expected minimal probe config.toml, got err=%v raw=%q", err, string(raw))
	}

	env := codexEnv(overrides)
	for _, kv := range env {
		if strings.HasPrefix(kv, "CODEX_SQLITE_HOME=") {
			t.Fatalf("codexEnv must strip inherited CODEX_SQLITE_HOME: %v", kv)
		}
	}

	def, ok := readHostCodexConfigDefaults()
	if !ok || def.Model != "gpt-5.4" || def.Effort != domain.EffortHigh || def.ServiceTier != domain.TierFast {
		t.Fatalf("expected host codex config defaults read-only, got ok=%v def=%+v", ok, def)
	}
}

func TestBuildArgsSubagentReadOnly(t *testing.T) {
	args, params, err := BuildArgs(domain.Thread{
		Role:           "subagent-readonly",
		Runtime:        "codex",
		Model:          "gpt-6.2-astra",
		Effort:         domain.EffortHigh,
		PermissionMode: domain.ModeFullAccess,
		Worktree:       "/repo",
	}, domain.RuntimeConfig{
		Mode:      domain.ModeFullAccess,
		ExtraArgs: "-c sandbox_mode=danger-full-access -c approval_policy=on-request",
	}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if params["approvalPolicy"] != "never" || params["sandbox"] != "read-only" || params["model"] != "gpt-6.2-astra" {
		t.Fatalf("unexpected subagent-readonly RPC params: %+v", params)
	}
	if !slices.Contains(args, "model_reasoning_effort=high") {
		t.Fatalf("expected effort=high: %v", args)
	}
	// Enforced subagent-readonly flags MUST appear after conflicting ExtraArgs.
	roIdx := slices.Index(args, "sandbox_mode=read-only")
	fullIdx := slices.Index(args, "sandbox_mode=danger-full-access")
	apNever := slices.Index(args, "approval_policy=never")
	apReq := slices.Index(args, "approval_policy=on-request")
	if roIdx < 0 || fullIdx < 0 || roIdx < fullIdx || apNever < 0 || apReq < 0 || apNever < apReq {
		t.Fatalf("expected subagent-readonly flags after ExtraArgs overrides: %v", args)
	}
	if goruntime.GOOS == "windows" {
		wsIdx := slices.Index(args, "windows.sandbox=unelevated")
		if wsIdx < 0 || wsIdx < roIdx {
			t.Fatalf("expected windows.sandbox=unelevated on Windows after ExtraArgs: %v", args)
		}
	}
}

type askTestSink struct {
	updates   []agent.Update
	approvals []agent.ApprovalRequest
	resolved  []struct{ id, state string }
}

func (s *askTestSink) Bound(string, string) error { return nil }
func (s *askTestSink) Started(string) error       { return nil }
func (s *askTestSink) Update(u agent.Update) error {
	s.updates = append(s.updates, u)
	return nil
}
func (s *askTestSink) Approval(req agent.ApprovalRequest) error {
	s.approvals = append(s.approvals, req)
	return nil
}
func (s *askTestSink) ApprovalResolved(id, state string) error {
	s.resolved = append(s.resolved, struct{ id, state string }{id: id, state: state})
	return nil
}

func TestCodexNonBlockingRequestUserInputPreservedOnTurnComplete(t *testing.T) {
	sink := &askTestSink{}
	r := &run{
		thread:    "root-thr",
		turn:      "root-turn",
		sink:      sink,
		pending:   make(map[string]pendingApproval),
		subagents: make(map[string]*subAgentState),
		speed:     agent.NewSpeedTracker(time.Now(), ""),
	}

	reqEnv := envelope{
		ID:     json.RawMessage(`42`),
		Method: "item/tool/requestUserInput",
		Params: json.RawMessage(`{
			"threadId": "root-thr",
			"turnId": "root-turn",
			"itemId": "ask-item-1",
			"isBlocking": false,
			"autoResolutionMs": 45000,
			"questions": [
				{
					"id": "deploy_env",
					"header": "Target",
					"question": "Which environment should I prepare next?",
					"isOther": true,
					"options": [
						{"label": "Staging", "description": "Deploy to staging first"},
						{"label": "Production", "description": "Prepare release artifact"}
					]
				}
			]
		}`),
	}
	if _, err := r.handle(context.Background(), reqEnv); err != nil {
		t.Fatalf("handle non-blocking requestUserInput failed: %v", err)
	}
	if len(sink.approvals) != 1 {
		t.Fatalf("expected 1 approval emitted, got %d", len(sink.approvals))
	}
	gotReq := sink.approvals[0]
	if gotReq.Method != "item/tool/requestUserInput" {
		t.Fatalf("unexpected method %q", gotReq.Method)
	}
	ttl := gotReq.ExpiresAt.Sub(time.Now())
	if ttl < 35*time.Second || ttl > 55*time.Second {
		t.Fatalf("expected TTL derived from autoResolutionMs=45000, got %v", ttl)
	}
	var summary struct {
		IsBlocking       *bool  `json:"isBlocking"`
		AutoResolutionMs uint64 `json:"autoResolutionMs"`
		Questions        []struct {
			ID       string `json:"id"`
			Question string `json:"question"`
		} `json:"questions"`
	}
	if err := json.Unmarshal([]byte(gotReq.Summary), &summary); err != nil {
		t.Fatalf("invalid summary JSON: %v (%s)", err, gotReq.Summary)
	}
	if summary.IsBlocking == nil || *summary.IsBlocking || summary.AutoResolutionMs != 45000 || len(summary.Questions) != 1 {
		t.Fatalf("expected isBlocking=false and autoResolutionMs=45000 preserved in Summary, got %+v", summary)
	}
	if len(r.pending) != 1 || !r.pending[gotReq.ID].nonBlocking {
		t.Fatalf("expected pending nonBlocking entry tracked, got %+v", r.pending)
	}

	// Main turn completes while the user hasn't answered the non-blocking ask yet.
	out, err := r.handle(context.Background(), envelope{
		Method: "turn/completed",
		Params: json.RawMessage(`{"threadId":"root-thr","turn":{"id":"root-turn","status":"completed"}}`),
	})
	if err != nil || out == nil || out.State != domain.Completed {
		t.Fatalf("expected turn/completed outcome, got out=%+v err=%v", out, err)
	}
	if len(r.pending) != 0 {
		t.Fatalf("expected non-blocking pending map cleared on turn/completed so warm pool stays reusable, got %+v", r.pending)
	}
	if len(sink.resolved) != 1 || sink.resolved[0].id != gotReq.ID || sink.resolved[0].state != "resolved" {
		t.Fatalf("expected non-blocking approval handed off and resolved cleanly, got %+v", sink.resolved)
	}
	var asyncEv *agent.Update
	for i := range sink.updates {
		if sink.updates[i].Kind == "event" && sink.updates[i].Title == "async_user_input" {
			asyncEv = &sink.updates[i]
			break
		}
	}
	if asyncEv == nil || asyncEv.ID != "async-ask-ask-item-1" || !strings.Contains(asyncEv.Text, "Which environment should I prepare next?") {
		t.Fatalf("expected unanswered non-blocking question persisted as async_user_input event, got updates=%+v", sink.updates)
	}
}

func TestCodexAsyncAgentMessageQuestions(t *testing.T) {
	sink := &askTestSink{}
	r := &run{
		thread:    "root-thr",
		turn:      "root-turn",
		sink:      sink,
		pending:   make(map[string]pendingApproval),
		subagents: make(map[string]*subAgentState),
		speed:     agent.NewSpeedTracker(time.Now(), ""),
	}

	// 1. Async agentMessage carrying BOTH explanatory prose and structured questions
	withProse := envelope{
		Method: "item/completed",
		Params: json.RawMessage(`{
			"threadId": "root-thr",
			"turnId": "root-turn",
			"item": {
				"type": "agentMessage",
				"id": "msg-async-1",
				"delivery": "async",
				"phase": "commentary",
				"text": "I am continuing the build while checking your preference.",
				"questions": [
					{
						"title": "Include source maps in release build?",
						"options": ["Yes, keep source maps", "No, strip them"]
					}
				]
			}
		}`),
	}
	if _, err := r.handle(context.Background(), withProse); err != nil {
		t.Fatalf("handle async agentMessage with prose failed: %v", err)
	}
	if len(sink.updates) != 2 {
		t.Fatalf("expected assistant update + async_user_input event, got %d: %+v", len(sink.updates), sink.updates)
	}
	if sink.updates[0].Kind != "assistant" || !strings.Contains(sink.updates[0].Text, "continuing the build") {
		t.Fatalf("expected prose emitted as assistant message, got %+v", sink.updates[0])
	}
	ev1 := sink.updates[1]
	if ev1.ID != "async-ask-msg-async-1" || ev1.Kind != "event" || ev1.Title != "async_user_input" {
		t.Fatalf("unexpected async_user_input event metadata: %+v", ev1)
	}
	var body struct {
		IsBlocking bool   `json:"isBlocking"`
		Delivery   string `json:"delivery"`
		Questions  []struct {
			ID       string `json:"id"`
			Question string `json:"question"`
			IsOther  bool   `json:"isOther"`
			Options  []struct {
				Label string `json:"label"`
			} `json:"options"`
		} `json:"questions"`
	}
	if err := json.Unmarshal([]byte(ev1.Text), &body); err != nil {
		t.Fatalf("unmarshal async_user_input payload: %v", err)
	}
	if body.IsBlocking || body.Delivery != "async" || len(body.Questions) != 1 ||
		body.Questions[0].Question != "Include source maps in release build?" || !body.Questions[0].IsOther ||
		len(body.Questions[0].Options) != 2 || body.Questions[0].Options[0].Label != "Yes, keep source maps" {
		t.Fatalf("unexpected normalized async questions payload: %+v", body)
	}

	// 2. Question-only async agentMessage (empty text) must NOT emit a blank assistant bubble
	questionOnly := envelope{
		Method: "item/completed",
		Params: json.RawMessage(`{
			"threadId": "root-thr",
			"turnId": "root-turn",
			"item": {
				"type": "agentMessage",
				"id": "msg-async-2",
				"delivery": "async",
				"text": "",
				"questions": [
					{"title": "Any extra notes?"}
				]
			}
		}`),
	}
	if _, err := r.handle(context.Background(), questionOnly); err != nil {
		t.Fatalf("handle question-only async agentMessage failed: %v", err)
	}
	if len(sink.updates) != 3 || sink.updates[2].Kind != "event" || sink.updates[2].ID != "async-ask-msg-async-2" {
		t.Fatalf("expected only async_user_input event for empty-text async agentMessage, got %+v", sink.updates[2:])
	}
}
