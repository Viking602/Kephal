package store

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	"kephal/internal/domain"
)

func seedMultiTurnSession(t *testing.T, db *Store, projectID, threadID, runtimeID string, turns int) (domain.Thread, []domain.Run) {
	t.Helper()
	ctx := context.Background()
	_, err := db.Command(ctx, "setup-"+threadID, "setup-"+threadID, func(c *Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: projectID, Name: "Proj " + projectID, Path: "/repo/" + projectID}, "/repo/"+projectID); err != nil {
			return nil, err
		}
		return c.CreateThread(domain.Thread{
			ID:        threadID,
			ProjectID: projectID,
			Title:     "Session " + threadID,
			Runtime:   runtimeID,
			Model:     "gpt-6.2-sol",
			Worktree:  "/repo/" + projectID,
			Branch:    "main",
		})
	})
	must(t, err)

	var runs []domain.Run
	largeToolOut := strings.Repeat("func compute(x int) int { return x * 2 }\n", 300) // ~12KB per tool
	for i := 1; i <= turns; i++ {
		cmdID := fmt.Sprintf("enq-%s-%d", threadID, i)
		_, err := db.Command(ctx, cmdID, cmdID, func(c *Command) (any, error) {
			return c.Enqueue(threadID, fmt.Sprintf("Implement feature step %d", i), "agent", true)
		})
		must(t, err)
		r, _, err := db.Claim(ctx)
		must(t, err)
		must(t, db.Bind(ctx, r, "native-"+threadID, "gpt-6.2-sol"))
		must(t, db.Started(ctx, r, fmt.Sprintf("turn-%d", i), runtimeID))
		must(t, db.Updates(ctx, r, runtimeID, []Update{
			{ID: "reason-1", Kind: "reasoning", Title: "Thinking", Status: "completed", Text: fmt.Sprintf("Reasoning for step %d", i)},
			{ID: "tool-1", Kind: "tool", Title: "Shell · go test", Status: "completed", Text: fmt.Sprintf("START-STEP-%d\n%sEND-STEP-%d\n", i, largeToolOut, i)},
			{ID: "changes", Kind: "changes", Title: "Changed files", Status: "completed", Text: fmt.Sprintf(`{"files":[{"path":"internal/step_%d.go","status":"M"}]}`, i)},
			{ID: "asst-1", Kind: "assistant", Title: "Codex", Status: "completed", Text: fmt.Sprintf("Completed feature step %d cleanly.", i)},
			{ID: "usage", Kind: "usage", Text: domain.MarshalUsage(domain.UsageMetrics{
				TotalTokens:     1000,
				InputTokens:     200,
				CacheReadTokens: 600,
				OutputTokens:    200,
				TokensPerSec:    50,
				DurationMs:      4000,
			})},
		}))
		must(t, db.Finish(ctx, r, domain.Completed, runtimeID, "", nil, Followup{}))
		runs = append(runs, r)
	}
	th, err := db.Thread(threadID)
	must(t, err)
	return th, runs
}

func TestWarmRunChunkingCompressionAndHydration(t *testing.T) {
	ctx := context.Background()
	db, err := Open(ctx, t.TempDir())
	must(t, err)
	defer db.Close()

	th, runs := seedMultiTurnSession(t, db, "proj-chunk", "thr-chunk", "codex", 4)

	// Finished runs must be packed out of hot timeline into compressed timeline_chunks.
	var hotCount, chunkCount int
	var rawTotal, storedTotal int64
	must(t, db.db.QueryRow("SELECT COUNT(*) FROM timeline WHERE thread_id=?", th.ID).Scan(&hotCount))
	must(t, db.db.QueryRow("SELECT COUNT(*), COALESCE(SUM(raw_bytes),0), COALESCE(SUM(LENGTH(payload)),0) FROM timeline_chunks WHERE thread_id=?", th.ID).Scan(&chunkCount, &rawTotal, &storedTotal))
	if hotCount != 0 {
		t.Fatalf("expected 0 hot timeline rows after settled runs were chunked, got %d", hotCount)
	}
	if chunkCount != 4 {
		t.Fatalf("expected 4 warm chunks (1 per run), got %d", chunkCount)
	}
	if storedTotal >= rawTotal/4 {
		t.Fatalf("expected strong zstd compression on warm chunks: raw=%d stored=%d", rawTotal, storedTotal)
	}

	// Verify full timeline, single-entry lookup, and tool OutputHead/OutputTail hydration.
	all, err := db.ThreadTimeline(th.ID)
	must(t, err)
	if len(all) != 4*7 { // input + reason + tool + changes + asst + usage + result
		t.Fatalf("expected 28 total entries across 4 runs, got %d", len(all))
	}
	toolEntry, err := db.TimelineEntry(th.ID, runs[1].ID+"/tool-1")
	must(t, err)
	if !strings.Contains(toolEntry.Text, "START-STEP-2") || !strings.Contains(toolEntry.Text, "END-STEP-2") {
		t.Fatalf("unexpected chunked tool entry text")
	}
	if toolEntry.OutputTail == "" || !strings.Contains(toolEntry.OutputTail, "END-STEP-2") {
		t.Fatalf("expected hydrated OutputTail on read, got %q", toolEntry.OutputTail)
	}
}

func TestArchiveSeekableBrowseUsagePreservationAndUnarchive(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	db, err := Open(ctx, dir)
	must(t, err)
	defer db.Close()

	th, runs := seedMultiTurnSession(t, db, "proj-arc", "thr-arc", "agy", 6)

	beforeStats, err := db.UsageStats(ctx, time.Now())
	must(t, err)
	if beforeStats.TotalTokens != 6000 {
		t.Fatalf("expected 6000 tokens before archive, got %+v", beforeStats)
	}

	// Archive in lossless mode.
	arcRes, err := db.ArchiveThread(ctx, th.ID, ArchiveOptions{Mode: domain.ArchiveModeLossless})
	must(t, err)
	if !arcRes.Thread.Archived || arcRes.Thread.StorageTier != domain.StorageTierArchived {
		t.Fatalf("expected thread marked archived: %+v", arcRes.Thread)
	}
	if arcRes.ArchiveBytes <= 0 || arcRes.ArchiveBytes >= arcRes.OriginalRawBytes/4 {
		t.Fatalf("expected high archive compression: raw=%d archive=%d", arcRes.OriginalRawBytes, arcRes.ArchiveBytes)
	}
	if arcRes.EvictedNativeSessions["agy"] != "native-thr-arc" {
		t.Fatalf("expected evicted native session recorded, got %+v", arcRes.EvictedNativeSessions)
	}
	if !strings.Contains(arcRes.Thread.HandoffSummary, "internal/step_6.go") {
		t.Fatalf("expected archive HandoffSummary to capture changed files, got: %s", arcRes.Thread.HandoffSummary)
	}

	// DB timeline and timeline_chunks must be completely empty for the archived thread.
	var hotCnt, chunkCnt int
	must(t, db.db.QueryRow("SELECT COUNT(*) FROM timeline WHERE thread_id=?", th.ID).Scan(&hotCnt))
	must(t, db.db.QueryRow("SELECT COUNT(*) FROM timeline_chunks WHERE thread_id=?", th.ID).Scan(&chunkCnt))
	if hotCnt != 0 || chunkCnt != 0 {
		t.Fatalf("expected DB timeline/chunks cleared on archive, got hot=%d chunks=%d", hotCnt, chunkCnt)
	}

	// Zero-unarchive read-only browsing via Snapshot, HistoryWithOptions, and TimelineEntry.
	snap, err := db.SnapshotWithOptions(ctx, th.ID, nil, TimelineOptions{MaxTurns: 2, SkipExtras: true})
	must(t, err)
	if !snap.HasOlder {
		t.Fatalf("expected HasOlder=true when viewing tail 2 of 6 archived turns")
	}
	var snapInputs []string
	for _, e := range snap.Timeline {
		if e.Kind == "input" {
			snapInputs = append(snapInputs, e.Text)
		}
	}
	if len(snapInputs) != 2 || snapInputs[0] != "Implement feature step 5" || snapInputs[1] != "Implement feature step 6" {
		t.Fatalf("unexpected archived tail-2 inputs: %v", snapInputs)
	}

	// Paginate backwards into archived .karc frames.
	older, hasOlder, err := db.HistoryWithOptions(th.ID, snap.Timeline[0].Seq, TimelineOptions{MaxTurns: 2})
	must(t, err)
	if !hasOlder {
		t.Fatalf("expected HasOlder=true for turns 1-2 remaining in archive")
	}
	var olderInputs []string
	for _, e := range older {
		if e.Kind == "input" {
			olderInputs = append(olderInputs, e.Text)
		}
	}
	if len(olderInputs) != 2 || olderInputs[0] != "Implement feature step 3" || olderInputs[1] != "Implement feature step 4" {
		t.Fatalf("unexpected archived page-2 inputs: %v", olderInputs)
	}

	// Single entry lookup directly from archived .karc.
	entry, err := db.TimelineEntry(th.ID, runs[0].ID+"/asst-1")
	must(t, err)
	if entry.Text != "Completed feature step 1 cleanly." {
		t.Fatalf("unexpected archived single entry: %+v", entry)
	}

	// UsageStats must remain 100% intact after archiving!
	afterStats, err := db.UsageStats(ctx, time.Now())
	must(t, err)
	if afterStats.TotalTokens != beforeStats.TotalTokens || afterStats.CacheReadTokens != beforeStats.CacheReadTokens {
		t.Fatalf("usage stats changed after archiving: before=%+v after=%+v", beforeStats, afterStats)
	}

	// Unarchive restores chunks into timeline_chunks and removes .karc while retaining HandoffSummary.
	restored, err := db.UnarchiveThread(ctx, th.ID)
	must(t, err)
	if restored.Archived || restored.StorageTier != domain.StorageTierWarm || !restored.NativeEvicted || restored.HandoffSummary == "" {
		t.Fatalf("unexpected unarchived thread state: %+v", restored)
	}
	if _, err := os.Stat(arcRes.ArchivePath); !os.IsNotExist(err) {
		t.Fatalf("expected .karc removed after unarchive, stat err=%v", err)
	}
	must(t, db.db.QueryRow("SELECT COUNT(*) FROM timeline_chunks WHERE thread_id=?", th.ID).Scan(&chunkCnt))
	if chunkCnt != 6 {
		t.Fatalf("expected 6 restored warm chunks, got %d", chunkCnt)
	}
	fullRestored, err := db.ThreadTimeline(th.ID)
	must(t, err)
	if len(fullRestored) != 6*7 {
		t.Fatalf("expected 42 entries restored, got %d", len(fullRestored))
	}
}

func TestCompactedArchiveModeAndChecksumVerification(t *testing.T) {
	ctx := context.Background()
	db, err := Open(ctx, t.TempDir())
	must(t, err)
	defer db.Close()

	th, runs := seedMultiTurnSession(t, db, "proj-cmp", "thr-cmp", "codex", 3)

	res, err := db.ArchiveThread(ctx, th.ID, ArchiveOptions{Mode: domain.ArchiveModeCompacted})
	must(t, err)
	if res.Thread.ArchiveMode != domain.ArchiveModeCompacted {
		t.Fatalf("expected compacted archive mode, got %q", res.Thread.ArchiveMode)
	}

	// Assistant text must remain 100% lossless, while 12KB tool output must be compacted with head+tail.
	asst, err := db.TimelineEntry(th.ID, runs[1].ID+"/asst-1")
	must(t, err)
	if asst.Text != "Completed feature step 2 cleanly." {
		t.Fatalf("assistant message altered in compacted archive: %q", asst.Text)
	}
	tool, err := db.TimelineEntry(th.ID, runs[1].ID+"/tool-1")
	must(t, err)
	if !strings.Contains(tool.Text, "START-STEP-2") || !strings.Contains(tool.Text, "END-STEP-2") ||
		!strings.Contains(tool.Text, "[archived tool output compacted]") || len(tool.Text) > 4096 {
		t.Fatalf("expected compacted tool text keeping head+tail (<=4KB), got len=%d", len(tool.Text))
	}

	// Corrupt a byte in the .karc header and ensure checksum validation catches it cleanly.
	raw, err := os.ReadFile(res.ArchivePath)
	must(t, err)
	raw[10] ^= 0xff
	must(t, os.WriteFile(res.ArchivePath, raw, 0o600))
	db.archives.Evict(th.ID)
	if _, err := readKarcIndex(res.ArchivePath); err == nil {
		t.Fatal("expected CRC checksum error on corrupted .karc header")
	}
}

func TestMaintainPrunesEventsCompactsLegacyAndDeleteThread(t *testing.T) {
	ctx := context.Background()
	db, err := Open(ctx, t.TempDir())
	must(t, err)
	defer db.Close()

	th, runs := seedMultiTurnSession(t, db, "proj-mnt", "thr-mnt", "codex", 2)

	// Simulate legacy uncompressed rows left directly in timeline + excess events + a non-task snapshot artifact.
	must(t, db.write(ctx, func(tx *sql.Tx) error {
		if _, err := tx.Exec("DELETE FROM timeline_chunks WHERE thread_id=?", th.ID); err != nil {
			return err
		}
		if err := saveEntry(tx, th.ID, domain.Entry{
			Seq: 9000, ID: runs[0].ID + "/legacy-tool", RunID: runs[0].ID,
			Kind: "tool", Title: "legacy", Status: "completed", Text: strings.Repeat("legacy line\n", 200),
		}); err != nil {
			return err
		}
		if err := put(tx, domain.Artifact{ID: "art-non-task", RunID: runs[0].ID, Kind: "snapshot", Digest: domain.Digest([]byte("x")), Size: 1},
			"INSERT INTO artifacts(id,run_id,data) VALUES(?,?,?)", "art-non-task", runs[0].ID); err != nil {
			return err
		}
		for i := 0; i < 60; i++ {
			if _, err := event(tx, "TextDelta", "codex", th.ID, runs[0].ID, 1); err != nil {
				return err
			}
		}
		return nil
	}))

	rep, err := db.Maintain(ctx, MaintainOptions{
		RetainEvents:           15,
		RetainCommands:         5,
		PruneNonTaskSnapshots:  true,
		CompactLegacyTimelines: true,
	})
	must(t, err)
	if rep.PrunedEvents < 40 {
		t.Fatalf("expected excess events pruned, got %+v", rep)
	}
	if rep.PrunedSnapshotArtifacts != 1 {
		t.Fatalf("expected 1 non-task snapshot pruned, got %+v", rep)
	}
	if rep.CompactedRuns != 1 || rep.CompactedEntries != 1 {
		t.Fatalf("expected 1 legacy run compacted, got %+v", rep)
	}

	// Verify DeleteThread cleanly cascades and removes the thread.
	_, err = db.Command(ctx, "del-thr", "del-thr", func(c *Command) (any, error) {
		return c.DeleteThread(th.ID)
	})
	must(t, err)
	if _, err := db.Thread(th.ID); err == nil {
		t.Fatal("expected deleted thread to be gone")
	}
}

func BenchmarkArchivedSeekableTailPage(b *testing.B) {
	ctx := context.Background()
	db, err := Open(ctx, b.TempDir())
	if err != nil {
		b.Fatal(err)
	}
	defer db.Close()

	_, err = db.Command(ctx, "setup-b", "setup-b", func(c *Command) (any, error) {
		if _, err := c.Import(domain.Project{ID: "pb", Path: "/pb"}, "/pb"); err != nil {
			return nil, err
		}
		return c.CreateThread(domain.Thread{ID: "tb", ProjectID: "pb", Runtime: "codex", Worktree: "/pb"})
	})
	if err != nil {
		b.Fatal(err)
	}
	body := strings.Repeat("tool output line\n", 128)
	for turn := 1; turn <= 40; turn++ {
		_, err = db.Command(ctx, fmt.Sprintf("r-%d", turn), fmt.Sprintf("r-%d", turn), func(c *Command) (any, error) {
			return c.Enqueue("tb", fmt.Sprintf("turn %d", turn), "agent", true)
		})
		if err != nil {
			b.Fatal(err)
		}
		r, _, err := db.Claim(ctx)
		if err != nil {
			b.Fatal(err)
		}
		updates := make([]Update, 0, 20)
		for j := 0; j < 19; j++ {
			updates = append(updates, Update{ID: fmt.Sprintf("t-%d", j), Kind: "tool", Title: "Shell", Status: "completed", Text: body})
		}
		updates = append(updates, Update{ID: "a-1", Kind: "assistant", Title: "Codex", Status: "completed", Text: "done"})
		if err := db.Updates(ctx, r, "codex", updates); err != nil {
			b.Fatal(err)
		}
		if err := db.Finish(ctx, r, domain.Completed, "codex", "", nil, Followup{}); err != nil {
			b.Fatal(err)
		}
	}
	if _, err := db.ArchiveThread(ctx, "tb", ArchiveOptions{Mode: domain.ArchiveModeLossless}); err != nil {
		b.Fatal(err)
	}

	b.ReportAllocs()
	b.ResetTimer()
	for range b.N {
		db.archives.Clear() // Measure cold seekable read from disk (no frame cache)
		entries, older, err := db.History("tb", 0)
		if err != nil || !older || len(entries) < 200 {
			b.Fatalf("unexpected archived page: err=%v older=%v len=%d", err, older, len(entries))
		}
	}
}
