package agy

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"unicode/utf8"

	"kephal/internal/domain"
)

func TestWritePreviewKeepsCodeContentAndSkipsAmbiguousHistory(t *testing.T) {
	const limit = 4096
	args := map[string]any{"CodeContent": strings.Repeat("文件<&>行", 2300), "TargetFile": "one.go"}
	first, _ := json.Marshal(args)
	entry := domain.Entry{ID: "call", Kind: "tool", Title: "write_to_file"}
	preview := TimelineWritePreview(entry.Title, string(first)+"\n"+strings.Repeat("尾", limit), limit)
	var header map[string]any
	if err := json.NewDecoder(strings.NewReader(preview)).Decode(&header); err != nil || !utf8.ValidString(preview) || len(preview) > limit ||
		header["TargetFile"] != "one.go" || header[domain.WritePreviewLinesKey] != float64(1) {
		t.Fatalf("preview size=%d, path=%v count=%v err=%v", len(preview), header["TargetFile"], header[domain.WritePreviewLinesKey], err)
	}
	dir := t.TempDir()
	logs := filepath.Join(dir, "runtime-profiles", "agy", "state", "brain", "session", ".system_generated", "logs")
	if err := os.MkdirAll(logs, 0700); err != nil {
		t.Fatal(err)
	}
	args["TargetFile"] = "two.go"
	second, _ := json.Marshal(args)
	record, _ := json.Marshal(map[string]any{"type": "PLANNER_RESPONSE", "tool_calls": []any{
		map[string]any{"name": entry.Title, "args": json.RawMessage(first)},
		map[string]any{"name": entry.Title, "args": json.RawMessage(second)},
	}})
	if err := os.WriteFile(filepath.Join(logs, "transcript_full.jsonl"), record, 0600); err != nil {
		t.Fatal(err)
	}
	prefix := first[:limit-64]
	for !utf8.Valid(prefix) {
		prefix = prefix[:len(prefix)-1]
	}
	entry.Text = string(prefix) + domain.TruncatedOutputSuffix
	matches := RecoverWritePreviews(t.Context(), dir, "session", []domain.Entry{entry}, limit)
	if recovered, seen := matches[entry.ID]; !seen || recovered != "" {
		t.Fatal("two distinct paths sharing the retained content must stay unresolved")
	}
	entry.Text = string(first) + "\ntruncated tool output" + domain.TruncatedOutputSuffix
	if LegacyWritePrefix(entry) != "" {
		t.Fatal("an intact argument object already has its filename")
	}
}
