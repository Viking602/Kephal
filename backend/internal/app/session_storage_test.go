package app

import (
	"context"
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

type storageTurnRecord struct {
	ProviderID string
	Input      string
}

type storageTestAdapter struct {
	mu     sync.Mutex
	name   string
	nextID string
	turns  []storageTurnRecord
}

func (a *storageTestAdapter) Probe(context.Context) agent.Info { return agent.Info{Available: true} }

func (a *storageTestAdapter) Execute(_ context.Context, spec agent.Spec, sink agent.Sink, _ <-chan agent.Control) agent.Outcome {
	a.mu.Lock()
	sid := spec.Thread.ProviderID
	if sid == "" {
		sid = a.nextID
	}
	a.turns = append(a.turns, storageTurnRecord{
		ProviderID: spec.Thread.ProviderID,
		Input:      spec.Run.Input,
	})
	name := a.name
	a.mu.Unlock()

	if err := sink.Bound(sid, "test-model"); err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	if err := sink.Started("turn-" + spec.Run.ID); err != nil {
		return agent.Result(domain.Failed, err.Error())
	}
	_ = sink.Update(agent.Update{
		ID:     "reply",
		Kind:   "assistant",
		Title:  name,
		Status: "completed",
		Text:   "Handled by " + name,
	})
	return agent.Result(domain.Completed, "")
}

func (a *storageTestAdapter) snapshot() []storageTurnRecord {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]storageTurnRecord(nil), a.turns...)
}

func waitStorageRunTerminal(t *testing.T, db *store.Store, runID string) {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		r, err := db.Run(runID)
		if err == nil {
			switch r.State {
			case domain.Completed, domain.Failed, domain.Cancelled, domain.Interrupted:
				return
			}
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for run %s to finish", runID)
}

func TestArchiveNativeReclaimAutoUnarchiveAndCheckpointHandoff(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	agyRec := &storageTestAdapter{name: "agy", nextID: "agy-sess-1"}
	codexRec := &storageTestAdapter{name: "codex", nextID: "codex-sess-1"}
	a, err := New(ctx, root, db, map[string]agent.Adapter{
		"agy":   agyRec,
		"codex": codexRec,
	}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { cancel(); a.Wait() }()

	perform := func(method, key string, in, out any) {
		t.Helper()
		b, err := json.Marshal(in)
		if err != nil {
			t.Fatal(err)
		}
		res, err := a.Handle(ctx, ipc.Request{Method: method, CommandID: key, Params: b})
		if err != nil {
			t.Fatalf("%s: %v", method, err)
		}
		if out != nil {
			rb, err := json.Marshal(res)
			if err != nil {
				t.Fatal(err)
			}
			if err := json.Unmarshal(rb, out); err != nil {
				t.Fatal(err)
			}
		}
	}

	repo := createGitProject(t, root, "proj")
	var proj domain.Project
	perform("project.import", "imp-arc-1", ProjectParams{Path: repo}, &proj)
	var thr domain.Thread
	perform("thread.create", "thr-arc-1", CreateParams{ProjectID: proj.ID, Runtime: "agy", Model: "gemini-4-neon"}, &thr)

	// Turn 1 on AGY -> binds native session "agy-sess-1".
	var r1 domain.Run
	perform("run.send", "send-arc-1", TextParams{ThreadID: thr.ID, Text: "Analyze the storage layer"}, &r1)
	waitStorageRunTerminal(t, db, r1.ID)

	// Ordinary non-task agent turns must NOT persist heavy full-diff snapshot artifacts.
	settledR1, err := db.Run(r1.ID)
	if err != nil {
		t.Fatal(err)
	}
	if settledR1.ArtifactID != "" {
		t.Fatalf("ordinary non-task agent turn should not persist full snapshot artifact, got %q", settledR1.ArtifactID)
	}

	// Seed isolated AGY native files under <dataDir>/runtime-profiles/agy/state/ to verify reclamation.
	convFile := filepath.Join(root, "runtime-profiles", "agy", "state", "conversations", "agy-sess-1.db")
	brainFile := filepath.Join(root, "runtime-profiles", "agy", "state", "brain", "agy-sess-1", "transcript.jsonl")
	if err := os.MkdirAll(filepath.Dir(convFile), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Dir(brainFile), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(convFile, []byte(strings.Repeat("db", 1024)), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(brainFile, []byte(`{"step":1}`), 0o600); err != nil {
		t.Fatal(err)
	}

	// Archive thread via RPC.
	var arcRes store.ArchiveResult
	perform("thread.archive", "arc-cmd-1", ArchiveThreadParams{ThreadID: thr.ID, Mode: domain.ArchiveModeLossless}, &arcRes)
	if !arcRes.Thread.Archived || arcRes.ArchiveBytes <= 0 {
		t.Fatalf("unexpected archive result: %+v", arcRes)
	}
	if _, err := os.Stat(convFile); !os.IsNotExist(err) {
		t.Fatalf("expected AGY conversation .db reclaimed on archive, err=%v", err)
	}
	if _, err := os.Stat(filepath.Dir(brainFile)); !os.IsNotExist(err) {
		t.Fatalf("expected AGY brain dir reclaimed on archive, err=%v", err)
	}

	// Verify storage.stats reports the archived thread cleanly.
	var stats StorageOverview
	perform("storage.stats", "", nil, &stats)
	if stats.Store.ArchivedThreads != 1 || stats.Store.ArchivesBytes <= 0 {
		t.Fatalf("expected 1 archived thread in storage.stats, got %+v", stats.Store)
	}

	// Sending a new message directly to an archived thread must auto-unarchive and inject
	// the saved checkpoint summary + history into a fresh native session!
	agyRec.mu.Lock()
	agyRec.nextID = "agy-sess-2"
	agyRec.mu.Unlock()
	var r2 domain.Run
	perform("run.send", "send-arc-2", TextParams{ThreadID: thr.ID, Text: "Now implement phase 2"}, &r2)
	waitStorageRunTerminal(t, db, r2.ID)

	turns := agyRec.snapshot()
	if len(turns) != 2 {
		t.Fatalf("expected 2 AGY turns, got %d", len(turns))
	}
	if turns[1].ProviderID != "" {
		t.Fatalf("expected fresh native session after archive eviction, got ProviderID=%q", turns[1].ProviderID)
	}
	if !strings.Contains(turns[1].Input, "Archived session checkpoint summary:") ||
		!strings.Contains(turns[1].Input, "Analyze the storage layer") ||
		!strings.Contains(turns[1].Input, "Now implement phase 2") {
		t.Fatalf("expected checkpoint summary + prior history in resumed handoff prompt, got:\n%s", turns[1].Input)
	}

	afterThr, err := db.Thread(thr.ID)
	if err != nil {
		t.Fatal(err)
	}
	if afterThr.Archived || afterThr.StorageTier != domain.StorageTierWarm || afterThr.ProviderID != "agy-sess-2" || afterThr.NativeEvicted {
		t.Fatalf("expected resumed thread back in warm state with new native session, got %+v", afterThr)
	}
}

func TestNativeCacheLRUEvictionAndThreadDelete(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	a, err := New(ctx, root, db, map[string]agent.Adapter{
		"codex": &storageTestAdapter{name: "codex", nextID: "cx-1"},
	}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { cancel(); a.Wait() }()

	// Configure a tight native cache session limit (1 warm session) for deterministic LRU test.
	settings := a.runtimeSettings()
	settings.Storage.NativeCacheMaxSessions = 1
	settings.Storage.DisableNativeCacheGC = false
	if _, err := a.saveSettings(settings); err != nil {
		t.Fatal(err)
	}

	_, err = db.Command(ctx, "seed-lru", "seed-lru", func(c *store.Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: "p-lru", Path: "/p-lru"}, "/p-lru"); err != nil {
			return nil, err
		}
		t1 := domain.Thread{
			ID: "t-old", ProjectID: "p-lru", Runtime: "codex", ProviderID: "codex-old-1111",
			RuntimeSessions: map[string]string{"codex": "codex-old-1111"},
			Worktree: "/p-lru", LastActiveAt: time.Now().UTC().Add(-48 * time.Hour),
		}
		if _, err := c.CreateThread(t1); err != nil {
			return nil, err
		}
		t2 := domain.Thread{
			ID: "t-new", ProjectID: "p-lru", Runtime: "codex", ProviderID: "codex-new-2222",
			RuntimeSessions: map[string]string{"codex": "codex-new-2222"},
			Worktree: "/p-lru", LastActiveAt: time.Now().UTC(),
		}
		return c.CreateThread(t2)
	})
	if err != nil {
		t.Fatal(err)
	}

	oldRollout := filepath.Join(root, "runtime-profiles", "codex", "home", "sessions", "2026", "rollout-codex-old-1111.jsonl")
	newRollout := filepath.Join(root, "runtime-profiles", "codex", "home", "sessions", "2026", "rollout-codex-new-2222.jsonl")
	if err := os.MkdirAll(filepath.Dir(oldRollout), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(oldRollout, []byte(strings.Repeat("x", 4096)), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(newRollout, []byte(strings.Repeat("y", 4096)), 0o600); err != nil {
		t.Fatal(err)
	}

	res, err := a.runStorageMaintenance(ctx, StorageMaintainParams{RunNativeCacheGC: true})
	if err != nil {
		t.Fatal(err)
	}
	if res.NativeSessionsEvicted != 1 || res.NativeCacheFreedBytes < 4096 {
		t.Fatalf("expected 1 LRU native session evicted, got %+v", res)
	}
	if _, err := os.Stat(oldRollout); !os.IsNotExist(err) {
		t.Fatalf("expected oldest codex rollout deleted, err=%v", err)
	}
	if _, err := os.Stat(newRollout); err != nil {
		t.Fatalf("expected newest codex rollout preserved: %v", err)
	}

	// Verify thread.delete RPC removes thread and its native rollout file.
	b, _ := json.Marshal(DeleteThreadParams{ThreadID: "t-new"})
	if _, err := a.Handle(ctx, ipc.Request{Method: "thread.delete", CommandID: "del-new-1", Params: b}); err != nil {
		t.Fatalf("thread.delete failed: %v", err)
	}
	if _, err := os.Stat(newRollout); !os.IsNotExist(err) {
		t.Fatalf("expected deleted thread native rollout reclaimed, err=%v", err)
	}
}
