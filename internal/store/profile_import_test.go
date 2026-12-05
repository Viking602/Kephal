package store

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"kephal/internal/domain"
)

func TestOpenReusesLegacyDatabase(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	legacy := filepath.Join(dir, "vortex.sqlite")
	must(t, os.WriteFile(legacy, nil, 0600))
	old, err := Open(ctx, dir)
	must(t, err)
	seedProfileConversation(t, old, "vortex", "old settings")
	must(t, old.Close())

	reopened, err := Open(ctx, dir)
	must(t, err)
	defer reopened.Close()
	snapshot, err := reopened.Snapshot(ctx, "vortex-thread")
	must(t, err)
	if len(snapshot.Timeline) == 0 || snapshot.Projects[0].DefaultModel != "old settings" {
		t.Fatalf("legacy settings or history missing: %+v", snapshot)
	}
	if _, err := os.Stat(filepath.Join(dir, databaseName)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("opening the legacy profile created a second database: %v", err)
	}
}

func TestOpenRestoresHistoryIntoExistingDatabase(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	current, err := Open(ctx, dir)
	must(t, err)
	defer current.Close()
	seedProfileConversation(t, current, "kephal", "")
	before, err := current.Snapshot(ctx, "kephal-thread")
	must(t, err)

	oldDir := t.TempDir()
	old, err := Open(ctx, oldDir)
	must(t, err)
	seedProfileConversation(t, old, "vortex", "old settings")
	oldSnapshot, err := old.Snapshot(ctx, "vortex-thread")
	must(t, err)
	must(t, old.Close())
	must(t, os.Rename(filepath.Join(oldDir, databaseName), filepath.Join(dir, "vortex.sqlite")))

	restored, err := Open(ctx, dir)
	must(t, err)
	defer restored.Close()
	legacy, err := restored.Snapshot(ctx, "vortex-thread")
	must(t, err)
	if len(legacy.Projects) != 1 || legacy.Projects[0].ID != "kephal" || legacy.Projects[0].DefaultModel != "old settings" ||
		len(legacy.Threads) != 2 || legacy.Threads[0].ID != "kephal-thread" || legacy.Threads[1].ProjectID != "kephal" {
		t.Fatalf("project settings and threads were not restored together: %+v", legacy)
	}
	if len(legacy.Timeline) != len(oldSnapshot.Timeline) {
		t.Fatalf("restored timeline has %d entries, want %d", len(legacy.Timeline), len(oldSnapshot.Timeline))
	}
	for i, entry := range legacy.Timeline {
		if old := oldSnapshot.Timeline[i]; entry.Seq != old.Seq+before.CutoffSeq || entry.Text != old.Text {
			t.Fatalf("restored entry %d has seq %d and text %q, old entry %+v", i, entry.Seq, entry.Text, old)
		}
	}
	after, err := current.Snapshot(ctx, "kephal-thread")
	must(t, err)
	if len(after.Timeline) != len(before.Timeline) || after.Timeline[0].Seq != before.Timeline[0].Seq {
		t.Fatal("an open connection lost its existing conversation cursor")
	}

	repeat, err := Open(ctx, dir)
	must(t, err)
	defer repeat.Close()
	again, err := repeat.Snapshot(ctx, "vortex-thread")
	must(t, err)
	if again.CutoffSeq != after.CutoffSeq || len(again.Threads) != 2 {
		t.Fatal("reopening imported the legacy profile again")
	}
}

func seedProfileConversation(t *testing.T, db *Store, id, model string) {
	t.Helper()
	ctx := context.Background()
	_, err := db.Command(ctx, id, id, func(c *Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: id, Path: "same-project", DefaultModel: model}, "same-project"); err != nil {
			return nil, err
		}
		thread, err := c.CreateThread(domain.Thread{ID: id + "-thread", ProjectID: id, Worktree: id, Runtime: "codex"})
		if err != nil {
			return nil, err
		}
		return c.Enqueue(thread.ID, "Saved conversation", "agent", true)
	})
	must(t, err)
	run, _, err := db.Claim(ctx)
	must(t, err)
	must(t, db.Bind(ctx, run, id+"-native", "test-model"))
	must(t, db.Started(ctx, run, "turn", "codex"))
	must(t, db.Updates(ctx, run, "codex", []Update{{ID: "response", Kind: "assistant", Text: "Saved reply"}}))
	must(t, db.Updates(ctx, run, "codex", []Update{{ID: "response", Kind: "assistant", Text: " continued", Append: true}}))
	must(t, db.Finish(ctx, run, domain.Completed, "codex", "", nil, Followup{}))
}
