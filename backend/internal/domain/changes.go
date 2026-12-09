package domain

import (
	"strings"

	"github.com/MoeForge/moego/json"
)

const maxSerializedChangedFiles = 600

// WritePreviewLinesKey records the full content line count when a tool's
// JSON write arguments contain only the beginning of the file.
const WritePreviewLinesKey = "_kephal_write_lines"

// ChangedFile describes a single file modified during an agent turn.
type ChangedFile struct {
	Path    string `json:"path"`
	Status  string `json:"status,omitempty"`
	Added   int    `json:"added,omitempty"`
	Removed int    `json:"removed,omitempty"`
	Binary  bool   `json:"binary,omitempty"`
}

// TurnChanges summarizes all files changed during a single run/turn.
type TurnChanges struct {
	Files          []ChangedFile `json:"files"`
	Added          int           `json:"added"`
	Removed        int           `json:"removed"`
	TruncatedCount int           `json:"truncatedCount,omitempty"`
}

// FormatTurnChanges serializes TurnChanges as compact JSON suitable for a timeline entry.
// Returns "" when no files changed.
func FormatTurnChanges(tc TurnChanges) string {
	if len(tc.Files) == 0 {
		return ""
	}
	out := tc
	if len(out.Files) > maxSerializedChangedFiles {
		out.TruncatedCount += len(out.Files) - maxSerializedChangedFiles
		out.Files = out.Files[:maxSerializedChangedFiles]
	}
	if out.Added == 0 && out.Removed == 0 {
		for _, f := range tc.Files {
			out.Added += f.Added
			out.Removed += f.Removed
		}
	}
	b, err := json.Marshal(out)
	if err != nil {
		return ""
	}
	return string(b)
}

// ParseTurnChanges decodes a serialized TurnChanges timeline entry payload.
func ParseTurnChanges(raw string) (TurnChanges, bool) {
	raw = strings.TrimSpace(raw)
	if raw == "" || !strings.HasPrefix(raw, "{") {
		return TurnChanges{}, false
	}
	var tc TurnChanges
	if err := json.Unmarshal([]byte(raw), &tc); err != nil {
		return TurnChanges{}, false
	}
	if len(tc.Files) == 0 {
		return TurnChanges{}, false
	}
	if tc.Added == 0 && tc.Removed == 0 {
		for _, f := range tc.Files {
			tc.Added += f.Added
			tc.Removed += f.Removed
		}
	}
	return tc, true
}
