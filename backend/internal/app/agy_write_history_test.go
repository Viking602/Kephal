package app

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

func TestLargeAGYWriteHistory(t *testing.T) {
	ctx, dir := t.Context(), t.TempDir()
	db, err := store.Open(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	thread := domain.Thread{ID: "chat", ProjectID: "project", Worktree: dir, Runtime: "agy"}
	_, err = db.Command(ctx, "setup", "setup", func(c *store.Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: thread.ProjectID, Path: dir}, dir); err != nil {
			return nil, err
		}
		if _, err := c.CreateThread(thread); err != nil {
			return nil, err
		}
		return c.Enqueue(thread.ID, "write", "agent", true)
	})
	if err != nil {
		t.Fatal(err)
	}
	run, _, err := db.Claim(ctx)
	if err != nil {
		t.Fatal(err)
	}
	const session = "agy-conversation"
	if err := db.Started(ctx, run, session, "agy"); err != nil {
		t.Fatal(err)
	}
	const path = "C:\\项目\\nativeui\\theme.go"
	args := map[string]any{"Content": strings.Repeat("test <甲> && 界\r\n", 6000), "Overwrite": true, "Path": path}
	raw, _ := json.Marshal(args)
	payload := string(raw) + "\nWrite successful"
	// Reproduce the old sink's truncation before the journal's own bound.
	err = db.Updates(ctx, run, "agy", []store.Update{{ID: "old", Kind: "tool", Title: "write_file", Text: agent.SafeText(payload, store.MaxEntryText), Status: "completed"}})
	if err != nil {
		t.Fatal(err)
	}
	sink := streamSink{ctx: ctx, db: db, r: run, source: "agy"}
	if err := sink.Update(agent.Update{ID: "new", Kind: "tool", Title: "write_to_file", Text: payload, Status: "completed"}); err != nil {
		t.Fatal(err)
	}
	if err := sink.flush(); err != nil {
		t.Fatal(err)
	}
	logs := filepath.Join(dir, "runtime-profiles", "agy", "state", "brain", session, ".system_generated", "logs")
	if err := os.MkdirAll(logs, 0700); err != nil {
		t.Fatal(err)
	}
	record, _ := json.Marshal(map[string]any{"type": "PLANNER_RESPONSE", "tool_calls": []any{map[string]any{"name": "write_file", "args": args}}})
	if err := os.WriteFile(filepath.Join(logs, "transcript_full.jsonl"), append(record, '\n'), 0600); err != nil {
		t.Fatal(err)
	}
	a := &App{db: db, dataDir: dir}
	check := func(e domain.Entry) {
		t.Helper()
		var got map[string]any
		if err := json.NewDecoder(strings.NewReader(e.Text)).Decode(&got); err != nil || len(e.Text) > store.MaxEntryText ||
			got["Path"] != path || got[domain.WritePreviewLinesKey] != float64(6000) {
			t.Fatalf("%s: preview bytes=%d, path=%v lines=%v err=%v", e.ID, len(e.Text), got["Path"], got[domain.WritePreviewLinesKey], err)
		}
	}
	for _, compact := range []bool{false, true} {
		params, _ := json.Marshal(ThreadParams{ThreadID: thread.ID, Compact: compact})
		reply, err := a.Handle(ctx, ipc.Request{Method: "snapshot", Params: params})
		if err != nil {
			t.Fatal(err)
		}
		count := 0
		for _, e := range reply.(domain.Snapshot).Timeline {
			if e.Kind == "tool" {
				check(e)
				count++
			}
		}
		if count != 2 {
			t.Fatalf("got %d write entries", count)
		}
	}
	old, err := db.TimelineEntry(thread.ID, run.ID+"/old")
	if err != nil || !strings.HasSuffix(old.Text, domain.TruncatedOutputSuffix) {
		t.Fatalf("original historical record changed, err=%v", err)
	}
	params, _ := json.Marshal(EntryParams{ThreadID: thread.ID, EntryID: old.ID})
	reply, err := a.Handle(ctx, ipc.Request{Method: "timeline.entry", Params: params})
	if err != nil {
		t.Fatal(err)
	}
	check(reply.(domain.Entry))
}
