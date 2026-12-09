package store

import (
	"context"
	"fmt"
	"strings"
	"testing"

	"kephal/internal/domain"
)

// Read an ordinary page from a long transcript. The oldest turn on the page
// spans its boundary, so the reader also has to find the rest of that turn.
func BenchmarkLongTranscriptPage(b *testing.B) {
	ctx := context.Background()
	db, err := Open(ctx, b.TempDir())
	if err != nil {
		b.Fatal(err)
	}
	defer db.Close()
	_, err = db.Command(ctx, "fixture", "fixture", func(c *Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: "p", Path: "bench"}, "bench"); err != nil {
			return nil, err
		}
		return c.CreateThread(domain.Thread{ID: "th", Runtime: "codex", Worktree: "bench", ProjectID: "p"})
	})
	if err != nil {
		b.Fatal(err)
	}
	tx, err := db.db.Begin()
	if err != nil {
		b.Fatal(err)
	}
	defer tx.Rollback()
	body := strings.Repeat("tool output line\n", 256)
	for i := range 16384 {
		e := domain.Entry{ID: fmt.Sprintf("e-%d", i), Seq: int64(i + 1), RunID: fmt.Sprintf("r-%d", i/32), Kind: "tool", Title: "Shell · go test", Text: body}
		if err := put(tx, e, "INSERT INTO timeline(id,thread_id,seq,data) VALUES(?,?,?,?)", e.ID, "th", e.Seq); err != nil {
			b.Fatal(err)
		}
	}
	if err := tx.Commit(); err != nil {
		b.Fatal(err)
	}
	b.ReportAllocs()
	b.ResetTimer()
	for range b.N {
		entries, older, err := db.History("th", 0)
		if err != nil || !older || len(entries) != 256 || entries[0].Seq != 16384-255 || entries[255].Text != body {
			b.Fatalf("wrong history page, entries=%d older=%t err=%v", len(entries), older, err)
		}
	}
}
