package streamjson

import (
	"bufio"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

func TestMain(m *testing.M) {
	if os.Getenv("STREAMJSON_TEST_HELPER") == "1" {
		if err := runStreamHelper(); err != nil {
			os.Exit(2)
		}
		os.Exit(0)
	}
	os.Exit(m.Run())
}

type helperReport struct {
	PID     int      `json:"pid"`
	Turn    int      `json:"turn"`
	Resumed bool     `json:"resumed"`
	Session string   `json:"session"`
	Args    []string `json:"args"`
}

func runStreamHelper() error {
	args := os.Args[1:]
	sessionID := "warm-sess-1"
	resumed := false
	for i := 0; i < len(args); i++ {
		if args[i] == "--resume" && i+1 < len(args) {
			sessionID = args[i+1]
			resumed = true
		}
	}

	scanner := bufio.NewScanner(os.Stdin)
	scanner.Buffer(make([]byte, 32<<10), 4<<20)
	enc := json.NewEncoder(os.Stdout)
	turnCount := 0

	for scanner.Scan() {
		var in struct {
			Text string `json:"text"`
		}
		if err := json.Unmarshal(scanner.Bytes(), &in); err != nil {
			return err
		}
		turnCount++
		if flagFile := os.Getenv("STREAMJSON_DIE_ONCE_FILE"); flagFile != "" && strings.Contains(in.Text, "die-once") {
			if _, err := os.Stat(flagFile); os.IsNotExist(err) {
				_ = os.WriteFile(flagFile, []byte("died"), 0600)
				os.Exit(0)
			}
		}

		if turnCount == 1 {
			if err := enc.Encode(map[string]any{
				"type":       "init",
				"session_id": sessionID,
				"model":      "fake-stream-model",
			}); err != nil {
				return err
			}
		}

		rep, _ := json.Marshal(helperReport{
			PID:     os.Getpid(),
			Turn:    turnCount,
			Resumed: resumed,
			Session: sessionID,
			Args:    args,
		})
		// Intentionally omit session_id on Turn 2+ delta packet to verify warm
		// sessions still bind and start cleanly when providers skip re-init frames.
		delta := map[string]any{
			"type": "delta",
			"text": string(rep),
		}
		if turnCount == 1 {
			delta["session_id"] = sessionID
		}
		if err := enc.Encode(delta); err != nil {
			return err
		}

		if strings.Contains(in.Text, "wait-cancel") {
			// Block until killed or stdin closes.
			for scanner.Scan() {
			}
			return nil
		}

		if err := enc.Encode(map[string]any{
			"type":       "result",
			"session_id": sessionID,
			"ok":         true,
		}); err != nil {
			return err
		}
		if strings.Contains(in.Text, "emit-idle-noise") {
			_ = enc.Encode(map[string]any{
				"type":       "delta",
				"session_id": sessionID,
				"text":       "STRAY_IDLE_PACKET",
			})
		}
		if os.Getenv("STREAMJSON_EXIT_AFTER_TURN1") == "1" && turnCount == 1 {
			return nil
		}
	}
	return scanner.Err()
}

type fakeStreamCodec struct{}

func (fakeStreamCodec) Name() string { return "FakeStream" }

func (fakeStreamCodec) Args(t domain.Thread) []string {
	args, _ := (fakeStreamCodec{}).ArgsFor(t, domain.RuntimeConfig{})
	return args
}

func (fakeStreamCodec) ArgsFor(t domain.Thread, cfg domain.RuntimeConfig) ([]string, error) {
	args := []string{"--input-format", "stream-json", "--output-format", "stream-json"}
	if t.ProviderID != "" {
		args = append(args, "--resume", t.ProviderID)
	}
	model := strings.TrimSpace(t.Model)
	if model == "" {
		model = strings.TrimSpace(cfg.Model)
	}
	if model != "" {
		args = append(args, "--model", model)
	}
	extra, err := agent.SplitArgs(cfg.ExtraArgs)
	if err != nil {
		return nil, err
	}
	return append(args, extra...), nil
}

func (fakeStreamCodec) Input(text string) any {
	return map[string]any{"type": "user", "text": text}
}

func (fakeStreamCodec) Decode(raw json.RawMessage) (Event, error) {
	var m struct {
		Type      string `json:"type"`
		SessionID string `json:"session_id"`
		Model     string `json:"model"`
		Text      string `json:"text"`
		OK        bool   `json:"ok"`
	}
	if err := json.Unmarshal(raw, &m); err != nil {
		return Event{}, err
	}
	ev := Event{SessionID: m.SessionID, Model: m.Model}
	switch m.Type {
	case "delta":
		ev.Updates = []agent.Update{{
			ID:     "msg-1",
			Kind:   "assistant",
			Title:  "FakeStream",
			Text:   m.Text,
			Status: "inProgress",
			Append: true,
		}}
	case "result":
		res := agent.Result(domain.Completed, "")
		if !m.OK {
			res = agent.Result(domain.Failed, "helper error")
		}
		ev.Result = &res
	}
	return ev, nil
}

type streamPoolSink struct {
	boundID    string
	boundModel string
	started    int
	assistant  string
	onUpdate   func()
}

func (s *streamPoolSink) Bound(id, model string) error {
	s.boundID = id
	s.boundModel = model
	return nil
}
func (s *streamPoolSink) Started(string) error { s.started++; return nil }
func (s *streamPoolSink) Update(u agent.Update) error {
	if u.Kind == "assistant" {
		if u.Append {
			s.assistant += u.Text
		} else {
			s.assistant = u.Text
		}
		if s.onUpdate != nil {
			fn := s.onUpdate
			s.onUpdate = nil
			fn()
		}
	}
	return nil
}
func (s *streamPoolSink) Approval(agent.ApprovalRequest) error  { return nil }
func (s *streamPoolSink) ApprovalResolved(string, string) error { return nil }

func decodeHelperReport(t *testing.T, s *streamPoolSink) helperReport {
	t.Helper()
	var rep helperReport
	if err := json.Unmarshal([]byte(s.assistant), &rep); err != nil {
		t.Fatalf("failed to decode stream helper report %q: %v", s.assistant, err)
	}
	return rep
}

func TestStreamPoolWarmMultiTurnReuseAndConfigEviction(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	adapter := Adapter{
		Codec:      fakeStreamCodec{},
		Command:    "fake",
		Executable: exe,
		Pool:       newSessionPool(5*time.Minute, 4),
	}
	defer adapter.Close()

	worktree := t.TempDir()
	env := []domain.EnvVar{{Key: "STREAMJSON_TEST_HELPER", Value: "1"}}

	runTurn := func(spec agent.Spec) (helperReport, *streamPoolSink) {
		t.Helper()
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		sink := &streamPoolSink{}
		out := adapter.Execute(ctx, spec, sink, make(chan agent.Control, 2))
		if out.State != domain.Completed {
			t.Fatalf("expected completed outcome, got %+v", out)
		}
		return decodeHelperReport(t, sink), sink
	}

	// Turn 1: cold start without --resume.
	rep1, sink1 := runTurn(agent.Spec{
		Thread: domain.Thread{ID: "thr-s1", Worktree: worktree, Runtime: "claude", Model: "model-a"},
		Run:    domain.Run{ID: "run-1", Input: "hello emit-idle-noise"},
		Config: domain.RuntimeConfig{Env: env},
	})
	if rep1.Turn != 1 || rep1.Resumed || sink1.boundID != "warm-sess-1" || adapter.Pool.idleCount() != 1 {
		t.Fatalf("unexpected Turn 1 state: rep=%+v bound=%q idle=%d", rep1, sink1.boundID, adapter.Pool.idleCount())
	}

	// Turn 2: same thread & config -> MUST reuse exact same PID without respawning or passing --resume!
	rep2, sink2 := runTurn(agent.Spec{
		Thread: domain.Thread{ID: "thr-s1", ProviderID: "warm-sess-1", Worktree: worktree, Runtime: "claude", Model: "model-a"},
		Run:    domain.Run{ID: "run-2", Input: "follow up"},
		Config: domain.RuntimeConfig{Env: env},
	})
	if rep2.PID != rep1.PID {
		t.Fatalf("expected Turn 2 to reuse warm PID %d, got new PID %d", rep1.PID, rep2.PID)
	}
	if rep2.Turn != 2 || rep2.Resumed || sink2.boundID != "warm-sess-1" || sink2.started != 1 {
		t.Fatalf("unexpected warm Turn 2 state: rep=%+v sink=%+v", rep2, sink2)
	}
	if strings.Contains(sink2.assistant, "STRAY_IDLE_PACKET") {
		t.Fatalf("idle packet leaked into Turn 2: %q", sink2.assistant)
	}

	// Turn 3: change Model -> launchSig changes -> evicts warm process and cold-resumes with --resume!
	rep3, _ := runTurn(agent.Spec{
		Thread: domain.Thread{ID: "thr-s1", ProviderID: "warm-sess-1", Worktree: worktree, Runtime: "claude", Model: "model-b"},
		Run:    domain.Run{ID: "run-3", Input: "switch model"},
		Config: domain.RuntimeConfig{Env: env},
	})
	if rep3.PID == rep1.PID {
		t.Fatalf("expected Model change to spawn a new PID, still got %d", rep3.PID)
	}
	if rep3.Turn != 1 || !rep3.Resumed || rep3.Session != "warm-sess-1" {
		t.Fatalf("expected cold resume with --resume warm-sess-1, got %+v", rep3)
	}

	// Turn 4: cleared ProviderID -> MUST NOT reuse old conversation process!
	rep4, _ := runTurn(agent.Spec{
		Thread: domain.Thread{ID: "thr-s1", ProviderID: "", Worktree: worktree, Runtime: "claude", Model: "model-b"},
		Run:    domain.Run{ID: "run-4", Input: "fresh start"},
		Config: domain.RuntimeConfig{Env: env},
	})
	if rep4.PID == rep3.PID || rep4.Resumed || rep4.Turn != 1 {
		t.Fatalf("expected fresh ProviderID to spawn clean process, old=%d rep4=%+v", rep3.PID, rep4)
	}

	if err := adapter.Close(); err != nil {
		t.Fatal(err)
	}
	if got := adapter.Pool.idleCount(); got != 0 {
		t.Fatalf("expected 0 idle sessions after Close(), got %d", got)
	}
}

func TestStreamPoolSelfHealsWhenProcessExitsAfterTurn1(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}

	t.Run("exits_right_after_turn1", func(t *testing.T) {
		adapter := Adapter{
			Codec:      fakeStreamCodec{},
			Command:    "fake",
			Executable: exe,
			Pool:       newSessionPool(5*time.Minute, 4),
		}
		defer adapter.Close()

		worktree := t.TempDir()
		env := []domain.EnvVar{
			{Key: "STREAMJSON_TEST_HELPER", Value: "1"},
			{Key: "STREAMJSON_EXIT_AFTER_TURN1", Value: "1"},
		}
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()

		sink1 := &streamPoolSink{}
		out1 := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-exit1", Worktree: worktree, Runtime: "claude"},
			Run:    domain.Run{ID: "run-1", Input: "hi"},
			Config: domain.RuntimeConfig{Env: env},
		}, sink1, make(chan agent.Control, 1))
		if out1.State != domain.Completed {
			t.Fatalf("Turn 1 failed: %+v", out1)
		}
		rep1 := decodeHelperReport(t, sink1)

		time.Sleep(80 * time.Millisecond)

		sink2 := &streamPoolSink{}
		out2 := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-exit1", ProviderID: "warm-sess-1", Worktree: worktree, Runtime: "claude"},
			Run:    domain.Run{ID: "run-2", Input: "again"},
			Config: domain.RuntimeConfig{Env: env},
		}, sink2, make(chan agent.Control, 1))
		if out2.State != domain.Completed {
			t.Fatalf("expected Turn 2 cold fallback after Turn 1 exit, got %+v", out2)
		}
		rep2 := decodeHelperReport(t, sink2)
		if rep2.PID == rep1.PID || !rep2.Resumed || rep2.Turn != 1 {
			t.Fatalf("expected cold --resume PID on Turn 2, rep1=%+v rep2=%+v", rep1, rep2)
		}
	})

	t.Run("dies_when_turn2_written", func(t *testing.T) {
		adapter := Adapter{
			Codec:      fakeStreamCodec{},
			Command:    "fake",
			Executable: exe,
			Pool:       newSessionPool(5*time.Minute, 4),
		}
		defer adapter.Close()

		worktree := t.TempDir()
		flagFile := filepath.Join(worktree, "died-once")
		env := []domain.EnvVar{
			{Key: "STREAMJSON_TEST_HELPER", Value: "1"},
			{Key: "STREAMJSON_DIE_ONCE_FILE", Value: flagFile},
		}
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()

		sink1 := &streamPoolSink{}
		out1 := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-die-write", Worktree: worktree, Runtime: "claude"},
			Run:    domain.Run{ID: "run-1", Input: "normal"},
			Config: domain.RuntimeConfig{Env: env},
		}, sink1, make(chan agent.Control, 1))
		if out1.State != domain.Completed {
			t.Fatalf("Turn 1 failed: %+v", out1)
		}
		rep1 := decodeHelperReport(t, sink1)

		sink2 := &streamPoolSink{}
		out2 := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-die-write", ProviderID: "warm-sess-1", Worktree: worktree, Runtime: "claude"},
			Run:    domain.Run{ID: "run-2", Input: "die-once"},
			Config: domain.RuntimeConfig{Env: env},
		}, sink2, make(chan agent.Control, 1))
		if out2.State != domain.Completed {
			t.Fatalf("expected Turn 2 self-heal when warm process exited before emitting packets, got %+v", out2)
		}
		rep2 := decodeHelperReport(t, sink2)
		if rep2.PID == rep1.PID || !rep2.Resumed {
			t.Fatalf("expected fresh cold-resumed PID after crash retry, rep1=%+v rep2=%+v", rep1, rep2)
		}
	})
}

func TestStreamPoolCancelReviewerEvictAndIdleTTL(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	worktree := t.TempDir()
	env := []domain.EnvVar{{Key: "STREAMJSON_TEST_HELPER", Value: "1"}}

	t.Run("reviewer_never_pooled", func(t *testing.T) {
		adapter := Adapter{
			Codec:      fakeStreamCodec{},
			Command:    "fake",
			Executable: exe,
			Pool:       newSessionPool(5*time.Minute, 4),
		}
		defer adapter.Close()
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()

		out := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-rev", Role: "reviewer", Worktree: worktree, Runtime: "claude"},
			Run:    domain.Run{ID: "run-rev", Input: "review"},
			Config: domain.RuntimeConfig{Env: env},
		}, &streamPoolSink{}, make(chan agent.Control, 1))
		if out.State != domain.Completed {
			t.Fatalf("reviewer run failed: %+v", out)
		}
		if got := adapter.Pool.idleCount(); got != 0 {
			t.Fatalf("expected reviewer thread never pooled, idle=%d", got)
		}
	})

	t.Run("cancel_evicts_warm_session", func(t *testing.T) {
		adapter := Adapter{
			Codec:      fakeStreamCodec{},
			Command:    "fake",
			Executable: exe,
			Pool:       newSessionPool(5*time.Minute, 4),
		}
		defer adapter.Close()
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()

		out1 := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-can", Worktree: worktree, Runtime: "claude"},
			Run:    domain.Run{ID: "run-1", Input: "ok"},
			Config: domain.RuntimeConfig{Env: env},
		}, &streamPoolSink{}, make(chan agent.Control, 1))
		if out1.State != domain.Completed || adapter.Pool.idleCount() != 1 {
			t.Fatalf("expected 1 warm session after Turn 1: out=%+v idle=%d", out1, adapter.Pool.idleCount())
		}

		controls := make(chan agent.Control, 2)
		sink2 := &streamPoolSink{onUpdate: func() {
			controls <- agent.Control{Kind: "cancel"}
		}}
		out2 := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-can", ProviderID: "warm-sess-1", Worktree: worktree, Runtime: "claude"},
			Run:    domain.Run{ID: "run-2", Input: "wait-cancel"},
			Config: domain.RuntimeConfig{Env: env},
		}, sink2, controls)
		if out2.State != domain.Interrupted {
			t.Fatalf("expected Interrupted on cancel, got %+v", out2)
		}
		if got := adapter.Pool.idleCount(); got != 0 {
			t.Fatalf("expected cancelled session evicted, idle=%d", got)
		}
	})

	t.Run("idle_ttl_and_evict_thread", func(t *testing.T) {
		adapter := Adapter{
			Codec:      fakeStreamCodec{},
			Command:    "fake",
			Executable: exe,
			Pool:       newSessionPool(90*time.Millisecond, 4),
		}
		defer adapter.Close()
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()

		out := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-ttl", Worktree: worktree, Runtime: "claude"},
			Run:    domain.Run{ID: "run-1", Input: "ttl"},
			Config: domain.RuntimeConfig{Env: env},
		}, &streamPoolSink{}, make(chan agent.Control, 1))
		if out.State != domain.Completed || adapter.Pool.idleCount() != 1 {
			t.Fatalf("expected 1 idle session, out=%+v idle=%d", out, adapter.Pool.idleCount())
		}

		deadline := time.Now().Add(3 * time.Second)
		for adapter.Pool.idleCount() > 0 && time.Now().Before(deadline) {
			time.Sleep(25 * time.Millisecond)
		}
		if got := adapter.Pool.idleCount(); got != 0 {
			t.Fatalf("expected idle TTL to reclaim session, idle=%d", got)
		}

		// EvictThread removes an idle session immediately.
		out2 := adapter.Execute(ctx, agent.Spec{
			Thread: domain.Thread{ID: "thr-evict", Worktree: worktree, Runtime: "claude"},
			Run:    domain.Run{ID: "run-2", Input: "evict"},
			Config: domain.RuntimeConfig{Env: env},
		}, &streamPoolSink{}, make(chan agent.Control, 1))
		if out2.State != domain.Completed || adapter.Pool.idleCount() != 1 {
			t.Fatalf("expected 1 idle session before EvictThread, out=%+v idle=%d", out2, adapter.Pool.idleCount())
		}
		adapter.EvictThread("thr-evict")
		if got := adapter.Pool.idleCount(); got != 0 {
			t.Fatalf("expected 0 idle sessions after EvictThread, got %d", got)
		}
	})
}
