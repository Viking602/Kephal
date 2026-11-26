package store

import (
	"context"
	"testing"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
)

func TestModelEffortsPersistenceAndRestore(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()

	s, err := Open(ctx, dir)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}

	mustThread := func(raw json.RawMessage) domain.Thread {
		t.Helper()
		var out domain.Thread
		if err := json.Unmarshal(raw, &out); err != nil {
			t.Fatalf("unmarshal thread: %v", err)
		}
		return out
	}

	proj := domain.Project{ID: "p1", Name: "Akivili", Path: dir}
	if _, err := s.Command(ctx, "cmd-p1", "fp-p1", func(c *Command) (any, error) {
		return c.Import(proj, "key-p1")
	}); err != nil {
		t.Fatalf("Import: %v", err)
	}

	// Start Codex thread on gpt-5.5-codex with Ultra effort.
	th := domain.Thread{
		ID:        "t1",
		ProjectID: "p1",
		Title:     "Memory test",
		Runtime:   "codex",
		Model:     "gpt-5.5-codex",
		Effort:    domain.EffortUltra,
	}
	if _, err := s.Command(ctx, "cmd-t1", "fp-t1", func(c *Command) (any, error) {
		return c.CreateThread(th)
	}); err != nil {
		t.Fatalf("CreateThread: %v", err)
	}

	// 1) Switch to Claude opus -> UI passes High (model DefaultEffort).
	rtClaude, mOpus, effHigh := "claude", "opus", domain.EffortHigh
	gotRaw, err := s.Command(ctx, "cmd-c1", "fp-c1", func(c *Command) (any, error) {
		return c.UpdateThreadConfig("t1", ThreadConfigUpdate{
			Runtime: &rtClaude,
			Model:   &mOpus,
			Effort:  &effHigh,
		})
	})
	if err != nil {
		t.Fatalf("switch to claude opus: %v", err)
	}
	got := mustThread(gotRaw)
	if got.Effort != domain.EffortHigh {
		t.Fatalf("expected effort high on opus, got %q", got.Effort)
	}
	if got.ModelEfforts["codex/gpt-5.5-codex"] != domain.EffortUltra {
		t.Fatalf("codex ultra memory lost: %+v", got.ModelEfforts)
	}
	if got.ModelEfforts["claude/opus"] != domain.EffortHigh {
		t.Fatalf("claude opus high memory missing: %+v", got.ModelEfforts)
	}

	// 2) Switch same-agent to haiku (no thinking levels -> EffortDefault).
	mHaiku, effDef := "haiku", domain.EffortDefault
	gotRaw, err = s.Command(ctx, "cmd-c2", "fp-c2", func(c *Command) (any, error) {
		return c.UpdateThreadConfig("t1", ThreadConfigUpdate{
			Model:  &mHaiku,
			Effort: &effDef,
		})
	})
	if err != nil {
		t.Fatalf("switch to claude haiku: %v", err)
	}
	got = mustThread(gotRaw)
	if got.Effort != domain.EffortDefault {
		t.Fatalf("expected EffortDefault on haiku, got %q", got.Effort)
	}

	// 3) Switch back to Codex gpt-5.5-codex WITHOUT passing explicit effort -> store restores Ultra from memory!
	rtCodex, mCodex := "codex", "gpt-5.5-codex"
	gotRaw, err = s.Command(ctx, "cmd-c3", "fp-c3", func(c *Command) (any, error) {
		return c.UpdateThreadConfig("t1", ThreadConfigUpdate{
			Runtime: &rtCodex,
			Model:   &mCodex,
		})
	})
	if err != nil {
		t.Fatalf("switch back to codex: %v", err)
	}
	got = mustThread(gotRaw)
	if got.Effort != domain.EffortUltra {
		t.Fatalf("expected restored EffortUltra on codex, got %q (memory=%+v)", got.Effort, got.ModelEfforts)
	}

	// 4) Close & reopen DB (simulating app restart) and verify ModelEfforts survived!
	if err := s.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}
	s2, err := Open(ctx, dir)
	if err != nil {
		t.Fatalf("re-Open: %v", err)
	}
	defer s2.Close()

	reloaded, err := s2.Thread("t1")
	if err != nil {
		t.Fatalf("reload thread: %v", err)
	}
	if reloaded.ModelEfforts["codex/gpt-5.5-codex"] != domain.EffortUltra ||
		reloaded.ModelEfforts["claude/opus"] != domain.EffortHigh {
		t.Fatalf("ModelEfforts did not survive restart: %+v", reloaded.ModelEfforts)
	}

	// 5) Same-agent model switch restores remembered effort even when Effort is nil.
	gotRaw, err = s2.Command(ctx, "cmd-c4", "fp-c4", func(c *Command) (any, error) {
		return c.UpdateThreadConfig("t1", ThreadConfigUpdate{
			Runtime: &rtClaude,
			Model:   &mOpus,
		})
	})
	if err != nil {
		t.Fatalf("re-switch to claude opus after restart: %v", err)
	}
	if mustThread(gotRaw).Effort != domain.EffortHigh {
		t.Fatalf("expected EffortHigh restored after restart, got %q", mustThread(gotRaw).Effort)
	}
}
