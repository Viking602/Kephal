package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"path/filepath"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"
	_ "modernc.org/sqlite"

	"kephal/internal/domain"
)

type Store struct {
	db      *sql.DB
	dir     string
	mu      sync.Mutex
	changed chan struct{}
}

func Open(ctx context.Context, dir string) (*Store, error) {
	return OpenWithLegacy(ctx, dir, "")
}

// OpenWithLegacy also checks a previous default profile when the current
// directory has no local legacy database.
func OpenWithLegacy(ctx context.Context, dir, legacyPath string) (*Store, error) {
	path := filepath.Join(dir, databaseName)
	localLegacy, err := LegacyDatabasePath(dir)
	if err != nil {
		return nil, err
	}
	if localLegacy != "" {
		legacyPath = localLegacy
		if exists, err := databaseExists(path); err != nil {
			return nil, err
		} else if !exists {
			// Keep the original database and its WAL together when there is
			// only one database in this profile.
			path, legacyPath = localLegacy, ""
		}
	}
	db, err := sql.Open("sqlite", path)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	s := &Store{db: db, dir: dir, changed: make(chan struct{})}
	if err := s.init(ctx); err != nil {
		_ = db.Close()
		return nil, err
	}
	if legacyPath != "" {
		if err := s.importLegacyProfile(ctx, path, legacyPath); err != nil {
			_ = db.Close()
			return nil, fmt.Errorf("restore history from %s: %w", legacyPath, err)
		}
	}
	return s, nil
}

func (s *Store) Close() error { return s.db.Close() }

// EmitEvent records a global daemon event (such as QuotaUpdated) and wakes
// connected UI event followers.
func (s *Store) EmitEvent(ctx context.Context, kind, source string) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		_, err := event(tx, kind, source, "", "", 0)
		return err
	})
}

func (s *Store) Signal() <-chan struct{} {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.changed
}

func (s *Store) write(ctx context.Context, fn func(*sql.Tx) error) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := fn(tx); err != nil {
		return err
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	s.mu.Lock()
	close(s.changed)
	s.changed = make(chan struct{})
	s.mu.Unlock()
	return nil
}

type reader interface {
	Query(string, ...any) (*sql.Rows, error)
	QueryRow(string, ...any) *sql.Row
}

func one[T any](q reader, query string, args ...any) (T, error) {
	var v T
	var b []byte
	err := q.QueryRow(query, args...).Scan(&b)
	if errors.Is(err, sql.ErrNoRows) {
		return v, domain.ErrNotFound
	}
	if err != nil {
		return v, err
	}
	err = json.Unmarshal(b, &v)
	return v, err
}

func many[T any](q reader, query string, args ...any) ([]T, error) {
	rows, err := q.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var output []T
	var b sql.RawBytes
	for rows.Next() {
		var v T
		if err := rows.Scan(&b); err != nil {
			return nil, err
		}
		if err := json.Unmarshal(b, &v); err != nil {
			return nil, err
		}
		output = append(output, v)
	}
	return output, rows.Err()
}

func put(tx *sql.Tx, v any, query string, args ...any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	_, err = tx.Exec(query, append(args, b)...)
	return err
}

func event(tx *sql.Tx, kind, source, thread, run string, epoch int64) (int64, error) {
	return eventForEntry(tx, kind, source, thread, run, epoch, nil)
}

func eventForEntry(tx *sql.Tx, kind, source, thread, run string, epoch int64, entrySeq *int64) (int64, error) {
	result, err := tx.Exec(`INSERT INTO events(event_id,kind,source,thread_id,run_id,epoch,at,schema_version,entry_seq)
		VALUES(?,?,?,?,?,?,?,1,?)`, domain.ID(), kind, source, thread, run, epoch, time.Now().UTC().Format(time.RFC3339Nano), entrySeq)
	if err != nil {
		return 0, err
	}
	return result.LastInsertId()
}

func (s *Store) Receipt(id, fingerprint string) (json.RawMessage, error) {
	return receipt(s.db, id, fingerprint)
}

func receipt(q reader, id, fingerprint string) (json.RawMessage, error) {
	var after string
	var b []byte
	err := q.QueryRow("SELECT fingerprint,result FROM commands WHERE id=?", id).Scan(&after, &b)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if after != fingerprint {
		return nil, fmt.Errorf("%w: command ID was already used for another request", domain.ErrConflict)
	}
	return b, nil
}

// Command stores the mutation and its receipt in one transaction. The same
// command ID can be retried after a lost response without dispatching it twice.
func (s *Store) Command(ctx context.Context, id, fingerprint string, fn func(*Command) (any, error)) (json.RawMessage, error) {
	var output json.RawMessage
	err := s.write(ctx, func(tx *sql.Tx) error {
		saved, err := receipt(tx, id, fingerprint)
		if err != nil || saved != nil {
			output = saved
			return err
		}
		result, err := fn(&Command{tx})
		if err != nil {
			return err
		}
		output, err = json.Marshal(result)
		if err != nil {
			return err
		}
		_, err = tx.Exec("INSERT INTO commands(id,fingerprint,result) VALUES(?,?,?)", id, fingerprint, []byte(output))
		return err
	})
	return output, err
}

type Command struct{ tx *sql.Tx }
