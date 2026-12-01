package codex

import (
	"bufio"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
	agent "vortex/internal/runtime"
)

type poolTurnReport struct {
	PID    int    `json:"pid"`
	Init   int    `json:"init"`
	Start  int    `json:"start"`
	Resume int    `json:"resume"`
	Turn   int    `json:"turn"`
	Model  string `json:"model"`
	Token  string `json:"token"`
}

func servePoolFixture() error {
	scanner := bufio.NewScanner(os.Stdin)
	scanner.Buffer(make([]byte, 32<<10), 4<<20)
	enc := json.NewEncoder(os.Stdout)
	send := func(method string, params any) error {
		return enc.Encode(map[string]any{"method": method, "params": params})
	}

	var (
		initCount   int
		startCount  int
		resumeCount int
		turnCount   int
		threadID    = "pool-thread-1"
	)

	for scanner.Scan() {
		var m envelope
		if err := json.Unmarshal(scanner.Bytes(), &m); err != nil {
			return err
		}
		reply := func(result any) error {
			return enc.Encode(map[string]any{"id": m.ID, "result": result})
		}
		switch m.Method {
		case "initialized":
		case "initialize":
			initCount++
			if err := reply(map[string]string{"userAgent": "pool-fixture"}); err != nil {
				return err
			}
		case "thread/start":
			startCount++
			var p struct {
				Model string `json:"model"`
			}
			_ = json.Unmarshal(m.Params, &p)
			model := p.Model
			if model == "" {
				model = "gpt-5.3-codex"
			}
			if err := reply(map[string]any{
				"thread": map[string]string{"id": threadID},
				"model":  model,
			}); err != nil {
				return err
			}
		case "thread/resume":
			resumeCount++
			var p struct {
				ThreadID string `json:"threadId"`
				Model    string `json:"model"`
			}
			_ = json.Unmarshal(m.Params, &p)
			if p.ThreadID != "" {
				threadID = p.ThreadID
			}
			model := p.Model
			if model == "" {
				model = "gpt-5.3-codex"
			}
			if err := reply(map[string]any{
				"thread": map[string]string{"id": threadID},
				"model":  model,
			}); err != nil {
				return err
			}
		case "turn/start":
			turnCount++
			var p struct {
				Model string              `json:"model"`
				Input []map[string]string `json:"input"`
			}
			_ = json.Unmarshal(m.Params, &p)
			prompt := ""
			if len(p.Input) > 0 {
				prompt = p.Input[0]["text"]
			}
			if flagFile := os.Getenv("CODEX_TEST_DIE_ONCE_FILE"); flagFile != "" && strings.Contains(prompt, "die-once") {
				if _, err := os.Stat(flagFile); os.IsNotExist(err) {
					_ = os.WriteFile(flagFile, []byte("died"), 0600)
					os.Exit(0)
				}
			}
			turnID := fmt.Sprintf("pool-turn-%d", turnCount)
			if err := reply(map[string]any{"turn": turn{ID: turnID, Status: "inProgress"}}); err != nil {
				return err
			}
			rep, _ := json.Marshal(poolTurnReport{
				PID:    os.Getpid(),
				Init:   initCount,
				Start:  startCount,
				Resume: resumeCount,
				Turn:   turnCount,
				Model:  p.Model,
				Token:  os.Getenv(agent.ToolTokenEnv),
			})
			if err := send("item/agentMessage/delta", map[string]string{
				"threadId": threadID, "turnId": turnID, "itemId": "msg-" + turnID, "delta": string(rep),
			}); err != nil {
				return err
			}
			if strings.Contains(prompt, "wait-cancel") || strings.Contains(prompt, "wait-steer") {
				continue
			}
			if err := send("turn/completed", map[string]any{
				"threadId": threadID,
				"turn":     turn{ID: turnID, Status: "completed"},
			}); err != nil {
				return err
			}
			if strings.Contains(prompt, "emit-idle-noise") {
				_ = send("warning", map[string]any{"threadId": threadID, "message": "stray idle notification"})
			}
			if os.Getenv("CODEX_TEST_EXIT_AFTER_TURN1") == "1" && turnCount == 1 {
				return nil
			}
		case "turn/steer":
			var p struct {
				ExpectedTurnID string
				Input          []map[string]string
			}
			if err := json.Unmarshal(m.Params, &p); err != nil {
				return err
			}
			if p.ExpectedTurnID != fmt.Sprintf("pool-turn-%d", turnCount) || len(p.Input) < 1 {
				return fmt.Errorf("unexpected steer request")
			}
			switch p.Input[0]["text"] {
			case "image":
				if len(p.Input) != 3 || p.Input[2]["type"] != "skill" || p.Input[2]["name"] != "review" || p.Input[1]["type"] != "localImage" || p.Input[1]["path"] != "/tmp/screen.png" {
					return fmt.Errorf("missing image in steer: %v", p.Input)
				}
				fallthrough
			case "confirmed":
				if err := reply(map[string]any{"turnId": p.ExpectedTurnID}); err != nil {
					return err
				}
			case "rejected":
				if err := enc.Encode(envelope{ID: m.ID, Error: &rpcError{Code: -32602, Message: "steer rejected"}}); err != nil {
					return err
				}
			case "lost":
				// Stream the rest of the turn while omitting the steer RPC reply.
			default:
				return fmt.Errorf("unexpected steer input")
			}
			if err := send("item/agentMessage/delta", map[string]string{
				"threadId": threadID, "turnId": p.ExpectedTurnID, "itemId": "msg-" + p.ExpectedTurnID, "delta": " continued",
			}); err != nil {
				return err
			}
			if err := send("turn/completed", map[string]any{
				"threadId": threadID, "turn": turn{ID: p.ExpectedTurnID, Status: "completed"},
			}); err != nil {
				return err
			}
		case "turn/interrupt":
			var p struct {
				TurnID string `json:"turnId"`
			}
			_ = json.Unmarshal(m.Params, &p)
			if err := reply(map[string]any{}); err != nil {
				return err
			}
			if err := send("turn/completed", map[string]any{
				"threadId": threadID,
				"turn":     turn{ID: p.TurnID, Status: "interrupted"},
			}); err != nil {
				return err
			}
		}
	}
	return scanner.Err()
}

type poolSink struct {
	boundID    string
	boundModel string
	boundCalls int
	startedID  string
	assistant  string
	updates    []agent.Update
	onDelta    func()
}

func (s *poolSink) Bound(id, model string) error {
	s.boundID = id
	s.boundModel = model
	s.boundCalls++
	return nil
}
func (s *poolSink) Started(id string) error { s.startedID = id; return nil }
func (s *poolSink) Update(u agent.Update) error {
	s.updates = append(s.updates, u)
	if u.Kind == "assistant" {
		if u.Append {
			s.assistant += u.Text
		} else {
			s.assistant = u.Text
		}
		if s.onDelta != nil {
			fn := s.onDelta
			s.onDelta = nil
			fn()
		}
	}
	return nil
}
func (s *poolSink) Approval(agent.ApprovalRequest) error  { return nil }
func (s *poolSink) ApprovalResolved(string, string) error { return nil }

func decodePoolReport(t *testing.T, s *poolSink) poolTurnReport {
	t.Helper()
	var rep poolTurnReport
	if err := json.Unmarshal([]byte(s.assistant), &rep); err != nil {
		t.Fatalf("failed to decode fixture report %q: %v", s.assistant, err)
	}
	return rep
}

func TestCodexSteerAcknowledgmentDoesNotStopTurn(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	adapter := newAdapterWithPool(exe, time.Minute, 4)
	defer adapter.Close()
	worktree := t.TempDir()
	for input, want := range map[string]string{"image": "acknowledged", "confirmed": "acknowledged", "rejected": "declined", "lost": "unknown"} {
		t.Run(input, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			control := make(chan agent.Control, 1)
			guidance := agent.Control{Kind: "steer", ID: "guidance", Text: input}
			if input == "image" {
				guidance.Skills = []domain.SkillInvocation{{Name: "review", Path: "/tmp/review/SKILL.md"}}
				guidance.Attachments = []domain.Attachment{{Path: "/tmp/screen.png"}}
			}
			sink := &poolSink{onDelta: func() { control <- guidance }}
			out := adapter.Execute(ctx, agent.Spec{
				Thread: domain.Thread{ID: "steer-fixture", Worktree: worktree, Runtime: "codex"},
				Run:    domain.Run{ID: "turn-" + input, Input: "wait-steer", Kind: "agent"},
				Config: domain.RuntimeConfig{Env: []domain.EnvVar{
					{Key: "CODEX_TEST_POOL_FIXTURE", Value: "1"},
					{Key: "CODEX_HOME", Value: worktree},
				}},
			}, sink, control)
			if out.State != domain.Completed || !strings.HasSuffix(sink.assistant, " continued") {
				t.Fatalf("turn stopped or lost output after %s steer confirmation: %+v", input, out)
			}
			for _, u := range sink.updates {
				if u.ID == "guidance" && u.Kind == "steer" && u.Status == want {
					return
				}
			}
			t.Fatalf("no %q status for the steering message", want)
		})
	}
}

func TestCodexPoolWarmReuseSkipsInitializeAndResume(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	adapter := newAdapterWithPool(exe, 5*time.Minute, 4)
	defer adapter.Close()

	worktree := t.TempDir()
	baseEnv := []domain.EnvVar{{Key: "CODEX_TEST_POOL_FIXTURE", Value: "1"}}
	tool := &agent.ToolAccess{Executable: exe, DataDir: worktree, Token: "stable-thread-token-012345678901234567890123456789"}

	runTurn := func(spec agent.Spec) (poolTurnReport, *poolSink) {
		t.Helper()
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		sink := &poolSink{}
		out := adapter.Execute(ctx, spec, sink, make(chan agent.Control, 2))
		if out.State != domain.Completed {
			t.Fatalf("expected completed turn, got %+v", out)
		}
		return decodePoolReport(t, sink), sink
	}

	// Turn 1: cold start -> initialize + thread/start + turn/start.
	rep1, sink1 := runTurn(agent.Spec{
		Thread: domain.Thread{ID: "thr-codex-1", Worktree: worktree, Runtime: "codex", Model: "gpt-5.3-codex", ContextWindow: 272_000},
		Run:    domain.Run{ID: "run-1", Input: "hello emit-idle-noise"},
		Config: domain.RuntimeConfig{Env: baseEnv},
		Tools:  tool,
	})
	if rep1.Init != 1 || rep1.Start != 1 || rep1.Resume != 0 || rep1.Turn != 1 {
		t.Fatalf("unexpected Turn 1 counts: %+v", rep1)
	}
	if rep1.Token != tool.Token {
		t.Fatalf("expected MCP token propagated, got %q", rep1.Token)
	}
	if sink1.boundID != "pool-thread-1" || adapter.pool.idleCount() != 1 {
		t.Fatalf("expected warm server pooled (idle=1), bound=%q idle=%d", sink1.boundID, adapter.pool.idleCount())
	}

	// Turn 2: same thread, switched model -> MUST reuse exact same PID and skip BOTH initialize and thread/resume!
	rep2, sink2 := runTurn(agent.Spec{
		Thread: domain.Thread{ID: "thr-codex-1", ProviderID: "pool-thread-1", Worktree: worktree, Runtime: "codex", Model: "gpt-6.2-sol", ContextWindow: 272_000},
		Run:    domain.Run{ID: "run-2", Input: "follow up"},
		Config: domain.RuntimeConfig{Env: baseEnv},
		Tools:  tool,
	})
	if rep2.PID != rep1.PID {
		t.Fatalf("expected Turn 2 to reuse warm PID %d, got new PID %d", rep1.PID, rep2.PID)
	}
	if rep2.Init != 1 || rep2.Start != 1 || rep2.Resume != 0 || rep2.Turn != 2 || rep2.Model != "gpt-6.2-sol" {
		t.Fatalf("expected warm Turn 2 to skip initialize & thread/resume, got %+v", rep2)
	}
	for _, u := range sink2.updates {
		if strings.Contains(u.Text, "stray idle notification") {
			t.Fatalf("idle stray notification leaked into Turn 2: %+v", u)
		}
	}

	// Turn 3: change ContextWindow -> keeps warm PID alive, runs thread/resume to apply new model_context_window.
	rep3, _ := runTurn(agent.Spec{
		Thread: domain.Thread{ID: "thr-codex-1", ProviderID: "pool-thread-1", Worktree: worktree, Runtime: "codex", Model: "gpt-6.2-sol", ContextWindow: 500_000},
		Run:    domain.Run{ID: "run-3", Input: "larger window"},
		Config: domain.RuntimeConfig{Env: baseEnv},
		Tools:  tool,
	})
	if rep3.PID != rep1.PID {
		t.Fatalf("expected ContextWindow change to keep warm PID %d, got %d", rep1.PID, rep3.PID)
	}
	if rep3.Init != 1 || rep3.Start != 1 || rep3.Resume != 1 || rep3.Turn != 3 {
		t.Fatalf("expected thread/resume on warm server for ContextWindow change, got %+v", rep3)
	}

	// Turn 4: change ExtraArgs (CLI launch flag) -> evicts old server and starts fresh PID with thread/resume.
	rep4, _ := runTurn(agent.Spec{
		Thread: domain.Thread{ID: "thr-codex-1", ProviderID: "pool-thread-1", Worktree: worktree, Runtime: "codex", Model: "gpt-6.2-sol", ContextWindow: 500_000},
		Run:    domain.Run{ID: "run-4", Input: "changed args"},
		Config: domain.RuntimeConfig{Env: baseEnv, ExtraArgs: "-c model_reasoning_summary=concise"},
		Tools:  tool,
	})
	if rep4.PID == rep1.PID {
		t.Fatalf("expected ExtraArgs change to spawn a new PID, still got %d", rep4.PID)
	}
	if rep4.Init != 1 || rep4.Start != 0 || rep4.Resume != 1 || rep4.Turn != 1 {
		t.Fatalf("expected cold resume after launchSig change, got %+v", rep4)
	}

	if err := adapter.Close(); err != nil {
		t.Fatal(err)
	}
	if got := adapter.pool.idleCount(); got != 0 {
		t.Fatalf("expected 0 idle servers after Close(), got %d", got)
	}
}

func TestCodexPoolSelfHealsWhenWarmProcessDies(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}

	t.Run("dies_while_idle", func(t *testing.T) {
		adapter := newAdapterWithPool(exe, 5*time.Minute, 4)
		defer adapter.Close()
		worktree := t.TempDir()
		env := []domain.EnvVar{
			{Key: "CODEX_TEST_POOL_FIXTURE", Value: "1"},
			{Key: "CODEX_TEST_EXIT_AFTER_TURN1", Value: "1"},
		}
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()

		sink1 := &poolSink{}
		out1 := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-die-idle", Worktree: worktree, Runtime: "codex"},
			Run:    domain.Run{ID: "run-1", Input: "turn1"},
			Config: domain.RuntimeConfig{Env: env},
		}, sink1, make(chan agent.Control, 1))
		if out1.State != domain.Completed {
			t.Fatalf("Turn 1 failed: %+v", out1)
		}
		rep1 := decodePoolReport(t, sink1)

		// Give the child process a moment to exit after Turn 1.
		time.Sleep(100 * time.Millisecond)

		sink2 := &poolSink{}
		out2 := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-die-idle", ProviderID: "pool-thread-1", Worktree: worktree, Runtime: "codex"},
			Run:    domain.Run{ID: "run-2", Input: "turn2"},
			Config: domain.RuntimeConfig{Env: env},
		}, sink2, make(chan agent.Control, 1))
		if out2.State != domain.Completed {
			t.Fatalf("expected Turn 2 self-heal after idle death, got %+v", out2)
		}
		rep2 := decodePoolReport(t, sink2)
		if rep2.PID == rep1.PID || rep2.Resume != 1 || rep2.Turn != 1 {
			t.Fatalf("expected fresh cold resume PID on Turn 2, got rep1=%+v rep2=%+v", rep1, rep2)
		}
	})

	t.Run("dies_mid_turn_start", func(t *testing.T) {
		adapter := newAdapterWithPool(exe, 5*time.Minute, 4)
		defer adapter.Close()
		worktree := t.TempDir()
		flagFile := filepath.Join(worktree, "died-once")
		env := []domain.EnvVar{
			{Key: "CODEX_TEST_POOL_FIXTURE", Value: "1"},
			{Key: "CODEX_TEST_DIE_ONCE_FILE", Value: flagFile},
		}
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()

		sink1 := &poolSink{}
		out1 := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-die-start", Worktree: worktree, Runtime: "codex"},
			Run:    domain.Run{ID: "run-1", Input: "normal"},
			Config: domain.RuntimeConfig{Env: env},
		}, sink1, make(chan agent.Control, 1))
		if out1.State != domain.Completed {
			t.Fatalf("Turn 1 failed: %+v", out1)
		}
		rep1 := decodePoolReport(t, sink1)

		// Turn 2 hits warm server which exits during turn/start without replying -> must auto-retry cold!
		sink2 := &poolSink{}
		out2 := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-die-start", ProviderID: "pool-thread-1", Worktree: worktree, Runtime: "codex"},
			Run:    domain.Run{ID: "run-2", Input: "die-once"},
			Config: domain.RuntimeConfig{Env: env},
		}, sink2, make(chan agent.Control, 1))
		if out2.State != domain.Completed {
			t.Fatalf("expected Turn 2 to retry cleanly after warm server crashed on turn/start, got %+v", out2)
		}
		rep2 := decodePoolReport(t, sink2)
		if rep2.PID == rep1.PID || rep2.Resume != 1 {
			t.Fatalf("expected new cold-resumed PID after crash retry, rep1=%+v rep2=%+v", rep1, rep2)
		}
		if sink2.boundCalls != 1 {
			t.Fatalf("expected exactly 1 Bound() call across self-healing retry, got %d", sink2.boundCalls)
		}
	})
}

func TestCodexPoolInterruptEvictsIdleTTLAndLRUCap(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	worktree := t.TempDir()
	env := []domain.EnvVar{{Key: "CODEX_TEST_POOL_FIXTURE", Value: "1"}}

	// 1. Interrupt evicts the warm server instead of returning it to the pool.
	t.Run("interrupt_evicts", func(t *testing.T) {
		adapter := newAdapterWithPool(exe, 5*time.Minute, 4)
		defer adapter.Close()
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()

		out1 := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-int", Worktree: worktree, Runtime: "codex"},
			Run:    domain.Run{ID: "run-1", Input: "ok"},
			Config: domain.RuntimeConfig{Env: env},
		}, &poolSink{}, make(chan agent.Control, 1))
		if out1.State != domain.Completed || adapter.pool.idleCount() != 1 {
			t.Fatalf("expected warm server after Turn 1: out=%+v idle=%d", out1, adapter.pool.idleCount())
		}

		controls := make(chan agent.Control, 2)
		sink2 := &poolSink{onDelta: func() {
			controls <- agent.Control{Kind: "cancel"}
		}}
		out2 := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-int", ProviderID: "pool-thread-1", Worktree: worktree, Runtime: "codex"},
			Run:    domain.Run{ID: "run-2", Input: "wait-cancel"},
			Config: domain.RuntimeConfig{Env: env},
		}, sink2, controls)
		if out2.State != domain.Interrupted {
			t.Fatalf("expected Interrupted outcome, got %+v", out2)
		}
		if got := adapter.pool.idleCount(); got != 0 {
			t.Fatalf("expected interrupted server to be evicted (idle=0), got %d", got)
		}
	})

	// 2. Idle TTL auto-reclaims idle server cleanly.
	t.Run("idle_ttl_reclaims", func(t *testing.T) {
		adapter := newAdapterWithPool(exe, 90*time.Millisecond, 4)
		defer adapter.Close()
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()

		out := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-ttl", Worktree: worktree, Runtime: "codex"},
			Run:    domain.Run{ID: "run-1", Input: "ttl"},
			Config: domain.RuntimeConfig{Env: env},
		}, &poolSink{}, make(chan agent.Control, 1))
		if out.State != domain.Completed || adapter.pool.idleCount() != 1 {
			t.Fatalf("expected 1 idle server right after turn: out=%+v idle=%d", out, adapter.pool.idleCount())
		}

		deadline := time.Now().Add(3 * time.Second)
		for adapter.pool.idleCount() > 0 && time.Now().Before(deadline) {
			time.Sleep(25 * time.Millisecond)
		}
		if got := adapter.pool.idleCount(); got != 0 {
			t.Fatalf("expected idle TTL to reclaim server, still idle=%d", got)
		}
	})

	// 3. LRU cap enforces maxIdle=2 by evicting the oldest idle thread.
	t.Run("lru_max_idle", func(t *testing.T) {
		adapter := newAdapterWithPool(exe, 5*time.Minute, 2)
		defer adapter.Close()
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()

		pids := make(map[string]int)
		for _, tid := range []string{"thr-a", "thr-b", "thr-c"} {
			sink := &poolSink{}
			out := adapter.Execute(ctx, agent.Spec{
				Thread: domain.Thread{ID: tid, Worktree: worktree, Runtime: "codex"},
				Run:    domain.Run{ID: "run-" + tid, Input: "hi"},
				Config: domain.RuntimeConfig{Env: env},
			}, sink, make(chan agent.Control, 1))
			if out.State != domain.Completed {
				t.Fatalf("thread %s failed: %+v", tid, out)
			}
			pids[tid] = decodePoolReport(t, sink).PID
			time.Sleep(15 * time.Millisecond)
		}
		if got := adapter.pool.idleCount(); got != 2 {
			t.Fatalf("expected maxIdle=2 capped idle pool, got %d", got)
		}

		// thr-c must still be warm; thr-a was evicted as LRU victim.
		sinkC := &poolSink{}
		outC := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-c", ProviderID: "pool-thread-1", Worktree: worktree, Runtime: "codex"},
			Run:    domain.Run{ID: "run-c2", Input: "again"},
			Config: domain.RuntimeConfig{Env: env},
		}, sinkC, make(chan agent.Control, 1))
		if outC.State != domain.Completed || decodePoolReport(t, sinkC).PID != pids["thr-c"] {
			t.Fatalf("expected thr-c to remain warm (PID %d), got out=%+v rep=%+v", pids["thr-c"], outC, decodePoolReport(t, sinkC))
		}

		sinkA := &poolSink{}
		outA := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-a", ProviderID: "pool-thread-1", Worktree: worktree, Runtime: "codex"},
			Run:    domain.Run{ID: "run-a2", Input: "again"},
			Config: domain.RuntimeConfig{Env: env},
		}, sinkA, make(chan agent.Control, 1))
		if outA.State != domain.Completed || decodePoolReport(t, sinkA).PID == pids["thr-a"] {
			t.Fatalf("expected LRU victim thr-a to respawn a new PID (old=%d), got rep=%+v", pids["thr-a"], decodePoolReport(t, sinkA))
		}
	})
}
