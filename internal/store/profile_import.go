package store

import (
	"context"
	"database/sql"
	_ "embed"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
)

const databaseName = "kephal.sqlite"

//go:embed profile_import.sql
var importProfileSQL string

// LegacyDatabasePath returns the most recent historical database in dir.
func LegacyDatabasePath(dir string) (string, error) {
	for _, name := range []string{"vortex.sqlite", "akivli.sqlite"} {
		path := filepath.Join(dir, name)
		exists, err := databaseExists(path)
		if err != nil || exists {
			return path, err
		}
	}
	return "", nil
}

// HasDatabase reports whether dir holds data from this or an older release.
func HasDatabase(dir string) (bool, error) {
	exists, err := databaseExists(filepath.Join(dir, databaseName))
	if err != nil || exists {
		return exists, err
	}
	path, err := LegacyDatabasePath(dir)
	return path != "", err
}

func databaseExists(path string) (bool, error) {
	info, err := os.Stat(path)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if !info.Mode().IsRegular() {
		return false, fmt.Errorf("database path is not a regular file: %s", path)
	}
	return true, nil
}

func readOnlyDatabaseURI(path string) string {
	path = filepath.ToSlash(path)
	if filepath.VolumeName(filepath.FromSlash(path)) != "" && path[0] != '/' {
		path = "/" + path
	}
	return (&url.URL{Scheme: "file", Path: path, RawQuery: "mode=ro"}).String()
}

func (s *Store) importLegacyProfile(ctx context.Context, currentPath, legacyPath string) error {
	current, err := os.Stat(currentPath)
	if err != nil {
		return err
	}
	legacy, err := os.Stat(legacyPath)
	if err != nil {
		return err
	}
	if os.SameFile(current, legacy) {
		return nil
	}
	// The marker is stored in the same transaction as the imported history.
	// Its key survives moving the original profile to a different directory.
	source := filepath.Base(legacyPath)
	var alreadyImported bool
	if err := s.db.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE name='profile_imports' AND type='table')`).Scan(&alreadyImported); err != nil {
		return err
	}
	if alreadyImported {
		if err := s.db.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM profile_imports WHERE source=?)`, source).Scan(&alreadyImported); err != nil || alreadyImported {
			return err
		}
	}
	legacyPath, err = filepath.Abs(legacyPath)
	if err != nil {
		return err
	}
	attachPath, cleanup, err := s.prepareLegacyDatabase(ctx, legacyPath)
	if err != nil {
		return err
	}
	defer cleanup()
	conn, err := s.db.Conn(ctx)
	if err != nil {
		return err
	}
	defer conn.Close()
	if _, err := conn.ExecContext(ctx, "ATTACH DATABASE ? AS legacy", readOnlyDatabaseURI(attachPath)); err != nil {
		return err
	}
	defer conn.ExecContext(context.Background(), "DETACH DATABASE legacy")
	tx, err := conn.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(ctx, `CREATE TABLE IF NOT EXISTS profile_imports (source TEXT PRIMARY KEY)`); err != nil {
		return err
	}
	result, err := tx.ExecContext(ctx, `INSERT INTO profile_imports VALUES (?) ON CONFLICT DO NOTHING`, source)
	if err != nil {
		return err
	}
	inserted, err := result.RowsAffected()
	if err != nil || inserted == 0 {
		return err
	}
	if _, err := tx.ExecContext(ctx, importProfileSQL); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) prepareLegacyDatabase(ctx context.Context, path string) (string, func(), error) {
	noop := func() {}
	db, err := sql.Open("sqlite", readOnlyDatabaseURI(path))
	if err != nil {
		return "", noop, err
	}
	defer db.Close()
	var version int
	if err := db.QueryRowContext(ctx, "PRAGMA user_version").Scan(&version); err != nil {
		return "", noop, err
	}
	if version == len(schemaMigrations) {
		return path, noop, nil
	}
	if version == 0 || version > len(schemaMigrations) {
		return "", noop, fmt.Errorf("unsupported legacy database version %d", version)
	}
	// Apply the normal schema migrations to a WAL-consistent snapshot and
	// leave the original database available to the previous version.
	dir, err := os.MkdirTemp(s.dir, ".profile-import-")
	if err != nil {
		return "", noop, err
	}
	cleanup := func() { _ = os.RemoveAll(dir) }
	snapshot := filepath.Join(dir, databaseName)
	if _, err := db.ExecContext(ctx, "VACUUM INTO ?", snapshot); err != nil {
		cleanup()
		return "", noop, err
	}
	staged, err := Open(ctx, dir)
	if err == nil {
		err = staged.Close()
	}
	if err != nil {
		cleanup()
		return "", noop, err
	}
	return snapshot, cleanup, nil
}
