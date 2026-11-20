package codex

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	"akivli/internal/domain"
	agent "akivli/internal/runtime"
)

func TestMain(m *testing.M) {
	if len(os.Args) > 1 && os.Args[1] == "app-server" {
		if err := serveFixture(); err != nil {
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
			if m.Method == "thread/resume" {
				var p struct{ ThreadID string }
				if json.Unmarshal(m.Params, &p) != nil || p.ThreadID != "native-thread" {
					return fmt.Errorf("incorrect explicit session recovery")
				}
				resumed = true
			}
			if err := reply(map[string]any{"thread": map[string]string{"id": "native-thread"}, "model": "fixture-model"}); err != nil {
				return err
			}
		case "turn/start":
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
	spec := agent.Spec{Thread: domain.Thread{Worktree: t.TempDir()}, Run: domain.Run{ID: "fixture", Input: "hello"}}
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
	got, _ = run(true)
	if got.State != domain.Interrupted {
		t.Fatalf("provider did not confirm interruption: %+v", got)
	}
}

func TestBuildArgsModesAndPreview(t *testing.T) {
	// Default mode (empty) resolves to full-access (T3 Code & Synara default)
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
	if strings.Contains(strings.Join(stdArgs, " "), "service_tier=ultrafast") || stdParams["serviceTier"] != nil {
		t.Fatalf("explicit standard tier should override runtime ultrafast: args=%v params=%+v", stdArgs, stdParams)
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
