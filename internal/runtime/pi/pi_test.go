package pi

import (
	"bufio"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

// TestMain lets the compiled test binary act as a deterministic fake `pi` CLI
// when KEPHAL_FAKE_PI=1 is set in the child environment.
func TestMain(m *testing.M) {
	if os.Getenv("KEPHAL_FAKE_PI") == "1" {
		os.Exit(runFakePiCLI(os.Args[1:]))
	}
	os.Exit(m.Run())
}

func runFakePiCLI(args []string) int {
	if slices.Contains(args, "--version") {
		fmt.Println("0.67.2")
		return 0
	}
	if slices.Contains(args, "--list-models") {
		fmt.Println("provider    model                 context  max-out  thinking  images")
		fmt.Println("anthropic   claude-sonnet-4-5     200K     64K      yes       yes")
		fmt.Println("openai      gpt-5                 272K     32K      yes       yes")
		return 0
	}
	if !slices.Contains(args, "rpc") {
		fmt.Fprintln(os.Stderr, "expected --mode rpc")
		return 2
	}

	// Track process spawns when a counter file is configured.
	if spawnFile := os.Getenv("KEPHAL_FAKE_PI_SPAWNS"); spawnFile != "" {
		f, err := os.OpenFile(spawnFile, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
		if err == nil {
			_, _ = fmt.Fprintln(f, "spawn")
			_ = f.Close()
		}
	}

	sessionFile := filepath.Join(os.TempDir(), "fake-pi-session.jsonl")
	for i := 0; i < len(args)-1; i++ {
		if args[i] == "--session" && args[i+1] != "" {
			sessionFile = args[i+1]
		}
	}
	_ = os.WriteFile(sessionFile, []byte(`{"type":"session","id":"sess-1"}`+"\n"), 0o600)

	scenario := os.Getenv("KEPHAL_FAKE_PI_SCENARIO")
	var (
		writeMu       sync.Mutex
		activeModel   = map[string]any{"id": "claude-sonnet-4-5", "name": "Claude Sonnet 4.5", "provider": "anthropic", "reasoning": true, "contextWindow": 200000, "maxTokens": 64000, "input": []string{"text", "image"}}
		thinkingLevel = "medium"
		uiCh          = make(chan map[string]any, 4)
		steerCh       = make(chan string, 4)
		abortCh       = make(chan struct{}, 4)
	)
	emit := func(v any) {
		b, _ := json.Marshal(v)
		writeMu.Lock()
		_, _ = os.Stdout.Write(append(b, '\n'))
		writeMu.Unlock()
	}

	scanner := bufio.NewScanner(os.Stdin)
	scanner.Buffer(make([]byte, 64<<10), 4<<20)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}
		var cmd map[string]any
		if json.Unmarshal([]byte(line), &cmd) != nil {
			continue
		}
		typ, _ := cmd["type"].(string)
		id, _ := cmd["id"].(string)

		switch typ {
		case "extension_ui_response":
			uiCh <- cmd

		case "get_state":
			emit(map[string]any{
				"id": id, "type": "response", "command": "get_state", "success": true,
				"data": map[string]any{
					"model":                 activeModel,
					"thinkingLevel":         thinkingLevel,
					"isStreaming":           false,
					"isCompacting":          false,
					"steeringMode":          "one-at-a-time",
					"followUpMode":          "one-at-a-time",
					"sessionFile":           sessionFile,
					"sessionId":             "sess-1",
					"autoCompactionEnabled": true,
					"messageCount":          0,
					"pendingMessageCount":   0,
				},
			})

		case "get_available_models":
			emit(map[string]any{
				"id": id, "type": "response", "command": "get_available_models", "success": true,
				"data": map[string]any{
					"models": []map[string]any{
						activeModel,
						{
							"id": "gpt-5", "name": "GPT-5", "provider": "openai",
							"reasoning": true, "contextWindow": 272000, "maxTokens": 32000,
							"thinkingLevelMap": map[string]any{"xhigh": "xhigh", "max": "max"},
							"input":            []string{"text", "image"},
						},
					},
				},
			})

		case "get_available_thinking_levels":
			emit(map[string]any{
				"id": id, "type": "response", "command": "get_available_thinking_levels", "success": true,
				"data": map[string]any{"levels": []string{"off", "minimal", "low", "medium", "high", "xhigh"}},
			})

		case "set_model":
			prov, _ := cmd["provider"].(string)
			mid, _ := cmd["modelId"].(string)
			if scenario == "reject-model" {
				emit(map[string]any{"id": id, "type": "response", "command": "set_model", "success": false, "error": "model unavailable"})
				continue
			}
			activeModel = map[string]any{
				"id": mid, "name": mid, "provider": prov,
				"reasoning": true, "contextWindow": 272000,
			}
			emit(map[string]any{"id": id, "type": "response", "command": "set_model", "success": true, "data": activeModel})

		case "set_thinking_level":
			if lv, ok := cmd["level"].(string); ok {
				thinkingLevel = lv
			}
			emit(map[string]any{"id": id, "type": "response", "command": "set_thinking_level", "success": true})

		case "get_commands":
			emit(map[string]any{
				"id": id, "type": "response", "command": "get_commands", "success": true,
				"data": map[string]any{
					"commands": []map[string]any{
						{"name": "review", "description": "Review repository changes", "source": "prompt", "sourceInfo": map[string]any{"scope": "user", "path": "/tmp/review.md"}},
					},
				},
			})

		case "get_session_stats":
			emit(map[string]any{
				"id": id, "type": "response", "command": "get_session_stats", "success": true,
				"data": map[string]any{
					"tokens":       map[string]any{"input": 1200, "output": 320, "cacheRead": 400, "cacheWrite": 100, "total": 2020},
					"cost":         0.012,
					"contextUsage": map[string]any{"tokens": 1700, "contextWindow": 200000, "percent": 0.85},
				},
			})

		case "compact":
			emit(map[string]any{"type": "compaction_start", "reason": "manual"})
			emit(map[string]any{
				"type": "compaction_end", "reason": "manual", "aborted": false, "willRetry": false,
				"result": map[string]any{"summary": "Short summary", "tokensBefore": 48000, "estimatedTokensAfter": 9000},
			})
			emit(map[string]any{
				"id": id, "type": "response", "command": "compact", "success": true,
				"data": map[string]any{"summary": "Short summary", "tokensBefore": 48000, "estimatedTokensAfter": 9000},
			})

		case "steer":
			msg, _ := cmd["message"].(string)
			emit(map[string]any{"id": id, "type": "response", "command": "steer", "success": true, "data": map[string]any{"disposition": "queued"}})
			steerCh <- msg

		case "clear_queue":
			emit(map[string]any{"id": id, "type": "response", "command": "clear_queue", "success": true, "data": map[string]any{"steering": []string{}, "followUp": []string{}}})

		case "abort":
			emit(map[string]any{"id": id, "type": "response", "command": "abort", "success": true})
			select {
			case abortCh <- struct{}{}:
			default:
			}

		case "prompt":
			msg, _ := cmd["message"].(string)
			if scenario == "handled" {
				emit(map[string]any{"id": id, "type": "response", "command": "prompt", "success": true, "data": map[string]any{"disposition": "handled"}})
				continue
			}
			emit(map[string]any{"id": id, "type": "response", "command": "prompt", "success": true, "data": map[string]any{"disposition": "started"}})

			go func(promptText string) {
				emit(map[string]any{"type": "agent_start"})
				emit(map[string]any{"type": "turn_start"})
				emit(map[string]any{"type": "message_start", "message": map[string]any{"role": "assistant"}})

				switch scenario {
				case "steer":
					emit(map[string]any{"type": "message_update", "assistantMessageEvent": map[string]any{"type": "text_delta", "contentIndex": 0, "delta": "working..."}})
					select {
					case s := <-steerCh:
						emit(map[string]any{"type": "message_update", "assistantMessageEvent": map[string]any{"type": "text_delta", "contentIndex": 0, "delta": " steered:" + s}})
					case <-time.After(3 * time.Second):
					}
					emit(map[string]any{"type": "message_end", "message": map[string]any{"role": "assistant", "stopReason": "stop"}})
					emit(map[string]any{"type": "agent_end", "messages": []any{}, "willRetry": false})
					emit(map[string]any{"type": "agent_settled", "aborted": false})

				case "cancel":
					emit(map[string]any{"type": "message_update", "assistantMessageEvent": map[string]any{"type": "text_delta", "contentIndex": 0, "delta": "starting..."}})
					select {
					case <-abortCh:
						emit(map[string]any{"type": "message_end", "message": map[string]any{"role": "assistant", "stopReason": "aborted"}})
						emit(map[string]any{"type": "agent_end", "messages": []any{}, "willRetry": false})
						emit(map[string]any{"type": "agent_settled", "aborted": true})
					case <-time.After(4 * time.Second):
					}

				case "approval":
					emit(map[string]any{"type": "extension_ui_request", "id": "ui-confirm-1", "method": "confirm", "title": "Allow bash?", "message": "rm -rf /tmp/demo"})
					resp := <-uiCh
					confirmed, _ := resp["confirmed"].(bool)
					emit(map[string]any{"type": "extension_ui_request", "id": "ui-select-2", "method": "select", "title": "Pick target", "options": []string{"staging", "prod"}})
					resp2 := <-uiCh
					val, _ := resp2["value"].(string)
					emit(map[string]any{"type": "message_update", "assistantMessageEvent": map[string]any{"type": "text_delta", "contentIndex": 0, "delta": fmt.Sprintf("confirmed=%v choice=%s", confirmed, val)}})
					emit(map[string]any{"type": "message_end", "message": map[string]any{"role": "assistant", "stopReason": "stop"}})
					emit(map[string]any{"type": "agent_end", "messages": []any{}, "willRetry": false})
					emit(map[string]any{"type": "agent_settled", "aborted": false})

				case "legacy_no_settled":
					emit(map[string]any{"type": "message_update", "assistantMessageEvent": map[string]any{"type": "text_delta", "contentIndex": 0, "delta": "legacy ok"}})
					emit(map[string]any{"type": "message_end", "message": map[string]any{"role": "assistant", "stopReason": "stop"}})
					emit(map[string]any{"type": "agent_end", "messages": []any{}, "willRetry": false})

				default:
					emit(map[string]any{"type": "message_update", "assistantMessageEvent": map[string]any{"type": "thinking_delta", "contentIndex": 0, "delta": "analyzing code"}})
					emit(map[string]any{"type": "message_update", "assistantMessageEvent": map[string]any{"type": "thinking_end", "contentIndex": 0, "content": "analyzing code"}})
					emit(map[string]any{"type": "tool_execution_start", "toolCallId": "tc-1", "toolName": "edit", "args": map[string]any{"path": "main.go", "edits": []map[string]any{{"oldText": "old", "newText": "new"}}}})
					emit(map[string]any{"type": "tool_execution_end", "toolCallId": "tc-1", "toolName": "edit", "result": map[string]any{"content": []map[string]any{{"type": "text", "text": "Successfully edited main.go"}}}, "isError": false, "durationMs": 42})
					emit(map[string]any{
						"type":  "message_update",
						"usage": map[string]any{"input": 1000, "output": 120, "cacheRead": 400, "cacheWrite": 50, "totalTokens": 1570},
						"assistantMessageEvent": map[string]any{
							"type": "text_delta", "contentIndex": 1, "delta": "Done: " + promptText,
						},
					})
					emit(map[string]any{
						"type": "message_end",
						"message": map[string]any{
							"role":       "assistant",
							"provider":   activeModel["provider"],
							"model":      activeModel["id"],
							"stopReason": "stop",
							"usage":      map[string]any{"input": 1000, "output": 120, "cacheRead": 400, "cacheWrite": 50, "totalTokens": 1570},
						},
					})
					emit(map[string]any{"type": "agent_end", "messages": []any{}, "willRetry": false})
					emit(map[string]any{"type": "agent_settled", "aborted": false})
				}
			}(msg)
		}
	}
	return 0
}

type recordSink struct {
	mu        sync.Mutex
	boundID   string
	boundMod  string
	started   bool
	updates   []agent.Update
	approvals []agent.ApprovalRequest
	resolved  map[string]string
	onApprove func(agent.ApprovalRequest)
	onUpdate  func(agent.Update)
}

func (s *recordSink) Bound(id, model string) error {
	s.mu.Lock()
	s.boundID, s.boundMod = id, model
	s.mu.Unlock()
	return nil
}

func (s *recordSink) Started(string) error {
	s.mu.Lock()
	s.started = true
	s.mu.Unlock()
	return nil
}

func (s *recordSink) Update(u agent.Update) error {
	s.mu.Lock()
	s.updates = append(s.updates, u)
	cb := s.onUpdate
	s.mu.Unlock()
	if cb != nil {
		cb(u)
	}
	return nil
}

func (s *recordSink) Approval(a agent.ApprovalRequest) error {
	s.mu.Lock()
	s.approvals = append(s.approvals, a)
	cb := s.onApprove
	s.mu.Unlock()
	if cb != nil {
		cb(a)
	}
	return nil
}

func (s *recordSink) ApprovalResolved(id, state string) error {
	s.mu.Lock()
	if s.resolved == nil {
		s.resolved = map[string]string{}
	}
	s.resolved[id] = state
	s.mu.Unlock()
	return nil
}

func (s *recordSink) textByKind(kind string) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	var b strings.Builder
	for _, u := range s.updates {
		if u.Kind == kind && u.Text != "" {
			if u.Append {
				b.WriteString(u.Text)
			} else {
				b.Reset()
				b.WriteString(u.Text)
			}
		}
	}
	return b.String()
}

func fakePiConfig(t *testing.T, extraEnv ...domain.EnvVar) domain.RuntimeConfig {
	t.Helper()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	env := append([]domain.EnvVar{{Key: "KEPHAL_FAKE_PI", Value: "1"}}, extraEnv...)
	return domain.RuntimeConfig{
		Executable: exe,
		Env:        env,
	}
}

func TestPiProbeAndAccount(t *testing.T) {
	home := t.TempDir()
	agentDir := filepath.Join(home, ".pi", "agent")
	if err := os.MkdirAll(agentDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(agentDir, "auth.json"), []byte(`{"openai-codex":{"type":"oauth","access":"tok","refresh":"ref","expires":9999999999}}`), 0o600); err != nil {
		t.Fatal(err)
	}

	ad := NewAdapter("")
	defer ad.Close()
	cfg := fakePiConfig(t,
		domain.EnvVar{Key: "HOME", Value: home},
		domain.EnvVar{Key: "USERPROFILE", Value: home},
		domain.EnvVar{Key: "CODEX_HOME", Value: filepath.Join(home, ".codex")},
		domain.EnvVar{Key: "PI_CODING_AGENT_DIR", Value: agentDir},
		domain.EnvVar{Key: "DEEPSEEK_API_KEY", Value: "sk-test"},
	)

	info := ad.ProbeWith(agent.WithDataDir(context.Background(), t.TempDir()), cfg)
	if !info.Available {
		t.Fatalf("expected Pi available, diagnostic=%q", info.Diagnostic)
	}
	if info.Version != "0.67.2" {
		t.Fatalf("unexpected version %q", info.Version)
	}
	if len(info.Models) != 2 {
		t.Fatalf("expected 2 models, got %+v", info.Models)
	}
	if !info.Models[0].IsDefault || info.Models[0].ID != "anthropic/claude-sonnet-4-5" {
		t.Fatalf("expected default anthropic/claude-sonnet-4-5 first, got %+v", info.Models[0])
	}
	if !slices.Contains(info.Models[1].Efforts, domain.EffortXHigh) || !slices.Contains(info.Models[1].Efforts, domain.EffortMax) {
		t.Fatalf("expected xhigh+max thinking support for gpt-5, got %+v", info.Models[1].Efforts)
	}
	if len(info.Commands) != 1 || info.Commands[0].Name != "review" {
		t.Fatalf("expected probed command 'review', got %+v", info.Commands)
	}
	if info.Account == nil || !info.Account.LoggedIn || info.Account.AuthMethod != "oauth+api_key" {
		t.Fatalf("unexpected account info: %+v", info.Account)
	}
}

func TestPiExecuteStreamToolAndPoolReuse(t *testing.T) {
	spawnFile := filepath.Join(t.TempDir(), "spawns.log")
	ad := NewAdapter("")
	defer ad.Close()

	cfg := fakePiConfig(t, domain.EnvVar{Key: "KEPHAL_FAKE_PI_SPAWNS", Value: spawnFile})
	worktree := t.TempDir()

	// Turn 1: fresh launch + thinking + edit tool + assistant text + usage.
	sink1 := &recordSink{}
	out1 := ad.Execute(context.Background(), agent.Spec{
		Thread: domain.Thread{ID: "thr-1", Runtime: "pi", Model: "openai/gpt-5", Effort: domain.EffortHigh, Worktree: worktree},
		Run:    domain.Run{ID: "run-1", Input: "hello pi"},
		Config: cfg,
	}, sink1, make(chan agent.Control, 4))
	if out1.State != domain.Completed {
		t.Fatalf("turn 1 failed: %+v", out1)
	}
	if sink1.boundID == "" || sink1.boundMod != "openai/gpt-5" {
		t.Fatalf("unexpected bound session=%q model=%q", sink1.boundID, sink1.boundMod)
	}
	if got := sink1.textByKind("reasoning"); got != "analyzing code" {
		t.Fatalf("unexpected reasoning text %q", got)
	}
	if got := sink1.textByKind("assistant"); got != "Done: hello pi" {
		t.Fatalf("unexpected assistant text %q", got)
	}
	hasTool := false
	hasUsage := false
	for _, u := range sink1.updates {
		if u.Kind == "tool" && u.Title == "edit" && strings.Contains(u.Text, `"oldText":"old"`) {
			hasTool = true
		}
		if u.Kind == "usage" && strings.Contains(u.Text, `"total_tokens"`) {
			hasUsage = true
		}
	}
	if !hasTool || !hasUsage {
		t.Fatalf("expected tool and usage updates, got tool=%v usage=%v updates=%+v", hasTool, hasUsage, sink1.updates)
	}

	// Turn 2 on same thread + sessionRef should reuse warm pooled process.
	sink2 := &recordSink{}
	out2 := ad.Execute(context.Background(), agent.Spec{
		Thread: domain.Thread{ID: "thr-1", Runtime: "pi", ProviderID: sink1.boundID, Model: "openai/gpt-5", Effort: domain.EffortHigh, Worktree: worktree},
		Run:    domain.Run{ID: "run-2", Input: "second turn"},
		Config: cfg,
	}, sink2, make(chan agent.Control, 4))
	if out2.State != domain.Completed || sink2.textByKind("assistant") != "Done: second turn" {
		t.Fatalf("turn 2 unexpected: out=%+v text=%q", out2, sink2.textByKind("assistant"))
	}
	rawSpawns, _ := os.ReadFile(spawnFile)
	if lines := strings.Fields(string(rawSpawns)); len(lines) != 1 {
		t.Fatalf("expected warm pool reuse (1 spawn), got %d spawns", len(lines))
	}
}

func TestPiRoutesQualifiedProviderModelOnStart(t *testing.T) {
	for _, scenario := range []string{"", "reject-model"} {
		t.Run(scenario, func(t *testing.T) {
			ad := NewAdapter("")
			defer ad.Close()
			p := domain.CustomModelProvider{
				ID: "magpie", API: domain.ProviderAPIMagpie, BaseURL: "http://127.0.0.1:3425",
				Enabled: true, Agents: []string{"pi"},
				Models: []domain.CustomModelEntry{{ID: "magpie/nested", Enabled: true}},
			}
			spec := agent.Spec{
				Thread:         domain.Thread{ID: "thr-provider", Runtime: "pi", Model: "magpie/nested", Worktree: t.TempDir()},
				Run:            domain.Run{ID: "run-provider", Input: "hello provider"},
				Config:         fakePiConfig(t, domain.EnvVar{Key: "KEPHAL_FAKE_PI_SCENARIO", Value: scenario}),
				ModelProviders: []domain.CustomModelProvider{p},
			}
			sink := &recordSink{}
			out := ad.Execute(t.Context(), spec, sink, make(chan agent.Control, 4))
			if scenario == "reject-model" {
				if out.State != domain.Failed || !strings.Contains(out.Detail, "model unavailable") || sink.textByKind("assistant") != "" {
					t.Fatalf("a rejected provider model must fail before sending a prompt: %+v", out)
				}
			} else if out.State != domain.Completed || sink.boundMod != "magpie/magpie/nested" {
				t.Fatalf("Pi did not bind to the exact provider and upstream ID: outcome=%+v model=%q", out, sink.boundMod)
			}
		})
	}
}

func TestPiSteerCancelApprovalAndCompact(t *testing.T) {
	worktree := t.TempDir()

	t.Run("steer", func(t *testing.T) {
		ad := NewAdapter("")
		defer ad.Close()
		controls := make(chan agent.Control, 4)
		sent := false
		sink := &recordSink{
			onUpdate: func(u agent.Update) {
				if !sent && u.Kind == "assistant" && strings.Contains(u.Text, "working") {
					sent = true
					controls <- agent.Control{Kind: "steer", ID: "st-1", Text: "change course"}
				}
			},
		}
		out := ad.Execute(context.Background(), agent.Spec{
			Thread: domain.Thread{ID: "thr-steer", Runtime: "pi", Worktree: worktree},
			Run:    domain.Run{ID: "run-steer", Input: "go"},
			Config: fakePiConfig(t, domain.EnvVar{Key: "KEPHAL_FAKE_PI_SCENARIO", Value: "steer"}),
		}, sink, controls)
		if out.State != domain.Completed {
			t.Fatalf("steer failed: %+v", out)
		}
		if !strings.Contains(sink.textByKind("assistant"), "steered:change course") {
			t.Fatalf("expected steered text, got %q", sink.textByKind("assistant"))
		}
	})

	t.Run("cancel", func(t *testing.T) {
		ad := NewAdapter("")
		defer ad.Close()
		controls := make(chan agent.Control, 4)
		sent := false
		sink := &recordSink{
			onUpdate: func(u agent.Update) {
				if !sent && u.Kind == "assistant" {
					sent = true
					controls <- agent.Control{Kind: "cancel"}
				}
			},
		}
		out := ad.Execute(context.Background(), agent.Spec{
			Thread: domain.Thread{ID: "thr-cancel", Runtime: "pi", Worktree: worktree},
			Run:    domain.Run{ID: "run-cancel", Input: "go"},
			Config: fakePiConfig(t, domain.EnvVar{Key: "KEPHAL_FAKE_PI_SCENARIO", Value: "cancel"}),
		}, sink, controls)
		if out.State != domain.Interrupted {
			t.Fatalf("expected Interrupted, got %+v", out)
		}
	})

	t.Run("extension_ui_confirm_and_select", func(t *testing.T) {
		ad := NewAdapter("")
		defer ad.Close()
		controls := make(chan agent.Control, 4)
		sink := &recordSink{
			onApprove: func(a agent.ApprovalRequest) {
				if a.Method == "item/tool/requestUserInput" {
					controls <- agent.Control{Kind: "approval", ID: a.ID, Decision: `answer:{"q1":["prod"]}`}
				} else {
					controls <- agent.Control{Kind: "approval", ID: a.ID, Decision: "accept"}
				}
			},
		}
		out := ad.Execute(context.Background(), agent.Spec{
			Thread: domain.Thread{ID: "thr-ui", Runtime: "pi", Worktree: worktree},
			Run:    domain.Run{ID: "run-ui", Input: "deploy"},
			Config: fakePiConfig(t, domain.EnvVar{Key: "KEPHAL_FAKE_PI_SCENARIO", Value: "approval"}),
		}, sink, controls)
		if out.State != domain.Completed {
			t.Fatalf("approval flow failed: %+v", out)
		}
		if got := sink.textByKind("assistant"); got != "confirmed=true choice=prod" {
			t.Fatalf("unexpected dialog result: %q", got)
		}
	})

	t.Run("compact_and_missing_session", func(t *testing.T) {
		ad := NewAdapter("")
		defer ad.Close()
		sink := &recordSink{}
		out := ad.Execute(context.Background(), agent.Spec{
			Thread: domain.Thread{ID: "thr-compact", Runtime: "pi", Worktree: worktree},
			Run:    domain.Run{ID: "run-compact", Input: "/compact focus on tests"},
			Config: fakePiConfig(t),
		}, sink, make(chan agent.Control, 4))
		if out.State != domain.Completed {
			t.Fatalf("compact failed: %+v", out)
		}

		missing := ad.Execute(context.Background(), agent.Spec{
			Thread: domain.Thread{ID: "thr-miss", Runtime: "pi", ProviderID: filepath.Join(worktree, "does-not-exist.jsonl"), Worktree: worktree},
			Run:    domain.Run{ID: "run-miss", Input: "hi"},
			Config: fakePiConfig(t),
		}, &recordSink{}, make(chan agent.Control, 4))
		if !missing.SessionNotFound {
			t.Fatalf("expected SessionNotFound=true for missing session file, got %+v", missing)
		}
	})

	t.Run("legacy_and_handled", func(t *testing.T) {
		ad := NewAdapter("")
		defer ad.Close()
		sink := &recordSink{}
		out := ad.Execute(context.Background(), agent.Spec{
			Thread: domain.Thread{ID: "thr-leg", Runtime: "pi", Worktree: worktree},
			Run:    domain.Run{ID: "run-leg", Input: "hi"},
			Config: fakePiConfig(t, domain.EnvVar{Key: "KEPHAL_FAKE_PI_SCENARIO", Value: "legacy_no_settled"}),
		}, sink, make(chan agent.Control, 4))
		if out.State != domain.Completed || sink.textByKind("assistant") != "legacy ok" {
			t.Fatalf("legacy settle failed: out=%+v text=%q", out, sink.textByKind("assistant"))
		}

		outH := ad.Execute(context.Background(), agent.Spec{
			Thread: domain.Thread{ID: "thr-handled", Runtime: "pi", Worktree: worktree},
			Run:    domain.Run{ID: "run-handled", Input: "/custom"},
			Config: fakePiConfig(t, domain.EnvVar{Key: "KEPHAL_FAKE_PI_SCENARIO", Value: "handled"}),
		}, &recordSink{}, make(chan agent.Control, 4))
		if outH.State != domain.Completed {
			t.Fatalf("handled disposition failed: %+v", outH)
		}
	})
}

func TestPiPreviewAndHelpers(t *testing.T) {
	ad := NewAdapter("")
	preview := ad.Preview(domain.Thread{
		Runtime:        "pi",
		Model:          "anthropic/claude-sonnet-4-5",
		Effort:         domain.EffortHigh,
		PermissionMode: domain.ModeAutoAcceptEdits,
	}, domain.RuntimeConfig{ExtraArgs: "--tools +codemode"})
	if preview.Error != "" {
		t.Fatalf("unexpected preview error: %s", preview.Error)
	}
	if !strings.Contains(preview.CommandLine, "--mode rpc") || !strings.Contains(preview.CommandLine, "--tools +codemode") {
		t.Fatalf("unexpected preview command line: %s", preview.CommandLine)
	}
	if preview.RPCParams["protocol"] != "pi-rpc" || preview.RPCParams["thinkingLevel"] != "high" {
		t.Fatalf("unexpected RPCParams: %+v", preview.RPCParams)
	}

	models := parsePiListModels("provider  model  context  max-out  thinking  images\nanthropic claude-sonnet-4-5 200K 64K yes yes\n")
	if len(models) != 1 || models[0].ID != "anthropic/claude-sonnet-4-5" || len(models[0].Efforts) == 0 {
		t.Fatalf("unexpected parsed list models: %+v", models)
	}
}

func TestPiExtensionNotifyInfoCustomMessagesAndEvictAll(t *testing.T) {
	sink := &recordSink{}
	turn := &rpcTurn{sink: sink, tools: map[string]*rpcToolState{}, pending: map[string]rpcPendingUI{}}

	// Info-level extension notify should be forwarded to Kephal timeline notice events.
	turn.handleExtensionUI(rpcEnvelope{
		Type: "extension_ui_request",
		Raw:  []byte(`{"method":"notify","notifyType":"info","message":"Plugin ready"}`),
	})
	// Custom extension message with display=true should be forwarded.
	turn.handleMessageEnd([]byte(`{"message":{"role":"custom","customType":"my-ext","display":true,"content":"Command output"}}`))
	// Custom extension message with display=false should stay hidden.
	turn.handleMessageEnd([]byte(`{"message":{"role":"custom","customType":"my-ext","display":false,"content":"Hidden output"}}`))

	foundNotify, foundCustom, foundHidden := false, false, false
	for _, u := range sink.updates {
		if u.Kind == "event" && u.Title == "notice" && strings.Contains(u.Text, "Plugin ready") {
			foundNotify = true
		}
		if u.Kind == "event" && u.Title == "my-ext" && strings.Contains(u.Text, "Command output") {
			foundCustom = true
		}
		if strings.Contains(u.Text, "Hidden output") {
			foundHidden = true
		}
	}
	if !foundNotify || !foundCustom || foundHidden {
		t.Fatalf("unexpected extension event forwarding: notify=%v custom=%v hidden=%v updates=%+v",
			foundNotify, foundCustom, foundHidden, sink.updates)
	}

	// EvictAll marks in-use connections for eviction on release without closing the pool.
	pool := newRPCPool()
	inUse := &rpcConn{threadKey: "t-active", inUse: true}
	pool.entries["t-active"] = inUse
	pool.EvictAll()
	if !inUse.evictOnRelease || pool.closed {
		t.Fatalf("expected EvictAll to flag in-use conn and keep pool open: evict=%v closed=%v", inUse.evictOnRelease, pool.closed)
	}
}

func TestSubagentReadOnlyArgsRestrictToolsAndMCP(t *testing.T) {
	cfg := domain.RuntimeConfig{ExtraArgs: "--tools +codemode --tools=write -e builtin:mcp"}
	args, err := baseRPCArgs(domain.Thread{Role: "subagent-readonly", Model: "gpt-5"}, cfg, "")
	if err != nil {
		t.Fatal(err)
	}
	joined := strings.Join(args, " ")
	if strings.Contains(joined, "+codemode") || strings.Contains(joined, "write") || strings.Contains(joined, "builtin:mcp") {
		t.Fatalf("expected conflicting tool/mcp flags stripped for subagent-readonly, got %v", args)
	}
	if !strings.HasSuffix(joined, "--tools read,grep,find,ls --no-mcp") {
		t.Fatalf("expected trailing read-only tools and --no-mcp, got %v", args)
	}
	merged := mergePiProfileArgs(args, []string{"-e", "builtin:mcp", "-e", "/tmp/bridge.js"})
	enforced := enforcePiReadOnlyArgs(merged)
	enforcedJoined := strings.Join(enforced, " ")
	if strings.Contains(enforcedJoined, "builtin:mcp") || !strings.HasSuffix(enforcedJoined, "--tools read,grep,find,ls --no-mcp") {
		t.Fatalf("enforcePiReadOnlyArgs failed: %v", enforced)
	}
}

func TestPiServiceTierResolutionStateFileAndPreview(t *testing.T) {
	magpie := domain.CustomModelProvider{
		ID:      "magpie",
		Name:    "Magpie",
		API:     domain.ProviderAPIMagpie,
		BaseURL: "http://127.0.0.1:3425",
		Enabled: true,
		Agents:  []string{"pi"},
		Models: []domain.CustomModelEntry{
			{
				ID:      "codex/gpt-6.2-sol",
				Name:    "GPT-6.2-Sol",
				Enabled: true,
				ServiceTiers: []domain.ServiceTierOption{
					{Tier: domain.TierStandard, Name: "Standard"},
					{Tier: domain.TierFast, Name: "Fast"},
					{Tier: domain.TierUltrafast, Name: "Ultrafast"},
				},
			},
			{
				ID:      "yylx/claude-opus-5-5",
				Name:    "Claude Opus 5.5",
				Enabled: true,
			},
		},
	}
	providers := []domain.CustomModelProvider{magpie}

	if got := resolvePiTurnServiceTier("openai-codex/gpt-6.2-sol", providers, domain.TierFast); got != domain.TierFast {
		t.Fatalf("expected fast for openai-codex model, got %q", got)
	}
	if got := resolvePiTurnServiceTier("openai-codex/gpt-6.2-sol", providers, domain.TierUltrafast); got != domain.TierUltrafast {
		t.Fatalf("expected ultrafast for openai-codex model, got %q", got)
	}
	if got := resolvePiTurnServiceTier("magpie/codex/gpt-6.2-sol", providers, domain.TierUltrafast); got != domain.TierUltrafast {
		t.Fatalf("expected ultrafast for Magpie Codex model, got %q", got)
	}
	if got := resolvePiTurnServiceTier("magpie/yylx/claude-opus-5-5", providers, domain.TierFast); got != domain.TierStandard {
		t.Fatalf("expected standard for non-tiered Magpie Claude model, got %q", got)
	}
	if got := resolvePiTurnServiceTier("ollama/glm-5.2:cloud", providers, domain.TierUltrafast); got != domain.TierStandard {
		t.Fatalf("expected standard for Ollama model, got %q", got)
	}

	dir := t.TempDir()
	path := piServiceTierStatePath(dir, "thr-pi-speed")
	writePiServiceTierState(path, domain.TierFast)
	raw, err := os.ReadFile(path)
	if err != nil || strings.TrimSpace(string(raw)) != "priority" {
		t.Fatalf("expected priority wire tier in state file, got %q err=%v", string(raw), err)
	}
	writePiServiceTierState(path, domain.TierUltrafast)
	raw, _ = os.ReadFile(path)
	if strings.TrimSpace(string(raw)) != "ultrafast" {
		t.Fatalf("expected ultrafast wire tier in state file, got %q", string(raw))
	}
	writePiServiceTierState(path, domain.TierStandard)
	raw, _ = os.ReadFile(path)
	if strings.TrimSpace(string(raw)) != "default" {
		t.Fatalf("expected default wire tier in state file, got %q", string(raw))
	}

	ad := NewAdapter("pi")
	prev := ad.Preview(domain.Thread{Runtime: "pi", Model: "openai-codex/gpt-6.2-sol", ServiceTier: domain.TierUltrafast}, domain.RuntimeConfig{})
	if prev.RPCParams["serviceTier"] != "ultrafast" {
		t.Fatalf("expected Pi preview RPCParams to report serviceTier=ultrafast, got %+v", prev.RPCParams)
	}
}
