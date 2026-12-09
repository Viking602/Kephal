package store

import (
	"context"
	"database/sql"
	"embed"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

//go:embed migrations/*.sql
var migrations embed.FS

const (
	walJournalSizeLimitBytes = 16 << 20 // 16 MiB WAL cap to prevent unbounded -wal growth
	maxRetainedBackups       = 2
)

func (s *Store) init(ctx context.Context) error {
	var version int
	if err := s.db.QueryRowContext(ctx, "PRAGMA user_version").Scan(&version); err != nil {
		return err
	}
	if version == 0 {
		// Must be set before any table is created so SQLite allocates pointer-map pages
		// for non-blocking PRAGMA incremental_vacuum reclamation.
		_, _ = s.db.ExecContext(ctx, "PRAGMA auto_vacuum=INCREMENTAL")
	}
	for _, statement := range []string{
		"PRAGMA busy_timeout=5000",
		"PRAGMA journal_mode=WAL",
		fmt.Sprintf("PRAGMA journal_size_limit=%d", walJournalSizeLimitBytes),
		"PRAGMA synchronous=FULL",
		"PRAGMA foreign_keys=ON",
	} {
		if _, err := s.db.ExecContext(ctx, statement); err != nil {
			return err
		}
	}
	files := []string{
		"migrations/001_initial.sql",
		"migrations/002_tasks.sql",
		"migrations/003_reviews.sql",
		"migrations/004_tools.sql",
		"migrations/005_plain_dirs.sql",
		"migrations/006_thread_leases.sql",
		"migrations/007_timeline_event_entry.sql",
		"migrations/008_timeline_run_index.sql",
		"migrations/009_tiered_session_storage.sql",
		"migrations/010_dag_runs.sql",
	}
	if version > len(files) {
		return fmt.Errorf("database version %d requires a newer kephal", version)
	}
	if version < len(files) {
		if version > 0 {
			if err := s.backupBeforeMigration(ctx, version); err != nil {
				return err
			}
		}
		if _, err := s.db.ExecContext(ctx, "PRAGMA foreign_keys=OFF"); err != nil {
			return err
		}
		for _, filename := range files[version:] {
			schema, err := migrations.ReadFile(filename)
			if err != nil {
				_, _ = s.db.ExecContext(ctx, "PRAGMA foreign_keys=ON")
				return err
			}
			version++
			if err := s.write(ctx, func(tx *sql.Tx) error {
				if version == 9 {
					if err := ensureMigrationV9ColumnsTx(tx); err != nil {
						return err
					}
				}
				if _, err := tx.Exec(string(schema)); err != nil {
					return err
				}
				if version == 9 {
					if err := backfillTieredStorageTx(tx); err != nil {
						return err
					}
				}
				_, err := tx.Exec(fmt.Sprintf("PRAGMA user_version=%d", version))
				return err
			}); err != nil {
				_, _ = s.db.ExecContext(ctx, "PRAGMA foreign_keys=ON")
				return err
			}
		}
		if _, err := s.db.ExecContext(ctx, "PRAGMA foreign_keys=ON"); err != nil {
			return err
		}
		rows, err := s.db.QueryContext(ctx, "PRAGMA foreign_key_check")
		if err != nil {
			return err
		}
		hasViolation := rows.Next()
		_ = rows.Close()
		if hasViolation {
			return errors.New("database foreign key check failed after migration")
		}
	}
	return nil
}

func (s *Store) backupBeforeMigration(ctx context.Context, version int) error {
	dir := filepath.Join(s.dir, "backups")
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	stamp := time.Now().UTC().Format("20060102T150405.000000000Z")
	rawPath := filepath.Join(dir, fmt.Sprintf("kephal-schema-%d-%s.sqlite", version, stamp))
	if _, err := s.db.ExecContext(ctx, "VACUUM INTO ?", rawPath); err != nil {
		return fmt.Errorf("database backup before migration: %w", err)
	}
	// Best-effort zstd compression of migration backup + rotation to cap disk footprint.
	if rawBytes, err := os.ReadFile(rawPath); err == nil {
		if compressed, cerr := compressFast(rawBytes); cerr == nil {
			zstPath := rawPath + ".zst"
			tmpPath := zstPath + ".tmp"
			if os.WriteFile(tmpPath, compressed, 0600) == nil && os.Rename(tmpPath, zstPath) == nil {
				_ = os.Remove(rawPath)
			} else {
				_ = os.Remove(tmpPath)
			}
		}
	}
	pruneOldBackups(dir, maxRetainedBackups)
	return nil
}

func ensureMigrationV9ColumnsTx(tx *sql.Tx) error {
	rows, err := tx.Query("PRAGMA table_info(threads)")
	if err != nil {
		return err
	}
	existing := make(map[string]bool)
	for rows.Next() {
		var cid int
		var name, colType string
		var notNull int
		var dflt sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &colType, &notNull, &dflt, &pk); err != nil {
			_ = rows.Close()
			return err
		}
		existing[strings.ToLower(name)] = true
	}
	if err := rows.Close(); err != nil {
		return err
	}
	cols := []struct {
		name string
		ddl  string
	}{
		{"storage_tier", "ALTER TABLE threads ADD COLUMN storage_tier TEXT NOT NULL DEFAULT 'warm'"},
		{"last_active_at", "ALTER TABLE threads ADD COLUMN last_active_at TEXT NOT NULL DEFAULT ''"},
		{"archived_at", "ALTER TABLE threads ADD COLUMN archived_at TEXT NOT NULL DEFAULT ''"},
		{"archive_mode", "ALTER TABLE threads ADD COLUMN archive_mode TEXT NOT NULL DEFAULT ''"},
		{"archive_digest", "ALTER TABLE threads ADD COLUMN archive_digest TEXT NOT NULL DEFAULT ''"},
		{"archive_bytes", "ALTER TABLE threads ADD COLUMN archive_bytes INTEGER NOT NULL DEFAULT 0"},
	}
	for _, col := range cols {
		if existing[col.name] {
			continue
		}
		if _, err := tx.Exec(col.ddl); err != nil {
			return err
		}
	}
	return nil
}

func pruneOldBackups(dir string, keep int) {
	if keep <= 0 {
		return
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	type backupFile struct {
		path    string
		modTime time.Time
	}
	var files []backupFile
	for _, ent := range entries {
		if ent.IsDir() {
			continue
		}
		name := ent.Name()
		if !strings.HasSuffix(name, ".sqlite") && !strings.HasSuffix(name, ".sqlite.zst") {
			continue
		}
		if info, err := ent.Info(); err == nil && info.Mode().IsRegular() {
			files = append(files, backupFile{path: filepath.Join(dir, name), modTime: info.ModTime()})
		}
	}
	if len(files) <= keep {
		return
	}
	sort.Slice(files, func(i, j int) bool {
		return files[i].modTime.After(files[j].modTime)
	})
	for _, f := range files[keep:] {
		_ = os.Remove(f.path)
	}
}
