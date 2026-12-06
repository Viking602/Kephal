package app

import (
	"os"
	"path/filepath"
	"testing"

	"kephal/internal/store"
)

func TestAnnotateDAGRunCallersReadsCallerJSON(t *testing.T) {
	withThread := t.TempDir()
	if err := os.WriteFile(filepath.Join(withThread, "caller.json"), []byte(`{"runtime":"claude","thread_id":"th-42","source":"thread"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	noFile := t.TempDir()
	runs := []store.DAGRunRecord{
		{ID: "a", RunDir: withThread},
		{ID: "b", RunDir: noFile},
		{ID: "c"},
		{ID: "d", RunDir: withThread, CallerThreadID: "keep"},
	}
	annotateDAGRunCallers(runs)
	if runs[0].CallerThreadID != "th-42" {
		t.Fatalf("expected caller thread from caller.json, got %q", runs[0].CallerThreadID)
	}
	if runs[1].CallerThreadID != "" || runs[2].CallerThreadID != "" {
		t.Fatalf("runs without caller.json must stay unattributed: %+v", runs[1:3])
	}
	if runs[3].CallerThreadID != "keep" {
		t.Fatalf("existing caller thread must not be overwritten, got %q", runs[3].CallerThreadID)
	}
}
