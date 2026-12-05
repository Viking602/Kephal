package store

import (
	"context"
	"database/sql"
	"embed"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"
)

//go:embed migrations/*.sql
var migrations embed.FS

var schemaMigrations = []string{
	"migrations/001_initial.sql",
	"migrations/002_tasks.sql",
	"migrations/003_reviews.sql",
	"migrations/004_tools.sql",
	"migrations/005_plain_dirs.sql",
	"migrations/006_thread_leases.sql",
	"migrations/007_timeline_event_entry.sql",
	"migrations/008_timeline_run_index.sql",
}

func (s *Store) init(ctx context.Context) error {
	for _, statement := range []string{
		"PRAGMA busy_timeout=5000", "PRAGMA journal_mode=WAL",
		"PRAGMA synchronous=FULL", "PRAGMA foreign_keys=ON",
	} {
		if _, err := s.db.ExecContext(ctx, statement); err != nil {
			return err
		}
	}
	var version int
	if err := s.db.QueryRowContext(ctx, "PRAGMA user_version").Scan(&version); err != nil {
		return err
	}
	if version > len(schemaMigrations) {
		return fmt.Errorf("database version %d requires a newer kephal", version)
	}
	if version < len(schemaMigrations) {
		if version > 0 {
			dir := filepath.Join(s.dir, "backups")
			if err := os.MkdirAll(dir, 0700); err != nil {
				return err
			}
			name := filepath.Join(dir, fmt.Sprintf("kephal-schema-%d-%s.sqlite", version, time.Now().UTC().Format("20060102T150405.000000000Z")))
			if _, err := s.db.ExecContext(ctx, "VACUUM INTO ?", name); err != nil {
				return fmt.Errorf("database backup before migration: %w", err)
			}
		}
		if _, err := s.db.ExecContext(ctx, "PRAGMA foreign_keys=OFF"); err != nil {
			return err
		}
		for _, filename := range schemaMigrations[version:] {
			schema, err := migrations.ReadFile(filename)
			if err != nil {
				_, _ = s.db.ExecContext(ctx, "PRAGMA foreign_keys=ON")
				return err
			}
			version++
			if err := s.write(ctx, func(tx *sql.Tx) error {
				if _, err := tx.Exec(string(schema)); err != nil {
					return err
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
