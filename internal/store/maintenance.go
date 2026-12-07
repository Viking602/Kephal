package store

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

const (
	defaultRetainEvents   = 10000
	defaultRetainCommands = 2000
	defaultVacuumPages    = 256
)

// MaintainOptions controls periodic database & storage housekeeping.
type MaintainOptions struct {
	RetainEvents           int  // Keep at most this many latest event rows (default 10000)
	RetainCommands         int  // Keep at most this many latest idempotency command rows (default 2000)
	PruneNonTaskSnapshots  bool // Drop unpinned snapshot artifacts from ordinary non-task runs
	CompactLegacyTimelines bool // Pack settled legacy uncompressed runs into timeline_chunks
	CompactMaxRuns         int  // Max legacy runs compacted per maintenance pass (default 32)
	VacuumPages            int  // Pages to reclaim via PRAGMA incremental_vacuum (default 256)
	SkipCheckpoint         bool
}

// MaintainReport summarizes space and row reclamation performed by Store.Maintain.
type MaintainReport struct {
	PrunedEvents            int64 `json:"pruned_events"`
	PrunedCommands          int64 `json:"pruned_commands"`
	PrunedSnapshotArtifacts int64 `json:"pruned_snapshot_artifacts"`
	CompactedRuns           int   `json:"compacted_runs"`
	CompactedEntries        int   `json:"compacted_entries"`
	CompactedRawBytes       int64 `json:"compacted_raw_bytes"`
	CompactedStoredBytes    int64 `json:"compacted_stored_bytes"`
	CheckpointBusy          int   `json:"checkpoint_busy"`
	CheckpointLogFrames     int   `json:"checkpoint_log_frames"`
	CheckpointCheckpointed  int   `json:"checkpoint_checkpointed"`
}

// StorageStats reports live disk and logical storage metrics for the store.
type StorageStats struct {
	DBBytes              int64 `json:"db_bytes"`
	WALBytes             int64 `json:"wal_bytes"`
	ArchivesBytes        int64 `json:"archives_bytes"`
	ArtifactsBytes       int64 `json:"artifacts_bytes"`
	BackupsBytes         int64 `json:"backups_bytes"`
	HotTimelineRows      int64 `json:"hot_timeline_rows"`
	WarmChunkRows        int64 `json:"warm_chunk_rows"`
	WarmChunkRawBytes    int64 `json:"warm_chunk_raw_bytes"`
	WarmChunkStoredBytes int64 `json:"warm_chunk_stored_bytes"`
	ArchivedThreads      int64 `json:"archived_threads"`
	ActiveThreads        int64 `json:"active_threads"`
	EventRows            int64 `json:"event_rows"`
	CommandRows          int64 `json:"command_rows"`
}

func upsertRunUsageTx(tx *sql.Tx, threadID, runID, text string) error {
	if runID == "" || strings.TrimSpace(text) == "" {
		return nil
	}
	m, ok := domain.ParseUsage(text)
	if !ok {
		return nil
	}
	// Attribute usage to the thread's runtime/model at the time it was reported
	// (the model is the one the runtime bound, or the session's / DAG node's pin).
	var runtimeID, model string
	if t, terr := one[domain.Thread](tx, "SELECT data FROM threads WHERE id=?", threadID); terr == nil {
		runtimeID, model = t.Runtime, t.Model
	}
	_, err := tx.Exec(`INSERT INTO run_usage(
			run_id, thread_id, runtime, model, total_tokens, input_tokens, output_tokens,
			cache_read_tokens, cache_write_tokens, duration_ms, tokens_per_sec, raw_text
		) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
		ON CONFLICT(run_id) DO UPDATE SET
			thread_id=excluded.thread_id,
			runtime=CASE WHEN excluded.runtime<>'' THEN excluded.runtime ELSE run_usage.runtime END,
			model=CASE WHEN excluded.model<>'' THEN excluded.model ELSE run_usage.model END,
			total_tokens=excluded.total_tokens,
			input_tokens=excluded.input_tokens,
			output_tokens=excluded.output_tokens,
			cache_read_tokens=excluded.cache_read_tokens,
			cache_write_tokens=excluded.cache_write_tokens,
			duration_ms=excluded.duration_ms,
			tokens_per_sec=excluded.tokens_per_sec,
			raw_text=excluded.raw_text`,
		runID, threadID, runtimeID, model, m.TotalTokens, m.InputTokens, m.OutputTokens,
		m.CacheReadTokens, m.CacheWriteTokens, m.DurationMs, m.TokensPerSec, text)
	return err
}

// backfillTieredStorageTx populates run_usage and threads.last_active_at once when upgrading to schema v9.
func backfillTieredStorageTx(tx *sql.Tx) error {
	rows, err := tx.Query(`SELECT thread_id, data FROM timeline
		WHERE json_extract(CAST(data AS TEXT), '$.Kind') = 'usage' ORDER BY seq ASC`)
	if err != nil {
		return err
	}
	type usageItem struct {
		threadID string
		runID    string
		text     string
	}
	var items []usageItem
	for rows.Next() {
		var tid string
		var raw []byte
		if err := rows.Scan(&tid, &raw); err != nil {
			_ = rows.Close()
			return err
		}
		var e domain.Entry
		if json.Unmarshal(raw, &e) == nil && e.RunID != "" && e.Text != "" {
			items = append(items, usageItem{threadID: tid, runID: e.RunID, text: e.Text})
		}
	}
	if err := rows.Close(); err != nil {
		return err
	}
	if err := rows.Err(); err != nil {
		return err
	}
	for _, it := range items {
		// Guard against orphaned usage entries whose run was removed.
		var exists int
		if err := tx.QueryRow("SELECT 1 FROM runs WHERE id=?", it.runID).Scan(&exists); err != nil {
			continue
		}
		if err := upsertRunUsageTx(tx, it.threadID, it.runID, it.text); err != nil {
			return err
		}
	}

	// Backfill last_active_at from the latest run timestamp per thread so auto-archive
	// has accurate activity timestamps immediately after upgrading.
	tRows, err := tx.Query(`SELECT t.id, COALESCE(
			(SELECT MAX(COALESCE(NULLIF(json_extract(CAST(r.data AS TEXT),'$.FinishedAt'),''),
			                     NULLIF(json_extract(CAST(r.data AS TEXT),'$.StartedAt'),''),
			                     json_extract(CAST(r.data AS TEXT),'$.CreatedAt')))
			 FROM runs r WHERE r.thread_id = t.id),
			''
		) FROM threads t`)
	if err != nil {
		return err
	}
	type threadAct struct {
		id string
		at string
	}
	var acts []threadAct
	for tRows.Next() {
		var a threadAct
		if err := tRows.Scan(&a.id, &a.at); err != nil {
			_ = tRows.Close()
			return err
		}
		if strings.TrimSpace(a.at) == "" || strings.HasPrefix(a.at, "0001-") {
			a.at = time.Now().UTC().Format(time.RFC3339Nano)
		}
		acts = append(acts, a)
	}
	if err := tRows.Close(); err != nil {
		return err
	}
	for _, a := range acts {
		if _, err := tx.Exec("UPDATE threads SET last_active_at=?, storage_tier='warm' WHERE id=? AND last_active_at=''", a.at, a.id); err != nil {
			return err
		}
	}
	return nil
}

// Maintain performs bounded, low-impact housekeeping: backfills any legacy run timings,
// prunes aged events & command receipts, optionally compacts legacy settled runs into
// timeline_chunks and drops unpinned non-task snapshot rows, then truncates the WAL and
// runs incremental_vacuum.
func (s *Store) Maintain(ctx context.Context, opts MaintainOptions) (MaintainReport, error) {
	var rep MaintainReport
	retainEvents := opts.RetainEvents
	if retainEvents <= 0 {
		retainEvents = defaultRetainEvents
	}
	retainCommands := opts.RetainCommands
	if retainCommands <= 0 {
		retainCommands = defaultRetainCommands
	}
	vacuumPages := opts.VacuumPages
	if vacuumPages <= 0 {
		vacuumPages = defaultVacuumPages
	}
	maxCompactRuns := opts.CompactMaxRuns
	if maxCompactRuns <= 0 {
		maxCompactRuns = 32
	}

	err := s.write(ctx, func(tx *sql.Tx) error {
		// 1. Persist backfilled timings on legacy terminal runs before pruning old events.
		if err := persistBackfilledRunTimingsTx(tx); err != nil {
			return err
		}

		// 2. Prune events beyond the retain window (delta sync already falls back to
		// full snapshot once cutoff-after > 1000).
		var cutoffSeq int64
		err := tx.QueryRow(`SELECT seq FROM events ORDER BY seq DESC LIMIT 1 OFFSET ?`, retainEvents).Scan(&cutoffSeq)
		if err == nil && cutoffSeq > 0 {
			res, derr := tx.Exec(`DELETE FROM events WHERE seq <= ?`, cutoffSeq)
			if derr != nil {
				return derr
			}
			rep.PrunedEvents, _ = res.RowsAffected()
		}

		// 3. Prune old idempotency command receipts beyond retainCommands.
		var cutoffRowID int64
		err = tx.QueryRow(`SELECT rowid FROM commands ORDER BY rowid DESC LIMIT 1 OFFSET ?`, retainCommands).Scan(&cutoffRowID)
		if err == nil && cutoffRowID > 0 {
			res, derr := tx.Exec(`DELETE FROM commands WHERE rowid <= ?`, cutoffRowID)
			if derr != nil {
				return derr
			}
			rep.PrunedCommands, _ = res.RowsAffected()
		}

		// 4. Optional: remove non-task interactive snapshot artifact rows so orphan disk GC can reclaim them.
		if opts.PruneNonTaskSnapshots {
			n, perr := pruneNonTaskSnapshotArtifactsTx(tx)
			if perr != nil {
				return perr
			}
			rep.PrunedSnapshotArtifacts = n
		}

		// 5. Optional: pack settled legacy uncompressed runs in timeline into zstd timeline_chunks.
		if opts.CompactLegacyTimelines {
			runs, entries, rawB, storedB, cerr := compactLegacyRunsTx(tx, maxCompactRuns)
			if cerr != nil {
				return cerr
			}
			rep.CompactedRuns = runs
			rep.CompactedEntries = entries
			rep.CompactedRawBytes = rawB
			rep.CompactedStoredBytes = storedB
		}

		return nil
	})
	if err != nil {
		return rep, err
	}

	if !opts.SkipCheckpoint {
		_ = s.db.QueryRowContext(ctx, "PRAGMA wal_checkpoint(PASSIVE)").Scan(
			&rep.CheckpointBusy, &rep.CheckpointLogFrames, &rep.CheckpointCheckpointed,
		)
		_, _ = s.db.ExecContext(ctx, fmt.Sprintf("PRAGMA incremental_vacuum(%d)", vacuumPages))
	}
	return rep, nil
}

func persistBackfilledRunTimingsTx(tx *sql.Tx) error {
	rows, err := tx.Query(`SELECT data FROM runs WHERE state IN ('completed','failed','interrupted','cancelled')
		AND (
			json_extract(CAST(data AS TEXT),'$.StartedAt') IS NULL
			OR json_extract(CAST(data AS TEXT),'$.StartedAt') IN ('', '0001-01-01T00:00:00Z')
			OR json_extract(CAST(data AS TEXT),'$.FinishedAt') IS NULL
			OR json_extract(CAST(data AS TEXT),'$.FinishedAt') IN ('', '0001-01-01T00:00:00Z')
		)`)
	if err != nil {
		return err
	}
	var legacy []domain.Run
	for rows.Next() {
		var raw []byte
		if err := rows.Scan(&raw); err != nil {
			_ = rows.Close()
			return err
		}
		var r domain.Run
		if json.Unmarshal(raw, &r) == nil {
			if r.StartedAt.IsZero() || r.FinishedAt.IsZero() {
				legacy = append(legacy, r)
			}
		}
	}
	if err := rows.Close(); err != nil {
		return err
	}
	if len(legacy) == 0 {
		return nil
	}
	backfillRunTimings(tx, legacy)
	for _, r := range legacy {
		if r.FinishedAt.IsZero() {
			if !r.StartedAt.IsZero() {
				r.FinishedAt = r.StartedAt
			} else if !r.CreatedAt.IsZero() {
				r.FinishedAt = r.CreatedAt
			}
		}
		if err := saveRun(tx, r); err != nil {
			return err
		}
	}
	return nil
}

// pruneNonTaskSnapshotArtifactsTx removes snapshot artifact rows that belong to ordinary
// non-task agent runs and are not referenced by tasks, reviews, or published_artifacts.
func pruneNonTaskSnapshotArtifactsTx(tx *sql.Tx) (int64, error) {
	rows, err := tx.Query(`SELECT a.id, a.run_id FROM artifacts a
		JOIN runs r ON r.id = a.run_id
		WHERE json_extract(CAST(a.data AS TEXT),'$.Kind') = 'snapshot'
		  AND COALESCE(json_extract(CAST(r.data AS TEXT),'$.TaskID'), '') = ''
		  AND COALESCE(json_extract(CAST(r.data AS TEXT),'$.Kind'), '') = 'agent'
		  AND NOT EXISTS(SELECT 1 FROM published_artifacts p WHERE p.artifact_id = a.id)
		  AND NOT EXISTS(SELECT 1 FROM tasks tk WHERE json_extract(CAST(tk.data AS TEXT),'$.SnapshotID') = a.id OR json_extract(CAST(tk.data AS TEXT),'$.EvidenceID') = a.id)
		  AND NOT EXISTS(SELECT 1 FROM reviews rv WHERE json_extract(CAST(rv.data AS TEXT),'$.SnapshotID') = a.id OR json_extract(CAST(rv.data AS TEXT),'$.EvidenceID') = a.id OR json_extract(CAST(rv.data AS TEXT),'$.ArtifactID') = a.id)`)
	if err != nil {
		return 0, err
	}
	type pair struct{ aid, rid string }
	var doomed []pair
	for rows.Next() {
		var p pair
		if err := rows.Scan(&p.aid, &p.rid); err != nil {
			_ = rows.Close()
			return 0, err
		}
		doomed = append(doomed, p)
	}
	if err := rows.Close(); err != nil {
		return 0, err
	}
	var pruned int64
	for _, p := range doomed {
		if _, err := tx.Exec("DELETE FROM artifacts WHERE id=?", p.aid); err != nil {
			return pruned, err
		}
		if r, err := one[domain.Run](tx, "SELECT data FROM runs WHERE id=?", p.rid); err == nil && r.ArtifactID == p.aid {
			r.ArtifactID = ""
			if err := saveRun(tx, r); err != nil {
				return pruned, err
			}
		}
		pruned++
	}
	return pruned, nil
}

// ReferencedArtifactDigests returns the set of SHA-256 digests currently referenced by artifacts table rows.
func (s *Store) ReferencedArtifactDigests() (map[string]struct{}, error) {
	rows, err := s.rdb.Query(`SELECT DISTINCT json_extract(CAST(data AS TEXT),'$.Digest') FROM artifacts`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	keep := make(map[string]struct{})
	for rows.Next() {
		var d sql.NullString
		if err := rows.Scan(&d); err != nil {
			return nil, err
		}
		if d.Valid && d.String != "" {
			keep[d.String] = struct{}{}
		}
	}
	return keep, rows.Err()
}

// StorageStats inspects SQLite tables and on-disk storage directories to report storage health.
func (s *Store) StorageStats(ctx context.Context) (StorageStats, error) {
	var st StorageStats
	if info, err := os.Stat(filepath.Join(s.dir, "kephal.sqlite")); err == nil {
		st.DBBytes = info.Size()
	}
	if info, err := os.Stat(filepath.Join(s.dir, "kephal.sqlite-wal")); err == nil {
		st.WALBytes = info.Size()
	}
	st.ArchivesBytes = dirBytes(filepath.Join(s.dir, "archives"))
	st.ArtifactsBytes = dirBytes(filepath.Join(s.dir, "artifacts"))
	st.BackupsBytes = dirBytes(filepath.Join(s.dir, "backups"))

	_ = s.rdb.QueryRowContext(ctx, "SELECT COUNT(*) FROM timeline").Scan(&st.HotTimelineRows)
	_ = s.rdb.QueryRowContext(ctx, "SELECT COUNT(*), COALESCE(SUM(raw_bytes),0), COALESCE(SUM(LENGTH(payload)),0) FROM timeline_chunks").Scan(
		&st.WarmChunkRows, &st.WarmChunkRawBytes, &st.WarmChunkStoredBytes)
	_ = s.rdb.QueryRowContext(ctx, "SELECT COUNT(*) FROM threads WHERE storage_tier='archived'").Scan(&st.ArchivedThreads)
	_ = s.rdb.QueryRowContext(ctx, "SELECT COUNT(*) FROM threads WHERE storage_tier<>'archived'").Scan(&st.ActiveThreads)
	_ = s.rdb.QueryRowContext(ctx, "SELECT COUNT(*) FROM events").Scan(&st.EventRows)
	_ = s.rdb.QueryRowContext(ctx, "SELECT COUNT(*) FROM commands").Scan(&st.CommandRows)
	return st, nil
}

func dirBytes(root string) int64 {
	var total int64
	_ = filepath.WalkDir(root, func(_ string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return nil
		}
		if info, ierr := d.Info(); ierr == nil {
			total += info.Size()
		}
		return nil
	})
	return total
}

// RunUsageAttribution is the runtime/model recorded in run_usage for one run.
type RunUsageAttribution struct {
	Runtime string
	Model   string
}

// RunUsageAttribution returns the runtime/model attributed to a run's usage row.
func (s *Store) RunUsageAttribution(ctx context.Context, runID string) (RunUsageAttribution, error) {
	var out RunUsageAttribution
	err := s.db.QueryRowContext(ctx, `SELECT runtime, model FROM run_usage WHERE run_id=?`, runID).Scan(&out.Runtime, &out.Model)
	return out, err
}
